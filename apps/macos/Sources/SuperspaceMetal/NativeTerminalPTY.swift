import Foundation
import AppKit
import Darwin
import simd

// MARK: - Terminal Cell & Snapshot Types

/// Single character cell in the GPU terminal grid.
struct TermCell: Equatable, Sendable {
    static let defaultFg = SIMD4<Float>(0.88, 0.90, 0.93, 1.0)
    static let defaultBg = SIMD4<Float>(0.0, 0.0, 0.0, 0.0)

    var char: Character
    var fg: SIMD4<Float>
    var bg: SIMD4<Float>
    var bold: Bool
    var dim: Bool
    var inverse: Bool
    var underline: Bool

    init(
        char: Character = " ",
        fg: SIMD4<Float> = TermCell.defaultFg,
        bg: SIMD4<Float> = TermCell.defaultBg,
        bold: Bool = false,
        dim: Bool = false,
        inverse: Bool = false,
        underline: Bool = false
    ) {
        self.char = char
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.inverse = inverse
        self.underline = underline
    }
}

/// Immutable thread-safe snapshot of the terminal state for 120Hz Metal rendering.
struct TerminalSnapshot: Sendable {
    let cols: Int
    let rows: Int
    /// Combined scrollback lines followed by active screen lines.
    let lines: [[TermCell]]
    /// Cursor row relative to the active screen (`0 ..< rows`).
    let cursorRow: Int
    /// Cursor column (`0 ..< cols`).
    let cursorCol: Int
    let cursorVisible: Bool
    let title: String
    /// Number of scrollback lines preceding the active screen in `lines`.
    let scrollbackCount: Int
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

