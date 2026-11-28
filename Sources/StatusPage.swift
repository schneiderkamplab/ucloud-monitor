import Foundation

// MARK: - status.cloud.sdu.dk watcher
//
// The eScience status page is a hand-rolled, server-rendered HTML page —
// no JSON API. This module fetches and parses the pieces the app shows and
// notifies on:
//
//   • the overall banner:  <div class="status status-green">All systems…</div>
//   • the services table:  <span class="name">…</span>
//                          <span class="status green">Operational</span>
//   • the "Ongoing" and "Upcoming" event lists (circle-sev-N, h2, period)
//
// Change detection hashes the structural state only — banner level,
// per-service levels, and event title + severity + period — never the
// summary prose, which the operators edit in place while an incident is
// live (each edit would otherwise look like a "change").

struct StatusEvent: Codable, Equatable, Hashable {
    var title: String
    var severity: Int        // 1 (worst) … 5 (maintenance/info)
    var period: String
    var summary: String
}

struct StatusService: Codable, Equatable, Hashable {
    var name: String
    var level: String        // "green" / "yellow" / "red"
    var state: String        // "Operational", "Degraded", …
}

struct StatusSnapshot: Codable, Equatable {
    var banner: String
    var bannerLevel: String  // "green" / "yellow" / "red"
    var services: [StatusService]
    var ongoing: [StatusEvent]
    var upcoming: [StatusEvent]
    var fetchedAt: Double

    var isHealthy: Bool {
        ongoing.isEmpty && services.allSatisfy { $0.level == "green" }
    }

    /// True while something is wrong *right now* — an ongoing incident or a
    /// degraded service. Upcoming maintenance windows alone do not count,
    /// so the menu bar does not live in a permanent state of alarm.
    var needsAttention: Bool {
        !ongoing.isEmpty || !services.allSatisfy { $0.level == "green" }
    }

    /// Stable fingerprint for change detection — prose-free.
    var digest: String {
        var parts = [bannerLevel, banner]
        parts += services.map { "\($0.name)=\($0.level)" }
        parts += ongoing.map { "O|\($0.severity)|\($0.title)|\($0.period)" }
        parts += upcoming.map { "U|\($0.severity)|\($0.title)|\($0.period)" }
        return parts.joined(separator: "\u{1f}")
    }

    /// What the popover strip shows: the most pressing thing, or the
    /// all-clear banner.
    func headline() -> (text: String, level: String) {
        if let worst = ongoing.min(by: { $0.severity < $1.severity }) {
            let text = ongoing.count == 1
                ? worst.title
                : "\(worst.title) +\(ongoing.count - 1) more"
            return (text, Self.levelForSeverity(worst.severity))
        }
        let degraded = services.filter { $0.level != "green" }
        if let first = degraded.first {
            let text = degraded.count == 1
                ? "\(first.name): \(first.state)"
                : "\(first.name) +\(degraded.count - 1) more"
            return (text, first.level == "red" ? "red" : "orange")
        }
        // The pill compresses the all-clear ("Operational · 1 upcoming"
        // fits a footer pill; the page's full wording stays in the sheet
        // and the tooltip).
        let base = bannerLevel != "green" && !banner.isEmpty
            ? banner
            : "Operational"
        var text = base
        if !upcoming.isEmpty {
            text += " · \(upcoming.count) upcoming"
        }
        return (text, bannerLevel.isEmpty ? "green" : bannerLevel)    }

    /// Notification content for a digest change. `previousHealthy` says
    /// whether the last seen state was trouble-free, so a recovery can be
    /// worded as one.
    func changeNotice(previousHealthy: Bool) -> (title: String, body: String) {
        if isHealthy {
            if !previousHealthy {
                return ("UCloud is back to normal",
                        "status.cloud.sdu.dk: \(banner.isEmpty ? "all systems operational" : banner).")
            }
            // Only the announcement list moved (maintenance windows,
            // deprecations, …).
            let title = upcoming.first?.title ?? banner
            return ("UCloud status: new announcement",
                    "Upcoming on status.cloud.sdu.dk: \(title).")
        }

        var lines: [String] = []
        if let event = ongoing.min(by: { $0.severity < $1.severity }) {
            var line = "Ongoing: \(event.title)"
            if ongoing.count > 1 { line += " (+\(ongoing.count - 1) more)" }
            lines.append(line)
        }
        let degraded = services.filter { $0.level != "green" }
        if let service = degraded.first {
            var line = "\(service.name): \(service.state)"
            if degraded.count > 1 { line += " (+\(degraded.count - 1) more)" }
            lines.append(line)
        }
        if let next = upcoming.first {
            lines.append("Upcoming: \(next.title)")
        }
        return ("UCloud status: \(banner.isEmpty ? "issues reported" : banner)",
                lines.joined(separator: "\n"))
    }

    static func levelForSeverity(_ severity: Int) -> String {
        switch severity {
        case ...2: return "red"
        case 3...4: return "orange"
        default: return "yellow"
        }
    }
}

/// Last seen snapshot persistence, so a change that happened while the app
/// was closed still notifies on the next launch instead of being swallowed
/// by the fresh baseline.
enum StatusStore {
    private static let key = "statusPageSnapshot"

