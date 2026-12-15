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
        for property in [ObservedProperty.deviceList, .defaultInput] {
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
        return reconcile()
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
                lastRestore[uid] = operations.restore(uid: uid, device: inventory.device(uid: uid)).outcome
            }
            lastMute.removeAll()
        }
        return publish(inventory: discovery.inventory() ?? inventory)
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
        next.state = Self.aggregate(next.devices.filter(\.isTargeted), wantsMute: wantsMute, fight: fightDetected)
        return commit(next)
    }

    private func commit(_ next: MicrophoneStatus) -> MicrophoneStatus {
        status = next
        warnings.removeAll()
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
