// apple-passwords launches headless Google Chrome with our unpacked extension under Apple's extension ID
// and bridges Radian directly to the extension's service worker over anonymous stdio + Chrome's
// --remote-debugging-pipe. No listening socket, token file, or second native-messaging host is used.

import AppKit
import CryptoKit
import Darwin
import MachO
import Security

let appleExtensionID = "pejdijmoenmkgeppbflobdenhhabjlaj"
let appleOrigin = "chrome-extension://\(appleExtensionID)/"
let chromeBundleID = "com.google.Chrome"
let maxFrameBytes = 1024 * 1024
let maxEventBytes = 64 * 1024
let bridgePushBinding = "__rtBridgePush"
let chromeRequirement =
    "identifier \"com.google.Chrome\" and anchor apple generic and " +
    "certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and " +
    "certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and " +
    "certificate leaf[subject.OU] = EQHXZ8M8AV"

let stdoutLock = NSLock()

func embedded(_ section: String) -> Data {
    var size: UInt = 0
    guard let start = getsectiondata(#dsohandle.assumingMemoryBound(to: mach_header_64.self), "__TEXT", section, &size) else { return Data() }
    return Data(bytes: start, count: Int(size))
}

func writeExact(fd: Int32, data: Data) -> Bool {
    var offset = 0
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        while offset < data.count {
            let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

func emitRawLine(_ data: Data) {
    guard data.count <= maxFrameBytes else { return }
    var line = data
    line.append(0x0A)
    stdoutLock.lock()
    _ = writeExact(fd: STDOUT_FILENO, data: line)
    stdoutLock.unlock()
}

func emitLine(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    emitRawLine(data)
}

func escapeJSLineSeparators(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{2028}", with: "\\u2028")
        .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
}

// MARK: Process & Filesystem Safety

func standAlone() {
    guard !CommandLine.arguments.contains("--alone"), let path = Bundle.main.executablePath,
          let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return }
    let disclaim = unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32).self)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC))
    guard disclaim(&attributes, 1) == 0 else { return }
    var args: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("--alone")] + CommandLine.arguments.dropFirst().map { strdup($0) } + [nil]
    posix_spawn(nil, path, nil, &attributes, &args, environ)
}

func isValidChromeApp(_ appURL: URL) -> Bool {
    var staticCode: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
          let staticCode,
          SecRequirementCreateWithString(chromeRequirement as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    return SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess
}

struct ProcessIdentity: Equatable {
    let uid: uid_t
    let startSec: UInt64
    let startUsec: UInt64
    let path: String
}

func processIdentity(pid: Int32) -> ProcessIdentity? {
    var info = proc_bsdinfo()
    let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else { return nil }
    var pathBuf = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) > 0 else { return nil }
    return ProcessIdentity(
        uid: info.pbi_uid,
        startSec: info.pbi_start_tvsec,
        startUsec: info.pbi_start_tvusec,
        path: String(cString: pathBuf)
    )
}

func processArguments(pid: Int32) -> [String]? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= 4 else { return nil }
    var buf = Data(count: size)
    let ok = buf.withUnsafeMutableBytes { raw -> Bool in
        sysctl(&mib, 3, raw.baseAddress, &size, nil, 0) == 0
    }
    guard ok, size >= 4 else { return nil }
    let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    guard argc > 0, argc < 4096 else { return nil }
    let payload = buf.subdata(in: 4..<size)
    var index = 0
    while index < payload.count && payload[index] != 0 { index += 1 }
    while index < payload.count && payload[index] == 0 { index += 1 }
    var args: [String] = []
    args.reserveCapacity(argc)
    while args.count < argc && index < payload.count {
        let start = index
        while index < payload.count && payload[index] != 0 { index += 1 }
        args.append(String(decoding: payload[start..<index], as: UTF8.self))
        index += 1
    }
    return args.count == argc ? args : nil
}

