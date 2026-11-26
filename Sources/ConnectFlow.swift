import AppKit
import Combine
import Foundation

/// Runs the bundled `ucloud connect` (the CLI's web login) as a child
/// process. The CLI starts a local auth server on 127.0.0.1:59421, opens the
/// browser at the UCloud login page, captures the token from the redirect and
/// writes `~/.config/ucloud/config.yaml` — the same file (and the same login)
/// the CLI uses everywhere else. The app only manages the child process and
/// reports progress; everything downstream (config reload, polling, widget)
/// already works off that file.
@MainActor
final class ConnectFlow: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running
        case success
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// Last stderr line from the CLI, for diagnostics in tooltips/logs.
    @Published private(set) var lastDetail = ""

    /// Fired on every phase change; the model reacts to `.success` by
    /// reloading the config and resuming the poll loop.
    var onPhase: ((Phase) -> Void)?

    private var process: Process?
    private var timeoutItem: DispatchWorkItem?
    /// True while the app itself stopped the child (cancel/timeout), so the
    /// termination handler doesn't overwrite the phase we deliberately set.
    private var intentionalStop = false

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    func start() {
        guard !isRunning else { return }
        guard let cli = Self.locateCLI() else {
            setPhase(.failed("The UCloud login helper is missing from the app bundle — reinstall the app."))
            return
        }

        var arguments = ["connect", "--web"]
        // chromedp's own Chrome lookup is good but not exhaustive; hand it the
        // executable when the app can find one (same browsers openWeb prefers).
        if let chrome = Self.locateChrome() {
            arguments += ["--browser", chrome.path]
        }

        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.standardOutput = Pipe()
        let stderr = Pipe()
        process.standardError = stderr

        var collected: [String] = []
        stderr.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                collected.append(text)
            }
        }

        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                self?.finish(process: finished, stderr: collected.joined())
            }
        }

        do {
            try process.run()
        } catch {
            setPhase(.failed("Could not launch the login helper: \(error.localizedDescription)"))
            return
        }
        self.process = process
        setPhase(.running)

        // The CLI's `connect --web` gives up on its own after 10 minutes;
        // the app cuts at 10½ so it is always the one holding the leash.
        let timeout = DispatchWorkItem { [weak self] in
            self?.stop(message: "Sign-in timed out — no login completed in the browser.")
        }
        timeoutItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 630, execute: timeout)
    }

    func cancel() {
        stop(message: nil)
    }

    private func stop(message: String?) {
        timeoutItem?.cancel()
        timeoutItem = nil
        intentionalStop = true
        if let process = process, process.isRunning {
            process.terminate()
            // Grace period, then a hard kill if SIGTERM is ignored.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                if let process = self?.process, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        process = nil
        setPhase(message.map(Phase.failed) ?? .idle)
        // The CLI catches Ctrl-C but not SIGTERM, so its isolated login
        // browser would outlive a cancelled sign-in. Sweep it by its unique
        // temp-profile name — the user's own browser windows never match.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.sweepOrphanBrowser()
        }
    }

    private func sweepOrphanBrowser() {
        // Anchored on --user-data-dir= so only the isolated login browser
        // matches — never the user's own Chrome windows, and never a shell
        // that happens to mention the profile name.
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-f", "user-data-dir=.*ucloud-web-login-"]
        try? pkill.run()
    }

    private func finish(process: Process, stderr: String) {
        timeoutItem?.cancel()
        timeoutItem = nil
        self.process = nil

        lastDetail = stderr
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .last ?? ""

        if intentionalStop {
            // Cancel/timeout already set the phase; don't clobber it.
            intentionalStop = false
            return
        }

        switch process.terminationStatus {
        case 0:
            setPhase(.success)
        default:
            setPhase(.failed(Self.friendlyError(stderr, status: process.terminationStatus)))
        }
    }

    private func setPhase(_ phase: Phase) {
        self.phase = phase
        onPhase?(phase)
    }

    /// The bundled CLI in `Contents/Resources/ucloud`, falling back to a
    /// `ucloud` on PATH (same behavior — one shared login) when the app was
    /// built without the embed.
    static func locateCLI() -> URL? {
        if let resourceURL = Bundle.main.resourceURL {
            let candidate = resourceURL.appendingPathComponent("ucloud")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin"
        for dir in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("ucloud")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    /// A Chrome/Chromium executable for the CLI's `--web` login (it drives an
    /// isolated browser window over Chrome DevTools). Same preference order
    /// the app's web links use, plus the standard disk locations.
    private static func locateChrome() -> URL? {
        for bundleId in ["com.google.Chrome", "org.chromium.Chromium", "com.google.Chrome.canary"] {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                let name = appURL.deletingPathExtension().lastPathComponent
                let binary = appURL.appendingPathComponent("Contents/MacOS/" + name)
                if FileManager.default.isExecutableFile(atPath: binary.path) {
                    return binary
                }
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for path in [
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            home.appendingPathComponent("Applications/Google Chrome.app/Contents/MacOS/Google Chrome").path,
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
        ] where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func friendlyError(_ stderr: String, status: Int32) -> String {
        if stderr.contains("install Chrome/Chromium") {
            return "The sign-in needs Google Chrome or Chromium (it opens an isolated login window). Install one and try again."
        }
        if stderr.contains("address already in use") || stderr.contains("start auth server") {
            return "Another sign-in is already running (the local login port is busy). Wait a moment and try again."
        }
        if stderr.contains("timed out waiting for authentication") {
            return "Sign-in timed out — no login completed in the browser."
        }
        let lastLine = stderr
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .last
        if let lastLine, !lastLine.isEmpty {
            return "Sign-in failed: \(lastLine)"
        }
        return "Sign-in failed (exit code \(status))."
    }
}
