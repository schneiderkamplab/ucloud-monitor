import SwiftUI
import WidgetKit
import AppIntents

// MARK: - Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct SnapshotProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: (SnapshotStore.load() ?? sample).stampingExpiry(at: Date()))
    }

    func snapshot(for configuration: WidgetContentIntent, in context: Context) async -> SnapshotEntry {
        await Self.reportPinIfNeeded(configuration, family: context.family)
        let snapshot = Self.applying(configuration, family: context.family, to: SnapshotStore.load()) ?? sample
        return SnapshotEntry(date: Date(), snapshot: snapshot.stampingExpiry(at: Date()))
    }

    func timeline(for configuration: WidgetContentIntent, in context: Context) async -> Timeline<SnapshotEntry> {
        // The host app pushes fresh snapshots and calls reloadTimelines —
        // those are the budget-limited updates. Minute-spaced entries were
        // once used to tick the countdown chips between reloads for free —
        // but every entry is a full interactive render (~120 ms with the
        // AppIntent pills), and the app nudges WidgetKit every few seconds,
        // so 41 entries made the appex burn a full CPU core nonstop
        // ("Using Significant Energy"). ONE entry per timeline now; the
        // expiry labels come stamped from the app (seconds fresh), so the
        // chips don't need local ticking.
        // Each entry carries its OWN pre-rendered expiry labels
        // (stampingExpiry) — the body must not read the clock, or the
        // state archive's renderUntilStable never converges and the
        // appex spins at 99% CPU ("Using Significant Energy").
        // The pin report first (only when this size's pin changed): the app
        // streams the pinned job's own telemetry, and the next reload
        // carries its charts.
        await Self.reportPinIfNeeded(configuration, family: context.family)
        let snapshot = Self.applying(configuration, family: context.family, to: SnapshotStore.load())
        let start = Date()
        let span = 0
        let entries = (0...span).map { step -> SnapshotEntry in
            let date = start.addingTimeInterval(Double(step) * 60)
            return SnapshotEntry(date: date, snapshot: snapshot?.stampingExpiry(at: date))
        }
        // Safety net when the app is not running (it can't fetch anyway —
        // entries would only get staler).
        return Timeline(entries: entries, policy: .after(start.addingTimeInterval(60)))
    }

    /// Reports this size's Edit-Widget pin to the app — but only when it
    /// changed since our last report (kept in the extension's own
    /// container): unconfigured widgets must not periodically overwrite
    /// what a sibling instance of the same size reported, and clearing a
    /// pin still gets through because nil differs from the last report.
    private static func reportPinIfNeeded(_ configuration: WidgetContentIntent, family: WidgetFamily) async {
        let size: String?
        switch family {
        case .systemSmall: size = "small"
        case .systemMedium: size = "medium"
        case .systemLarge: size = "large"
        default: size = nil
        }
        guard let size else { return }
        let job = configuration.job?.id
        let project = configuration.project?.id
        let defaults = UserDefaults.standard
        if defaults.string(forKey: "reportedPin.\(size).job") == job,
           defaults.string(forKey: "reportedPin.\(size).project") == project {
            return
        }
        defaults.set(job, forKey: "reportedPin.\(size).job")
        defaults.set(project, forKey: "reportedPin.\(size).project")
        await SnapshotStore.reportConfig(projectId: project, jobId: job, size: size, tab: nil)
    }

    /// Narrows the snapshot to what THIS widget shows. Each widget family
    /// (small/medium/large) resolves independently:
    ///   featured job  = the starred job (the star is global — every size
    ///                   shows it), else this size's reported pin, else a
    ///                   just-chosen pin (the app hasn't echoed it yet),
    ///                   else the app's selection;
    ///   chart tab     = the tab last tapped in this size's pills, else the
    ///                   app's selected tab;
    ///   charts        = the featured job's live charts (the app streams
    ///                   every job it features somewhere).
    private static func applying(
        _ intent: WidgetContentIntent, family: WidgetFamily, to snapshot: WidgetSnapshot?
    ) -> WidgetSnapshot? {
        guard var snapshot else { return snapshot }
        if let project = intent.project {
            let rows = snapshot.jobs.filter { $0.projectId == project.id }
            snapshot.jobs = rows.isEmpty
                // Tolerate snapshots written before the projectId field:
                // fall back to matching the project's display title.
                ? snapshot.jobs.filter { $0.project == project.title }
                : rows
        }

        let defaultFeatured = snapshot.featuredId
        let starred = snapshot.featuredStar
        let sizeTab: String?
        switch family {
        case .systemSmall: sizeTab = snapshot.selectedTabSmall
        case .systemMedium: sizeTab = snapshot.selectedTabMedium
        case .systemLarge: sizeTab = snapshot.selectedTabLarge
        default: sizeTab = nil
        }

        var featured: String?
        if let starred, snapshot.jobs.contains(where: { $0.id == starred }) {
            featured = starred
        } else if let job = intent.job, snapshot.jobs.contains(where: { $0.id == job.id }) {
            featured = job.id
        } else if let defaultFeatured, snapshot.jobs.contains(where: { $0.id == defaultFeatured }) {
            featured = defaultFeatured
        }
        snapshot.featuredId = featured
        if let sizeTab { snapshot.selectedTab = sizeTab }

        if let featured {
            if let perJob = snapshot.chartsByJob[featured], !perJob.isEmpty {
                snapshot.charts = perJob
            } else if featured != defaultFeatured {
                // A starred/pinned job without a live stream (queued, or the
                // app hasn't caught up): show the row without charts rather
                // than someone else's charts.
                snapshot.charts = []
            }
        }
        return snapshot
    }

    private var sample: WidgetSnapshot {
        WidgetSnapshot(
            updatedAt: Date().timeIntervalSince1970,
            environment: "https://cloud.sdu.dk",
            username: nil,
            featuredId: nil,
            filterLabel: "me",
            jobs: [WidgetJobSnapshot(
                id: "sample", title: "Sample job", project: "project", state: "RUNNING",
                isMine: true, owner: nil, expiresAt: nil,
                cpuPercent: 42, gpuPercent: 78, memUsed: nil, memTotal: nil,
                vramUsed: nil, vramTotal: nil, netIn: nil, netOut: nil,
                cpuSeries: [10, 22, 18, 40, 35, 52, 48, 60, 55, 58], gpuSeries: [70, 72, 68, 80, 76, 79, 74, 78]
            )],
            charts: [
                WidgetChartSnapshot(
                    tab: "cpu", names: ["CPU"],
                    series: [[12, 20, 16, 38, 30, 52, 44, 61, 55, 58, 49, 63]],
                    current: [58], yUnit: 3, yMaximum: 2400),
                WidgetChartSnapshot(
                    tab: "memory", names: ["used"],
                    series: [[40e9, 42e9, 45e9, 44e9, 48e9, 51e9]],
                    current: [51e9], yUnit: 4, yMaximum: 128e9),
                WidgetChartSnapshot(
                    tab: "network", names: ["in", "out"],
                    series: [[0.2e6, 1.1e6, 0.4e6, 2.2e6, 0.9e6], [0.05e6, 0.2e6, 0.1e6, 0.3e6, 0.12e6]],
                    current: [0.9e6, 0.12e6], yUnit: 5),
            ],
            selectedTab: "cpu")
    }
}