func stopStaleChrome(pidFile: String, userDataDir: String, chromeExe: String) {
    let fd = open(pidFile, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), (st.st_mode & 0o077) == 0,
          st.st_size > 0, st.st_size <= 64 else { return }
    var raw = [UInt8](repeating: 0, count: Int(st.st_size))
    let count = Darwin.read(fd, &raw, raw.count)
    guard count > 0 else { return }
    let text = String(decoding: raw.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let pid = Int32(text), pid > 0 else { return }
    let expectedExe = URL(fileURLWithPath: chromeExe).standardizedFileURL.path
    guard let initial = processIdentity(pid: pid),
          initial.uid == getuid(),
          URL(fileURLWithPath: initial.path).standardizedFileURL.path == expectedExe,
          let args = processArguments(pid: pid),
          args.contains("--user-data-dir=\(userDataDir)") else { return }
    guard let current = processIdentity(pid: pid), current == initial else { return }
    kill(pid, SIGTERM)
    for _ in 0..<20 {
        if kill(pid, 0) != 0 && errno == ESRCH { break }
        usleep(50_000)
    }
}

func ensurePrivateDir(_ path: String) throws {
    var st = stat()
    if lstat(path, &st) == 0 {
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM), userInfo: [NSLocalizedDescriptionKey: "Invalid permissions on \(path)"])
        }
        guard chmod(path, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return
    }
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(), chmod(path, 0o700) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM), userInfo: [NSLocalizedDescriptionKey: "Invalid permissions on \(path)"])
    }
}

func atomicPrivateWrite(_ data: Data, to path: String) throws {
    let dir = (path as NSString).deletingLastPathComponent
    let tmp = (dir as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).tmp.\(UUID().uuidString)")
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    var kept = false
    defer {
        close(fd)
        if !kept { unlink(tmp) }
    }
    guard writeExact(fd: fd, data: data), fsync(fd) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard rename(tmp, path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    kept = true
}

func sanitizedEnvironment() -> [String: String] {
    let allowed = [
        "HOME", "PATH", "TMPDIR", "USER", "LOGNAME",
        "LANG", "LC_ALL", "XPC_FLAGS", "XPC_SERVICE_NAME", "__CF_USER_TEXT_ENCODING",
    ]
    let current = ProcessInfo.processInfo.environment
    var out: [String: String] = [:]
    for key in allowed {
        if let value = current[key] { out[key] = value }
    }
    return out
}

// MARK: Chrome Launch & Anonymous CDP Pipe

func launchChrome(executable: String, profileDir: String) throws -> (pid: pid_t, writePipe: Int32, readPipe: Int32) {
    var p2c: [Int32] = [0, 0]
    var c2p: [Int32] = [0, 0]
    guard pipe(&p2c) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    guard pipe(&c2p) == 0 else {
        close(p2c[0]); close(p2c[1])
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    // Ensure child ends are >= 10 before dup2(src, 3/4) so src != dst and FD_CLOEXEC clears cleanly.
    let childRead = fcntl(p2c[0], F_DUPFD_CLOEXEC, 10)
    let childWrite = fcntl(c2p[1], F_DUPFD_CLOEXEC, 10)
    close(p2c[0])
    close(c2p[1])
    _ = fcntl(p2c[1], F_SETFD, FD_CLOEXEC)
    _ = fcntl(c2p[0], F_SETFD, FD_CLOEXEC)
    guard childRead >= 0, childWrite >= 0 else {
        close(p2c[1]); close(c2p[0])
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    var fa: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&fa)
    posix_spawn_file_actions_addopen(&fa, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_adddup2(&fa, childRead, 3)
    posix_spawn_file_actions_adddup2(&fa, childWrite, 4)

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    // This ignores some signals, which Chrome would inherit.
    var signals = sigset_t()
    sigemptyset(&signals)
    for number in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&signals, number) }
    posix_spawnattr_setsigdefault(&attr, &signals)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))

    let argvStrings = [
        executable,
        "--user-data-dir=\(profileDir)",
        "--headless=new",
        "--no-first-run",
        "--no-default-browser-check",
        "--disable-default-apps",
        "--disable-sync",
        "--disable-background-timer-throttling",
        "--disable-backgrounding-occluded-windows",
        "--disable-renderer-backgrounding",
        "--remote-debugging-pipe",
    ]
    var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
    var envp: [UnsafeMutablePointer<CChar>?] = sanitizedEnvironment().map { strdup("\($0.key)=\($0.value)") } + [nil]

    var pid: pid_t = 0
    let rc = posix_spawn(&pid, executable, &fa, &attr, &argv, &envp)
    for ptr in argv { free(ptr) }
    for ptr in envp { free(ptr) }
    posix_spawn_file_actions_destroy(&fa)
    posix_spawnattr_destroy(&attr)
    close(childRead)
    close(childWrite)

    guard rc == 0 else {
        close(p2c[1]); close(c2p[0])
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc))
    }
    return (pid, p2c[1], c2p[0])
}

