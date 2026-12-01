import AgentMsgKit
import Foundation

/// The app's end of agentde-msg: a Unix socket only you can open (0600, in a 0700 folder), one JSON request and one
/// reply per connection. Each request comes with the connecting process's pid (`LOCAL_PEERPID`), which says which
/// tab is asking; the request itself can't claim to be anyone.
final class SocketServer {
    let path: String
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    /// Accepting is serial (one wakeup, one accept); answering is concurrent.
    private let listener = DispatchQueue(label: "agentde.msg.listen", qos: .utility)
    private let queue = DispatchQueue(label: "agentde.msg.socket", qos: .utility, attributes: .concurrent)
    /// Called on `handlerQueue` (the main thread in the app) with the peer's pid and its request.
    private let handle: (pid_t, WireRequest) -> WireResponse
    private let handlerQueue: DispatchQueue

    init(path: String, handlerQueue: DispatchQueue = .main, handle: @escaping (pid_t, WireRequest) -> WireResponse) {
        self.path = path
        self.handlerQueue = handlerQueue
        self.handle = handle
    }

    /// Starts listening; false when the socket can't be made (a path too long, a folder that isn't writable).
    @discardableResult
    func start() -> Bool {
        let folder = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard var address = Wire.unixAddress(path) else { return false }
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        // Created private: no moment when another user could connect.
        let mask = umask(0o177)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(mask)
        guard bound == 0, listen(fd, 16) == 0 else { close(fd); fd = -1; return false }
        chmod(path, 0o600)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: listener)
        source.setEventHandler { [weak self] in self?.accept() }
        let listening = fd
        source.setCancelHandler { close(listening) }   // only once the source is done with it
        source.resume()
        self.source = source
        return true
    }

    func stop() {
        if let source { source.cancel() } else if fd >= 0 { close(fd) }
        source = nil
        fd = -1
        unlink(path)
    }

    private func accept() {
        let client = Darwin.accept(fd, nil, nil)
        guard client >= 0 else { return }
        // A client gone by the time the reply is written gets EPIPE, not a SIGPIPE that ends the app.
        Wire.noSigpipe(client)
        queue.async { [handle, handlerQueue] in
            defer { close(client) }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            guard let pid = Self.peerPid(client), let line = Wire.readLine(client),
                  let request = try? JSONDecoder().decode(WireRequest.self, from: line) else { return }
            let response = handlerQueue.sync { handle(pid, request) }
            if let data = try? JSONEncoder().encode(response) { _ = Wire.writeAll(client, data + Data([0x0A])) }
        }
    }

    static func peerPid(_ fd: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }
}
