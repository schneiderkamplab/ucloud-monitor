import Foundation
import SwiftUI

// MARK: - Compact snapshot shared between the host app and the widget extension
//
// The host app polls + streams and publishes this snapshot; the WidgetKit
// extension only reads it inside its timeline provider. The snapshot crosses
// the sandbox over the host's loopback HTTP server (WidgetSnapshotServer):
// a profile-less, sandboxed appex can share no file with the host on current
// macOS, but outbound loopback HTTP is allowed via network.client. The
// extension caches the last good copy in its own container for app-quit.

struct WidgetSnapshot: Codable {
    var updatedAt: Double
    var environment: String?
    var username: String?
    /// The job the user picked (widget tap or popover selection), if any.
    var featuredId: String?
    /// The starred job — any visible job, not necessarily the user's own —
    /// featured in EVERY widget size; the star is global. Beats every
    /// other featured rule; nil when nothing is starred.
    var featuredStar: String?
    /// Live charts per job (every job the app streams for the widgets' sake:
    /// the popover's selection and each starred/pinned job). A widget looks
    /// up its featured job here; `charts` remains the default featured
    /// job's charts for the unconfigured case.
    var chartsByJob: [String: [WidgetChartSnapshot]] = [:]
    /// Per-size chart tab, last tapped in that size's pills ("cpu",
    /// "memory", …); nil sizes follow the app's selected tab.
    var selectedTabSmall: String?
    var selectedTabMedium: String?
    var selectedTabLarge: String?
    /// Current user filter as a short label ("all", "me" or a username) —
    /// shown on the widget's filter chip.
    var filterLabel: String?
    /// Current project scope as a short label ("DFM", "personal", "all") —
    /// shown on the widget's project chip.
    var projectLabel: String?
    /// The selectable project scopes (personal, projects, everything) so the
    /// widget can render a direct-selection chip row.
    var projects: [WidgetProjectRef] = []
    var jobs: [WidgetJobSnapshot]
    /// Telemetry charts of the featured job (its live stream; empty until
    /// the stream has delivered frames).
    var charts: [WidgetChartSnapshot] = []
    /// Which chart tab the widget shows — shared with the popover.
    var selectedTab: String?
    /// True when the user filter is "all": the large widget then shows an
    /// overview of every listed job instead of one featured job deep dive.
    /// Optional so snapshots written by older builds still decode.
    var filterIsAll: Bool? = false

    /// The picked job first, then own runs, then running, then start time.
    var featured: WidgetJobSnapshot? {
        if let featuredId = featuredId, let picked = jobs.first(where: { $0.id == featuredId }) {
            return picked
        }
        return jobs.first { $0.isMine && $0.state == "RUNNING" }
            ?? jobs.first { $0.state == "RUNNING" }
            ?? jobs.first
    }

    /// A copy with every job's expiry label and expired flag PRE-RENDERED
    /// at `date` — one call per timeline entry. The widget's body then
    /// stays a pure function of its entry: no clock reads, so WidgetKit's
    /// state archive converges and the appex sleeps between reloads.
    func stampingExpiry(at date: Date) -> WidgetSnapshot {
        var copy = self
        let now = date.timeIntervalSince1970 * 1000
        copy.jobs = jobs.map { job in
            var job = job
            job.expiresLeft = timeLeft(job.expiresAt, now: now)
            job.isExpired = isJobExpired(job.expiresAt, now: now)
            return job
        }
        return copy
    }
}

/// Tap-through URL: opening it selects the job in the host app.
func jobSelectURL(_ job: WidgetJobSnapshot) -> URL {
    URL(string: "ucloud-monitor://select/" + job.id)
        ?? URL(string: "ucloud-monitor://select")!
}

/// Compact legend label for a chart series — "eth0 receive" → "in",
/// "eth0 transmit" → "out", long names truncated to one short word.
func shortSeriesLabel(_ name: String) -> String {
    let lower = name.lowercased()
    if lower.contains("receive") || lower.contains("inbound") { return "in" }
    if lower.contains("transmit") || lower.contains("outbound") { return "out" }
    if lower.contains("gpu memory") || lower.contains("vram") { return "vram" }
    if lower.contains("gpu") { return "gpu" }
    if lower.contains("mem") { return "mem" }
    if lower.contains("cpu") { return "cpu" }
    let first = name.split(separator: " ").first.map(String.init) ?? name
    return first.count > 8 ? String(first.prefix(7)) + "…" : first
}

/// One telemetry chart as the widget renders it: raw series values plus
/// enough metadata to scale the axis and format the live value — the same
/// data the popover's Stocks-style plot draws.
struct WidgetChartSnapshot: Codable {
    var tab: String
    /// Display name of each data series ("CPU", "in", "out", …).
    var names: [String] = []
    /// Raw values per series, oldest → newest.
    var series: [[Double]] = []
    /// Latest raw value per series.
    var current: [Double?] = []
    /// 3 = percent, 4 = bytes, 5 = bytes/s (matches the popover's units).
    var yUnit: Int = 3
    var yMaximum: Double?
    var yMinimum: Double?
}

