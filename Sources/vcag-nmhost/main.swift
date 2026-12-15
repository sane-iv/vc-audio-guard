import Darwin
import Foundation
import VCAGCore

// Native Messaging host for VC Audio Guard. The browser starts one per
// extension connection; it relays frames between the extension (stdio) and
// the app (Unix socket). It identifies the browser from its own parent
// process, never from anything the extension says, and refuses frames that
// try to impersonate the host.

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)

let session = "nm-\(getpid())"
let socketPath = VCAGPaths.bridgeSocket.path
let stdoutLock = NSLock()
let socketLock = NSLock()
nonisolated(unsafe) var socketFD: Int32 = -1

func identifyBrowser() -> BrowserKind {
    var pid = getppid()
    for _ in 0..<4 {
        guard pid > 1 else { break }
        if let path = RecoveryManager.executablePath(of: pid) {
            let kind = BrowserKind.identify(executablePath: path)
            if kind != .unknown { return kind }
        }
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { break }
        pid = pid_t(info.pbi_ppid)
    }
    return .unknown
}

let browser = identifyBrowser()

func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }
}

func readExactly(_ fd: Int32, _ count: Int) -> Data? {
    var data = Data(count: count)
    var offset = 0
    while offset < count {
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
        if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return nil }
    }
    return data
}

func readFrame(_ fd: Int32) -> Data? {
    guard let header = readExactly(fd, 4) else { return nil }
    let length = Int(UInt32(header[0]) | UInt32(header[1]) << 8 | UInt32(header[2]) << 16 | UInt32(header[3]) << 24)
    guard length <= MessageProtocol.maxFrameBytes else { return nil }
    return readExactly(fd, length)
}

func toExtension(_ object: [String: Any]) {
    let frame = MessageProtocol.frame(object: object)
    stdoutLock.withLock { _ = writeAll(STDOUT_FILENO, frame) }
}

func toApp(_ frame: Data) {
    socketLock.withLock {
        guard socketFD >= 0 else { return }
        if !writeAll(socketFD, frame) {
            close(socketFD)
            socketFD = -1
        }
    }
}

/// Keeps a connection to the app, reconnecting every second while it is not running.
func socketLoop() {
    var announcedDisconnected = false
    while true {
        let fd = BrowserBridge.connect(path: socketPath)
        guard fd >= 0 else {
            if !announcedDisconnected {
                toExtension(["v": 1, "type": "APP_STATUS", "connected": false])
                announcedDisconnected = true
            }
            sleep(1)
            continue
        }
        // The hello must be the first frame on the socket, so it is written before the
        // descriptor is published to the stdin relay thread.
        let hello = MessageProtocol.frame(object: ["type": "HOST_HELLO", "browser": browser.rawValue,
                                                   "session": session, "persistent": true])
        guard writeAll(fd, hello) else {
            close(fd)
            sleep(1)
            continue
        }
        socketLock.withLock { socketFD = fd }
        announcedDisconnected = false
        toExtension(["v": 1, "type": "APP_STATUS", "connected": true])
        // App → extension: commands. Forward only COMMAND frames.
        while let frame = readFrame(fd) {
            guard let json = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                  json["type"] as? String == "COMMAND" else { continue }
            stdoutLock.withLock { _ = writeAll(STDOUT_FILENO, MessageProtocol.frame(frame)) }
        }
        socketLock.withLock {
            if socketFD == fd { close(fd); socketFD = -1 }
        }
        toExtension(["v": 1, "type": "APP_STATUS", "connected": false])
        announcedDisconnected = true
        sleep(1)
    }
}

Thread.detachNewThread { socketLoop() }

// Extension → app. Ends when the browser closes the port or exits.
while let frame = readFrame(STDIN_FILENO) {
    guard let json = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
          let type = json["type"] as? String, !type.uppercased().hasPrefix("HOST_") else { continue }
    toApp(MessageProtocol.frame(frame))
}
toApp(MessageProtocol.frame(object: ["type": "HOST_BYE"]))
usleep(50_000)
exit(0)