    mutating func append(_ line: [TermCell]) {
        guard capacity > 0 else { return }
        if storage.count < capacity {
            storage.append(line)
            count = storage.count
        } else {
            storage[head] = line
            head = (head + 1) % capacity
            count = capacity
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
final class TerminalEmulator: @unchecked Sendable {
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

        func makeCell(_ char: Character = " ") -> TermCell {
            TermCell(
                char: char,
                fg: fg,
                bg: bg,
                bold: bold,
                dim: dim,
                inverse: inverse,
                underline: underline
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

    private let lock = NSLock()

    private var cols: Int
    private var rows: Int
    private var screen: [[TermCell]]
    private var scrollback: ScrollbackRing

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

    init(cols: Int = 96, rows: Int = 32, maxScrollback: Int = 1000) {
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

    var title: String {
        lock.lock()
        defer { lock.unlock() }
        return windowTitle
    }

    var gridSize: (cols: Int, rows: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (cols, rows)
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetLocked()
    }

    func resize(cols newCols: Int, rows newRows: Int) {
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
            saved.screen = resizeBufferLocked(
                saved.screen,
                newCols: targetCols,
                newRows: targetRows,
                pushToScrollback: false,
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

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { rawBuf in
            let ptr = rawBuf.bindMemory(to: UInt8.self)
            feed(ptr)
        }
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>) {
        guard !bytes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        for byte in bytes {
            processByteLocked(byte)
        }
    }

    func snapshot() -> TerminalSnapshot {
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
            scrollbackCount: sbLines.count
        )
    }

    /// Extracts trimmed plain text for rows `[startRow ... endRow]` across scrollback + active screen.
    func plainText(startRow: Int, endRow: Int) -> String {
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
            var chars: [Character] = []
            chars.reserveCapacity(rowCells.count)
            for cell in rowCells {
                chars.append(cell.char)
            }
            while let last = chars.last, last == " " {
                chars.removeLast()
            }
            outputLines.append(String(chars))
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
                return Array(row.prefix(newCols))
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
                if let last = result.last, last.allSatisfy({ $0.char == " " && $0.bg == TermCell.defaultBg }) {
                    result.removeLast()
                    remaining -= 1
                } else {
                    break
                }
            }
            if remaining > 0 {
                let topDrop = min(remaining, result.count - newRows)
                if pushToScrollback {
                    for i in 0..<topDrop {
                        scrollback.append(result[i])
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
            putCharLocked(Character(UnicodeScalar(byte)))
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
                for ch in decoded {
                    putCharLocked(ch)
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

    // MARK: - Character Placement & Scrolling

    private func putCharLocked(_ char: Character) {
        if pendingWrap {
            pendingWrap = false
            cursorCol = 0
            lineFeedLocked()
        }
        if cursorRow >= 0 && cursorRow < rows && cursorCol >= 0 && cursorCol < cols {
            screen[cursorRow][cursorCol] = style.makeCell(char)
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
            for i in 0..<n {
                scrollback.append(screen[i])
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
            let n = max(1, p0)
            let end = min(cols, cursorCol + n)
            let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
            if cursorCol < end {
                for c in cursorCol..<end {
                    screen[cursorRow][c] = blank
                }
            }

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
                for c in cursorCol..<cols {
                    screen[cursorRow][c] = blank
                }
            }
            if cursorRow + 1 < rows {
                for r in (cursorRow + 1)..<rows {
                    screen[r] = Array(repeating: blank, count: cols)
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
                for c in 0...end {
                    screen[cursorRow][c] = blank
                }
            }
        case 2: // Entire display
            for r in 0..<rows {
                screen[r] = Array(repeating: blank, count: cols)
            }
        case 3: // Clear scrollback buffer (and display for clean Cmd+K / `clear`)
            scrollback.removeAll()
        default:
            break
        }
    }

    private func eraseLineLocked(mode: Int) {
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        switch mode {
        case 0: // Cursor to end of line
            if cursorCol < cols {
                for c in cursorCol..<cols {
                    screen[cursorRow][c] = blank
                }
            }
        case 1: // Start of line to cursor (inclusive)
            let end = min(cols - 1, cursorCol)
            if end >= 0 {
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

    private func deleteCharsLocked(count: Int) {
        pendingWrap = false
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        if cursorCol + n < cols {
            for c in cursorCol..<(cols - n) {
                screen[cursorRow][c] = screen[cursorRow][c + n]
            }
        }
        for c in (cols - n)..<cols {
            screen[cursorRow][c] = blank
        }
    }

    private func insertCharsLocked(count: Int) {
        pendingWrap = false
        let n = min(count, cols - cursorCol)
        guard n > 0 else { return }
        let blank = TermCell(char: " ", fg: style.fg, bg: style.bg)
        if cursorCol + n < cols {
            for c in stride(from: cols - 1, through: cursorCol + n, by: -1) {
                screen[cursorRow][c] = screen[cursorRow][c - n]
            }
        }
        for c in cursorCol..<(cursorCol + n) {
            screen[cursorRow][c] = blank
        }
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

    // MARK: - OSC Execution

    private func executeOSCLocked() {
        guard !oscBuffer.isEmpty else { return }
        if let semiIdx = oscBuffer.firstIndex(of: 0x3B) { // ';'
            let cmdStr = String(decoding: oscBuffer[..<semiIdx], as: UTF8.self)
            let payloadStart = oscBuffer.index(after: semiIdx)
            if cmdStr == "0" || cmdStr == "2" {
                windowTitle = String(decoding: oscBuffer[payloadStart...], as: UTF8.self)
            }
        }
        oscBuffer.removeAll(keepingCapacity: true)
    }
}

// MARK: - Real macOS PTY (`forkpty` + DispatchSourceRead)

/// Native macOS pseudo-terminal hosting an interactive login shell via `forkpty`,
/// streaming output directly into `TerminalEmulator` on a dedicated non-blocking serial queue.
final class NativeTerminalPTY: @unchecked Sendable {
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
    private var childPID: pid_t = -1
    private var readSource: DispatchSourceRead?
    private var _isRunning: Bool = false
    private var _currentCwd: String = NSHomeDirectory()
    private var _cols: Int = 96
    private var _rows: Int = 32
    private var _onOutput: (() -> Void)?
    private var outputNotifyScheduled: Bool = false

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
        let cwd = currentCwd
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

        emulator.resize(cols: targetCols, rows: targetRows)

        // Prepare all C strings BEFORE forkpty() so the child stays strictly async-signal-safe.
        let cShell = strdup(shellPath)
        let cCwd = strdup(resolvedCwd)
        let cFallbackShell = strdup("/bin/zsh")
        let cLoginFlag = strdup("-l")

        var argv: [UnsafeMutablePointer<CChar>?] = [cShell, cLoginFlag, nil]
        var fallbackArgv: [UnsafeMutablePointer<CChar>?] = [cFallbackShell, cLoginFlag, nil]

        let envStrings = Self.buildSanitizedEnvironment(cwd: resolvedCwd)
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

        source.setEventHandler { [weak self] in
            self?.drainMasterFD(capturedFD)
        }
        source.setCancelHandler {
            _ = Darwin.close(capturedFD)
        }

        stateLock.lock()
        self.masterFD = master
        self.childPID = pid
        self.readSource = source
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
    func writeBytes(_ data: Data) {
        guard !data.isEmpty else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let fd = self.masterFD
            self.stateLock.unlock()
            guard fd >= 0 else { return }

            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                let total = rawBuf.count
                var retries = 0

                while offset < total {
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
        stateLock.unlock()

        emulator.resize(cols: targetCols, rows: targetRows)

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let fd = self.masterFD
            let latestCols = self._cols
            let latestRows = self._rows
            self.stateLock.unlock()
            guard fd >= 0 else { return }

            var ws = winsize(
                ws_row: UInt16(clamping: latestRows),
                ws_col: UInt16(clamping: latestCols),
                ws_xpixel: 0,
                ws_ypixel: 0
            )
            _ = ioctl(fd, TIOCSWINSZ, &ws)
        }
        scheduleOutputNotification()
    }

    /// Cleanly sends `SIGHUP`, cancels the `DispatchSourceRead`, closes `masterFD` once,
    /// and reaps the child shell via `waitpid(..., WNOHANG)` with a non-blocking fallback.
    func stop() {
        stateLock.lock()
        let pid = childPID
        let source = readSource
        let fd = masterFD
        childPID = -1
        readSource = nil
        masterFD = -1
        _isRunning = false
        stateLock.unlock()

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

    private func drainMasterFD(_ fd: Int32) {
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
            handleRemoteEOF(fd: fd)
        }
        if receivedAny || hitEOF {
            scheduleOutputNotification()
        }
    }

    private func handleRemoteEOF(fd: Int32) {
        stateLock.lock()
        guard masterFD == fd else {
            stateLock.unlock()
            return
        }
        let pid = childPID
        let source = readSource
        childPID = -1
        readSource = nil
        masterFD = -1
        _isRunning = false
        stateLock.unlock()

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

    private static func buildSanitizedEnvironment(cwd: String) -> [String] {
        var env = ProcessInfo.processInfo.environment
        for key in Array(env.keys) where shouldScrubEnvKey(key) {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"
        env["PWD"] = cwd
        return env.map { "\($0.key)=\($0.value)" }
    }
}