/// One selectable project scope for the widget's chip row. `id` is the raw
/// project id, "personal", or "@all-projects".
struct WidgetProjectRef: Codable {
    var id: String
    var label: String
    var isCurrent: Bool = false
}

struct WidgetJobSnapshot: Codable {
    var id: String
    var title: String
    var project: String?
    var state: String
    var isMine: Bool
    var owner: String?
    var expiresAt: Double?

    // Live metrics (0-100 percents, bytes, bytes/s).
    var cpuPercent: Double?
    var gpuPercent: Double?
    var memUsed: Double?
    var memTotal: Double?
    var vramUsed: Double?
    var vramTotal: Double?
    var netIn: Double?
    var netOut: Double?

    // Recent series, normalized 0-100, oldest → newest.
    var cpuSeries: [Double] = []
    var gpuSeries: [Double] = []
    var memSeries: [Double] = []
    var netSeries: [Double] = []

    /// The job's project id — lets the Edit-Widget project filter match
    /// reliably even when two projects share a title.
    var projectId: String?

    // Expiry, PRE-RENDERED by the provider per timeline entry (never
    // computed in a view body): a widget body that reads the clock makes
    // WidgetKit's state archive (renderUntilStable) never converge — the
    // appex then spins at 99% CPU and macOS flags the app as "Using
    // Significant Energy".
    var expiresLeft: String?
    var isExpired: Bool?
}

/// One entry in the Edit-Widget pickers (project or job).
struct WidgetOptionItem: Codable {
    var id: String
    var title: String
    /// Context line shown under the title (project · state for jobs).
    var detail: String?
}

/// What the Edit-Widget sheet offers: the user's jobs in the current
/// snapshot and the workspace's projects.
struct WidgetOptions: Codable {
    var jobs: [WidgetOptionItem]
    var projects: [WidgetOptionItem]
}

enum SnapshotStore {
    /// The widget extension's bundle id. A dev-signed, non-provisioned
    /// sandboxed process can only read files inside its own container
    /// (app groups and temporary exceptions are silently ignored without a
    /// provisioning profile), so the host writes the snapshot straight into
    /// the extension's sandbox container.
    static let widgetBundleId = "dk.ucloud.monitor.widget"

    static var candidateURLs: [URL] {
        var urls: [URL] = []
        // This process's Application Support. For the sandboxed widget it is
        // remapped into its own container — exactly where the host drops the
        // copy — and for the host it is the plain user location.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        urls.append(appSupport.appendingPathComponent("ucloud-monitor/widget-snapshot.json"))
        // The widget extension's own sandbox container (meaningful for the
        // unsandboxed host; redundant for the widget itself).
        let home = FileManager.default.homeDirectoryForCurrentUser
        urls.append(home.appendingPathComponent(
            "Library/Containers/\(widgetBundleId)/Data/Library/Application Support/ucloud-monitor/widget-snapshot.json"))
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    static var url: URL { candidateURLs[0] }

    /// True when this process is the widget extension itself (sandboxed).
    static let isWidgetExtension = Bundle.main.bundleIdentifier == widgetBundleId

    static func write(_ snapshot: WidgetSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        for url in candidateURLs {
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Atomic replace so the widget extension never reads a torn file.
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Loopback ports the host may serve the snapshot on — mirror of
    /// WidgetSnapshotServer.ports (that file is host-only, not compiled into
    /// this extension). Order matters: the appex probes them in sequence.
    private static let serverPorts = [47801, 47802, 47803, 47804, 47805]

    static func load() -> WidgetSnapshot? {
        if isWidgetExtension {
            // Live first (the app is the single data source), then the last
            // good copy for when the app is quit or mid-restart.
            if let snapshot = loadFromApp() {
                cache(snapshot)
                return snapshot
            }
            return loadCached()
        }
        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) {
                return snapshot
            }
        }
        return nil
    }

    /// Fetch the snapshot from the host app's loopback server. Connection
    /// refusal (app not running) fails instantly; the per-port timeout only
    /// bites when something answers slowly, and the deadline caps the whole
    /// probe so timeline generation stays well inside WidgetKit's budget.
    private static func loadFromApp() -> WidgetSnapshot? {
        let deadline = Date().addingTimeInterval(3)
        for port in serverPorts {
            guard Date() < deadline else { break }
            guard let url = URL(string: "http://127.0.0.1:\(port)/ucloud-widget/snapshot") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.5
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let semaphore = DispatchSemaphore(value: 0)
            var payload: Data?
            let task = URLSession.shared.dataTask(with: request) { data, response, _ in
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    payload = data
                }
                semaphore.signal()
            }
            task.resume()
            _ = semaphore.wait(timeout: .now() + 2)
            if let payload, let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: payload) {
                return snapshot
            }
        }
        return nil
    }

    /// The extension's own container is the one place it can persist; keep
    /// the last successful fetch there so a quit app still leaves the widget
    /// showing stale-but-labelled data instead of an empty state.
    private static var cacheURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ucloud-monitor/last-good-snapshot.json")
    }

    private static func cache(_ snapshot: WidgetSnapshot) {
        guard let url = cacheURL, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private static func loadCached() -> WidgetSnapshot? {
        guard let url = cacheURL, let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else { return nil }
        return snapshot
    }

    static var optionsURL: URL {
        url.deletingLastPathComponent().appendingPathComponent("widget-options.json")
    }

    /// Tells the host what this widget shows: its size's Edit-Widget pin
    /// (job/project) and/or the chart tab tapped in its pills. Independent
    /// query params; the host applies per widget size. Fire-and-forget: the
    /// app pushes a fresh snapshot and the next reload picks it up.
    static func reportConfig(projectId: String?, jobId: String?, size: String?, tab: String?) async {
        // Chart tab names contain spaces ("GPU memory") — percent-encode
        // every value, or URL(string:) returns nil and the report silently
        // never happens.
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(
                withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? value
        }
        var parts: [String] = []
        if let size, !size.isEmpty { parts.append("size=\(encode(size))") }
        if let projectId, !projectId.isEmpty { parts.append("project=\(encode(projectId))") }
        if let jobId, !jobId.isEmpty { parts.append("job=\(encode(jobId))") }
        if let tab, !tab.isEmpty { parts.append("tab=\(encode(tab))") }
        guard !parts.isEmpty else { return }
        let query = parts.joined(separator: "&")
        for port in serverPorts {
            guard let url = URL(string: "http://127.0.0.1:\(port)/ucloud-widget/config\(query.isEmpty ? "" : "?" + query)") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.0
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { continue }
                return
            } catch {
                continue
            }
        }
    }

    /// The Edit-Widget pickers run inside the extension; they read the
    /// options over the same loopback channel as the snapshot.
    static func fetchOptions() async -> WidgetOptions? {
        let deadline = Date().addingTimeInterval(3)
        for port in serverPorts {
            guard Date() < deadline else { break }
            guard let url = URL(string: "http://127.0.0.1:\(port)/ucloud-widget/options") else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 1.5
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { continue }
                return try? JSONDecoder().decode(WidgetOptions.self, from: data)
            } catch {
                continue
            }
        }
        return nil
    }
}

