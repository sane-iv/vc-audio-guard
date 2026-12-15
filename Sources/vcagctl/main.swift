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

// MARK: - Voice-processing interaction test

/// Sends one control action to the running app and returns its JSON reply.
func sendControl(_ action: ControlAction) -> String? {
    let fd = BrowserBridge.connect(path: VCAGPaths.bridgeSocket.path)
    guard fd >= 0 else { return nil }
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
    guard let frames = try? MessageProtocol.extractFrames(from: &buffer), let reply = frames.first else { return nil }
    return String(decoding: reply, as: UTF8.self)
}

/// Records every change of the default input's mute switch and level, polled every 20 ms.
final class ControlTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var last: String?
    private let start = Date()
    private var timer: DispatchSourceTimer?
    let device: AudioDevice

    init(device: AudioDevice) { self.device = device }

    func note(_ text: String) {
        lock.withLock { print(String(format: "  %6.2fs  %@", Date().timeIntervalSince(start), text)) }
    }

    func sample() -> String {
        let fresh = discovery.describe(device.id, uid: device.uid)
        var size: UInt32 = 0
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size)
        let capturing = hardware.capturingProcesses().map { $0.bundleID ?? "pid\($0.pid)" }.sorted().joined(separator: ",")
        return fresh.controls.map { "\($0.address.kind)=\(fmt($0.value))" }.joined(separator: " ")
            + " | devices=\(Int(size) / MemoryLayout<AudioObjectID>.size) running=\(fresh.isRunningSomewhere) capturing=[\(capturing)]"
    }

    func begin() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "timeline"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [self] in
            let now = sample()
            let changed = lock.withLock { () -> Bool in
                defer { last = now }
                return last != now
            }
            if changed { note("device: \(now)") }
        }
        timer.resume()
        self.timer = timer
    }

    func end() { timer?.cancel() }
}

/// A voice-processing session in a separate process, as a real app would hold it.
final class VoiceSessionProcess {
    private let process = Process()
    private let input = Pipe()

    init?() {
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        process.arguments = ["voice-session"]
        process.standardInput = input
        let output = Pipe()
        process.standardOutput = output
        do { try process.run() } catch { return nil }
        // Wait until the child reports that its engine is running.
        _ = output.fileHandleForReading.availableData
    }

    func stop() { try? input.fileHandleForWriting.close() }
}

/// Child side: runs a voice-processing capture until stdin closes.
func voiceSession() {
    guard let engine = startVoiceProcessing() else { exit(1) }
    print("running")
    fflush(stdout)
    _ = FileHandle.standardInput.readDataToEndOfFile()
    engine.stop()
    Thread.sleep(forTimeInterval: 3) // stay alive after the session, like Siri or a browser
    exit(0)
}

/// Opens a voice-processing capture (the path Siri, Safari/WebKit and FaceTime use).
func startVoiceProcessing() -> AVAudioEngine? {
    let engine = AVAudioEngine()
    do {
        try engine.inputNode.setVoiceProcessingEnabled(true)
        let format = engine.inputNode.outputFormat(forBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { _, _ in }
        try engine.start()
        return engine
    } catch {
        print("  could not start voice processing: \(error)")
        return nil
    }
}

/// Measures the default input through a plain (non voice-processing) engine.
func plainCaptureLevel(seconds: Double) async -> (rmsDB: Double, peakDB: Double, peak: Float, samples: Int) {
    let engine = AVAudioEngine()
    let meter = LevelMeter()
    let format = engine.inputNode.outputFormat(forBus: 0)
    engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in meter.consume(buffer) }
    do { try engine.start() } catch { return (-.infinity, -.infinity, 0, 0) }
    try? await Task.sleep(for: .milliseconds(400))
    meter.reset()
    try? await Task.sleep(for: .seconds(seconds))
    engine.stop()
    return meter.read()
}

/// Reproduces the interaction between the app's mute and a voice-processing session.
/// Scenario "stale": mute → voice session starts → unmute → voice session ends.
/// Scenario "inside": voice session starts → mute → unmute → voice session ends.
func voiceTest(_ args: [String]) async {
    let scenario = args.firstIndex(of: "--scenario").flatMap { args[safe: $0 + 1] } ?? "stale"
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
        fail("microphone permission is required for this terminal (run capture-test once to be asked)")
    }
    guard sendControl(.status) != nil else { fail("VC Audio Guard is not running") }
    let inventory = inventoryOrFail()
    guard let device = inventory.devices.first(where: \.isDefaultInput) else { fail("no default input device") }
    print("Voice-processing test (\(scenario)) on \(device.name). No audio is stored.")
    let timeline = ControlTimeline(device: device)
    timeline.begin()
    var voice: VoiceSessionProcess?
    var local: AVAudioEngine?
    func open() { if inProcess { local = startVoiceProcessing() } else { voice = VoiceSessionProcess() } }
    func step(_ label: String, wait: Double) async {
        timeline.note("── \(label)")
        try? await Task.sleep(for: .seconds(wait))
    }
    let inProcess = args.contains("--in-process")
    if scenario == "restart" {
        // Another app restarts its capture while muted (a device-list change makes Discord do this),
        // then again after the unmute.
        timeline.note("app: \(sendControl(.mute) ?? "no reply")"); await step("app muted", wait: 1)
        var kick = VoiceSessionProcess(); await step("device list changed (helper session open)", wait: 2.5)
        kick?.stop(); kick = nil; await step("helper session closed", wait: 2.5)
        timeline.note("app: \(sendControl(.unmute) ?? "no reply")"); await step("app unmuted", wait: 1.5)
        kick = VoiceSessionProcess(); await step("device list changed again", wait: 2.5)
        kick?.stop(); kick = nil
    } else if scenario == "inside" {
        open(); await step("voice session started", wait: 1.5)
        timeline.note("app: \(sendControl(.mute) ?? "no reply")"); await step("app muted", wait: 2)
        timeline.note("app: \(sendControl(.unmute) ?? "no reply")"); await step("app unmuted", wait: 1.5)
    } else {
        timeline.note("app: \(sendControl(.mute) ?? "no reply")"); await step("app muted", wait: 1.5)
        open(); await step("voice session started", wait: 2)
        timeline.note("app: \(sendControl(.unmute) ?? "no reply")"); await step("app unmuted", wait: 1.5)
    }
    voice?.stop()
    voice = nil
    local?.stop()
    local = nil
    await step("voice session ended", wait: 4)
    timeline.end()
    let final = timeline.sample()
    print("  final device state: \(final)")
    print("  app: \(sendControl(.status) ?? "no reply")")
    let level = await plainCaptureLevel(seconds: 1.5)
    print(String(format: "  plain capture after test: rms %.1f dBFS, peak %.1f dBFS (%d samples)", level.rmsDB, level.peakDB, level.samples))
    print(level.peak > 0 ? "  RESULT: microphone delivers signal." : "  RESULT: DIGITAL SILENCE - microphone left blocked.")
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
case "voice-test": await voiceTest(args)
case "voice-session": voiceSession()
case "level":
    let level = await plainCaptureLevel(seconds: 1.5)
    print(String(format: "input level: rms %.1f dBFS, peak %.1f dBFS (%d samples)%@", level.rmsDB, level.peakDB, level.samples,
                 level.peak > 0 ? "" : " - DIGITAL SILENCE"))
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
           vcagctl voice-test [--scenario stale|inside] [--in-process]
           vcagctl level
           vcagctl state-path
    """)
    exit(64)
}
