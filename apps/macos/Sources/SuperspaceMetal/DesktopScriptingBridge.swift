import Foundation
import AppKit
import SuperspaceCore

/// Structured result produced by an allowlisted Tier-0 read-only AppleEvents query.
struct DesktopScriptingExecutionResult: Sendable {
    let op: DesktopScriptingOp
    let bundleId: String
    let output: DesktopScriptingOutput
}

/// Strictly allowlisted Tier-0 read-only AppleEvents bridge.
///
/// Security invariants:
/// - Executes ONLY 4 hardcoded read-only templates addressing target apps strictly by bundle ID
///   (`tell application id "..."`) — ZERO dynamic string interpolation and ZERO shell invocation.
/// - Requires live `NSRunningApplication(processIdentifier: pid)?.bundleIdentifier` to exist and
///   match the exact allowlisted bundle ID (NEVER falls back to caller-supplied `bundleId`).
/// - Runs via cancellable `/usr/bin/osascript` `Process` (`-e <template>`), revalidating emergency
///   stop/revocation right before launch and immediately calling `process.terminate()` on timeout
///   or cancellation so expired queries can never run late.
/// - Enforces `IsSecureEventInputEnabled()` before and after execution and bounds output size.
final class DesktopScriptingBridge: @unchecked Sendable {
    static let defaultTimeoutSec: TimeInterval = 5.0
    static let maxOutputBytes: Int = 64 * 1024

