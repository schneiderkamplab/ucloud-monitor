import Foundation

/// The subset of `~/.config/ucloud/config.yaml` that the monitor needs.
/// Mirrors `ucloud-cli/pkg/shared/config.go`.
struct UCloudConfig {
    var username: String?
    var refreshToken: String?
    var defaultEnvironment: String
    var environments: [String: String]
    var tokenServer: String?
    var currentWorkspace: String?

    /// Base URL of the active environment, without trailing slash.
    var baseURL: String? {
        environments[defaultEnvironment]?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

enum ConfigStore {
    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/ucloud/config.yaml")
    }

    static func load() -> UCloudConfig? {
        guard let raw = try? String(contentsOf: configURL, encoding: .utf8) else { return nil }
        return parse(raw)
    }

    /// Tiny YAML reader for the flat CLI config: top-level scalars plus one
    /// nested `environments:` map of `name -> url`. Enough for the file the
    /// CLI writes; unknown sections are skipped.
    static func parse(_ raw: String) -> UCloudConfig? {
        var username: String?
        var refreshToken: String?
        var tokenServer: String?
        var currentWorkspace: String?
        var defaultEnvironment = "ucloud"
        var environments: [String: String] = [:]

        var inEnvironments = false
        var currentEnvironment: String?

        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            if let hash = line.firstIndex(of: "#"), !line.hasPrefix("#") {
                // crude: comments only appear at line start in the CLI output
                _ = hash
            }
            if line.hasPrefix("#") { continue }
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }

            let indent = line.prefix(while: { $0 == " " }).count
            line = line.trimmingCharacters(in: .whitespaces)

            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = unquote(String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces))
            let isMapEntry = value.isEmpty

            if indent == 0 {
                inEnvironments = false
                currentEnvironment = nil
                switch key {
                case "username": username = value
                case "tokenRef": refreshToken = value
                case "tokenServer": tokenServer = value
                case "currentWorkspace": currentWorkspace = value == "null" ? nil : value
                case "defaultEnvironment": if !value.isEmpty { defaultEnvironment = value }
                case "environments":
                    inEnvironments = true
                default:
                    break
                }
            } else if inEnvironments {
                if isMapEntry {
                    currentEnvironment = key
                } else if key == "url", let env = currentEnvironment {
                    environments[env] = value
                }
            }
        }

        return UCloudConfig(
            username: username,
            refreshToken: refreshToken,
            defaultEnvironment: defaultEnvironment,
            environments: environments,
            tokenServer: tokenServer,
            currentWorkspace: currentWorkspace
        )
    }

    /// Swift port of `ucloud-cli/pkg/shared/name_util.go` `RepositoryProjectName`:
    /// workspace names are slugs of the project title.
    static func workspaceSlug(_ title: String) -> String {
        var folded = title.lowercased()
            .folding(options: .diacriticInsensitive, locale: Locale(identifier: "en"))
        for (from, to) in [("æ", "ae"), ("ø", "oe"), ("å", "aa"), ("ß", "ss"), ("þ", "th"), ("ð", "d")] {
            folded = folded.replacingOccurrences(of: from, with: to)
        }
        var result = ""
        var separator = false
        for character in folded {
            if (character.isLetter && character.isASCII) || character.isNumber {
                if separator && !result.isEmpty { result.append("-") }
                result.append(character)
                separator = false
            } else {
                separator = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let name = trimmed.isEmpty ? "project" : String(trimmed.prefix(32))
        return name
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        let first = value.first!, last = value.last!
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
