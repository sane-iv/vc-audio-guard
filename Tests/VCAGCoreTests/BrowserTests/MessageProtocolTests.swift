import XCTest
@testable import VCAGCore

final class MessageProtocolTests: XCTestCase {
    private func parse(_ json: String) throws -> InboundMessage {
        try MessageProtocol.parse(Data(json.utf8))
    }

    func testValidMediaStateReducesURLToHost() throws {
        let message = try parse(#"{"v":1,"type":"MEDIA_STATE","tabId":12,"frameId":0,"mediaId":"e1","state":"playing","muted":false,"url":"https://www.youtube.com/watch?v=example","tabActive":true}"#)
        XCTAssertEqual(message, .mediaState(MediaReport(tabId: 12, frameId: 0, mediaId: "e1", state: .playing, muted: false,
                                                        host: "youtube.com", tabActive: true)))
    }

    func testSpecExampleShapeIsAccepted() throws {
        let message = try parse(#"{"type":"MEDIA_STATE","browser":"chrome","tabId":12,"mediaId":"video-1","state":"playing","url":"https://youtube.com/watch?v=example"}"#)
        guard case .mediaState(let report) = message else { return XCTFail() }
        XCTAssertEqual(report.mediaId, "video-1")
        XCTAssertEqual(report.host, "youtube.com")
    }

    func testRejectsBadInput() {
        let bad = [
            "not json",
            "[1,2]",
            #"{"type":"MEDIA_STATE","tabId":"12","mediaId":"e1","state":"PLAYING"}"#,
            #"{"type":"MEDIA_STATE","tabId":12.5,"mediaId":"e1","state":"PLAYING"}"#,
            #"{"type":"MEDIA_STATE","tabId":true,"mediaId":"e1","state":"PLAYING"}"#,
            #"{"type":"MEDIA_STATE","tabId":99999999999,"mediaId":"e1","state":"PLAYING"}"#,
            #"{"type":"MEDIA_STATE","tabId":1,"mediaId":"<script>","state":"PLAYING"}"#,
            #"{"type":"MEDIA_STATE","tabId":1,"mediaId":"e1","state":"EXPLODING"}"#,
            #"{"type":"MEDIA_STATE","tabId":1,"mediaId":"\#(String(repeating: "a", count: 65))","state":"PLAYING"}"#,
            #"{"type":"LAUNCH_MISSILES"}"#,
            #"{"type":"HEARTBEAT","playing":"nope"}"#,
        ]
        for json in bad {
            XCTAssertThrowsError(try parse(json), json)
        }
    }

    func testUntrustedURLsAreReducedOrDropped() {
        XCTAssertEqual(MessageProtocol.host(fromUntrustedURL: "https://Music.YouTube.com/x"), "music.youtube.com")
        XCTAssertNil(MessageProtocol.host(fromUntrustedURL: "file:///etc/passwd"))
        XCTAssertNil(MessageProtocol.host(fromUntrustedURL: "javascript:alert(1)"))
        XCTAssertNil(MessageProtocol.host(fromUntrustedURL: "https://" + String(repeating: "a", count: 300) + ".com"))
        XCTAssertNil(MessageProtocol.host(fromUntrustedURL: "https://exa mple.com"))
        XCTAssertNil(MessageProtocol.host(fromUntrustedURL: "https://xn--80ak6aa92e.com\u{202e}"))
    }

    func testHeartbeatAndLimits() throws {
        let items = (0..<3).map { #"{"tabId":\#($0),"mediaId":"e\#($0)","muted":false,"url":"https://a.com"}"# }.joined(separator: ",")
        guard case .heartbeat(let reports) = try parse(#"{"type":"HEARTBEAT","playing":[\#(items)]}"#) else { return XCTFail() }
        XCTAssertEqual(reports.count, 3)
        XCTAssertTrue(reports.allSatisfy { $0.state == .playing })
        let tooMany = (0...MessageProtocol.maxHeartbeatItems).map { _ in #"{"tabId":1,"mediaId":"e1"}"# }.joined(separator: ",")
        XCTAssertThrowsError(try parse(#"{"type":"HEARTBEAT","playing":[\#(tooMany)]}"#))
    }

    func testFramingRoundTripAndOversize() throws {
        var buffer = MessageProtocol.frame(Data(#"{"a":1}"#.utf8)) + MessageProtocol.frame(Data(#"{"b":2}"#.utf8))
        buffer.append(contentsOf: [10, 0]) // partial header
        let frames = try MessageProtocol.extractFrames(from: &buffer)
        XCTAssertEqual(frames.map { String(decoding: $0, as: UTF8.self) }, [#"{"a":1}"#, #"{"b":2}"#])
        XCTAssertEqual(buffer.count, 2)
        var huge = Data([0xFF, 0xFF, 0xFF, 0x7F])
        XCTAssertThrowsError(try MessageProtocol.extractFrames(from: &huge))
    }

    func testBrowserIdentificationFromProcessPath() {
        XCTAssertEqual(BrowserKind.identify(executablePath: "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser"), .brave)
        XCTAssertEqual(BrowserKind.identify(executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"), .chrome)
        XCTAssertEqual(BrowserKind.identify(executablePath: "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"), .edge)
        XCTAssertEqual(BrowserKind.identify(executablePath: "/Applications/Firefox.app/Contents/MacOS/firefox"), .firefox)
        XCTAssertEqual(BrowserKind.identify(executablePath: "/usr/bin/evil"), .unknown)
    }
}

final class PlaybackMonitorTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func media(_ tab: Int, _ id: String, _ state: MediaPlaybackState, muted: Bool = false,
                       host: String? = "youtube.com", active: Bool = true) -> InboundMessage {
        .mediaState(MediaReport(tabId: tab, frameId: 0, mediaId: id, state: state, muted: muted, host: host, tabActive: active))
    }

    func testTwoTabsOnePausedStillPlaying() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "e1", .playing), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(2, "e1", .playing), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(2, "e1", .paused), session: "s", browser: .chrome, now: t0)
        XCTAssertEqual(RuleEvaluator().active(monitor.sources.values).count, 1)
        monitor.apply(.tabClosed(tabId: 1), session: "s", browser: .chrome, now: t0)
        XCTAssertTrue(monitor.sources.isEmpty)
    }

    func testTwoBrowsersAndDisconnect() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "e1", .playing), session: "chrome-1", browser: .chrome, now: t0)
        monitor.apply(media(1, "e1", .playing), session: "brave-1", browser: .brave, now: t0)
        XCTAssertEqual(monitor.sources.count, 2, "same tab/media IDs in different browsers are distinct")
        XCTAssertTrue(monitor.disconnect("chrome-1"))
        XCTAssertEqual(monitor.sources.values.map(\.browser), [.brave])
    }

    func testEndedAndRemovedStopCounting() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "e1", .playing), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(1, "e1", .ended), session: "s", browser: .chrome, now: t0)
        XCTAssertTrue(monitor.sources.isEmpty)
        monitor.apply(media(1, "e2", .playing), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(1, "e2", .removed), session: "s", browser: .chrome, now: t0)
        XCTAssertTrue(monitor.sources.isEmpty)
    }

    func testStaleReportsExpire() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "e1", .playing), session: "s", browser: .safari, now: t0)
        XCTAssertFalse(monitor.expire(now: t0.addingTimeInterval(10)))
        XCTAssertTrue(monitor.expire(now: t0.addingTimeInterval(monitor.sourceTTL + 1)))
        XCTAssertTrue(monitor.sources.isEmpty)
    }

