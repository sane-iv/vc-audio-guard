import Darwin
import XCTest
@testable import VCAGCore

/// Exercises the real Unix-socket bridge, and the built native host binary when available.
final class BrowserBridgeTests: XCTestCase {
    var directory: URL!
    var events: EventBox!

    final class EventBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [BridgeEvent] = []
        func add(_ event: BridgeEvent) { lock.withLock { items.append(event) } }
        var all: [BridgeEvent] { lock.withLock { items } }
    }

    override func setUpWithError() throws {
        // Keep the path short: sockaddr_un paths are limited to 104 bytes.
        directory = URL(fileURLWithPath: "/tmp/vcag-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        events = EventBox()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeBridge() throws -> BrowserBridge {
        let box = events!
        let bridge = BrowserBridge(socketURL: directory.appendingPathComponent("b.sock")) { box.add($0) }
        try bridge.start()
        return bridge
    }

    private func wait(_ condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { usleep(10_000) }
    }

    private func send(_ fd: Int32, _ object: [String: Any]) {
        let frame = MessageProtocol.frame(object: object)
        _ = frame.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
    }

    private func readFrame(_ fd: Int32) -> [String: Any]? {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var header = [UInt8](repeating: 0, count: 4)
        guard read(fd, &header, 4) == 4 else { return nil }
        let length = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
        var body = [UInt8](repeating: 0, count: length)
        var offset = 0
        while offset < length {
            let n = body.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, length - offset) }
            guard n > 0 else { return nil }
            offset += n
        }
        return try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any]
    }

    func testSessionMessagesCommandsAndDisconnect() throws {
        let bridge = try makeBridge()
        defer { bridge.stop() }
        let fd = BrowserBridge.connect(path: bridge.socketURL.path)
        XCTAssertGreaterThanOrEqual(fd, 0)
        send(fd, ["type": "HOST_HELLO", "browser": "brave", "session": "nm-1", "persistent": true])
        send(fd, ["v": 1, "type": "MEDIA_STATE", "tabId": 3, "mediaId": "e1", "state": "PLAYING", "url": "https://youtube.com/"])
        wait { events.all.count >= 2 }
        guard case .sessionStarted("nm-1", .brave) = events.all.first else { return XCTFail("\(events.all)") }
        guard case .message("nm-1", .brave, .mediaState(let report)) = events.all.last else { return XCTFail() }
        XCTAssertEqual(report.host, "youtube.com")

        bridge.send(.pauseAll, id: "c1")
        let command = readFrame(fd)
        XCTAssertEqual(command?["command"] as? String, "PAUSE_ALL")
        XCTAssertEqual(command?["id"] as? String, "c1")

        close(fd)
        wait { if case .sessionEnded = events.all.last { true } else { false } }
        guard case .sessionEnded("nm-1") = events.all.last else { return XCTFail() }
    }

    func testFirstFrameMustBeHello() throws {
        let bridge = try makeBridge()
        defer { bridge.stop() }
        let fd = BrowserBridge.connect(path: bridge.socketURL.path)
        defer { close(fd) }
        send(fd, ["v": 1, "type": "MEDIA_STATE", "tabId": 3, "mediaId": "e1", "state": "PLAYING"])
        wait { !events.all.isEmpty }
        guard case .rejected = events.all.first else { return XCTFail("\(events.all)") }
        XCTAssertFalse(events.all.contains { if case .message = $0 { true } else { false } })
    }

    func testOversizedFrameDropsConnection() throws {
        let bridge = try makeBridge()
        defer { bridge.stop() }
        let fd = BrowserBridge.connect(path: bridge.socketURL.path)
        defer { close(fd) }
        var header: [UInt8] = [0xFF, 0xFF, 0xFF, 0x0F]
        _ = write(fd, &header, 4)
        wait { !events.all.isEmpty }
        guard case .rejected(let reason) = events.all.first else { return XCTFail() }
        XCTAssertTrue(reason.contains("oversized"))
    }

    func testPollingSessionReceivesQueuedCommandsOnPoll() throws {
        let bridge = try makeBridge()
        defer { bridge.stop() }
        var fd = BrowserBridge.connect(path: bridge.socketURL.path)
        send(fd, ["type": "HOST_HELLO", "browser": "safari", "session": "safari", "persistent": false])
        send(fd, ["type": "HOST_POLL"])
        XCTAssertEqual((readFrame(fd)?["commands"] as? [Any])?.count, 0)
        close(fd)
        bridge.send(.pauseAll, id: "c7")
        usleep(50_000)
        fd = BrowserBridge.connect(path: bridge.socketURL.path)
        defer { close(fd) }
        send(fd, ["type": "HOST_HELLO", "browser": "safari", "session": "safari", "persistent": false])
        send(fd, ["type": "HOST_POLL"])
        let commands = readFrame(fd)?["commands"] as? [[String: Any]]
        XCTAssertEqual(commands?.first?["command"] as? String, "PAUSE_ALL")
        XCTAssertFalse(events.all.contains { if case .sessionEnded = $0 { true } else { false } },
                       "polling sessions don't end when their short connection closes")
    }

    func testSecondInstanceIsRefused() throws {
        let bridge = try makeBridge()
        defer { bridge.stop() }
        let second = BrowserBridge(socketURL: bridge.socketURL) { _ in }
        XCTAssertThrowsError(try second.start())
    }

    func testStaleSocketFileIsReplaced() throws {
        let path = directory.appendingPathComponent("b.sock").path
        FileManager.default.createFile(atPath: path, contents: Data())
        let bridge = try makeBridge()
        bridge.stop()
    }

    /// Runs the real `vcag-nmhost` binary as a browser would, against a bridge at its real socket path.
    /// Skipped when the app (which owns that socket) is running or the binary isn't built.
    func testNativeHostRelaysAndForbidsHostImpersonation() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let host = products.appendingPathComponent("vcag-nmhost")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: host.path), "vcag-nmhost not built")
        let box = events!
        let bridge = BrowserBridge(socketURL: VCAGPaths.bridgeSocket) { box.add($0) }
        do { try bridge.start() } catch { throw XCTSkip("bridge socket in use (app running?): \(error)") }
        defer { bridge.stop() }

        let process = Process()
        process.executableURL = host
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        func toHost(_ object: [String: Any]) { stdin.fileHandleForWriting.write(MessageProtocol.frame(object: object)) }
        toHost(["type": "HOST_HELLO", "browser": "chrome", "session": "forged", "persistent": true])
        toHost(["v": 1, "type": "MEDIA_STATE", "tabId": 1, "mediaId": "e1", "state": "PLAYING", "url": "https://youtube.com"])
        wait { box.all.contains { if case .message = $0 { true } else { false } } }
        let sessions = box.all.compactMap { event -> String? in
            if case .sessionStarted(let session, _) = event { return session }
            return nil
        }
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNotEqual(sessions.first, "forged", "the host's own HELLO is used, the forged one is dropped")
        XCTAssertTrue(sessions.first?.hasPrefix("nm-") ?? false)

        try stdin.fileHandleForWriting.close()
        wait { box.all.contains { if case .sessionEnded = $0 { true } else { false } } }
        XCTAssertTrue(box.all.contains { if case .sessionEnded = $0 { true } else { false } }, "browser closing ends the session")
        process.waitUntilExit()
    }
}