// MARK: - Compact-rendering helpers shared by the widget, the floating card
// and the popover

func percentText(_ value: Double?) -> String {
    guard let value = value else { return "—" }
    return value >= 10 ? String(format: "%.0f%%", value) : String(format: "%.1f%%", value)
}

func timeLeft(_ expiresAt: Double?, now: Double) -> String? {
    guard let expiresAt = expiresAt, expiresAt > 0 else { return nil }
    let remaining = expiresAt - now
    if remaining <= 0 { return "expired" }
    let hours = Int(remaining / 3_600_000)
    let minutes = Int(remaining / 60_000) % 60
    if hours > 48 { return String(format: "%dd", hours / 24) }
    if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
    return String(format: "%dm", max(0, minutes))
}

/// The app-facing variant — evaluated NOW. Widget views must use the
/// per-entry stamped labels instead (see WidgetJobSnapshot.expiresLeft).
func timeLeft(_ expiresAt: Double?) -> String? {
    timeLeft(expiresAt, now: Date().timeIntervalSince1970 * 1000)
}

/// A job whose expiry has passed while the backend still lists it as
/// RUNNING (the provider hasn't reaped it yet). Presented as a red
/// "expired" everywhere instead of a green running state.
func isJobExpired(_ expiresAt: Double?, now: Double) -> Bool {
    guard let expiresAt = expiresAt, expiresAt > 0 else { return false }
    return expiresAt - now <= 0
}

func isJobExpired(_ expiresAt: Double?) -> Bool {
    isJobExpired(expiresAt, now: Date().timeIntervalSince1970 * 1000)
}

func memoryPair(_ job: WidgetJobSnapshot) -> String? {
    guard let used = job.vramUsed, let total = job.vramTotal, total > 0 else { return nil }
    let gib = 1_073_741_824.0
    return String(format: "%.1f/%.0fG", used / gib, (total / gib).rounded())
}

struct SparklineStrip: View {
    let values: [Double]
    let color: Color

    var body: some View {
        GeometryReader { geo in
            let window = Array(values.suffix(60))
            Path { path in
                guard window.count > 1, geo.size.width > 0 else { return }
                let count = window.count - 1
                for (index, value) in window.enumerated() {
                    let x = geo.size.width * CGFloat(index) / CGFloat(count)
                    let y = geo.size.height - CGFloat(max(0, min(1, value / 100))) * (geo.size.height - 2) - 1
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
        }
    }
}
