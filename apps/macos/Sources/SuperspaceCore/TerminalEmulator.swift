import Foundation
import simd

// MARK: - Terminal Cell & Snapshot Types

/// Single character cell in the GPU terminal grid.
public struct TermCell: Equatable, Sendable {
    public static let defaultFg = SIMD4<Float>(0.88, 0.90, 0.93, 1.0)
    public static let defaultBg = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)

    public var char: String
    public var fg: SIMD4<Float>
    public var bg: SIMD4<Float>
    public var bold: Bool
    public var dim: Bool
    public var inverse: Bool
    public var underline: Bool
    public var isContinuation: Bool

    public init(
        char: String = " ",
        fg: SIMD4<Float> = TermCell.defaultFg,
        bg: SIMD4<Float> = TermCell.defaultBg,
        bold: Bool = false,
        dim: Bool = false,
        inverse: Bool = false,
        underline: Bool = false,
        isContinuation: Bool = false
    ) {
        self.char = char
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.inverse = inverse
        self.underline = underline
        self.isContinuation = isContinuation
    }
}

public typealias TerminalCell = TermCell

/// Semantic command block tracked via FinalTerm / Ghostty `OSC 133` prompt markers
/// and enriched with the latest `OSC 7` working directory.
public struct TerminalCommandBlock: Equatable, Sendable {
    /// Monotonic identifier unique within the emulator lifetime.
    public let id: UInt64
    /// Absolute row index where `OSC 133;A` (prompt start) arrived.
    public let promptAbsRow: Int
    /// Absolute row index where `OSC 133;B` (user command input start) arrived.
    public var commandAbsRow: Int?
    /// Absolute row index where `OSC 133;C` (command execution / output start) arrived.
    public var outputAbsRow: Int?
    /// Absolute row index where `OSC 133;D[;exitCode]` (command completion) arrived.
    public var endAbsRow: Int?
    /// Exclusive column index where `OSC 133;D` arrived (> 0 means `endAbsRow` contains trailing output).
    public var endCol: Int
    /// Exit status reported by `OSC 133;D;<code>`, or `nil` while running / omitted.
    public var exitCode: Int?
    /// Working directory captured from the latest `OSC 7;file://...` sequence.
    public var cwd: String?
    /// Plain command text extracted between `commandAbsRow` (or `promptAbsRow`) and `outputAbsRow`.
    public var commandText: String

    public init(
        id: UInt64,
        promptAbsRow: Int,
        commandAbsRow: Int? = nil,
        outputAbsRow: Int? = nil,
        endAbsRow: Int? = nil,
        endCol: Int = 0,
        exitCode: Int? = nil,
        cwd: String? = nil,
        commandText: String = ""
    ) {
        self.id = id
        self.promptAbsRow = promptAbsRow
        self.commandAbsRow = commandAbsRow
        self.outputAbsRow = outputAbsRow
        self.endAbsRow = endAbsRow
        self.endCol = endCol
        self.exitCode = exitCode
        self.cwd = cwd
        self.commandText = commandText
    }
}

/// Immutable thread-safe snapshot of the terminal state for 120Hz Metal rendering.
public struct TerminalSnapshot: Sendable {
    public let cols: Int
    public let rows: Int
    /// Combined scrollback lines followed by active screen lines.
    public let lines: [[TermCell]]
    /// Cursor row relative to the active screen (`0 ..< rows`).
    public let cursorRow: Int
    /// Cursor column (`0 ..< cols`).
    public let cursorCol: Int
    public let cursorVisible: Bool
    public let title: String
    /// Number of scrollback lines preceding the active screen in `lines`.
    public let scrollbackCount: Int
    /// Monotonic absolute row index corresponding to `lines[0]`.
    public let baseAbsRow: Int
    /// Semantic `OSC 133` command blocks retained for the primary screen (empty in alternate screen).
    public let commandBlocks: [TerminalCommandBlock]
    /// Latest `OSC 7` working directory reported by the shell, if any.
    public let currentWorkingDirectory: String?

    public init(
        cols: Int,
        rows: Int,
        lines: [[TermCell]],
        cursorRow: Int,
        cursorCol: Int,
        cursorVisible: Bool,
        title: String,
        scrollbackCount: Int,
        baseAbsRow: Int = 0,
        commandBlocks: [TerminalCommandBlock] = [],
        currentWorkingDirectory: String? = nil
    ) {
        self.cols = cols
        self.rows = rows
        self.lines = lines
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorVisible = cursorVisible
        self.title = title
        self.scrollbackCount = scrollbackCount
        self.baseAbsRow = baseAbsRow
        self.commandBlocks = commandBlocks
        self.currentWorkingDirectory = currentWorkingDirectory
    }
}

// MARK: - Bounded Ring Scrollback

private struct ScrollbackRing {
    private var storage: [[TermCell]]
    private var head: Int = 0
    private(set) var count: Int = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(0, capacity)
        self.storage = []
        self.storage.reserveCapacity(self.capacity)
    }

    /// Appends a line into the bounded scrollback ring.
    /// Returns `true` if an oldest line was evicted (including when `capacity == 0`).
    @discardableResult
    mutating func append(_ line: [TermCell]) -> Bool {
        guard capacity > 0 else { return true }
        if storage.count < capacity {
            storage.append(line)
            count = storage.count
            return false
        } else {
            storage[head] = line
            head = (head + 1) % capacity
            count = capacity
            return true
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        head = 0
        count = 0
    }

    func line(at index: Int) -> [TermCell] {
        guard index >= 0 && index < count else { return [] }
        if storage.count < capacity {
            return storage[index]
        }
        return storage[(head + index) % capacity]
    }

    func allLines() -> [[TermCell]] {
        guard count > 0 else { return [] }
        if storage.count < capacity || head == 0 {
            return Array(storage.prefix(count))
        }
        var out: [[TermCell]] = []
        out.reserveCapacity(count)
        out.append(contentsOf: storage[head..<capacity])
        out.append(contentsOf: storage[0..<head])
        return out
    }
}

// MARK: - VT100 / xterm-256color / 24-bit TrueColor Emulator

/// Native VT100 / xterm-256color / 24-bit TrueColor terminal emulator.
/// Thread-safe via `NSLock`; designed for both local `forkpty` streams and remote host output.
public final class TerminalEmulator: @unchecked Sendable {
    private enum ParserState {
        case ground
        case escape
        case escapeIntermediate
        case csiParam
        case oscString
        case oscEsc
        case ignoredString
        case ignoredStringEsc
    }

    private struct SGRStyle {
        var fg: SIMD4<Float> = TermCell.defaultFg
        var bg: SIMD4<Float> = TermCell.defaultBg
        var bold: Bool = false
        var dim: Bool = false
        var inverse: Bool = false
        var underline: Bool = false

        mutating func reset() {
            fg = TermCell.defaultFg
            bg = TermCell.defaultBg
            bold = false
            dim = false
            inverse = false
            underline = false
        }

        func makeCell(_ char: String = " ", isContinuation: Bool = false) -> TermCell {
            TermCell(
                char: char,
                fg: fg,
                bg: bg,
                bold: bold,
                dim: dim,
                inverse: inverse,
                underline: underline,
                isContinuation: isContinuation
            )
        }
    }

    private struct SavedCursor {
        var row: Int = 0
        var col: Int = 0
        var style: SGRStyle = SGRStyle()
        var pendingWrap: Bool = false
    }

    private struct SavedScreenState {
        var screen: [[TermCell]]
        var cursorRow: Int
        var cursorCol: Int
        var pendingWrap: Bool
        var style: SGRStyle
        var scrollTop: Int
        var scrollBottom: Int
        var savedCursor: SavedCursor
    }

    private struct BlockColumnSpan {
        var commandStartCol: Int?
        var outputStartCol: Int = 0
        var endCol: Int = 0
    }

    private static let maxRetainedCommandBlocks = 100

    private let lock = NSLock()

    private var cols: Int
    private var rows: Int
    private var screen: [[TermCell]]
    private var scrollback: ScrollbackRing
    /// Monotonic count of lines evicted from the front of `scrollback` so `absRow` stays O(1) and invariant.
    private var totalScrolledOffLines: Int = 0
    private var nextCommandBlockId: UInt64 = 1
    private var commandBlocksStorage: [TerminalCommandBlock] = []
    private var blockColMetadata: [UInt64: BlockColumnSpan] = [:]
    private var currentWorkingDirectoryState: String? = nil

    private var cursorRow: Int = 0
    private var cursorCol: Int = 0
    private var cursorVisible: Bool = true
    private var pendingWrap: Bool = false

    private var scrollTop: Int = 0
    private var scrollBottom: Int

    private var style = SGRStyle()
    private var savedCursor = SavedCursor()
    private var savedPrimary: SavedScreenState?
    private var isAlternateScreen: Bool = false

    private var windowTitle: String = ""

    // Parser state
    private var parserState: ParserState = .ground
    private var csiPrivatePrefix: UInt8 = 0
    private var csiBuffer: [UInt8] = []
    private var oscBuffer: [UInt8] = []

    // Streaming UTF-8 decoder state
    private var utf8Buffer: [UInt8] = []
    private var utf8ExpectedLength: Int = 0

