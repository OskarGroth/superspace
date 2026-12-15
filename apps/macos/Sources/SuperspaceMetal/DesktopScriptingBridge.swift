import Foundation
import AppKit
import SuperspaceCore

/// Structured result produced by an allowlisted Tier-0 read-only AppleEvents query.
struct DesktopScriptingExecutionResult: Sendable {
    let op: DesktopScriptingOp
    let bundleId: String
    let items: [String]
    let truncated: Bool
    let jsonString: String

    var wireDictionary: [String: Any] {
        [
            "op": op.rawValue,
            "bundleId": bundleId,
            "items": items,
            "truncated": truncated
        ]
    }
}

/// Strictly allowlisted Tier-0 read-only AppleEvents bridge.
///
/// Security invariants:
/// - Executes ONLY 4 hardcoded read-only `NSAppleScript` templates — ZERO dynamic string interpolation.
/// - Validated fail-closed via `DesktopScriptingAllowlist.validate(op:grantedBundleId:)` and `DesktopTargetDenylist`.
/// - Enforces `IsSecureEventInputEnabled()` before and after execution.
/// - Runs on a dedicated background queue with a hard timeout and strictly bounded output size.
final class DesktopScriptingBridge: @unchecked Sendable {
    static let defaultTimeoutSec: TimeInterval = 5.0
    static let maxOutputChars: Int = 8_192
    static let maxItems: Int = 50

    private let queue = DispatchQueue(label: "dev.superspace.desktop-scripting", qos: .userInitiated)

    // Hardcoded read-only AppleScript templates (ZERO dynamic interpolation).
    private static let templates: [DesktopScriptingOp: String] = [
        .finderSelection: """
            tell application "Finder"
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
            tell application "Safari"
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
            tell application "Notes"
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
            tell application "Calendar"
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

    /// Executes one strictly allowlisted read-only scripting operation with timeout and bounded output.
    func execute(
        op rawOp: String?,
        grantedBundleId: String?,
        pid: Int32,
        timeoutSec: TimeInterval = DesktopScriptingBridge.defaultTimeoutSec
    ) async throws -> DesktopScriptingExecutionResult {
        try DesktopAXInspector.assertNotSecureInput()

        // Cross-check live process bundle ID when available so a caller cannot spoof a bundleId for another PID.
        let running = NSRunningApplication(processIdentifier: pid)
        let liveBundle = running?.bundleIdentifier
        let effectiveBundle = liveBundle ?? grantedBundleId
        if let liveBundle, let grantedBundleId,
           !grantedBundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           liveBundle.lowercased() != grantedBundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            throw DesktopAXError(
                status: 403,
                code: "scripting_bundle_mismatch",
                message: "Live process bundleId (\(liveBundle)) does not match granted bundleId (\(grantedBundleId))."
            )
        }

        _ = try DesktopAXInspector.validateTargetAllowed(
            pid: pid,
            bundleId: effectiveBundle,
            appName: running?.localizedName
        )

        let allowedOp: DesktopScriptingOp
        switch DesktopScriptingAllowlist.validate(op: rawOp, grantedBundleId: effectiveBundle) {
        case .allowed(let op):
            allowedOp = op
        case .rejected(let code, let message):
            let status = (code == "target_denied" || code == "scripting_op_denied" || code == "scripting_bundle_mismatch") ? 403 : 400
            throw DesktopAXError(status: status, code: code, message: message)
        }

        guard let source = Self.templates[allowedOp] else {
            throw DesktopAXError(status: 403, code: "scripting_op_denied", message: "No allowlisted script template for \(allowedOp.rawValue).")
        }

        let boundedTimeout = max(0.5, min(10.0, timeoutSec))
        let rawOutput = try await runScriptWithTimeout(source: source, timeoutSec: boundedTimeout)

        try DesktopAXInspector.assertNotSecureInput()

        let (items, truncated) = Self.parseBoundedItems(rawOutput)
        let jsonObj: [String: Any] = [
            "op": allowedOp.rawValue,
            "bundleId": allowedOp.requiredBundleId,
            "items": items,
            "truncated": truncated
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: jsonObj, options: [.sortedKeys])) ?? Data("{}".utf8)
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"

        return DesktopScriptingExecutionResult(
            op: allowedOp,
            bundleId: allowedOp.requiredBundleId,
            items: items,
            truncated: truncated,
            jsonString: jsonString
        )
    }

    private final class OneShotStringContinuation: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String, Error>?

        init(_ continuation: CheckedContinuation<String, Error>) {
            self.continuation = continuation
        }

        func finish(_ result: Result<String, Error>) {
            let cont: CheckedContinuation<String, Error>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(with: result)
        }
    }

    private func runScriptWithTimeout(source: String, timeoutSec: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let box = OneShotStringContinuation(continuation)

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSec) {
                box.finish(.failure(DesktopAXError(
                    status: 408,
                    code: "scripting_timeout",
                    message: "Allowlisted AppleEvents query timed out after \(Int(timeoutSec.rounded()))s."
                )))
            }

            queue.async {
                guard let script = NSAppleScript(source: source) else {
                    box.finish(.failure(DesktopAXError(
                        status: 500,
                        code: "scripting_compile_failed",
                        message: "Failed to compile allowlisted AppleScript template."
                    )))
                    return
                }
                var errorInfo: NSDictionary?
                let descriptor = script.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let errNum = (errorInfo[NSAppleScript.errorNumber] as? Int) ?? 0
                    let errMsg = (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorMessage] as? String)
                        ?? "AppleEvents execution failed."
                    // -1743 is macOS Automation TCC permission denied (`errAEEventNotPermitted`)
                    if errNum == -1743 {
                        box.finish(.failure(DesktopAXError(
                            status: 403,
                            code: "automation_denied",
                            message: "macOS Automation permission denied for target app (\(errMsg))."
                        )))
                    } else {
                        box.finish(.failure(DesktopAXError(
                            status: 502,
                            code: "scripting_failed",
                            message: errMsg
                        )))
                    }
                    return
                }
                let text = descriptor.stringValue ?? ""
                box.finish(.success(text))
            }
        }
    }

    private static func parseBoundedItems(_ raw: String) -> (items: [String], truncated: Bool) {
        var truncated = false
        var working = raw
        if working.count > maxOutputChars {
            working = String(working.prefix(maxOutputChars))
            truncated = true
        }
        let rawLines = working
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if rawLines.count > maxItems {
            truncated = true
            return (Array(rawLines.prefix(maxItems)), truncated)
        }
        return (rawLines, truncated)
    }
}
