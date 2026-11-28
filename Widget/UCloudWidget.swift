import SwiftUI
import WidgetKit

// MARK: - Timeline

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: SnapshotStore.load() ?? sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(SnapshotEntry(date: Date(), snapshot: SnapshotStore.load() ?? sample))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        // The host app pushes fresh snapshots and calls reloadTimelines —
        // those are the budget-limited updates. The extra minute-spaced
        // entries ride on top for free: WidgetKit swaps timeline entries
        // locally without spending budget, which keeps the countdown chips
        // ("2h 14m left") and the expired flag ticking between reloads.
        let snapshot = SnapshotStore.load()
        let start = Date()
        let span = 40
        let entries = (0...span).map { step in
            SnapshotEntry(date: start.addingTimeInterval(Double(step) * 60), snapshot: snapshot)
        }
        // Safety net when the app is not running (it can't fetch anyway —
        // entries would only get staler).
        completion(Timeline(entries: entries, policy: .after(start.addingTimeInterval(Double(span + 1) * 60))))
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

// MARK: - Widget

struct UCloudJobsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UCloudJobs", provider: SnapshotProvider()) { entry in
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
                        .fill(isJobExpired(job.expiresAt) ? Color.red : stateColor(job.state))
                        .frame(width: 6, height: 6)
                    Text(job.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    if let left = timeLeft(job.expiresAt) {
                        Text(left)
                            .font(.system(size: 8.5, weight: isJobExpired(job.expiresAt) ? .semibold : .regular))
                            .foregroundStyle(isJobExpired(job.expiresAt) ? Color.red : Color.secondary)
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
                .minimumScaleFactor(0.5)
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

    private var active: WidgetChartSnapshot? {
        charts.first(where: { $0.tab == (selectedTab ?? charts.first?.tab) }) ?? charts.first
    }

    var body: some View {
        if let chart = active, chart.current.contains(where: { $0 != nil }) {
            VStack(alignment: .leading, spacing: 7) {
                if !compact {
                    tabs
                    liveValue(chart)
                }
                plot(chart)
                if !compact {
                    stats
                }
            }
        }
    }

    // Natural-width pills in one tidy row — no uniform grid slots.
    private var tabs: some View {
        HStack(spacing: 5) {
            ForEach(charts, id: \.tab) { chart in
                let isActive = chart.tab == (selectedTab ?? charts.first?.tab)
                Link(destination: tabURL(chart.tab)) {
                    HStack(spacing: 3.5) {
                        Image(systemName: tabSymbol(chart.tab))
                            .font(.system(size: 8, weight: .medium))
                        Text(shortTab(chart.tab))
                            .font(.system(size: 9.5, weight: isActive ? .semibold : .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.62))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            isActive
                                ? accent(chart.tab).opacity(0.26)
                                : Color.primary.opacity(0.07))
                    )
                }
            }
        }
    }

    private func liveValue(_ chart: WidgetChartSnapshot) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            ForEach(Array(chart.current.enumerated()), id: \.offset) { index, value in
                if let value = value {
                    HStack(spacing: 3.5) {
                        Circle()
                            .fill(seriesColor(chart.tab, index))
                            .frame(width: 4.5, height: 4.5)
                        Text(verbatim: formatVizValue(value, unit: chart.yUnit))
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(seriesColor(chart.tab, index))
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        if index < chart.names.count {
                            Text(verbatim: shortSeriesLabel(chart.names[index]))
                                .font(.system(size: 8.5))
                                .foregroundStyle(Color.primary.opacity(0.62))
                                .lineLimit(1)
                        }
                    }
                }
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
    if lower.contains("gpu memory") { return "memorychip" }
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
                            .fill(stateColor(job.state))
                            .frame(width: 6, height: 6)
                        Text(job.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        ProjectChip(label: snapshot.projectLabel)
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
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Text("OTHER JOBS")
                            .font(.system(size: 7.5, weight: .semibold))
                            .tracking(1.0)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        FilterChip(label: snapshot.filterLabel)
                    }
                    let others = snapshot.jobs.filter { $0.id != job.id }.prefix(4)
                    if others.isEmpty {
                        Text("—")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(others), id: \.id) { other in
                        Link(destination: jobSelectURL(other)) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(stateColor(other.state))
                                    .frame(width: 5, height: 5)
                                Text(other.title)
                                    .font(.system(size: 10, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 2)
                                if other.isMine {
                                    Text("you")
                                        .font(.system(size: 7, weight: .bold))
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: 130, alignment: .leading)
            }
            // No .widgetURL (same macOS interception issue as the large
            // widget) — the Links handle every interaction.
        } else if let snapshot = snapshot {
            // Same rule as the large widget: keep the chips visible in the
            // empty state, so cycling can never strand the user.
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text("No active jobs")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    ProjectChip(label: snapshot.projectLabel)
                    FilterChip(label: snapshot.filterLabel)
                }
                Text("Nothing running in this scope — tap a chip to switch views.")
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
        if let snapshot = snapshot, snapshot.filterIsAll == true, !snapshot.jobs.isEmpty {
            // "All users" filter: an overview of every listed job, not one
            // featured job — a single deep dive misreads as "this is the
            // state of the world" when everyone's jobs are in scope.
            LargeOverviewView(snapshot: snapshot)
        } else if let snapshot = snapshot, let job = snapshot.featured {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isJobExpired(job.expiresAt) ? Color.red : stateColor(job.state))
                        .frame(width: 7, height: 7)
                    Text(job.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // One scope chip that cycles personal → projects → all on
                    // tap — WidgetKit has no real dropdown menus, so this is
                    // the widget-native pattern (same as the medium widget).
                    // The full picker lives in the popover's scope menu.
                    ProjectChip(label: snapshot.projectLabel)
                    FilterChip(label: snapshot.filterLabel)
                    if let left = timeLeft(job.expiresAt) {
                        Text(left)
                            .font(.system(size: 9, weight: isJobExpired(job.expiresAt) ? .semibold : .regular))
                            .foregroundStyle(isJobExpired(job.expiresAt) ? Color.red : Color.primary.opacity(0.62))
                            .lineLimit(1)
                    }
                }
                // Whose job this is — right under the title, like the
                // popover's detail line ("terminal-ubuntu · by Federico…").
                if let ownerLine = ownerLine(job) {
                    Text(ownerLine)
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
                        Link(destination: jobSelectURL(other)) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(stateColor(other.state))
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
                                if other.isMine {
                                    Text("you")
                                        .font(.system(size: 7, weight: .bold))
                                        .foregroundStyle(.orange)
                                }
                                if other.state != "RUNNING" {
                                    Text(other.state.replacingOccurrences(of: "_", with: " ").lowercased())
                                        .font(.system(size: 8.5))
                                        .foregroundStyle(Color.primary.opacity(0.55))
                                }
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            // NOTE: no .widgetURL here — on macOS it intercepts every tap and
            // swallows the pill/row/chip Links. All interaction goes through
            // the Links.
        } else if let snapshot = snapshot {
            // The current scope/filter has no jobs — but the chips must stay
            // visible: otherwise cycling can strand the user here with no
            // way back from the widget itself.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("No active jobs")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    ProjectChip(label: snapshot.projectLabel)
                    FilterChip(label: snapshot.filterLabel)
                }
                Text("Nothing running in this scope — tap the scope or people chip to switch views.")
                    .font(.system(size: 9.5))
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

/// "All users" overview: one compact row per listed job — state dot, title,
/// owner, time left and the two headline utilization numbers — instead of the
/// single featured-job deep dive. Tapping a row opens that job in the
/// popover; the chips keep their cycle behavior (tap the "all" chip to switch
/// to a specific view, which returns to the featured-job layout).
struct LargeOverviewView: View {
    let snapshot: WidgetSnapshot

    private var runningCount: Int {
        snapshot.jobs.filter { $0.state == "RUNNING" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(runningCount > 0 ? "\(runningCount) running" : "\(snapshot.jobs.count) jobs")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 6)
                ProjectChip(label: snapshot.projectLabel)
                FilterChip(label: snapshot.filterLabel)
            }
            let rows = snapshot.jobs.prefix(6)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(rows), id: \.id) { job in
                    JobOverviewRow(job: job)
                }
                let hidden = snapshot.jobs.count - rows.count
                if hidden > 0 {
                    Text("+\(hidden) more")
                        .font(.system(size: 9))
                        .foregroundStyle(Color.primary.opacity(0.5))
                        .padding(.leading, 12)
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            // Anchors the bottom edge so few jobs don't leave the widget
            // feeling half-drawn.
            HStack(spacing: 4) {
                let owners = Set(snapshot.jobs.compactMap { $0.owner }).count
                Text(owners > 0 ? "\(owners) owners" : "your jobs")
                Text("·")
                Text("updated " + Self.timeFormatter.string(from: Date(timeIntervalSince1970: snapshot.updatedAt)))
            }
            .font(.system(size: 8.5))
            .foregroundStyle(Color.primary.opacity(0.5))
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

private struct JobOverviewRow: View {
    let job: WidgetJobSnapshot

    var body: some View {
        Link(destination: jobSelectURL(job)) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(isJobExpired(job.expiresAt) ? Color.red : stateColor(job.state))
                        .frame(width: 7, height: 7)
                    Text(job.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    if isJobExpired(job.expiresAt) {
                        Text("expired")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.red)
                    } else if let left = timeLeft(job.expiresAt) {
                        Text(left)
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.primary.opacity(0.62))
                            .monospacedDigit()
                    } else if job.state == "IN_QUEUE" {
                        Text("queued")
                            .font(.system(size: 9.5))
                            .foregroundStyle(Color.primary.opacity(0.5))
                    }
                }
                HStack(spacing: 5) {
                    if let owner = ownerLine(job) {
                        Text(owner)
                            .font(.system(size: 9))
                            .foregroundStyle(Color.primary.opacity(0.6))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 6)
                    if let cpu = job.cpuPercent {
                        metric("CPU", cpu, color: .blue)
                    }
                    if let gpu = job.gpuPercent {
                        metric("GPU", gpu, color: .pink)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func metric(_ label: String, _ value: Double, color: Color) -> some View {
        HStack(spacing: 2.5) {
            Text(label)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(color.opacity(0.8))
            Text(String(format: "%.0f%%", value))
                .font(.system(size: 9, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(color)
        }
    }
}

// MARK: - Pieces

/// Tappable chip that cycles the user filter (all → me → each user).
/// The label comes from the snapshot; the tap asks the app to advance it.
/// A specific filter ("me" or a username) tints the chip, so the current
/// viewing context reads at a glance; "all" stays neutral.
struct FilterChip: View {
    let label: String?

    var body: some View {
        if let label = label {
            let active = label != "all"
            Link(destination: URL(string: "ucloud-monitor://filter/cycle")!) {
                HStack(spacing: 3) {
                    Image(systemName: "person.2")
                        .font(.system(size: 6.5, weight: .semibold))
                    Text(label)
                        .font(.system(size: 8.5, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 5.5, weight: .bold))
                }
                .foregroundStyle(active ? Color.blue : .primary.opacity(0.75))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(active ? Color.blue.opacity(0.18) : Color.primary.opacity(0.08)))
            }
        }
    }
}

/// Project-scope chip row — the closest a widget gets to a dropdown:
/// every scope is directly tappable, the current one highlighted.
struct ProjectChipsRow: View {
    let projects: [WidgetProjectRef]?

    var body: some View {
        if let projects = projects, projects.count > 1 {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    chips(projects)
                }
                // Two tidy rows when one line can't hold every scope.
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        chips(Array(projects.prefix((projects.count + 1) / 2)))
                    }
                    HStack(spacing: 5) {
                        chips(Array(projects.suffix(projects.count / 2)))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func chips(_ refs: [WidgetProjectRef]) -> some View {
        ForEach(refs, id: \.id) { ref in
            Link(destination: URL(string: "ucloud-monitor://project/" + ref.id)!) {
                Text(ref.label)
                    .font(.system(size: 9, weight: ref.isCurrent ? .bold : .medium))
                    .lineLimit(1)
                    .foregroundStyle(ref.isCurrent ? Color.primary : Color.primary.opacity(0.66))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule().fill(
                            ref.isCurrent
                                ? Color.accentColor.opacity(0.28)
                                : Color.primary.opacity(0.08)))
            }
        }
    }
}

/// Project-scope chip: tapping cycles personal → projects → everything.
struct ProjectChip: View {
    let label: String?

    var body: some View {
        if let label = label {
            Link(destination: URL(string: "ucloud-monitor://project/cycle")!) {
                HStack(spacing: 3) {
                    Image(systemName: "folder")
                        .font(.system(size: 6.5, weight: .semibold))
                    Text(label)
                        .font(.system(size: 8.5, weight: .semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 5.5, weight: .bold))
                }
                .foregroundStyle(.primary.opacity(0.75))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        }
    }
}

private func stateColor(_ state: String) -> Color {
    switch state {
    case "RUNNING": return .green
    case "IN_QUEUE": return .orange
    default: return .gray
    }
}

/// "by MariusOrtega" / "your job" — the owner line under the widget title,
/// so it's always obvious whose job is on display.
private func ownerLine(_ job: WidgetJobSnapshot) -> String? {
    if job.isMine { return "your job" }
    guard let owner = job.owner, !owner.isEmpty else { return nil }
    let short = owner.split(separator: "#").first.map(String.init) ?? owner
    return "by " + short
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
