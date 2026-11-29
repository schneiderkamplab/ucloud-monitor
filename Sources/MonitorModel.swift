import AppKit
import Combine
import Foundation
import SwiftUI
import WidgetKit

/// Lightweight stderr logging — visible when the binary is launched directly
/// from a terminal; silent (and harmless) when launched via `open`.
func mlog(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// User filter for the job list.
enum UserFilter: Equatable {
    case all
    case onlyMe
    case user(String)
}

/// One row in the dashboard: a job plus the latest utilization sample.
struct JobRow: Identifiable {
    let job: Job
    var utilization: Utilization?
    var utilizationUnsupported: Bool
    var projectTitle: String?
    var projectId: String?
    var isMine: Bool

    /// The ready-to-copy SSH command from the job's status messages, e.g.
    /// `ssh ucloud@ssh.cloud.sdu.dk -p 6948` — nil when the job has none.
    var sshCommand: String?

    /// The SSH endpoint is announced as a plain status message, the same
    /// source the web interface parses:
    ///   `SSH: Connected! Available at: ssh ucloud@host -p 1234`
    ///   `SSH Access: ssh ucloud@host -p 1234`   (legacy AAU provider)
    /// The newest announcement wins.
    private static func parseSshCommand(_ job: Job) -> String? {
        guard let updates = job.updates else { return nil }
        var command: String?
        for update in updates {
            guard let message = update.status else { continue }
            for line in message.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("SSH: Connected! Available at:") {
                    let rest = trimmed.dropFirst("SSH: Connected! Available at:".count)
                        .trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty { command = rest }
                } else if trimmed.hasPrefix("SSH Access: ") {
                    let rest = String(trimmed.dropFirst("SSH Access: ".count))
                        .trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty { command = rest }
                }
            }
        }
        return command
    }

    init(job: Job, utilization: Utilization?, utilizationUnsupported: Bool, projectTitle: String?, isMine: Bool) {
        self.job = job
        self.utilization = utilization
        self.utilizationUnsupported = utilizationUnsupported
        self.projectTitle = projectTitle
        self.projectId = job.owner?.project
        self.isMine = isMine
        self.sshCommand = Self.parseSshCommand(job)
    }

    var id: String { job.id }

    var state: String { job.status?.state ?? "UNKNOWN" }
    var isRunning: Bool { state == "RUNNING" }
    var owner: String? { job.owner?.createdBy }

    var title: String {
        if let name = job.specification?.name, !name.isEmpty { return name }
        if let flavor = job.status?.resolvedApplication?.metadata?.flavorName, !flavor.isEmpty { return flavor }
        if let title = job.status?.resolvedApplication?.metadata?.title, !title.isEmpty { return title }
        return job.specification?.application?.name ?? job.id
    }

    var subtitle: String {
        var parts: [String] = []
        if let app = job.specification?.application {
            if let name = app.name { parts.append(name) }
            if let version = app.version { parts.append(version) }
        }
        if let product = job.specification?.product, let category = product.category {
            parts.append(category)
        }
        return parts.joined(separator: " · ")
    }

    var utilizationSupported: Bool {
        guard let buckets = job.status?.resolvedSupport?.support else { return false }
        for bucket in [buckets.docker, buckets.native, buckets.virtualMachine] {
            if bucket?.utilization == true { return true }
        }
        return false
    }

    /// States a job never leaves once reached.
    static let terminalStates: Set<String> = ["SUCCESS", "FAILURE", "EXPIRED"]

    var cpuPercent: Double? {
        guard let used = utilization?.usedCapacity?.cpu, let cap = utilization?.capacity?.cpu, cap > 0 else { return nil }
        return min(100, max(0, used / cap * 100))
    }

    var memoryPercent: Double? {
        guard let used = utilization?.usedCapacity?.memory, let cap = utilization?.capacity?.memory, cap > 0 else { return nil }
        return min(100, max(0, used / cap * 100))
    }
}

/// Polls the backend and publishes the dashboard state. The polling loop,
/// refresh handling and history buffer are the Swift equivalents of the CLI's
/// `rpc.Client` + the web UI's utilization polling.
@MainActor
final class MonitorModel: ObservableObject {
    @Published var jobs: [JobRow] = []
    @Published var projects: [UCloudProject] = []
    @Published var selectedProjectId: String?
    @Published var userFilter: UserFilter
    @Published var users: [String] = []
    @Published var featuredJobId: String?
    @Published var vizCharts: [VizChart] = []
    @Published var vizLabels: [VizLabel] = []
    @Published var vizKv: [String: String] = [:]
    @Published var vizConnected = false
    @Published var vizSelectedTab: String?
    @Published private(set) var lastSnapshot: WidgetSnapshot?
    @Published var lastError: String?
    @Published var lastUpdated: Date?
    @Published var isRefreshing = false
    @Published var menuLabel = "⚡ …"
    @Published var environmentURL: String?
    @Published var username: String?
    @Published var needsRelogin = false
    /// Parsed state of status.cloud.sdu.dk — nil until the first fetch
    /// (or until the page becomes unrecognizable).
    @Published private(set) var statusPage: StatusSnapshot?
    /// QA hook (`--debug-settings` / `--debug-status`, pairs with
    /// `--debug-popover`): the popover opens this sheet by itself after
    /// appearing, so its look can be screenshotted without a click.
    @Published var debugOpenSheet: String?

    /// Onboarding: the bundled `ucloud connect` browser login, run as a
    /// child process. `connectPhase` mirrors the flow's phase for the views.
    let connect = ConnectFlow()
    @Published var connectPhase: ConnectFlow.Phase = .idle

