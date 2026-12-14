import Foundation
import AppKit
import Darwin
import SuperspaceCore

// MARK: - Real macOS PTY (`forkpty` + DispatchSourceRead)

/// Native macOS pseudo-terminal hosting an interactive login shell via `forkpty`,
/// streaming output directly into `SuperspaceCore.TerminalEmulator` on a dedicated non-blocking serial queue.
final class LocalTerminalPTY: TerminalSurfaceProvider, @unchecked Sendable {
    /// Exact provider API keys & credential env vars scrubbed from child shells per AGENTS.md.
    private static let scrubbedExactEnvKeys: Set<String> = [
        "GOOGLE_API_KEY",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GOOGLE_GENAI_USE_VERTEXAI"
    ]

    /// Provider env prefixes scrubbed from child shells per AGENTS.md.
    private static let scrubbedEnvPrefixes: [String] = [
        "ANTHROPIC_",
        "CLAUDE_CODE_",
        "CLAUDE_AGENT_SDK_",
        "OPENAI_",
        "CODEX_",
        "AZURE_OPENAI_",
        "GEMINI_"
    ]

    private static func shouldScrubEnvKey(_ key: String) -> Bool {
        let upper = key.uppercased()
        if scrubbedExactEnvKeys.contains(upper) { return true }
        if upper.hasSuffix("_BASE_URL") { return true }
        for prefix in scrubbedEnvPrefixes where upper.hasPrefix(prefix) {
            return true
        }
        return false
    }

    let emulator: TerminalEmulator

    private let stateLock = NSLock()
    private let ioQueue = DispatchQueue(label: "dev.superspace.metal.pty.io", qos: .userInteractive)

    private var masterFD: Int32 = -1
    private var generation: UInt64 = 0
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private var _isRunning: Bool = false
    private var _currentCwd: String = NSHomeDirectory()
    private var _cols: Int = 96
    private var _rows: Int = 32
    private var _onOutput: (() -> Void)?
    private var outputNotifyScheduled: Bool = false
    private var activeZdotdirURL: URL? = nil

    init(cols: Int = 96, rows: Int = 32, maxScrollback: Int = 1000) {
        self._cols = max(1, cols)
        self._rows = max(1, rows)
        self.emulator = TerminalEmulator(cols: self._cols, rows: self._rows, maxScrollback: maxScrollback)
    }

    deinit {
        stop()
    }

