import AVFoundation
import CoreAudio
import Foundation
import VCAGCore

// vcagctl — Milestone 1 command-line harness for VC Audio Guard's audio layer.
// It uses the same write-ahead state file as the app, so `vcagctl unmute`
// (or the app) can restore anything a crashed run left muted.

let hardware = CoreAudioController()
let store = FileMuteStateStore()
let operations = MuteOperations(hardware: hardware, store: store)
let discovery = DeviceDiscovery(hardware: hardware)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func fmt(_ value: Double?) -> String {
    guard let value else { return "unreadable" }
    return value == value.rounded() ? String(Int(value)) : String(format: "%.4f", value)
}

func inventoryOrFail() -> DeviceDiscovery.Inventory {
    guard let inventory = discovery.inventory() else { fail("Core Audio did not return the device list") }
    return inventory
}

/// `--device UID`, `--all`, or the default input.
func selectedDevices(_ args: [String], _ inventory: DeviceDiscovery.Inventory) -> [AudioDevice] {
    if args.contains("--all") { return inventory.devices }
    if let index = args.firstIndex(of: "--device"), index + 1 < args.count {
        let uid = args[index + 1]
        guard let device = inventory.device(uid: uid) else { fail("no input device with UID \(uid)") }
        return [device]
    }
    guard let device = inventory.devices.first(where: \.isDefaultInput) else { fail("no default input device") }
    return [device]
}

func printDevice(_ device: AudioDevice, record: MuteRecord?) {
    let flags = [device.isDefaultInput ? "DEFAULT" : nil, device.isRunningSomewhere ? "in use" : nil,
                 record != nil ? "OWNED(\(record!.phase.rawValue))" : nil].compactMap { $0 }
    print("• \(device.name)  [\(flags.joined(separator: ", "))]")
    print("    uid=\(device.uid) id=\(device.id) transport=\(device.transport.rawValue) inputChannels=\(device.inputChannelCount)")
    print("    capability=\(device.capability.rawValue) silence=\(device.silence)")
    for control in device.controls {
        let access = control.writable.map { $0 ? "RW" : "RO" } ?? "access?"
        print("      \(control.address.description.padding(toLength: 26, withPad: " ", startingAt: 0)) \(fmt(control.value).padding(toLength: 10, withPad: " ", startingAt: 0)) \(access)")
    }
    if let record {
        let originals = record.originals.sorted { $0.key < $1.key }.map { "\($0.key)=\(fmt($0.value))" }
        print("    saved originals: \(originals.joined(separator: " "))")
    }
}

func list() {
    let inventory = inventoryOrFail()
    let records = (try? store.load()) ?? [:]
    print("Input devices (\(inventory.devices.count)):")
    for device in inventory.devices { printDevice(device, record: records[device.uid]) }
    if !inventory.unresolved.isEmpty { print("Unresolved device IDs: \(inventory.unresolved)") }
    let absent = records.keys.filter { inventory.device(uid: $0) == nil }
    if !absent.isEmpty { print("Owed a restore but disconnected: \(absent.sorted())") }
    let capturing = hardware.capturingProcesses()
    print("Processes capturing audio input: " + (capturing.isEmpty ? "none"
        : capturing.map { "\($0.bundleID ?? "?") (pid \($0.pid))" }.joined(separator: ", ")))
}

func muteCommand(_ args: [String]) {
    let inventory = inventoryOrFail()
    var kinds = Set(ControlKind.allCases)
    if args.contains("--switch-only") { kinds = [.muteSwitch] }
    if args.contains("--gain-only") { kinds = [.virtualMainVolume, .volumeScalar] }
    var exitCode: Int32 = 0
    for device in selectedDevices(args, inventory) {
        let result = operations.mute(device, kinds: kinds)
        for write in result.writes {
            print("  set \(write.address) → \(fmt(write.address.kind.muteTarget)) status=\(write.status)")
        }
        print("\(device.name): \(result.outcome)")
        if !result.outcome.isVerifiedSilent { exitCode = 2 }
    }
    exit(exitCode)
}

func unmuteCommand() {
    let inventory = inventoryOrFail()
    let records: [String: MuteRecord]
    do { records = try store.load() } catch { fail(String(describing: error)) }
    if records.isEmpty { print("Nothing to restore.") }
    var exitCode: Int32 = 0
    for uid in records.keys.sorted() {
        let result = operations.restore(uid: uid, device: inventory.device(uid: uid))
        print("\(records[uid]?.name ?? uid): \(result.outcome)"
            + (result.keptExternal.isEmpty ? "" : " (kept later external changes: \(result.keptExternal))"))
        if result.outcome != .restored { exitCode = 2 }
    }
    exit(exitCode)
}

