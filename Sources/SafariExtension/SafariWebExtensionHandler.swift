import Foundation
import SafariServices

// VC Audio Guard Safari extension handler. Safari has no stdio native
// messaging, so each browser.runtime.sendNativeMessage() call arrives here.
// It is relayed to the VC Audio Guard app over its local Unix socket; the
// reply carries any commands (PAUSE_ALL / RESUME_ALL) queued for Safari.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    private static let maxFrame = 1_048_576

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey]
        let reply = Self.relay(message) ?? ["v": 1, "type": "APP_STATUS", "connected": false]
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    /// The real home directory (the sandbox redirects NSHomeDirectory to the container).
    private static var socketPath: String {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return home + "/Library/Application Support/VCAudioGuard/bridge.sock"
    }

    private static func relay(_ message: Any?) -> [String: Any]? {
        guard let object = message as? [String: Any], JSONSerialization.isValidJSONObject(object),
              let type = object["type"] as? String, !type.uppercased().hasPrefix("HOST_"),
              let payload = try? JSONSerialization.data(withJSONObject: object), payload.count <= maxFrame else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = Array(socketPath.utf8)
        guard path.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path)
            buffer[path.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { return nil }
        let hello = try? JSONSerialization.data(withJSONObject: ["type": "HOST_HELLO", "browser": "safari",
                                                                 "session": "safari", "persistent": false])
        let poll = try? JSONSerialization.data(withJSONObject: ["type": "HOST_POLL"])
        for frame in [hello, payload, poll] {
            guard let frame, send(fd, frame) else { return nil }
        }
        guard let reply = receive(fd), let json = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func send(_ fd: Int32, _ body: Data) -> Bool {
        var length = UInt32(body.count).littleEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        return frame.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
    }

    private static func receive(_ fd: Int32) -> Data? {
        func exactly(_ count: Int) -> Data? {
            var data = Data(count: count)
            var offset = 0
            while offset < count {
                let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
                guard n > 0 else { return nil }
                offset += n
            }
            return data
        }
        guard let header = exactly(4) else { return nil }
        let length = Int(UInt32(header[0]) | UInt32(header[1]) << 8 | UInt32(header[2]) << 16 | UInt32(header[3]) << 24)
        guard length <= maxFrame else { return nil }
        return exactly(length)
    }
}