    func testHeartbeatReplacesSessionSetAndRefreshesWithoutChange() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "e1", .playing), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(1, "e9", .playing), session: "other", browser: .chrome, now: t0)
        let report = MediaReport(tabId: 1, frameId: 0, mediaId: "e1", state: .playing, muted: false, host: "youtube.com", tabActive: true)
        XCTAssertFalse(monitor.apply(.heartbeat([report]), session: "s", browser: .chrome, now: t0.addingTimeInterval(5)),
                       "a refresh of the same set is not a change")
        XCTAssertEqual(monitor.sources.values.first { $0.key.session == "s" }?.lastSeen, t0.addingTimeInterval(5))
        XCTAssertTrue(monitor.apply(.heartbeat([]), session: "s", browser: .chrome, now: t0))
        XCTAssertEqual(monitor.sources.count, 1, "other sessions untouched")
    }

    func testRulesMutedTabsBrowsersAndExclusions() {
        var monitor = PlaybackMonitor()
        monitor.apply(media(1, "a", .playing, muted: true), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(2, "b", .playing, host: "coursera.org"), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(3, "c", .playing, host: "music.youtube.com", active: false), session: "s", browser: .chrome, now: t0)
        monitor.apply(media(4, "d", .playing, host: "example.com"), session: "f", browser: .firefox, now: t0)
        var rules = RuleEvaluator()
        rules.siteRules.append(SiteRule(pattern: "coursera.org", automate: false))
        XCTAssertEqual(Set(rules.active(monitor.sources.values).map(\.key.mediaId)), ["c", "d"])
        rules.monitorMutedMedia = true
        rules.monitorMultipleTabs = false
        rules.enabledBrowsers.remove(.firefox)
        XCTAssertEqual(Set(rules.active(monitor.sources.values).map(\.key.mediaId)), ["a"])
    }

    func testSiteRuleMatchingIsSuffixBasedAndMostSpecificWins() {
        var rules = RuleEvaluator()
        rules.siteRules = [SiteRule(pattern: "youtube.com", automate: true), SiteRule(pattern: "music.youtube.com", automate: false)]
        XCTAssertTrue(rules.automates(host: "youtube.com"))
        XCTAssertTrue(rules.automates(host: "m.youtube.com"))
        XCTAssertFalse(rules.automates(host: "music.youtube.com"))
        XCTAssertTrue(rules.automates(host: "notyoutube.com"), "no partial-label match; falls back to other sites")
        rules.automateOtherSites = false
        XCTAssertFalse(rules.automates(host: "notyoutube.com"))
        XCTAssertFalse(rules.automates(host: nil))
        XCTAssertEqual(SiteRule.normalize("  https://www.Coursera.org/learn/x "), "coursera.org")
        XCTAssertEqual(SiteRule.normalize("*.example.com"), "example.com")
    }
}