/// Mute → verify → restore → compare with the original snapshot, on real hardware.
func selftest(_ args: [String]) {
    let inventory = inventoryOrFail()
    var passed = true
    func check(_ condition: Bool, _ label: String) {
        print("  [\(condition ? "PASS" : "FAIL")] \(label)")
        passed = passed && condition
    }
    for device in selectedDevices(args, inventory) {
        print("Self-test: \(device.name) (\(device.uid)), capability \(device.capability.rawValue)")
        if (try? store.load())?[device.uid] != nil { fail("\(device.uid) already has a restore record; run `vcagctl unmute` first") }
        let before = discovery.describe(device.id, uid: device.uid)
        let muted = operations.mute(before)
        print("  mute outcome: \(muted.outcome)")
        for control in muted.device.controls { print("    after mute \(control.address): \(fmt(control.value))") }
        if muted.outcome == .alreadyMuted {
            check(muted.writes.isEmpty, "already-muted device left untouched")
            continue
        }
        check(muted.outcome == .muted, "verified: mute switch engaged and input level 0")
        check(device.capability == .unsupported || (try? store.load())?[device.uid]?.phase == .muted, "restore record persisted (phase muted)")
        let restored = operations.restore(uid: device.uid, device: muted.device)
        print("  restore outcome: \(restored.outcome)")
        check(restored.outcome == .restored || (device.capability == .unsupported && restored.outcome == .nothingToRestore),
              "restore completed")
        let after = discovery.describe(device.id, uid: device.uid)
        for control in before.controls {
            let now = after.control(control.address)?.value
            let same = control.value == nil ? now == nil
                : now.map { MuteOperations.matches($0, control.value!, kind: control.address.kind) } ?? false
            check(same, "\(control.address) restored: was \(fmt(control.value)), now \(fmt(now))")
        }
        check((try? store.load())?[device.uid] == nil, "restore record removed")
    }
    print(passed ? "SELF-TEST PASSED" : "SELF-TEST FAILED")
    exit(passed ? 0 : 1)
}

// MARK: - Capture test

/// Measures input level (never stores or transmits audio) under each mute strategy.
/// Optionally plays a 440 Hz tone through the default output to simulate media.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var sumSquares = 0.0
    private var count = 0
    private var peak: Float = 0

    func reset() { lock.withLock { sumSquares = 0; count = 0; peak = 0 } }

    func consume(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        var localSum = 0.0
        var localPeak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for i in 0..<frames {
                let sample = data[channel][i]
                localSum += Double(sample * sample)
                localPeak = max(localPeak, abs(sample))
            }
        }
        lock.withLock {
            sumSquares += localSum
            count += frames * Int(buffer.format.channelCount)
            peak = max(peak, localPeak)
        }
    }

    func read() -> (rmsDB: Double, peakDB: Double, peak: Float, samples: Int) {
        lock.withLock {
            let rms = count > 0 ? (sumSquares / Double(count)).squareRoot() : 0
            func db(_ x: Double) -> Double { x > 0 ? 20 * log10(x) : -.infinity }
            return (db(rms), db(Double(peak)), peak, count)
        }
    }
}

