import CoreAudio
import Darwin
import Foundation
import VCAGCore

// VC Audio Guard watchdog — a LaunchAgent that restores the microphone if the
// app dies while it has devices muted (fail-open). Fully event-driven: it
// sleeps until the state file changes, an owner process exits, or (while a
// device is owed and absent) the device list changes.

let log = EventLog(fileName: "watchdog.log")
let hardware = CoreAudioController()
let store = FileMuteStateStore()
let recovery = RecoveryManager(operations: MuteOperations(hardware: hardware, store: store), log: log)
let queue = DispatchQueue(label: "app.vcag.watchdog")

final class Watchdog: @unchecked Sendable {
    private var ownerSources: [Int32: DispatchSourceProcess] = [:]
    private var directorySource: DispatchSourceFileSystemObject?
    private var deviceListener: ListenerToken?
    private var safetyTimer: DispatchSourceTimer?
    private var pendingEvaluation = false
    private var pollingFallback = false

    func start() {
        log.log(.recovery, "Watchdog started (pid \(getpid()))")
        watchDirectory()
        evaluate(reason: "startup")
    }

    /// Coalesces bursts (an atomic save produces several directory events).
    func scheduleEvaluation(_ reason: String, delay: TimeInterval = 0.15) {
        guard !pendingEvaluation else { return }
        pendingEvaluation = true
        queue.asyncAfter(deadline: .now() + delay) {
            self.pendingEvaluation = false
            self.evaluate(reason: reason)
        }
    }

    func evaluate(reason: String) {
        let pass = recovery.restoreOrphans()
        if !pass.restored.isEmpty {
            log.log(.recovery, "Recovery pass (\(reason)) restored \(pass.restored.count) device(s)")
        }
        // Watch every live owner for exit.
        for pid in pass.liveOwners where ownerSources[pid] == nil {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                log.log(.recovery, "Owner pid \(pid) exited")
                self.ownerSources.removeValue(forKey: pid)?.cancel()
                self.scheduleEvaluation("owner exit", delay: 0.2)
            }
            source.resume()
            ownerSources[pid] = source
            // The process may have exited between the check and the source registration.
            if !RecoveryManager.isOwnerAlive(pid) { scheduleEvaluation("owner raced exit") }
        }
        for (pid, source) in ownerSources where !pass.liveOwners.contains(pid) {
            source.cancel()
            ownerSources[pid] = nil
        }
        // While something is owed but cannot be restored yet, follow device changes.
        if pass.pending.isEmpty {
            if let token = deviceListener {
                hardware.removeListener(token)
                deviceListener = nil
            }
        } else if deviceListener == nil {
            deviceListener = hardware.addListener(.deviceList, on: AudioObjectID(kAudioObjectSystemObject), queue: queue) {
                [weak self] in self?.scheduleEvaluation("device list changed", delay: 0.5)
            }
        }
        // Backstop while any record exists: a cheap re-check every 2 s bounds recovery time
        // even if a file or process event is missed. Idle (no records) means no timer at all.
        let recordsExist = !pass.liveOwners.isEmpty || !pass.pending.isEmpty
        if recordsExist && safetyTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.evaluate(reason: "periodic check") }
            timer.resume()
            safetyTimer = timer
        } else if !recordsExist, let timer = safetyTimer, !pollingFallback {
            timer.cancel()
            safetyTimer = nil
        }
    }

    private func watchDirectory() {
        let directory = store.url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else {
            log.log(.recovery, "Cannot watch \(directory.path); falling back to a 5 s poll")
            pollingFallback = true
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 5, repeating: 5)
            timer.setEventHandler { [weak self] in self?.evaluate(reason: "poll") }
            timer.resume()
            safetyTimer = timer
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete],
                                                               queue: queue)
        source.setEventHandler { [weak self] in self?.scheduleEvaluation("state changed") }
        source.setCancelHandler { close(fd) }
        source.resume()
        directorySource = source
    }
}

let watchdog = Watchdog()
queue.async { watchdog.start() }

signal(SIGTERM, SIG_IGN)
let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
term.setEventHandler {
    // Being stopped is not a reason to leave anything muted whose owner is gone.
    watchdog.evaluate(reason: "shutdown")
    log.log(.recovery, "Watchdog stopping")
    exit(0)
}
term.resume()

dispatchMain()
