import Foundation

public struct MediaSourceKey: Hashable, Sendable {
    public let session: String
    public let tabId: Int
    public let frameId: Int
    public let mediaId: String

    public init(session: String, tabId: Int, frameId: Int, mediaId: String) {
        self.session = session; self.tabId = tabId; self.frameId = frameId; self.mediaId = mediaId
    }
}

public struct MediaSource: Equatable, Sendable, Identifiable {
    public var id: MediaSourceKey { key }
    public let key: MediaSourceKey
    public let browser: BrowserKind
    public var host: String?
    public var muted: Bool
    public var tabActive: Bool
    public var lastSeen: Date

    public init(key: MediaSourceKey, browser: BrowserKind, host: String?, muted: Bool, tabActive: Bool, lastSeen: Date) {
        self.key = key; self.browser = browser; self.host = host; self.muted = muted
        self.tabActive = tabActive; self.lastSeen = lastSeen
    }
}

/// Tracks media that browsers report as playing. Pure value type; time is passed in.
public struct PlaybackMonitor: Sendable {
    public private(set) var sources: [MediaSourceKey: MediaSource] = [:]
    /// Last message time per session, for expiring sessions that cannot report a disconnect.
    public private(set) var sessions: [String: (browser: BrowserKind, lastSeen: Date)] = [:]
    /// Sources not re-reported within this interval are dropped (stale reports).
    public var sourceTTL: TimeInterval = 20

    public init() {}

    public mutating func sessionStarted(_ session: String, browser: BrowserKind, now: Date) {
        sessions[session] = (browser, now)
    }

    /// Applies one validated message. Returns true if the playing set changed.
    @discardableResult
    public mutating func apply(_ message: InboundMessage, session: String, browser: BrowserKind, now: Date) -> Bool {
        sessions[session] = (browser, now)
        let before = sources
        switch message {
        case .mediaState(let report):
            let key = MediaSourceKey(session: session, tabId: report.tabId, frameId: report.frameId, mediaId: report.mediaId)
            if report.state == .playing {
                sources[key] = MediaSource(key: key, browser: browser, host: report.host, muted: report.muted,
                                           tabActive: report.tabActive, lastSeen: now)
            } else {
                sources[key] = nil
            }
        case .tabClosed(let tabId):
            sources = sources.filter { !($0.key.session == session && $0.key.tabId == tabId) }
        case .heartbeat(let reports):
            // The heartbeat is the extension's full playing set for this session.
            sources = sources.filter { $0.key.session != session }
            for report in reports {
                let key = MediaSourceKey(session: session, tabId: report.tabId, frameId: report.frameId, mediaId: report.mediaId)
                sources[key] = MediaSource(key: key, browser: browser, host: report.host, muted: report.muted,
                                           tabActive: report.tabActive, lastSeen: now)
            }
        case .hostBye:
            return disconnect(session)
        default:
            break
        }
        return Self.changedMeaningfully(before, sources)
    }

    @discardableResult
    public mutating func disconnect(_ session: String) -> Bool {
        sessions[session] = nil
        let before = sources.count
        sources = sources.filter { $0.key.session != session }
        return before != sources.count
    }

    /// Drops stale sources and silent sessions. Returns true if anything was removed.
    @discardableResult
    public mutating func expire(now: Date) -> Bool {
        let before = sources.count
        sources = sources.filter { now.timeIntervalSince($0.value.lastSeen) <= sourceTTL }
        for (session, info) in sessions where now.timeIntervalSince(info.lastSeen) > sourceTTL * 3 {
            sessions[session] = nil
        }
        return before != sources.count
    }

    /// Ignores lastSeen refreshes when deciding whether to re-evaluate.
    private static func changedMeaningfully(_ a: [MediaSourceKey: MediaSource], _ b: [MediaSourceKey: MediaSource]) -> Bool {
        guard a.count == b.count else { return true }
        for (key, source) in a {
            guard let other = b[key], other.host == source.host, other.muted == source.muted,
                  other.tabActive == source.tabActive else { return true }
        }
        return false
    }
}

/// A per-site automation rule. `automate == false` excludes the site.
public struct SiteRule: Codable, Hashable, Sendable, Identifiable {
    public var id: String { pattern }
    public var pattern: String
    public var automate: Bool

    public init(pattern: String, automate: Bool) {
        self.pattern = SiteRule.normalize(pattern)
        self.automate = automate
    }

    /// Accepts "youtube.com", "https://www.youtube.com/watch", "*.youtube.com".
    public static func normalize(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let host = MessageProtocol.host(fromUntrustedURL: text.contains("://") ? text : "https://\(text)") {
            text = host
        }
        while text.hasPrefix("*.") { text.removeFirst(2) }
        if text.hasPrefix("www.") { text.removeFirst(4) }
        return text
    }

    public func matches(_ host: String) -> Bool {
        !pattern.isEmpty && (host == pattern || host.hasSuffix("." + pattern))
    }
}

/// Decides which reported sources count towards muting.
public struct RuleEvaluator: Sendable, Equatable, Codable {
    public var monitorMutedMedia = false
    public var monitorMultipleTabs = true
    public var enabledBrowsers: Set<BrowserKind> = Set(BrowserKind.allCases)
    public var siteRules: [SiteRule] = RuleEvaluator.defaultSiteRules
    /// Whether sites without a rule (and media with no http host) are automated.
    public var automateOtherSites = true

    public static let defaultSiteRules = [
        SiteRule(pattern: "youtube.com", automate: true),
        SiteRule(pattern: "netflix.com", automate: true),
        SiteRule(pattern: "twitch.tv", automate: true),
        SiteRule(pattern: "open.spotify.com", automate: true),
    ]

    public init() {}

    /// The most specific matching rule wins.
    public func automates(host: String?) -> Bool {
        guard let host else { return automateOtherSites }
        let rule = siteRules.filter { $0.matches(host) }.max { $0.pattern.count < $1.pattern.count }
        return rule?.automate ?? automateOtherSites
    }

    public func counts(_ source: MediaSource) -> Bool {
        enabledBrowsers.contains(source.browser)
            && (monitorMutedMedia || !source.muted)
            && (monitorMultipleTabs || source.tabActive)
            && automates(host: source.host)
    }

    public func active(_ sources: some Collection<MediaSource>) -> [MediaSource] {
        sources.filter(counts)
    }
}
