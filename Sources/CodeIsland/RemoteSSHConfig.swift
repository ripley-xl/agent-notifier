import Foundation

struct RemoteHostDraft: Equatable, Sendable {
    var name: String
    var host: String
    var user: String
    var port: Int?
    var identityFile: String
    var extraSSHArguments: [String]

    func remoteHost(
        name explicitName: String = "",
        user explicitUser: String = "",
        port explicitPort: Int? = nil,
        identityFile explicitIdentityFile: String = "",
        extraSSHArguments explicitExtraSSHArguments: [String] = [],
        autoConnect: Bool = false,
        authSocket: String = ""
    ) -> RemoteHost {
        let resolvedName = explicitName.trimmedNonEmpty ?? name.trimmedNonEmpty ?? host
        return RemoteHost(
            name: resolvedName,
            host: host,
            user: explicitUser.trimmedNonEmpty ?? user,
            port: explicitPort ?? port,
            identityFile: explicitIdentityFile.trimmedNonEmpty ?? identityFile,
            extraSSHArguments: extraSSHArguments + explicitExtraSSHArguments,
            autoConnect: autoConnect,
            authSocket: authSocket
        )
    }
}

struct RemoteSSHConfigParseResult: Equatable, Sendable {
    var drafts: [RemoteHostDraft]
    var skippedGitOnlyAliases: [String]
}

enum RemoteSSHInputParser {
    static func parse(_ input: String) -> RemoteHostDraft? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var words = shellWords(trimmed),
              !words.isEmpty else {
            return nil
        }

        if words.first?.lastPathComponent == "ssh" {
            words.removeFirst()
        }

        var index = 0
        var target: String?
        var user = ""
        var port: Int?
        var identityFile = ""
        var extraSSHArguments: [String] = []

        while index < words.count {
            let token = words[index]
            if token == "--" {
                index += 1
                if index < words.count {
                    target = words[index]
                }
                break
            }

            if token.hasPrefix("-"), token != "-" {
                switch token {
                case "-p":
                    guard let value = value(after: &index, in: words) else { return nil }
                    port = Int(value)
                case let value where value.hasPrefix("-p") && value.count > 2:
                    port = Int(String(value.dropFirst(2)))
                case "-l":
                    guard let value = value(after: &index, in: words) else { return nil }
                    user = value
                case let value where value.hasPrefix("-l") && value.count > 2:
                    user = String(value.dropFirst(2))
                case "-i":
                    guard let value = value(after: &index, in: words) else { return nil }
                    identityFile = value
                case let value where value.hasPrefix("-i") && value.count > 2:
                    identityFile = String(value.dropFirst(2))
                case "-o", "-F", "-J":
                    guard let value = value(after: &index, in: words) else { return nil }
                    extraSSHArguments += [token, value]
                case let value where value.hasPrefix("-J") && value.count > 2:
                    extraSSHArguments += ["-J", String(value.dropFirst(2))]
                case let value where value.hasPrefix("-F") && value.count > 2:
                    extraSSHArguments += ["-F", String(value.dropFirst(2))]
                default:
                    extraSSHArguments.append(token)
                    if optionRequiresValue(token),
                       let value = value(after: &index, in: words) {
                        extraSSHArguments.append(value)
                    }
                }
                index += 1
                continue
            }

            target = token
            break
        }

