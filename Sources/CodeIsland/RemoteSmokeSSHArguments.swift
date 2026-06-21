import Foundation

enum RemoteSmokeSSHArguments {
    static let controlSocketEnv = "AGENT_NOTIFIER_SMOKE_CONTROL_SOCKET"
    static let sshArgsEnv = "AGENT_NOTIFIER_SMOKE_SSH_ARGS_B64"

    static func arguments(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        guard let smokeSocket = environment[controlSocketEnv],
              !smokeSocket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let encoded = environment[sshArgsEnv],
              !encoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let data = Data(base64Encoded: encoded),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        let arguments: [String] = raw.compactMap { item in
            guard let value = item as? String,
                  !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return value
        }
        return RemoteSSHArguments.sanitizedExtraArguments(arguments)
    }
}
