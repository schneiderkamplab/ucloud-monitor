import Foundation

// MARK: - Viz data model
//
// Swift port of `frontend-web/webclient/app/Applications/Jobs/JobViz` — the
// widget protocol `ucviz` streams over the job's log channel. Utilization
// charts in the UCloud web app are fed by `jobs.follow` WebSocket frames:
//
//   * `log` entries with channel `ui`/`data` carry newline-separated JSON
//     widget packets: header {action}, widget {id,type,location}, spec.
//   * `log` entries with channel `utilization-data` carry CSV rows whose
//     column 0 is a timestamp (ms) and whose other columns feed the series.
//   * `utilization-data-reset` clears the ring buffers.
//   * `kv` carries "key:value" lines shown on the job page.

struct VizPoint: Equatable {
    let t: Double   // epoch ms
    let v: Double
}

struct VizSeriesSpec: Equatable {
    let name: String
    let column: Int
}

struct VizChart: Identifiable, Equatable {
    let id: String
    let channel: String
    let yAxisColumn: Int
    var tab: String
    var icon: Int
    var series: [VizSeriesSpec]
    var yUnit: Int
    var yMinimum: Double?
    var yMaximum: Double?
    var data: [[VizPoint]] = []

    /// Latest value of each series (for the big numbers).
    var current: [Double?] { data.map { $0.last?.v } }
}

struct VizLabel: Identifiable, Equatable {
    let id: String
    let tab: String
    var text: String
}

struct VizBar: Identifiable, Equatable {
    let id: String
    let tab: String
    var progress: Double
}

// Enum values mirror `JobViz/index.ts` (wire format is positional integers).
private enum VizType {
    static let label = 0
    static let progressBar = 1
    static let table = 2
    static let container = 3
    static let snippet = 5
    static let lineChart = 6
}

private enum VizAction {
    static let create = 0
    static let update = 1
    static let delete = 2
}

// MARK: - Stream

/// Follows one job over `wss://<base>/api/jobs` with a `jobs.follow`
/// subscription — the same stream the UCloud web app uses for the
/// utilization tab. Parses widget packets and appends utilization rows.
@MainActor
final class VizStream: NSObject, ObservableObject {

    let jobId: String
    let projectId: String?

    @Published private(set) var charts: [VizChart] = []
    @Published private(set) var labels: [VizLabel] = []
    @Published private(set) var bars: [VizBar] = []
    @Published private(set) var kv: [String: String] = [:]
    @Published private(set) var connected = false

    /// Fired at most every ~0.8s while samples flow (throttled: the sampler
    /// emits every ~0.3s and SwiftUI does not need every row).
    var onUpdate: (() -> Void)?

    private var chartsById: [String: VizChart] = [:]
    private var labelsById: [String: VizLabel] = [:]
    private var barsById: [String: VizBar] = [:]
    private var chartOrder: [String] = []

    private var task: URLSessionWebSocketTask?
    private var session: URLSession?
    private var pingTask: Task<Void, Never>?
    private var wantRunning = false
    private var reconnecting = false
    private var reconnectDelay: Double = 1
    private var lastNotify = Date.distantPast
    private var notifyScheduled = false

    private var tokenProvider: (() async -> (base: String, token: String, project: String?)?)?

    static let maxPoints = 360

    init(jobId: String, projectId: String?, tokenProvider: @escaping () async -> (base: String, token: String, project: String?)?) {
        self.jobId = jobId
        self.projectId = projectId
        self.tokenProvider = tokenProvider
        super.init()
    }

    func start() {
        guard !wantRunning else { return }
        wantRunning = true
        reconnectDelay = 1
        Task { await connect() }
    }

    func stop() {
        wantRunning = false
        pingTask?.cancel()
        pingTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        connected = false
    }

