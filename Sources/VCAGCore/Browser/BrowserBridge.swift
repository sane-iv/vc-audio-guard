import Darwin
import Foundation

public enum VCAGPaths {
    public static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("VCAudioGuard", isDirectory: true)
    }
    /// Unix socket the native hosts connect to.
    public static var bridgeSocket: URL { supportDirectory.appendingPathComponent("bridge.sock") }
    /// Written by the app while running; read by the watchdog.
    public static var appPIDFile: URL { supportDirectory.appendingPathComponent("app.pid") }
    public static let nativeHostName = "app.vcaudioguard.host"
    public static let appBundleID = "app.vcaudioguard.VCAudioGuard"
    public static let watchdogLabel = "app.vcaudioguard.watchdog"
}

/// Events delivered by the bridge on its queue.
public enum BridgeEvent: Sendable {
    case sessionStarted(session: String, browser: BrowserKind)
    case message(session: String, browser: BrowserKind, InboundMessage)
    case sessionEnded(session: String)
    case rejected(reason: String)
    /// A local control request; `reply` sends one JSON object back and closes the connection.
    case control(ControlAction, reply: @Sendable ([String: Any]) -> Void)
}

/// Unix-domain socket server for native hosts. Frames are 4-byte LE length + JSON.
/// Only same-user peers are accepted. Each connection must begin with HOST_HELLO.
public final class BrowserBridge: @unchecked Sendable {
    public let socketURL: URL
    private let queue: DispatchQueue
    private let handler: @Sendable (BridgeEvent) -> Void
    private var listenFD: Int32 = -1
    private var listenSource: DispatchSourceRead?
    private var clients: [Int32: Client] = [:]
    /// Commands for non-persistent sessions (Safari), delivered on their next poll.
    private var queued: [String: [(OutboundCommand, String)]] = [:]

    private final class Client {
        let fd: Int32
        let source: DispatchSourceRead
        var buffer = Data()
        var session: String?
        var browser: BrowserKind = .unknown
        var persistent = true
        init(fd: Int32, source: DispatchSourceRead) {
            self.fd = fd
            self.source = source
        }
    }

    public init(socketURL: URL = VCAGPaths.bridgeSocket, queue: DispatchQueue = DispatchQueue(label: "app.vcag.bridge"),
                handler: @escaping @Sendable (BridgeEvent) -> Void) {
        self.socketURL = socketURL
        self.queue = queue
        self.handler = handler
    }

    public enum BridgeError: Error, CustomStringConvertible {
        case alreadyRunning, system(String)
        public var description: String {
            switch self {
            case .alreadyRunning: "Another VC Audio Guard instance owns the browser bridge"
            case .system(let message): message
            }
        }
    }

    public func start() throws {
        try queue.sync { try startOnQueue() }
    }