    // Hardcoded read-only AppleScript templates addressing apps strictly by bundle ID (ZERO interpolation).
    private static let templates: [DesktopScriptingOp: String] = [
        .finderSelection: """
            tell application id "com.apple.finder"
                set sel to selection
                set outLines to {}
                set maxCount to 50
                set idx to 0
                repeat with itemRef in sel
                    set idx to idx + 1
                    if idx > maxCount then exit repeat
                    try
                        set end of outLines to POSIX path of (itemRef as alias)
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """,
        .safariCurrentTab: """
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then
                    return ""
                end if
                set t to current tab of front window
                set tabName to ""
                set tabUrl to ""
                try
                    set tabName to name of t as text
                end try
                try
                    set tabUrl to URL of t as text
                end try
                return tabName & tab & tabUrl
            end tell
            """,
        .notesList: """
            tell application id "com.apple.Notes"
                set outLines to {}
                set allNotes to notes
                set maxCount to 50
                set idx to 0
                repeat with n in allNotes
                    set idx to idx + 1
                    if idx > maxCount then exit repeat
                    try
                        set end of outLines to (name of n as text)
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """,
        .calendarToday: """
            set nowDate to current date
            set startOfDay to nowDate - (time of nowDate)
            set endOfDay to startOfDay + (24 * 60 * 60)
            tell application id "com.apple.iCal"
                set outLines to {}
                set maxCount to 50
                set idx to 0
                repeat with cal in calendars
                    if idx >= maxCount then exit repeat
                    try
                        set evs to (every event of cal whose start date >= startOfDay and start date < endOfDay)
                        repeat with ev in evs
                            set idx to idx + 1
                            if idx > maxCount then exit repeat
                            set evSummary to ""
                            set evStart to ""
                            try
                                set evSummary to summary of ev as text
                            end try
                            try
                                set evStart to (start date of ev as string)
                            end try
                            set end of outLines to evStart & " — " & evSummary
                        end repeat
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
    ]

    /// Executes one strictly allowlisted read-only scripting operation with live PID identity
    /// verification, hard timeout, and immediate process termination on cancellation/emergency stop.
    func execute(
        op rawOp: String?,
        grantedBundleId: String?,
        pid: Int32,
        timeoutSec: TimeInterval = DesktopScriptingBridge.defaultTimeoutSec,
        checkStillAllowed: @escaping @Sendable () throws -> Void = {}
    ) async throws -> DesktopScriptingExecutionResult {
        try checkStillAllowed()
        try DesktopAXInspector.assertNotSecureInput()

        // Strictly require a live, non-terminated process whose actual bundleIdentifier is verifiable!
        // NEVER fall back to caller-supplied `grantedBundleId` if live identity cannot be verified.
        guard let running = NSRunningApplication(processIdentifier: pid),
              !running.isTerminated,
              let liveBundle = running.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !liveBundle.isEmpty else {
            throw DesktopAXError(
                status: 403,
                code: "scripting_identity_unverified",
                message: "Cannot verify live process bundleId for PID \(pid)."
            )
        }

        if let callerBundle = grantedBundleId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !callerBundle.isEmpty,
           liveBundle.lowercased() != callerBundle.lowercased() {
            throw DesktopAXError(
                status: 403,
                code: "scripting_bundle_mismatch",
                message: "Live process bundleId (\(liveBundle)) does not match granted bundleId (\(callerBundle))."
            )
        }

        _ = try DesktopAXInspector.validateTargetAllowed(
            pid: pid,
            bundleId: liveBundle,
            appName: running.localizedName
        )

        let allowedOp: DesktopScriptingOp
        switch DesktopScriptingAllowlist.validate(op: rawOp, grantedBundleId: liveBundle) {
        case .allowed(let op):
            allowedOp = op
        case .rejected(let code, let message):
            let status = (code == "target_denied" || code == "scripting_op_denied" || code == "scripting_bundle_mismatch") ? 403 : 400
            throw DesktopAXError(status: status, code: code, message: message)
        }

        guard let source = Self.templates[allowedOp] else {
            throw DesktopAXError(
                status: 403,
                code: "scripting_op_denied",
                message: "No allowlisted script template for \(allowedOp.rawValue)."
            )
        }

        let boundedTimeout = max(0.5, min(10.0, timeoutSec))
        let rawStdout = try await runOsascriptCancellably(
            source: source,
            timeoutSec: boundedTimeout,
            checkStillAllowed: checkStillAllowed
        )

        try checkStillAllowed()
        try DesktopAXInspector.assertNotSecureInput()

        let formatted = DesktopScriptingAllowlist.formatBoundedOutput(op: allowedOp, rawStdout: rawStdout)
        return DesktopScriptingExecutionResult(
            op: allowedOp,
            bundleId: allowedOp.requiredBundleId,
            output: formatted
        )
    }

    // MARK: - Cancellable `/usr/bin/osascript` Subprocess Runner

    private final class ProcessCancellationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled: Bool = false

        /// Atomically checks `cancelled`, stores `process`, and calls `process.run()` under `lock`
        /// so `terminateNow()` can NEVER race between cancellation check and process launch.
        func launchIfNotCancelled(_ process: Process) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled {
                return false
            }
            self.process = process
            do {
                try process.run()
            } catch {
                self.process = nil
                throw error
            }
            return true
        }

        func terminateNow() {
            let proc: Process? = lock.withLock {
                cancelled = true
                let p = process
                process = nil
                return p
            }
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }

        func clear() {
            lock.withLock {
                process = nil
            }
        }
    }

    private final class BoundedPipeAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer = Data()
        private let maxBytes: Int

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
        }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.withLock {
                let remaining = maxBytes - buffer.count
                guard remaining > 0 else { return }
                if chunk.count <= remaining {
                    buffer.append(chunk)
                } else {
                    buffer.append(chunk.prefix(remaining))
                }
            }
        }

        func snapshotString() -> String {
            let data = lock.withLock { buffer }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func runOsascriptCancellably(
        source: String,
        timeoutSec: TimeInterval,
        checkStillAllowed: @escaping @Sendable () throws -> Void
    ) async throws -> String {
        // Revalidate stop/revocation and Secure Event Input immediately BEFORE launching process!
        try checkStillAllowed()
        try DesktopAXInspector.assertNotSecureInput()

        let cancelBox = ProcessCancellationBox()
        let stdoutAcc = BoundedPipeAccumulator(maxBytes: Self.maxOutputBytes)
        let stderrAcc = BoundedPipeAccumulator(maxBytes: 8_192)

        return try await withTaskCancellationHandler {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            // Direct argv passing (-e <template>) with ZERO shell invocation.
            process.arguments = ["-e", source]
            process.standardInput = FileHandle.nullDevice

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    stdoutAcc.append(data)
                }
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    stderrAcc.append(data)
                }
            }

            defer {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                try? stdoutPipe.fileHandleForReading.close()
                try? stderrPipe.fileHandleForReading.close()
                cancelBox.clear()
            }

            // Final check immediately prior to atomic launch under lock.
            try checkStillAllowed()
            try DesktopAXInspector.assertNotSecureInput()

            let launched: Bool
            do {
                launched = try cancelBox.launchIfNotCancelled(process)
            } catch {
                throw DesktopAXError(
                    status: 502,
                    code: "scripting_launch_failed",
                    message: "Failed to launch /usr/bin/osascript: \(error.localizedDescription)"
                )
            }
            guard launched else {
                throw DesktopAXError(status: 409, code: "emergency_stopped", message: "Scripting query cancelled before launch.")
            }

            let deadline = ProcessInfo.processInfo.systemUptime + timeoutSec
            while process.isRunning {
                do {
                    try checkStillAllowed()
                    try DesktopAXInspector.assertNotSecureInput()
                } catch {
                    cancelBox.terminateNow()
                    throw error
                }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    cancelBox.terminateNow()
                    throw DesktopAXError(
                        status: 408,
                        code: "scripting_timeout",
                        message: "Allowlisted AppleEvents query timed out after \(Int(timeoutSec.rounded()))s."
                    )
                }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }

            // Drain any final buffered bytes after exit.
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            if let tailOut = try? stdoutPipe.fileHandleForReading.readToEnd() {
                stdoutAcc.append(tailOut)
            }
            if let tailErr = try? stderrPipe.fileHandleForReading.readToEnd() {
                stderrAcc.append(tailErr)
            }

            try checkStillAllowed()
            try DesktopAXInspector.assertNotSecureInput()

            guard process.terminationStatus == 0 else {
                let errText = stderrAcc.snapshotString().trimmingCharacters(in: .whitespacesAndNewlines)
                if errText.contains("-1743") || errText.localizedCaseInsensitiveContains("not authorized to send apple events") {
                    throw DesktopAXError(
                        status: 403,
                        code: "automation_denied",
                        message: "macOS Automation permission denied for target app (\(errText))."
                    )
                }
                throw DesktopAXError(
                    status: 502,
                    code: "scripting_failed",
                    message: errText.isEmpty ? "osascript exited with status \(process.terminationStatus)." : errText
                )
            }

            return stdoutAcc.snapshotString()
        } onCancel: {
            cancelBox.terminateNow()
        }
    }
}