// MARK: - Edit-Widget configuration
//
// Long-press the widget → "Edit Widget": pick a project and/or a job and
// this widget instance shows just that. The pickers read their options from
// the host app's loopback server (the extension can fetch, it just can't
// read any file of the host's). Unconfigured widgets keep following the
// app's selection.

struct WidgetJobEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "UCloud job")
    static let defaultQuery = WidgetJobQuery()

    var id: String
    var title: String
    var detail: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: detail.isEmpty ? nil : "\(detail)")
    }
}

struct WidgetJobQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetJobEntity] {
        guard let options = await SnapshotStore.fetchOptions() else { return [] }
        return options.jobs.filter { identifiers.contains($0.id) }
            .map { WidgetJobEntity(id: $0.id, title: $0.title, detail: $0.detail ?? "") }
    }

    func suggestedEntities() async throws -> [WidgetJobEntity] {
        guard let options = await SnapshotStore.fetchOptions() else { return [] }
        return options.jobs.map { WidgetJobEntity(id: $0.id, title: $0.title, detail: $0.detail ?? "") }
    }
}

struct WidgetProjectEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "UCloud project")
    static let defaultQuery = WidgetProjectQuery()

    var id: String
    var title: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)")
    }
}

struct WidgetProjectQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetProjectEntity] {
        guard let options = await SnapshotStore.fetchOptions() else { return [] }
        return options.projects.filter { identifiers.contains($0.id) }
            .map { WidgetProjectEntity(id: $0.id, title: $0.title) }
    }

    func suggestedEntities() async throws -> [WidgetProjectEntity] {
        guard let options = await SnapshotStore.fetchOptions() else { return [] }
        return options.projects.map { WidgetProjectEntity(id: $0.id, title: $0.title) }
    }
}

