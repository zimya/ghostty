import Darwin
import Foundation
import OSLog

/// Client for communicating with the detached `ghostty-zmx-host` LaunchAgent
/// and managing its LaunchServices-independent lifecycle.
final class ZmxHostClient {
    static let shared = ZmxHostClient()

    static let launchAgentLabel = "com.mitchellh.ghostty.zmx-host"
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "ZmxHostClient"
    )

    private struct RequestPayload: Encodable {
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

    private struct ResponsePayload: Decodable {
        let ok: Bool
        let op: String?
        let pid: Int32?
        let version: Int?
        let executable: String?
        let sessionID: String?
        let created: Bool?
        let sessions: [String]?
        let error: String?
    }

    private let lifecycleLock = NSLock()
    private let asyncKillQueue = DispatchQueue(
        label: "com.mitchellh.ghostty.zmx-host.kill",
        qos: .utility
    )

    let appSupportDirectory: URL
    let zmxDirectory: URL
    let plistURL: URL
    let socketURL: URL
    let logURL: URL
    let stagedHostURL: URL

    init(baseDirectory: URL? = nil) {
        let supportRoot = baseDirectory ?? (
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        )
        let ghosttySupport = supportRoot.appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
        self.appSupportDirectory = ghosttySupport
        self.zmxDirectory = ghosttySupport.appendingPathComponent("zmx", isDirectory: true)
        self.plistURL = zmxDirectory.appendingPathComponent("\(Self.launchAgentLabel).plist")
        self.socketURL = ghosttySupport.appendingPathComponent("zmx-host.sock")
        self.logURL = zmxDirectory.appendingPathComponent("zmx-host.log")
        self.stagedHostURL = zmxDirectory.appendingPathComponent("ghostty-zmx-host")
    }

    /// Canonical, deterministic session ID derived from a SurfaceView UUID.
    /// Kept concise (`gh-` + 32 hex chars = 35 bytes) so the Unix socket path
    /// inside `$ZMX_DIR` stays safely below macOS's 104-byte `sun_path` limit.
    static func sessionID(for uuid: UUID) -> String {
        "gh-" + uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Shell command string executed by the surface PTY to attach to an existing
    /// or newly ensured `zmx` session.
    static func attachCommand(zmxPath: String, sessionID: String) -> String {
        "\(Ghostty.Shell.quote(resolvedZmxPath(zmxPath))) attach \(Ghostty.Shell.quote(sessionID))"
    }

    /// Resolve a usable `zmx` binary path, falling back to standard Homebrew locations
    /// if the configured path is empty.
    static func resolvedZmxPath(_ configuredPath: String?) -> String {
        if let configuredPath, !configuredPath.isEmpty {
            if FileManager.default.isExecutableFile(atPath: configuredPath) {
                return configuredPath
            }
            if configuredPath != "/opt/homebrew/bin/zmx" {
                return configuredPath
            }
        }
        for candidate in ["/opt/homebrew/bin/zmx", "/usr/local/bin/zmx"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return configuredPath ?? "/opt/homebrew/bin/zmx"
    }

    /// Build the LaunchAgent property list dictionary for `ghostty-zmx-host`.
    /// Uses `Interactive` so `zmx` daemons and terminal child processes (shells,
    /// builds, ML/compute workloads) are not throttled or pinned to efficiency cores.
    static func launchAgentPlist(
        executablePath: String,
        socketPath: String,
        logPath: String
    ) -> [String: Any] {
        [
            "Label": launchAgentLabel,
            "ProgramArguments": [executablePath, "--socket", socketPath],
            "KeepAlive": true,
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
    }

    /// Return whether the on-disk LaunchAgent plist differs from `expected`.
    static func launchAgentPlistNeedsUpdate(
        at url: URL,
        expected: [String: Any]
    ) -> Bool {
        guard let existing = NSDictionary(contentsOf: url) else {
            return true
        }
        return !existing.isEqual(to: expected)
    }

    /// Build a clean client environment to pass to `zmx-host` when creating new sessions.
    static func clientEnvironment(
        term: String = "xterm-ghostty",
        additional: [String: String] = [:]
    ) -> [String: String] {
        var env = ProcessInfo.processInfo.environment

        let strippedKeys = [
            "ZMX_SESSION",
            "ZMX_SESSION_PREFIX",
            "GHOSTTY_LOG",
            "GHOSTTY_MAC_LAUNCH_SOURCE",
            "ZDOTDIR",
            "__XCODE_BUILT_PRODUCTS_DIR_PATHS",
            "__XPC_DYLD_LIBRARY_PATH",
            "DYLD_FRAMEWORK_PATH",
            "DYLD_INSERT_LIBRARIES",
            "DYLD_LIBRARY_PATH",
            "LD_LIBRARY_PATH",
            "SECURITYSESSIONID",
            "XPC_SERVICE_NAME",
        ]
        for key in strippedKeys {
            env.removeValue(forKey: key)
        }

        let bundle = Bundle(for: ZmxHostClient.self)
        if let resourceURL = bundle.resourceURL {
            let ghosttyResDir = resourceURL.appendingPathComponent("ghostty", isDirectory: true).path
            let terminfoDir = resourceURL.appendingPathComponent("terminfo", isDirectory: true).path
            if FileManager.default.fileExists(atPath: ghosttyResDir) {
                env["GHOSTTY_RESOURCES_DIR"] = ghosttyResDir
            }
            if FileManager.default.fileExists(atPath: terminfoDir) {
                env["TERMINFO"] = terminfoDir
                env["TERM"] = term.isEmpty ? "xterm-ghostty" : term
            } else if env["TERM"]?.isEmpty != false {
                env["TERM"] = "xterm-256color"
            }
        } else if env["TERM"]?.isEmpty != false {
            env["TERM"] = "xterm-256color"
        }

        if let exeDir = bundle.executableURL?.deletingLastPathComponent().path {
            env["GHOSTTY_BIN_DIR"] = exeDir
        }

        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "ghostty"
        if let version = bundle.infoDictionary?["CFBundleShortVersionString"] as? String, !version.isEmpty {
            env["TERM_PROGRAM_VERSION"] = version
        }

        if env["LANG"]?.isEmpty != false {
            env["LANG"] = "en_US.UTF-8"
        }

        if env["SHELL"]?.isEmpty != false {
            if let pw = getpwuid(getuid()), let shellPtr = pw.pointee.pw_shell {
                let shell = String(cString: shellPtr)
                if !shell.isEmpty {
                    env["SHELL"] = shell
                }
            }
            if env["SHELL"]?.isEmpty != false {
                env["SHELL"] = "/bin/zsh"
            }
        }

        for (key, value) in additional {
            env[key] = value
        }
        return env
    }

    var hostExecutablePath: String {
        let bundle = Bundle(for: ZmxHostClient.self)
        return bundle.bundleURL
            .appendingPathComponent("Contents/Helpers/ghostty-zmx-host")
            .path
    }

    /// Ensure the detached `ghostty-zmx-host` LaunchAgent is running and accepting
    /// connections on `zmx-host.sock`.
    @discardableResult
    func ensureHostRunning() -> Bool {
        if let pingResp = ping(), pingResp.ok {
            // Replace an idle host if its version, path, staged binary, or plist is out of date.
            let bundleExe = hostExecutablePath
            let binaryChanged = FileManager.default.isExecutableFile(atPath: bundleExe) &&
                (!FileManager.default.fileExists(atPath: stagedHostURL.path) ||
                 !FileManager.default.contentsEqual(atPath: bundleExe, andPath: stagedHostURL.path))
            let expectedPlist = Self.launchAgentPlist(
                executablePath: stagedHostURL.path,
                socketPath: socketURL.path,
                logPath: logURL.path
            )
            let plistChanged = Self.launchAgentPlistNeedsUpdate(
                at: plistURL,
                expected: expectedPlist
            )
            let needsRestart = pingResp.version != 3 ||
                pingResp.executable != stagedHostURL.path ||
                binaryChanged ||
                plistChanged
            if needsRestart,
               let statusResp = status(),
               statusResp.sessions?.isEmpty == true {
                Self.logger.info("restarting idle zmx-host to refresh binary, plist, or protocol")
                return bootstrapHost(replaceExisting: true)
            }
            return true
        }

        return bootstrapHost(replaceExisting: false)
    }

    /// Synchronously ensure that `sessionID` exists in `zmx-host` before Ghostty attaches to it.
    @discardableResult
    func ensureSession(
        sessionID: String,
        cwd: String?,
        zmxPath: String,
        columns: UInt16? = nil,
        rows: UInt16? = nil,
        environment: [String: String]
    ) -> Bool {
        guard ensureHostRunning() else {
            Self.logger.error("failed to start ghostty-zmx-host for session \(sessionID, privacy: .public)")
            return false
        }

        let resolvedZmx = Self.resolvedZmxPath(zmxPath)
        let req = RequestPayload(
            op: "ENSURE",
            sessionID: sessionID,
            cwd: cwd,
            zmxPath: resolvedZmx,
            zmxDir: environment["ZMX_DIR"],
            shell: environment["SHELL"],
            cols: columns,
            rows: rows,
            env: environment
        )
        guard let resp = sendRequest(req, timeoutSeconds: 5.0) else {
            Self.logger.error("no response from zmx-host on ENSURE session=\(sessionID, privacy: .public)")
            return false
        }
        if !resp.ok {
            Self.logger.error("zmx-host ENSURE failed session=\(sessionID, privacy: .public) err=\(resp.error ?? "unknown", privacy: .public)")
        }
        return resp.ok
    }

    /// Clear `rowsAbove` OSC 133 prompt rows above the cursor inside `zmx`'s VT
    /// display before sending a shrinking `TIOCSWINSZ`, preventing space-padded
    /// right-prompts from wrapping and leaving stray `~` lines in `zmx` scrollback.
    func clearPromptRowsAboveCursor(sessionID: String, rowsAbove: Int, zmxPath: String) {
        guard rowsAbove > 0 else { return }
        let clamped = min(rowsAbove, 8)
        let seq = "\u{1b}7" + String(repeating: "\u{1b}[A\u{1b}[2K", count: clamped) + "\u{1b}8"
        let resolvedZmx = Self.resolvedZmxPath(zmxPath)
        guard FileManager.default.isExecutableFile(atPath: resolvedZmx) else { return }

        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ZMX_SESSION")
        env.removeValue(forKey: "ZMX_SESSION_PREFIX")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedZmx)
        process.arguments = ["print", sessionID, seq]
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                // Give zmx daemon's event loop a brief moment to process `print`
                // before `zmx attach` delivers SIGWINCH.
                Thread.sleep(forTimeInterval: 0.015)
            }
        } catch {
            Self.logger.debug("failed to clear zmx prompt rows: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Asynchronously kill a user-closed session via `zmx-host`.
    func killSessionAsync(sessionID: String, zmxPath: String) {
        let resolvedZmx = Self.resolvedZmxPath(zmxPath)
        let zmxDir = ProcessInfo.processInfo.environment["ZMX_DIR"]
        asyncKillQueue.async { [weak self] in
            guard let self else { return }
            _ = self.ensureHostRunning()
            let req = RequestPayload(
                op: "KILL",
                sessionID: sessionID,
                cwd: nil,
                zmxPath: resolvedZmx,
                zmxDir: zmxDir,
                shell: nil,
                cols: nil,
                rows: nil,
                env: nil
            )
            if let resp = self.sendRequest(req, timeoutSeconds: 3.0), resp.ok {
                return
            }

            // Direct fallback if host socket is temporarily unavailable.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: resolvedZmx)
            process.arguments = ["kill", sessionID]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    // MARK: - Private

    private func bootstrapHost(replaceExisting: Bool) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        if !replaceExisting, let pingResp = ping(), pingResp.ok {
            return true
        }

        let executable = hostExecutablePath
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            Self.logger.error("ghostty-zmx-host binary missing at \(executable, privacy: .public)")
            return false
        }

        let plistChanged: Bool
        do {
            try FileManager.default.createDirectory(
                at: zmxDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try stageHostBinaryIfNeeded(from: executable)
            let plist = Self.launchAgentPlist(
                executablePath: stagedHostURL.path,
                socketPath: socketURL.path,
                logPath: logURL.path
            )
            plistChanged = Self.launchAgentPlistNeedsUpdate(at: plistURL, expected: plist)
            let plistData = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            try plistData.write(to: plistURL, options: .atomic)
        } catch {
            Self.logger.error("failed to stage or write zmx-host plist: \(error.localizedDescription, privacy: .public)")
            return false
        }

        let uid = getuid()
        let domain = "gui/\(uid)"
        let service = "\(domain)/\(Self.launchAgentLabel)"

        if replaceExisting || plistChanged {
            _ = runLaunchctl(["bootout", service])
            let unloadDeadline = Date().addingTimeInterval(1.5)
            while Date() < unloadDeadline, runLaunchctl(["print", service]) == 0 {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }

        let isLoaded = runLaunchctl(["print", service]) == 0
        if isLoaded && !replaceExisting && !plistChanged {
            let kickStatus = runLaunchctl(["kickstart", "-k", service])
            if kickStatus != 0 {
                _ = runLaunchctl(["bootout", service])
                let unloadDeadline = Date().addingTimeInterval(1.5)
                while Date() < unloadDeadline, runLaunchctl(["print", service]) == 0 {
                    Thread.sleep(forTimeInterval: 0.025)
                }
                _ = runLaunchctl(["bootstrap", domain, plistURL.path])
            }
        } else {
            let bootStatus = runLaunchctl(["bootstrap", domain, plistURL.path])
            if bootStatus != 0 {
                // Retry once after bootout finishes in case of a half-unloaded service entry.
                _ = runLaunchctl(["bootout", service])
                let unloadDeadline = Date().addingTimeInterval(1.5)
                while Date() < unloadDeadline, runLaunchctl(["print", service]) == 0 {
                    Thread.sleep(forTimeInterval: 0.025)
                }
                _ = runLaunchctl(["bootstrap", domain, plistURL.path])
            }
        }

        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if let resp = ping(), resp.ok {
                return true
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    private func stageHostBinaryIfNeeded(from bundleExecutable: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagedHostURL.path),
           fm.contentsEqual(atPath: bundleExecutable, andPath: stagedHostURL.path) {
            return
        }
        // Always stage via temp file + atomic rename so launchd sees a fresh inode
        // and never fails with OS_REASON_CODESIGNING after rebuilds.
        let tempURL = zmxDirectory.appendingPathComponent(".ghostty-zmx-host.tmp.\(UUID().uuidString)")
        try? fm.removeItem(at: tempURL)
        try fm.copyItem(at: URL(fileURLWithPath: bundleExecutable), to: tempURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
        _ = try fm.replaceItemAt(stagedHostURL, withItemAt: tempURL)
    }

    private func ping() -> ResponsePayload? {
        sendRequest(
            RequestPayload(
                op: "PING",
                sessionID: nil,
                cwd: nil,
                zmxPath: nil,
                zmxDir: nil,
                shell: nil,
                cols: nil,
                rows: nil,
                env: nil
            ),
            timeoutSeconds: 0.5
        )
    }

    private func status() -> ResponsePayload? {
        sendRequest(
            RequestPayload(
                op: "STATUS",
                sessionID: nil,
                cwd: nil,
                zmxPath: nil,
                zmxDir: nil,
                shell: nil,
                cols: nil,
                rows: nil,
                env: nil
            ),
            timeoutSeconds: 1.0
        )
    }

    private func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            Self.logger.error("failed to execute launchctl \(arguments.joined(separator: " "), privacy: .public): \(error.localizedDescription, privacy: .public)")
            return -1
        }
    }

    private func sendRequest(_ payload: RequestPayload, timeoutSeconds: Double) -> ResponsePayload? {
        guard var encoded = try? JSONEncoder().encode(payload) else { return nil }
        encoded.append(0x0a)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        let sec = Int(timeoutSeconds)
        let usec = Int32((timeoutSeconds - Double(sec)) * 1_000_000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketURL.path.utf8)
        let maxSunPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxSunPath else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in pathBytes.enumerated() {
                buf[i] = byte
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }

        let wroteAll = encoded.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                offset += n
                remaining -= n
            }
            return true
        }
        guard wroteAll else { return nil }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while responseData.count < 1_048_576 {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            responseData.append(buffer, count: n)
            if let newline = responseData.firstIndex(of: 0x0a) {
                responseData = responseData[..<newline]
                break
            }
        }
        guard !responseData.isEmpty else { return nil }
        return try? JSONDecoder().decode(ResponsePayload.self, from: responseData)
    }
}
