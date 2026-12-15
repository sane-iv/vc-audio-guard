import Foundation

// VC Audio Guard browser protocol, version 1. Documented in TECHNICAL_DESIGN.md §4.4.
//
// Frames: 4-byte little-endian length + UTF-8 JSON object, both on the browser's
// Native Messaging stdio and on the app's Unix socket.
//
// Everything that arrives from a browser is untrusted. It is validated here and
// reduced to plain values; URLs are reduced to a lowercase host name and used
// only for site-exclusion matching.

public enum BrowserKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case chrome, brave, edge, opera, vivaldi, chromium, arc, firefox, safari, unknown
    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chrome: "Google Chrome"
        case .brave: "Brave"
        case .edge: "Microsoft Edge"
        case .opera: "Opera"
        case .vivaldi: "Vivaldi"
        case .chromium: "Chromium"
        case .arc: "Arc"
        case .firefox: "Firefox"
        case .safari: "Safari"
        case .unknown: "Other browser"
        }
    }

    /// Identifies a browser from its executable or bundle path (used by the
    /// native host on its parent process, never from extension-supplied data).
    public static func identify(executablePath path: String) -> BrowserKind {
        let lower = path.lowercased()
        let table: [(String, BrowserKind)] = [
            ("brave browser", .brave), ("microsoft edge", .edge), ("opera", .opera), ("vivaldi", .vivaldi),
            ("google chrome", .chrome), ("arc.app", .arc), ("chromium", .chromium), ("firefox", .firefox),
            ("safari", .safari),
        ]
        return table.first { lower.contains($0.0) }?.1 ?? .unknown
    }
}

public enum MediaPlaybackState: String, Codable, Sendable {
    case playing = "PLAYING", paused = "PAUSED", ended = "ENDED", removed = "REMOVED"
}

/// One media element in one frame of one tab.
public struct MediaReport: Equatable, Sendable {
    public let tabId: Int
    public let frameId: Int
    public let mediaId: String
    public let state: MediaPlaybackState
    public let muted: Bool
    public let host: String?
    public let tabActive: Bool
}

public enum InboundMessage: Equatable, Sendable {
    /// From the native host or Safari extension handler: who is on the other end.
    case hostHello(browser: BrowserKind, session: String, persistent: Bool)
    /// From the native host: the browser side closed.
    case hostBye
    /// From the Safari handler: requests queued commands.
    case hostPoll
    case extensionHello(version: String)
    case mediaState(MediaReport)
    case tabClosed(tabId: Int)
    /// The full set of currently playing media known to the extension.
    case heartbeat([MediaReport])
    case ack(commandID: String, paused: Int)
    /// Local control from `vcagctl app …` (never accepted from extensions: hosts drop HOST_* frames).
    case hostControl(ControlAction)
}

public enum ControlAction: String, Sendable, CaseIterable {
    case toggle, mute, unmute, resume, status, quit
    /// App-level checks: `click` runs the status item's left-click action,
    /// `menu` reports the titles of its right-click menu.
    case click, menu
}

public enum OutboundCommand: String, Codable, Sendable {
    case pauseAll = "PAUSE_ALL"
    case resumeAll = "RESUME_ALL"
}

public struct ProtocolError: Error, Equatable, CustomStringConvertible {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
    public var description: String { reason }
}

public enum MessageProtocol {
    public static let version = 1
    public static let maxFrameBytes = 1_048_576
    public static let maxHeartbeatItems = 512
    public static let maxURLLength = 4096

    // MARK: Framing

    public static func frame(_ json: Data) -> Data {
        var length = UInt32(json.count).littleEndian
        var data = Data(bytes: &length, count: 4)
        data.append(json)
        return data
    }

    public static func frame(object: [String: Any]) -> Data {
        frame((try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8))
    }

