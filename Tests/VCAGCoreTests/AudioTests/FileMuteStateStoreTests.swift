import XCTest
@testable import VCAGCore

final class FileMuteStateStoreTests: XCTestCase {
    var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vcag-tests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testRoundTripAndPermissions() throws {
        let store = FileMuteStateStore(url: directory.appendingPathComponent("state.json"))
        XCTAssertTrue(try store.load().isEmpty)
        try store.update { $0["A"] = MuteRecord(uid: "A", name: "Mic", originals: ["volumeScalar:0": 0.5], phase: .muted) }
        let reloaded = FileMuteStateStore(url: store.url)
        XCTAssertEqual(try reloaded.load()["A"]?.originals, ["volumeScalar:0": 0.5])
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testCorruptFileIsAnErrorNotAnEmptyState() throws {
        let url = directory.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: url)
        let store = FileMuteStateStore(url: url)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.update { _ in })
    }

    func testControlKeysRoundTrip() {
        for address in ControlAddress.candidates(channelCount: 4) {
            XCTAssertEqual(ControlAddress(key: address.key), address)
        }
        XCTAssertNil(ControlAddress(key: "bogus"))
        XCTAssertNil(ControlAddress(key: "volumeScalar:x"))
    }
}
