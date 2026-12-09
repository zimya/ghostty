import Darwin
import Foundation

// MARK: - Protocol Models

private struct Request: Decodable {
    let op: String
    let sessionID: String?
    let cwd: String?
    let zmxPath: String?
    let zmxDir: String?
    let shell: String?
    let cols: UInt16?
    let rows: UInt16?
    let env: [String: String]?
}

private struct Response: Encodable {
    let ok: Bool
    let op: String?
    let pid: Int32?
    let version: Int?
    let executable: String?
    let sessionID: String?
    let created: Bool?
    let sessions: [String]?
    let error: String?

    init(
        ok: Bool,
        op: String? = nil,
        pid: Int32? = nil,
        version: Int? = nil,
        executable: String? = nil,
        sessionID: String? = nil,
        created: Bool? = nil,
        sessions: [String]? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.op = op
        self.pid = pid
        self.version = version
        self.executable = executable
        self.sessionID = sessionID
        self.created = created
        self.sessions = sessions
        self.error = error
    }
}

// MARK: - Per-Session Serialization

private final class SessionLockTable {
    private let tableLock = NSLock()
    private var locks: [String: NSLock] = [:]

    func lock(for sessionID: String) -> NSLock {
        tableLock.lock()
        defer { tableLock.unlock() }
        if let existing = locks[sessionID] {
            return existing
        }
        let created = NSLock()
        locks[sessionID] = created
        return created
    }
}

// MARK: - Host Server

private final class ZmxHostServer {
    private let socketPath: String
    private let executablePath: String
    private let sessionLocks = SessionLockTable()
    private let clientQueue = DispatchQueue(label: "com.mitchellh.ghostty.zmx-host.clients", attributes: .concurrent)

    init(socketPath: String) {
        self.socketPath = socketPath
        self.executablePath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "ghostty-zmx-host"
    }

    func run() -> Never {
        signal(SIGPIPE, SIG_IGN)

        let parentDir = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            fputs("ghostty-zmx-host: failed to create socket dir \(parentDir): \(error)\n", stderr)
            exit(1)
        }

        unlink(socketPath)

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            perror("ghostty-zmx-host: socket")
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxSunPath else {
            fputs("ghostty-zmx-host: socket path too long: \(socketPath)\n", stderr)
            close(listenFD)
            exit(1)
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                rawBuf[i] = byte
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            perror("ghostty-zmx-host: bind")
            close(listenFD)
            exit(1)
        }

        chmod(socketPath, 0o600)

        guard listen(listenFD, 128) == 0 else {
            perror("ghostty-zmx-host: listen")
            close(listenFD)
            exit(1)
        }

        while true {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = Darwin.accept(listenFD, &clientAddr, &clientLen)
            if clientFD < 0 {
                if errno == EINTR { continue }
                perror("ghostty-zmx-host: accept")
                usleep(10_000)
                continue
            }

            clientQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }

        guard let line = readLine(from: fd) else { return }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let response: Response
        if trimmed.uppercased() == "PING" {
            response = handlePing()
        } else if trimmed.uppercased() == "STATUS" {
            response = handleStatus(zmxPath: "/opt/homebrew/bin/zmx", env: nil, zmxDir: nil)
        } else if trimmed.first == "{" {
            do {
                let req = try JSONDecoder().decode(Request.self, from: Data(trimmed.utf8))
                response = dispatch(req)
            } catch {
                response = Response(ok: false, error: "invalid json request: \(error.localizedDescription)")
            }
        } else {
            response = parsePlainCommand(trimmed)
        }