    // Quiet obsidian 16-color ANSI palette (Ghostty/Nordic-inspired, zero garish neon)
    private static let ansi16Palette: [SIMD4<Float>] = [
        // 0..7 Normal
        SIMD4<Float>(0.14, 0.16, 0.20, 1.0), // 0 Black
        SIMD4<Float>(0.84, 0.44, 0.46, 1.0), // 1 Red
        SIMD4<Float>(0.52, 0.77, 0.62, 1.0), // 2 Green
        SIMD4<Float>(0.86, 0.74, 0.52, 1.0), // 3 Yellow
        SIMD4<Float>(0.50, 0.70, 0.92, 1.0), // 4 Blue
        SIMD4<Float>(0.73, 0.60, 0.85, 1.0), // 5 Magenta
        SIMD4<Float>(0.48, 0.78, 0.82, 1.0), // 6 Cyan
        SIMD4<Float>(0.82, 0.85, 0.89, 1.0), // 7 White
        // 8..15 Bright
        SIMD4<Float>(0.45, 0.49, 0.56, 1.0), // 8 Bright Black (Gray)
        SIMD4<Float>(0.92, 0.54, 0.56, 1.0), // 9 Bright Red
        SIMD4<Float>(0.62, 0.86, 0.70, 1.0), // 10 Bright Green
        SIMD4<Float>(0.94, 0.83, 0.60, 1.0), // 11 Bright Yellow
        SIMD4<Float>(0.62, 0.80, 0.98, 1.0), // 12 Bright Blue
        SIMD4<Float>(0.82, 0.70, 0.93, 1.0), // 13 Bright Magenta
        SIMD4<Float>(0.58, 0.87, 0.90, 1.0), // 14 Bright Cyan
        SIMD4<Float>(0.95, 0.96, 0.98, 1.0), // 15 Bright White
    ]

    public init(cols: Int = 96, rows: Int = 32, maxScrollback: Int = 1000) {
        let clampedCols = max(1, cols)
        let clampedRows = max(1, rows)
        self.cols = clampedCols
        self.rows = clampedRows
        self.scrollBottom = clampedRows - 1
        self.scrollback = ScrollbackRing(capacity: max(0, maxScrollback))
        self.screen = (0..<clampedRows).map { _ in
            Array(repeating: TermCell(), count: clampedCols)
        }
        self.csiBuffer.reserveCapacity(64)
        self.oscBuffer.reserveCapacity(128)
        self.utf8Buffer.reserveCapacity(4)
    }

    public var title: String {
        lock.lock()
        defer { lock.unlock() }
        return windowTitle
    }

    public var currentWorkingDirectory: String? {
        lock.lock()
        defer { lock.unlock() }
        return currentWorkingDirectoryState
    }

    public var commandBlocks: [TerminalCommandBlock] {
        lock.lock()
        defer { lock.unlock() }
        return isAlternateScreen ? [] : commandBlocksStorage
    }

