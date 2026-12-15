import CoreAudio
import Foundation

/// Owns microphone control for the app: selection, desired state, Core Audio
/// listeners, reconciliation and the published status.
///
/// Runs on its own serial dispatch queue (a custom actor executor) because
/// HAL calls can block; they never run on the main thread or the shared
/// cooperative pool.
///
/// The manager compares the desired state with what the devices report and
/// writes only when they differ. Listener bursts, including echoes of its own
/// writes, are coalesced into one reconciliation.
public actor MicrophoneManager {
    private nonisolated let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let hardware: any AudioHardware
    private let operations: MuteOperations
    private let discovery: DeviceDiscovery

    public private(set) var selection: MicrophoneSelection
    public private(set) var policy: MutePolicy = .switchAndLevel
    public private(set) var wantsMute = false
    public private(set) var status = MicrophoneStatus.initial

    private var lastMute: [String: DeviceMuteOutcome] = [:]
    private var lastRestore: [String: DeviceRestoreOutcome] = [:]
    private var warnings: [String] = []
    private var persistentWarnings: [String] = []
    private var systemListeners: [ListenerToken] = []
    private var deviceListeners: [String: (id: AudioDeviceID, tokens: [ListenerToken])] = [:]
    private var reconcileScheduled = false
    private var started = false
    private var reapplyTimes: [Date] = []
    private var fightDetected = false
    private var subscribers: [UUID: AsyncStream<MicrophoneStatus>.Continuation] = [:]
    private var notices: [String] = []

    // Voice-processing guard. Siri, Safari/WebKit, FaceTime and other voice-processing
    // clients remember the input mute when their capture session starts and write it back
    // when it ends. A session that began while VC Audio Guard held the mute therefore puts
    // the mute back *after* the restore, with no record left to undo it (reproduced with
    // `vcagctl voice-test --in-process`). Their aggregate devices are private to their own
    // process, so the signal VC Audio Guard can see is the process starting and stopping
    // input (`kAudioProcessPropertyIsRunningInput`): measured, the write-back lands in the
    // same 10 ms as the session's process stops input.
    private var inputRunning: [pid_t: Bool]?
    private var sessionPIDs: Set<pid_t> = []
    /// Processes already capturing when the mute began (Discord, Siri's listener). They restart
    /// capture on device changes; counting them as sessions caused false repairs in testing.
    private var holdingBaseline: Set<pid_t>?
    private var sessionEnds: [Date] = []
    private var guarded: [String: [ControlAddress: Double]] = [:]
    private var revertSeen: [String: Date] = [:]
    private var processListeners: [AudioObjectID: ListenerToken] = [:]
    public private(set) var staleRepairs = 0
    /// A revert counts as a session's write-back only when a session process stops input
    /// between `revertLead` before and `revertLag` after it (measured: same 10 ms sample).
    /// Observed through coalesced listener callbacks, so allow one coalescing interval either side.
    public static let revertLead: TimeInterval = 0.25
    public static let revertLag: TimeInterval = 0.25

    /// External re-raises tolerated per window before reporting a conflict instead of fighting.
    public static let reapplyLimit = 5
    public static let reapplyWindow: TimeInterval = 10
    /// Listener bursts are coalesced into one reconciliation after this delay.
    public let coalesceDelay: Duration

    public init(hardware: any AudioHardware = CoreAudioController(),
                store: any MuteStateStoring = FileMuteStateStore(),
                selection: MicrophoneSelection = .defaultInput,
                coalesceDelay: Duration = .milliseconds(100)) {
        self.queue = DispatchSerialQueue(label: "app.vcag.microphone", qos: .userInitiated)
        self.hardware = hardware
        self.operations = MuteOperations(hardware: hardware, store: store)
        self.discovery = DeviceDiscovery(hardware: hardware)
        self.selection = selection
        self.coalesceDelay = coalesceDelay
    }

    // MARK: Public API

    /// Installs listeners and restores anything a previous run left muted.
    /// Recovery is fail-open: leftover records from a previous process are
    /// restored, because a new process starts with automation unmuted.
    @discardableResult
    public func start() -> MicrophoneStatus {
        guard !started else { return status }
        started = true
        let system = AudioObjectID(kAudioObjectSystemObject)
        for property in [ObservedProperty.deviceList, .defaultInput, .processList] {
            if let token = hardware.addListener(property, on: system, queue: queue, handler: { [weak self] in
                Task { await self?.scheduleReconcile() }
            }) {
                systemListeners.append(token)
            } else {
                persistentWarnings.append("Could not observe \(property) changes; status may lag.")
            }
        }
        restoreAllOwned()
        return reconcile()
    }

    public func stop() {
        for token in systemListeners { hardware.removeListener(token) }
        systemListeners.removeAll()
        for entry in deviceListeners.values { entry.tokens.forEach(hardware.removeListener) }
        deviceListeners.removeAll()
        for token in processListeners.values { hardware.removeListener(token) }
        processListeners.removeAll()
        started = false
    }

    @discardableResult
    public func setSelection(_ selection: MicrophoneSelection) -> MicrophoneStatus {
        guard selection != self.selection else { return status }
        self.selection = selection
        return reconcile()
    }

    @discardableResult
    public func setPolicy(_ policy: MutePolicy) -> MicrophoneStatus {
        guard policy != self.policy else { return status }
        self.policy = policy
        return reconcile()
    }

    /// Safety check: re-reads devices and re-applies the wanted state if it drifted.
    @discardableResult
    public func reconcileNow() -> MicrophoneStatus { reconcile(fromListener: true) }

    @discardableResult
    public func mute(origin: ChangeOrigin = .manual) -> MicrophoneStatus {
        wantsMute = true
        resetFightDetection()
        return reconcile()
    }

    @discardableResult
    public func unmute(origin: ChangeOrigin = .manual) -> MicrophoneStatus {
        wantsMute = false
        resetFightDetection()
        let status = reconcile()
        // An explicit request to unmute also opens a mute switch someone else left closed
        // (for example an orphaned mute from another utility). Automatic unmutes never do.
        guard origin == .manual, status.devices.contains(where: { $0.isTargeted && $0.silence != .open }),
              let inventory = discovery.inventory() else { return status }
        let owned = ownedUIDs()
        var opened: [String] = []
        for device in targets(in: inventory, owned: owned) where !owned.contains(device.uid) {
            if !operations.openUnowned(device).isEmpty { opened.append(device.name) }
        }
        if !opened.isEmpty {
            notices.append("Opened a mute switch VC Audio Guard had not set on \(opened.joined(separator: ", ")), because you asked to unmute.")
        }
        return publish(inventory: discovery.inventory() ?? inventory)
    }

    /// Restores every owned device: on quit, and on launch for leftovers.
    @discardableResult
    public func restoreAllOwned() -> MicrophoneStatus {
        let inventory = discovery.inventory()
        let owned: [String]
        do { owned = Array(try operations.store.load().keys) } catch {
            warnings.append("Saved mute state is unreadable; check your microphone level manually. \(error)")
            return publish(inventory: inventory)
        }
        for uid in owned {
            lastRestore[uid] = operations.restore(uid: uid, device: inventory?.device(uid: uid)).outcome
        }
        return publish(inventory: inventory)
    }

    /// The current state, re-read from the devices without writing anything.
    public func refresh() -> MicrophoneStatus { publish(inventory: discovery.inventory()) }

    public func statusUpdates() -> AsyncStream<MicrophoneStatus> {
        let (stream, continuation) = AsyncStream<MicrophoneStatus>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        subscribers[id] = continuation
        continuation.yield(status)
        continuation.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        return stream
    }

    public func inventory() -> DeviceDiscovery.Inventory? { discovery.inventory() }

    // MARK: Reconciliation

    private func unsubscribe(_ id: UUID) { subscribers[id] = nil }

    private func scheduleReconcile() {
        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        let delay = coalesceDelay
        Task {
            try? await Task.sleep(for: delay)
            self.runScheduledReconcile()
        }
    }

    private func runScheduledReconcile() {
        reconcileScheduled = false
        _ = reconcile(fromListener: true)
    }

    private func targets(in inventory: DeviceDiscovery.Inventory, owned: Set<String>) -> [AudioDevice] {
        inventory.devices.filter { isTargeted($0, owned: owned) }
    }

    private func isTargeted(_ device: AudioDevice, owned: Set<String>) -> Bool {
        switch selection {
        case .defaultInput:
            // Devices already muted stay held while the mute is wanted, even if the
            // default moved: an app may still be recording from them.
            return device.isDefaultInput || (wantsMute && owned.contains(device.uid))
        case .allDevices:
            return true
        case .specific(let uids):
            return uids.contains(device.uid) || (wantsMute && owned.contains(device.uid))
        }
    }

    @discardableResult
    private func reconcile(fromListener: Bool = false) -> MicrophoneStatus {
        guard let inventory = discovery.inventory() else {
            return publish(inventory: nil)
        }
        syncDeviceListeners(inventory)
        let owned = ownedUIDs()
        trackVoiceSessions(owned: owned)

        if wantsMute {
            // Only devices with a writable control still open need a write.
            let needsWrite = targets(in: inventory, owned: owned).filter { device in
                !device.pendingControls(policy: policy).isEmpty
                    && (owned.contains(device.uid) || device.silence(policy: policy) != .closed)
            }
            if fromListener && !needsWrite.isEmpty && !allowReapply() {
                return publish(inventory: inventory)
            }
            for device in targets(in: inventory, owned: owned) {
                if needsWrite.contains(device) || lastMute[device.uid] == nil {
                    lastMute[device.uid] = operations.mute(device, policy: policy).outcome
                } else if device.silence(policy: policy) == .closed, lastMute[device.uid] != .alreadyMuted {
                    lastMute[device.uid] = owned.contains(device.uid) ? .muted : .alreadyMuted
                }
            }
        } else {
            // Restore everything owned that is present; absent devices wait for reconnect.
            for uid in owned {
                let result = operations.restore(uid: uid, device: inventory.device(uid: uid))
                lastRestore[uid] = result.outcome
                if !sessionPIDs.isEmpty && !result.restored.isEmpty {
                    guarded[uid, default: [:]].merge(result.restored) { _, new in new }
                }
            }
            lastMute.removeAll()
            repairVoiceSessionReverts(inventory: discovery.inventory() ?? inventory)
        }
        return publish(inventory: discovery.inventory() ?? inventory)
    }

    // MARK: Voice-processing guard

    private func trackVoiceSessions(owned: Set<String>, now: Date = Date()) {
        guard let states = hardware.processInputStates() else { return }
        syncProcessListeners(states)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var current: [pid_t: Bool] = [:]
        for state in states where state.pid != ownPID { current[state.pid] = (current[state.pid] ?? false) || state.runningInput }
        let holding = wantsMute || !owned.isEmpty
        if holding, let previous = inputRunning {
            let baseline = holdingBaseline ?? Set(previous.filter(\.value).keys)
            holdingBaseline = baseline
            // A process that starts input while the mute is held snapshots the muted switch.
            for (pid, running) in current where running && previous[pid] != true && !baseline.contains(pid) {
                sessionPIDs.insert(pid)
            }
        } else if !holding {
            holdingBaseline = nil
        }
        inputRunning = current
        let ended = sessionPIDs.filter { current[$0] != true }
        if !ended.isEmpty {
            sessionPIDs.subtract(ended)
            sessionEnds.append(now)
        }
        sessionEnds.removeAll { now.timeIntervalSince($0) > 10 }
        // Nothing can write back once every session that saw the mute has ended.
        if sessionPIDs.isEmpty && sessionEnds.isEmpty && revertSeen.isEmpty { guarded.removeAll() }
    }

    private func syncProcessListeners(_ states: [ProcessInputState]) {
        let objects = Set(states.map(\.object))
        for (object, token) in processListeners where !objects.contains(object) {
            hardware.removeListener(token)
            processListeners[object] = nil
        }
        for object in objects where processListeners[object] == nil {
            if let token = hardware.addListener(.processRunningInput, on: object, queue: queue, handler: { [weak self] in
                Task { await self?.scheduleReconcile() }
            }) {
                processListeners[object] = token
            }
        }
    }

    private func repairVoiceSessionReverts(inventory: DeviceDiscovery.Inventory, now: Date = Date()) {
        let owned = ownedUIDs()
        for (uid, controls) in guarded {
            guard !owned.contains(uid), let device = inventory.device(uid: uid) else { continue }
            let reverted = controls.filter { address, original in
                guard let value = device.control(address)?.value else { return false }
                return MuteOperations.matches(value, address.kind.muteTarget, kind: address.kind)
                    && !MuteOperations.matches(original, address.kind.muteTarget, kind: address.kind)
            }
            guard !reverted.isEmpty else {
                revertSeen[uid] = nil
                continue
            }
            let seen = revertSeen[uid] ?? now
            revertSeen[uid] = seen
            let correlated = sessionEnds.contains { end in
                end.timeIntervalSince(seen) >= -Self.revertLead && end.timeIntervalSince(seen) <= Self.revertLag
            }
            if correlated {
                // Gains first, switch last, as in a normal restore.
                let order = reverted.sorted { ($0.key.kind == .muteSwitch ? 1 : 0, $0.key) < ($1.key.kind == .muteSwitch ? 1 : 0, $1.key) }
                var failed: [ControlAddress] = []
                for (address, original) in order {
                    let status = hardware.write(original, to: address, on: device.id)
                    let back = hardware.read(address, on: device.id)
                    if status != noErr || !(back.map { MuteOperations.matches($0, original, kind: address.kind) } ?? false) {
                        failed.append(address)
                    }
                }
                revertSeen[uid] = nil
                staleRepairs += 1
                if failed.isEmpty {
                    notices.append("Another app's voice session put back an old mute on \(device.name); VC Audio Guard restored it.")
                } else {
                    warnings.append("\(device.name) was re-muted by another app's voice session and could not be restored (\(failed.map(\.description).joined(separator: ", "))).")
                }
            } else if now.timeIntervalSince(seen) > Self.revertLag {
                // Not a session write-back: someone muted the device on purpose. Respect it.
                guarded[uid] = nil
                revertSeen[uid] = nil
            } else {
                // Wait for a session device to disappear, then decide.
                let delay = Self.revertLag + 0.05
                Task {
                    try? await Task.sleep(for: .seconds(delay))
                    self.reconcile(fromListener: true)
                }
            }
        }
    }

    private func allowReapply() -> Bool {
        let now = Date()
        reapplyTimes = reapplyTimes.filter { now.timeIntervalSince($0) < Self.reapplyWindow }
        guard reapplyTimes.count < Self.reapplyLimit else {
            fightDetected = true
            return false
        }
        reapplyTimes.append(now)
        return true
    }

    private func resetFightDetection() {
        reapplyTimes.removeAll()
        fightDetected = false
    }

    private func ownedUIDs() -> Set<String> {
        Set((try? operations.store.load().keys).map(Array.init) ?? [])
    }

    // MARK: Listeners

    private func syncDeviceListeners(_ inventory: DeviceDiscovery.Inventory) {
        let present = Dictionary(uniqueKeysWithValues: inventory.devices.map { ($0.uid, $0) })
        for (uid, entry) in deviceListeners where present[uid]?.id != entry.id {
            entry.tokens.forEach(hardware.removeListener)
            deviceListeners[uid] = nil
        }
        for device in inventory.devices where deviceListeners[device.uid] == nil {
            let properties = [ObservedProperty.deviceAlive] + device.controls.map { .control($0.address) }
            let tokens = properties.compactMap { property in
                hardware.addListener(property, on: device.id, queue: queue, handler: { [weak self] in
                    Task { await self?.scheduleReconcile() }
                })
            }
            deviceListeners[device.uid] = (device.id, tokens)
        }
    }

    // MARK: Status

    @discardableResult
    private func publish(inventory: DeviceDiscovery.Inventory?) -> MicrophoneStatus {
        let owned = ownedUIDs()
        var next = MicrophoneStatus(state: .unavailable, wantsMute: wantsMute, selection: selection, devices: [],
                                    defaultInputName: nil, pendingReconnectUIDs: [], warnings: persistentWarnings + warnings,
                                    updatedAt: Date())
        guard let inventory else {
            next.state = .error("Core Audio did not return the device list")
            return commit(next)
        }
        next.defaultInputName = inventory.devices.first(where: \.isDefaultInput)?.name
        next.devices = inventory.devices.map { device in
            DeviceStatus(uid: device.uid, name: device.name, transport: device.transport,
                         isDefaultInput: device.isDefaultInput, isTargeted: isTargeted(device, owned: owned),
                         capability: device.capability, silence: device.silence(policy: policy), isOwned: owned.contains(device.uid),
                         lastMute: lastMute[device.uid], lastRestore: lastRestore[device.uid])
        }
        let presentUIDs = Set(inventory.devices.map(\.uid))
        next.pendingReconnectUIDs = owned.subtracting(presentUIDs).sorted()
        if fightDetected {
            next.warnings.append("Another app keeps raising the input level; VC Audio Guard stopped re-muting to avoid a loop.")
        }
        if !inventory.unresolved.isEmpty {
            next.warnings.append("\(inventory.unresolved.count) input device(s) could not be identified and are not controlled.")
        }
        next.notices = notices
        next.state = Self.aggregate(next.devices.filter(\.isTargeted), wantsMute: wantsMute, fight: fightDetected)
        return commit(next)
    }

    private func commit(_ next: MicrophoneStatus) -> MicrophoneStatus {
        status = next
        warnings.removeAll()
        notices.removeAll()
        for continuation in subscribers.values { continuation.yield(next) }
        return next
    }

    /// Derives the single state the UI shows from the targeted devices.
    static func aggregate(_ targets: [DeviceStatus], wantsMute: Bool, fight: Bool) -> MicrophoneState {
        guard !targets.isEmpty else { return .unavailable }
        let names = { (devices: [DeviceStatus]) in devices.map(\.name).joined(separator: ", ") }
        let silent = targets.filter { $0.silence == .closed }
        let switchOnly = targets.filter { $0.silence == .switchOnly }
        let levelOnly = targets.filter { $0.silence == .levelOnly }
        let open = targets.filter { $0.silence == .open }

        if wantsMute {
            if silent.count == targets.count { return .muted }
            let unsupported = open.filter { $0.capability == .unsupported }
            if unsupported.count == targets.count {
                return .unsupported("\(names(unsupported)) has no input control VC Audio Guard can change")
            }
            let failed = open.compactMap { status -> String? in
                if case .failed(let why) = status.lastMute { return "\(status.name): \(why)" }
                return nil
            }
            if silent.isEmpty && switchOnly.isEmpty && levelOnly.isEmpty && !failed.isEmpty && !fight {
                return .error(failed.joined(separator: "; "))
            }
            var reasons: [String] = []
            if !switchOnly.isEmpty { reasons.append("\(names(switchOnly)): input level still open") }
            if !levelOnly.isEmpty { reasons.append("\(names(levelOnly)): no mute switch, level 0 may not fully silence") }
            if !unsupported.isEmpty { reasons.append("\(names(unsupported)): no controllable input") }
            let stillOpen = open.filter { $0.capability != .unsupported }
            if !stillOpen.isEmpty { reasons.append("\(names(stillOpen)): still open") }
            return .partiallyMuted(reasons.joined(separator: "; "))
        }

        let unrestored = targets.filter {
            if case .partial = $0.lastRestore { return true }
            if case .failed = $0.lastRestore { return true }
            return false
        }
        if !unrestored.isEmpty { return .partiallyMuted("Could not fully restore \(names(unrestored))") }
        if open.count == targets.count { return .active }
        if silent.count == targets.count { return .muted }
        return .partiallyMuted("\(names(silent + switchOnly + levelOnly)) muted outside VC Audio Guard")
    }
}