struct WidgetContentIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Widget content"
    static let description = IntentDescription("Choose which project and job this widget shows.")

    @Parameter(title: "Project") var project: WidgetProjectEntity?
    @Parameter(title: "Job") var job: WidgetJobEntity?
}

/// Runs when a chart pill is tapped right in the widget: reports the tab
/// for this widget's size to the app over the loopback channel. No app
/// activation — the app pins the chart per size and pushes a fresh
/// snapshot, which lands within a reload or two.
struct SelectChartTabIntent: AppIntent {
    static let title: LocalizedStringResource = "Widget chart"
    static let description = IntentDescription("Choose which chart this widget shows.")

    @Parameter(title: "Chart") var tab: String
    @Parameter(title: "Size") var size: String

    init() {
        tab = ""
        size = ""
    }

    init(tab: String, size: String) {
        self.tab = tab
        self.size = size
    }

    func perform() async throws -> some IntentResult {
        await SnapshotStore.reportConfig(projectId: nil, jobId: nil, size: size, tab: tab)
        return .result()
    }
}

// MARK: - Widget

struct UCloudJobsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "UCloudJobs", intent: WidgetContentIntent.self, provider: SnapshotProvider()) { entry in
            WidgetRootView(snapshot: entry.snapshot)
        }
        .configurationDisplayName("UCloud jobs")
        .description("Live status of active UCloud jobs — CPU, GPU and memory from the job's telemetry stream.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct UCloudWidgetBundle: WidgetBundle {
    var body: some Widget {
        UCloudJobsWidget()
    }
}

// MARK: - Root

struct WidgetRootView: View {
    let snapshot: WidgetSnapshot?

    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                SmallWidgetView(job: snapshot?.featured)
            case .systemMedium:
                MediumWidgetView(snapshot: snapshot)
            default:
                LargeWidgetView(snapshot: snapshot)
            }
        }
        .containerBackground(for: .widget) {
            ZStack {
                Rectangle().fill(.thickMaterial)
                LinearGradient(
                    colors: [Color.blue.opacity(0.10), Color.purple.opacity(0.06), Color.orange.opacity(0.05)],
                    startPoint: .topTrailing, endPoint: .bottomLeading)
            }
        }
    }
}

// MARK: - Small (the compact form)

struct SmallWidgetView: View {
    let job: WidgetJobSnapshot?