func captureTest(_ args: [String]) async {
    let seconds = (args.firstIndex(of: "--seconds").flatMap { Double(args[safe: $0 + 1] ?? "") }) ?? 3
    let playTone = args.contains("--tone")
    switch AVCaptureDevice.authorizationStatus(for: .audio) {
    case .authorized: break
    case .notDetermined where args.contains("--no-prompt"):
        fail("microphone permission not yet granted to this terminal; rerun without --no-prompt to be asked")
    case .notDetermined:
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        if !granted { fail("microphone access denied; grant it to your terminal in System Settings › Privacy & Security › Microphone") }
    default:
        fail("microphone access denied; grant it to your terminal in System Settings › Privacy & Security › Microphone")
    }
    let inventory = inventoryOrFail()
    guard let device = inventory.devices.first(where: \.isDefaultInput) else { fail("no default input device") }
    if (try? store.load())?[device.uid] != nil { fail("\(device.uid) already has a restore record; run `vcagctl unmute` first") }
    print("Capture test on \(device.name), \(seconds)s per phase\(playTone ? ", 440 Hz tone on default output" : ", using whatever is playing")")
    print("Samples are measured in memory and discarded; nothing is recorded to disk.")

    let engine = AVAudioEngine()
    let meter = LevelMeter()
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in meter.consume(buffer) }
    var tone: AVAudioSourceNode?
    if playTone {
        let outFormat = engine.outputNode.inputFormat(forBus: 0)
        let rate = outFormat.sampleRate
        nonisolated(unsafe) var phase = 0.0
        let node = AVAudioSourceNode(format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!) { _, _, frames, buffers in
            let list = UnsafeMutableAudioBufferListPointer(buffers)
            for frame in 0..<Int(frames) {
                let value = Float(sin(phase) * 0.25)
                phase += 2 * .pi * 440 / rate
                for buffer in list { buffer.mData!.assumingMemoryBound(to: Float.self)[frame] = value }
            }
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        tone = node
    }
    do { try engine.start() } catch { fail("audio engine failed to start: \(error)") }
    defer { engine.stop() }
    _ = tone
    try? await Task.sleep(for: .milliseconds(500))

    func measure(_ label: String) async -> (rmsDB: Double, peakDB: Double, peak: Float, samples: Int) {
        try? await Task.sleep(for: .milliseconds(300)) // let the change settle
        meter.reset()
        try? await Task.sleep(for: .seconds(seconds))
        let level = meter.read()
        print(String(format: "  %-34@ rms %7.1f dBFS   peak %7.1f dBFS   (%d samples)", label as NSString,
                     level.rmsDB, level.peakDB, level.samples))
        return level
    }

    let baseline = await measure("open (baseline)")
    var results: [(String, Float)] = []
    for (label, kinds) in [("mute switch only", Set([ControlKind.muteSwitch])),
                           ("input gain zero only", Set([ControlKind.virtualMainVolume, .volumeScalar])),
                           ("VC Audio Guard mute (switch+gain)", Set(ControlKind.allCases))] {
        let fresh = discovery.describe(device.id, uid: device.uid)
        let result = operations.mute(fresh, kinds: kinds)
        let level = await measure("\(label) [\(result.outcome)]")
        results.append((label, level.peak))
        let restored = operations.restore(uid: device.uid, device: discovery.describe(device.id, uid: device.uid))
        if restored.outcome != .restored && restored.outcome != .nothingToRestore {
            print("  WARNING: restore after '\(label)' returned \(restored.outcome); run `vcagctl unmute`")
        }
    }
    let reopened = await measure("open again (restored)")

    print("")
    if baseline.samples == 0 || baseline.peak == 0 {
        print("INCONCLUSIVE: the open microphone delivered digital silence, so the test cannot tell muted from blocked.")
        print("Check microphone permission for this terminal and that \(device.name) is the active input.")
        exit(3)
    }
    for (label, peak) in results {
        let verdict = peak == 0 ? "digital silence" : String(format: "signal still present (peak %.1f dBFS)", 20 * log10(Double(peak)))
        print("  \(label): \(verdict)")
    }
    print(reopened.peak > 0 ? "  Microphone captures again after restore." : "  WARNING: no signal after restore.")
}

/// Runs the real MicrophoneManager (listeners included), holds the mute for N
/// seconds while printing every status change, then unmutes.
func hold(_ args: [String]) async {
    let seconds = (args.firstIndex(of: "--seconds").flatMap { Double(args[safe: $0 + 1] ?? "") }) ?? 10
    let manager = MicrophoneManager(selection: args.contains("--all") ? .allDevices : .defaultInput)
    await manager.start()
    let updates = await manager.statusUpdates()
    let printer = Task {
        for await status in updates {
            let devices = status.devices.filter(\.isTargeted).map { "\($0.name)=\($0.silence)" }.joined(separator: ", ")
            print("[\(String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))] state=\(status.state) wantsMute=\(status.wantsMute) \(devices)"
                + (status.warnings.isEmpty ? "" : " warnings=\(status.warnings)"))
        }
    }
    await manager.mute()
    try? await Task.sleep(for: .seconds(seconds))
    let final = await manager.unmute()
    await manager.stop()
    try? await Task.sleep(for: .milliseconds(100))
    printer.cancel()
    print("Released: \(final.state)")
}

/// Sends a control action to the running app over its local socket.
func appControl(_ args: [String]) {
    guard let name = args.dropFirst().first, let action = ControlAction(rawValue: name) else {
        fail("usage: vcagctl app toggle|mute|unmute|resume|status|quit")
    }
    let fd = BrowserBridge.connect(path: VCAGPaths.bridgeSocket.path)
    guard fd >= 0 else { fail("VC Audio Guard is not running") }
    defer { close(fd) }
    let frame = MessageProtocol.frame(object: ["type": "HOST_CONTROL", "action": action.rawValue])
    _ = frame.withUnsafeBytes { write(fd, $0.baseAddress!, $0.count) }
    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(fd, &chunk, chunk.count)
        guard n > 0 else { break }
        buffer.append(chunk, count: n)
    }
    guard let frames = try? MessageProtocol.extractFrames(from: &buffer), let reply = frames.first else { fail("no reply from app") }
    print(String(decoding: reply, as: UTF8.self))
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Entry point

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "list", nil: list()
case "mute": muteCommand(args)
case "unmute": unmuteCommand()
case "selftest": selftest(args)
case "capture-test": await captureTest(args)
case "hold": await hold(args)
case "app": appControl(args)
case "state-path": print(store.url.path)
default:
    print("""
    usage: vcagctl list
           vcagctl mute [--device UID | --all] [--switch-only | --gain-only]
           vcagctl unmute
           vcagctl selftest [--device UID | --all]
           vcagctl hold [--seconds N] [--all]
           vcagctl capture-test [--seconds N] [--tone] [--no-prompt]
           vcagctl app toggle|mute|unmute|resume|status|quit
           vcagctl state-path
    """)
    exit(64)
}