    /// Splits complete frames off the front of `buffer`. Throws on an oversized frame.
    public static func extractFrames(from buffer: inout Data) throws -> [Data] {
        var frames: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(UInt32(buffer[start]) | UInt32(buffer[start + 1]) << 8
                | UInt32(buffer[start + 2]) << 16 | UInt32(buffer[start + 3]) << 24)
            guard length <= maxFrameBytes else { throw ProtocolError("frame of \(length) bytes exceeds limit") }
            guard buffer.count >= 4 + length else { break }
            frames.append(Data(buffer[(start + 4)..<(start + 4 + length)]))
            buffer.removeSubrange(start..<(start + 4 + length))
        }
        return frames
    }

    public static func command(_ command: OutboundCommand, id: String) -> Data {
        frame(object: ["v": version, "type": "COMMAND", "command": command.rawValue, "id": id])
    }

    public static func commandsReply(_ commands: [(OutboundCommand, String)]) -> Data {
        frame(object: ["v": version, "type": "COMMANDS",
                       "commands": commands.map { ["command": $0.0.rawValue, "id": $0.1] }])
    }

    // MARK: Validation

    public static func parse(_ data: Data) throws -> InboundMessage {
        guard data.count <= maxFrameBytes else { throw ProtocolError("message too large") }
        guard let object = try? JSONSerialization.jsonObject(with: data), let json = object as? [String: Any] else {
            throw ProtocolError("not a JSON object")
        }
        guard let type = json["type"] as? String, type.count <= 32 else { throw ProtocolError("missing type") }
        switch type.uppercased() {
        case "HOST_HELLO":
            let browser = BrowserKind(rawValue: try string(json, "browser", max: 32)) ?? .unknown
            let session = try identifier(json, "session")
            return .hostHello(browser: browser, session: session, persistent: json["persistent"] as? Bool ?? true)
        case "HOST_BYE", "BROWSER_DISCONNECTED":
            return .hostBye
        case "HOST_POLL":
            return .hostPoll
        case "HOST_CONTROL":
            guard let action = ControlAction(rawValue: try string(json, "action", max: 16)) else {
                throw ProtocolError("unknown control action")
            }
            return .hostControl(action)
        case "HELLO":
            return .extensionHello(version: (try? string(json, "version", max: 32)) ?? "?")
        case "MEDIA_STATE":
            return .mediaState(try media(json, requireState: true))
        case "TAB_CLOSED":
            return .tabClosed(tabId: try integer(json, "tabId"))
        case "HEARTBEAT":
            guard let items = json["playing"] as? [Any], items.count <= maxHeartbeatItems else {
                throw ProtocolError("HEARTBEAT.playing must be an array of at most \(maxHeartbeatItems)")
            }
            return .heartbeat(try items.map { item in
                guard let entry = item as? [String: Any] else { throw ProtocolError("HEARTBEAT item is not an object") }
                return try media(entry, requireState: false)
            })
        case "ACK":
            return .ack(commandID: try identifier(json, "id"),
                        paused: min(max((json["paused"] as? Int) ?? 0, 0), 10_000))
        default:
            throw ProtocolError("unknown type \(type.prefix(32))")
        }
    }

    private static func media(_ json: [String: Any], requireState: Bool) throws -> MediaReport {
        let state: MediaPlaybackState
        if requireState {
            guard let raw = json["state"] as? String, let parsed = MediaPlaybackState(rawValue: raw.uppercased()) else {
                throw ProtocolError("state must be PLAYING, PAUSED, ENDED or REMOVED")
            }
            state = parsed
        } else {
            state = .playing
        }
        let muted = json["muted"] as? Bool ?? false
        let url = json["url"] as? String
        return MediaReport(tabId: try integer(json, "tabId"),
                           frameId: (try? integer(json, "frameId")) ?? 0,
                           mediaId: try identifier(json, "mediaId"),
                           state: state, muted: muted,
                           host: url.flatMap(host(fromUntrustedURL:)),
                           tabActive: json["tabActive"] as? Bool ?? true)
    }

    private static func integer(_ json: [String: Any], _ key: String) throws -> Int {
        guard let number = json[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ProtocolError("\(key) must be an integer")
        }
        let value = number.doubleValue
        guard value.rounded() == value, value >= -1, value <= Double(Int32.max) else {
            throw ProtocolError("\(key) out of range")
        }
        return Int(value)
    }

    private static func string(_ json: [String: Any], _ key: String, max: Int) throws -> String {
        guard let value = json[key] as? String, !value.isEmpty, value.count <= max else {
            throw ProtocolError("\(key) must be a string of 1...\(max) characters")
        }
        return value
    }

    private static let identifierCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_:."))

    private static func identifier(_ json: [String: Any], _ key: String) throws -> String {
        let value = try string(json, key, max: 64)
        guard value.unicodeScalars.allSatisfy({ $0.isASCII && identifierCharacters.contains($0) }) else {
            throw ProtocolError("\(key) contains invalid characters")
        }
        return value
    }

    /// Reduces an untrusted URL to a lowercase host for exclusion matching. Only http(s).
    public static func host(fromUntrustedURL url: String) -> String? {
        guard url.count <= maxURLLength, let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty, host.count <= 253,
              host.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-.[]:".unicodeScalars.contains($0)) })
        else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
}