    /// Invoked on the main queue (coalesced) whenever terminal cells or status change.
    var onOutput: (() -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onOutput
        }
        set {
            stateLock.lock()
            _onOutput = newValue
            stateLock.unlock()
        }
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    var currentCwd: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentCwd
    }

    var title: String {
        let emuTitle = emulator.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !emuTitle.isEmpty {
            return emuTitle
        }
        let cwd = emulator.currentWorkingDirectory ?? currentCwd
        let leaf = (cwd as NSString).lastPathComponent
        return leaf.isEmpty ? "zsh" : leaf
    }

    /// Starts a fresh login shell PTY in `cwd` (falling back to `$HOME` if invalid).
    func start(cwd: String, cols: Int = 96, rows: Int = 32) {
        stop()

        let targetCols = max(1, cols)
        let targetRows = max(1, rows)
        let resolvedCwd = Self.resolveWorkingDirectory(cwd)
        let shellPath = Self.resolveShellPath()
        let isZsh = ((shellPath as NSString).lastPathComponent == "zsh")
        let zdotdirURL: URL? = isZsh ? Self.createEphemeralZshBootstrap() : nil

        emulator.resize(cols: targetCols, rows: targetRows)

        // Prepare all C strings BEFORE forkpty() so the child stays strictly async-signal-safe.
        let cShell = strdup(shellPath)
        let cCwd = strdup(resolvedCwd)
        let cFallbackShell = strdup("/bin/zsh")
        let cLoginFlag = strdup("-l")

        var argv: [UnsafeMutablePointer<CChar>?] = [cShell, cLoginFlag, nil]
        var fallbackArgv: [UnsafeMutablePointer<CChar>?] = [cFallbackShell, cLoginFlag, nil]

        let envStrings = Self.buildSanitizedEnvironment(cwd: resolvedCwd, zdotdirPath: zdotdirURL?.path)
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        envp.append(nil)

        defer {
            free(cShell)
            free(cCwd)
            free(cFallbackShell)
            free(cLoginFlag)
            for ptr in envp where ptr != nil {
                free(ptr)
            }
        }

        var ws = winsize(
            ws_row: UInt16(clamping: targetRows),
            ws_col: UInt16(clamping: targetCols),
            ws_xpixel: 0,
            ws_ypixel: 0
        )
        var master: Int32 = -1
        let maxFDToClose: Int32 = min(1024, max(256, Darwin.getdtablesize()))

        let pid: pid_t = argv.withUnsafeMutableBufferPointer { argvBuf in
            fallbackArgv.withUnsafeMutableBufferPointer { fallbackBuf in
                envp.withUnsafeMutableBufferPointer { envpBuf in
                    let spawned = forkpty(&master, nil, nil, &ws)
                    if spawned == 0 {
                        // Child process: strictly async-signal-safe C calls only!
                        _ = Darwin.signal(SIGPIPE, SIG_DFL)
                        var fd: Int32 = 3
                        while fd < maxFDToClose {
                            _ = Darwin.close(fd)
                            fd += 1
                        }
                        if let cCwd {
                            _ = Darwin.chdir(cCwd)
                        }
                        if let cShell, let argvBase = argvBuf.baseAddress, let envBase = envpBuf.baseAddress {
                            Darwin.execve(cShell, argvBase, envBase)
                        }
                        if let cFallbackShell, let fallbackBase = fallbackBuf.baseAddress, let envBase = envpBuf.baseAddress {
                            Darwin.execve(cFallbackShell, fallbackBase, envBase)
                        }
                        Darwin._exit(127)
                    }
                    return spawned
                }
            }
        }

        guard pid > 0, master >= 0 else {
            if master >= 0 {
                _ = Darwin.close(master)
            }
            if let zdotdirURL {
                Self.cleanupEphemeralZshBootstrap(zdotdirURL)
            }
            return
        }

        // Configure master FD non-blocking + close-on-exec
        let flags = fcntl(master, F_GETFL)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }
        let fdFlags = fcntl(master, F_GETFD)
        if fdFlags >= 0 {
            _ = fcntl(master, F_SETFD, fdFlags | FD_CLOEXEC)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: ioQueue)
        let capturedFD = master

        stateLock.lock()
        self.generation &+= 1
        let activeGen = self.generation
        source.setEventHandler { [weak self] in
            self?.drainMasterFD(capturedFD, generation: activeGen)
        }
        source.setCancelHandler {
            _ = Darwin.close(capturedFD)
        }
        self.masterFD = master
        self.childPID = pid
        self.readSource = source
        self.activeZdotdirURL = zdotdirURL
        self._isRunning = true
        self._currentCwd = resolvedCwd
        self._cols = targetCols
        self._rows = targetRows
        stateLock.unlock()

        source.resume()
        scheduleOutputNotification()
    }

    /// Cleanly terminates the current shell (if any), resets the screen, and starts a new shell in `cwd`.
    func restart(cwd: String) {
        stateLock.lock()
        let cols = _cols
        let rows = _rows
        stateLock.unlock()

        stop()
        emulator.reset()
        start(cwd: cwd, cols: cols, rows: rows)
    }

    /// Writes UTF-8 text into the PTY master file descriptor.
    func write(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        writeBytes(data)
    }

    /// Writes raw bytes into the PTY master file descriptor without blocking the caller.
    /// Captures `(fd, generation)` at enqueue time and re-verifies both under `stateLock` on `ioQueue`
    /// so stale writes can never hit a recycled file descriptor after a shell restart.
    func writeBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        stateLock.lock()
        let fd = masterFD
        let gen = generation
        stateLock.unlock()
        guard fd >= 0 else { return }

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrent = (self.generation == gen && self.masterFD == fd)
            self.stateLock.unlock()
            guard isCurrent else { return }

            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                let total = rawBuf.count
                var retries = 0

                while offset < total {
                    self.stateLock.lock()
                    let stillCurrent = (self.generation == gen && self.masterFD == fd)
                    self.stateLock.unlock()
                    guard stillCurrent else { return }

                    let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                    if written > 0 {
                        offset += written
                        retries = 0
                    } else if written < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        } else if (err == EAGAIN || err == EWOULDBLOCK) && retries < 16 {
                            retries += 1
                            usleep(1_000)
                            continue
                        } else {
                            break
                        }
                    } else {
                        break
                    }
                }
            }
        }
    }

    /// Resizes both the kernel PTY (`TIOCSWINSZ`, serialized on `ioQueue` so it never races with `close`)
    /// and the VT100 emulator grid.
    func resize(cols: Int, rows: Int) {
        let targetCols = max(1, cols)
        let targetRows = max(1, rows)

        stateLock.lock()
        _cols = targetCols
        _rows = targetRows
        let fd = masterFD
        let gen = generation
        stateLock.unlock()

        emulator.resize(cols: targetCols, rows: targetRows)

        if fd >= 0 {
            ioQueue.async { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let isCurrent = (self.generation == gen && self.masterFD == fd)
                let latestCols = self._cols
                let latestRows = self._rows
                self.stateLock.unlock()
                guard isCurrent else { return }

                var ws = winsize(
                    ws_row: UInt16(clamping: latestRows),
                    ws_col: UInt16(clamping: latestCols),
                    ws_xpixel: 0,
                    ws_ypixel: 0
                )
                _ = ioctl(fd, TIOCSWINSZ, &ws)
            }
        }
        scheduleOutputNotification()
    }

    /// Cleanly sends `SIGHUP`, cancels the `DispatchSourceRead`, closes `masterFD` once,
    /// and reaps the child shell via `waitpid(..., WNOHANG)` with a non-blocking fallback.
    func stop() {
        stateLock.lock()
        self.generation &+= 1
        let pid = childPID
        let source = readSource
        let fd = masterFD
        let zdotdirToRemove = activeZdotdirURL
        childPID = -1
        readSource = nil
        masterFD = -1
        activeZdotdirURL = nil
        _isRunning = false
        stateLock.unlock()

        if let zdotdirToRemove {
            Self.cleanupEphemeralZshBootstrap(zdotdirToRemove)
        }

        if let source {
            source.cancel() // Cancel handler closes `fd` strictly once.
        } else if fd >= 0 {
            _ = Darwin.close(fd)
        }

        if pid > 0 {
            _ = Darwin.kill(-pid, SIGHUP)
            _ = Darwin.kill(pid, SIGHUP)
            Self.reapChildProcess(pid: pid)
        }
    }

    /// Feeds remote terminal bytes (e.g. from a Tailscale Mac Studio host stream) directly
    /// into the exact same VT100 emulator and wakes Metal via `onOutput`.
    func feedRemoteOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        emulator.feed(data)
        scheduleOutputNotification()
    }

    /// Thread-safe convenience snapshot of the underlying emulator.
    func snapshot() -> TerminalSnapshot {
        emulator.snapshot()
    }

    /// Convenience plain-text extraction across scrollback + active screen.
    func plainText(startRow: Int, endRow: Int) -> String {
        emulator.plainText(startRow: startRow, endRow: endRow)
    }

    func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String? {
        emulator.extractCommandOutput(blockId: blockId, maxLines: maxLines)
    }

    func formatAskAgentDraft(blockId: UInt64) -> String? {
        emulator.formatAskAgentDraft(blockId: blockId)
    }

    func adjacentPromptScrollOffset(fromCurrentScrollLines: Int, direction: Int) -> Int? {
        emulator.adjacentPromptScrollOffset(fromCurrentScrollLines: fromCurrentScrollLines, direction: direction)
    }

    // MARK: - Key Event Encoding

    /// Encodes a macOS `NSEvent` key press into VT100 / xterm byte sequences for the PTY.
    static func encodeKeyEvent(
        keyCode: UInt16,
        characters: String?,
        modifiers: NSEvent.ModifierFlags
    ) -> Data? {
        let relevant = modifiers.intersection([.command, .control, .option, .shift])

        // Let AppKit / window shortcuts handle Command combinations.
        if relevant.contains(.command) {
            return nil
        }

        let hasShift = relevant.contains(.shift)
        let hasOption = relevant.contains(.option)
        let hasControl = relevant.contains(.control)

        let xtermModParam: Int = {
            var m = 1
            if hasShift { m += 1 }
            if hasOption { m += 2 }
            if hasControl { m += 4 }
            return m
        }()

        // Special hardware key codes (macOS HIToolbox virtual key codes)
        switch keyCode {
        case 36, 76: // Return / Numpad Enter
            return Data([0x0D])

        case 48: // Tab
            if hasShift {
                return Data("\u{1B}[Z".utf8)
            }
            return Data([0x09])

        case 51: // Backspace (Delete backward)
            if hasOption {
                return Data([0x1B, 0x7F])
            }
            return Data([0x7F])

        case 53: // Escape
            return Data([0x1B])

        case 117: // Forward Delete
            if xtermModParam > 1 {
                return Data("\u{1B}[3;\(xtermModParam)~".utf8)
            }
            return Data("\u{1B}[3~".utf8)

        case 115: // Home
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)H".utf8)
            }
            return Data("\u{1B}[H".utf8)

        case 119: // End
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)F".utf8)
            }
            return Data("\u{1B}[F".utf8)

        case 116: // Page Up
            if xtermModParam > 1 {
                return Data("\u{1B}[5;\(xtermModParam)~".utf8)
            }
            return Data("\u{1B}[5~".utf8)

        case 121: // Page Down
            if xtermModParam > 1 {
                return Data("\u{1B}[6;\(xtermModParam)~".utf8)
            }
            return Data("\u{1B}[6~".utf8)

        case 123: // Left Arrow
            if hasOption && !hasShift && !hasControl {
                return Data("\u{1B}b".utf8) // macOS word-back (works natively in zsh)
            }
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)D".utf8)
            }
            return Data("\u{1B}[D".utf8)

        case 124: // Right Arrow
            if hasOption && !hasShift && !hasControl {
                return Data("\u{1B}f".utf8) // macOS word-forward (works natively in zsh)
            }
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)C".utf8)
            }
            return Data("\u{1B}[C".utf8)

        case 125: // Down Arrow
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)B".utf8)
            }
            return Data("\u{1B}[B".utf8)

        case 126: // Up Arrow
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)A".utf8)
            }
            return Data("\u{1B}[A".utf8)

        // Function keys F1-F12
        case 122: return Data("\u{1B}OP".utf8)
        case 120: return Data("\u{1B}OQ".utf8)
        case 99:  return Data("\u{1B}OR".utf8)
        case 118: return Data("\u{1B}OS".utf8)
        case 96:  return Data("\u{1B}[15~".utf8)
        case 97:  return Data("\u{1B}[17~".utf8)
        case 98:  return Data("\u{1B}[18~".utf8)
        case 100: return Data("\u{1B}[19~".utf8)
        case 101: return Data("\u{1B}[20~".utf8)
        case 109: return Data("\u{1B}[21~".utf8)
        case 103: return Data("\u{1B}[23~".utf8)
        case 111: return Data("\u{1B}[24~".utf8)

        default:
            break
        }

        // Control + key (Ctrl+A..Z -> 0x01..0x1A, plus standard control punctuation)
        if hasControl, let chars = characters, let scalar = chars.unicodeScalars.first {
            let v = scalar.value
            if v >= 0x01 && v <= 0x1F {
                return Data([UInt8(v)])
            }
            if v >= 0x61 && v <= 0x7A { // 'a'..'z'
                return Data([UInt8(v - 0x60)])
            }
            if v >= 0x41 && v <= 0x5A { // 'A'..'Z'
                return Data([UInt8(v - 0x40)])
            }
            switch v {
            case 0x20, 0x40: return Data([0x00]) // Ctrl+Space / Ctrl+@
            case 0x5B:       return Data([0x1B]) // Ctrl+[
            case 0x5C:       return Data([0x1C]) // Ctrl+\
            case 0x5D:       return Data([0x1D]) // Ctrl+]
            case 0x5E:       return Data([0x1E]) // Ctrl+^
            case 0x5F:       return Data([0x1F]) // Ctrl+_
            case 0x3F:       return Data([0x7F]) // Ctrl+?
            default:         break
            }
        }

        // Normal UTF-8 text (skip AppKit private-use function key scalars 0xF700..0xF8FF)
        guard let chars = characters, !chars.isEmpty else { return nil }
        if chars.unicodeScalars.allSatisfy({ $0.value >= 0xF700 && $0.value <= 0xF8FF }) {
            return nil
        }
        return chars.data(using: .utf8)
    }

    // MARK: - Internal PTY I/O & Process Helpers

    private func drainMasterFD(_ fd: Int32, generation gen: UInt64) {
        stateLock.lock()
        let isCurrent = (self.generation == gen && self.masterFD == fd)
        stateLock.unlock()
        guard isCurrent else { return }

        var buffer = [UInt8](repeating: 0, count: 16_384)
        var receivedAny = false
        var hitEOF = false

        while true {
            let n = buffer.withUnsafeMutableBufferPointer { bufPtr -> Int in
                guard let base = bufPtr.baseAddress else { return -1 }
                return Darwin.read(fd, base, bufPtr.count)
            }
            if n > 0 {
                receivedAny = true
                buffer.withUnsafeBufferPointer { bufPtr in
                    let slice = UnsafeBufferPointer(start: bufPtr.baseAddress, count: n)
                    emulator.feed(slice)
                }
            } else if n == 0 {
                hitEOF = true
                break
            } else {
                let err = errno
                if err == EINTR {
                    continue
                } else if err == EAGAIN || err == EWOULDBLOCK {
                    break
                } else {
                    hitEOF = true
                    break
                }
            }
        }

        if hitEOF {
            handleRemoteEOF(fd: fd, generation: gen)
        }
        if receivedAny || hitEOF {
            scheduleOutputNotification()
        }
    }

    private func handleRemoteEOF(fd: Int32, generation gen: UInt64) {
        stateLock.lock()
        guard self.generation == gen && self.masterFD == fd else {
            stateLock.unlock()
            return
        }
        self.generation &+= 1
        let pid = childPID
        let source = readSource
        let zdotdirToRemove = activeZdotdirURL
        childPID = -1
        readSource = nil
        masterFD = -1
        activeZdotdirURL = nil
        _isRunning = false
        stateLock.unlock()

        if let zdotdirToRemove {
            Self.cleanupEphemeralZshBootstrap(zdotdirToRemove)
        }
        source?.cancel()
        if pid > 0 {
            Self.reapChildProcess(pid: pid)
        }
    }

    private func scheduleOutputNotification() {
        stateLock.lock()
        if outputNotifyScheduled {
            stateLock.unlock()
            return
        }
        outputNotifyScheduled = true
        stateLock.unlock()

        // Coalesce high-throughput bursts (~8ms / 120Hz cadence) so Metal wakes cleanly without main-thread spam.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.outputNotifyScheduled = false
            let callback = self._onOutput
            self.stateLock.unlock()
            callback?()
        }
    }

    private static func reapChildProcess(pid: pid_t, attempt: Int = 0) {
        var status: Int32 = 0
        let res = Darwin.waitpid(pid, &status, WNOHANG)
        if res == pid || (res < 0 && errno == ECHILD) {
            return
        }
        // Short non-blocking fallback poll so zero zombie shells ever remain.
        guard attempt < 12 else {
            _ = Darwin.kill(-pid, SIGKILL)
            _ = Darwin.kill(pid, SIGKILL)
            DispatchQueue.global(qos: .utility).async {
                var finalStatus: Int32 = 0
                while true {
                    let r = Darwin.waitpid(pid, &finalStatus, 0)
                    if r == pid || (r < 0 && errno != EINTR) {
                        break
                    }
                }
            }
            return
        }
        if attempt == 6 {
            _ = Darwin.kill(-pid, SIGTERM)
            _ = Darwin.kill(pid, SIGTERM)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(60)) {
            reapChildProcess(pid: pid, attempt: attempt + 1)
        }
    }

    private static func resolveWorkingDirectory(_ requested: String) -> String {
        let expanded = (requested as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if !expanded.isEmpty,
           FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir),
           isDir.boolValue {
            return expanded
        }
        return NSHomeDirectory()
    }

    private static func resolveShellPath() -> String {
        if let envShell = ProcessInfo.processInfo.environment["SHELL"],
           !envShell.isEmpty,
           Darwin.access(envShell, X_OK) == 0 {
            return envShell
        }
        return "/bin/zsh"
    }

    private static func buildSanitizedEnvironment(cwd: String, zdotdirPath: String? = nil) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for key in Array(env.keys) where shouldScrubEnvKey(key) {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"
        env["PWD"] = cwd
        if let zdotdirPath, !zdotdirPath.isEmpty {
            if let origZdotdir = env["ZDOTDIR"], !origZdotdir.isEmpty {
                env["SUPERSPACE_ORIG_ZDOTDIR"] = origZdotdir
                env["SUPERSPACE_ORIG_ZDOTDIR_WAS_SET"] = "1"
            } else {
                env["SUPERSPACE_ORIG_ZDOTDIR"] = env["HOME"] ?? NSHomeDirectory()
                env["SUPERSPACE_ORIG_ZDOTDIR_WAS_SET"] = "0"
            }
            env["SUPERSPACE_ZDOTDIR"] = zdotdirPath
            env["ZDOTDIR"] = zdotdirPath
        }
        return env.map { "\($0.key)=\($0.value)" }
    }

    // MARK: - Ephemeral Non-Invasive Zsh `OSC 133` + `OSC 7` Bootstrap

    /// Creates an exclusively-owned `0700` temporary `ZDOTDIR` in `NSTemporaryDirectory()/superspace-zsh-<uuid>`
    /// using atomic `mkdir(2)` and `O_CREAT | O_EXCL | O_NOFOLLOW` `0600` file descriptors so symlinks/collisions
    /// are impossible. Never touches any file in `$HOME`.
    private static func createEphemeralZshBootstrap() -> URL? {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        var createdDirURL: URL? = nil
        for _ in 0..<4 {
            let candidate = tempRoot.appendingPathComponent("superspace-zsh-\(UUID().uuidString)", isDirectory: true)
            if Darwin.mkdir(candidate.path, 0o700) == 0 {
                createdDirURL = candidate
                break
            }
        }
        guard let dirURL = createdDirURL else { return nil }

        let files: [(name: String, content: String)] = [
            (".zshenv", Self.zshBootstrapEnvScript),
            (".zprofile", Self.zshBootstrapProfileScript),
            (".zshrc", Self.zshBootstrapRcScript),
            (".zlogin", Self.zshBootstrapLoginScript)
        ]
        for file in files {
            let fileURL = dirURL.appendingPathComponent(file.name, isDirectory: false)
            let fd = Darwin.open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                try? fm.removeItem(at: dirURL)
                return nil
            }
            let bytes = Array(file.content.utf8)
            var written = 0
            var writeOK = true
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while written < bytes.count {
                    let n = Darwin.write(fd, base.advanced(by: written), bytes.count - written)
                    if n <= 0 {
                        writeOK = false
                        break
                    }
                    written += n
                }
            }
            _ = Darwin.close(fd)
            if !writeOK {
                try? fm.removeItem(at: dirURL)
                return nil
            }
        }
        return dirURL
    }

    private static func cleanupEphemeralZshBootstrap(_ dirURL: URL) {
        let standardizedDir = dirURL.standardizedFileURL.path
        let standardizedTmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL.path
        guard dirURL.lastPathComponent.hasPrefix("superspace-zsh-"),
              standardizedDir.hasPrefix(standardizedTmp) else {
            return
        }
        try? FileManager.default.removeItem(at: dirURL)
    }

    private static let zshBootstrapEnvScript = """
    # Superspace ephemeral ZDOTDIR bootstrap (never touches user dotfiles)
    if [[ -n "${SUPERSPACE_ORIG_ZDOTDIR:-}" ]]; then
      if [[ "${SUPERSPACE_ORIG_ZDOTDIR_WAS_SET:-0}" == "1" ]]; then
        export ZDOTDIR="$SUPERSPACE_ORIG_ZDOTDIR"
      else
        unset ZDOTDIR
      fi
      if [[ -r "${SUPERSPACE_ORIG_ZDOTDIR}/.zshenv" ]]; then
        builtin source "${SUPERSPACE_ORIG_ZDOTDIR}/.zshenv"
      fi
      if (( ${+ZDOTDIR} )) && [[ -n "$ZDOTDIR" ]]; then
        SUPERSPACE_ORIG_ZDOTDIR="$ZDOTDIR"
        SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=1
      else
        SUPERSPACE_ORIG_ZDOTDIR="${HOME}"
        SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=0
      fi
      if [[ -o interactive && -n "${SUPERSPACE_ZDOTDIR:-}" ]]; then
        export ZDOTDIR="$SUPERSPACE_ZDOTDIR"
      fi
    fi
    """

    private static let zshBootstrapProfileScript = """
    if [[ "${SUPERSPACE_ORIG_ZDOTDIR_WAS_SET:-0}" == "1" ]]; then
      export ZDOTDIR="$SUPERSPACE_ORIG_ZDOTDIR"
    else
      unset ZDOTDIR
    fi
    if [[ -n "${SUPERSPACE_ORIG_ZDOTDIR:-}" && -r "${SUPERSPACE_ORIG_ZDOTDIR}/.zprofile" ]]; then
      builtin source "${SUPERSPACE_ORIG_ZDOTDIR}/.zprofile"
    fi
    if (( ${+ZDOTDIR} )) && [[ -n "$ZDOTDIR" ]]; then
      SUPERSPACE_ORIG_ZDOTDIR="$ZDOTDIR"
      SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=1
    else
      SUPERSPACE_ORIG_ZDOTDIR="${HOME}"
      SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=0
    fi
    if [[ -o interactive && -n "${SUPERSPACE_ZDOTDIR:-}" ]]; then
      export ZDOTDIR="$SUPERSPACE_ZDOTDIR"
    fi
    """

    private static let zshBootstrapRcScript = """
    if [[ "${SUPERSPACE_ORIG_ZDOTDIR_WAS_SET:-0}" == "1" ]]; then
      export ZDOTDIR="$SUPERSPACE_ORIG_ZDOTDIR"
    else
      unset ZDOTDIR
    fi
    if [[ -n "${SUPERSPACE_ORIG_ZDOTDIR:-}" && -r "${SUPERSPACE_ORIG_ZDOTDIR}/.zshrc" ]]; then
      builtin source "${SUPERSPACE_ORIG_ZDOTDIR}/.zshrc"
    fi
    if (( ${+ZDOTDIR} )) && [[ -n "$ZDOTDIR" ]]; then
      SUPERSPACE_ORIG_ZDOTDIR="$ZDOTDIR"
      SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=1
    else
      SUPERSPACE_ORIG_ZDOTDIR="${HOME}"
      SUPERSPACE_ORIG_ZDOTDIR_WAS_SET=0
    fi

    if [[ -o interactive && -z "${__SUPERSPACE_OSC133_LOADED:-}" ]]; then
      __SUPERSPACE_OSC133_LOADED=1
      __superspace_cmd_running=0

      __superspace_emit_osc7() {
        emulate -L zsh
        local LC_ALL=C
        local p="$PWD"
        local encoded=""
        if [[ "$p" == *[^a-zA-Z0-9/._~-]* ]]; then
          local i ch hex
          for (( i = 1; i <= ${#p}; i++ )); do
            ch="${p[i]}"
            case "$ch" in
              [a-zA-Z0-9/._~-]) encoded+="$ch" ;;
              *) builtin printf -v hex '%%%02X' "'$ch"; encoded+="$hex" ;;
            esac
          done
        else
          encoded="$p"
        fi
        builtin printf '\\e]7;file://%s%s\\a' "${HOST:-localhost}" "$encoded"
      }

      __superspace_precmd() {
        local last_status=$?
        emulate -L zsh
        if (( __superspace_cmd_running )); then
          builtin printf '\\e]133;D;%d\\a' "$last_status"
          __superspace_cmd_running=0
        fi
        __superspace_emit_osc7
        builtin printf '\\e]133;A\\a'
        local b_mark=$'\\e]133;B\\a'
        if [[ "${PS1:-}" != *"$b_mark"* ]]; then
          PS1="${PS1}%{${b_mark}%}"
        fi
      }

      __superspace_preexec() {
        __superspace_cmd_running=1
        builtin printf '\\e]133;C\\a'
      }

      autoload -Uz add-zsh-hook
      add-zsh-hook precmd __superspace_precmd
      add-zsh-hook preexec __superspace_preexec
    fi

    if [[ -o login && -n "${SUPERSPACE_ZDOTDIR:-}" ]]; then
      export ZDOTDIR="$SUPERSPACE_ZDOTDIR"
    else
      unset SUPERSPACE_ZDOTDIR SUPERSPACE_ORIG_ZDOTDIR SUPERSPACE_ORIG_ZDOTDIR_WAS_SET
    fi
    """

    private static let zshBootstrapLoginScript = """
    if [[ "${SUPERSPACE_ORIG_ZDOTDIR_WAS_SET:-0}" == "1" ]]; then
      export ZDOTDIR="$SUPERSPACE_ORIG_ZDOTDIR"
    else
      unset ZDOTDIR
    fi
    if [[ -n "${SUPERSPACE_ORIG_ZDOTDIR:-}" && -r "${SUPERSPACE_ORIG_ZDOTDIR}/.zlogin" ]]; then
      builtin source "${SUPERSPACE_ORIG_ZDOTDIR}/.zlogin"
    fi
    unset SUPERSPACE_ZDOTDIR SUPERSPACE_ORIG_ZDOTDIR SUPERSPACE_ORIG_ZDOTDIR_WAS_SET
    """
}