    private func startOnQueue() throws {
        let path = socketURL.path
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw BridgeError.system("socket path too long: \(path)")
        }
        // A live listener means another instance; a stale file is removed.
        if Self.connect(path: path) >= 0 { throw BridgeError.alreadyRunning }
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.system("socket: \(String(cString: strerror(errno)))") }
        var address = Self.address(path)
        let oldMask = umask(0o177)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(oldMask)
        guard bound == 0, listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw BridgeError.system("bind/listen: \(message)")
        }
        chmod(path, 0o600)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients() }
        source.resume()
        listenSource = source
    }

    public func stop() {
        queue.sync {
            for client in clients.values { closeClient(client, notify: false) }
            clients.removeAll()
            listenSource?.cancel()
            listenSource = nil
            if listenFD >= 0 { close(listenFD) }
            listenFD = -1
            unlink(socketURL.path)
        }
    }

    /// Sends a command to every connected session (or one). Non-persistent sessions get it on their next poll.
    public func send(_ command: OutboundCommand, id: String, to session: String? = nil) {
        queue.async { [self] in
            let frame = MessageProtocol.command(command, id: id)
            var reached: Set<String> = []
            for client in clients.values {
                guard let clientSession = client.session, client.persistent,
                      session == nil || clientSession == session else { continue }
                write(frame, to: client)
                reached.insert(clientSession)
            }
            for key in knownPollingSessions where session == nil || key == session {
                queued[key, default: []].append((command, id))
            }
        }
    }

    private var knownPollingSessions: Set<String> = []

    public var connectedSessionCount: Int { queue.sync { clients.values.filter { $0.session != nil }.count } }

    // MARK: Connections

    private func acceptClients() {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                handler(.rejected(reason: "peer is not the current user"))
                continue
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let client = Client(fd: fd, source: source)
            clients[fd] = client
            source.setEventHandler { [weak self, weak client] in
                guard let self, let client else { return }
                self.read(client)
            }
            source.resume()
        }
    }

    private func read(_ client: Client) {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(client.fd, &chunk, chunk.count)
            if count > 0 {
                client.buffer.append(chunk, count: count)
                if client.buffer.count >= 4 {
                    let b = client.buffer.startIndex
                    let length = Int(UInt32(client.buffer[b]) | UInt32(client.buffer[b + 1]) << 8
                        | UInt32(client.buffer[b + 2]) << 16 | UInt32(client.buffer[b + 3]) << 24)
                    if length > MessageProtocol.maxFrameBytes { return reject(client, "oversized frame") }
                }
                if client.buffer.count > 4 * (MessageProtocol.maxFrameBytes + 4) { return reject(client, "too much buffered data") }
                continue
            }
            if count == 0 { return closeClient(client, notify: true) }
            if errno == EAGAIN || errno == EWOULDBLOCK { break }
            return closeClient(client, notify: true)
        }
        let frames: [Data]
        do { frames = try MessageProtocol.extractFrames(from: &client.buffer) } catch {
            return reject(client, String(describing: error))
        }
        for frame in frames {
            guard clients[client.fd] != nil else { return }
            let message: InboundMessage
            do { message = try MessageProtocol.parse(frame) } catch {
                handler(.rejected(reason: String(describing: error)))
                continue
            }
            handle(message, from: client)
        }
    }

    private func handle(_ message: InboundMessage, from client: Client) {
        if case .hostHello(let browser, let session, let persistent) = message {
            guard client.session == nil else { return handler(.rejected(reason: "duplicate HOST_HELLO")) }
            client.session = session
            client.browser = browser
            client.persistent = persistent
            if !persistent { knownPollingSessions.insert(session) }
            handler(.sessionStarted(session: session, browser: browser))
            return
        }
        if case .hostControl(let action) = message {
            let fd = client.fd
            handler(.control(action, reply: { [weak self] object in
                guard let self else { return }
                // Encode before hopping queues: the dictionary itself is not Sendable.
                let frame = MessageProtocol.frame(object: object)
                self.queue.async {
                    guard let client = self.clients[fd] else { return }
                    self.write(frame, to: client)
                    self.closeClient(client, notify: false)
                }
            }))
            return
        }
        guard let session = client.session else {
            return reject(client, "first frame must be HOST_HELLO")
        }
        switch message {
        case .hostBye:
            closeClient(client, notify: true)
        case .hostPoll:
            write(MessageProtocol.commandsReply(queued.removeValue(forKey: session) ?? []), to: client)
        default:
            handler(.message(session: session, browser: client.browser, message))
        }
    }

    private func reject(_ client: Client, _ reason: String) {
        handler(.rejected(reason: reason))
        closeClient(client, notify: true)
    }

    private func closeClient(_ client: Client, notify: Bool) {
        guard clients.removeValue(forKey: client.fd) != nil else { return }
        client.source.cancel()
        close(client.fd)
        // Polling sessions (Safari) outlive their short connections; they expire by heartbeat age.
        if notify, let session = client.session, client.persistent { handler(.sessionEnded(session: session)) }
    }

    private func write(_ data: Data, to client: Client) {
        data.withUnsafeBytes { raw in
            var offset = 0
            var spins = 0
            while offset < raw.count {
                let written = Darwin.write(client.fd, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 { offset += written; continue }
                if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && spins < 200 {
                    spins += 1
                    usleep(1000)
                    continue
                }
                break
            }
        }
    }

    // MARK: Client helpers (used by native hosts)

    static func address(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            let bytes = Array(path.utf8.prefix(buffer.count - 1))
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        return address
    }

    /// Connects to a socket path; returns the fd or -1.
    public static func connect(path: String) -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var address = address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            close(fd)
            return -1
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }
}