    var pollInterval: Double {
        get { UserDefaults.standard.object(forKey: "pollInterval") as? Double ?? 5 }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "pollInterval")
        }
    }

    private var history: [String: [Double]] = [:]
    private let client = ApiClient()
    private var loopTask: Task<Void, Never>?
    private var autoSelectAttempted = false
    private var defaultScopeApplied = false
    /// Demo mode (`--demo`): the fabricated scope/filter is applied once.
    private var demoScopeApplied = false
    private var vizStream: VizStream?

    // MARK: Widget feed
    //
    // The widgets are configured from the app (a star per widget size) or —
    // as a fallback — per instance via Edit Widget. They need data that is
    // independent of the popover's scope: a starred job in another project
    // must still show up. `widgetRows` carries the user's jobs across ALL
    // projects (swept at a slower cadence; reused from the poll when the
    // app is already in "Everything" scope), and each starred/pinned job
    // gets its own follow stream so its charts are really its own.

    /// The user's jobs across every project — the widget's data set.
    private var widgetRows: [JobRow] = []
    private var lastWidgetSweep = Date.distantPast
    /// The one starred job id — featured in EVERY widget size. nil when
    /// nothing is starred.
    private var widgetStarJobId: String?
    /// Widget-size → chart tab, last tapped in that widget's pills.
    private var widgetTabs: [String: String] = [:]
    /// Widget-size → Edit-Widget pin (job, project), as reported by the
    /// extension. Stars beat pins; both beat the app's selection.
    private var widgetPins: [String: (job: String?, project: String?)] = [:]
    /// One follow stream per job the widgets need live charts for.
    private var widgetStreams: [String: VizStream] = [:]
    private var widgetChartsByJob: [String: [VizChart]] = [:]

    static let widgetSizes = ["small", "medium", "large"]

    /// Stars a job as THE widget job — it becomes the featured job of every
    /// widget size (each size keeps its own chart pick via its pills).
    /// Clicking the starred job's star again clears it. Unlike the
    /// Edit-Widget sheet this is instant: the next snapshot push carries it,
    /// no picker roundtrip involved.
    func toggleWidgetStar(jobId: String) {
        objectWillChange.send()
        if widgetStarJobId == jobId {
            widgetStarJobId = nil
            if !DemoData.isActive {
                UserDefaults.standard.removeObject(forKey: "widgetStar")
            }
        } else {
            widgetStarJobId = jobId
            if !DemoData.isActive {
                UserDefaults.standard.set(jobId, forKey: "widgetStar")
                // Retire the per-size keys of earlier builds — the star is
                // global now.
                for size in Self.widgetSizes {
                    UserDefaults.standard.removeObject(forKey: "widgetStar.\(size)")
                }
            }
        }
        mlog("widget star → \(jobId)")
        lastWidgetReload = .distantPast
        syncWidgetStreams()
        publishWidgetSnapshot()
    }

    /// Whether this job carries the one widget star.
    func isWidgetStarred(jobId: String) -> Bool { widgetStarJobId == jobId }

    // MARK: Job guard (auto-stop idle jobs + finish notifications)

    /// CPU use below this fraction of the allocated cores counts as idle.
    private static let idleCpuFraction: Double = 0.05
    /// GPU utilization below this percent counts as idle.
    private static let idleGpuPercent: Double = 5

    /// Idle minutes before an own job on a *GPU* machine is stopped — 0 is
    /// Off, an explicit setting. Migrates the v0.2 `autoStopIdleGPUs`
    /// toggle (which meant "15 fixed minutes") on first read.
    var autoStopGpuMinutes: Int {
        get { Self.loadMinutes("autoStopGpuMinutes", legacyToggle: "autoStopIdleGPUs") }
        set {
            objectWillChange.send()
            Self.storeMinutes(newValue, key: "autoStopGpuMinutes", legacyToggle: "autoStopIdleGPUs")
            if newValue > 0 { Notifier.ensureAuthorization() }
            idleSince.removeAll()
        }
    }

    /// Idle minutes before an own job on a *CPU* machine is stopped —
    /// independent of the GPU rule; 0 is Off.
    var autoStopCpuMinutes: Int {
        get { Self.loadMinutes("autoStopCpuMinutes", legacyToggle: nil) }
        set {
            objectWillChange.send()
            Self.storeMinutes(newValue, key: "autoStopCpuMinutes", legacyToggle: nil)
            if newValue > 0 { Notifier.ensureAuthorization() }
            idleSince.removeAll()
        }
    }

    private static func loadMinutes(_ key: String, legacyToggle: String?) -> Int {
        if let stored = UserDefaults.standard.object(forKey: key) as? Int { return stored }
        // First read after the upgrade: carry the old toggle over, so the
        // behaviour the user picked keeps working. (The toggle is kept in
        // sync by storeMinutes, so this stays idempotent.)
        let carriedOver = legacyToggle != nil
            && UserDefaults.standard.object(forKey: legacyToggle!) as? Bool == true
        let minutes = carriedOver ? 15 : 0
        UserDefaults.standard.set(minutes, forKey: key)
        return minutes
    }

    private static func storeMinutes(_ value: Int, key: String, legacyToggle: String?) {
        UserDefaults.standard.set(value, forKey: key)
        if let legacyToggle {
            // Keep the v0.2 toggle in step so a downgrade keeps its meaning.
            UserDefaults.standard.set(value > 0, forKey: legacyToggle)
        }
    }

    var jobNotifications: Bool {
        get { UserDefaults.standard.object(forKey: "jobNotifications") as? Bool ?? true }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "jobNotifications")
            if newValue { Notifier.ensureAuthorization() }
        }
    }

    /// Which browser opens UCloud links — "system" (let macOS pick, the
    /// default) or the bundle id of a browser chosen in settings. Read
    /// directly by WebOpener so every open path honors it.
    var preferredBrowser: String {
        get { UserDefaults.standard.string(forKey: "preferredBrowser") ?? "system" }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: "preferredBrowser")
        }
    }

    /// jobId → the first moment the job was observed idle (my GPU jobs only).
    private var idleSince: [String: Date] = [:]

    /// jobId → the latest utilization sample from the rotating follow
    /// stream, feeding the idle guard on deployments where
    /// `jobs.retrieveUtilization` answers 404 (production cloud.sdu.dk).
    private struct VitalsSample {
        var cpuUsedPercent: Double?   // aggregate CPU, % of one core
        var cpuCores: Double?         // allocated cores (the CPU chart's y-max / 100)
        var gpuPercent: Double?       // busiest GPU device, 0–100
        var at: Date                  // the newest row's own timestamp
    }
    private var vitals: [String: VitalsSample] = [:]
    private var vitalsStream: VizStream?
    private var vitalsRotatedAt = Date.distantPast

    // MARK: Status page (status.cloud.sdu.dk)
    private var lastStatusFetch = Date.distantPast
    /// jobId → last state seen, for finish notifications.
    private var lastStates: [String: String] = [:]
    /// jobId → (title, isMine) of jobs last seen running or queued, so a job
    /// that simply drops off the list still gets its "finished" notice.
    private var lastSeenRunning: [String: (title: String, mine: Bool)] = [:]
    private var lastScopeKey: String?

    private func isGpuMachine(_ row: JobRow) -> Bool {
        // SDU's GPU products are named "gpu-nvidia-…"; machine categories
        // without "gpu" (u1-standard etc.) never qualify.
        (row.job.specification?.product?.category ?? "").lowercased().contains("gpu")
    }

    /// Is the job idle right now? `nil` = no usable sample this cycle —
    /// decide nothing on missing data (never stop on an absent reading).
    /// GPU/GPU-memory counters are deliberately *not* activity on their
    /// own: a parked model in VRAM is exactly the idle burn this guard
    /// exists to catch. A job counts as idle only when nothing is working:
    /// on GPU machines both the GPU and the CPU must be quiet (either
    /// alone decides when the other has no reading).
    private func idleVerdict(_ row: JobRow) -> Bool? {
        let cpuActive = cpuActiveSignal(row)
        guard isGpuMachine(row) else { return cpuActive.map { !$0 } }
        if let gpuActive = gpuActiveSignal(row) {
            return !(gpuActive && (cpuActive ?? true))
        }
        return cpuActive.map { !$0 }
    }

    /// CPU activity from the backend utilization endpoint where it answers
    /// (dev), else from the rotating follow stream's CPU chart.
    private func cpuActiveSignal(_ row: JobRow) -> Bool? {
        if let utilization = row.utilization {
            guard let used = utilization.usedCapacity?.cpu else { return nil }
            if let cap = utilization.capacity?.cpu, cap > 0 {
                return used / cap >= Self.idleCpuFraction
            }
            return used >= 0.1 // cores, when the capacity is unknown
        }
        guard let sample = freshVitals(row.id) else { return nil }
        if let cores = sample.cpuCores, cores > 0, let used = sample.cpuUsedPercent {
            return used / (cores * 100) >= Self.idleCpuFraction
        }
        guard let used = sample.cpuUsedPercent else { return nil }
        return used / 100 >= 0.1 // cores, when the chart carries no y-max
    }

    /// GPU activity from the follow stream's "GPU utilization" chart
    /// (per-device series, 0–100 each) — the busiest device decides.
    private func gpuActiveSignal(_ row: JobRow) -> Bool? {
        guard let sample = freshVitals(row.id), let gpu = sample.gpuPercent else { return nil }
        return gpu >= Self.idleGpuPercent
    }

    /// A vitals sample is usable while its newest row is younger than this.
    private func freshVitals(_ jobId: String) -> VitalsSample? {
        guard let sample = vitals[jobId],
              Date().timeIntervalSince(sample.at) < 10 * 60 else { return nil }
        return sample
    }

    /// Runs every poll on the *unfiltered* job list, so the guard protects
    /// the user's jobs even while the popover shows someone else's.
    /// Returns the ids terminated here, to vanish from this cycle's list.
    private func runJobGuard(rows: [JobRow], base: String, token: String) async -> Set<String> {
        var stopped: Set<String> = []

        // --- auto-stop idle jobs the user started ---
        // Two independent rules: idle minutes for GPU machines and for CPU
        // machines, each 0 = Off. Runs on the freshest signal available —
        // the utilization endpoint where it works, otherwise the rotating
        // follow stream.
        if autoStopGpuMinutes > 0 || autoStopCpuMinutes > 0 {
            for row in rows where row.isMine && row.isRunning {
                let minutes = isGpuMachine(row) ? autoStopGpuMinutes : autoStopCpuMinutes
                guard minutes > 0 else { continue }
                switch idleVerdict(row) {
                case .some(true):
                    idleSince[row.id] = nil
                case .some(false):
                    let since = idleSince[row.id] ?? Date()
                    idleSince[row.id] = since
                    if Date().timeIntervalSince(since) >= Double(minutes) * 60 {
                        do {
                            try await client.terminateJob(
                                base: base, token: token, jobId: row.id, project: row.projectId)
                            idleSince[row.id] = nil
                            stopped.insert(row.id)
                            Notifier.post(
                                identifier: "ucloud-autostop-\(row.id)",
                                title: "Auto-stopped \(row.title)",
                                body: "Idle for \(minutes) minutes — stopped to save allocation.")
                            mlog("auto-stop: terminated idle \(isGpuMachine(row) ? "GPU" : "CPU") job \(row.id) (\(row.title))")
                        } catch {
                            // The idle clock keeps running; retry next poll.
                            mlog("auto-stop: terminate failed for \(row.id): \(error)")
                        }
                    }
                case .none:
                    break
                }
            }
        }
        let running = Set(rows.filter { $0.isRunning }.map { $0.id })
        idleSince = idleSince.filter { running.contains($0.key) }
        vitals = vitals.filter { running.contains($0.key) }

        // --- finish notifications for the user's own jobs ---
        if jobNotifications {
            let present = Set(rows.map { $0.id })
            let scopeKey = selectedProjectId ?? "personal"
            let scopeChanged = scopeKey != lastScopeKey
            lastScopeKey = scopeKey

            for row in rows {
                if let previous = lastStates[row.id], previous == "RUNNING",
                   JobRow.terminalStates.contains(row.state), row.isMine {
                    Notifier.post(
                        identifier: "ucloud-finished-\(row.id)",
                        title: "Job finished: \(row.title)",
                        body: "Ended as \(row.state.lowercased()).")
                }
                lastStates[row.id] = row.state
                if row.isRunning || row.state == "IN_QUEUE" {
                    lastSeenRunning[row.id] = (row.title, row.isMine)
                }
            }

            // A running job that dropped off the list (same scope as before)
            // has ended — the backend only lists RUNNING and IN_QUEUE here.
            if !scopeChanged {
                // Collect first: mutating a dictionary during enumeration traps.
                let vanished = lastSeenRunning.filter { !present.contains($0.key) }
                for (id, info) in vanished {
                    if info.mine {
                        Notifier.post(
                            identifier: "ucloud-finished-\(id)",
                            title: "Job finished: \(info.title)",
                            body: "It is no longer running.")
                    }
                    lastSeenRunning.removeValue(forKey: id)
                    lastStates.removeValue(forKey: id)
                }
            }
            lastSeenRunning = lastSeenRunning.filter { present.contains($0.key) }
            lastStates = lastStates.filter { present.contains($0.key) }
        }

        return stopped
    }

    // MARK: Vitals for every own job (auto-stop feed)

    /// One follow stream, rotating across the user's own running jobs.
    /// Production cloud.sdu.dk answers `jobs.retrieveUtilization` with 404,
    /// so the stream — the same one the web app's utilization tab uses — is
    /// the only live per-job vitals. Rows arrive ~3×/s with a short backlog
    /// replay on connect, so one poll cycle of dwell is plenty; the stream
    /// only runs while an auto-stop rule is enabled.
    private func syncVitalsStream(rows: [JobRow]) {
        guard autoStopGpuMinutes > 0 || autoStopCpuMinutes > 0, !DemoData.isActive else {
            vitalsStream?.stop()
            vitalsStream = nil
            return
        }
        let candidates = rows.filter { $0.isMine && $0.isRunning }
        guard !candidates.isEmpty else {
            vitalsStream?.stop()
            vitalsStream = nil
            return
        }
        let currentId = vitalsStream?.jobId
        let staying = currentId.map { id in candidates.contains { $0.id == id } } ?? false
        // Keep the current stream for at least 45 s so its samples settle
        // before moving on to the next job.
        if staying, Date().timeIntervalSince(vitalsRotatedAt) < 45 { return }

        let start = staying
            ? ((candidates.firstIndex { $0.id == currentId } ?? -1) + 1)
            : 0
        let target = candidates[start % candidates.count]
        if staying, target.id == currentId {
            // The rotation wrapped back onto the same job (the common
            // one-own-job case) — keep the established stream instead of
            // churning the connection.
            vitalsRotatedAt = Date()
            return
        }
        vitalsStream?.stop()
        vitalsStream = nil
        let projectForStream = target.projectId
        mlog("vitals: following job \(target.id) (\(target.title))")
        let client = client
        let stream = VizStream(jobId: target.id, projectId: projectForStream) {
            guard let config = ConfigStore.load(),
                  let base = config.baseURL,
                  let refresh = config.refreshToken else { return nil }
            guard let token = try? await client.currentToken(base: base, refreshToken: refresh) else { return nil }
            return (base, token, projectForStream)
        }
        stream.onUpdate = { [weak self] in self?.vitalsDidUpdate() }
        vitalsStream = stream
        vitalsRotatedAt = Date()
        stream.start()
    }

    /// Latest CPU/GPU reading from the rotating stream. Charts are matched
    /// by the ids the provider emits (`cpu`, `gpu-util`), with the web
    /// app's tab names as fallback. The row timestamp (column 0, ms) is the
    /// sample's clock, so a backlog replay never reads as fresh data.
    private func vitalsDidUpdate() {
        guard let stream = vitalsStream else { return }
        var cpuUsed: Double?
        var cpuCores: Double?
        var gpu: Double?
        var newest = 0.0
        for chart in stream.charts where chart.channel == "utilization-data" {
            if chart.id == "cpu" || chart.tab == "CPU utilization" {
                cpuUsed = chart.current.first ?? nil
                cpuCores = (chart.yMaximum ?? 0) / 100
            } else if chart.id == "gpu-util" || chart.tab == "GPU utilization" {
                let values = chart.current.compactMap { $0 }
                if !values.isEmpty { gpu = values.max() }
            }
            for last in chart.data.compactMap({ $0.last }) {
                newest = max(newest, last.t)
            }
        }
        guard newest > 0 else { return }
        let sample = VitalsSample(
            cpuUsedPercent: cpuUsed,
            cpuCores: cpuCores,
            gpuPercent: gpu,
            at: Date(timeIntervalSince1970: newest / 1000))
        if vitals[stream.jobId] == nil {
            // One line per job acquisition — enough to watch the rotation.
            let cpu = cpuUsed.map { String(format: "%.0f", $0) } ?? "?"
            let cores = cpuCores.map { String(format: "%.0f", $0) } ?? "?"
            let gpuText = gpu.map { String(format: "%.0f", $0) } ?? "none"
            mlog("vitals: sample \(stream.jobId): cpu \(cpu)% of \(cores) cores, gpu \(gpuText)%")
        }
        vitals[stream.jobId] = sample
    }

    // MARK: Status page (status.cloud.sdu.dk)

    /// Fetches and parses the eScience status page at most every 5 minutes,
    /// publishes it for the popover strip and posts a notification when the
    /// structural state changes (banner level, service levels, events).
    private func refreshStatusPageIfNeeded() async {
        guard !DemoData.isActive else { return }
        guard Date().timeIntervalSince(lastStatusFetch) >= 5 * 60 else { return }
        lastStatusFetch = Date()
        guard let snapshot = await StatusPage.fetch() else { return }
        let previous = statusPage ?? StatusStore.loadSaved()
        statusPage = snapshot
        StatusStore.save(snapshot)
        mlog("status: fetched banner=\(snapshot.bannerLevel) services=\(snapshot.services.count) ongoing=\(snapshot.ongoing.count) upcoming=\(snapshot.upcoming.count)")
        if let previous, previous.digest != snapshot.digest {
            let notice = snapshot.changeNotice(previousHealthy: previous.isHealthy)
            Notifier.post(identifier: "ucloud-status", title: notice.title, body: notice.body)
            mlog("status: change → \(notice.title)")
        }
    }

    /// Select which running job's utilization stream to follow.
    func selectFeatured(id: String) {
        guard featuredJobId != id else { return }
        featuredJobId = id
        vizSelectedTab = nil
        // A user-initiated selection should reach the widget immediately
        // rather than waiting out the coalescing window.
        lastWidgetReload = .distantPast
        syncVizStream()
        publishWidgetSnapshot()
    }

    /// The widget's chart tab pills set the same selection the popover uses.
    func selectVizTab(_ tab: String) {
        guard vizCharts.contains(where: { $0.tab == tab }), vizSelectedTab != tab else { return }
        vizSelectedTab = tab
        // A user-initiated tab change should reach the widget immediately
        // rather than waiting out the coalescing window.
        lastWidgetReload = .distantPast
        publishWidgetSnapshot()
    }

    /// The widget taps through `ucloud-monitor://select/<job id>`,
    /// `ucloud-monitor://filter/cycle`, `ucloud-monitor://project/cycle` and
    /// `ucloud-monitor://tab/<tab>`.
    func handleWidgetURL(_ url: URL) {
        guard url.scheme == "ucloud-monitor" else { return }
        let action = url.host ?? ""
        let argument = url.pathComponents.filter { $0 != "/" }.first ?? ""
        switch action {
        case "select" where !argument.isEmpty:
            selectFeatured(id: argument)
        case "tab" where !argument.isEmpty:
            selectVizTab(argument)
        case "vscode" where !argument.isEmpty:
            // Same path the popover's "vscode" pill takes.
            if let row = jobs.first(where: { $0.id == argument }) {
                openJobInVSCode(row)
            }
        case "connect" where argument == "start":
            startConnect()
        case "connect" where argument == "cancel":
            cancelConnect()
        default:
            break
        }
    }

    /// Starts/stops the `jobs.follow` stream so exactly one running job is
    /// followed — the selected one, else the first (own runs sort first).
    private func syncVizStream() {
        // Demo mode: no WebSocket — the local generator fills the charts.
        if DemoData.isActive {
            syncDemoCharts()
            return
        }
        let runningIds = Set(jobs.filter { $0.isRunning }.map { $0.id })

        var desired = featuredJobId
        if desired == nil || !runningIds.contains(desired ?? "") {
            desired = jobs.first { $0.isRunning }?.id
            featuredJobId = desired
        }

        guard let jobId = desired, runningIds.contains(jobId) else {
            vizStream?.stop()
            vizStream = nil
            vizCharts = []
            vizLabels = []
            vizKv = [:]
            vizConnected = false
            return
        }

        if let stream = vizStream, stream.jobId == jobId { return }
        vizStream?.stop()

        // The job's own project scopes the stream (also correct in
        // all-projects mode, where `selectedProjectId` is the sentinel).
        let projectForStream = jobs.first { $0.id == jobId }?.projectId
        mlog("viz: following job \(jobId) project=\(projectForStream ?? "personal")")
        let client = client
        let stream = VizStream(jobId: jobId, projectId: projectForStream) {
            guard let config = ConfigStore.load(),
                  let base = config.baseURL,
                  let refresh = config.refreshToken else { return nil }
            guard let token = try? await client.currentToken(base: base, refreshToken: refresh) else { return nil }
            return (base, token, projectForStream)
        }
        stream.onUpdate = { [weak self] in self?.vizDidUpdate() }
        vizStream = stream
        vizCharts = []
        vizLabels = []
        vizKv = [:]
        stream.start()
    }

    private func vizDidUpdate() {
        guard let stream = vizStream else { return }
        vizCharts = stream.charts
        vizLabels = stream.labels
        vizKv = stream.kv
        vizConnected = stream.connected
        if let tab = vizSelectedTab, !vizCharts.contains(where: { $0.tab == tab }) {
            vizSelectedTab = nil
        }
        updateMenuLabel()
        publishWidgetSnapshot()
    }

    // MARK: WidgetKit snapshot
    //
    // The widget extension reads a compact snapshot file; the app is the
    // single live data source (polling + jobs.follow stream).

    private var lastWidgetReload = Date.distantPast

    /// Compact chart payloads for the widget's Stocks-style plot — the
    /// featured job's live stream, trimmed to the most recent samples.
    private var widgetCharts: [WidgetChartSnapshot] {
        vizCharts.prefix(6).map { widgetChart($0) }
    }

    /// The size's featured job as the app sees it: THE starred job —
    /// featured in every size, any owner — else its Edit-Widget pin, when
    /// that job still exists in the widget data set.
    private func featuredForSize(_ size: String, in pool: [JobRow]) -> String? {
        if let star = widgetStarJobId, pool.contains(where: { $0.id == star }) { return star }
        if let pin = widgetPins[size]?.job, pool.contains(where: { $0.id == pin }) { return pin }
        return nil
    }

    /// Live stream charts for a job — its own widget stream, or the app's
    /// stream when the job happens to be the popover's selection.
    private func liveCharts(jobId: String) -> [VizChart]? {
        if jobId == vizStream?.jobId, !vizCharts.isEmpty { return vizCharts }
        if let charts = widgetChartsByJob[jobId], !charts.isEmpty { return charts }
        return nil
    }

    private func widgetChart(_ chart: VizChart) -> WidgetChartSnapshot {
        WidgetChartSnapshot(
            tab: chart.tab,
            names: chart.series.map { $0.name },
            series: chart.data.map { $0.suffix(90).map(\.v) },
            current: chart.current,
            yUnit: chart.yUnit,
            yMaximum: chart.yMaximum,
            yMinimum: chart.yMinimum)
    }

    // MARK: Widget reports (Edit Widget pin + tapped chart pills)
    //
    // The extension reports over the loopback server: its Edit-Widget
    // choice, and which chart tab was just tapped in its pills (interactive
    // AppIntent — no app activation). Everything converges on a snapshot
    // push; repeated identical reports are cheap.

    func handleWidgetReport(projectId: String?, jobId: String?, size: String?, tab: String?) {
        guard let size, Self.widgetSizes.contains(size) else { return }
        if tab != nil {
            // A chart-pill tap in that widget: pin the tapped chart to this
            // widget size (it stops following the app's tab; nil tab would
            // mean "follow again", and the pills never send that).
            guard tab != widgetTabs[size] else { return }
            mlog("widget tab: \(size) → \(tab!)")
            widgetTabs[size] = tab
            if !DemoData.isActive {
                UserDefaults.standard.set(tab!, forKey: "widgetTab.\(size)")
            }
        } else {
            // An Edit-Widget report: this size's pin (job/project), or nils
            // when the widget went back to unconfigured.
            let current = widgetPins[size] ?? (nil, nil)
            guard current.job != jobId || current.project != projectId else { return }
            mlog("widget pin: \(size) job=\(jobId ?? "none") project=\(projectId ?? "any")")
            widgetPins[size] = (jobId, projectId)
            if !DemoData.isActive {
                if let jobId {
                    UserDefaults.standard.set(jobId, forKey: "widgetPin.\(size).job")
                } else {
                    UserDefaults.standard.removeObject(forKey: "widgetPin.\(size).job")
                }
                if let projectId {
                    UserDefaults.standard.set(projectId, forKey: "widgetPin.\(size).project")
                } else {
                    UserDefaults.standard.removeObject(forKey: "widgetPin.\(size).project")
                }
            }
        }
        lastWidgetReload = .distantPast
        syncWidgetStreams()
        publishWidgetSnapshot()
    }

    /// Starts/stops the widgets' follow streams so every starred or pinned
    /// RUNNING job has live charts (capped — three sizes' worth).
    private func syncWidgetStreams() {
        if DemoData.isActive { return }
        var wanted: [String] = widgetStarJobId.map { [$0] } ?? []
        wanted += Self.widgetSizes.compactMap { widgetPins[$0]?.job }

        var targets: [JobRow] = []
        for id in wanted where targets.count < 4 {
            if let row = widgetRows.first(where: { $0.id == id }), row.isRunning,
               !targets.contains(where: { $0.id == id }) {
                targets.append(row)
            }
        }

        let keep = Set(targets.map { $0.id })
        for (id, stream) in widgetStreams where !keep.contains(id) {
            stream.stop()
            widgetStreams[id] = nil
            widgetChartsByJob[id] = nil
        }
        for row in targets where widgetStreams[row.id] == nil {
            let client = self.client
            let jobId = row.id
            let projectId = row.projectId
            let stream = VizStream(jobId: jobId, projectId: projectId) {
                guard let config = ConfigStore.load(),
                      let base = config.baseURL,
                      let refresh = config.refreshToken else { return nil }
                guard let token = try? await client.currentToken(base: base, refreshToken: refresh) else { return nil }
                return (base, token, projectId)
            }
            stream.onUpdate = { [weak self] in self?.widgetVizDidUpdate(jobId: jobId) }
            widgetStreams[jobId] = stream
            widgetChartsByJob[jobId] = []
            stream.start()
        }
    }

    private func widgetVizDidUpdate(jobId: String) {
        guard let stream = widgetStreams[jobId] else { return }
        widgetChartsByJob[jobId] = stream.charts
        publishWidgetSnapshot()
    }

    /// The widget's data set: the user's jobs across every project. In
    /// "Everything" scope the poll already fetched exactly that; otherwise
    /// the sweep runs at most once a minute on top of the scope's own fetch.
    private func refreshWidgetRows(base: String, token: String) async {
        if DemoData.isActive { return }
        if selectedProjectId == Scope.allProjects.rawValue {
            widgetRows = jobs
            syncWidgetStreams()
            return
        }
        guard Date().timeIntervalSince(lastWidgetSweep) >= 60 else { return }
        lastWidgetSweep = Date()

        let client = self.client
        let username = self.username
        var pairs: [(job: Job, projectTitle: String?)] = []
        do {
            try await withThrowingTaskGroup(of: [(job: Job, projectTitle: String?)].self) { group in
                for project in projects {
                    let projectId = project.id
                    let projectTitle = project.title
                    group.addTask {
                        do {
                            var pairs: [(job: Job, projectTitle: String?)] = []
                            for state in ["RUNNING", "IN_QUEUE"] {
                                let jobs = try await client.browseJobs(
                                    base: base, token: token, state: state, project: projectId)
                                pairs += jobs.map { (job: $0, projectTitle: projectTitle) }
                            }
                            return pairs
                        } catch {
                            return []
                        }
                    }
                }
                // The personal workspace is not a project — sweep it too.
                group.addTask {
                    do {
                        var pairs: [(job: Job, projectTitle: String?)] = []
                        for state in ["RUNNING", "IN_QUEUE"] {
                            let jobs = try await client.browseJobs(
                                base: base, token: token, state: state, project: nil)
                            pairs += jobs.map { (job: $0, projectTitle: "Personal") }
                        }
                        return pairs
                    } catch {
                        return []
                    }
                }
                for try await part in group {
                    pairs += part
                }
            }
        } catch {
            return // keep the last good widget rows
        }
        widgetRows = pairs.map { entry in
            JobRow(
                job: entry.job, utilization: nil, utilizationUnsupported: false,
                projectTitle: entry.projectTitle,
                isMine: (entry.job.owner?.createdBy ?? "") == username && username != nil)
        }
        mlog("widget sweep: \(widgetRows.count) jobs, mine=\(widgetRows.filter { $0.isMine }.count)")
        // A starred or pinned job may have just appeared (started since the
        // last sweep).
        syncWidgetStreams()
    }

    private func publishWidgetSnapshot() {
        // The widgets are glanceables configured from the app: the starred
        // job — anyone visible, not necessarily the user's own — is the
        // featured job of every size (with its own telemetry stream), and
        // the user's own jobs fill the rest of the list. Their data set is
        // all jobs across ALL projects — never the popover's project scope
        // or people filter.
        let base = DemoData.isActive || widgetRows.isEmpty ? jobs : widgetRows
        let myRows = base.filter { $0.isMine }
        // A starred job that isn't the user's rides along next to their
        // own — the widget must be able to resolve it.
        let pool: [JobRow]
        if let star = widgetStarJobId, let row = base.first(where: { $0.id == star }), !row.isMine {
            pool = myRows + [row]
        } else {
            pool = myRows
        }
        let defaultFeatured: String? = myRows.contains(where: { $0.id == featuredJobId }) ? featuredJobId : nil

        // Live charts per streamed job — the popover's selection plus every
        // starred/pinned job the widgets feature.
        var chartsByJob: [String: [WidgetChartSnapshot]] = [:]
        if let id = vizStream?.jobId, !vizCharts.isEmpty {
            chartsByJob[id] = Array(vizCharts.prefix(6)).map { widgetChart($0) }
        }
        for (id, charts) in widgetChartsByJob where !charts.isEmpty {
            chartsByJob[id] = Array(charts.prefix(6)).map { widgetChart($0) }
        }

        var snapshot = WidgetSnapshot(
            updatedAt: Date().timeIntervalSince1970,
            environment: environmentURL,
            username: username,
            featuredId: defaultFeatured,
            featuredStar: featuredForSize("small", in: pool),
            jobs: [],
            charts: defaultFeatured.flatMap { chartsByJob[$0] } ?? [],
            selectedTab: vizSelectedTab)
        snapshot.chartsByJob = chartsByJob
        snapshot.selectedTabSmall = widgetTabs["small"]
        snapshot.selectedTabMedium = widgetTabs["medium"]
        snapshot.selectedTabLarge = widgetTabs["large"]

        for row in pool {
            var job = WidgetJobSnapshot(
                id: row.id,
                title: row.title,
                project: row.projectTitle,
                state: row.state,
                isMine: row.isMine,
                owner: row.owner,
                expiresAt: row.job.status?.expiresAt,
                cpuPercent: nil, gpuPercent: nil,
                memUsed: nil, memTotal: nil, vramUsed: nil, vramTotal: nil,
                netIn: nil, netOut: nil,
                cpuSeries: history[row.id] ?? [],
                gpuSeries: [],
                projectId: row.projectId)

            if let live = liveCharts(jobId: row.id) {
                enrichFromStream(&job, charts: live)
            } else if let utilization = row.utilization {
                job.cpuPercent = row.cpuPercent
                job.memUsed = utilization.usedCapacity?.memory
                job.memTotal = utilization.capacity?.memory
                job.gpuPercent = gpuPercent(utilization)
            }

            snapshot.jobs.append(job)
        }

        lastSnapshot = snapshot
        SnapshotStore.write(snapshot)

        // The Edit-Widget pickers read this over the loopback server.
        let options = WidgetOptions(
            jobs: snapshot.jobs.map { row in
                WidgetOptionItem(
                    id: row.id,
                    title: row.title,
                    detail: [row.project, row.state.lowercased().replacingOccurrences(of: "_", with: " ")]
                        .compactMap { $0 }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · "))
            },
            projects: projects.map { project in
                WidgetOptionItem(id: project.id, title: project.title ?? project.id, detail: nil)
            })
        if let data = try? JSONEncoder().encode(options) {
            try? data.write(to: SnapshotStore.optionsURL, options: .atomic)
        }
        nudgeWidgetKit()
    }

    private func enrichFromStream(_ job: inout WidgetJobSnapshot, charts: [VizChart]) {
        for chart in charts {
            let lower = chart.tab.lowercased()
            let current = chart.current.first ?? nil

            if lower.contains("cpu") {
                if let value = current, let maximum = chart.yMaximum, maximum > 0 {
                    job.cpuPercent = value / maximum * 100
                    job.cpuSeries = chart.data.first.map { series in
                        series.suffix(60).map { sample in
                            min(100, max(0, sample.v / maximum * 100))
                        }
                    } ?? job.cpuSeries
                }
            } else if lower.contains("gpu memory") {
                job.vramUsed = current
                job.vramTotal = chart.yMaximum
            } else if lower.contains("gpu") {
                if let value = current, let maximum = chart.yMaximum, maximum > 0 {
                    job.gpuPercent = value / maximum * 100
                    job.gpuSeries = chart.data.first.map { series in
                        series.suffix(60).map { sample in
                            min(100, max(0, sample.v / maximum * 100))
                        }
                    } ?? job.gpuSeries
                }
            } else if lower.contains("network") {
                job.netIn = chart.current.count > 0 ? chart.current[0] : nil
                job.netOut = chart.current.count > 1 ? chart.current[1] : nil
                // Normalized against the window's own peak — network has no
                // fixed hardware maximum to scale against.
                if let series = chart.data.first {
                    let window = series.suffix(60).map { $0.v }
                    let peak = max(window.max() ?? 0, 1024)
                    job.netSeries = window.map { min(100, max(0, $0 / peak * 100)) }
                }
            } else if lower.contains("memory") {
                job.memUsed = current
                job.memTotal = chart.yMaximum
                if let value = current, let maximum = chart.yMaximum, maximum > 0 {
                    job.memSeries = chart.data.first.map { series in
                        series.suffix(60).map { sample in
                            min(100, max(0, sample.v / maximum * 100))
                        }
                    } ?? []
                }
            }
        }
    }

    private func gpuPercent(_ utilization: Utilization) -> Double? {
        guard let used = utilization.usedCapacity?.gpu, let cap = utilization.capacity?.gpu, cap > 0 else { return nil }
        return used / cap * 100
    }

    private func nudgeWidgetKit() {
        // WidgetKit coalesces and budgets reloads on its own, so asking
        // more often than this is pointless — but our own throttle should
        // stay near the system's floor (~5 s while the widget is visible)
        // rather than stacking 12 s of our own on top of it.
        let now = Date()
        guard now.timeIntervalSince(lastWidgetReload) >= 5 else { return }
        lastWidgetReload = now
        WidgetCenter.shared.reloadTimelines(ofKind: "UCloudJobs")
    }

    init() {
        // Serves the widget snapshot to the (sandboxed) widget extension
        // over 127.0.0.1 — the only channel it can read on current macOS.
        // Demo instances stay out of the way of the real widgets.
        WidgetSnapshotServer.start(enabled: !DemoData.isActive)
        selectedProjectId = UserDefaults.standard.string(forKey: "selectedProjectId")
        // The last status-page reading seeds the popover strip before the
        // first fetch, and doubles as the change-detection baseline, so a
        // change while the app was closed still notifies.
        statusPage = StatusStore.loadSaved()
        let saved = UserDefaults.standard.string(forKey: "userFilter") ?? ""
        if saved.isEmpty {
            userFilter = .all
        } else if saved == "@me" {
            userFilter = .onlyMe
        } else {
            userFilter = .user(saved)
        }
        connect.onPhase = { [weak self] phase in
            guard let self else { return }
            self.connectPhase = phase
            if case .success = phase {
                // The token just landed in ~/.config/ucloud/config.yaml —
                // pick it up at once instead of waiting for the next poll.
                self.connectPhase = .idle
                self.refreshNow()
            }
        }
        // The extension also REPORTS its Edit-Widget choice and tapped
        // chart pills over the loopback channel, so the app can stream the
        // starred/pinned job's telemetry and remember per-size tabs.
        WidgetSnapshotServer.configHandler = { [weak self] project, job, size, tab in
            DispatchQueue.main.async {
                self?.handleWidgetReport(projectId: project, jobId: job, size: size, tab: tab)
            }
        }
        // The one widget star; earlier builds keyed it per widget size —
        // the starred job now features in every size, so any one of those
        // keys carries the migrating star.
        if let star = UserDefaults.standard.string(forKey: "widgetStar") {
            widgetStarJobId = star
        } else {
            widgetStarJobId = Self.widgetSizes
                .compactMap { UserDefaults.standard.string(forKey: "widgetStar.\($0)") }
                .first
        }
        for size in Self.widgetSizes {
            if let tab = UserDefaults.standard.string(forKey: "widgetTab.\(size)") {
                widgetTabs[size] = tab
            }
            widgetPins[size] = (
                UserDefaults.standard.string(forKey: "widgetPin.\(size).job"),
                UserDefaults.standard.string(forKey: "widgetPin.\(size).project"))
        }
    }

    var selectedProjectTitle: String {
        if selectedProjectId == Scope.allProjects.rawValue { return "Everything" }
        if let id = selectedProjectId, let project = projects.first(where: { $0.id == id }) {
            return project.title ?? id
        }
        if selectedProjectId != nil { return "Unknown project" }
        return "Personal workspace"
    }

    private enum Scope: String {
        case allProjects = "@all-projects"
    }

    var knownUsers: [String] { users }

    func selectUser(_ filter: UserFilter) {
        userFilter = filter
        // Demo mode never persists: the user's real filter stays untouched.
        if !DemoData.isActive {
            switch filter {
            case .all: UserDefaults.standard.set("", forKey: "userFilter")
            case .onlyMe: UserDefaults.standard.set("@me", forKey: "userFilter")
            case .user(let name): UserDefaults.standard.set(name, forKey: "userFilter")
            }
        }
        objectWillChange.send()
    }

    func matchesUserFilter(_ row: JobRow, username: String?) -> Bool {
        switch userFilter {
        case .all: return true
        case .onlyMe:
            guard let username = username, !username.isEmpty else { return true }
            return row.owner == username
        case .user(let name): return row.owner == name
        }
    }

    func selectProject(id: String?) {
        applyProjectSelection(id: id)
        refreshNow()
    }

    private func applyProjectSelection(id: String?) {
        selectedProjectId = id
        // Demo mode never persists: the user's real scope stays untouched.
        guard !DemoData.isActive else { return }
        if let id = id {
            UserDefaults.standard.set(id, forKey: "selectedProjectId")
        } else {
            UserDefaults.standard.removeObject(forKey: "selectedProjectId")
        }
    }

    func start() {
        guard loopTask == nil else { return }
        mlog("start: poll loop begins")
        if autoStopGpuMinutes > 0 || autoStopCpuMinutes > 0 || jobNotifications {
            Notifier.ensureAuthorization()
        }
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                let interval = self?.pollInterval ?? 5
                try? await Task.sleep(nanoseconds: UInt64(max(2, interval) * 1_000_000_000))
            }
        }
    }

    var cpuHistory: [String: [Double]] { history }

    func poll() async {
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            try await pollOnce()
        } catch let error as UCloudApiError where error.status == 401 {
            do {
                try await pollOnce(forceRefresh: true)
            } catch {
                fail(with: error)
            }
        } catch {
            fail(with: error)
        }
    }

    private func pollOnce(forceRefresh: Bool = false) async throws {
        // Demo mode (`--demo`): serve the fabricated fixture set instead of
        // the backend — same pipeline, zero network.
        if DemoData.isActive {
            applyDemoData()
            return
        }
        // The status page is independent of the backend session; fetch it
        // alongside the job polls on its own slower cadence.
        Task { await refreshStatusPageIfNeeded() }
        guard let config = ConfigStore.load(), let base = config.baseURL else {
            mlog("poll: no CLI config at ~/.config/ucloud/config.yaml")
            jobs = []
            lastError = "No UCloud CLI config found at ~/.config/ucloud/config.yaml.\nRun `ucloud connect` in a terminal."
            needsRelogin = true
            environmentURL = nil
            username = nil
            updateMenuLabel()
            return
        }
        mlog("poll: base=\(base) scope=\(selectedProjectId ?? "personal")")

        // A browser-login token is bound to one server (see the cli-web-login
        // branch of ucloud-cli): never send it anywhere else.
        if let bound = config.tokenServer, !bound.isEmpty, bound != base {
            jobs = []
            lastError = "The stored login belongs to \(bound), but the active environment is \(base).\nRun `ucloud connect` again."
            needsRelogin = true
            environmentURL = base
            username = config.username
            updateMenuLabel()
            return
        }

        guard let refreshToken = config.refreshToken, !refreshToken.isEmpty else {
            jobs = []
            lastError = "Not logged in. Run `ucloud connect` in a terminal."
            needsRelogin = true
            environmentURL = base
            username = config.username
            updateMenuLabel()
            return
        }

        environmentURL = base
        username = config.username
        needsRelogin = false

        let token = forceRefresh
            ? try await client.forceRefresh(base: base, refreshToken: refreshToken)
            : try await client.currentToken(base: base, refreshToken: refreshToken)

        projects = try await client.browseProjects(base: base, token: token)
        mlog("poll: projects=\(projects.count)")
        autoSelectProject(from: config)

        var fetched: [(job: Job, projectTitle: String?)] = []
        if selectedProjectId == Scope.allProjects.rawValue {
            let projectList = projects
            let client = self.client
            var results: [(job: Job, projectTitle: String?)] = []
            try await withThrowingTaskGroup(of: [(job: Job, projectTitle: String?)].self) { group in
                for project in projectList {
                    group.addTask {
                        do {
                            var pairs: [(job: Job, projectTitle: String?)] = []
                            for state in ["RUNNING", "IN_QUEUE"] {
                                let jobs = try await client.browseJobs(
                                    base: base, token: token, state: state, project: project.id)
                                pairs += jobs.map { (job: $0, projectTitle: project.title) }
                            }
                            return pairs
                        } catch let error as UCloudApiError where error.status == 401 {
                            throw error
                        } catch {
                            return []
                        }
                    }
                }
                // The personal workspace is not a project — sweep it too so
                // the "Everything" scope really is everything.
                group.addTask {
                    do {
                        var pairs: [(job: Job, projectTitle: String?)] = []
                        for state in ["RUNNING", "IN_QUEUE"] {
                            let jobs = try await client.browseJobs(
                                base: base, token: token, state: state, project: nil)
                            pairs += jobs.map { (job: $0, projectTitle: "Personal") }
                        }
                        return pairs
                    } catch let error as UCloudApiError where error.status == 401 {
                        throw error
                    } catch {
                        return []
                    }
                }
                for try await part in group {
                    results += part
                }
            }
            fetched = results
        } else {
            for state in ["RUNNING", "IN_QUEUE"] {
                let jobs = try await client.browseJobs(
                    base: base, token: token, state: state, project: selectedProjectId)
                fetched += jobs.map { (job: $0, projectTitle: nil) }
            }
        }

        var rows: [JobRow] = []
        for entry in fetched {
            let job = entry.job
            var row = JobRow(
                job: job, utilization: nil, utilizationUnsupported: false,
                projectTitle: entry.projectTitle,
                isMine: (job.owner?.createdBy ?? "") == username && username != nil)

            if job.status?.state == "RUNNING" && row.utilizationSupported {
                do {
                    let utilization = try await client.retrieveUtilization(
                        base: base, token: token, jobId: job.id, project: selectedProjectId == Scope.allProjects.rawValue ? nil : selectedProjectId)
                    row.utilization = utilization
                    appendHistory(jobId: job.id, utilization: utilization)
                } catch let error as UCloudApiError where error.status == 401 {
                    throw error
                } catch {
                    row.utilizationUnsupported = true
                }
            } else if job.status?.state == "RUNNING" {
                row.utilizationUnsupported = true
            }

            rows.append(row)
        }

        // Idle auto-stop + finish notifications run on the full list,
        // before the user filter narrows the view.
        syncVitalsStream(rows: rows)
        let stoppedIds = await runJobGuard(rows: rows, base: base, token: token)
        if !stoppedIds.isEmpty {
            rows.removeAll { stoppedIds.contains($0.id) }
        }

        users = Array(Set(rows.compactMap { $0.owner })).sorted()
        rows = rows.filter { matchesUserFilter($0, username: username) }
        mlog("poll: jobs=\(rows.count) mine=\(rows.filter { $0.isMine }.count)")

        // First poll: if the user has never picked a scope and the personal
        // workspace has nothing running, start on "All projects" — that is
        // where the action is for shared project work.
        if !defaultScopeApplied {
            defaultScopeApplied = true
            if UserDefaults.standard.object(forKey: "selectedProjectId") == nil
                && rows.isEmpty && !projects.isEmpty {
                applyProjectSelection(id: Scope.allProjects.rawValue)
                return try await pollOnce()
            }
        }

        // Own runs float to the top of every list view.
        rows.sort { lhs, rhs in
            if lhs.isMine != rhs.isMine { return lhs.isMine }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            let l = lhs.job.status?.startedAt ?? 0
            let r = rhs.job.status?.startedAt ?? 0
            return l > r
        }

        jobs = rows
        lastError = nil
        lastUpdated = Date()
        updateMenuLabel()
        await refreshWidgetRows(base: base, token: token)
        syncVizStream()
        publishWidgetSnapshot()
    }

    /// Follow the CLI's `ucloud workspace use` choice the first time we see it.
    private func autoSelectProject(from config: UCloudConfig) {
        guard !autoSelectAttempted else { return }
        autoSelectAttempted = true
        guard selectedProjectId == nil,
              let workspace = config.currentWorkspace, !workspace.isEmpty,
              let match = projects.first(where: {
                  ConfigStore.workspaceSlug($0.title ?? "") == workspace
                      || ($0.title ?? "").lowercased() == workspace.lowercased()
              }) else { return }
        applyProjectSelection(id: match.id)
    }

    private func appendHistory(jobId: String, utilization: Utilization) {
        var series = history[jobId] ?? []
        if let used = utilization.usedCapacity?.cpu, let capacity = utilization.capacity?.cpu, capacity > 0 {
            series.append(min(100, max(0, used / capacity * 100)))
        } else if let used = utilization.usedCapacity?.cpu {
            series.append(used)
        }
        if series.count > 120 { series.removeFirst(series.count - 120) }
        history[jobId] = series
    }

    private func fail(with error: Error) {
        if (error as? UCloudApiError)?.status == 401 {
            lastError = "Session expired. Run `ucloud connect` in a terminal to log in again."
            needsRelogin = true
        } else if let apiError = error as? UCloudApiError {
            lastError = apiError.message
        } else if error is DecodingError {
            lastError = "Could not parse the backend response."
        } else {
            lastError = "Cannot reach \(environmentURL ?? "the backend"): \(error.localizedDescription)"
        }
        updateMenuLabel()
    }

    private func updateMenuLabel() {
        let running = jobs.filter { $0.isRunning }
        var label = ""
        if needsRelogin {
            label = "⚡ off"
        } else if running.isEmpty {
            label = "⚡ 0"
        } else if let chart = vizCharts.first(where: { $0.tab.lowercased().contains("cpu") }),
                  let value = chart.current.first ?? nil,
                  let maximum = chart.yMaximum, maximum > 0 {
            label = "⚡ \(percentText(value / maximum * 100)) · \(running.count)"
        } else {
            let withUtilization = running.filter { $0.utilization != nil }
            var labeled = false
            if !withUtilization.isEmpty {
                let used = withUtilization.compactMap { $0.utilization?.usedCapacity?.cpu }.reduce(0, +)
                let capacity = withUtilization.compactMap { $0.utilization?.capacity?.cpu }.reduce(0, +)
                if capacity > 0 {
                    label = "⚡ \(percentText(used / capacity * 100)) · \(running.count)"
                    labeled = true
                }
            }
            if !labeled {
                label = "⚡ \(running.count)"
            }
        }
        // A live incident or a degraded service on the status page — an
        // upcoming maintenance window alone does not alarm the menu bar.
        if let status = statusPage, status.needsAttention {
            label += " ⚠"
        }
        menuLabel = label
    }

    func refreshNow() {
        Task { await poll() }
    }

    // MARK: Onboarding (bundled CLI sign-in)

    func startConnect() {
        mlog("connect: launching bundled CLI login")
        connect.start()
    }

    func cancelConnect() {
        connect.cancel()
    }

    func openWeb() {
        guard !DemoData.isActive else { return }
        if let base = environmentURL, let url = URL(string: base + "/app/jobs") {
            WebOpener.open(url)
        }
    }

    // MARK: Open in VS Code (Remote-SSH)

    private static let sshCommandRegex = try! NSRegularExpression(
        pattern: #"ssh\s+(\S+)@(\S+)(?:\s+-p\s+(\d+))?\s*$"#)

    /// Opens the job in VS Code over Remote-SSH — the popover's "vscode"
    /// pill. Remote-SSH needs a host alias, and the user's own `Host ucloud`
    /// entry in ~/.ssh/config (if present, with their identity/agent
    /// settings) is the one to use: its Port is pointed at the job's live
    /// endpoint, or the entry is created when missing. Then the `code` CLI
    /// opens a new window on `ssh-remote+ucloud`. Returns nil on success,
    /// otherwise a short failure reason for the pill's tooltip.
    @discardableResult
    func openJobInVSCode(_ row: JobRow) -> String? {
        // Demo mode: flash the pill, touch nothing (persistence guards are
        // the DemoData rule — ssh config and VS Code are real-world state).
        guard !DemoData.isActive else { return nil }
        guard let ssh = row.sshCommand else {
            return "This job has no SSH endpoint yet"
        }
        guard let match = Self.sshCommandRegex.firstMatch(
            in: ssh, range: NSRange(ssh.startIndex..., in: ssh)),
            let userRange = Range(match.range(at: 1), in: ssh),
            let hostRange = Range(match.range(at: 2), in: ssh)
        else {
            return "Couldn't parse \(ssh)"
        }
        let user = String(ssh[userRange])
        let host = String(ssh[hostRange])
        let port = match.range(at: 3).location != NSNotFound
            ? String(ssh[Range(match.range(at: 3), in: ssh)!])
            : nil
        do {
            try Self.upsertSSHUcloud(user: user, host: host, port: port)
        } catch {
            return "Couldn't update ~/.ssh/config: \(error.localizedDescription)"
        }
        // Best effort: the bare host name may not be in known_hosts at all
        // (UCloud hands out one port-suffixed entry per job), which would
        // make Remote-SSH stop on an unanswerable authenticity prompt.
        try? Self.seedKnownHostsAlias(host: host)
        guard let code = Self.locateCodeCLI() else {
            return "VS Code not found — install it, or its “code” shell command"
        }
        do {
            let task = Process()
            task.executableURL = code
            task.arguments = ["--new-window", "--remote", "ssh-remote+ucloud"]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            try task.run()
        } catch {
            return "Couldn't launch VS Code: \(error.localizedDescription)"
        }
        return nil
    }

    /// Points the `Host ucloud` entry of ~/.ssh/config at the job's live
    /// endpoint: the Port line is rewritten (or inserted, or the whole entry
    /// created when missing), and every other line — the user's IdentityFile,
    /// ForwardAgent, whatever else lives in that entry — stays exactly as it
    /// is. Legacy per-job blocks from the earlier scheme (`ucloud-<id>`) are
    /// removed on the way.
    private static func upsertSSHUcloud(user: String, host: String, port: String?) throws {
        let fm = FileManager.default
        let sshDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        let existed = fm.fileExists(atPath: sshDir.path)
        try fm.createDirectory(at: sshDir, withIntermediateDirectories: true, attributes: existed ? nil : [.posixPermissions: 0o700])
        let config = sshDir.appendingPathComponent("config")
        let oldPermissions = ((try? fm.attributesOfItem(atPath: config.path))?[.posixPermissions] as? NSNumber)?.uint32Value

        var lines = ((try? String(contentsOf: config, encoding: .utf8)) ?? "")
            .components(separatedBy: "\n")

        // Drop the per-job blocks the first scheme left behind.
        var cleaned: [String] = []
        var skippingLegacy = false
        for line in lines {
            if line.hasPrefix("# ucloud-monitor: begin ucloud-") { skippingLegacy = true; continue }
            if skippingLegacy {
                if line.hasPrefix("# end ucloud-monitor: ucloud-") { skippingLegacy = false }
                continue
            }
            cleaned.append(line)
        }
        lines = cleaned

        // An entry starts at `Host <patterns…>` and runs to the next Host or
        // Match line (HostName does not match `Host␣`).
        func isEntryHeader(_ line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("Host ") || trimmed.hasPrefix("Match ")
        }
        var start: Int?
        var end: Int?
        for (index, line) in lines.enumerated() {
            guard line.trimmingCharacters(in: .whitespaces).hasPrefix("Host ") else { continue }
            let patterns = line.trimmingCharacters(in: .whitespaces)
                .dropFirst("Host ".count)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
                .map(String.init)
            if patterns.contains("ucloud") {
                start = index
                end = lines[(index + 1)...].firstIndex(where: isEntryHeader) ?? lines.count
                break
            }
        }

        if let start, let end {
            // The entry exists — a surgical update inside [start, end).
            var entry = Array(lines[start..<end])
            if let port {
                var rewrotePort = false
                for index in entry.indices
                where entry[index].trimmingCharacters(in: .whitespaces).hasPrefix("Port ") {
                    let indent = String(entry[index].prefix(while: { $0 == " " || $0 == "\t" }))
                    entry[index] = indent + "Port " + port
                    rewrotePort = true
                }
                if !rewrotePort {
                    // Match the entry's own indentation style.
                    let indent = entry[0].contains("  ") ? "  " : "    "
                    entry.insert(indent + "Port " + port, at: 1)
                }
            }
            // A bare `Host ucloud` with no destination can't be connected
            // to — fill those two in, leave everything else untouched.
            var fill: [String] = []
            let body = entry.dropFirst()
            if !body.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("HostName ") }) {
                fill.append("  HostName " + host)
            }
            if !body.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("User ") }) {
                fill.append("  User " + user)
            }
            // Verify against the bare host name, not `[host]:<port>`: a new
            // port on every job would otherwise mean a new "authenticity
            // can't be established" prompt that VS Code's askpass flow
            // chokes on. The key is the same one already trusted under all
            // the port-suffixed names.
            if !body.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("HostKeyAlias ") }) {
                fill.append("  HostKeyAlias " + host)
            }
            if !fill.isEmpty {
                entry.insert(contentsOf: fill, at: 1)
            }
            lines.replaceSubrange(start..<end, with: entry)
        } else {
            var block = [
                "# ucloud-monitor: begin ucloud",
                "Host ucloud",
                "  HostName " + host,
                "  User " + user,
                "  HostKeyAlias " + host,
            ]
            if let port { block.append("  Port " + port) }
            block.append("# end ucloud-monitor: ucloud")
            if !lines.isEmpty && !(lines.last ?? "").isEmpty {
                lines.append("")  // blank line between the user's config and ours
            }
            lines.append(contentsOf: block)
        }

        var text = lines.joined(separator: "\n")
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        try Self.writeAtomically(text, to: config, oldPermissions: oldPermissions)
    }

    /// Makes `host` (bare, no port) a trusted name in ~/.ssh/known_hosts by
    /// copying the key payloads already trusted for its port-suffixed
    /// entries — UCloud announces a new port per job, and Remote-SSH cannot
    /// answer the "authenticity can't be established" prompt the way a
    /// terminal can. Cryptographically this adds no trust: it's the same
    /// host key the user has been accepting under one port after another.
    private static func seedKnownHostsAlias(host: String) throws {
        let fm = FileManager.default
        let knownHosts = fm.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/known_hosts")
        var lines = ((try? String(contentsOf: knownHosts, encoding: .utf8)) ?? "")
            .components(separatedBy: "\n")
        // Already trusted under the bare name? (also covers markers such as
        // `@cert-authority host …`)
        if lines.contains(where: { line in
            let first = line.split(separator: " ", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            return first == host || first.split(separator: ",").map(String.init).contains(host)
        }) {
            return
        }
        let bracketed = "[\(host)]:"
        var payloads: [String] = []
        for line in lines {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count > 1 else { continue }
            let names = fields[0].split(separator: ",").map(String.init)
            let matches = names.contains { $0 == host || $0.hasPrefix(bracketed) }
            guard matches else { continue }
            let payload = fields.dropFirst().joined(separator: " ")
            if !payloads.contains(payload) { payloads.append(payload) }
        }
        guard !payloads.isEmpty else { return }  // nothing trusted yet — the first manual connect seeds it
        for payload in payloads {
            lines.append(host + " " + payload)
        }
        var text = lines.joined(separator: "\n")
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        let oldPermissions = ((try? fm.attributesOfItem(atPath: knownHosts.path))?[.posixPermissions] as? NSNumber)?.uint32Value
        try Self.writeAtomically(text, to: knownHosts, oldPermissions: oldPermissions)
    }

    /// Atomic replace that keeps the file's permissions (an atomic write
    /// renames a fresh file over the old one, losing them). Files created
    /// fresh start at 0600, which is what ~/.ssh files should be.
    private static func writeAtomically(_ text: String, to url: URL, oldPermissions: UInt32?) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes(
            [.posixPermissions: oldPermissions ?? 0o600], ofItemAtPath: url.path)
    }

    /// The `code` CLI: PATH first, then the usual app bundles. Returns a
    /// file URL to the executable, or nil when VS Code isn't installed.
    private static func locateCodeCLI() -> URL? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            candidates += path.split(separator: ":").map { $0 + "/code" }
        }
        candidates += [
            "/usr/local/bin/code",
            "/opt/homebrew/bin/code",
            "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
            NSHomeDirectory() + "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code",
        ]
        return candidates
            .first { fm.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    /// In-flight marker for the detail pane's "+ time" menu (one extension
    /// at a time — the spinner doubles as the guard).
    @Published var extendingJobId: String?

    struct ExtendFeedback: Equatable {
        let jobId: String
        let hours: Int
    }

    /// Transient success feedback for "+ time": a green ✓ chip in the detail
    /// header, held ~2 s so the user sees the extension took effect even
    /// before the refreshed expiry text lands. Cleared by the model itself.
    @Published var extendFeedback: ExtendFeedback?

    /// Extends a job's allocation via `jobs.extend` — the same call the web
    /// client's +1/+8/+24 buttons and `ucloud job extend` make. Refreshes
    /// right afterwards so the new expiry shows without waiting for the
    /// next poll; failures surface as a notification carrying the
    /// provider's reason (quota, provider limits…).
    func extendJob(_ row: JobRow, hours: Int) async {
        guard extendingJobId == nil, !needsRelogin, !DemoData.isActive else { return }
        guard let config = ConfigStore.load(), let base = config.baseURL,
              let refreshToken = config.refreshToken, !refreshToken.isEmpty else { return }
        extendingJobId = row.id
        defer { extendingJobId = nil }
        do {
            let token = try await client.currentToken(base: base, refreshToken: refreshToken)
            try await client.extendJob(
                base: base, token: token, jobId: row.id, hours: hours, project: row.projectId)
            mlog("extend: \(row.id) +\(hours)h")
            // Success marker: the green ✓ chip in the detail header. Held
            // ~2 s; a newer feedback replaces it instead of being cleared
            // early by this one's timer.
            extendFeedback = ExtendFeedback(jobId: row.id, hours: hours)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                await MainActor.run {
                    if self.extendFeedback == ExtendFeedback(jobId: row.id, hours: hours) {
                        self.extendFeedback = nil
                    }
                }
            }
            refreshNow()
        } catch {
            mlog("extend: failed for \(row.id): \(error)")
            Notifier.post(
                identifier: "ucloud-extend-\(row.id)",
                title: "Could not extend \(row.title)",
                body: "Adding \(hours) h failed — \(error.localizedDescription)")
        }
    }
}

