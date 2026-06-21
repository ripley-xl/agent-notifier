import Foundation

enum RemoteSSHArguments {
    static func sanitizedExtraArguments(_ arguments: [String]) -> [String] {
        var sanitized: [String] = []
        var index = 0

        while index < arguments.count {
            let argument = arguments[index]
            let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !trimmed.isEmpty else {
                index += 1
                continue
            }

            if trimmed == "-A" {
                index += 1
                continue
            }

            if trimmed == "-o" {
                let valueIndex = index + 1
                guard valueIndex < arguments.count else {
                    sanitized.append(argument)
                    index += 1
                    continue
                }

                let value = arguments[valueIndex]
                if isForwardAgentOption(value) {
                    index = valueIndex + 1
                    if isForwardAgentKeyOnly(value), shouldDropForwardAgentValue(at: index, in: arguments) {
                        index += 1
                    }
                    continue
                }

                sanitized.append(argument)
                sanitized.append(value)
                index = valueIndex + 1
                continue
            }

            if trimmed.hasPrefix("-o"), trimmed.count > 2 {
                let option = String(trimmed.dropFirst(2))
                if isForwardAgentOption(option) {
                    index += 1
                    if isForwardAgentKeyOnly(option), shouldDropForwardAgentValue(at: index, in: arguments) {
                        index += 1
                    }
                    continue
                }
            }

            if let cluster = shortOptionClusterWithoutAgentForwarding(trimmed) {
                if !cluster.isEmpty {
                    sanitized.append(cluster)
                }
                index += 1
                continue
            }

            if isForwardAgentOption(trimmed) {
                index += 1
                if isForwardAgentKeyOnly(trimmed), shouldDropForwardAgentValue(at: index, in: arguments) {
                    index += 1
                }
                continue
            }

            sanitized.append(argument)
            index += 1
        }

        return sanitized
    }

    private static func isForwardAgentOption(_ rawValue: String) -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let key = trimmed
            .lowercased()
            .split { character in
                character == "=" || character.isWhitespace
            }
            .first
            .map(String.init)

        return key == "forwardagent"
    }

    private static func isForwardAgentKeyOnly(_ rawValue: String) -> Bool {
        rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "forwardagent"
    }

    private static func shouldDropForwardAgentValue(at index: Int, in arguments: [String]) -> Bool {
        guard index < arguments.count else { return false }
        let value = arguments[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && !value.hasPrefix("-")
    }

    private static func shortOptionClusterWithoutAgentForwarding(_ token: String) -> String? {
        guard token.hasPrefix("-"),
              !token.hasPrefix("--"),
              token.count > 2,
              !token.hasPrefix("-o") else {
            return nil
        }

        let body = token.dropFirst()
        guard body.contains("A") else { return nil }

        let noValueShortOptions = Set("46AaCfGgKkMNnqstTVvXxYy")
        guard body.allSatisfy({ noValueShortOptions.contains($0) }) else {
            return nil
        }

        let filtered = body.filter { $0 != "A" }
        return filtered.isEmpty ? "" : "-\(String(filtered))"
    }
}