        guard var draft = parseTarget(target ?? "") else { return nil }
        if !user.isEmpty { draft.user = user }
        if let port { draft.port = port }
        if !identityFile.isEmpty { draft.identityFile = identityFile }
        draft.extraSSHArguments = RemoteSSHArguments.sanitizedExtraArguments(
            extraSSHArguments + draft.extraSSHArguments
        )
        return draft
    }

    static func shellWords(_ input: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false

        for ch in input {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }

        if escaped {
            current.append("\\")
        }
        guard quote == nil else { return nil }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    private static func value(after index: inout Int, in words: [String]) -> String? {
        let next = index + 1
        guard next < words.count else { return nil }
        index = next
        return words[next]
    }

    private static func optionRequiresValue(_ option: String) -> Bool {
        let options: Set<String> = [
            "-B", "-b", "-c", "-D", "-E", "-e", "-I", "-L", "-m",
            "-O", "-Q", "-R", "-S", "-W", "-w",
        ]
        return options.contains(option)
    }

    private static func parseTarget(_ rawTarget: String) -> RemoteHostDraft? {
        let target = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }

        if let url = URLComponents(string: target),
           url.scheme == "ssh",
           let host = url.host,
           !host.isEmpty {
            let user = url.user ?? ""
            return RemoteHostDraft(
                name: host,
                host: host,
                user: user,
                port: url.port,
                identityFile: "",
                extraSSHArguments: []
            )
        }

        var user = ""
        var hostAndPort = target
        if let at = target.lastIndex(of: "@") {
            user = String(target[..<at])
            hostAndPort = String(target[target.index(after: at)...])
        }

        let parsed = parseHostAndPort(hostAndPort)
        guard let host = parsed.host?.trimmedNonEmpty else { return nil }
        return RemoteHostDraft(
            name: host,
            host: host,
            user: user,
            port: parsed.port,
            identityFile: "",
            extraSSHArguments: []
        )
    }

    private static func parseHostAndPort(_ value: String) -> (host: String?, port: Int?) {
        if value.hasPrefix("["),
           let close = value.firstIndex(of: "]") {
            let host = String(value[value.index(after: value.startIndex)..<close])
            let rest = value[value.index(after: close)...]
            if rest.hasPrefix(":") {
                return (host, Int(String(rest.dropFirst())))
            }
            return (host, nil)
        }

        let colonCount = value.filter { $0 == ":" }.count
        if colonCount == 1,
           let colon = value.lastIndex(of: ":") {
            let host = String(value[..<colon])
            let portText = String(value[value.index(after: colon)...])
            if !host.isEmpty, let port = Int(portText) {
                return (host, port)
            }
        }
        return (value, nil)
    }
}

enum RemoteSSHConfigParser {
    static func parse(_ contents: String) -> [RemoteHostDraft] {
        parseWithMetadata(contents).drafts
    }

    static func parseWithMetadata(_ contents: String) -> RemoteSSHConfigParseResult {
        var drafts: [RemoteHostDraft] = []
        var skippedGitOnlyAliases: [String] = []
        var seenAliases = Set<String>()
        var currentAliases: [String] = []
        var hostName = ""
        var user = ""
        var port: Int?
        var identityFile = ""
        var inHostSection = false

        func flush() {
            guard inHostSection else { return }
            for alias in currentAliases where isConcreteHostPattern(alias) && !seenAliases.contains(alias) {
                if isLikelyGitOnlyHost(alias: alias, hostName: hostName) {
                    skippedGitOnlyAliases.append(alias)
                    seenAliases.insert(alias)
                    continue
                }
                drafts.append(RemoteHostDraft(
                    name: alias,
                    host: alias,
                    user: user,
                    port: port,
                    identityFile: identityFile,
                    extraSSHArguments: []
                ))
                seenAliases.insert(alias)
            }
            currentAliases = []
            hostName = ""
            user = ""
            port = nil
            identityFile = ""
            inHostSection = false
        }

        for rawLine in contents.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = stripComment(String(rawLine)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let words = RemoteSSHInputParser.shellWords(line),
                  !words.isEmpty else {
                continue
            }

            let key = words[0].lowercased()
            let values = Array(words.dropFirst())
            switch key {
            case "host":
                flush()
                currentAliases = values
                inHostSection = true
            case "match":
                flush()
            case "user":
                if inHostSection, let value = values.first {
                    user = value
                }
            case "hostname":
                if inHostSection, let value = values.first {
                    hostName = value
                }
            case "port":
                if inHostSection, let value = values.first {
                    port = Int(value)
                }
            case "identityfile":
                if inHostSection, identityFile.isEmpty, let value = values.first {
                    identityFile = value
                }
            default:
                continue
            }
        }
        flush()
        return RemoteSSHConfigParseResult(
            drafts: drafts,
            skippedGitOnlyAliases: skippedGitOnlyAliases
        )
    }

    private static func isConcreteHostPattern(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("!") else { return false }
        return !trimmed.contains("*") && !trimmed.contains("?")
    }

    private static func isLikelyGitOnlyHost(alias: String, hostName: String) -> Bool {
        let alias = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hostName = hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let names = Set([alias, hostName].filter { !$0.isEmpty })
        let knownGitServices: Set<String> = [
            "github.com",
            "ssh.github.com",
            "gitlab.com",
            "bitbucket.org",
            "git.woa.com",
        ]
        return !names.isDisjoint(with: knownGitServices)
    }

    private static func stripComment(_ line: String) -> String {
        var result = ""
        var quote: Character?
        var escaped = false
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                result.append(ch)
                escaped = true
                continue
            }
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
                result.append(ch)
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                result.append(ch)
                continue
            }
            if ch == "#" {
                break
            }
            result.append(ch)
        }
        return result
    }
}

private extension String {
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var lastPathComponent: String {
        (self as NSString).lastPathComponent
    }
}
