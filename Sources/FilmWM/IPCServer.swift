import Darwin
import Foundation
import FilmWMCore

/// Lightweight newline-delimited JSON Unix Domain Socket IPC server.
final class IPCServer: @unchecked Sendable {
    private let socketPath: String
    private let queue = DispatchQueue(label: "io.github.filmwm.ipc", qos: .userInitiated)
    private let clientQueue = DispatchQueue(
        label: "io.github.filmwm.ipc.client",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let handler: @Sendable (IPCRequest) async -> IPCResponse
    private let lock = NSLock()
    private var acceptSource: DispatchSourceRead?

    init(
        socketPath: String,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) {
        self.socketPath = socketPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() throws {
        stop()

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxLen else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = byte
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(.init(rawValue: err) ?? .EADDRINUSE)
        }

        chmod(socketPath, 0o600)

        guard listen(fd, 16) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw POSIXError(.init(rawValue: err) ?? .EIO)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self, fd] in
            self?.acceptPendingClient(listenFD: fd)
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }

        lock.lock()
        acceptSource = source
        lock.unlock()

        source.resume()
        Log.info("IPC server listening on \(socketPath)")
    }

    func stop() {
        lock.lock()
        let source = acceptSource
        acceptSource = nil
        lock.unlock()

        guard let source else { return }
        source.cancel()
        unlink(socketPath)
    }

    private func acceptPendingClient(listenFD: Int32) {
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }

        var noSigPipe: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let clientQueue = self.clientQueue
        let handler = self.handler
        clientQueue.async {
            guard let requestData = Self.readLineData(from: clientFD, maxBytes: 65_536) else {
                close(clientFD)
                return
            }

            Task(priority: .userInitiated) {
                let response: IPCResponse
                do {
                    let request = try JSONDecoder().decode(IPCRequest.self, from: requestData)
                    response = await handler(request)
                } catch {
                    response = IPCResponse(ok: false, message: "Invalid IPC request: \(error.localizedDescription)")
                }

                clientQueue.async {
                    defer { close(clientFD) }
                    if var encoded = try? JSONEncoder().encode(response) {
                        encoded.append(0x0A) // newline
                        Self.writeAll(encoded, to: clientFD)
                    }
                }
            }
        }
    }

    private static func readLineData(from fd: Int32, maxBytes: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        while buffer.count < maxBytes {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            buffer.append(contentsOf: chunk[0..<count])
            if let newlineIdx = buffer.firstIndex(of: 0x0A) {
                return buffer[..<newlineIdx]
            }
        }
        return buffer.isEmpty ? nil : buffer
    }

    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                offset += written
            }
        }
    }
}