    var body: some View {
        if let job = job {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(job.isExpired == true ? Color.red : stateColor(job.state))
                        .frame(width: 6, height: 6)
                    Text(job.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    if let left = job.expiresLeft {
                        Text(left)
                            .font(.system(size: 8.5, weight: job.isExpired == true ? .semibold : .regular))
                            .foregroundStyle(job.isExpired == true ? Color.red : Color.secondary)
                            .lineLimit(1)
                    }
                }

                if job.state == "RUNNING" {
                    Spacer(minLength: 0)
                    HStack(alignment: .bottom, spacing: 12) {
                        BigMetric(label: "cpu", value: percentText(job.cpuPercent), color: .blue)
                        if job.gpuPercent != nil {
                            BigMetric(label: "gpu", value: percentText(job.gpuPercent), color: .pink)
                        } else if let memory = memoryText(job) {
                            BigMetric(label: "mem", value: memory, color: .purple)
                        }
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                    SparklineStrip(values: job.cpuSeries, color: .blue)
                        .frame(height: 14)
                } else {
                    Spacer(minLength: 0)
                    Text(job.state.replacingOccurrences(of: "_", with: " ").lowercased())
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
            .padding(.vertical, 2)
            // Tap anywhere on the small widget to feature this job.
            .widgetURL(jobSelectURL(job))
        } else {
            VStack(spacing: 4) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(.secondary)
                Text("No active jobs")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct BigMetric: View {
    let label: String
    let value: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 24, weight: .bold, design: .rounded))
                .foregroundStyle(color)
                .lineLimit(1)
                // .fixedSize instead of .minimumScaleFactor — a scaling
                // hero value inside a widget body feeds WidgetKit's state
                // archive a different result per pass and the appex spins
                // at 99% CPU ("Using Significant Energy").
                .fixedSize()
            Text(label.uppercased())
                .font(.system(size: 8, weight: .semibold))
                .tracking(1.0)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Chart block (the popover's Stocks-style plot, widget-sized)

/// Tab pills + live values + autoscaling area chart + stat grid, mirroring
/// the popover's detail pane. Tabs are Links that ask the app to switch the
/// selection; the widget re-renders from the next snapshot.
struct WidgetChartBlock: View {
    let charts: [WidgetChartSnapshot]
    let selectedTab: String?
    /// Medium-widget mode: no pills/axis/stat grid, just value + plot.
    var compact = false

    @Environment(\.widgetFamily) private var family

    private var active: WidgetChartSnapshot? {
        charts.first(where: { $0.tab == (selectedTab ?? charts.first?.tab) }) ?? charts.first
    }

    var body: some View {
        if let chart = active, chart.current.contains(where: { $0 != nil }) {
            VStack(alignment: .leading, spacing: 7) {
                // Pills on every size — the medium widget selects its chart
                // by tapping them just like the large one does.
                tabs
                if !compact {
                    liveValue(chart)
                }
                plot(chart)
                if !compact {
                    stats
                }
            }
        }
    }

    /// The pills are interactive: tapping one runs an AppIntent that reports
    /// the choice to the app over the loopback channel — no app activation,
    /// no Link roundtrip — and the app pins that chart to this WIDGET SIZE
    /// (small/medium/large each remember their own chart, the same way they
    /// remember their starred job).
    private func tapIntent(for tab: String) -> SelectChartTabIntent? {
        let size: String?
        switch family {
        case .systemSmall: size = "small"
        case .systemMedium: size = "medium"
        case .systemLarge: size = "large"
        default: size = nil
        }
        guard let size else { return nil }
        return SelectChartTabIntent(tab: tab, size: size)
    }

    // Natural-width pills. Order of preference: one tight row (five charts
    // squeeze to ~282pt, which fits the large widget), else wrapped three
    // per row — a single row at normal size truncates the last pill into an
    // invisible sliver (that is how VRAM became unselectable). The medium's
    // chart column is only ~160pt wide, so its pills are icon-only there.
    private var tabs: some View {
        Group {
            if compact {
                HStack(spacing: 4) {
                    ForEach(charts, id: \.tab) { chart in
                        pillChoice(chart, isActive: chart.tab == activeTab) {
                            iconPill(chart, isActive: chart.tab == activeTab)
                        }
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    // 1: the classic labeled pills (four charts fit).
                    HStack(spacing: 5) {
                        ForEach(charts, id: \.tab) { chart in
                            pillChoice(chart, isActive: chart.tab == activeTab) {
                                pill(chart, isActive: chart.tab == activeTab, tight: false)
                            }
                        }
                    }
                    // 2: tight labeled pills (five charts measure ~300pt).
                    HStack(spacing: 3) {
                        ForEach(charts, id: \.tab) { chart in
                            pillChoice(chart, isActive: chart.tab == activeTab) {
                                pill(chart, isActive: chart.tab == activeTab, tight: true)
                            }
                        }
                    }
                    // 3: icon pills, label only on the active one.
                    HStack(spacing: 4) {
                        ForEach(charts, id: \.tab) { chart in
                            pillChoice(chart, isActive: chart.tab == activeTab) {
                                activeLabelPill(chart, isActive: chart.tab == activeTab)
                            }
                        }
                    }
                    // 4: wrapped three per row, normal size.
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(wrappedRows.indices, id: \.self) { row in
                            HStack(spacing: 5) {
                                ForEach(wrappedRows[row], id: \.tab) { chart in
                                    pillChoice(chart, isActive: chart.tab == activeTab) {
                                        pill(chart, isActive: chart.tab == activeTab, tight: false)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var activeTab: String? { selectedTab ?? charts.first?.tab }

    /// Charts chunked three per row for the wrapped fallback.
    private var wrappedRows: [[WidgetChartSnapshot]] {
        stride(from: 0, to: charts.count, by: 3).map { Array(charts[$0..<min($0 + 3, charts.count)]) }
    }

    /// Interactive first (AppIntent → the app, no activation), deep-link
    /// fallback when the family — and thus this widget's size — is unknown.
    /// .plain is REQUIRED: WidgetKit's default button style wraps intent
    /// buttons in a filled accent-color capsule, drowning the pill look.
    ///
    /// NO .accessibilityLabel here — even a plain-string one makes
    /// WidgetKit's state archive (renderUntilStable) never converge and the
    /// appex spins at 99% CPU ("Using Significant Energy"). The pill's own
    /// Text/SF-symbol content carries the accessibility name.
    private func pillChoice(_ chart: WidgetChartSnapshot, isActive: Bool,
                            @ViewBuilder label: () -> some View) -> some View {
        Group {
            if let intent = tapIntent(for: chart.tab) {
                Button(intent: intent) { label() }
                    .buttonStyle(.plain)
            } else {
                Link(destination: tabURL(chart.tab)) { label() }
            }
        }
    }

    private func iconPill(_ chart: WidgetChartSnapshot, isActive: Bool) -> some View {
        Image(systemName: tabSymbol(chart.tab))
            .font(.system(size: 8, weight: .medium))
            .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.62))
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(
                Capsule().fill(
                    isActive
                        ? accent(chart.tab).opacity(0.26)
                        : Color.primary.opacity(0.07))
            )
    }

    /// Icon pill with the chart's name only on the active one — the
    /// all-labels row doesn't always measure as fitting, and this reads
    /// fine: the highlighted, named pill is the chart being shown.
    private func activeLabelPill(_ chart: WidgetChartSnapshot, isActive: Bool) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: tabSymbol(chart.tab))
                .font(.system(size: 8, weight: .medium))
            if isActive {
                Text(shortTab(chart.tab))
                    .font(.system(size: 9, weight: .semibold))
                    .fixedSize()
            }
        }
        .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.62))
        .padding(.horizontal, 6)
        .padding(.vertical, 3.5)
        .background(
            Capsule().fill(
                isActive
                    ? accent(chart.tab).opacity(0.26)
                    : Color.primary.opacity(0.07))
        )
    }

    private func pill(_ chart: WidgetChartSnapshot, isActive: Bool, tight: Bool) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: tabSymbol(chart.tab))
                .font(.system(size: tight ? 7.5 : 8, weight: .medium))
            Text(shortTab(chart.tab))
                .font(.system(size: tight ? 8.5 : 9.5, weight: isActive ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
        }
        .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.62))
        .padding(.horizontal, tight ? 5 : 8)
        .padding(.vertical, tight ? 3 : 3.5)
        .background(
            Capsule().fill(
                isActive
                    ? accent(chart.tab).opacity(0.26)
                    : Color.primary.opacity(0.07))
        )
    }

    /// The live per-series value chips. With many series (an 8-GPU job)
    /// the full row is far wider than the widget — an overflowing HStack
    /// widens the whole chart block, so every row centers and clips off
    /// both edges ("the widget fails totally"). The row is therefore
    /// offered in shrinking tiers and ViewThatFits picks the first that
    /// fits the widget: every series, the first three plus a count chip,
    /// the first two, then just one.
    private func liveValue(_ chart: WidgetChartSnapshot) -> some View {
        ViewThatFits(in: .horizontal) {
            valueRow(chart, cap: nil)
            valueRow(chart, cap: 3)
            valueRow(chart, cap: 2)
            valueRow(chart, cap: 1)
        }
    }

    private func valueRow(_ chart: WidgetChartSnapshot, cap: Int?) -> some View {
        let shown = chart.current.enumerated()
            .filter { $0.element != nil }
            .map(\.offset)
        let picked = Array(shown.prefix(cap ?? .max))
        let hidden = shown.count - picked.count
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            ForEach(picked, id: \.self) { index in
                if let value = chart.current[index] {
                    HStack(spacing: 3.5) {
                        Circle()
                            .fill(seriesColor(chart.tab, index))
                            .frame(width: 4.5, height: 4.5)
                        Text(verbatim: formatVizValue(value, unit: chart.yUnit))
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(seriesColor(chart.tab, index))
                            .lineLimit(1)
                            .fixedSize()
                        if index < chart.names.count {
                            Text(verbatim: shortSeriesLabel(chart.names[index]))
                                .font(.system(size: 8.5))
                                .foregroundStyle(Color.primary.opacity(0.62))
                                .lineLimit(1)
                        }
                    }
                }
            }
            if hidden > 0 {
                Text(verbatim: "+\(hidden)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary.opacity(0.45))
            }
            Spacer(minLength: 0)
        }
    }

    private func plot(_ chart: WidgetChartSnapshot) -> some View {
        let effMax = effectiveMaximum(chart)
        let effMin = chart.yMinimum ?? 0
        let height: CGFloat = compact ? 46 : 92

        return HStack(alignment: .top, spacing: 0) {
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    // Gridlines at 0 / 50 / 100 % of the effective range.
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.primary.opacity(0.14)).frame(height: 1)
                        Spacer(minLength: 0)
                        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
                        Spacer(minLength: 0)
                        Rectangle().fill(Color.primary.opacity(0.18)).frame(height: 1)
                    }
                    ForEach(Array(chart.series.enumerated()), id: \.offset) { index, window in
                        seriesPaths(values: window, tab: chart.tab, index: index, size: size, effMax: effMax, effMin: effMin)
                    }
                }
            }
            .frame(height: height)

            // Axis labels aligned with the gridlines (room enough in large only).
            if !compact {
                VStack(spacing: 0) {
                    Text(verbatim: axisLabel(effMax, unit: chart.yUnit))
                    Spacer(minLength: 0)
                    Text(verbatim: axisLabel(effMin + (effMax - effMin) / 2, unit: chart.yUnit))
                    Spacer(minLength: 0)
                    Text(verbatim: axisLabel(effMin, unit: chart.yUnit))
                }
                .font(.system(size: 7.5, weight: .medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.55))
                .padding(.leading, 4)
                .frame(width: 42, alignment: .leading)
                .frame(height: height)
            }
        }
    }

