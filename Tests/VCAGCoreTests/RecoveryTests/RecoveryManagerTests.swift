import CoreAudio
import XCTest
@testable import VCAGCore

final class RecoveryManagerTests: XCTestCase {
    var hal: FakeAudioHardware!
    var store: InMemoryMuteStateStore!
    var recovery: RecoveryManager!

    override func setUp() {
        hal = FakeAudioHardware()
        store = InMemoryMuteStateStore()
        recovery = RecoveryManager(operations: MuteOperations(hardware: hal, store: store), log: EventLog(fileName: nil))
    }

    private func muteAs(pid: Int32, _ id: AudioDeviceID) throws {
        let ops = MuteOperations(hardware: hal, store: store)
        _ = ops.mute(DeviceDiscovery(hardware: hal).inventory()!.devices.first { $0.id == id }!)
        try store.update { records in
            for key in records.keys { records[key]?.ownerPID = pid }
        }
    }

    func testLiveOwnerIsLeftAlone() throws {
        hal.add(10, .builtIn(), isDefault: true)
        try muteAs(pid: 4242, 10)
        let pass = recovery.restoreOrphans(isAlive: { $0 == 4242 })
        XCTAssertEqual(pass.liveOwners, [4242])
        XCTAssertEqual(hal.value(10, ControlAddress(.muteSwitch)), 1)
    }

    func testDeadOwnerIsRestoredFailOpen() throws {
        hal.add(10, .builtIn(volume: 0.33), isDefault: true)
        try muteAs(pid: 4242, 10)
        let pass = recovery.restoreOrphans(isAlive: { _ in false })
        XCTAssertEqual(pass.restored, ["BuiltInMicrophoneDevice"])
        XCTAssertEqual(hal.value(10, ControlAddress(.muteSwitch)), 0)
        XCTAssertEqual(hal.value(10, ControlAddress(.volumeScalar)), 0.33)
        XCTAssertTrue(try store.load().isEmpty)
    }

    func testPreMutedDeviceIsNotTouchedByRecovery() throws {
        hal.add(10, .builtIn(volume: 0, muted: 1), isDefault: true)
        try muteAs(pid: 4242, 10) // already fully closed: no record is created
        XCTAssertTrue(try store.load().isEmpty)
        _ = recovery.restoreOrphans(isAlive: { _ in false })
        XCTAssertEqual(hal.value(10, ControlAddress(.muteSwitch)), 1)
        XCTAssertTrue(hal.writes.isEmpty)
    }

    func testDisconnectedDuringRecoveryIsRestoredOnReconnect() throws {
        hal.add(20, .usbStereo(), isDefault: true)
        try muteAs(pid: 4242, 20)
        hal.remove(20)
        var pass = recovery.restoreOrphans(isAlive: { _ in false })
        XCTAssertEqual(pass.pending, ["USB-1"])
        var back = FakeAudioHardware.Device.usbStereo(left: 0, right: 0)
        back.controls[ControlAddress(.muteSwitch)]?.value = 1
        hal.add(25, back)
        pass = recovery.restoreOrphans(isAlive: { _ in false })
        XCTAssertEqual(pass.restored, ["USB-1"])
        XCTAssertEqual(hal.value(25, ControlAddress(.volumeScalar, element: 1)), 0.8)
    }

    func testUnreadableStateIsReportedNotIgnored() {
        final class BrokenStore: MuteStateStoring, @unchecked Sendable {
            func load() throws -> [String: MuteRecord] { throw MuteStateStoreError.unreadable(path: "x", underlying: "bad") }
            func update(_ transform: (inout [String: MuteRecord]) -> Void) throws { throw MuteStateStoreError.unwritable(path: "x", underlying: "bad") }
        }
        let broken = RecoveryManager(operations: MuteOperations(hardware: hal, store: BrokenStore()), log: EventLog(fileName: nil))
        XCTAssertNotNil(broken.restoreOrphans(isAlive: { _ in false }).error)
    }

    func testOwnerAliveCheckRejectsForeignAndDeadPIDs() {
        XCTAssertFalse(RecoveryManager.isOwnerAlive(0))
        XCTAssertFalse(RecoveryManager.isOwnerAlive(-5))
        XCTAssertFalse(RecoveryManager.isOwnerAlive(1), "launchd is not an owner")
        XCTAssertFalse(RecoveryManager.isOwnerAlive(ProcessInfo.processInfo.processIdentifier), "the test runner is not an owner")
    }
}