final class CDPPipe {
    private let writePipe: Int32
    private let readPipe: Int32
    private let lock = NSLock()
    private let writeLock = NSLock()
    private var nextID = 1
    private var waiters: [Int: ([String: Any]?) -> Void] = [:]
    private var closed = false
    private let workerReadySem = DispatchSemaphore(value: 0)
    private var workerSessionID: String?
    private var workerTargetID: String?
    private var attaching = false
    private var startupSignaled = false

    init(writePipe: Int32, readPipe: Int32) {
        self.writePipe = writePipe
        self.readPipe = readPipe
    }

    func start() {
        Thread.detachNewThread { self.readLoop() }
    }

    func closePipes() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        let pending = waiters
        waiters.removeAll()
        workerSessionID = nil
        workerTargetID = nil
        let needSignal = !startupSignaled
        startupSignaled = true
        lock.unlock()

        writeLock.lock()
        close(writePipe)
        close(readPipe)
        writeLock.unlock()

        for cb in pending.values { cb(nil) }
        if needSignal { workerReadySem.signal() }
    }

    func currentSessionID() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return workerSessionID
    }

    func send(method: String, params: [String: Any] = [:], sessionId: String? = nil, completion: @escaping ([String: Any]?) -> Void) {
        lock.lock()
        if closed {
            lock.unlock()
            completion(nil)
            return
        }
        let id = nextID
        nextID += 1
        waiters[id] = completion
        lock.unlock()

        var payload: [String: Any] = ["id": id, "method": method, "params": params]
        if let sessionId { payload["sessionId"] = sessionId }
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
            completion(nil)
            return
        }
        data.append(0)

        writeLock.lock()
        let ok = writeExact(fd: writePipe, data: data)
        writeLock.unlock()
        if !ok {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
            completion(nil)
        }
    }

    func sendSync(method: String, params: [String: Any] = [:], sessionId: String? = nil, timeout: TimeInterval = 10) -> [String: Any]? {
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        var assignedID: Int?
        sendWithID(method: method, params: params, sessionId: sessionId, onID: { assignedID = $0 }) { msg in
            result = msg
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            if let assignedID {
                lock.lock()
                waiters.removeValue(forKey: assignedID)
                lock.unlock()
            }
            return nil
        }
        return result
    }

    private func sendWithID(method: String, params: [String: Any], sessionId: String?, onID: (Int) -> Void, completion: @escaping ([String: Any]?) -> Void) {
        lock.lock()
        if closed {
            lock.unlock()
            completion(nil)
            return
        }
        let id = nextID
        nextID += 1
        waiters[id] = completion
        lock.unlock()
        onID(id)

        var payload: [String: Any] = ["id": id, "method": method, "params": params]
        if let sessionId { payload["sessionId"] = sessionId }
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
            completion(nil)
            return
        }
        data.append(0)

        writeLock.lock()
        let ok = writeExact(fd: writePipe, data: data)
        writeLock.unlock()
        if !ok {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
            completion(nil)
        }
    }

    private func readLoop() {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(readPipe, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            while let nul = buffer.firstIndex(of: 0) {
                let frame = buffer.subdata(in: 0..<nul)
                buffer.removeSubrange(0...nul)
                if frame.count > maxFrameBytes {
                    closePipes()
                    return
                }
                if frame.isEmpty { continue }
                guard let msg = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else { continue }
                handle(msg)
            }
            if buffer.count > maxFrameBytes {
                closePipes()
                return
            }
        }
        closePipes()
    }

    private func handle(_ msg: [String: Any]) {
        if let id = msg["id"] as? Int {
            lock.lock()
            let cb = waiters.removeValue(forKey: id)
            lock.unlock()
            cb?(msg)
            return
        }
        guard let method = msg["method"] as? String else { return }
        let params = msg["params"] as? [String: Any] ?? [:]

        if method == "Runtime.bindingCalled",
           let name = params["name"] as? String, name == bridgePushBinding,
           let sessionId = msg["sessionId"] as? String,
           let payloadStr = params["payload"] as? String,
           payloadStr.utf8.count <= maxEventBytes,
           sessionId == currentSessionID(),
           let data = payloadStr.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let event = obj["event"] as? String,
           event == "state" || event == "oneTimeCodeAvailable" {
            emitRawLine(data)
            return
        }

        if method == "Target.targetCreated",
           let targetInfo = params["targetInfo"] as? [String: Any],
           let type = targetInfo["type"] as? String, type == "service_worker",
           let url = targetInfo["url"] as? String, url.hasPrefix(appleOrigin),
           let targetId = targetInfo["targetId"] as? String {
            DispatchQueue.global(qos: .userInitiated).async {
                _ = self.attachWorker(targetId: targetId)
            }
            return
        }

        if method == "Target.detachedFromTarget",
           let detachedSession = params["sessionId"] as? String {
            lock.lock()
            if workerSessionID == detachedSession {
                workerSessionID = nil
                workerTargetID = nil
            }
            lock.unlock()
            return
        }
    }

    func attachWorker(targetId: String) -> Bool {
        lock.lock()
        if closed || attaching {
            lock.unlock()
            return false
        }
        if workerTargetID == targetId && workerSessionID != nil {
            lock.unlock()
            return true
        }
        attaching = true
        lock.unlock()

        defer {
            lock.lock()
            attaching = false
            lock.unlock()
        }

        guard let reply = sendSync(method: "Target.attachToTarget", params: ["targetId": targetId, "flatten": true], timeout: 5),
              let result = reply["result"] as? [String: Any],
              let sessionId = result["sessionId"] as? String else { return false }

        // Headless Chrome's own extension worker — never a Radian webpage.
        guard sendSync(method: "Runtime.enable", sessionId: sessionId, timeout: 5)?["error"] == nil,
              sendSync(method: "Runtime.addBinding", params: ["name": bridgePushBinding], sessionId: sessionId, timeout: 5)?["error"] == nil else {
            return false
        }

        var ready = false
        for _ in 0..<50 {
            if let eval = sendSync(
                method: "Runtime.evaluate",
                params: ["expression": "typeof globalThis.__rtBridgeHandle === 'function'", "returnByValue": true],
                sessionId: sessionId,
                timeout: 2
            ),
               let res = eval["result"] as? [String: Any],
               let remote = res["result"] as? [String: Any],
               (remote["value"] as? Bool) == true {
                ready = true
                break
            }
            usleep(100_000)
        }
        guard ready else { return false }

        lock.lock()
        workerTargetID = targetId
        workerSessionID = sessionId
        let needSignal = !startupSignaled
        startupSignaled = true
        lock.unlock()
        if needSignal { workerReadySem.signal() }
        return true
    }

    func discoverAndAttachWorker(timeout: TimeInterval = 12) -> Bool {
        _ = sendSync(method: "Target.setDiscoverTargets", params: ["discover": true], timeout: 5)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if currentSessionID() != nil { return true }
            if let reply = sendSync(method: "Target.getTargets", timeout: 3),
               let result = reply["result"] as? [String: Any],
               let infos = result["targetInfos"] as? [[String: Any]] {
                for info in infos {
                    if (info["type"] as? String) == "service_worker",
                       let url = info["url"] as? String, url.hasPrefix(appleOrigin),
                       let targetId = info["targetId"] as? String,
                       attachWorker(targetId: targetId) {
                        return true
                    }
                }
            }
            if workerReadySem.wait(timeout: .now() + 0.15) == .success {
                return currentSessionID() != nil
            }
        }
        return currentSessionID() != nil
    }

    func invokeBridge(_ requestLine: Data, requestID: Any?, timeout: TimeInterval = 75) {
        let replyError = { (message: String) in
            guard let requestID else { return }
            emitLine(["id": requestID, "ok": false, "error": message])
        }
        guard let sessionId = currentSessionID() ?? (discoverAndAttachWorker(timeout: 3) ? currentSessionID() : nil) else {
            return replyError("Passwords bridge worker isn’t ready.")
        }
        guard let rawText = String(data: requestLine, encoding: .utf8) else {
            return replyError("Invalid request encoding.")
        }
        let expr = "globalThis.__rtBridgeHandle(\(escapeJSLineSeparators(rawText)))"
        send(
            method: "Runtime.evaluate",
            params: ["expression": expr, "awaitPromise": true, "returnByValue": true],
            sessionId: sessionId
        ) { reply in
            guard let reply else { return replyError("Chrome bridge disconnected.") }
            if reply["error"] != nil { return replyError("Chrome bridge error.") }
            guard let result = reply["result"] as? [String: Any],
                  result["exceptionDetails"] == nil,
                  let remote = result["result"] as? [String: Any],
                  let jsonText = remote["value"] as? String,
                  let data = jsonText.data(using: .utf8),
                  data.count <= maxFrameBytes,
                  (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) != nil else {
                return replyError("Invalid bridge response.")
            }
            emitRawLine(data)
        }
    }
}