    public var gridSize: (cols: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (cols, rows)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    public func resize(cols newCols: Int, rows newRows: Int) {
        lock.lock()
        defer { lock.unlock() }

        let targetCols = max(1, newCols)
        let targetRows = max(1, newRows)
        if targetCols == cols && targetRows == rows { return }

        screen = resizeBufferLocked(
            screen,
            newCols: targetCols,
            newRows: targetRows,
            pushToScrollback: !isAlternateScreen,
            cursorRow: &cursorRow
        )

        if var saved = savedPrimary {
            // Preserve primary-screen scrollback & monotonic absRow accounting even when resizing on alt-screen.
            saved.screen = resizeBufferLocked(
                saved.screen,
                newCols: targetCols,
                newRows: targetRows,
                pushToScrollback: true,
                cursorRow: &saved.cursorRow
            )
            saved.cursorRow = min(max(0, saved.cursorRow), targetRows - 1)
            saved.cursorCol = min(max(0, saved.cursorCol), targetCols - 1)
            saved.scrollTop = 0
            saved.scrollBottom = targetRows - 1
            savedPrimary = saved
        }

        cols = targetCols
        rows = targetRows
        scrollTop = 0
        scrollBottom = targetRows - 1
        cursorRow = min(max(0, cursorRow), targetRows - 1)
        cursorCol = min(max(0, cursorCol), targetCols - 1)
        pendingWrap = false
    }

    public func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self)
            feed(ptr)
        }
    }

    public func feed(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        for byte in bytes {
            processByteLocked(byte)
        }
    }

    public func snapshot() -> TerminalSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let sbLines = isAlternateScreen ? [] : scrollback.allLines()
        var combined: [[TermCell]] = []
        combined.reserveCapacity(sbLines.count + screen.count)
        combined.append(contentsOf: sbLines)
        combined.append(contentsOf: screen)

        return TerminalSnapshot(
            cols: cols,
            rows: rows,
            lines: combined,
            cursorRow: cursorRow,
            cursorCol: cursorCol,
            cursorVisible: cursorVisible,
            title: windowTitle,
            scrollbackCount: sbLines.count,
            baseAbsRow: isAlternateScreen ? 0 : totalScrolledOffLines,
            commandBlocks: isAlternateScreen ? [] : commandBlocksStorage,
            currentWorkingDirectory: currentWorkingDirectoryState
        )
    }

    /// Extracts trimmed plain text between `outputAbsRow` and `endAbsRow` for a semantic `OSC 133` block,
    /// stripping trailing whitespace and capping to the trailing `maxLines` lines.
    public func extractCommandOutput(blockId: UInt64, maxLines: Int = 120) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return extractCommandOutputLocked(blockId: blockId, maxLines: maxLines)
    }

    /// Computes the target `terminalScrollLines` offset to jump to the previous (`direction < 0`, `⌘↑`)
    /// or next (`direction > 0`, `⌘↓`) semantic `OSC 133` prompt relative to `fromCurrentScrollLines`.
    public func adjacentPromptScrollOffset(fromCurrentScrollLines: Int, direction: Int) -> Int? {
        guard direction != 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }

        guard !isAlternateScreen, !commandBlocksStorage.isEmpty else { return nil }
        let sbCount = scrollback.count
        guard sbCount > 0 else { return nil }

        let clampedCurrent = max(0, min(sbCount, fromCurrentScrollLines))
        let screenTopAbsRow = totalScrolledOffLines + sbCount
        let oldestRetained = totalScrolledOffLines

        var best: Int? = nil
        for block in commandBlocksStorage {
            guard block.promptAbsRow >= oldestRetained else { continue }
            let targetScroll = max(0, min(sbCount, screenTopAbsRow - block.promptAbsRow))
            if direction < 0 {
                // Previous (older) prompt -> strictly larger scrollLines, closest to current
                if targetScroll > clampedCurrent {
                    if let existing = best {
                        if targetScroll < existing { best = targetScroll }
                    } else {
                        best = targetScroll
                    }
                }
            } else {
                // Next (newer) prompt -> strictly smaller scrollLines, closest to current
                if targetScroll < clampedCurrent {
                    if let existing = best {
                        if targetScroll > existing { best = targetScroll }
                    } else {
                        best = targetScroll
                    }
                }
            }
        }
        return best
    }

    /// Formats a concise fenced Markdown draft for the Sky Capsule composer (`Ask agent`),
    /// containing the command, exit code, optional working directory, and bounded output tail (`<= 80` lines / `4,000` chars).
    public func formatAskAgentDraft(blockId: UInt64) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard !isAlternateScreen,
              let block = commandBlocksStorage.first(where: { $0.id == blockId }) else {
            return nil
        }

        let maxOutputLines = 80
        let maxOutputChars = 4_000
        let rawOutput = extractCommandOutputLocked(blockId: blockId, maxLines: maxOutputLines) ?? ""
        let boundedOutput: String
        if rawOutput.count > maxOutputChars {
            let tail = String(rawOutput.suffix(maxOutputChars - 2))
            if let firstNL = tail.firstIndex(of: "\n"),
               tail.distance(from: tail.startIndex, to: firstNL) < 200 {
                boundedOutput = "…\n" + String(tail[tail.index(after: firstNL)...])
            } else {
                boundedOutput = "…" + String(rawOutput.suffix(maxOutputChars - 1))
            }
        } else {
            boundedOutput = rawOutput
        }

        var headerParts: [String] = ["Terminal command"]
        if let code = block.exitCode {
            headerParts.append("(exit \(code))")
        } else if block.outputAbsRow != nil {
            headerParts.append("(running)")
        }
        if let cwd = block.cwd, !cwd.isEmpty {
            headerParts.append("in \(Self.safeMarkdownInlineCode(cwd))")
        }

        var sections: [String] = [headerParts.joined(separator: " ") + ":"]
        let cmd = block.commandText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cmd.isEmpty {
            let cmdFence = Self.safeMarkdownFence(for: cmd)
            sections.append("\(cmdFence)sh\n\(cmd)\n\(cmdFence)")
        }
        if !boundedOutput.isEmpty {
            let outFence = Self.safeMarkdownFence(for: boundedOutput)
            sections.append("\(outFence)text\n\(boundedOutput)\n\(outFence)")
        }
        return sections.joined(separator: "\n\n")
    }

    /// Extracts trimmed plain text for rows `[startRow ... endRow]` across scrollback + active screen.
    public func plainText(startRow: Int, endRow: Int) -> String {
        lock.lock()
        defer { lock.unlock() }

        let sbCount = isAlternateScreen ? 0 : scrollback.count
        let total = sbCount + screen.count
        guard total > 0 else { return "" }

        let lo = max(0, min(startRow, endRow))
        let hi = min(total - 1, max(startRow, endRow))
        guard lo <= hi else { return "" }

        var outputLines: [String] = []
        outputLines.reserveCapacity(hi - lo + 1)

        for idx in lo...hi {
            let rowCells: [TermCell]
            if idx < sbCount {
                rowCells = scrollback.line(at: idx)
            } else {
                rowCells = screen[idx - sbCount]
            }
            var lineStr = ""
            lineStr.reserveCapacity(rowCells.count)
            for cell in rowCells {
                if cell.isContinuation { continue }
                lineStr.append(cell.char)
            }
            while lineStr.last == " " {
                lineStr.removeLast()
            }
            outputLines.append(lineStr)
        }
        return outputLines.joined(separator: "\n")
    }

    // MARK: - Private Resize & Reset Helpers

    private func resetLocked() {
        isAlternateScreen = false
        savedPrimary = nil
        style.reset()
        savedCursor = SavedCursor()
        cursorRow = 0
        cursorCol = 0
        cursorVisible = true
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
        scrollback.removeAll()
        totalScrolledOffLines = 0
        commandBlocksStorage.removeAll(keepingCapacity: true)
        blockColMetadata.removeAll(keepingCapacity: true)
        currentWorkingDirectoryState = nil
        screen = (0..<rows).map { _ in blankRowLocked() }
        windowTitle = ""
        parserState = .ground
        csiPrivatePrefix = 0
        csiBuffer.removeAll(keepingCapacity: true)
        oscBuffer.removeAll(keepingCapacity: true)
        utf8Buffer.removeAll(keepingCapacity: true)
        utf8ExpectedLength = 0
    }

    private func blankRowLocked(usingStyle: Bool = false) -> [TermCell] {
        let cell = usingStyle
            ? TermCell(char: " ", fg: style.fg, bg: style.bg)
            : TermCell()
        return Array(repeating: cell, count: cols)
    }

    private func resizeBufferLocked(
        _ buffer: [[TermCell]],
        newCols: Int,
        newRows: Int,
        pushToScrollback: Bool,
        cursorRow targetCursorRow: inout Int
    ) -> [[TermCell]] {
        var result = buffer.map { row -> [TermCell] in
            if row.count == newCols {
                return row
            } else if row.count < newCols {
                var padded = row
                padded.append(contentsOf: repeatElement(TermCell(), count: newCols - row.count))
                return padded
            } else {
                var trimmed = Array(row.prefix(newCols))
                if newCols > 0 && row[newCols].isContinuation {
                    let split = trimmed[newCols - 1]
                    trimmed[newCols - 1] = TermCell(char: " ", fg: split.fg, bg: split.bg)
                }
                return trimmed
            }
        }

        if result.count < newRows {
            let extra = newRows - result.count
            for _ in 0..<extra {
                result.append(Array(repeating: TermCell(), count: newCols))
            }
        } else if result.count > newRows {
            let excess = result.count - newRows
            // Trim empty trailing lines below cursor first; push remaining top overflow to scrollback.
            var remaining = excess
            while remaining > 0 && result.count > targetCursorRow + 1 {
                if let last = result.last, last.allSatisfy({ !$0.isContinuation && $0.char == " " && $0.bg == TermCell.defaultBg }) {
                    result.removeLast()
                    remaining -= 1
                } else {
                    break
                }
            }
            if remaining > 0 {
                let topDrop = min(remaining, result.count - newRows)
                if pushToScrollback {
                    var evictedAny = false
                    for i in 0..<topDrop {
                        if scrollback.append(result[i]) {
                            totalScrolledOffLines += 1
                            evictedAny = true
                        }
                    }
                    if evictedAny {
                        pruneEvictedCommandBlocksLocked()
                    }
                }
                result.removeFirst(topDrop)
                targetCursorRow = max(0, targetCursorRow - topDrop)
            }
            if result.count > newRows {
                result = Array(result.prefix(newRows))
            }
        }
        return result
    }

    // MARK: - Byte & UTF-8 State Machine

    private func processByteLocked(_ byte: UInt8) {
        switch parserState {
        case .ground:
            handleGroundByteLocked(byte)

        case .escape:
            handleEscapeByteLocked(byte)

        case .escapeIntermediate:
            if byte >= 0x30 && byte <= 0x7E {
                // Final byte of ESC intermediate sequence (e.g. ESC ( B)
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .escape
            } else if byte < 0x20 {
                handleC0ControlLocked(byte)
            }

        case .csiParam:
            handleCSIByteLocked(byte)

        case .oscString:
            if byte == 0x07 {
                executeOSCLocked()
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .oscEsc
            } else if oscBuffer.count < 4096 {
                oscBuffer.append(byte)
            }

        case .oscEsc:
            if byte == 0x5C { // '\' -> ST
                executeOSCLocked()
                parserState = .ground
            } else {
                // Unterminated OSC interrupted by a fresh ESC sequence
                oscBuffer.removeAll(keepingCapacity: true)
                parserState = .escape
                handleEscapeByteLocked(byte)
            }

        case .ignoredString:
            if byte == 0x07 {
                parserState = .ground
            } else if byte == 0x1B {
                parserState = .ignoredStringEsc
            }

        case .ignoredStringEsc:
            if byte == 0x5C { // ST
                parserState = .ground
            } else if byte != 0x1B {
                parserState = .ignoredString
            }
        }
    }

    private func handleGroundByteLocked(_ byte: UInt8) {
        // Fast path: printable ASCII
        if byte >= 0x20 && byte <= 0x7E {
            if !utf8Buffer.isEmpty {
                utf8Buffer.removeAll(keepingCapacity: true)
                utf8ExpectedLength = 0
            }
            putScalarLocked(UnicodeScalar(byte))
            return
        }

        // C0 controls
        if byte < 0x20 {
            if !utf8Buffer.isEmpty {
                utf8Buffer.removeAll(keepingCapacity: true)
                utf8ExpectedLength = 0
            }
            handleC0ControlLocked(byte)
            return
        }

        // DEL ignored
        if byte == 0x7F {
            return
        }

        // Streaming multi-byte UTF-8 decoder (0x80..0xFF)
        if (byte & 0xC0) == 0x80 {
            // Continuation byte
            guard utf8ExpectedLength > 0 else { return }
            utf8Buffer.append(byte)
            if utf8Buffer.count == utf8ExpectedLength {
                let decoded = String(decoding: utf8Buffer, as: UTF8.self)
                utf8Buffer.removeAll(keepingCapacity: true)
                utf8ExpectedLength = 0
                for scalar in decoded.unicodeScalars {
                    putScalarLocked(scalar)
                }
            }
        } else {
            // New UTF-8 lead byte
            utf8Buffer.removeAll(keepingCapacity: true)
            if byte >= 0xC2 && byte <= 0xDF {
                utf8ExpectedLength = 2
                utf8Buffer.append(byte)
            } else if byte >= 0xE0 && byte <= 0xEF {
                utf8ExpectedLength = 3
                utf8Buffer.append(byte)
            } else if byte >= 0xF0 && byte <= 0xF4 {
                utf8ExpectedLength = 4
                utf8Buffer.append(byte)
            } else {
                utf8ExpectedLength = 0
            }
        }
    }

    private func handleC0ControlLocked(_ byte: UInt8) {
        switch byte {
        case 0x07: // BEL
            break
        case 0x08: // BS
            if pendingWrap {
                pendingWrap = false
            } else if cursorCol > 0 {
                cursorCol -= 1
            }
        case 0x09: // HT (8-column tab stops)
            pendingWrap = false
            let nextTab = ((cursorCol / 8) + 1) * 8
            cursorCol = min(cols - 1, nextTab)
        case 0x0A, 0x0B, 0x0C: // LF, VT, FF
            lineFeedLocked()
        case 0x0D: // CR
            pendingWrap = false
            cursorCol = 0
        case 0x1B: // ESC
            parserState = .escape
        default:
            break
        }
    }

    private func handleEscapeByteLocked(_ byte: UInt8) {
        switch byte {
        case 0x5B: // '[' -> CSI
            csiPrivatePrefix = 0
            csiBuffer.removeAll(keepingCapacity: true)
            parserState = .csiParam
        case 0x5D: // ']' -> OSC
            oscBuffer.removeAll(keepingCapacity: true)
            parserState = .oscString
        case 0x50, 0x58, 0x5E, 0x5F: // 'P' DCS, 'X' SOS, '^' PM, '_' APC
            parserState = .ignoredString
        case 0x20...0x2F: // Intermediate bytes e.g. '(', ')', '#', '*'
            parserState = .escapeIntermediate
        case 0x37: // '7' DECSC
            saveCursorLocked()
            parserState = .ground
        case 0x38: // '8' DECRC
            restoreCursorLocked()
            parserState = .ground
        case 0x44: // 'D' IND
            lineFeedLocked()
            parserState = .ground
        case 0x45: // 'E' NEL
            cursorCol = 0
            lineFeedLocked()
            parserState = .ground
        case 0x4D: // 'M' RI (Reverse Index)
            reverseIndexLocked()
            parserState = .ground
        case 0x63: // 'c' RIS (Full Reset)
            resetLocked()
            parserState = .ground
        default:
            parserState = .ground
        }
    }

    private func handleCSIByteLocked(_ byte: UInt8) {
        if byte == 0x1B {
            parserState = .escape
            return
        }
        if byte < 0x20 {
            handleC0ControlLocked(byte)
            return
        }
        if byte >= 0x40 && byte <= 0x7E {
            executeCSILocked(finalByte: byte)
            parserState = .ground
            return
        }
        // Private prefix marker if at start of CSI parameters
        if csiBuffer.isEmpty && csiPrivatePrefix == 0 && (byte == 0x3F || byte == 0x3E || byte == 0x3D || byte == 0x3C) {
            csiPrivatePrefix = byte
            return
        }
        if csiBuffer.count < 256 {
            csiBuffer.append(byte)
        }
    }

    // MARK: - Unicode Display Width (East Asian Width / Emoji / Combining Marks)

    /// Returns the terminal cell display width (`0`, `1`, or `2`) for a Unicode scalar:
    /// - `0`: combining marks (`Mn`, `Me`), format/ZWJ (`Cf`), variation selectors, controls.
    /// - `2`: East Asian Wide/Fullwidth (CJK Unified Ideographs, Hiragana, Katakana, Hangul
    ///   Syllables, Fullwidth forms) and emoji presentation blocks.
    /// - `1`: ordinary ASCII, Latin, symbols, and box-drawing characters.
    public static func displayWidth(of scalar: UnicodeScalar) -> Int {
        let v = scalar.value

        // Fast path: printable ASCII
        if v >= 0x20 && v <= 0x7E {
            return 1
        }

        // C0 / DEL / C1 controls
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) {
            return 0
        }

        // Combining marks (Mn, Me), format characters (Cf, including ZWJ/ZWNJ), variation selectors,
        // and Hangul Jamo medial/trailing vowels
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format:
            return 0
        default:
            break
        }
        if (v >= 0xFE00 && v <= 0xFE0F) ||
            (v >= 0xE0100 && v <= 0xE01EF) ||
            v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF ||
            (v >= 0x1160 && v <= 0x11FF) ||
            (v >= 0xD7B0 && v <= 0xD7FF) {
            return 0
        }

        // Default-emoji presentation scalars (keeps ASCII digits & box-drawing at width 1)
        if scalar.properties.isEmojiPresentation {
            return 2
        }

        // East Asian Wide / Fullwidth & common emoji blocks
        if (v >= 0x1100 && v <= 0x115F) ||      // Hangul Jamo initial consonants
            v == 0x2329 || v == 0x232A ||       // Left/Right-Pointing Angle Brackets
            (v >= 0x2E80 && v <= 0x303E) ||     // CJK Radicals .. CJK Symbols & Punctuation
            (v >= 0x3040 && v <= 0x309F) ||     // Hiragana
            (v >= 0x30A0 && v <= 0x30FF) ||     // Katakana
            (v >= 0x3100 && v <= 0x32FF) ||     // Bopomofo, Hangul Compat Jamo, Kanbun, Enclosed CJK
            (v >= 0x3300 && v <= 0x4DBF) ||     // CJK Compatibility + CJK Ext A
            (v >= 0x4E00 && v <= 0xA4CF) ||     // CJK Unified Ideographs + Yi
            (v >= 0xA960 && v <= 0xA97F) ||     // Hangul Jamo Extended-A
            (v >= 0xAC00 && v <= 0xD7A3) ||     // Hangul Syllables
            (v >= 0xF900 && v <= 0xFAFF) ||     // CJK Compatibility Ideographs
            (v >= 0xFE10 && v <= 0xFE19) ||     // Vertical Forms
            (v >= 0xFE30 && v <= 0xFE6F) ||     // CJK Compatibility Forms + Small Form Variants
            (v >= 0xFF01 && v <= 0xFF60) ||     // Fullwidth ASCII / Punctuation
            (v >= 0xFFE0 && v <= 0xFFE6) ||     // Fullwidth Symbol Variants
            v == 0x1F004 || v == 0x1F0CF ||     // Mahjong / Playing Card
            v == 0x1F18E ||
            (v >= 0x1F191 && v <= 0x1F19A) ||   // Squared Emoji Abbreviations
            (v >= 0x1F200 && v <= 0x1F2FF) ||   // Enclosed Ideographic Supplement
            (v >= 0x1F300 && v <= 0x1F64F) ||   // Misc Symbols & Pictographs, Emoticons
            (v >= 0x1F680 && v <= 0x1F6FF) ||   // Transport & Map Symbols
            (v >= 0x1F900 && v <= 0x1F9FF) ||   // Supplemental Symbols & Pictographs
            (v >= 0x1FA70 && v <= 0x1FAFF) ||   // Symbols & Pictographs Extended-A
            (v >= 0x20000 && v <= 0x2FFFD) ||   // CJK Extensions B–F
            (v >= 0x30000 && v <= 0x3FFFD) {    // CJK Extensions G+
            return 2
        }

        return 1
    }

    // MARK: - Character Placement & Scrolling

    private func clearWidePairIfNeededLocked(row: Int, col: Int) {
        guard row >= 0 && row < rows && col >= 0 && col < cols else { return }
        if screen[row][col].isContinuation {
            if col > 0 {
                let lead = screen[row][col - 1]
                screen[row][col - 1] = TermCell(char: " ", fg: lead.fg, bg: lead.bg)
            }
            let cur = screen[row][col]
            screen[row][col] = TermCell(char: " ", fg: cur.fg, bg: cur.bg)
        } else if col + 1 < cols && screen[row][col + 1].isContinuation {
            let trail = screen[row][col + 1]
            screen[row][col + 1] = TermCell(char: " ", fg: trail.fg, bg: trail.bg)
        }
    }

    private func putScalarLocked(_ scalar: UnicodeScalar) {
        let width = Self.displayWidth(of: scalar)

        if width == 0 {
            // Attach combining marks / ZWJ / variation selectors onto the previous cell without advancing cursor.
            guard scalar.value >= 0x20, cursorRow >= 0 && cursorRow < rows else { return }
            let targetCol: Int?
            if pendingWrap {
                let lastCol = min(cols - 1, cursorCol)
                if lastCol >= 0 && screen[cursorRow][lastCol].isContinuation {
                    targetCol = lastCol > 0 ? lastCol - 1 : nil
                } else {
                    targetCol = lastCol >= 0 ? lastCol : nil
                }
            } else if cursorCol > 0 {
                let prevCol = min(cols - 1, cursorCol - 1)
                if screen[cursorRow][prevCol].isContinuation {
                    targetCol = prevCol > 0 ? prevCol - 1 : nil
                } else {
                    targetCol = prevCol
                }
            } else {
                targetCol = nil
            }
            if let col = targetCol, col >= 0 && col < cols {
                // Bound combining scalars per cell so malicious PTY streams cannot inflate memory or stall snapshots.
                let existing = screen[cursorRow][col].char
                if existing.unicodeScalars.count < 8 && existing.utf8.count < 32 {
                    screen[cursorRow][col].char.unicodeScalars.append(scalar)
                }
            }
            return
        }

        if pendingWrap {
            pendingWrap = false
            cursorCol = 0
            lineFeedLocked()
        }

        if width == 2 {
            if cols == 1 {
                if cursorRow >= 0 && cursorRow < rows {
                    screen[cursorRow][0] = style.makeCell(String(scalar), isContinuation: false)
                }
                pendingWrap = true
                return
            }

            // If at the last column, wrap cleanly to the next line so the 2-cell wide glyph never splits.
            if cursorCol >= cols - 1 {
                if cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols {
                    clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
                    screen[cursorRow][cursorCol] = style.makeCell(" ", isContinuation: false)
                }
                cursorCol = 0
                lineFeedLocked()
            }

            if cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol + 1 < cols {
                clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
                clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol + 1)
                screen[cursorRow][cursorCol] = style.makeCell(String(scalar), isContinuation: false)
                screen[cursorRow][cursorCol + 1] = style.makeCell("", isContinuation: true)
            }

            if cursorCol + 2 >= cols {
                cursorCol = cols - 1
                pendingWrap = true
            } else {
                cursorCol += 2
            }
            return
        }

        // Standard width-1 cell
        if cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols {
            clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
            screen[cursorRow][cursorCol] = style.makeCell(String(scalar), isContinuation: false)
        }
        if cursorCol + 1 >= cols {
            pendingWrap = true
        } else {
            cursorCol += 1
        }
    }

    private func lineFeedLocked() {
        pendingWrap = false
        if cursorRow == scrollBottom {
            scrollUpLocked(lines: 1)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndexLocked() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDownLocked(lines: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUpLocked(lines count: Int) {
        let top = max(0, min(scrollTop, rows - 1))
        let bottom = max(top, min(scrollBottom, rows - 1))
        let regionHeight = bottom - top + 1
        let n = min(max(1, count), regionHeight)

        if !isAlternateScreen && top == 0 && bottom == rows - 1 {
            var evictedAny = false
            for i in 0..<n {
                if scrollback.append(screen[i]) {
                    totalScrolledOffLines += 1
                    evictedAny = true
                }
            }
            if evictedAny {
                pruneEvictedCommandBlocksLocked()
            }
        }

        if n < regionHeight {
            for r in top...(bottom - n) {
                screen[r] = screen[r + n]
            }
        }
        for r in (bottom - n + 1)...bottom {
            screen[r] = blankRowLocked(usingStyle: true)
        }
    }

    private func scrollDownLocked(lines count: Int) {
        let top = max(0, min(scrollTop, rows - 1))
        let bottom = max(top, min(scrollBottom, rows - 1))
        let regionHeight = bottom - top + 1
        let n = min(max(1, count), regionHeight)

        if n < regionHeight {
            for r in stride(from: bottom, through: top + n, by: -1) {
                screen[r] = screen[r - n]
            }
        }
        for r in top..<(top + n) {
            screen[r] = blankRowLocked(usingStyle: true)
        }
    }

    private func saveCursorLocked() {
        savedCursor = SavedCursor(
            row: cursorRow,
            col: cursorCol,
            style: style,
            pendingWrap: pendingWrap
        )
    }

    private func restoreCursorLocked() {
        cursorRow = min(max(0, savedCursor.row), rows - 1)
        cursorCol = min(max(0, savedCursor.col), cols - 1)
        style = savedCursor.style
        pendingWrap = savedCursor.pendingWrap
    }

    // MARK: - CSI Execution

    private func parseCSIParamsLocked() -> [Int] {
        guard !csiBuffer.isEmpty else { return [] }
        // Accept both ';' and ':' as separators (handles ITU T.416 colon truecolor SGR as well)
        var params: [Int] = []
        var current = 0
        var hasDigit = false

        for b in csiBuffer {
            if b >= 0x30 && b <= 0x39 {
                current = min(99_999, current * 10 + Int(b - 0x30))
                hasDigit = true
            } else if b == 0x3B || b == 0x3A { // ';' or ':'
                params.append(hasDigit ? current : 0)
                current = 0
                hasDigit = false
            }
        }
        params.append(hasDigit ? current : 0)
        return params
    }

    private func executeCSILocked(finalByte: UInt8) {
        let params = parseCSIParamsLocked()
        let p0 = params.first ?? 0
        let p1 = params.count > 1 ? params[1] : 0

        // Private DEC modes (`CSI ? ... h/l`)
        if csiPrivatePrefix == 0x3F { // '?'
            if finalByte == 0x68 || finalByte == 0x6C { // 'h' (set) or 'l' (reset)
                let enable = (finalByte == 0x68)
                for mode in params {
                    handleDECPrivateModeLocked(mode: mode, enable: enable)
                }
            }
            return
        }

        // Ignore secondary/tertiary DA or non-standard prefixes cleanly
        if csiPrivatePrefix != 0 {
            return
        }

        switch finalByte {
        case 0x6D: // 'm' SGR
            applySGRLocked(params)

        case 0x41: // 'A' CUU (Cursor Up)
            pendingWrap = false
            let n = max(1, p0)
            let minRow = (cursorRow >= scrollTop) ? scrollTop : 0
            cursorRow = max(minRow, cursorRow - n)

        case 0x42: // 'B' CUD (Cursor Down)
            pendingWrap = false
            let n = max(1, p0)
            let maxRow = (cursorRow <= scrollBottom) ? scrollBottom : (rows - 1)
            cursorRow = min(maxRow, cursorRow + n)

        case 0x43: // 'C' CUF (Cursor Forward)
            pendingWrap = false
            cursorCol = min(cols - 1, cursorCol + max(1, p0))

        case 0x44: // 'D' CUB (Cursor Back)
            pendingWrap = false
            cursorCol = max(0, cursorCol - max(1, p0))

        case 0x45: // 'E' CNL (Cursor Next Line)
            pendingWrap = false
            cursorRow = min(rows - 1, cursorRow + max(1, p0))
            cursorCol = 0

        case 0x46: // 'F' CPL (Cursor Previous Line)
            pendingWrap = false
            cursorRow = max(0, cursorRow - max(1, p0))
            cursorCol = 0

        case 0x47, 0x60: // 'G' CHA / '`' HPA (Cursor Horizontal Absolute)
            pendingWrap = false
            cursorCol = min(cols - 1, max(0, max(1, p0) - 1))

        case 0x48, 0x66: // 'H' CUP / 'f' HVP (Cursor Position)
            pendingWrap = false
            let targetRow = max(1, p0) - 1
            let targetCol = max(1, p1) - 1
            cursorRow = min(rows - 1, max(0, targetRow))
            cursorCol = min(cols - 1, max(0, targetCol))

        case 0x64: // 'd' VPA (Vertical Position Absolute)
            pendingWrap = false
            cursorRow = min(rows - 1, max(0, max(1, p0) - 1))

        case 0x73: // 's' SCOSC (Save Cursor)
            saveCursorLocked()

        case 0x75: // 'u' SCORC (Restore Cursor)
            restoreCursorLocked()

        case 0x4A: // 'J' ED (Erase Display)
            eraseDisplayLocked(mode: p0)

        case 0x4B: // 'K' EL (Erase Line)
            eraseLineLocked(mode: p0)

        case 0x58: // 'X' ECH (Erase Characters)
            eraseCharsLocked(count: max(1, p0))

        case 0x4C: // 'L' IL (Insert Lines)
            insertLinesLocked(count: max(1, p0))

        case 0x4D: // 'M' DL (Delete Lines)
            deleteLinesLocked(count: max(1, p0))

        case 0x50: // 'P' DCH (Delete Characters)
            deleteCharsLocked(count: max(1, p0))

        case 0x40: // '@' ICH (Insert Blank Characters)
            insertCharsLocked(count: max(1, p0))

        case 0x53: // 'S' SU (Scroll Up)
            scrollUpLocked(lines: max(1, p0))

        case 0x54: // 'T' SD (Scroll Down)
            scrollDownLocked(lines: max(1, p0))

        case 0x72: // 'r' DECSTBM (Set Top and Bottom Margins)
            let top = max(1, p0) - 1
            let bottom = ((p1 == 0) ? rows : p1) - 1
            let clampedTop = max(0, min(top, rows - 1))
            let clampedBottom = max(0, min(bottom, rows - 1))
            if clampedTop < clampedBottom {
                scrollTop = clampedTop
                scrollBottom = clampedBottom
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = 0
            cursorCol = 0
            pendingWrap = false

        default:
            break
        }
    }

    private func handleDECPrivateModeLocked(mode: Int, enable: Bool) {
        switch mode {
        case 25: // DECTCEM (Show/Hide Cursor)
            cursorVisible = enable
        case 1049, 1047, 47: // Alternate Screen Buffer
            if enable {
                enterAlternateScreenLocked(saveCursorAndClear: mode == 1049)
            } else {
                exitAlternateScreenLocked()
            }
        default:
            break
        }
    }

    private func enterAlternateScreenLocked(saveCursorAndClear: Bool) {
        guard !isAlternateScreen else {
            if saveCursorAndClear {
                screen = (0..<rows).map { _ in blankRowLocked() }
                cursorRow = 0
                cursorCol = 0
                pendingWrap = false
            }
            return
        }
        savedPrimary = SavedScreenState(
            screen: screen,
            cursorRow: cursorRow,
            cursorCol: cursorCol,
            pendingWrap: pendingWrap,
            style: style,
            scrollTop: scrollTop,
            scrollBottom: scrollBottom,
            savedCursor: savedCursor
        )
        isAlternateScreen = true
        screen = (0..<rows).map { _ in blankRowLocked() }
        scrollTop = 0
        scrollBottom = rows - 1
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
    }

    private func exitAlternateScreenLocked() {
        guard isAlternateScreen, let saved = savedPrimary else { return }
        screen = saved.screen
        cursorRow = min(max(0, saved.cursorRow), rows - 1)
        cursorCol = min(max(0, saved.cursorCol), cols - 1)
        pendingWrap = saved.pendingWrap
        style = saved.style
        scrollTop = min(max(0, saved.scrollTop), rows - 1)
        scrollBottom = min(max(scrollTop, saved.scrollBottom), rows - 1)
        savedCursor = saved.savedCursor
        savedPrimary = nil
        isAlternateScreen = false
    }

    // MARK: - Erase & Edit Operations

    private func eraseDisplayLocked(mode: Int) {
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        switch mode {
        case 0: // Cursor to end of display
            if cursorCol < cols {
                clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
                for c in cursorCol..<cols {
                    screen[cursorRow][c] = blank
                }
            }
            if cursorRow + 1 < rows {
                for r in (cursorRow + 1)..<rows {
                    screen[r] = Array(repeating: blank, count: cols)
                }
            }
            if !isAlternateScreen {
                let firstFullyErasedAbs = totalScrolledOffLines + scrollback.count + (cursorCol == 0 ? cursorRow : cursorRow + 1)
                let screenEndAbs = totalScrolledOffLines + scrollback.count + rows
                if firstFullyErasedAbs < screenEndAbs {
                    invalidateCommandBlocksIntersectingLocked(startAbs: firstFullyErasedAbs, endAbsExclusive: screenEndAbs)
                }
            }
        case 1: // Start of display to cursor (inclusive)
            if cursorRow > 0 {
                for r in 0..<cursorRow {
                    screen[r] = Array(repeating: blank, count: cols)
                }
            }
            let end = min(cols - 1, cursorCol)
            if end >= 0 {
                clearWidePairIfNeededLocked(row: cursorRow, col: end)
                for c in 0...end {
                    screen[cursorRow][c] = blank
                }
            }
            if !isAlternateScreen {
                let screenStartAbs = totalScrolledOffLines + scrollback.count
                let erasedEndAbs = screenStartAbs + cursorRow + 1
                invalidateCommandBlocksIntersectingLocked(startAbs: screenStartAbs, endAbsExclusive: erasedEndAbs)
            }
        case 2: // Entire display
            for r in 0..<rows {
                screen[r] = Array(repeating: blank, count: cols)
            }
            if !isAlternateScreen {
                let screenStartAbs = totalScrolledOffLines + scrollback.count
                invalidateCommandBlocksIntersectingLocked(startAbs: screenStartAbs, endAbsExclusive: screenStartAbs + rows)
            }
        case 3: // Clear scrollback buffer (and display for clean Cmd+K / `clear`)
            let dropped = scrollback.count
            scrollback.removeAll()
            if dropped > 0 {
                totalScrolledOffLines += dropped
                pruneEvictedCommandBlocksLocked()
            }
        default:
            break
        }
    }

    private func eraseLineLocked(mode: Int) {
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        switch mode {
        case 0: // Cursor to end of line
            if cursorCol < cols {
                clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
                for c in cursorCol..<cols {
                    screen[cursorRow][c] = blank
                }
            }
        case 1: // Start of line to cursor (inclusive)
            let end = min(cols - 1, cursorCol)
            if end >= 0 {
                clearWidePairIfNeededLocked(row: cursorRow, col: end)
                for c in 0...end {
                    screen[cursorRow][c] = blank
                }
            }
        case 2: // Entire line
            screen[cursorRow] = Array(repeating: blank, count: cols)
        default:
            break
        }
    }

    private func insertLinesLocked(count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        pendingWrap = false
        let regionEnd = scrollBottom
        let n = min(count, regionEnd - cursorRow + 1)
        if cursorRow + n <= regionEnd {
            for r in stride(from: regionEnd, through: cursorRow + n, by: -1) {
                screen[r] = screen[r - n]
            }
        }
        for r in cursorRow..<(cursorRow + n) {
            screen[r] = blankRowLocked(usingStyle: true)
        }
    }

    private func deleteLinesLocked(count: Int) {
        guard cursorRow >= scrollTop && cursorRow <= scrollBottom else { return }
        pendingWrap = false
        let regionEnd = scrollBottom
        let n = min(count, regionEnd - cursorRow + 1)
        if cursorRow + n <= regionEnd {
            for r in cursorRow...(regionEnd - n) {
                screen[r] = screen[r + n]
            }
        }
        for r in (regionEnd - n + 1)...regionEnd {
            screen[r] = blankRowLocked(usingStyle: true)
        }
    }

    private static func isWideLeadCell(_ cell: TermCell) -> Bool {
        guard !cell.isContinuation, let first = cell.char.unicodeScalars.first else { return false }
        return displayWidth(of: first) == 2
    }

    /// Repairs orphaned wide-character halves at `(row, col)`:
    /// - An orphaned continuation cell (`isContinuation == true` without a wide lead at `col - 1`), or
    /// - A wide lead cell whose trailing continuation at `col + 1` is missing or out of bounds.
    private func repairWideBoundaryLocked(row: Int, col: Int) {
        guard row >= 0 && row < rows && col >= 0 && col < cols else { return }
        let cell = screen[row][col]
        if cell.isContinuation {
            let hasValidLead = (col > 0) && Self.isWideLeadCell(screen[row][col - 1])
            if !hasValidLead {
                screen[row][col] = TermCell(char: " ", fg: cell.fg, bg: cell.bg)
            }
        } else if cols > 1 && Self.isWideLeadCell(cell) {
            let hasValidContinuation = (col + 1 < cols) && screen[row][col + 1].isContinuation
            if !hasValidContinuation {
                screen[row][col] = TermCell(char: " ", fg: cell.fg, bg: cell.bg)
            }
        }
    }

    private func eraseCharsLocked(count: Int) {
        guard cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols else { return }
        let n = min(max(1, count), cols - cursorCol)
        guard n > 0 else { return }
        let end = cursorCol + n
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
        clearWidePairIfNeededLocked(row: cursorRow, col: end - 1)
        for c in cursorCol..<end {
            screen[cursorRow][c] = blank
        }
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol - 1)
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol)
        repairWideBoundaryLocked(row: cursorRow, col: end - 1)
        repairWideBoundaryLocked(row: cursorRow, col: end)
    }

    private func deleteCharsLocked(count: Int) {
        pendingWrap = false
        guard cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols else { return }
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        // Break any wide pairs straddling the deletion cut boundaries BEFORE shifting so
        // a surviving wide lead can never accidentally glue onto a shifted continuation cell.
        if screen[cursorRow][cursorCol].isContinuation {
            clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
        }
        if cursorCol + n < cols && screen[cursorRow][cursorCol + n].isContinuation {
            clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol + n)
        }
        if cursorCol + n < cols {
            for c in cursorCol..<(cols - n) {
                screen[cursorRow][c] = screen[cursorRow][c + n]
            }
        }
        for c in (cols - n)..<cols {
            screen[cursorRow][c] = blank
        }
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol - 1)
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol)
        repairWideBoundaryLocked(row: cursorRow, col: cols - n - 1)
        repairWideBoundaryLocked(row: cursorRow, col: cols - n)
        repairWideBoundaryLocked(row: cursorRow, col: cols - 1)
    }

    private func insertCharsLocked(count: Int) {
        pendingWrap = false
        guard cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols else { return }
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        // If inserting in the middle of a wide pair, clear both halves cleanly before shifting.
        if screen[cursorRow][cursorCol].isContinuation {
            clearWidePairIfNeededLocked(row: cursorRow, col: cursorCol)
        }
        if cursorCol + n < cols {
            for c in stride(from: cols - 1, through: cursorCol + n, by: -1) {
                screen[cursorRow][c] = screen[cursorRow][c - n]
            }
        }
        for c in cursorCol..<(cursorCol + n) {
            screen[cursorRow][c] = blank
        }
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol - 1)
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol)
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol + n - 1)
        repairWideBoundaryLocked(row: cursorRow, col: cursorCol + n)
        repairWideBoundaryLocked(row: cursorRow, col: cols - 1)
    }

    // MARK: - SGR & Color Resolution

    private func applySGRLocked(_ rawParams: [Int]) {
        let params = rawParams.isEmpty ? [0] : rawParams
        var i = 0
        while i < params.count {
            let code = params[i]
            switch code {
            case 0:
                style.reset()
            case 1:
                style.bold = true
            case 2:
                style.dim = true
            case 4:
                style.underline = true
            case 7:
                style.inverse = true
            case 22:
                style.bold = false
                style.dim = false
            case 24:
                style.underline = false
            case 27:
                style.inverse = false
            case 30...37:
                style.fg = Self.ansi16Palette[code - 30]
            case 39:
                style.fg = TermCell.defaultFg
            case 40...47:
                style.bg = Self.ansi16Palette[code - 40]
            case 49:
                style.bg = TermCell.defaultBg
            case 90...97:
                style.fg = Self.ansi16Palette[code - 90 + 8]
            case 100...107:
                style.bg = Self.ansi16Palette[code - 100 + 8]
            case 38, 48:
                let isFg = (code == 38)
                if i + 1 < params.count {
                    let mode = params[i + 1]
                    if mode == 5 && i + 2 < params.count {
                        let color = Self.xterm256Color(params[i + 2])
                        if isFg { style.fg = color } else { style.bg = color }
                        i += 2
                    } else if mode == 2 && i + 4 < params.count {
                        let r = Float(min(255, max(0, params[i + 2]))) / 255.0
                        let g = Float(min(255, max(0, params[i + 3]))) / 255.0
                        let b = Float(min(255, max(0, params[i + 4]))) / 255.0
                        let color = SIMD4<Float>(r, g, b, 1.0)
                        if isFg { style.fg = color } else { style.bg = color }
                        i += 4
                    }
                }
            default:
                break
            }
            i += 1
        }
    }

    private static func xterm256Color(_ index: Int) -> SIMD4<Float> {
        let clamped = min(255, max(0, index))
        if clamped < 16 {
            return ansi16Palette[clamped]
        }
        if clamped < 232 {
            let cube = clamped - 16
            let rIdx = cube / 36
            let gIdx = (cube % 36) / 6
            let bIdx = cube % 6
            let levels: [Float] = [0.0, 95.0 / 255.0, 135.0 / 255.0, 175.0 / 255.0, 215.0 / 255.0, 1.0]
            return SIMD4<Float>(levels[rIdx], levels[gIdx], levels[bIdx], 1.0)
        }
        let gray = Float(8 + (clamped - 232) * 10) / 255.0
        return SIMD4<Float>(gray, gray, gray, 1.0)
    }

    // MARK: - OSC Execution (`OSC 0/2`, `OSC 7`, `OSC 133`)

    private func executeOSCLocked() {
        guard !oscBuffer.isEmpty else { return }
        if let semiIdx = oscBuffer.firstIndex(of: 0x3B) { // ';'
            let cmdStr = String(decoding: oscBuffer[..<semiIdx], as: UTF8.self)
            let payloadStart = oscBuffer.index(after: semiIdx)
            let payloadBytes = Array(oscBuffer[payloadStart...])
            switch cmdStr {
            case "0", "2":
                windowTitle = String(decoding: payloadBytes, as: UTF8.self)
            case "7":
                handleOSC7Locked(payloadBytes)
            case "133":
                if let payload = String(bytes: payloadBytes, encoding: .utf8) {
                    handleOSC133Locked(payload)
                }
            default:
                break
            }
        }
        oscBuffer.removeAll(keepingCapacity: true)
    }

    private func currentAbsRowLocked() -> Int {
        totalScrolledOffLines + scrollback.count + cursorRow
    }

    private func effectiveCursorColLocked() -> Int {
        pendingWrap ? cols : cursorCol
    }

    private func handleOSC7Locked(_ payloadBytes: [UInt8]) {
        guard !isAlternateScreen else { return }
        guard let decoded = Self.decodeOSC7WorkingDirectory(bytes: payloadBytes) else { return }
        currentWorkingDirectoryState = decoded
    }

    private static func decodeOSC7WorkingDirectory(bytes rawBytes: [UInt8]) -> String? {
        guard !rawBytes.isEmpty, rawBytes.count <= 4096 else { return nil }
        guard let rawStr = String(bytes: rawBytes, encoding: .utf8) else { return nil }
        let trimmed = rawStr.trimmingCharacters(in: CharacterSet.newlines)
        guard trimmed.count >= 8 else { return nil }
        let lowerPrefix = trimmed.prefix(7).lowercased()
        guard lowerPrefix == "file://" else { return nil }

        let afterScheme = trimmed.dropFirst(7)
        guard let slashIdx = afterScheme.firstIndex(of: "/") else { return nil }
        let rawPath = String(afterScheme[slashIdx...])

        // Strictly validate every `%XX` escape and reject malformed escapes or invalid UTF-8 bytes.
        var decodedBytes: [UInt8] = []
        decodedBytes.reserveCapacity(rawPath.utf8.count)
        let utf8 = Array(rawPath.utf8)
        var i = 0
        while i < utf8.count {
            let b = utf8[i]
            if b == 0x25 { // '%'
                guard i + 2 < utf8.count,
                      let hi = Self.hexNibble(utf8[i + 1]),
                      let lo = Self.hexNibble(utf8[i + 2]) else {
                    return nil
                }
                decodedBytes.append((hi << 4) | lo)
                i += 3
            } else {
                decodedBytes.append(b)
                i += 1
            }
        }

        guard let candidatePath = String(bytes: decodedBytes, encoding: .utf8),
              candidatePath.hasPrefix("/") else {
            return nil
        }

        // Reject C0 controls, DEL, C1 controls (0x80..0x9F), and BiDi directional overrides/isolates.
        for scalar in candidatePath.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) { return nil }
            if v == 0x061C || v == 0x200E || v == 0x200F
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                return nil
            }
        }
        return candidatePath
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    private func invalidateCommandBlocksIntersectingLocked(startAbs: Int, endAbsExclusive: Int) {
        guard !commandBlocksStorage.isEmpty, startAbs < endAbsExclusive else { return }
        let beforeCount = commandBlocksStorage.count
        var kept: [TerminalCommandBlock] = []
        kept.reserveCapacity(commandBlocksStorage.count)

        for var block in commandBlocksStorage {
            if block.promptAbsRow >= startAbs && block.promptAbsRow < endAbsExclusive {
                // Entire block started in the erased screen region -> drop it so new output never steals attribution.
                continue
            }
            if block.promptAbsRow < startAbs {
                // Block started above erased region (e.g. in scrollback). If it extended into the erased rows,
                // clamp its end cleanly to `startAbs` so erased/overwritten screen rows are never attributed to it.
                let blockEnd = block.endAbsRow ?? endAbsExclusive
                if blockEnd > startAbs {
                    block.endAbsRow = startAbs
                    block.endCol = 0
                    var meta = blockColMetadata[block.id] ?? BlockColumnSpan()
                    meta.endCol = 0
                    blockColMetadata[block.id] = meta
                }
            }
            kept.append(block)
        }

        commandBlocksStorage = kept
        if kept.count != beforeCount {
            let liveIds = Set(kept.map(\.id))
            blockColMetadata = blockColMetadata.filter { liveIds.contains($0.key) }
        }
    }

    private static let maxCommandTextBytes = 2_048
    private static let maxExtractedOutputBytes = 32_768

    private func handleOSC133Locked(_ payload: String) {
        guard !isAlternateScreen else { return }
        let parts = payload.split(separator: ";", omittingEmptySubsequences: false)
        guard let kindSub = parts.first, !kindSub.isEmpty else { return }
        let kind = String(kindSub)
        let absRow = currentAbsRowLocked()
        let effCol = effectiveCursorColLocked()

        switch kind {
        case "A":
            if let lastIdx = commandBlocksStorage.indices.last,
               commandBlocksStorage[lastIdx].endAbsRow == nil {
                if commandBlocksStorage[lastIdx].promptAbsRow == absRow
                    && commandBlocksStorage[lastIdx].outputAbsRow == nil {
                    // Prompt redrawn in-place (e.g. SIGWINCH or duplicate A): update cleanly without duplicating blocks.
                    commandBlocksStorage[lastIdx].commandAbsRow = nil
                    commandBlocksStorage[lastIdx].commandText = ""
                    commandBlocksStorage[lastIdx].cwd = currentWorkingDirectoryState
                    blockColMetadata[commandBlocksStorage[lastIdx].id] = BlockColumnSpan()
                    return
                }
                let prevEnd = max(
                    commandBlocksStorage[lastIdx].outputAbsRow ?? commandBlocksStorage[lastIdx].promptAbsRow,
                    absRow
                )
                commandBlocksStorage[lastIdx].endAbsRow = prevEnd
                commandBlocksStorage[lastIdx].endCol = 0
                var meta = blockColMetadata[commandBlocksStorage[lastIdx].id] ?? BlockColumnSpan()
                meta.endCol = 0
                blockColMetadata[commandBlocksStorage[lastIdx].id] = meta
            }

            let blockId = nextCommandBlockId
            nextCommandBlockId &+= 1
            let block = TerminalCommandBlock(
                id: blockId,
                promptAbsRow: absRow,
                cwd: currentWorkingDirectoryState
            )
            commandBlocksStorage.append(block)
            blockColMetadata[blockId] = BlockColumnSpan()
            capCommandBlocksLocked()

        case "B":
            if commandBlocksStorage.isEmpty
                || commandBlocksStorage.last?.outputAbsRow != nil
                || commandBlocksStorage.last?.endAbsRow != nil {
                let blockId = nextCommandBlockId
                nextCommandBlockId &+= 1
                commandBlocksStorage.append(
                    TerminalCommandBlock(
                        id: blockId,
                        promptAbsRow: absRow,
                        cwd: currentWorkingDirectoryState
                    )
                )
                blockColMetadata[blockId] = BlockColumnSpan()
                capCommandBlocksLocked()
            }
            guard let lastIdx = commandBlocksStorage.indices.last else { return }
            commandBlocksStorage[lastIdx].commandAbsRow = absRow
            if commandBlocksStorage[lastIdx].cwd == nil {
                commandBlocksStorage[lastIdx].cwd = currentWorkingDirectoryState
            }
            let blockId = commandBlocksStorage[lastIdx].id
            var meta = blockColMetadata[blockId] ?? BlockColumnSpan()
            meta.commandStartCol = effCol
            blockColMetadata[blockId] = meta

        case "C":
            if commandBlocksStorage.isEmpty || commandBlocksStorage.last?.endAbsRow != nil {
                let blockId = nextCommandBlockId
                nextCommandBlockId &+= 1
                commandBlocksStorage.append(
                    TerminalCommandBlock(
                        id: blockId,
                        promptAbsRow: absRow,
                        cwd: currentWorkingDirectoryState
                    )
                )
                blockColMetadata[blockId] = BlockColumnSpan()
                capCommandBlocksLocked()
            }
            guard let lastIdx = commandBlocksStorage.indices.last else { return }
            // Ignore duplicate `OSC 133;C` markers on an already-executing command to prevent repeated extraction DoS.
            if commandBlocksStorage[lastIdx].outputAbsRow != nil {
                return
            }
            let blockId = commandBlocksStorage[lastIdx].id
            var meta = blockColMetadata[blockId] ?? BlockColumnSpan()
            let cmdText = extractCommandTextLocked(
                block: commandBlocksStorage[lastIdx],
                span: meta,
                upToAbsRow: absRow,
                upToCol: effCol
            )
            commandBlocksStorage[lastIdx].outputAbsRow = absRow
            commandBlocksStorage[lastIdx].commandText = cmdText
            if commandBlocksStorage[lastIdx].cwd == nil {
                commandBlocksStorage[lastIdx].cwd = currentWorkingDirectoryState
            }
            meta.outputStartCol = effCol
            blockColMetadata[blockId] = meta

        case "D":
            guard let lastIdx = commandBlocksStorage.indices.last else { return }
            if commandBlocksStorage[lastIdx].endAbsRow != nil { return }
            let blockId = commandBlocksStorage[lastIdx].id
            var meta = blockColMetadata[blockId] ?? BlockColumnSpan()
            if commandBlocksStorage[lastIdx].commandText.isEmpty && commandBlocksStorage[lastIdx].outputAbsRow == nil {
                commandBlocksStorage[lastIdx].commandText = extractCommandTextLocked(
                    block: commandBlocksStorage[lastIdx],
                    span: meta,
                    upToAbsRow: absRow,
                    upToCol: effCol
                )
            }
            commandBlocksStorage[lastIdx].endAbsRow = absRow
            commandBlocksStorage[lastIdx].endCol = effCol
            if parts.count >= 2 {
                let codeToken = parts[1].trimmingCharacters(in: .whitespaces)
                if let parsed = Int(codeToken) {
                    commandBlocksStorage[lastIdx].exitCode = parsed
                }
            }
            meta.endCol = effCol
            blockColMetadata[blockId] = meta

        default:
            break
        }
    }

    private func capCommandBlocksLocked() {
        let excess = commandBlocksStorage.count - Self.maxRetainedCommandBlocks
        guard excess > 0 else { return }
        for i in 0..<excess {
            blockColMetadata.removeValue(forKey: commandBlocksStorage[i].id)
        }
        commandBlocksStorage.removeFirst(excess)
    }

    private func pruneEvictedCommandBlocksLocked() {
        guard !commandBlocksStorage.isEmpty else { return }
        let oldest = totalScrolledOffLines
        let newestId = commandBlocksStorage.last?.id
        let beforeCount = commandBlocksStorage.count
        commandBlocksStorage.removeAll { block in
            if block.endAbsRow == nil && block.id == newestId {
                return false
            }
            let span = blockColMetadata[block.id]
            let lastOwnedRow: Int
            if let endRow = block.endAbsRow {
                let effectiveEndCol = max(block.endCol, span?.endCol ?? 0)
                lastOwnedRow = (effectiveEndCol == 0 && endRow > block.promptAbsRow) ? (endRow - 1) : endRow
            } else {
                lastOwnedRow = block.outputAbsRow ?? block.commandAbsRow ?? block.promptAbsRow
            }
            return lastOwnedRow < oldest
        }
        if commandBlocksStorage.count != beforeCount {
            let liveIds = Set(commandBlocksStorage.map(\.id))
            blockColMetadata = blockColMetadata.filter { liveIds.contains($0.key) }
        }
    }

    private func rowCellsLocked(absRow: Int) -> [TermCell]? {
        guard !isAlternateScreen else { return nil }
        let localIdx = absRow - totalScrolledOffLines
        guard localIdx >= 0 else { return nil }
        let sbCount = scrollback.count
        if localIdx < sbCount {
            return scrollback.line(at: localIdx)
        }
        let screenIdx = localIdx - sbCount
        guard screenIdx >= 0 && screenIdx < screen.count else { return nil }
        return screen[screenIdx]
    }

    private func lineTextLocked(absRow: Int, startCol: Int = 0, endCol: Int? = nil, maxBytes: Int = 8_192) -> String? {
        guard let rowCells = rowCellsLocked(absRow: absRow) else { return nil }
        let lo = max(0, min(startCol, rowCells.count))
        let hi = max(lo, min(endCol ?? rowCells.count, rowCells.count))
        var lineStr = ""
        lineStr.reserveCapacity(min(maxBytes, hi - lo))
        var byteCount = 0
        for col in lo..<hi {
            let cell = rowCells[col]
            if cell.isContinuation { continue }
            let cellBytes = cell.char.utf8.count
            if byteCount + cellBytes > maxBytes { break }
            lineStr.append(cell.char)
            byteCount += cellBytes
        }
        while lineStr.last == " " {
            lineStr.removeLast()
        }
        return lineStr
    }

    private func extractCommandTextLocked(
        block: TerminalCommandBlock,
        span: BlockColumnSpan,
        upToAbsRow: Int,
        upToCol: Int
    ) -> String {
        let startRow = block.commandAbsRow ?? block.promptAbsRow
        let startCol = block.commandAbsRow != nil ? (span.commandStartCol ?? 0) : 0
        let minAbs = totalScrolledOffLines

        if upToAbsRow <= startRow {
            let endColLimit: Int? = (upToAbsRow == startRow && upToCol > startCol) ? upToCol : nil
            let single = lineTextLocked(
                absRow: startRow,
                startCol: startCol,
                endCol: endColLimit,
                maxBytes: Self.maxCommandTextBytes
            ) ?? ""
            return single.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let clampedStart = max(minAbs, startRow)
        // Include partial final row `upToAbsRow` whenever `OSC 133;C` arrived before `\r\n` (`upToCol > 0`).
        let lastRowInclusive = upToCol > 0 ? upToAbsRow : (upToAbsRow - 1)
        guard clampedStart <= lastRowInclusive else { return "" }

        var lines: [String] = []
        var totalBytes = 0
        for row in clampedStart...lastRowInclusive {
            if totalBytes >= Self.maxCommandTextBytes { break }
            let colOffset = (row == startRow) ? startCol : 0
            let colLimit: Int? = (row == upToAbsRow && upToCol > 0) ? upToCol : nil
            let remaining = Self.maxCommandTextBytes - totalBytes
            if let text = lineTextLocked(absRow: row, startCol: colOffset, endCol: colLimit, maxBytes: remaining) {
                lines.append(text)
                totalBytes += text.utf8.count + 1
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func extractCommandOutputLocked(blockId: UInt64, maxLines: Int) -> String? {
        guard !isAlternateScreen,
              let block = commandBlocksStorage.first(where: { $0.id == blockId }) else {
            return nil
        }
        guard let outputStartAbs = block.outputAbsRow else {
            return nil
        }

        let span = blockColMetadata[blockId] ?? BlockColumnSpan()
        let minAbs = totalScrolledOffLines
        let maxAbsExclusive = totalScrolledOffLines + scrollback.count + screen.count
        let clampedStart = max(minAbs, outputStartAbs)

        let endExclusive: Int
        let inclusiveEndCol: Int?
        if let endAbs = block.endAbsRow {
            let effectiveEndCol = max(block.endCol, span.endCol)
            if effectiveEndCol > 0 {
                endExclusive = min(maxAbsExclusive, endAbs + 1)
                inclusiveEndCol = effectiveEndCol
            } else {
                endExclusive = min(maxAbsExclusive, endAbs)
                inclusiveEndCol = nil
            }
        } else {
            endExclusive = min(maxAbsExclusive, currentAbsRowLocked() + 1)
            inclusiveEndCol = nil
        }

        guard clampedStart < endExclusive else { return "" }

        // Extract backwards with early termination on `maxLines` and `maxExtractedOutputBytes` so massive scrollback
        // ranges can never exhaust memory or stall the emulator lock.
        let lineCap = maxLines > 0 ? maxLines : Int.max
        var reversedLines: [String] = []
        reversedLines.reserveCapacity(min(lineCap, endExclusive - clampedStart))
        var seenNonEmpty = false
        var totalBytes = 0

        for row in stride(from: endExclusive - 1, through: clampedStart, by: -1) {
            if reversedLines.count >= lineCap || totalBytes >= Self.maxExtractedOutputBytes {
                break
            }
            let colStart = (row == outputStartAbs) ? span.outputStartCol : 0
            let colEnd: Int? = (row == endExclusive - 1) ? inclusiveEndCol : nil
            let remainingBytes = max(1, Self.maxExtractedOutputBytes - totalBytes)
            let line = lineTextLocked(absRow: row, startCol: colStart, endCol: colEnd, maxBytes: remainingBytes) ?? ""
            if row == outputStartAbs && span.outputStartCol > 0 && line.isEmpty {
                // `OSC 133;C` emitted before `\r\n` on the command line leaves an empty remainder before output starts.
                continue
            }
            if !seenNonEmpty {
                if line.isEmpty { continue }
                seenNonEmpty = true
            }
            reversedLines.append(line)
            totalBytes += line.utf8.count + 1
        }

        reversedLines.reverse()
        return reversedLines.joined(separator: "\n")
    }

    private static func safeMarkdownInlineCode(_ text: String) -> String {
        var maxRun = 0
        var run = 0
        for ch in text {
            if ch == "`" {
                run += 1
                if run > maxRun { maxRun = run }
            } else {
                run = 0
            }
        }
        let ticks = String(repeating: "`", count: maxRun + 1)
        let needsSpace = text.hasPrefix("`") || text.hasSuffix("`")
        return needsSpace ? "\(ticks) \(text) \(ticks)" : "\(ticks)\(text)\(ticks)"
    }

    private static func safeMarkdownFence(for text: String) -> String {
        var maxRun = 0
        var run = 0
        for ch in text {
            if ch == "`" {
                run += 1
                if run > maxRun { maxRun = run }
            } else {
                run = 0
            }
        }
        return String(repeating: "`", count: max(3, maxRun + 1))
    }
}
