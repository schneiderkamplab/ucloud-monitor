import Foundation
import SwiftUI

// MARK: - Compact snapshot shared between the host app and the widget extension
//
// The host app polls + streams and writes this file; the WidgetKit extension
// only reads it inside its timeline provider. The snapshot crosses the
// sandbox via the extension's own container (see SnapshotStore).

struct WidgetSnapshot: Codable {
    var updatedAt: Double
    var environment: String?
    var username: String?
    /// The job the user picked (widget tap or popover selection), if any.
    var featuredId: String?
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

    static func write(_ snapshot: WidgetSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        for url in candidateURLs {
            let directory = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Atomic replace so the widget extension never reads a torn file.
            let temp = directory.appendingPathComponent("widget-snapshot.tmp")
            if (try? data.write(to: temp, options: .atomic)) != nil {
                _ = try? FileManager.default.replaceItemAt(url, withItemAt: temp)
            }
        }
    }

    static func load() -> WidgetSnapshot? {
        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) {
                return snapshot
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

func timeLeft(_ expiresAt: Double?) -> String? {
    guard let expiresAt = expiresAt, expiresAt > 0 else { return nil }
    let remaining = expiresAt - Date().timeIntervalSince1970 * 1000
    if remaining <= 0 { return "expired" }
    let hours = Int(remaining / 3_600_000)
    let minutes = Int(remaining / 60_000) % 60
    if hours > 48 { return String(format: "%dd", hours / 24) }
    if hours > 0 { return String(format: "%dh %02dm", hours, minutes) }
    return String(format: "%dm", max(0, minutes))
}

/// A job whose expiry has passed while the backend still lists it as
/// RUNNING (the provider hasn't reaped it yet). Presented as a red
/// "expired" everywhere instead of a green running state.
func isJobExpired(_ expiresAt: Double?) -> Bool {
    guard let expiresAt = expiresAt, expiresAt > 0 else { return false }
    return expiresAt - Date().timeIntervalSince1970 * 1000 <= 0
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