    private func connect() async {
        guard wantRunning else { return }
        guard let source = await tokenProvider?() else {
            mlog("viz: no token for stream")
            scheduleReconnect()
            return
        }

        guard let url = URL(string: source.base.replacingOccurrences(of: "https://", with: "wss://") + "/api/jobs") else {
            scheduleReconnect()
            return
        }

        let delegate = VizStreamSessionDelegate(parent: self)
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.session = session
        let task = session.webSocketTask(with: url)
        self.task = task
        task.resume()

        // The subscribe frame needs the socket open; URLSession queues the
        // send but can reject it if it is still connecting — retry briefly.
        let frame: [String: Any?] = [
            "call": "jobs.follow",
            "streamId": "0",
            "bearer": source.token,
            "payload": ["id": jobId],
            "project": source.project,
        ]
        // The web client sends this as a TEXT frame; the server closes
        // binary frames immediately.
        guard let payload = try? JSONSerialization.data(withJSONObject: frame),
              let text = String(data: payload, encoding: .utf8) else {
            scheduleReconnect()
            return
        }
        var attempt = 0
        while wantRunning {
            do {
                try await task.send(.string(text))
                break
            } catch {
                attempt += 1
                if attempt >= 10 {
                    scheduleReconnect()
                    return
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }

        connected = true
        reconnectDelay = 1
        startPinging()
        receiveNext()
        mlog("viz: stream connected, \(chartsById.count) charts")
    }

    private func startPinging() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                guard let self, self.wantRunning, let task = self.task else { continue }
                task.sendPing(pongReceiveHandler: { _ in })
            }
        }
    }

    private func receiveNext() {
        guard wantRunning, let task = task else { return }
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.wantRunning else { return }
                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.ingestFrame(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.ingestFrame(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveNext()
                case .failure(let error):
                    // Server closed the stream (e.g. job ended). Reconnect with
                    // backoff while the job is still running.
                    mlog("viz: receive failed: \(error.localizedDescription)")
                    self.connected = false
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard wantRunning, !reconnecting else { return }
        reconnecting = true
        let delay = reconnectDelay
        reconnectDelay = min(30, reconnectDelay * 2)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, self.wantRunning else { return }
            self.reconnecting = false
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            await self.connect()
        }
    }

    // MARK: Frame ingestion

    private func ingestFrame(_ text: String) {
        guard let frame = JSONValue.parse(text) else {
            mlog("viz: unparsable frame")
            return
        }
        // `{"type":"response",...}` terminates the subscription (job ended).
        if frame["type"]?.string == "response" {
            mlog("viz: got response frame (stream end)")
            connected = false
            return
        }
        guard let payload = frame["payload"] else { return }
        guard let log = payload["log"]?.array else { return }
        frameCount += 1
        if frameCount % 50 == 1 {
            mlog("viz: frames=\(frameCount) charts=\(chartsById.count) order=\(chartOrder.joined(separator: ","))")
        }

        for entry in log {
            let channel = entry["channel"]?.string
            let text = entry["stdout"]?.string ?? entry["stderr"]?.string ?? ""
            guard !text.isEmpty else { continue }

            switch channel {
            case "ui", "data":
                acceptWidgetStream(text)
            case "utilization-data":
                acceptDataRow(text)
            case "utilization-data-reset":                for id in chartsById.keys {
                    var chart = chartsById[id] ?? VizChart(id: id, channel: "", yAxisColumn: 0, tab: "", icon: 0, series: [], yUnit: 0, yMinimum: nil, yMaximum: nil)
                    chart.data = chart.data.map { _ in [] }
                    chartsById[id] = chart
                }
                notify()
            case "kv":
                var props: [String: String] = [:]
                for line in text.split(separator: "\n") {
                    if let sep = line.firstIndex(of: ":") {
                        props[String(line[..<sep])] = String(line[line.index(after: sep)...])
                    }
                }
                kv = props
                notify()
            default:
                break
            }
        }
    }

    // MARK: Widget packet parser (port of StreamProcessor.processBuffer)

    private var buffer = ""
    private var state = 0
    private var pendingAction = -1
    private var pendingWidget: JSONValue?
    private var frameCount = 0

    private func acceptWidgetStream(_ text: String) {
        buffer += text
        while true {
            guard let end = buffer.firstIndex(of: "\n") else { return }
            let line = String(buffer[..<end])
            buffer = String(buffer[buffer.index(after: end)...])
            guard !line.isEmpty, let parsed = JSONValue.parse(line) else { return }

            switch state {
            case 0:
                pendingAction = parsed["action"]?.int ?? -1
                state = 1
            case 1:
                if pendingAction == VizAction.delete {
                    let id = parsed["id"]?.string
                    if let id = id {
                        chartsById.removeValue(forKey: id)
                        labelsById.removeValue(forKey: id)
                        barsById.removeValue(forKey: id)
                        chartOrder.removeAll { $0 == id }
                    }
                    reset()
                    notify()
                } else {
                    pendingWidget = parsed
                    state = 2
                }
            default:
                applySpec(widget: pendingWidget, spec: parsed)
                reset()
                notify()
            }
        }
    }

    private func reset() {
        pendingAction = -1
        pendingWidget = nil
        state = 0
    }

    private func applySpec(widget: JSONValue?, spec: JSONValue) {
        guard let widget = widget else { return }
        guard let id = widget["id"]?.string,
              let type = widget["type"]?.int else { return }
        let location = widget["location"]
        let tab = location?["tab"]?.string ?? ""
        let icon = location?["icon"]?.int ?? 0

        switch type {
        case VizType.lineChart:
            guard pendingAction == VizAction.create else { return } // matches frontend behaviour
            let series = (spec["series"]?.array ?? []).map { element in
                VizSeriesSpec(name: element["name"]?.string ?? "?", column: element["column"]?.int ?? 0)
            }
            let yAxis = spec["yAxis"]
            let chart = VizChart(
                id: id,
                channel: spec["channel"]?.string ?? "utilization-data",
                yAxisColumn: spec["yAxisColumn"]?.int ?? 0,
                tab: tab,
                icon: icon,
                series: series,
                yUnit: yAxis?["unit"]?.int ?? 0,
                yMinimum: yAxis?["minimum"]?.double,
                yMaximum: yAxis?["maximum"]?.double
            )
            if var existing = chartsById[id] {
                // Keep samples, refresh the definition.
                existing.tab = tab
                existing.icon = icon
                existing.series = series
                existing.yUnit = chart.yUnit
                existing.yMinimum = chart.yMinimum
                existing.yMaximum = chart.yMaximum
                while existing.data.count < series.count { existing.data.append([]) }
                chartsById[id] = existing
            } else {
                chartsById[id] = chart
                chartOrder.append(id)
            }
        case VizType.label:
            let text = spec["text"]?.string ?? ""
            if var existing = labelsById[id], pendingAction == VizAction.update {
                existing.text = text
                labelsById[id] = existing
            } else {
                labelsById[id] = VizLabel(id: id, tab: tab, text: text)
            }
        case VizType.progressBar:
            let progress = spec["progress"]?.double ?? 0
            if var existing = barsById[id], pendingAction == VizAction.update {
                existing.progress = progress
                barsById[id] = existing
            } else {
                barsById[id] = VizBar(id: id, tab: tab, progress: progress)
            }
        default:
            break // containers, tables and snippets are not used for utilization
        }
    }

    // MARK: Utilization rows

    private func acceptDataRow(_ text: String) {
        let columns = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ",").compactMap { Double($0) }
        guard !columns.isEmpty else { return }

        for chart in chartsById.values where chart.channel == "utilization-data" {
            guard var updated = ensureDataSlots(chart) else { continue }
            guard columns.count > chart.yAxisColumn else { continue }
            let timestamp = columns[chart.yAxisColumn]

            for (index, series) in chart.series.enumerated() {
                guard series.column < columns.count else { continue }
                var points = updated.data[index]
                points.append(VizPoint(t: timestamp, v: columns[series.column]))
                if points.count > Self.maxPoints {
                    points.removeFirst(points.count - Self.maxPoints)
                }
                updated.data[index] = points
            }
            chartsById[chart.id] = updated
        }
        notify()
    }

    private func ensureDataSlots(_ chart: VizChart) -> VizChart? {
        var chart = chart
        guard !chart.series.isEmpty else { return nil }
        while chart.data.count < chart.series.count { chart.data.append([]) }
        return chart
    }

    // MARK: Publishing

    private func notify() {
        // Publish snapshots at most ~0.8s apart (plus one trailing publish).
        let now = Date()
        guard now.timeIntervalSince(lastNotify) >= 0.8 else {
            if !notifyScheduled {
                notifyScheduled = true
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    guard let self else { return }
                    self.notifyScheduled = false
                    self.flush()
                }
            }
            return
        }
        flush()
    }

    private func flush() {
        lastNotify = Date()
        let ordered = chartOrder.compactMap { chartsById[$0] }
        let rest = chartsById.values.filter { !chartOrder.contains($0.id) }.sorted { $0.tab < $1.tab }
        charts = ordered + rest
        labels = labelsById.values.sorted { $0.tab < $1.tab }
        bars = barsById.values.sorted { $0.tab < $1.tab }
        onUpdate?()
    }
}

