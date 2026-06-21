import Foundation

enum RemoteHookEndpoint: Equatable, Sendable {
    case unixSocket(path: String)
    case tcpLoopback(host: String, port: UInt16)

    var socketPath: String? {
        if case .unixSocket(let path) = self { return path }
        return nil
    }

    var tcpEndpoint: String? {
        if case .tcpLoopback(let host, let port) = self { return "\(host):\(port)" }
        return nil
    }

    var summary: String {
        switch self {
        case .unixSocket(let path):
            return path
        case .tcpLoopback(let host, let port):
            return "\(host):\(port)"
        }
    }
}