// MARK: - Demo mode (`--demo`)

extension MonitorModel {
    /// Serves the fabricated job set from `DemoData` through the same
    /// pipeline as a real poll — rows, filter, sort, menu label, widget
    /// snapshot — so demo mode exercises the exact UI users see. The poll
    /// loop keeps running (the chart window slides, "updated n s ago"
    /// ticks), but no network call is ever made.
    private func applyDemoData() {
        username = DemoData.username
        // No real environment behind the demo, so every "open in browser"
        // affordance stays inert instead of opening a dead URL.
        environmentURL = nil
        needsRelogin = false
        lastError = nil
        projects = DemoData.projects.map {
            UCloudProject(id: $0.id, specification: ProjectSpecification(title: $0.title))
        }

        if !demoScopeApplied {
            demoScopeApplied = true
            // README framing: the "Everything" scope + "all" filter shows
            // the whole fabricated fleet, in memory only.
            selectedProjectId = Scope.allProjects.rawValue
            if let forced = DemoData.forcedFilter {
                if forced == "me" {
                    userFilter = .onlyMe
                } else if forced != "all" {
                    userFilter = .user(forced)
                } else {
                    userFilter = .all
                }
            } else {
                userFilter = .all
            }
        }
        if let forced = DemoData.forcedSelection {
            featuredJobId = forced
        }

        var rows: [JobRow] = []
        let now = Date().timeIntervalSince1970 * 1000
        for fixture in DemoData.jobs {
            let job = DemoData.job(fixture, now: now)
            var row = JobRow(
                job: job,
                utilization: nil,
                utilizationUnsupported: false,
                projectTitle: DemoData.projectTitle(fixture.projectId),
                isMine: fixture.owner == DemoData.username)
            if job.status?.state == "RUNNING" && (fixture.hoursLeft ?? 1) > 0 {
                row.utilization = DemoData.utilization(fixture)
                history[fixture.id] = DemoData.cpuHistory(for: fixture.id, now: now)
            } else {
                // Queued, or expired-but-still-listed: nothing reports
                // utilization for those.
                row.utilizationUnsupported = true
            }
            rows.append(row)
        }

        users = Array(Set(rows.compactMap { $0.owner })).sorted()
        rows = rows.filter { matchesUserFilter($0, username: username) }
        rows.sort { lhs, rhs in
            if lhs.isMine != rhs.isMine { return lhs.isMine }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            let l = lhs.job.status?.startedAt ?? 0
            let r = rhs.job.status?.startedAt ?? 0
            return l > r
        }
        jobs = rows
        // Fabricated status page: all green plus one upcoming maintenance
        // window, in memory only (never written to the real baseline).
        statusPage = DemoData.statusSnapshot(now: Date().timeIntervalSince1970)
        lastUpdated = Date()
        updateMenuLabel()
        syncVizStream()
        // `--demo-tab=<name>`: preset the detail pane's chart tab (prefix
        // match, so `--demo-tab=gpu` hits "GPU utilization").
        if let forced = DemoData.forcedTab,
           let match = vizCharts.first(where: { $0.tab.lowercased().contains(forced.lowercased()) }) {
            vizSelectedTab = match.tab
        }
        publishWidgetSnapshot()
    }