    static func loadSaved() -> StatusSnapshot? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(StatusSnapshot.self, from: data)
    }

    static func save(_ snapshot: StatusSnapshot) {
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

enum StatusPage {
    static let url = URL(string: "https://status.cloud.sdu.dk/")!

    static func fetch() async -> StatusSnapshot? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.timeoutInterval = 15
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let html = String(data: data, encoding: .utf8) else { return nil }
        guard let parsed = parse(html) else { return nil }
        let recognized = !parsed.services.isEmpty || !parsed.ongoing.isEmpty
            || !parsed.upcoming.isEmpty || !parsed.banner.isEmpty
        // A redesign or a captive portal — never act on a page we cannot
        // recognize.
        return recognized ? parsed : nil
    }

    // MARK: Parsing

    static func parse(_ html: String) -> StatusSnapshot? {
        // Banner: <div class="status status-green">All systems are operational</div>
        var banner = ""
        var bannerLevel = "green"
        if let marker = html.range(of: "<div class=\"status status-") {
            let rest = html[marker.upperBound...]
            if let quote = rest.firstIndex(of: "\"") {
                bannerLevel = String(rest[..<quote])
                // Skip the rest of the opening tag: the closing quote, then '>'.
                var cursor = rest.index(after: quote)
                if cursor < rest.endIndex, rest[cursor] == ">" {
                    cursor = rest.index(after: cursor)
                }
                if let close = rest[cursor...].range(of: "</div>") {
                    banner = clean(String(rest[cursor..<close.lowerBound]))
                }
            }
        }

        // Services: <span class="name">…</span> … <span class="status green">Operational</span>
        var services: [StatusService] = []
        for chunk in html.components(separatedBy: "<span class=\"name\">").dropFirst() {
            let name = clean(textBefore(chunk, "</span>") ?? "")
            guard !name.isEmpty,
                  let statusMarker = chunk.range(of: "<span class=\"status ") else { continue }
            let levelTail = chunk[statusMarker.upperBound...]
            let level = String(levelTail.prefix { $0 != "\"" })
            // State text starts after the opening tag's `">`.
            let state: String
            if let gt = levelTail.range(of: "\">") {
                state = clean(textBefore(String(levelTail[gt.upperBound...]), "</span>") ?? "")
            } else {
                state = ""
            }
            services.append(StatusService(name: name, level: level, state: state))
        }

        // Event sections are introduced by <div class="month">NAME</div>;
        // splitting on the marker yields "NAME</div> …items… " per section.
        var ongoing: [StatusEvent] = []
        var upcoming: [StatusEvent] = []
        for chunk in html.components(separatedBy: "<div class=\"month\">").dropFirst() {
            guard let close = chunk.range(of: "</div>") else { continue }
            let name = clean(String(chunk[..<close.lowerBound]))
            let content = String(chunk[close.upperBound...])
            switch name {
            case "Ongoing": ongoing = parseEvents(content)
            case "Upcoming": upcoming = parseEvents(content)
            default: break
            }
        }

        return StatusSnapshot(
            banner: banner,
            bannerLevel: bannerLevel,
            services: services,
            ongoing: ongoing,
            upcoming: upcoming,
            fetchedAt: Date().timeIntervalSince1970)
    }

    /// One section's `<li>` items → events. The first `.summary` span inside
    /// an item is the event's own summary; the ones in the details div below
    /// are updates and ignored.
    private static func parseEvents(_ content: String) -> [StatusEvent] {
        var events: [StatusEvent] = []
        for item in content.components(separatedBy: "<li>").dropFirst() {
            let body = textBefore(item, "</li>") ?? item
            guard let title = tagContent(body, "<h2", "</h2>"), !title.isEmpty else { continue }
            let severity = textAfter(body, "circle circle-sev-", "\"")
                .flatMap { Int($0.prefix(1)) } ?? 5
            let period = textAfter(body, "<span class=\"period\">", "</span>") ?? ""
            let summary = clean(tagContent(body, "<span class=\"summary\"", "</span>") ?? "")
            events.append(StatusEvent(
                title: title, severity: severity, period: period, summary: summary))
        }
        return events
    }

    /// Text before the first occurrence of `end`.
    private static func textBefore(_ s: String, _ end: String) -> String? {
        guard let stop = s.range(of: end)?.lowerBound else { return nil }
        return String(s[..<stop])
    }

    /// Text between the first occurrence of `marker` and the first `end`
    /// after it.
    private static func textAfter(_ s: String, _ marker: String, _ end: String) -> String? {
        guard let start = s.range(of: marker)?.upperBound else { return nil }
        guard let stop = s[start...].range(of: end)?.lowerBound else { return nil }
        return String(s[start..<stop])
    }

    /// Content of a tag that may carry attributes: from the tag's own `>`
    /// to its closing tag.
    private static func tagContent(_ s: String, _ openTag: String, _ closeTag: String) -> String? {
        guard let open = s.range(of: openTag)?.upperBound else { return nil }
        guard let gt = s[open...].firstIndex(of: ">") else { return nil }
        let after = s.index(after: gt)
        guard let stop = s[after...].range(of: closeTag)?.lowerBound else { return nil }
        return clean(String(s[after..<stop]))
    }

    /// Decodes the handful of entities the page uses and strips stray tags.
    static func clean(_ raw: String) -> String {
        var s = raw
        while let start = s.firstIndex(of: "<"),
              let end = s[start...].firstIndex(of: ">"), start < end {
            s.removeSubrange(start...end)
        }
        let entities = [
            "&mdash;": "—", "&ndash;": "–", "&amp;": "&", "&#39;": "'",
            "&apos;": "'", "&quot;": "\"", "&lt;": "<", "&gt;": ">", "&nbsp;": " ",
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