    // Autoscales to the visible data like Stocks, instead of pinning the
    // axis at the hardware maximum.
    private func effectiveMaximum(_ chart: WidgetChartSnapshot) -> Double {
        let dataMax = chart.series.map { $0.max() ?? 0 }.max() ?? 0
        if let hardMax = chart.yMaximum {
            let floor = hardMax * 0.04
            return min(hardMax, max(dataMax * 1.3, floor))
        }
        return max(dataMax * 1.25, 1)
    }

    @ViewBuilder
    private func seriesPaths(values: [Double], tab: String, index: Int, size: CGSize, effMax: Double, effMin: Double) -> some View {
        let span = max(effMax - effMin, 0.000001)
        let points = values.enumerated().map { position, value -> CGPoint in
            let x = size.width * CGFloat(position) / CGFloat(max(1, values.count - 1))
            let fraction = (value - effMin) / span
            let y = size.height - CGFloat(max(0, min(1, fraction))) * (size.height - 3) - 1.5
            return CGPoint(x: x, y: y)
        }
        if points.count > 1 {
            let color = seriesColor(tab, index)
            ZStack {
                Path { path in
                    path.move(to: CGPoint(x: points[0].x, y: size.height))
                    for point in points { path.addLine(to: point) }
                    path.addLine(to: CGPoint(x: points[points.count - 1].x, y: size.height))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [color.opacity(0.28), color.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom))
                Path { path in
                    path.move(to: points[0])
                    for point in points.dropFirst() { path.addLine(to: point) }
                }
                .stroke(color, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
            }
        }
    }

    // The popover's stat grid, computed from the same chart payloads.
    private var stats: some View {
        let items = statItems(charts)
        return LazyVGrid(
            columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
            alignment: .leading, spacing: 6) {
            ForEach(items, id: \.label) { item in
                VStack(alignment: .leading, spacing: 0.5) {
                    Text(item.label.uppercased())
                        .font(.system(size: 7, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(Color.primary.opacity(0.62))
                    Text(item.value)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(item.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
        }
    }
}

// MARK: - Chart-block helpers (widget-target copies of the popover's formatting)

private let palette: [Color] = [.blue, .pink, .purple, .green, .orange]

/// Series colors follow the active tab's pill accent, like the popover:
/// series 0 wears the tab's color, secondary series (network in/out,
/// multi-GPU devices) rotate through the remaining accents.
private func seriesColor(_ tab: String, _ index: Int) -> Color {
    if index == 0 { return accent(tab) }
    let primary = accent(tab)
    let rest = palette.filter { $0 != primary }
    return rest[(index - 1) % rest.count]
}

private func tabURL(_ tab: String) -> URL {
    let encoded = tab.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tab
    return URL(string: "ucloud-monitor://tab/" + encoded) ?? URL(string: "ucloud-monitor://")!
}

private func shortTab(_ tab: String) -> String {
    let lower = tab.lowercased()
    if lower.contains("gpu memory") { return "VRAM" }
    if lower.contains("gpu") { return "GPU" }
    if lower.contains("cpu") { return "CPU" }
    if lower.contains("memory") { return "Memory" }
    if lower.contains("network") { return "Network" }
    return tab
}

private func accent(_ tab: String) -> Color {
    let lower = tab.lowercased()
    if lower.contains("gpu memory") { return .orange }
    if lower.contains("gpu") { return .pink }
    if lower.contains("memory") { return .purple }
    if lower.contains("network") { return .green }
    return .blue
}

private func tabSymbol(_ tab: String) -> String {
    let lower = tab.lowercased()
    // VRAM must not share Memory's chip icon — in the medium's icon-only
    // pill row the two would be indistinguishable.
    if lower.contains("gpu memory") { return "externaldrive.fill" }
    if lower.contains("gpu") { return "desktopcomputer" }
    if lower.contains("cpu") { return "cpu" }
    if lower.contains("memory") { return "memorychip" }
    if lower.contains("network") { return "network" }
    return "waveform.path.ecg"
}

private func formatSize(_ bytes: Double) -> String {
    let units: [(Double, String)] = [(1_099_511_627_776, "TiB"), (1_073_741_824, "GiB"), (1_048_576, "MiB")]
    for (factor, suffix) in units where bytes >= factor {
        return String(format: "%.1f %@", bytes / factor, suffix)
    }
    return String(format: "%.0f KiB", bytes / 1024)
}

private func formatVizValue(_ value: Double, unit: Int) -> String {
    switch unit {
    case 3:
        return value >= 100 ? String(format: "%.0f%%", value) : String(format: "%.1f%%", value)
    case 2:
        return String(format: "%.1f%%", value * 100)
    case 4: return formatSize(value)
    case 5: return formatSize(value) + "/s"
    default:
        return value >= 1000 ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}

private func axisLabel(_ value: Double, unit: Int) -> String {
    switch unit {
    case 3: return String(format: "%.0f%%", value)
    case 4: return formatSize(value)
    case 5: return formatSize(value) + "/s"
    default: return String(format: "%.0f", value)
    }
}

private func statItems(_ charts: [WidgetChartSnapshot]) -> [(label: String, value: String, accent: Color)] {
    var items: [(String, String, Color)] = []
    for chart in charts {
        let lower = chart.tab.lowercased()
        guard let value = chart.current.first ?? nil else { continue }

        if lower.contains("cpu") {
            let cores = value / 100
            let total = chart.yMaximum.map { $0 / 100 }
            var text = chart.yMaximum.map { String(format: "%.1f%%", value / $0 * 100) }
                ?? formatVizValue(value, unit: chart.yUnit)
            if let total = total {
                text += String(format: " · %.1f of %.0f cores", cores, total)
            }
            items.append(("cpu", text, .blue))
        } else if lower.contains("gpu memory") {
            if let total = chart.yMaximum {
                items.append(("gpu memory", "\(formatSize(value)) / \(formatSize(total))", .orange))
            } else {
                items.append(("gpu memory", formatSize(value), .orange))
            }
        } else if lower.contains("gpu") {
            let percent = chart.yMaximum.map { value / $0 * 100 }
            items.append(("gpu", percent.map { String(format: "%.1f%%", $0) } ?? formatVizValue(value, unit: chart.yUnit), .pink))
        } else if lower.contains("network") {
            let outgoing = chart.current.count > 1 ? (chart.current[1] ?? 0) : 0
            items.append(("network", "↓ \(formatSize(value))/s  ↑ \(formatSize(outgoing))/s", .green))
        } else if lower.contains("memory") {
            if let total = chart.yMaximum {
                items.append(("memory", "\(formatSize(value)) / \(formatSize(total))", .purple))
            } else {
                items.append(("memory", formatSize(value), .purple))
            }
        }
    }
    return items
}

// MARK: - Medium

struct MediumWidgetView: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        if let snapshot = snapshot, let job = snapshot.featured {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(job.isExpired == true ? Color.red : stateColor(job.state))
                            .frame(width: 6, height: 6)
                        Text(job.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let left = job.expiresLeft {
                            Text(left)
                                .font(.system(size: 8.5, weight: job.isExpired == true ? .semibold : .regular))
                                .foregroundStyle(job.isExpired == true ? Color.red : Color.secondary)
                                .lineLimit(1)
                        }
                    }
                    if job.state == "RUNNING" {
                        if !snapshot.charts.isEmpty {
                            // The streamed job: live value + plot, like the popover.
                            WidgetChartBlock(charts: snapshot.charts, selectedTab: snapshot.selectedTab, compact: true)
                        } else {
                            // Stream not connected yet — the compact metrics.
                            HStack(alignment: .bottom, spacing: 12) {
                                BigMetric(label: "cpu", value: percentText(job.cpuPercent), color: .blue)
                                BigMetric(label: "gpu", value: percentText(job.gpuPercent), color: .pink)
                                Spacer(minLength: 0)
                            }
                            SparklineStrip(values: job.cpuSeries, color: .blue)
                                .frame(height: 16)
                        }
                    } else {
                        Text(job.state.replacingOccurrences(of: "_", with: " ").lowercased())
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    Text("OTHER JOBS")
                        .font(.system(size: 7.5, weight: .semibold))
                        .tracking(1.0)
                        .foregroundStyle(.secondary)
                    let others = snapshot.jobs.filter { $0.id != job.id }.prefix(4)
                    if others.isEmpty {
                        Text("—")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(others), id: \.id) { other in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(other.isExpired == true ? Color.red : stateColor(other.state))
                                .frame(width: 5, height: 5)
                            Text(other.title)
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 130, alignment: .leading)
            }
        } else if snapshot != nil {
            VStack(alignment: .leading, spacing: 5) {
                Text("No active jobs")
                    .font(.system(size: 12, weight: .semibold))
                Text("Your jobs appear here as soon as one starts.")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.primary.opacity(0.55))
                Spacer(minLength: 0)
            }
        } else {
            Text("No active jobs")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Large — the popover's detail pane as a widget

struct LargeWidgetView: View {
    let snapshot: WidgetSnapshot?

    var body: some View {
        if let snapshot = snapshot, let job = snapshot.featured {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(job.isExpired == true ? Color.red : stateColor(job.state))
                        .frame(width: 7, height: 7)
                    Text(job.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let left = job.expiresLeft {
                        Text(left)
                            .font(.system(size: 9, weight: job.isExpired == true ? .semibold : .regular))
                            .foregroundStyle(job.isExpired == true ? Color.red : Color.primary.opacity(0.62))
                            .lineLimit(1)
                    }
                }
                // Where the job lives — the one context line the widget keeps
                // (everything else lives in the popover).
                if let project = job.project, !project.isEmpty {
                    Text(project)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.primary.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if job.state == "RUNNING" {
                    if !snapshot.charts.isEmpty {
                        // Tabs + live value + plot + stats — the popover's chart.
                        WidgetChartBlock(charts: snapshot.charts, selectedTab: snapshot.selectedTab)
                    } else {
                        // Stream not connected yet — the compact metrics.
                        HStack(alignment: .bottom, spacing: 18) {
                            BigMetric(label: "cpu", value: percentText(job.cpuPercent), color: .blue)
                            if job.gpuPercent != nil {
                                BigMetric(label: "gpu", value: percentText(job.gpuPercent), color: .pink)
                            }
                            if let vram = memoryPair(job) {
                                BigMetric(label: "vram", value: vram, color: .orange)
                            }
                            Spacer()
                        }
                        SparklineStrip(values: job.cpuSeries, color: .blue)
                            .frame(height: 18)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("OTHER JOBS")
                            .font(.system(size: 7.5, weight: .semibold))
                            .tracking(1.0)
                            .foregroundStyle(Color.primary.opacity(0.62))
                        Spacer(minLength: 2)
                        // Two rows fit the large widget's height budget; the
                        // rest is counted here instead of overflowing.
                        let hidden = snapshot.jobs.filter { $0.id != job.id }.count - 2
                        if hidden > 0 {
                            Text("+\(hidden) more")
                                .font(.system(size: 8))
                                .foregroundStyle(Color.primary.opacity(0.5))
                        }
                    }
                    let others = snapshot.jobs.filter { $0.id != job.id }.prefix(2)
                    if others.isEmpty {
                        Text("no other active jobs")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.primary.opacity(0.62))
                    }
                    ForEach(Array(others), id: \.id) { other in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(other.isExpired == true ? Color.red : stateColor(other.state))
                                .frame(width: 5, height: 5)
                            Text(other.title)
                                .font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(other.project ?? "")
                                .font(.system(size: 9))
                                .foregroundStyle(Color.primary.opacity(0.55))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 2)
                            if other.state != "RUNNING" {
                                Text(other.state.replacingOccurrences(of: "_", with: " ").lowercased())
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(Color.primary.opacity(0.55))
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        } else if snapshot != nil {
            VStack(alignment: .leading, spacing: 6) {
                Text("No active jobs")
                    .font(.system(size: 14, weight: .semibold))
                Text("Your jobs appear here as soon as one starts — the full overview lives in the menu-bar app.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.primary.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        } else {
            Text("No active jobs")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - Pieces

private func stateColor(_ state: String) -> Color {
    switch state {
    case "RUNNING": return .green
    case "IN_QUEUE": return .orange
    default: return .gray
    }
}

private func formatGib(_ bytes: Double) -> String {
    String(format: "%.1f GiB", bytes / 1_073_741_824)
}

private func memoryText(_ job: WidgetJobSnapshot) -> String? {
    guard let used = job.memUsed else { return nil }
    if let total = job.memTotal, total > 0 {
        return String(format: "%.0f%%", used / total * 100)
    }
    return formatGib(used)
}

private func formatRate(_ bytes: Double) -> String {
    let mb = bytes / 1_048_576
    if mb >= 1 { return String(format: "%.1f MB/s", mb) }
    return String(format: "%.0f KB/s", bytes / 1024)
}

private func networkText(_ job: WidgetJobSnapshot) -> String? {
    guard let netIn = job.netIn else { return nil }
    let netOut = job.netOut ?? 0
    return "↓ \(formatRate(netIn))  ↑ \(formatRate(netOut))"
}