// MARK: Bridge Supervisor

func runSupervisor(stateDir: String) -> Never {
    standAlone()
    signal(SIGPIPE, SIG_IGN)

    guard stateDir.hasPrefix("/"), !stateDir.contains("\0") else {
        emitLine(["error": "Invalid Passwords state directory."])
        exit(1)
    }

    guard let chromeApp = NSWorkspace.shared.urlForApplication(withBundleIdentifier: chromeBundleID) else {
        emitLine(["missing": "chrome"])
        exit(1)
    }
    let chromeExe = chromeApp.appendingPathComponent("Contents/MacOS/Google Chrome").path
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: chromeExe) else {
        emitLine(["missing": "chrome"])
        exit(1)
    }
    guard isValidChromeApp(chromeApp) else {
        emitLine(["error": "Google Chrome failed code signature verification."])
        exit(1)
    }

    let extDir = (stateDir as NSString).appendingPathComponent("extension")
    let profileDir = (stateDir as NSString).appendingPathComponent("chrome")
    let pidFile = (stateDir as NSString).appendingPathComponent("chrome.pid")
    let hashFile = (stateDir as NSString).appendingPathComponent(".extension-hash")

    let manifestData = embedded("__manifest_json")
    let backgroundData = embedded("__background_js")
    let appleData = embedded("__apple_js")
    var hasher = SHA256()
    hasher.update(data: manifestData)
    hasher.update(data: backgroundData)
    hasher.update(data: appleData)
    let bundleHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()

    do {
        try ensurePrivateDir(stateDir)
        try ensurePrivateDir(extDir)
        // Wipe Chrome's cached Service Worker profile whenever the embedded extension bytes change
        // so Chrome never runs a stale background.js lacking __rtBridgeHandle.
        let existingHash = (try? String(contentsOfFile: hashFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if existingHash != bundleHash {
            try? fm.removeItem(atPath: profileDir)
        }
        try ensurePrivateDir(profileDir)
        // Remove legacy socket/token/native-host artifacts from earlier builds.
        try? fm.removeItem(atPath: (stateDir as NSString).appendingPathComponent("bridge.sock"))
        try? fm.removeItem(atPath: (stateDir as NSString).appendingPathComponent("bridge.token"))
        try? fm.removeItem(atPath: (profileDir as NSString).appendingPathComponent("NativeMessagingHosts/com.radiantweaks.passwords.json"))
        try atomicPrivateWrite(manifestData, to: (extDir as NSString).appendingPathComponent("manifest.json"))
        try atomicPrivateWrite(backgroundData, to: (extDir as NSString).appendingPathComponent("background.js"))
        try atomicPrivateWrite(appleData, to: (extDir as NSString).appendingPathComponent("apple.js"))
        try atomicPrivateWrite(Data((bundleHash + "\n").utf8), to: hashFile)
    } catch {
        emitLine(["error": "Couldn’t prepare Passwords bridge files: \(error.localizedDescription)"])
        exit(1)
    }

    // Chrome can take seconds to notice that this is gone, so this never exits without stopping it, not even while it starts.
    // The lock is held until it has started or stopped.
    let shutdownLock = NSLock()
    var shuttingDown = false
    var running: (pid: pid_t, cdp: CDPPipe)?

    func stopChrome() {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        if shuttingDown { return }
        shuttingDown = true
        guard let (pid, cdp) = running else { return }
        cdp.closePipes()
        kill(pid, SIGTERM)
        for _ in 0..<20 {
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) == pid { break }
            if kill(pid, 0) != 0 && errno == ESRCH { break }
            usleep(50_000)
        }
        kill(pid, SIGKILL)
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
        try? fm.removeItem(atPath: pidFile)
    }

    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)
    let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    termSource.setEventHandler { stopChrome(); exit(0) }
    termSource.resume()
    let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    intSource.setEventHandler { stopChrome(); exit(0) }
    intSource.resume()

    stopStaleChrome(pidFile: pidFile, userDataDir: profileDir, chromeExe: chromeExe)

    shutdownLock.lock()
    if shuttingDown { exit(0) }
    let chrome: (pid: pid_t, writePipe: Int32, readPipe: Int32)
    do {
        chrome = try launchChrome(executable: chromeExe, profileDir: profileDir)
    } catch {
        emitLine(["error": "Couldn’t start Google Chrome: \(error.localizedDescription)"])
        exit(1)
    }
    try? atomicPrivateWrite(Data("\(chrome.pid)\n".utf8), to: pidFile)

    let cdp = CDPPipe(writePipe: chrome.writePipe, readPipe: chrome.readPipe)
    cdp.start()
    running = (chrome.pid, cdp)
    shutdownLock.unlock()

    let loadReply = cdp.sendSync(method: "Extensions.loadUnpacked", params: ["path": extDir], timeout: 10)
    guard let loadResult = loadReply?["result"] as? [String: Any],
          loadResult["id"] as? String == appleExtensionID else {
        stopChrome()
        let errorObj = loadReply?["error"] as? [String: Any]
        let message = (errorObj?["message"] as? String) ?? "Chrome didn’t assign Apple’s extension ID."
        emitLine(["error": message])
        exit(1)
    }

    guard cdp.discoverAndAttachWorker(timeout: 12) else {
        stopChrome()
        emitLine(["error": "Passwords bridge worker failed to start."])
        exit(1)
    }

    emitLine(["ready": true])

    // Watch Chrome exit.
    Thread.detachNewThread {
        var status: Int32 = 0
        while waitpid(chrome.pid, &status, 0) < 0 && errno == EINTR {}
        shutdownLock.lock()
        let expected = shuttingDown
        shutdownLock.unlock()
        if expected { return }
        try? fm.removeItem(atPath: pidFile)
        emitLine(["error": "Google Chrome closed."])
        exit(1)
    }

    // Read newline-delimited JSON requests from Radian's anonymous stdin pipe.
    Thread.detachNewThread {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: 0..<nl)
                buffer.removeSubrange(0...nl)
                if line.isEmpty { continue }
                if line.count > maxFrameBytes {
                    emitLine(["ok": false, "error": "Request too large."])
                    continue
                }
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let reqID = obj["id"],
                      (reqID is Int || reqID is String),
                      obj["action"] is String else {
                    emitLine(["ok": false, "error": "Invalid request."])
                    continue
                }
                cdp.invokeBridge(line, requestID: reqID)
            }
            if buffer.count > maxFrameBytes {
                emitLine(["ok": false, "error": "Request too large."])
                buffer.removeAll(keepingCapacity: false)
            }
        }
        // Best-effort lock before shutting down Chrome.
        if let sessionId = cdp.currentSessionID() {
            _ = cdp.sendSync(
                method: "Runtime.evaluate",
                params: ["expression": "globalThis.__rtBridgeHandle({\"id\":0,\"action\":\"lock\"})", "awaitPromise": true, "returnByValue": true],
                sessionId: sessionId,
                timeout: 0.4
            )
        }
        stopChrome()
        exit(0)
    }

    dispatchMain()
}

// MARK: Entry Point

let filtered = CommandLine.arguments.filter { $0 != "--alone" }
guard filtered.count == 3, filtered[1] == "--bridge" else {
    fputs("usage: apple-passwords --bridge <state-dir>\n", stderr)
    exit(2)
}
runSupervisor(stateDir: filtered[2])