    /// Demo stand-in for `syncVizStream`: picks the featured job with the
    /// same rules, then fills the charts from the local generator instead
    /// of opening a `jobs.follow` WebSocket.
    private func syncDemoCharts() {
        let runningIds = Set(jobs.filter { $0.isRunning }.map { $0.id })

        var desired = featuredJobId
        if desired == nil || !runningIds.contains(desired ?? "") {
            desired = jobs.first { $0.isRunning }?.id
            featuredJobId = desired
        }

        guard let jobId = desired, runningIds.contains(jobId),
              jobs.contains(where: { $0.id == jobId }) else {
            vizStream = nil
            vizCharts = []
            vizLabels = []
            vizKv = [:]
            vizConnected = false
            publishWidgetSnapshot()
            return
        }

        vizStream = nil
        vizCharts = DemoData.charts(for: jobId, now: Date().timeIntervalSince1970 * 1000)
        vizLabels = []
        vizKv = [:]
        vizConnected = true
        if vizSelectedTab == nil || !vizCharts.contains(where: { $0.tab == vizSelectedTab }) {
            vizSelectedTab = vizCharts.first?.tab
        }
        updateMenuLabel()
        publishWidgetSnapshot()
    }
}

/// Opens UCloud links in the browser chosen in settings. "system" (the
/// default) leaves the choice to macOS; a chosen bundle id opens the link
/// in that browser without changing the system default. A browser that was
/// uninstalled since it was chosen falls back to the system default.
enum WebOpener {
    static func open(_ url: URL) {
        let workspace = NSWorkspace.shared
        let preferred = UserDefaults.standard.string(forKey: "preferredBrowser") ?? "system"
        if preferred != "system",
           let appURL = workspace.urlForApplication(withBundleIdentifier: preferred) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            workspace.open([url], withApplicationAt: appURL, configuration: configuration)
            return
        }
        workspace.open(url)
    }
}