        writeJSONResponse(response, to: fd)
    }

    private func parsePlainCommand(_ text: String) -> Response {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let op = parts.first?.uppercased() else {
            return Response(ok: false, error: "empty command")
        }
        switch op {
        case "PING":
            return handlePing()
        case "STATUS":
            return handleStatus(zmxPath: "/opt/homebrew/bin/zmx", env: nil, zmxDir: nil)
        case "ENSURE":
            guard parts.count >= 2 else {
                return Response(ok: false, op: "ENSURE", error: "usage: ENSURE <sessionID> [cwd] [shell]")
            }
            let req = Request(
                op: "ENSURE",
                sessionID: parts[1],
                cwd: parts.count >= 3 ? parts[2] : nil,
                zmxPath: nil,
                zmxDir: nil,
                shell: parts.count >= 4 ? parts[3] : nil,
                cols: nil,
                rows: nil,
                env: nil
            )
            return handleEnsure(req)
        case "KILL":
            guard parts.count >= 2 else {
                return Response(ok: false, op: "KILL", error: "usage: KILL <sessionID>")
            }
            let req = Request(
                op: "KILL",
                sessionID: parts[1],
                cwd: nil,
                zmxPath: nil,
                zmxDir: nil,
                shell: nil,
                cols: nil,
                rows: nil,
                env: nil
            )
            return handleKill(req)
        default:
            return Response(ok: false, op: op, error: "unknown command: \(op)")
        }
    }

    private func dispatch(_ req: Request) -> Response {
        switch req.op.uppercased() {
        case "PING":
            return handlePing()
        case "STATUS":
            return handleStatus(
                zmxPath: resolvedZmxPath(req.zmxPath),
                env: req.env,
                zmxDir: req.zmxDir
            )
        case "ENSURE":
            return handleEnsure(req)
        case "KILL":
            return handleKill(req)
        default:
            return Response(ok: false, op: req.op, error: "unknown op: \(req.op)")
        }
    }

    private func handlePing() -> Response {
        Response(
            ok: true,
            op: "PING",
            pid: getpid(),
            version: 3,
            executable: executablePath
        )
    }

    private func handleStatus(zmxPath: String, env: [String: String]?, zmxDir: String?) -> Response {
        let mergedEnv = buildEnvironment(overrides: env, zmxDir: zmxDir, shellOverride: nil)
        let sessions = listSessions(zmxPath: zmxPath, env: mergedEnv)
        return Response(
            ok: true,
            op: "STATUS",
            pid: getpid(),
            version: 3,
            executable: executablePath,
            sessions: sessions
        )
    }

    private func handleEnsure(_ req: Request) -> Response {
        guard let sessionID = req.sessionID, isValidSessionID(sessionID) else {
            return Response(ok: false, op: "ENSURE", error: "invalid or missing sessionID")
        }

        let lock = sessionLocks.lock(for: sessionID)
        lock.lock()
        defer { lock.unlock() }

        let zmxPath = resolvedZmxPath(req.zmxPath)
        guard FileManager.default.isExecutableFile(atPath: zmxPath) else {
            return Response(ok: false, op: "ENSURE", sessionID: sessionID, error: "zmx executable not found at \(zmxPath)")
        }

        let mergedEnv = buildEnvironment(overrides: req.env, zmxDir: req.zmxDir, shellOverride: req.shell)

        // Fast path: if the session socket is reachable or listed by `zmx list`, return immediately.
        if sessionExists(sessionID: sessionID, zmxPath: zmxPath, env: mergedEnv) {
            return Response(ok: true, op: "ENSURE", sessionID: sessionID, created: false)
        }

        let cwd = resolvedWorkingDirectory(req.cwd, home: mergedEnv["HOME"])
        let cols = (req.cols ?? 80) > 0 ? (req.cols ?? 80) : 80
        let rows = (req.rows ?? 24) > 0 ? (req.rows ?? 24) : 24
        do {
            try spawnAndDetachZmxSession(
                sessionID: sessionID,
                zmxPath: zmxPath,
                cwd: cwd,
                cols: cols,
                rows: rows,
                env: mergedEnv
            )
            return Response(ok: true, op: "ENSURE", sessionID: sessionID, created: true)
        } catch {
            return Response(ok: false, op: "ENSURE", sessionID: sessionID, error: error.localizedDescription)
        }
    }

    private func handleKill(_ req: Request) -> Response {
        guard let sessionID = req.sessionID, isValidSessionID(sessionID) else {
            return Response(ok: false, op: "KILL", error: "invalid or missing sessionID")
        }

        let lock = sessionLocks.lock(for: sessionID)
        lock.lock()
        defer { lock.unlock() }

        let zmxPath = resolvedZmxPath(req.zmxPath)
        guard FileManager.default.isExecutableFile(atPath: zmxPath) else {
            return Response(ok: false, op: "KILL", sessionID: sessionID, error: "zmx executable not found at \(zmxPath)")
        }

        let mergedEnv = buildEnvironment(overrides: req.env, zmxDir: req.zmxDir, shellOverride: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zmxPath)
        process.arguments = ["kill", sessionID]
        process.environment = mergedEnv
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            return Response(ok: true, op: "KILL", sessionID: sessionID)
        } catch {
            return Response(ok: false, op: "KILL", sessionID: sessionID, error: error.localizedDescription)
        }
    }

    // MARK: - zmx Operations

    private func sessionExists(sessionID: String, zmxPath: String, env: [String: String]) -> Bool {
        listSessions(zmxPath: zmxPath, env: env).contains(sessionID)
    }

    private func listSessions(zmxPath: String, env: [String: String]) -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zmxPath)
        process.arguments = ["list", "--short"]
        process.environment = env
        let stdoutPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
                return []
            }
            return text
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        } catch {
            return []
        }
    }

    private func spawnAndDetachZmxSession(
        sessionID: String,
        zmxPath: String,
        cwd: String,
        cols: UInt16,
        rows: UInt16,
        env: [String: String]
    ) throws {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &ws) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, slaveFD, STDERR_FILENO)
        if slaveFD > STDERR_FILENO {
            posix_spawn_file_actions_addclose(&fileActions, slaveFD)
        }
        posix_spawn_file_actions_addclose(&fileActions, masterFD)
        cwd.withCString { cCwd in
            _ = posix_spawn_file_actions_addchdir_np(&fileActions, cCwd)
        }

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETSID))

        let argvStrings = [zmxPath, "attach", sessionID]
        let envStrings = env.map { "\($0.key)=\($0.value)" }

        let cArgs = argvStrings.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgs { free(ptr) }
            for ptr in cEnv { free(ptr) }
        }

        var childPID: pid_t = 0
        let spawnStatus = zmxPath.withCString { cPath in
            posix_spawn(&childPID, cPath, &fileActions, &spawnAttr, cArgs, cEnv)
        }

        close(slaveFD)

        guard spawnStatus == 0 else {
            close(masterFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(spawnStatus))
        }

        // Wait until `zmx attach` creates the session and the shell finishes its
        // initial prompt draw (e.g. cursor visible `\x1b[?25h` or settled output
        // after clear/home). Swallowing all output here prevents `session "..." created`
        // from flashing and prevents mid-prompt SIGWINCH/detach races.
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let cursorShowSeq = Data([0x1b, 0x5b, 0x3f, 0x32, 0x35, 0x68]) // "\x1b[?25h"
        let clearSeq = Data([0x1b, 0x5b, 0x32, 0x4a]) // "\x1b[2J"
        let homeSeq = Data([0x1b, 0x5b, 0x48])        // "\x1b[H"
        let createdMarker = Data("created".utf8)
        var screenInitSeenAt: Date?
        var createdSeenAt: Date?
        var lastDataAt: Date?
        let deadline = Date().addingTimeInterval(1.5)

        while Date() < deadline {
            var pfd = pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, 30)
            if rc > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let n = read(masterFD, &buffer, buffer.count)
                if n > 0 {
                    output.append(buffer, count: n)
                    lastDataAt = Date()
                    if output.range(of: cursorShowSeq) != nil {
                        break
                    }
                    if screenInitSeenAt == nil &&
                        (output.range(of: clearSeq) != nil || output.range(of: homeSeq) != nil) {
                        screenInitSeenAt = Date()
                    }
                    if createdSeenAt == nil && output.range(of: createdMarker) != nil {
                        createdSeenAt = Date()
                    }
                } else {
                    break
                }
            } else if rc > 0 && (pfd.revents & Int16(POLLHUP | POLLERR)) != 0 {
                break
            } else if let initSeen = screenInitSeenAt,
                      let last = lastDataAt,
                      Date().timeIntervalSince(last) > 0.12,
                      Date().timeIntervalSince(initSeen) > 0.15 {
                break
            } else if let seen = createdSeenAt, Date().timeIntervalSince(seen) > 0.4 {
                break
            }
        }

        // Closing the PTY master cleanly detaches our temporary client without
        // disturbing the zmx daemon running in our LaunchAgent job.
        close(masterFD)

        var status: Int32 = 0
        let waitDeadline = Date().addingTimeInterval(1.0)
        while Date() < waitDeadline {
            let waited = waitpid(childPID, &status, WNOHANG)
            if waited == childPID || waited < 0 {
                break
            }
            usleep(5_000)
        }
    }

    // MARK: - Helpers

    private func resolvedZmxPath(_ requested: String?) -> String {
        if let requested, !requested.isEmpty {
            return requested
        }
        for candidate in ["/opt/homebrew/bin/zmx", "/usr/local/bin/zmx"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "/opt/homebrew/bin/zmx"
    }

    private func buildEnvironment(
        overrides: [String: String]?,
        zmxDir: String?,
        shellOverride: String?
    ) -> [String: String] {
        var env = ProcessInfo.processInfo.environment

        if let overrides {
            for (k, v) in overrides {
                env[k] = v
            }
        }

        if let zmxDir, !zmxDir.isEmpty {
            env["ZMX_DIR"] = zmxDir
        }

        if let shellOverride, !shellOverride.isEmpty {
            env["SHELL"] = shellOverride
        } else if env["SHELL"]?.isEmpty != false {
            env["SHELL"] = defaultUserShell()
        }

        if env["HOME"]?.isEmpty != false {
            env["HOME"] = NSHomeDirectory()
        }
        if env["TERM"]?.isEmpty != false {
            env["TERM"] = "xterm-256color"
        }
        if env["LANG"]?.isEmpty != false {
            env["LANG"] = "en_US.UTF-8"
        }

        let requiredPathEntries = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let currentPath = env["PATH"] ?? ""
        var pathParts = currentPath.split(separator: ":").map(String.init)
        for entry in requiredPathEntries where !pathParts.contains(entry) {
            pathParts.append(entry)
        }
        env["PATH"] = pathParts.joined(separator: ":")

        // Never inherit an active zmx session id or prefix into spawned attach clients.
        env.removeValue(forKey: "ZMX_SESSION")
        env.removeValue(forKey: "ZMX_SESSION_PREFIX")
        env.removeValue(forKey: "GHOSTTY_LOG")
        env.removeValue(forKey: "GHOSTTY_MAC_LAUNCH_SOURCE")
        return env
    }

    private func defaultUserShell() -> String {
        if let pw = getpwuid(getuid()), let shellPtr = pw.pointee.pw_shell {
            let shell = String(cString: shellPtr)
            if !shell.isEmpty {
                return shell
            }
        }
        return "/bin/zsh"
    }

    private func resolvedWorkingDirectory(_ requested: String?, home: String?) -> String {
        var isDir = ObjCBool(false)
        if let requested, !requested.isEmpty,
           FileManager.default.fileExists(atPath: requested, isDirectory: &isDir),
           isDir.boolValue {
            return requested
        }
        if let home, !home.isEmpty,
           FileManager.default.fileExists(atPath: home, isDirectory: &isDir),
           isDir.boolValue {
            return home
        }
        return NSHomeDirectory()
    }

    private func isValidSessionID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return !id.contains("/") && !id.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    private func readLine(from fd: Int32) -> String? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 1_048_576 {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
            if let newlineIdx = data.firstIndex(of: 0x0a) {
                return String(data: data[..<newlineIdx], encoding: .utf8)
            }
        }
        return data.isEmpty ? nil : String(data: data, encoding: .utf8)
    }

    private func writeJSONResponse(_ response: Response, to fd: Int32) {
        guard var data = try? JSONEncoder().encode(response) else { return }
        data.append(0x0a)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, base.advanced(by: offset), remaining)
                if written <= 0 { break }
                offset += written
                remaining -= written
            }
        }
    }
}

// MARK: - Entry Point

private func parseSocketArgument() -> String {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: "--socket"), idx + 1 < args.count {
        return args[idx + 1]
    }
    let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
    return appSupport
        .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
        .appendingPathComponent("zmx-host.sock")
        .path
}

private let server = ZmxHostServer(socketPath: parseSocketArgument())
server.run()
