import SwiftUI

// MARK: - Formatting helpers

func formatGib(_ bytes: Double?) -> String {
    guard let bytes = bytes, bytes > 0 else { return "—" }
    return String(format: "%.1f GiB", bytes / 1_073_741_824)
}

func formatSize(_ bytes: Double) -> String {
    let units: [(Double, String)] = [(1_099_511_627_776, "TiB"), (1_073_741_824, "GiB"), (1_048_576, "MiB")]
    for (factor, suffix) in units where bytes >= factor {
        return String(format: "%.1f %@", bytes / factor, suffix)
    }
    return String(format: "%.0f KiB", bytes / 1024)
}

func formatVizValue(_ value: Double, unit: Int) -> String {
    switch unit {
    case 3:
        return value >= 100 ? String(format: "%.0f%%", value) : String(format: "%.1f%%", value)
    case 2:
        return String(format: "%.1f%%", value * 100)
    case 4: return formatSize(value)
    case 5: return formatSize(value) + "/s"
    case 6:
        return Date(timeIntervalSince1970: value / 1000).formatted(date: .omitted, time: .standard)
    default:
        return value >= 1000 ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}

func formatTimeLeft(_ expiresAt: Double?) -> String? {
    guard let expiresAt = expiresAt, expiresAt > 0 else { return nil }
    let remaining = expiresAt - Date().timeIntervalSince1970 * 1000
    if remaining <= 0 { return "expired" }
    let hours = Int(remaining / 3_600_000)
    let minutes = Int(remaining / 60_000) % 60
    if hours > 48 { return String(format: "%dd left", hours / 24) }
    if hours > 0 { return String(format: "%dh %dm left", hours, minutes) }
    return String(format: "%dm left", minutes)
}

// MARK: - Accents (data-series colors; text itself stays adaptive)

enum Vibe {
    static let blue = Color(red: 0.30, green: 0.56, blue: 1.00)
    static let purple = Color(red: 0.62, green: 0.48, blue: 0.98)
    static let pink = Color(red: 0.94, green: 0.42, blue: 0.70)
    static let orange = Color(red: 0.96, green: 0.55, blue: 0.22)
    static let green = Color(red: 0.16, green: 0.75, blue: 0.55)
    static let red = Color(red: 0.96, green: 0.30, blue: 0.30)

    static func accent(forTab tab: String) -> Color {
        let lower = tab.lowercased()
        if lower.contains("gpu memory") { return orange }
        if lower.contains("gpu") { return pink }
        if lower.contains("memory") { return purple }
        if lower.contains("network") { return green }
        return blue
    }

    static func accent(forState state: String) -> Color {
        switch state {
        case "RUNNING": return green
        case "IN_QUEUE": return orange
        case "CANCELING": return pink
        default: return Color.secondary
        }
    }

    static func symbol(forIcon icon: Int) -> String {
        switch icon {
        case 2: return "cpu"
        case 3: return "desktopcomputer"
        case 4: return "memorychip"
        case 5: return "network"
        case 6: return "folder"
        case 7: return "externaldrive"
        case 9: return "info.circle"
        case 10: return "exclamationmark.triangle"
        default: return "waveform.path.ecg"
        }
    }
}

// MARK: - Popover — Stocks-inspired: list pane + detail pane on adaptive glass

struct PopoverView: View {
    @ObservedObject var model: MonitorModel
    @State private var showSettingsPane = false
    @State private var showStatus = false

    var body: some View {
        ZStack {
            // Comfort over light windows: the NSPopover's system glass alone
            // goes too see-through when a white document sits behind it, so
            // a thick material carries the contrast (still softly translucent,
            // with the brand tint layered on top).
            Rectangle().fill(.thickMaterial)
            LinearGradient(
                colors: [Vibe.blue.opacity(0.08), Vibe.purple.opacity(0.04), Vibe.orange.opacity(0.04)],
                startPoint: .topTrailing, endPoint: .bottomLeading)
            VStack(spacing: 0) {
                if showSettingsPane {
                    // Settings live inside the popover as their own page —
                    // a sheet overflowed the popover's bounds and read
                    // half-finished.
                    settingsHeader
                    Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
                    SettingsPane(model: model)
                } else {
                    header
                    controls

                    Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)

                    if model.needsRelogin {
                        notConnected
                    } else if model.jobs.isEmpty {
                        emptyState(model.lastError)
                    } else {
                        twoPane
                    }
                }

                Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
                footer
                    .sheet(isPresented: $showStatus) {
                        StatusSheet(model: model)
                    }
            }
        }
        .frame(width: 530)
        .frame(maxHeight: 700)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onAppear {
            if model.debugOpenSheet == "settings" { showSettingsPane = true }
            if model.debugOpenSheet == "status" { showStatus = true }
        }
    }

    /// Slim title bar for the in-popover Settings page.
    private var settingsHeader: some View {
        HStack(spacing: 8) {
            Button {
                showSettingsPane = false
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Back")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Color.primary.opacity(0.72))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(Color.primary.opacity(0.07))
                )
            }
            .buttonStyle(.borderless)
            .help("Back to the job list")

            Spacer()

            Text("Settings")
                .font(.system(size: 13, weight: .semibold))

            Spacer()

            // Balances the back pill so the title stays centered.
            Color.clear
                .frame(width: 62, height: 10)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            // The app's own icon (the U + rocket squircle) — one source of
            // truth with the bundle icon, so rebranding stays automatic.
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 26, height: 26)
            Text("uCloud Monitor")
                .font(.system(size: 14, weight: .semibold))
            Spacer()
            if let updated = model.lastUpdated {
                Text(updated, style: .relative)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.primary.opacity(0.6))
            }
            Button {
                model.refreshNow()
            } label: {
                // Spins while a poll is in flight; static arrow otherwise.
                if model.isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.borderless)
            .help("Refresh now")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var controls: some View {
        HStack(spacing: 16) {
            ScopeMenu(model: model)
            UserMenu(model: model)
            Spacer()
            Button {
                model.openWeb()
            } label: {
                HStack(spacing: 3) {
                    Text("Open UCloud")
                        .font(.system(size: 11, weight: .semibold))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .bold))
                }
                .foregroundStyle(Vibe.blue)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private var notConnected: some View {
        // Onboarding: the bundled CLI performs the browser login
        // (`ucloud connect`) — no terminal, no manual token copying.
        VStack(alignment: .leading, spacing: 11) {
            if model.connectPhase == .running {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Signing in…")
                            .font(.system(size: 13, weight: .semibold))
                        Text("Finish the login in the browser window that just opened.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button("Cancel sign-in") { model.cancelConnect() }
                    .controlSize(.small)
            } else {
                Label("Connect to UCloud", systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                if case .failed(let message) = model.connectPhase {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(model.lastError ?? "The monitor needs a UCloud login to follow your jobs.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("A browser window opens for the UCloud login and the app picks up the token automatically — the same login the `ucloud` CLI uses.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        model.startConnect()
                    } label: {
                        Label("Sign in to UCloud", systemImage: "person.badge.key")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .controlSize(.small)
                    Button("Open UCloud") { model.openWeb() }
                        .controlSize(.small)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func emptyState(_ error: String?) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "moon.zzz")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text(error ?? "No active jobs")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open UCloud") { model.openWeb() }
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.bottom, 28)
    }

    /// Stocks layout: symbols list on the left, big chart + stats on the right.
    private var twoPane: some View {
        HStack(spacing: 0) {
            jobList
                .frame(width: 216)
            Rectangle()
                .fill(Color.primary.opacity(0.10))
                .frame(width: 1)
            JobDetailView(model: model)
                .frame(maxWidth: .infinity)
        }
        // Floor only: the detail content defines the real height, so the
        // window hugs it (no artificial height, no centered floating block).
        // The small floor keeps the window from jumping between a running
        // job (tall detail) and a finished one (short detail).
        .frame(minHeight: 360)
    }

    private var jobList: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 2) {
                if model.jobs.isEmpty {
                    // Initial load (or scope switch) — spinner instead of
                    // a silently empty column.
                    HStack(spacing: 7) {
                        ProgressView()
                            .controlSize(.small)
                        Text(model.lastError == nil ? "loading jobs…" : "no jobs")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                }
                ForEach(model.jobs) { row in
                    ListRowView(
                        model: model,
                        row: row,
                        isSelected: model.featuredJobId == row.id)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            // status.cloud.sdu.dk at a glance — the dot carries the level,
            // the text the most pressing thing. Click for the full list.
            Button {
                showStatus = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(StatusPalette.color(model.statusPage?.headline().level ?? ""))
                        .frame(width: 7, height: 7)
                    Text(model.statusPage?.headline().text ?? "Status…")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 180, alignment: .leading)
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(model.statusPage.map {
                "status.cloud.sdu.dk — \($0.banner) (checked \(Date(timeIntervalSince1970: $0.fetchedAt), style: .relative))"
            } ?? "status.cloud.sdu.dk")

            Spacer()

            Button {
                showSettingsPane.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Settings")

            Button {
                NSApp.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Quit ucloud-monitor")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

// MARK: - Status page

/// Semantic colors for the status page's green/yellow/red levels.
enum StatusPalette {
    static func color(_ level: String) -> Color {
        switch level {
        case "green": return .green
        case "yellow": return .yellow
        case "orange": return .orange
        case "red": return .red
        default: return .gray
        }
    }
}

/// What the eScience status page currently says — the detail behind the
/// footer pill: overall banner, per-service levels, ongoing incidents and
/// upcoming maintenance.
private struct StatusSheet: View {
    @ObservedObject var model: MonitorModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("UCloud status")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            if let snapshot = model.statusPage {
                let headline = snapshot.headline()
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle()
                        .fill(StatusPalette.color(headline.level))
                        .frame(width: 9, height: 9)
                    Text(headline.text)
                        .font(.system(size: 12.5, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(snapshot.services, id: \.name) { service in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(StatusPalette.color(service.level))
                                .frame(width: 7, height: 7)
                            Text(service.name)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Text(service.state)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !snapshot.ongoing.isEmpty {
                    eventList("Ongoing", snapshot.ongoing)
                }
                if !snapshot.upcoming.isEmpty {
                    eventList("Upcoming", snapshot.upcoming)
                }

                HStack {
                    Text("status.cloud.sdu.dk · checked \(Date(timeIntervalSince1970: snapshot.fetchedAt), style: .relative)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open status page") {
                        WebOpener.open(StatusPage.url)
                    }
                    .font(.system(size: 10.5))
                    .buttonStyle(.borderless)
                }
            } else {
                Text("status.cloud.sdu.dk could not be read. The app checks it every few minutes while it runs and shows the current state here.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(22)
        .frame(width: 390)
        .presentationBackground(.thickMaterial)
    }

    private func eventList(_ title: String, _ events: [StatusEvent]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(events, id: \.self) { event in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Circle()
                            .fill(StatusPalette.color(StatusSnapshot.levelForSeverity(event.severity)))
                            .frame(width: 7, height: 7)
                        Text(event.title)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(2)
                    }
                    Text(event.period)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                    if !event.summary.isEmpty {
                        Text(event.summary)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

// MARK: - Settings

/// Settings as a page inside the popover (a sheet overflowed the popover's
/// bounds and read half-finished). Reached through the gear in the footer,
/// back through the header's chevron; the footer stays visible so polling
/// keeps its controls either way.
private struct SettingsPane: View {
    @ObservedObject var model: MonitorModel

    /// Idle-minute choices for the auto-stop rules — 0 is the explicit Off.
    static let minuteChoices = [5, 10, 15, 30, 60]

    /// Browsers the system knows for http(s) — (display name, bundle id),
    /// discovered on appear so freshly installed browsers show up.
    @State private var browsers: [(name: String, id: String)] = []
    @State private var systemDefaultName = ""

    /// The caption under the browser picker — says what the system default
    /// currently is and that a missing browser falls back to it.
    private var browserCaption: String {
        var text = "Applies to Open UCloud, a job's open ↗ and the status page. "
        if model.preferredBrowser != "system" {
            text += "Falls back to the system default"
        } else {
            text += "macOS decides — the system default"
        }
        if !systemDefaultName.isEmpty {
            text += " is \(systemDefaultName)"
        }
        text += model.preferredBrowser != "system" ? " if it isn't installed." : "."
        // Why the choice exists at all: UCloud's web app has quirks in
        // Safari, which is why this app used to always prefer Chrome.
        text += " UCloud's web app misbehaves in Safari — Chrome is the known-good pick."
        return text
    }

    /// App display name for a browser's app URL (nil when the bundle can't
    /// be read — filtered out by the caller).
    private static func browserName(_ appURL: URL) -> String? {
        guard let bundle = Bundle(url: appURL) else { return nil }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
    }

    /// Bundle ids of real web browsers. urlsForApplications(toOpen:)
    /// returns EVERY app registered as an http(s) handler — terminals
    /// (iTerm2) and automation builds (Chrome for Testing) included — so
    /// the menu is filtered to actual browsers. Add ids here for new
    /// browsers; discovery still supplies name and menu presence.
    private static let knownBrowserBundleIds: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "org.chromium.Chromium",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "com.brave.Browser",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "company.thebrowser.Browser",          // Arc
        "com.duckduckgo.macos",
        "com.kagi.Orion",
    ]

    private func loadBrowsers() {
        let workspace = NSWorkspace.shared
        guard let https = URL(string: "https://ucloud.dk") else { return }
        var seen = Set<String>()
        var found: [(name: String, id: String)] = []
        for appURL in workspace.urlsForApplications(toOpen: https) {
            guard let name = Self.browserName(appURL),
                  let bundle = Bundle(url: appURL),
                  let id = bundle.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier,
                  Self.knownBrowserBundleIds.contains(id),
                  !seen.contains(id) else { continue }
            seen.insert(id)
            found.append((name, id))
        }
        browsers = found.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        if let defaultURL = workspace.urlForApplication(toOpen: https) {
            systemDefaultName = Self.browserName(defaultURL) ?? ""
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                settingsCard("Auto-stop idle jobs") {
                    VStack(alignment: .leading, spacing: 10) {
                        ruleRow("GPU jobs idle for", selection: $model.autoStopGpuMinutes)
                        ruleRow("CPU jobs idle for", selection: $model.autoStopCpuMinutes)
                        caption("Watches jobs you started. A job counts as idle while it stays below 5% of its allocated cores — on GPU machines the GPU must be quiet too. When a rule's timer runs out the job is stopped and you get a notification. GPU and CPU are separate rules; either, both or neither can be on.")
                    }
                }

                settingsCard("Notifications") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Notify when my jobs finish")
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Toggle("", isOn: $model.jobNotifications)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                        }
                        caption("A macOS notification when one of your jobs succeeds, fails or expires.")
                    }
                }

                settingsCard("Web browser") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Open UCloud links in")
                                .font(.system(size: 11.5))
                            Spacer()
                            BrowserMenu(model: model, browsers: browsers)
                        }
                        caption(browserCaption)
                    }
                }

                settingsCard("Refresh cadence") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Job list refetches every")
                                .font(.system(size: 11.5))
                            Spacer()
                            PillPicker(choices: [
                                ("3 s", 3.0), ("5 s", 5.0), ("15 s", 15.0),
                                ("30 s", 30.0), ("1 min", 60.0),
                            ], selection: $model.pollInterval)
                        }
                        caption("Paces only the background re-fetch of the job list (and the auto-stop check that rides along). The live charts stream over a websocket whatever this is set to, tapping a job follows it immediately, and the header ↻ always forces a fresh fetch right now. The API answers in a beat or two, so shorter settings mostly add traffic; 5 s suits an active session, 1 min is plenty for keeping an eye on long runs.")
                    }
                }

                caption("macOS asks for notification permission the first time one of these is turned on. If banners never appear, check System Settings → Notifications → ucloud-monitor.")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
        }
        .frame(maxWidth: .infinity)
        .onAppear { loadBrowsers() }
    }

    /// A titled, softly filled group — the card look the detail pane's
    /// stat grid already uses.
    private func settingsCard<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(0.6)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }

    private func ruleRow(_ title: String, selection: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
            Spacer()
            PillPicker(
                choices: [("Off", 0)] + Self.minuteChoices.map { ("\($0)", $0) },
                selection: selection)
            Text("min")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The browser dropdown for the settings' Web browser card — System default
/// first (macOS picks), then every browser the system knows, checkmark on
/// the chosen one. Same quiet-menu look as the header's scope menu.
private struct BrowserMenu: View {
    @ObservedObject var model: MonitorModel
    let browsers: [(name: String, id: String)]

    private var isSystem: Bool { model.preferredBrowser == "system" }

    /// What the closed menu reads — the chosen browser's name, or a hint
    /// when that browser has been uninstalled since it was picked.
    private var currentName: String {
        if isSystem { return "System default" }
        return browsers.first(where: { $0.id == model.preferredBrowser })?.name
            ?? "Unavailable browser"
    }

    var body: some View {
        Menu {
            Button {
                model.preferredBrowser = "system"
            } label: {
                HStack {
                    Image(systemName: isSystem ? "checkmark" : "globe")
                        .font(.system(size: 9, weight: .semibold))
                    Text("System default")
                }
            }
            if !browsers.isEmpty {
                Divider()
                ForEach(browsers, id: \.id) { browser in
                    Button {
                        model.preferredBrowser = browser.id
                    } label: {
                        HStack {
                            Image(systemName: model.preferredBrowser == browser.id ? "checkmark" : "globe")
                                .font(.system(size: 9, weight: .semibold))
                            Text(browser.name)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "globe")
                    .font(.system(size: 9.5, weight: .medium))
                Text(currentName)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.55))
            }
            .foregroundStyle(Color.primary.opacity(0.72))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

/// A row of exclusive choice pills — the tab pill's look, reused for the
/// settings' discrete options so nothing drops into a native dropdown.
private struct PillPicker<Value: Hashable>: View {
    let choices: [(String, Value)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 4) {
            ForEach(choices.indices, id: \.self) { index in
                let (label, value) = choices[index]
                let selected = value == selection
                Button {
                    selection = value
                } label: {
                    Text(label)
                        .font(.system(size: 10, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Vibe.blue : Color.primary.opacity(0.6))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(selected ? Vibe.blue.opacity(0.16) : Color.primary.opacity(0.06))
                        )
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

// MARK: - Quiet menus

private struct ScopeMenu: View {
    @ObservedObject var model: MonitorModel

    var body: some View {
        Menu {
            Button("Personal workspace") { model.selectProject(id: nil) }
            if !model.projects.isEmpty {
                Divider()
                Button("Everything (personal + all projects)") { model.selectProject(id: "@all-projects") }
                Divider()
                ForEach(model.projects) { project in
                    Button(project.title ?? project.id) {
                        model.selectProject(id: project.id)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 9.5, weight: .medium))
                Text(model.selectedProjectTitle)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.55))
            }
            .foregroundStyle(Color.primary.opacity(0.72))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct UserMenu: View {
    @ObservedObject var model: MonitorModel

    var body: some View {
        Menu {
            Button("All users") { model.selectUser(.all) }
            Button("Only me") { model.selectUser(.onlyMe) }
            if !model.users.isEmpty {
                Divider()
                ForEach(model.users, id: \.self) { user in
                    Button(user) { model.selectUser(.user(user)) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "person")
                    .font(.system(size: 9.5, weight: .medium))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(Color.primary.opacity(0.55))
            }
            .foregroundStyle(Color.primary.opacity(0.72))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private var label: String {
        switch model.userFilter {
        case .all: return "All users"
        case .onlyMe: return "Only me"
        case .user(let name): return name
        }
    }
}

// MARK: - List row (left pane)

/// Star control: which widget size(s) show this job. Lives in the job rows
/// and in the detail header. The choice is instant — the next snapshot push
/// carries it and the widget reloads within seconds; no Edit-Widget sheet,
/// no picker roundtrip.
struct WidgetStarMenu: View {
    @ObservedObject var model: MonitorModel
    let row: JobRow
    /// Rows use mini; the detail header's star sits next to a 16pt title
    /// and reads better at small.
    var controlSize: ControlSize = .mini

    /// The one size this job holds (a job carries at most one star).
    private var starredSize: String? { model.widgetStarSizes(jobId: row.id).first }

    var body: some View {
        if row.isMine {
            Menu {
                ForEach(MonitorModel.widgetSizes, id: \.self) { size in
                    Button {
                        model.toggleWidgetStar(jobId: row.id, size: size)
                    } label: {
                        HStack {
                            Image(systemName: starredSize == size ? "checkmark" : "star")
                                .font(.system(size: 9, weight: .semibold))
                            Text("\(size.capitalized) widget")
                        }
                    }
                }
            } label: {
                // NOTE: macOS Menu labels render bare images through the
                // platform's own styling — .font and .foregroundStyle on the
                // image are ignored (it comes out big and white). What DOES
                // get through: .controlSize on the Menu (size) and .tint
                // (color, opacity included). Verified by render test.
                Image(systemName: starredSize == nil ? "star" : "star.fill")
                    .font(.system(size: 8.5, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .controlSize(controlSize)
            .tint(starredSize == nil ? Color.primary.opacity(0.38) : Vibe.orange)
            .help(starredSize.map { "On the \($0) widget — click to move or remove it" }
                  ?? "Star this job for a widget size (small/medium/large)")
        }
    }
}

struct ListRowView: View {
    @ObservedObject var model: MonitorModel
    let row: JobRow
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isJobExpired(row.job.status?.expiresAt) ? Vibe.red : Vibe.accent(forState: row.state))
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(row.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if row.isMine {
                        Text("you")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(.orange)
                    }
                    // The star rides right after the job name — a job holds
                    // at most one (it picks which widget size shows it).
                    WidgetStarMenu(model: model, row: row)
                }
                Text(rowSubtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 2)
            // Expired rows say it once, in the subtitle — a second
            // "expired" here would just be noise.
            if let expiresAt = row.job.status?.expiresAt, expiresAt > 0, !isJobExpired(expiresAt) {
                Text(formatTimeLeft(expiresAt) ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.primary.opacity(0.09) : .clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        // Tap-to-select as a gesture rather than a Button: a Button nested
        // in another Button's label never receives its own clicks — the row
        // swallowed them, so the copy icon only ever selected the job.
        .onTapGesture {
            if row.isRunning {
                model.selectFeatured(id: row.id)
            }
        }
    }

    private var rowSubtitle: String {
        var parts: [String] = []
        if row.isMine == false, let owner = row.owner {
            parts.append(owner.split(separator: "#").first.map(String.init) ?? owner)
        }
        if let project = row.projectTitle {
            parts.append(project)
        }
        if isJobExpired(row.job.status?.expiresAt) {
            parts.append("expired")
        } else {
            parts.append(row.state.replacingOccurrences(of: "_", with: " ").lowercased())
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Detail pane (right) — the Stocks-style chart + stats

struct JobDetailView: View {
    @ObservedObject var model: MonitorModel
    @State private var copiedDetailSsh = false
    @State private var vscodeFeedback: (label: String, ok: Bool)?

    private var row: JobRow? {
        if let id = model.featuredJobId, let row = model.jobs.first(where: { $0.id == id }) {
            return row
        }
        return model.jobs.first
    }

    private var charts: [VizChart] { model.vizCharts }

    var body: some View {
        if let row = row {
            // Scroll absorbs whatever the (screen-capped) window can't show:
            // macOS clamps the popover to the space below the menu bar, so
            // the generous layout scrolls a little instead of overflowing
            // into the footer bar.
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 15) {
                    titleBlock(row)
                    if row.isRunning {
                        chartTabs
                        chartBlock
                    }
                    statsGrid(row)
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Select a job")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The per-job "open ↗" link to the job's properties page.
    private func openLink(_ row: JobRow) -> some View {
        Button {
            if let base = model.environmentURL, let url = URL(string: base + "/app/jobs/properties/" + row.id) {
                WebOpener.open(url)
            }
        } label: {
            HStack(spacing: 3) {
                Text("open")
                    .font(.system(size: 10, weight: .medium))
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7.5, weight: .semibold))
            }
            .foregroundStyle(Color.primary.opacity(0.55))
        }
        .buttonStyle(.borderless)
    }

    /// "+ time" menu — extends the job's allocation via `jobs.extend`, the
    /// same RPC the web client's +1/+8/+24 buttons and `ucloud job extend`
    /// use. Offered whenever a job has an expiry at all — an expired job is
    /// exactly the one worth rescuing.
    @ViewBuilder
    private func extendMenu(_ row: JobRow) -> some View {
        if let expiresAt = row.job.status?.expiresAt, expiresAt > 0 {
            Menu {
                ForEach([1, 8, 24], id: \.self) { hours in
                    Button(hours == 1 ? "+1 hour" : "+\(hours) hours") {
                        Task { await model.extendJob(row, hours: hours) }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    if model.extendingJobId == row.id {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "plus")
                            .font(.system(size: 7.5, weight: .semibold))
                        Text("time")
                            .font(.system(size: 10, weight: .medium))
                    }
                }
                .foregroundStyle(Vibe.blue)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Extend this job's allocation (spends project quota)")
        }
    }

    private func titleBlock(_ row: JobRow) -> some View {
        // Two groups with air between: the title row + detail line stay
        // tight, and the SSH chip sits on its own line below.
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 4) {
                // Title on its own line — it always gets the full pane width,
                // so long names never squeeze the state/time/open metadata
                // into truncation (the single-line variant did exactly that).
                // The star sits right after the job name.
                HStack(spacing: 6) {
                    Text(row.title)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    WidgetStarMenu(model: model, row: row, controlSize: .small)
                }
                .help(row.title)
                // Center-aligned, not baseline: the extend icon is image-only
                // and an image's baseline is its bottom edge — baseline
                // alignment made it sit visibly low next to the text chips.
                HStack(alignment: .center, spacing: 8) {
                    if isJobExpired(row.job.status?.expiresAt) {
                        // Expired-but-still-listed: lead with the fact, not
                        // the stale green state.
                        Text("expired")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Vibe.red)
                    } else {
                        Text(row.state.replacingOccurrences(of: "_", with: " ").lowercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Vibe.accent(forState: row.state))
                        timeLeftChip(row)
                    }
                    extendMenu(row)
                    if let feedback = model.extendFeedback, feedback.jobId == row.id {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 8, weight: .bold))
                            Text("+\(feedback.hours) h")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Vibe.green)
                        .transition(.scale(scale: 0.4, anchor: .leading).combined(with: .opacity))
                    }
                    Spacer(minLength: 8)
                    openLink(row)
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.6), value: model.extendFeedback)
                Text(detailLine(row))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.primary.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let ssh = row.sshCommand {
                // The whole command, visible and click-to-copy, plus a
                // "vscode" pill that opens the job over Remote-SSH.
                HStack(spacing: 5) {
                    Button {
                        copyToClipboard(ssh)
                        copiedDetailSsh = true
                        Task {
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            copiedDetailSsh = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: copiedDetailSsh ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 9, weight: .medium))
                            Text(sshDisplay(ssh))
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .foregroundStyle(copiedDetailSsh ? Vibe.green : Color.primary.opacity(0.72))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(copiedDetailSsh ? Vibe.green.opacity(0.12) : Color.primary.opacity(0.07))
                        )
                    }
                    .buttonStyle(.borderless)
                    .help("Copy: \(ssh)")

                    Button {
                        if let failure = model.openJobInVSCode(row) {
                            vscodeFeedback = (failure, false)
                            Task {
                                try? await Task.sleep(nanoseconds: 3_000_000_000)
                                vscodeFeedback = nil
                            }
                        } else {
                            vscodeFeedback = ("opening in VS Code", true)
                            Task {
                                try? await Task.sleep(nanoseconds: 1_600_000_000)
                                vscodeFeedback = nil
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: {
                                switch vscodeFeedback {
                                case .some(let feedback): return feedback.ok ? "checkmark" : "exclamationmark.triangle"
                                case .none: return "chevron.left.forwardslash.chevron.right"
                                }
                            }())
                                .font(.system(size: 9, weight: .medium))
                            Text(verbatim: {
                                switch vscodeFeedback {
                                case .some(let feedback): return feedback.label
                                case .none: return "vscode"
                                }
                            }())
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                        }
                        .foregroundStyle({
                            switch vscodeFeedback {
                            case .some(let feedback) where feedback.ok: return Vibe.green
                            case .some: return Vibe.red
                            case .none: return Color.primary.opacity(0.72)
                            }
                        }())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill({
                                    switch vscodeFeedback {
                                    case .some(let feedback) where feedback.ok: return Vibe.green.opacity(0.12)
                                    case .some: return Vibe.red.opacity(0.12)
                                    case .none: return Color.primary.opacity(0.07)
                                    }
                                }())
                        )
                    }
                    .buttonStyle(.borderless)
                    .help("Open this job in VS Code over Remote-SSH (keeps a ucloud-<id> host entry in ~/.ssh/config)")
                }
            }
        }
    }

    /// "Time left" chip in the header; orange once under an hour remains.
    @ViewBuilder
    private func timeLeftChip(_ row: JobRow) -> some View {
        if let expiresAt = row.job.status?.expiresAt, expiresAt > 0 {
            let remaining = expiresAt - Date().timeIntervalSince1970 * 1000
            if remaining > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                        .font(.system(size: 8.5, weight: .medium))
                    Text(formatTimeLeft(expiresAt) ?? "")
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(remaining < 3_600_000 ? Color.orange : Color.primary.opacity(0.62))
            } else {
                Text("expired")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Vibe.red)
            }
        }
    }

    private func detailLine(_ row: JobRow) -> String {
        var parts: [String] = []
        if let app = row.job.specification?.application {
            var appText = app.name ?? ""
            if let version = app.version { appText += " \(version)" }
            if !appText.isEmpty { parts.append(appText) }
        }
        if let projectTitle = row.projectTitle { parts.append(projectTitle) }
        if let owner = row.owner {
            parts.append("by " + (owner.split(separator: "#").first.map(String.init) ?? owner))
        }
        return parts.joined(separator: " · ")
    }

    private var chartTabs: some View {
        // Plain HStack of natural-width pills: deterministic single row.
        // (A LazyVGrid inside the scroll behaved unpredictably and left a
        // dead band above the chart; icons went too — they cost ~75pt and
        // forced label truncation.)
        HStack(spacing: 6) {
            ForEach(charts) { chart in
                let isActive = (model.vizSelectedTab ?? charts.first?.tab) == chart.tab
                Button {
                    model.vizSelectedTab = chart.tab
                } label: {
                    Text(shortTab(chart.tab))
                        .font(.system(size: 10, weight: isActive ? .semibold : .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.62))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(
                                isActive
                                    ? Vibe.accent(forTab: chart.tab).opacity(0.26)
                                    : Color.primary.opacity(0.07))
                        )
                }
                .buttonStyle(.borderless)
            }
        }
    }

    /// Compact tab names so every chart fits without scrolling.
    private func shortTab(_ tab: String) -> String {
        let lower = tab.lowercased()
        if lower.contains("gpu memory") { return "VRAM" }
        if lower.contains("gpu") { return "GPU" }
        if lower.contains("cpu") { return "CPU" }
        if lower.contains("memory") { return "Memory" }
        if lower.contains("network") { return "Network" }
        return tab
    }

    @ViewBuilder
    private var chartBlock: some View {
        let active = charts.first(where: { $0.tab == (model.vizSelectedTab ?? charts.first?.tab) })
            ?? charts.first
        if charts.isEmpty {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.small)
                Text(model.vizConnected ? "listening for telemetry…" : "connecting to job stream…")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
        } else if let chart = active {
            StocksChartView(chart: chart)
        }
    }

    private func statsGrid(_ row: JobRow) -> some View {
        let items = statItems(row)
        return VStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.10)).frame(height: 1)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 12) {
                ForEach(items, id: \.label) { item in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.label.uppercased())
                            .font(.system(size: 8, weight: .semibold))
                            .tracking(0.9)
                            .foregroundStyle(Color.primary.opacity(0.62))
                        Text(item.value)
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(item.accent.map { $0 } ?? Color.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.top, 14)
        }
    }

    private func statItems(_ row: JobRow) -> [(label: String, value: String, accent: Color?)] {
        var items: [(String, String, Color?)] = []

        // Live numbers from the featured job's telemetry stream.
        if row.id == model.featuredJobId || (model.featuredJobId == nil && row.isRunning) {
            for chart in charts {
                let lower = chart.tab.lowercased()
                guard let value = chart.current.first ?? nil else { continue }

                if lower.contains("cpu") {
                    let percent = chart.yMaximum.map { value / $0 * 100 }
                    let cores = value / 100
                    let total = chart.yMaximum.map { $0 / 100 }
                    var text = percent.map { String(format: "%.1f%%", $0) } ?? formatVizValue(value, unit: chart.yUnit)
                    if let total = total {
                        text += String(format: "  ·  %.1f of %.0f cores", cores, total)
                    }
                    items.append(("cpu", text, Vibe.blue))
                } else if lower.contains("gpu memory") {
                    if let total = chart.yMaximum {
                        items.append(("gpu memory", "\(formatSize(value)) / \(formatSize(total))", Vibe.orange))
                    } else {
                        items.append(("gpu memory", formatSize(value), Vibe.orange))
                    }
                } else if lower.contains("gpu") {
                    let percent = chart.yMaximum.map { value / $0 * 100 }
                    items.append(("gpu", percent.map { String(format: "%.1f%%", $0) } ?? formatVizValue(value, unit: chart.yUnit), Vibe.pink))
                } else if lower.contains("network") {
                    let outgoing = chart.current.count > 1 ? (chart.current[1] ?? 0) : 0
                    items.append(("network", "↓ \(formatSize(value))/s  ↑ \(formatSize(outgoing))/s", Vibe.green))
                } else if lower.contains("memory") {
                    if let total = chart.yMaximum {
                        items.append(("memory", "\(formatSize(value)) / \(formatSize(total))", Vibe.purple))
                    } else {
                        items.append(("memory", formatSize(value), Vibe.purple))
                    }
                }
            }
        } else if let utilization = row.utilization {
            if let used = utilization.usedCapacity?.cpu, let cap = utilization.capacity?.cpu {
                items.append(("cpu", String(format: "%.1f%% · %.1f of %.0f cores", used / cap * 100, used, cap), Vibe.blue))
            }
            if let used = utilization.usedCapacity?.memory, let cap = utilization.capacity?.memory {
                items.append(("memory", "\(formatSize(used)) / \(formatSize(cap))", Vibe.purple))
            }
            if let used = utilization.usedCapacity?.gpu, let cap = utilization.capacity?.gpu {
                items.append(("gpu", String(format: "%.1f%%", used / cap * 100), Vibe.pink))
            }
        }

        // Always-on metadata.
        if let startedAt = row.job.status?.startedAt, startedAt > 0 {
            let date = Date(timeIntervalSince1970: startedAt / 1000)
            items.append(("started", date.formatted(date: .abbreviated, time: .shortened), nil))
        }
        return items
    }
}

// MARK: - The Stocks-style chart

struct StocksChartView: View {
    let chart: VizChart

    /// Series colors follow the active tab's pill accent, so the graph reads
    /// as the same color as the tab it belongs to. Secondary series (network
    /// in/out, multi-GPU devices) rotate through the remaining accents so
    /// every line stays distinct — network is green with a blue partner.
    private func seriesColor(_ index: Int) -> Color {
        if index == 0 { return Vibe.accent(forTab: chart.tab) }
        let primary = Vibe.accent(forTab: chart.tab)
        let rest = [Vibe.blue, Vibe.pink, Vibe.purple, Vibe.green, Vibe.orange]
            .filter { $0 != primary }
        return rest[(index - 1) % rest.count]
    }

    /// Stocks autoscales the y-range to the visible data instead of pinning
    /// the axis at the hardware maximum (a job idling at 109% of 2400% would
    /// otherwise be a line glued to the floor).
    private func effectiveMaximum(_ windows: [[VizPoint]]) -> Double {
        let dataMax = windows.map { $0.map { $0.v }.max() ?? 0 }.max() ?? 0
        if let hardMax = chart.yMaximum {
            let floor = hardMax * 0.04
            return min(hardMax, max(dataMax * 1.3, floor))
        }
        return max(dataMax * 1.25, 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerValues
            plot
        }
    }

    private var windows: [[VizPoint]] {
        chart.data.map { Array($0.suffix(200)) }
    }

    private var headerValues: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            ForEach(Array(chart.series.enumerated()), id: \.offset) { index, series in
                HStack(spacing: 4) {
                    Circle()
                        .fill(seriesColor(index))
                        .frame(width: 5, height: 5)
                    Text(currentValue(index))
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(seriesColor(index))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Text(verbatim: shortSeriesLabel(series.name))
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(series.name)
                }
            }
            Spacer()
        }
    }

    private var plot: some View {
        let windows = windows
        let effMax = effectiveMaximum(windows)
        let effMin = chart.yMinimum ?? 0

        return HStack(alignment: .top, spacing: 0) {
            GeometryReader { geo in
                let size = geo.size
                ZStack {
                    // Gridlines at 0 / 50 / 100 % of the effective range.
                    VStack(spacing: 0) {
                        Rectangle().fill(Color.primary.opacity(0.16)).frame(height: 1)
                        Spacer(minLength: 0)
                        Rectangle().fill(Color.primary.opacity(0.09)).frame(height: 1)
                        Spacer(minLength: 0)
                        Rectangle().fill(Color.primary.opacity(0.20)).frame(height: 1)
                    }

                    ForEach(Array(chart.series.enumerated()), id: \.offset) { index, _ in
                        seriesPaths(index: index, size: size, effMax: effMax, effMin: effMin)
                    }
                }
            }
            .frame(height: 128)

            // Axis labels aligned with the gridlines.
            VStack(spacing: 0) {
                Text(verbatim: axisLabel(effMax))
                Spacer(minLength: 0)
                Text(verbatim: axisLabel(effMin + (effMax - effMin) / 2))
                Spacer(minLength: 0)
                Text(verbatim: axisLabel(effMin))
            }
            .font(.system(size: 8.5, weight: .medium).monospacedDigit())
            .foregroundStyle(Color.primary.opacity(0.55))
            .padding(.leading, 5)
            .frame(width: 52, alignment: .leading)
            .frame(height: 128)
        }
    }

    private func currentValue(_ index: Int) -> String {
        guard index < chart.current.count, let value = chart.current[index] else { return "—" }
        return formatVizValue(value, unit: chart.yUnit)
    }

    private func axisLabel(_ value: Double) -> String {
        switch chart.yUnit {
        case 3: return String(format: "%.0f%%", value)
        case 4: return formatSize(value)
        case 5: return formatSize(value) + "/s"
        default: return String(format: "%.0f", value)
        }
    }

    @ViewBuilder
    private func seriesPaths(index: Int, size: CGSize, effMax: Double, effMin: Double) -> some View {
        let points = normalizedPoints(index: index, size: size, effMax: effMax, effMin: effMin)
        if points.count > 1 {
            let color = seriesColor(index)
            Path { path in
                path.move(to: CGPoint(x: points[0].x, y: size.height))
                for point in points { path.addLine(to: point) }
                path.addLine(to: CGPoint(x: points[points.count - 1].x, y: size.height))
                path.closeSubpath()
            }
            .fill(
                LinearGradient(
                    colors: [color.opacity(0.25), color.opacity(0.0)],
                    startPoint: .top, endPoint: .bottom)
            )
            Path { path in
                path.move(to: points[0])
                for point in points.dropFirst() { path.addLine(to: point) }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            // Live dot at the newest sample.
            Circle()
                .fill(color)
                .frame(width: 3.5, height: 3.5)
                .shadow(color: color.opacity(0.7), radius: 2.5)
                .position(points[points.count - 1])
        }
    }

    private func normalizedPoints(index: Int, size: CGSize, effMax: Double, effMin: Double) -> [CGPoint] {
        guard index < chart.data.count else { return [] }
        let window = Array(chart.data[index].suffix(200))
        guard !window.isEmpty, size.width > 0, size.height > 0 else { return [] }

        let maximum = max(effMax, effMin + 0.001)
        let span = maximum - effMin

        let count = max(1, window.count - 1)
        return window.enumerated().map { position, sample in
            let x = size.width * CGFloat(position) / CGFloat(count)
            let fraction = (sample.v - effMin) / span
            let y = size.height - CGFloat(max(0, min(1, fraction))) * (size.height - 4) - 2
            return CGPoint(x: x, y: y)
        }
    }
}

// MARK: - Small shared bits

/// Places text on the general pasteboard.
/// `ssh ucloud@ssh.cloud.sdu.dk -p 6948` → `ucloud@ssh.cloud.sdu.dk:6948` —
/// the pill's label drops the syntax padding (the `ssh` prefix and `-p`
/// flag) so the whole endpoint fits without truncating the hostname. The
/// copy button and tooltip still carry the full, ready-to-run command.
func sshDisplay(_ command: String) -> String {
    var rest = command.hasPrefix("ssh ") ? String(command.dropFirst(4)) : command
    rest = rest.trimmingCharacters(in: .whitespaces)
    guard let range = rest.range(of: " -p ") else { return command }
    let target = String(rest[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
    let port = String(rest[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    guard !target.isEmpty, !port.isEmpty, !port.contains(" ") else { return command }
    return "\(target):\(port)"
}

func copyToClipboard(_ text: String) {
    let board = NSPasteboard.general
    board.clearContents()
    board.setString(text, forType: .string)
}

struct CapsLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 8, weight: .semibold))
            .tracking(1.0)
            .foregroundStyle(Color.primary.opacity(0.62))
    }
}

struct Sparkline: View {
    let values: [Double]

    var body: some View {
        GeometryReader { geo in
            let points = normalized(width: geo.size.width, height: geo.size.height)
            if points.count > 1 {
                Path { path in
                    path.move(to: points[0])
                    for point in points.dropFirst() { path.addLine(to: point) }
                }
                .stroke(Vibe.blue, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func normalized(width: CGFloat, height: CGFloat) -> [CGPoint] {
        guard !values.isEmpty else { return [] }
        let maxValue = max(100, (values.max() ?? 0))
        guard maxValue > 0, width > 0, height > 0 else { return [] }
        let step = width / CGFloat(max(1, values.count - 1))
        return values.enumerated().map { index, value in
            CGPoint(
                x: CGFloat(index) * step,
                y: height - CGFloat(value / maxValue) * height * 0.9 - 1
            )
        }
    }
}

extension String {
    func droppingScheme() -> String {
        replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
    }
}
