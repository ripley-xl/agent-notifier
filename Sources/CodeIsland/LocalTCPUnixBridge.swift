import Darwin
import Foundation

final class LocalTCPUnixBridge {
    private let unixSocketPath: String
    private let acceptQueue = DispatchQueue(label: "com.codeisland.remote.tcp-unix.accept")
    private let workerQueue = DispatchQueue(label: "com.codeisland.remote.tcp-unix.worker", attributes: .concurrent)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private(set) var localPort: UInt16?

    init(unixSocketPath: String) {
        self.unixSocketPath = unixSocketPath
    }

    func start() throws -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        if let localPort { return localPort }

        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }

        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(0).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }

        guard listen(fd, SOMAXCONN) == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }

        let port = UInt16(bigEndian: bound.sin_port)
        listenFD = fd
        localPort = port
        acceptQueue.async { [weak self] in
            self?.acceptLoop(fd: fd)
        }
        return port
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        localPort = nil
        lock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    private func acceptLoop(fd: Int32) {
        while true {
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EBADF || errno == EINVAL { return }
                continue
            }
            let path = unixSocketPath
            workerQueue.async {
                Self.handle(clientFD: clientFD, unixSocketPath: path)
            }
        }
    }

    private static func handle(clientFD: Int32, unixSocketPath: String) {
        let unixFD = connectUnixSocket(path: unixSocketPath)
        guard unixFD >= 0 else {
            close(clientFD)
            return
        }

        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            pump(from: clientFD, to: unixFD)
            shutdown(unixFD, SHUT_WR)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            pump(from: unixFD, to: clientFD)
            shutdown(clientFD, SHUT_WR)
            group.leave()
        }
        group.wait()
        close(unixFD)
        close(clientFD)
    }

    private static func connectUnixSocket(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxPathBytes = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxPathBytes else {
            close(fd)
            return -1
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            for index in 0..<bytes.count {
                buffer[index] = bytes[index]
            }
            buffer[bytes.count] = 0
        }

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    private static func pump(from sourceFD: Int32, to targetFD: Int32) {
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let readCount = buffer.withUnsafeMutableBytes {
                Darwin.read(sourceFD, $0.baseAddress, $0.count)
            }
            if readCount == 0 { return }
            if readCount < 0 {
                if errno == EINTR { continue }
                return
            }
            var written = 0
            while written < readCount {
                let writeCount = buffer.withUnsafeBytes { rawBuffer -> Int in
                    guard let base = rawBuffer.baseAddress else { return -1 }
                    return Darwin.write(targetFD, base.advanced(by: written), readCount - written)
                }
                if writeCount < 0 {
                    if errno == EINTR { continue }
                    return
                }
                written += writeCount
            }
        }
    }
}