// MARK: - URLSession delegate (needed only so wss works without ATS trouble)

private final class VizStreamSessionDelegate: NSObject, URLSessionWebSocketDelegate {
    weak var parent: VizStream?

    init(parent: VizStream) {
        self.parent = parent
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        // handled by the send/receive loop
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        Task { @MainActor [weak self] in
            guard let self, let parent = self.parent else { return }
            await parent.handleRemoteClose()
        }
    }
}

extension VizStream {
    func handleRemoteClose() async {
        connected = false
        scheduleReconnect()
    }
}

// MARK: - Minimal tolerant JSON

/// The widget packets use optional/loose shapes; JSONSerialization results are
/// wrapped so the parser code above stays readable.
enum JSONValue {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    static func parse(_ data: Data) -> JSONValue? {
        (try? JSONSerialization.jsonObject(with: data)).map(unwrap)
    }

    static func parse(_ text: String) -> JSONValue? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parse(data)
    }

    private static func unwrap(_ any: Any) -> JSONValue {
        switch any {
        case is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if String(cString: number.objCType) == "c" {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        case let string as String: return .string(string)
        case let array as [Any]: return .array(array.map(unwrap))
        case let object as [String: Any]:
            return .object(object.mapValues(unwrap))
        default: return .null
        }
    }

    var string: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var int: Int? {
        if case .number(let value) = self { return Int(value) }
        return nil
    }

    var double: Double? {
        switch self {
        case .number(let value): return value
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    var array: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    subscript(key: String) -> JSONValue? {
        if case .object(let dict) = self { return dict[key] }
        return nil
    }
}
