import UIKit
import Metal
import QuartzCore
import SuperspaceCore

/// Delegate bridging `IOSMetalCanvasView`'s native `UITextInput` / `UIEditMenuInteraction`
/// directly to `SuperspaceCore.TextEditorState` with zero hidden `UITextView` subviews.
@MainActor
protocol IOSMetalTextInputDelegate: AnyObject {
    var canAcceptTextInput: Bool { get }
    var currentText: String { get }
    var selectedRangeUTF16: NSRange { get set }
    var markedRangeUTF16: NSRange? { get }

    var keyboardType: UIKeyboardType { get }
    var returnKeyType: UIReturnKeyType { get }
    var autocorrectionType: UITextAutocorrectionType { get }
    var autocapitalizationType: UITextAutocapitalizationType { get }
    var spellCheckingType: UITextSpellCheckingType { get }
    var keyboardAppearance: UIKeyboardAppearance { get }
    var isSecureTextEntry: Bool { get }

    func insertTextFromInputSystem(_ text: String)
    func deleteBackwardFromInputSystem()
    func setMarkedTextFromInputSystem(_ markedText: String?, selectedRange: NSRange)
    func unmarkTextFromInputSystem()
    func replaceUTF16RangeFromInputSystem(_ range: NSRange, withText text: String)
    func caretRectInViewPt(forUTF16Offset offset: Int) -> CGRect
    func selectionRectsInViewPt(forUTF16Range range: NSRange) -> [CGRect]
    func closestUTF16Offset(toViewPt pointPt: CGPoint) -> Int
    func displayValueForVoiceOver(fieldID: SecondaryTextFieldID) -> String?
    func isSecondaryFieldSubmitting(_ fieldID: SecondaryTextFieldID) -> Bool
    func handleCopyFromInputSystem() -> String?
    func handleCutFromInputSystem() -> String?
    func handlePasteFromInputSystem(_ text: String)
    func handleSelectAllFromInputSystem()
    func handleResignedFirstResponder()
}

/// Snaps a UTF-16 offset to a valid Unicode scalar boundary so emoji surrogate pairs never split.
private func clampScalarBoundaryUTF16(_ rawOffset: Int, in ns: NSString) -> Int {
    let len = ns.length
    let c = max(0, min(len, rawOffset))
    guard c > 0, c < len else { return c }
    let unit = ns.character(at: c)
    if unit >= 0xDC00 && unit <= 0xDFFF {
        let prev = ns.character(at: c - 1)
        if prev >= 0xD800 && prev <= 0xDBFF {
            return c - 1
        }
    }
    return c
}

/// Overflow-safe, surrogate-boundary-aligned `NSRange` clamping into `text`'s UTF-16 code units.
private func safeScalarRange(_ range: NSRange, in text: String) -> NSRange {
    let ns = text as NSString
    let len = ns.length
    guard range.location != NSNotFound else { return NSRange(location: len, length: 0) }
    let rawLoc = max(0, min(len, range.location))
    let rawLen = max(0, range.length)
    let (sum, overflow) = rawLoc.addingReportingOverflow(rawLen)
    let rawEnd = overflow ? len : min(len, sum)
    let lo = clampScalarBoundaryUTF16(rawLoc, in: ns)
    let hi: Int
    if rawEnd == rawLoc {
        hi = lo
    } else {
        var snappedHi = clampScalarBoundaryUTF16(rawEnd, in: ns)
        if snappedHi < rawEnd && rawEnd < len {
            snappedHi = min(len, rawEnd + 1)
        }
        hi = max(lo, snappedHi)
    }
    return NSRange(location: lo, length: hi - lo)
}

/// UTF-16 offset position backing `IOSMetalCanvasView`'s native `UITextInput` conformance.
final class IOSMetalTextPosition: UITextPosition {
    let offset: Int
    init(offset: Int) {
        self.offset = max(0, offset)
        super.init()
    }
}

/// Overflow-safe UTF-16 range backing `IOSMetalCanvasView`'s native `UITextInput` conformance.
final class IOSMetalTextRange: UITextRange {
    let startPos: IOSMetalTextPosition
    let endPos: IOSMetalTextPosition

    init(location: Int, length: Int) {
        let s = max(0, location)
        let safeLen = max(0, length)
        let (endVal, overflow) = s.addingReportingOverflow(safeLen)
        let e = overflow ? Int.max : max(s, endVal)
        self.startPos = IOSMetalTextPosition(offset: s)
        self.endPos = IOSMetalTextPosition(offset: e)
        super.init()
    }

    init(start: IOSMetalTextPosition, end: IOSMetalTextPosition) {
        if start.offset <= end.offset {
            self.startPos = start
            self.endPos = end
        } else {
            self.startPos = end
            self.endPos = start
        }
        super.init()
    }

    override var start: UITextPosition { startPos }
    override var end: UITextPosition { endPos }
    override var isEmpty: Bool { startPos.offset == endPos.offset }
    var nsRange: NSRange { NSRange(location: startPos.offset, length: max(0, endPos.offset - startPos.offset)) }
}

/// Native `UITextSelectionRect` wrapper exposing Metal selection highlight boxes to UIKit / Dictation / loupe.
private final class IOSMetalTextSelectionRect: UITextSelectionRect {
    private let _rect: CGRect
    private let _containsStart: Bool
    private let _containsEnd: Bool
    private let _writingDirection: NSWritingDirection

    init(rect: CGRect, containsStart: Bool, containsEnd: Bool, writingDirection: NSWritingDirection) {
        self._rect = rect
        self._containsStart = containsStart
        self._containsEnd = containsEnd
        self._writingDirection = writingDirection
        super.init()
    }

    override var rect: CGRect { _rect }
    override var writingDirection: NSWritingDirection { _writingDirection }
    override var containsStart: Bool { _containsStart }
    override var containsEnd: Bool { _containsEnd }
    override var isVertical: Bool { false }
}

/// Persistent VoiceOver element reused across 120 Hz frames by stable scope + action identity
/// so VoiceOver focus never jumps during streaming updates or momentum scrolling, while strictly
/// rejecting stale, disabled, or occluded activations.
private final class InteractiveMetalAXElement: UIAccessibilityElement {
    weak var host: IOSMetalCanvasView?
    let elementKey: String
    var action: HitAction?
    var secondaryFieldID: SecondaryTextFieldID?
    var focusComposer: Bool = false
    var isEnabled: Bool = true
    var expectedScope: ActiveNavigationScope = .main
    var expectedModalEpoch: UInt64 = 0
    var expectedSessionId: String? = nil

    init(container: Any, host: IOSMetalCanvasView, elementKey: String) {
        self.host = host
        self.elementKey = elementKey
        super.init(accessibilityContainer: container)
    }

    func invalidate() {
        host = nil
        action = nil
        secondaryFieldID = nil
        focusComposer = false
        isEnabled = false
        expectedModalEpoch = 0
        expectedSessionId = nil
    }

    override func accessibilityActivate() -> Bool {
        guard let host, isEnabled else { return false }
        guard host.canActivateAccessibilityElement(
            expectedScope: expectedScope,
            expectedModalEpoch: expectedModalEpoch,
            expectedSessionId: expectedSessionId,
            action: action,
            secondaryFieldID: secondaryFieldID,
            focusComposer: focusComposer
        ) else {
            return false
        }
        if focusComposer {
            host.onAccessibilityFocusComposer?()
            return true
        }
        if let fieldID = secondaryFieldID {
            host.onAccessibilityFocusSecondaryField?(fieldID)
            return true
        }
        if let action {
            host.onAccessibilityActivate?(action)
            return true
        }
        return false
    }
}

/// Pure `1 UIView` `CAMetalLayer`-backed iOS host driving `SuperspaceCore.MetalRenderer` directly
/// at native Retina Display P3 scale with native `UITextInput` (CJK IME, Dictation, exact caret geometry),
/// `UIEditMenuInteraction` (Cut/Copy/Paste/Select All), and lazy persistent VoiceOver projection.
@MainActor
final class IOSMetalCanvasView: UIView, UITextInput, UIEditMenuInteractionDelegate {
    override class var layerClass: AnyClass {
        CAMetalLayer.self
    }

    var metalLayer: CAMetalLayer {
        guard let layer = super.layer as? CAMetalLayer else {
            fatalError("IOSMetalCanvasView.layerClass must be CAMetalLayer")
        }
        return layer
    }

    var onGeometryChanged: (() -> Void)?
    var onTextInputChanged: (() -> Void)?
    var onAccessibilityActivate: ((HitAction) -> Void)?
    var onAccessibilityFocusComposer: (() -> Void)?
    var onAccessibilityFocusSecondaryField: ((SecondaryTextFieldID) -> Void)?
    var onAccessibilityScroll: ((UIAccessibilityScrollDirection) -> Bool)?

    weak var textInputDelegate: IOSMetalTextInputDelegate?

    private weak var _inputDelegate: UITextInputDelegate?
    private lazy var _tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)
    private var _markedTextStyle: [NSAttributedString.Key: Any]?
    private var editMenuInteraction: UIEditMenuInteraction?
    private var isNotifyingInputDelegate = false

    // Lazy persistent VoiceOver cache (0 CPU / 0 allocations while VoiceOver is inactive)
    private var latestAXScene: RenderScene?
    private weak var latestAXState: WorkspaceState?
    private weak var latestAXSelection: NativeTextSelectionController?
    private var latestAXGeneration: UInt64 = 0
    private var builtAXGeneration: UInt64 = 0
    private var cachedAXElements: [UIAccessibilityElement]?
    private var cachedAXElementsByID: [String: InteractiveMetalAXElement] = [:]

    init(device: MTLDevice) {
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = UIColor(red: 0.028, green: 0.030, blue: 0.036, alpha: 1.0)
        isMultipleTouchEnabled = false
        isAccessibilityElement = false

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.isOpaque = true
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "drawableSize": NSNull(),
            "isOpaque": NSNull()
        ]

        let editMenu = UIEditMenuInteraction(delegate: self)
        addInteraction(editMenu)
        self.editMenuInteraction = editMenu

        syncScaleAndDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncScaleAndDrawableSize()
        onGeometryChanged?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncScaleAndDrawableSize()
        onGeometryChanged?()
    }

    @discardableResult
    func syncScaleAndDrawableSize() -> (windowW: Float, windowH: Float, scale: Float, pxW: Int, pxH: Int) {
        let scale = max(1.0, window?.screen.scale ?? traitCollection.displayScale)
        if abs(metalLayer.contentsScale - scale) > 0.001 {
            metalLayer.contentsScale = scale
        }
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        let pxW = max(4, Int((w * scale).rounded()))
        let pxH = max(4, Int((h * scale).rounded()))
        let targetDrawable = CGSize(width: pxW, height: pxH)
        if metalLayer.drawableSize != targetDrawable {
            metalLayer.drawableSize = targetDrawable
        }
        return (Float(w), Float(h), Float(scale), pxW, pxH)
    }

    // MARK: - First Responder & Edit Menu

    override var canBecomeFirstResponder: Bool {
        textInputDelegate?.canAcceptTextInput ?? false
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            textInputDelegate?.handleResignedFirstResponder()
        }
        return resigned
    }

    /// Wraps a programmatic Core text/selection change in properly ordered `inputDelegate` notifications
    /// (guarded against re-entrant nesting per Apple's `UITextInput` contract).
    func performProgrammaticTextChange(_ body: () -> Void) {
        guard isFirstResponder, !isNotifyingInputDelegate else {
            body()
            return
        }
        isNotifyingInputDelegate = true
        _inputDelegate?.textWillChange(self)
        _inputDelegate?.selectionWillChange(self)
        body()
        _inputDelegate?.selectionDidChange(self)
        _inputDelegate?.textDidChange(self)
        isNotifyingInputDelegate = false
    }

    /// Invalidates UIKit's cached text/selection after an external Core state change (e.g. preset applied or composer cleared).
    func notifyInputSystemDidSyncFromCore() {
        guard isFirstResponder, !isNotifyingInputDelegate else { return }
        isNotifyingInputDelegate = true
        _inputDelegate?.textWillChange(self)
        _inputDelegate?.selectionWillChange(self)
        _inputDelegate?.selectionDidChange(self)
        _inputDelegate?.textDidChange(self)
        isNotifyingInputDelegate = false
    }

    /// Presents the native iOS `UIEditMenuInteraction` (Cut / Copy / Paste / Select All) at `sourcePointPt`.
    func presentEditMenu(at sourcePointPt: CGPoint) {
        guard textInputDelegate?.canAcceptTextInput == true, bounds.width > 24, bounds.height > 24 else { return }
        let clampedPt = CGPoint(
            x: max(12, min(bounds.width - 12, sourcePointPt.x)),
            y: max(12, min(bounds.height - 12, sourcePointPt.y))
        )
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: clampedPt)
        editMenuInteraction?.presentEditMenu(with: config)
    }

    func dismissEditMenu() {
        editMenuInteraction?.dismissMenu()
    }

    // MARK: - UITextInputTraits

    var keyboardType: UIKeyboardType {
        get { textInputDelegate?.keyboardType ?? .default }
        set {}
    }

    var returnKeyType: UIReturnKeyType {
        get { textInputDelegate?.returnKeyType ?? .send }
        set {}
    }

    var autocorrectionType: UITextAutocorrectionType {
        get { textInputDelegate?.autocorrectionType ?? .default }
        set {}
    }

    var autocapitalizationType: UITextAutocapitalizationType {
        get { textInputDelegate?.autocapitalizationType ?? .sentences }
        set {}
    }

    var spellCheckingType: UITextSpellCheckingType {
        get { textInputDelegate?.spellCheckingType ?? .default }
        set {}
    }

    var smartQuotesType: UITextSmartQuotesType {
        get { .no }
        set {}
    }

    var smartDashesType: UITextSmartDashesType {
        get { .no }
        set {}
    }

    var keyboardAppearance: UIKeyboardAppearance {
        get { textInputDelegate?.keyboardAppearance ?? .dark }
        set {}
    }

    var isSecureTextEntry: Bool {
        get { textInputDelegate?.isSecureTextEntry ?? false }
        set {}
    }

    // MARK: - UIKeyInput (UIKit-originated: do NOT echo inputDelegate notifications back to UIKit)

    var hasText: Bool {
        guard let d = textInputDelegate else { return false }
        return !d.currentText.isEmpty
    }

    func insertText(_ text: String) {
        guard let d = textInputDelegate else { return }
        d.insertTextFromInputSystem(text)
        onTextInputChanged?()
    }

    func deleteBackward() {
        guard let d = textInputDelegate else { return }
        d.deleteBackwardFromInputSystem()
        onTextInputChanged?()
    }

    // MARK: - UITextInput (CJK IME, Marked Text, Caret Geometry, Selection)

    private var currentTextLengthUTF16: Int {
        guard let d = textInputDelegate else { return 0 }
        return (d.currentText as NSString).length
    }

    func text(in range: UITextRange) -> String? {
        guard let d = textInputDelegate, let r = range as? IOSMetalTextRange else { return nil }
        let safe = safeScalarRange(r.nsRange, in: d.currentText)
        // Never leak plaintext secure pairing credentials back to UIKit/third-party keyboards via `text(in:)`.
        if d.isSecureTextEntry {
            return String(repeating: "•", count: safe.length)
        }
        return (d.currentText as NSString).substring(with: safe)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let d = textInputDelegate, let r = range as? IOSMetalTextRange else { return }
        let safe = safeScalarRange(r.nsRange, in: d.currentText)
        d.replaceUTF16RangeFromInputSystem(safe, withText: text)
        onTextInputChanged?()
    }

    var selectedTextRange: UITextRange? {
        get {
            guard let d = textInputDelegate else { return nil }
            let safe = safeScalarRange(d.selectedRangeUTF16, in: d.currentText)
            return IOSMetalTextRange(location: safe.location, length: safe.length)
        }
        set {
            guard let d = textInputDelegate, let r = newValue as? IOSMetalTextRange else { return }
            let safe = safeScalarRange(r.nsRange, in: d.currentText)
            d.selectedRangeUTF16 = safe
            onTextInputChanged?()
        }
    }

    var markedTextRange: UITextRange? {
        guard let d = textInputDelegate,
              let mr = d.markedRangeUTF16,
              mr.location != NSNotFound,
              mr.length > 0 else {
            return nil
        }
        let safe = safeScalarRange(mr, in: d.currentText)
        guard safe.length > 0 else { return nil }
        return IOSMetalTextRange(location: safe.location, length: safe.length)
    }

    var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { _markedTextStyle }
        set { _markedTextStyle = newValue }
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard let d = textInputDelegate else { return }
        let markedStr = markedText ?? ""
        let markedLen = (markedStr as NSString).length
        let clampedSel = safeScalarRange(selectedRange, in: markedStr)
        let boundedSel = NSRange(
            location: min(markedLen, clampedSel.location),
            length: min(max(0, markedLen - clampedSel.location), clampedSel.length)
        )
        d.setMarkedTextFromInputSystem(markedText, selectedRange: boundedSel)
        onTextInputChanged?()
    }

    func unmarkText() {
        guard let d = textInputDelegate else { return }
        d.unmarkTextFromInputSystem()
        onTextInputChanged?()
    }

    var beginningOfDocument: UITextPosition { IOSMetalTextPosition(offset: 0) }
    var endOfDocument: UITextPosition { IOSMetalTextPosition(offset: currentTextLengthUTF16) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let d = textInputDelegate,
              let a = fromPosition as? IOSMetalTextPosition,
              let b = toPosition as? IOSMetalTextPosition else {
            return nil
        }
        let ns = d.currentText as NSString
        let sa = clampScalarBoundaryUTF16(a.offset, in: ns)
        let sb = clampScalarBoundaryUTF16(b.offset, in: ns)
        return IOSMetalTextRange(
            start: IOSMetalTextPosition(offset: sa),
            end: IOSMetalTextPosition(offset: sb)
        )
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let d = textInputDelegate, let p = position as? IOSMetalTextPosition else { return nil }
        let ns = d.currentText as NSString
        let len = ns.length
        let (target, overflow) = p.offset.addingReportingOverflow(offset)
        guard !overflow, target >= 0, target <= len else { return nil }
        var snapped = clampScalarBoundaryUTF16(target, in: ns)
        if offset > 0 && snapped < target && target < len {
            snapped = min(len, target + 1)
        }
        return IOSMetalTextPosition(offset: snapped)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up:
            guard offset != Int.min else { return nil }
            return self.position(from: position, offset: -offset)
        case .right, .down:
            return self.position(from: position, offset: offset)
        @unknown default:
            return self.position(from: position, offset: offset)
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? IOSMetalTextPosition,
              let b = other as? IOSMetalTextPosition else {
            return .orderedSame
        }
        if a.offset < b.offset { return .orderedAscending }
        if a.offset > b.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? IOSMetalTextPosition,
              let b = toPosition as? IOSMetalTextPosition else {
            return 0
        }
        let (diff, overflow) = b.offset.subtractingReportingOverflow(a.offset)
        return overflow ? 0 : diff
    }

    var inputDelegate: UITextInputDelegate? {
        get { _inputDelegate }
        set { _inputDelegate = newValue }
    }

    var tokenizer: UITextInputTokenizer { _tokenizer }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let r = range as? IOSMetalTextRange else { return nil }
        switch direction {
        case .left, .up: return r.startPos
        case .right, .down: return r.endPos
        @unknown default: return r.endPos
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let d = textInputDelegate, let p = position as? IOSMetalTextPosition else { return nil }
        let ns = d.currentText as NSString
        let len = ns.length
        let clamped = clampScalarBoundaryUTF16(p.offset, in: ns)
        switch direction {
        case .left, .up:
            return IOSMetalTextRange(location: 0, length: clamped)
        case .right, .down:
            return IOSMetalTextRange(location: clamped, length: max(0, len - clamped))
        @unknown default:
            return IOSMetalTextRange(location: clamped, length: 0)
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        effectiveUserInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect {
        guard let d = textInputDelegate, let r = range as? IOSMetalTextRange else { return .zero }
        let safe = safeScalarRange(r.nsRange, in: d.currentText)
        if let firstBox = d.selectionRectsInViewPt(forUTF16Range: safe).first {
            return firstBox
        }
        let startR = d.caretRectInViewPt(forUTF16Offset: safe.location)
        let endR = d.caretRectInViewPt(forUTF16Offset: safe.location + safe.length)
        return startR.union(endR)
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        guard let d = textInputDelegate, let p = position as? IOSMetalTextPosition else { return .zero }
        let clamped = clampScalarBoundaryUTF16(p.offset, in: d.currentText as NSString)
        return d.caretRectInViewPt(forUTF16Offset: clamped)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let d = textInputDelegate, let r = range as? IOSMetalTextRange else { return [] }
        let safe = safeScalarRange(r.nsRange, in: d.currentText)
        let rects = d.selectionRectsInViewPt(forUTF16Range: safe)
        let dir: NSWritingDirection = effectiveUserInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        return rects.enumerated().map { idx, rect in
            IOSMetalTextSelectionRect(
                rect: rect,
                containsStart: idx == 0,
                containsEnd: idx == rects.count - 1,
                writingDirection: dir
            )
        }
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        guard let d = textInputDelegate else { return IOSMetalTextPosition(offset: 0) }
        let clamped = clampScalarBoundaryUTF16(d.closestUTF16Offset(toViewPt: point), in: d.currentText as NSString)
        return IOSMetalTextPosition(offset: clamped)
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let d = textInputDelegate,
              let r = range as? IOSMetalTextRange,
              let pos = closestPosition(to: point) as? IOSMetalTextPosition else {
            return nil
        }
        let safe = safeScalarRange(r.nsRange, in: d.currentText)
        let clamped = max(safe.location, min(safe.location + safe.length, pos.offset))
        return IOSMetalTextPosition(offset: clampScalarBoundaryUTF16(clamped, in: d.currentText as NSString))
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let pos = closestPosition(to: point) as? IOSMetalTextPosition else { return nil }
        return IOSMetalTextRange(location: pos.offset, length: 0)
    }

    // MARK: - Standard Responder Edit Actions (Cut / Copy / Paste / Select All)

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if let d = textInputDelegate, d.canAcceptTextInput {
            let safeSel = safeScalarRange(d.selectedRangeUTF16, in: d.currentText)
            if action == #selector(copy(_:)) || action == #selector(cut(_:)) {
                return !d.isSecureTextEntry && safeSel.length > 0
            }
            if action == #selector(paste(_:)) {
                return UIPasteboard.general.hasStrings
            }
            if action == #selector(selectAll(_:)) {
                return !d.currentText.isEmpty
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard let d = textInputDelegate, !d.isSecureTextEntry else { return }
        if let s = d.handleCopyFromInputSystem() {
            UIPasteboard.general.string = s
        }
    }

    override func cut(_ sender: Any?) {
        guard let d = textInputDelegate, !d.isSecureTextEntry else { return }
        performProgrammaticTextChange {
            if let s = d.handleCutFromInputSystem() {
                UIPasteboard.general.string = s
            }
        }
        onTextInputChanged?()
    }

    override func paste(_ sender: Any?) {
        guard let d = textInputDelegate, let s = UIPasteboard.general.string else { return }
        performProgrammaticTextChange {
            d.handlePasteFromInputSystem(s)
        }
        onTextInputChanged?()
    }

    override func selectAll(_ sender: Any?) {
        guard let d = textInputDelegate else { return }
        performProgrammaticTextChange {
            d.handleSelectAllFromInputSystem()
        }
        onTextInputChanged?()
    }

    // MARK: - Lazy Persistent Container-Ordered VoiceOver Projection

    /// Updates the latest presented scene reference for lazy VoiceOver projection (`0` allocations
    /// when VoiceOver is inactive).
    func updateAccessibilityScene(
        _ scene: RenderScene,
        state: WorkspaceState,
        selection: NativeTextSelectionController,
        generation: UInt64
    ) {
        latestAXScene = scene
        latestAXState = state
        latestAXSelection = selection
        latestAXGeneration = generation
    }

    /// Drops built VoiceOver `UIAccessibilityElement` instances immediately.
    /// Pass `preserveScene: true` on foreground memory warnings so a paused 0 Hz canvas can still
    /// lazily rebuild VoiceOver elements on demand without exposing an empty tree.
    func clearAccessibilityCache(preserveScene: Bool = false) {
        for el in cachedAXElementsByID.values {
            el.invalidate()
        }
        cachedAXElements = nil
        cachedAXElementsByID.removeAll(keepingCapacity: false)
        builtAXGeneration = 0
        if !preserveScene {
            latestAXScene = nil
        }
    }

    private func isCompactDrawerCovering(scene: RenderScene) -> Bool {
        guard bounds.width < 680,
              let state = latestAXState,
              state.compactDrawerSpring.position > 0.35,
              !scene.compactDrawerRectPt.isEmpty else {
            return false
        }
        return true
    }

    private func isRectAllowedUnderCompactDrawer(_ rect: CGRect, action: HitAction? = nil, scene: RenderScene) -> Bool {
        guard isCompactDrawerCovering(scene: scene) else { return true }
        if action == .toggleCompactDrawer { return true }
        return scene.compactDrawerRectPt.insetBy(dx: -2, dy: -2).intersects(rect)
    }

    fileprivate func canActivateAccessibilityElement(
        expectedScope: ActiveNavigationScope,
        expectedModalEpoch: UInt64,
        expectedSessionId: String?,
        action: HitAction?,
        secondaryFieldID: SecondaryTextFieldID?,
        focusComposer: Bool
    ) -> Bool {
        guard let scene = latestAXScene,
              let state = latestAXState,
              scene.accessibilitySnapshot.scope == expectedScope,
              state.modalInstanceEpoch == expectedModalEpoch,
              scene.activeSessionId == expectedSessionId else {
            return false
        }
        let drawerOpen = isCompactDrawerCovering(scene: scene)
        if focusComposer {
            return !drawerOpen && expectedScope == .main && !scene.composerRectPt.isEmpty
        }
        if let fieldID = secondaryFieldID {
            guard !drawerOpen,
                  KeyboardFocusNavigator.isSecondaryFieldAllowed(fieldID, in: expectedScope),
                  !(textInputDelegate?.isSecondaryFieldSubmitting(fieldID) ?? false) else {
                return false
            }
            return scene.secondaryTextFields.contains(where: { $0.id == fieldID })
        }
        if let action {
            return scene.hitRegions.contains(where: { r in
                guard r.action == action,
                      r.isEnabled,
                      KeyboardFocusNavigator.isRegionAllowed(r, in: expectedScope, scene: scene, windowSizePt: bounds.size) else {
                    return false
                }
                return isRectAllowedUnderCompactDrawer(r.rectPt, action: r.action, scene: scene)
            })
        }
        return false
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        guard let handled = onAccessibilityScroll?(direction), handled else { return false }
        UIAccessibility.post(notification: .pageScrolled, argument: nil)
        return true
    }

    override var accessibilityElements: [Any]? {
        get {
            guard let scene = latestAXScene else { return [] }
            if let cached = cachedAXElements, builtAXGeneration == latestAXGeneration {
                return cached
            }

            let scope = scene.accessibilitySnapshot.scope
            let winSize = bounds.size
            let drawerCovering = isCompactDrawerCovering(scene: scene)
            let modalEpoch = latestAXState?.modalInstanceEpoch ?? 0
            let sessionId = scene.activeSessionId
            var built: [UIAccessibilityElement] = []
            var nextCache: [String: InteractiveMetalAXElement] = [:]
            var keyCounts: [String: Int] = [:]

            func uniqueKey(_ base: String) -> String {
                let count = keyCounts[base, default: 0]
                keyCounts[base] = count + 1
                return count == 0 ? base : "\(base)#\(count)"
            }

            func reuseOrMake(key: String) -> InteractiveMetalAXElement {
                if let existing = cachedAXElementsByID[key] {
                    existing.host = self
                    existing.action = nil
                    existing.secondaryFieldID = nil
                    existing.focusComposer = false
                    existing.isEnabled = true
                    existing.expectedScope = scope
                    existing.expectedModalEpoch = modalEpoch
                    existing.expectedSessionId = sessionId
                    nextCache[key] = existing
                    return existing
                }
                let created = InteractiveMetalAXElement(container: self, host: self, elementKey: key)
                created.expectedScope = scope
                created.expectedModalEpoch = modalEpoch
                created.expectedSessionId = sessionId
                nextCache[key] = created
                return created
            }

            let allowedSecondaryFieldIDs: Set<SecondaryTextFieldID> = drawerCovering
                ? []
                : Set(
                    scene.secondaryTextFields
                        .filter { KeyboardFocusNavigator.isSecondaryFieldAllowed($0.id, in: scope) }
                        .map(\.id)
                )

            // 1. Project headings & static text matching active modal/main scope (and drawer occlusion)
            for item in scene.accessibilitySnapshot.staticTexts {
                guard Self.isStaticTextAllowed(item, in: scope, scene: scene) else { continue }
                guard isRectAllowedUnderCompactDrawer(item.rectPt, scene: scene) else { continue }
                let clipped = item.rectPt.intersection(bounds)
                guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { continue }
                let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = uniqueKey("static:\(scope):\(item.id)")
                let el = reuseOrMake(key: key)
                el.isEnabled = false
                el.accessibilityFrameInContainerSpace = clipped
                el.accessibilityLabel = trimmed
                el.accessibilityValue = nil
                el.accessibilityTraits = item.isHeading ? [.staticText, .header] : .staticText
                built.append(el)
            }

            // 1b. Project read-only text areas and visible Chat transcript blocks so VoiceOver reads conversation messages
            if !drawerCovering {
                for area in scene.accessibilitySnapshot.readOnlyTextAreas {
                    guard Self.isRegionAllowedForReadOnlyArea(area.region, in: scope) else { continue }
                    let clipped = area.rectPt.intersection(bounds)
                    guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { continue }
                    let trimmed = area.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let key = uniqueKey("ro:\(scope):\(area.id)")
                    let el = reuseOrMake(key: key)
                    el.isEnabled = false
                    el.accessibilityFrameInContainerSpace = clipped
                    el.accessibilityLabel = area.label.isEmpty ? trimmed : area.label
                    el.accessibilityValue = area.label.isEmpty ? nil : trimmed
                    el.accessibilityTraits = .staticText
                    built.append(el)
                }

                if scope == .main,
                   let selection = latestAXSelection,
                   !scene.chatThreadViewportRectPt.isEmpty {
                    let chatClip = scene.chatThreadViewportRectPt.intersection(bounds)
                    if !chatClip.isNull && chatClip.width >= 20 && chatClip.height >= 20 {
                        var blockOrder: [String] = []
                        var blockTexts: [String: String] = [:]
                        var blockTrailingJoin: [String: String] = [:]
                        var blockRects: [String: CGRect] = [:]
                        for line in selection.lines where line.surface == "chat" {
                            let visibleLine = line.rectPt.intersection(chatClip)
                            guard !visibleLine.isNull, visibleLine.width >= 1, visibleLine.height >= 1 else { continue }
                            let bid = line.blockId
                            if blockTexts[bid] == nil {
                                blockOrder.append(bid)
                                blockTexts[bid] = line.text
                                blockRects[bid] = visibleLine
                            } else {
                                let sep = blockTrailingJoin[bid] ?? " "
                                blockTexts[bid] = (blockTexts[bid] ?? "") + sep + line.text
                                blockRects[bid] = (blockRects[bid] ?? visibleLine).union(visibleLine)
                            }
                            blockTrailingJoin[bid] = line.trailingJoin.separatorString
                        }
                        let sid = sessionId ?? "none"
                        for bid in blockOrder {
                            guard let rawText = blockTexts[bid]?.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !rawText.isEmpty,
                                  let rect = blockRects[bid] else { continue }
                            let key = uniqueKey("chat:\(sid):\(bid)")
                            let el = reuseOrMake(key: key)
                            el.isEnabled = false
                            el.accessibilityFrameInContainerSpace = rect
                            el.accessibilityLabel = rawText
                            el.accessibilityValue = nil
                            el.accessibilityTraits = .staticText
                            built.append(el)
                        }
                    }
                }
            }

            // 2. Project active interactive HitRegions ordered by container / FocusRegion
            let regionOrder: [FocusRegion] = scene.accessibilitySnapshot.containers.map(\.region)
            var orderedRegions: [HitRegion] = []
            var seenIndices = Set<Int>()

            func isEligibleHit(_ r: HitRegion) -> Bool {
                guard r.action != .artifactArea else { return false }
                guard isRectAllowedUnderCompactDrawer(r.rectPt, action: r.action, scene: scene) else { return false }
                // Avoid duplicate VoiceOver announcements when the field itself is projected in step 3
                if let targetFieldID = Self.secondaryFieldID(forFocusAction: r.action),
                   allowedSecondaryFieldIDs.contains(targetFieldID) {
                    return false
                }
                if r.action == .focusComposer && !drawerCovering && scope == .main && !scene.composerRectPt.isEmpty {
                    return false
                }
                return KeyboardFocusNavigator.isRegionAllowed(r, in: scope, scene: scene, windowSizePt: winSize)
            }

            for containerRegion in regionOrder {
                for (idx, r) in scene.hitRegions.enumerated() where r.region == containerRegion && isEligibleHit(r) {
                    if seenIndices.insert(idx).inserted {
                        orderedRegions.append(r)
                    }
                }
            }
            for (idx, r) in scene.hitRegions.enumerated() where isEligibleHit(r) {
                if seenIndices.insert(idx).inserted {
                    orderedRegions.append(r)
                }
            }

            for r in orderedRegions {
                let baseRect = r.clipRectPt.map { r.rectPt.intersection($0) } ?? r.rectPt
                let visible = baseRect.intersection(bounds)
                guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }

                let explicitLabel = (r.accessibilityLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedLabel = explicitLabel.isEmpty ? Self.fallbackAccessibilityLabel(for: r.action) : explicitLabel
                guard let label = resolvedLabel, !label.isEmpty else { continue }

                let actionKey = KeyboardFocusNavigator.resolvedBaseControlKey(for: r, windowSizePt: winSize) ?? "act:\(label)"
                let baseKey = r.id ?? actionKey
                let key = uniqueKey("hit:\(scope):\(baseKey):\(actionKey)")
                let el = reuseOrMake(key: key)
                el.action = r.action
                el.isEnabled = r.isEnabled
                el.accessibilityFrameInContainerSpace = visible
                el.accessibilityLabel = label
                el.accessibilityValue = Self.accessibilityValue(for: r.semantics)
                el.accessibilityTraits = Self.accessibilityTraits(for: r.semantics, isEnabled: r.isEnabled)
                built.append(el)
            }

            // 3. Project visible secondary text fields in active scope (redacting secure pairing codes & marking submitting fields disabled)
            for field in scene.secondaryTextFields {
                guard allowedSecondaryFieldIDs.contains(field.id) else { continue }
                let visible = field.frameRectPt.intersection(bounds)
                guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
                let isSubmitting = textInputDelegate?.isSecondaryFieldSubmitting(field.id) ?? false
                let key = uniqueKey("field:\(scope):\(field.id.rawValue)")
                let el = reuseOrMake(key: key)
                el.secondaryFieldID = field.id
                el.isEnabled = !isSubmitting
                el.accessibilityFrameInContainerSpace = visible
                el.accessibilityLabel = field.title.isEmpty ? field.placeholder : field.title
                if field.kind == .secure {
                    el.accessibilityValue = "Secure text field"
                } else if let liveText = textInputDelegate?.displayValueForVoiceOver(fieldID: field.id), !liveText.isEmpty {
                    el.accessibilityValue = liveText
                } else if let layoutText = field.layout?.sourceText, !layoutText.isEmpty {
                    el.accessibilityValue = layoutText
                } else {
                    el.accessibilityValue = field.placeholder
                }
                var traits: UIAccessibilityTraits = field.kind == .search ? [.searchField, .button] : .button
                if isSubmitting {
                    traits.insert(.notEnabled)
                }
                el.accessibilityTraits = traits
                built.append(el)
            }

            // 4. Project Sky Capsule composer when visible in `.main` scope and not obscured by compact drawer
            if scope == .main && !drawerCovering {
                let compVisible = scene.composerRectPt.intersection(bounds)
                if !compVisible.isNull, compVisible.width >= 20, compVisible.height >= 20 {
                    let key = uniqueKey("composer:main")
                    let el = reuseOrMake(key: key)
                    el.focusComposer = true
                    el.isEnabled = true
                    el.accessibilityFrameInContainerSpace = compVisible
                    el.accessibilityLabel = "Message composer"
                    let draft = latestAXState?.composerText ?? ""
                    el.accessibilityValue = draft.isEmpty ? "Message Superspace" : draft
                    el.accessibilityTraits = .button
                    built.append(el)
                }
            }

            // Explicitly invalidate any stale elements dropped from this generation so VoiceOver cannot invoke them
            for (oldKey, oldElement) in cachedAXElementsByID where nextCache[oldKey] == nil {
                oldElement.invalidate()
            }
            cachedAXElementsByID = nextCache
            cachedAXElements = built
            builtAXGeneration = latestAXGeneration
            return built
        }
        set {
            // Managed dynamically from latest RenderScene.
        }
    }

    private static func isStaticTextAllowed(
        _ item: AXStaticTextDescriptor,
        in scope: ActiveNavigationScope,
        scene: RenderScene
    ) -> Bool {
        switch scope {
        case .main:
            return true
        case .newSession, .pairHost, .goalLauncher:
            // `modalPromptRectPt` is only the focused input box; include all `.modal` headings, hints, and error labels!
            return item.region == .modal
        case .commandPalette:
            return !scene.commandPaletteRectPt.isEmpty && scene.commandPaletteRectPt.insetBy(dx: -4, dy: -4).intersects(item.rectPt)
        case .settings:
            return !scene.settingsSheetRectPt.isEmpty && scene.settingsSheetRectPt.insetBy(dx: -4, dy: -4).intersects(item.rectPt)
        case .orbQuickMenu:
            if let orbRect = scene.orbQuickMenuRectPt, !orbRect.isEmpty {
                return orbRect.insetBy(dx: -4, dy: -4).intersects(item.rectPt)
            }
            return false
        case .voiceMode:
            return item.region == .voiceMode || item.region == .approval || item.region == .slot || item.region == .modal
        case .documentReview:
            return item.region == .slot || item.region == .modal
        }
    }

    private static func isRegionAllowedForReadOnlyArea(_ region: FocusRegion, in scope: ActiveNavigationScope) -> Bool {
        switch scope {
        case .main:
            return region == .chatBody || region == .slot || region == .approval
        case .settings:
            return region == .slot || region == .modal
        case .documentReview:
            return region == .slot || region == .modal
        case .voiceMode:
            return region == .voiceMode || region == .approval || region == .slot
        default:
            return region == .modal
        }
    }

    private static func secondaryFieldID(forFocusAction action: HitAction) -> SecondaryTextFieldID? {
        switch action {
        case .modalSheetAction(.focusPairHostURL): return .pairHostURL
        case .modalSheetAction(.focusPairCode): return .pairHostCode
        case .modalSheetAction(.focusNewSessionPrompt): return .newSessionPrompt
        case .modalSheetAction(.focusNewSessionFolderSearch): return .newSessionFolderSearch
        case .modalSheetAction(.focusGoalObjective): return .goalObjective
        case .modalSheetAction(.focusGoalCheckCommand): return .goalCheckCommand
        case .settingsSurfaceAction(.focusSettingsSearch): return .settingsSearch
        case .settingsSurfaceAction(.focusSettingsNewProfileName): return .settingsNewProfileName
        case .focusDocumentReviewNote: return .documentReviewNote
        case .workSurfaceAction(.focusQuickCapture): return .workQuickCapture
        case .routineSurfaceAction(.focusComposerField(let field)): return field.secondaryFieldID
        default: return nil
        }
    }

    private static func fallbackAccessibilityLabel(for action: HitAction) -> String? {
        switch action {
        case .sendPrompt:
            return "Send Message"
        case .toggleVoice:
            return "Voice Input"
        case .enterVoiceMode:
            return "Enter Voice Mode"
        case .exitVoiceMode:
            return "Exit Voice Mode"
        case .voiceModeToggleMute:
            return "Toggle Mute"
        case .voiceModeOrbTap:
            return "Voice Orb"
        case .voiceModeToggleCaptions:
            return "Toggle Captions"
        case .openQRScanner:
            return "Scan QR Code"
        case .promptPairing:
            return "Pair Host"
        case .promptNewSession:
            return "New Session"
        case .toggleCommandPalette:
            return "Command Palette"
        case .closeSettings:
            return "Close Settings"
        case .toggleSlot(let kind):
            return "Toggle \(kind.label)"
        case .interruptTurn:
            return "Stop Turn"
        case .approveRequest(_, let remember, let mode, _, _):
            if let mode { return "Approve (\(mode))" }
            if remember == "always" { return "Always Allow" }
            if remember == "session" { return "Allow for Session" }
            return "Allow"
        case .denyRequest(_, let cancel, _, let ended):
            return ended ? "Dismiss" : (cancel ? "Cancel Turn" : "Deny")
        case .selectQuestionOption(_, _, let opt, _, _):
            return opt
        case .submitQuestionAnswers:
            return "Submit Answers"
        case .selectDiffFile(let path):
            return "Diff: \(path)"
        case .refreshDiffs:
            return "Refresh Changes"
        case .modalSheetAction(let m):
            switch m {
            case .dismissSheet: return "Close"
            case .submitPairCode: return "Pair Host"
            case .submitNewSession: return "Create Session"
            case .submitGoalLauncher: return "Start Goal"
            case .selectNewSessionFolder(let idx): return "Folder \(idx + 1)"
            case .toggleNewSessionFolderBrowser: return "Browse Folders"
            case .selectLocalDirAsFolder(let path): return "Select \((path as NSString).lastPathComponent)"
            case .navigateLocalDir(let path): return "Open \((path as NSString).lastPathComponent)"
            case .toggleNewSessionLocalBrowse: return "Browse Local Disk"
            case .refreshNewSessionOptions: return "Refresh Options"
            default: return nil
            }
        default:
            return nil
        }
    }

    private static func accessibilityTraits(for semantics: ControlSemantics, isEnabled: Bool) -> UIAccessibilityTraits {
        var traits: UIAccessibilityTraits = []
        switch semantics {
        case .button, .popUpButton, .menuItem:
            traits.insert(.button)
        case .switchToggle(let isOn):
            traits.insert(.button)
            if isOn { traits.insert(.selected) }
        case .radioOption(let selected, _):
            traits.insert(.button)
            if selected { traits.insert(.selected) }
        case .disclosure:
            traits.insert(.button)
        case .tab(let selected, _):
            traits.insert(.button)
            if selected { traits.insert(.selected) }
        case .link:
            traits.insert(.link)
        case .slider:
            traits.insert(.adjustable)
        case .progressIndicator:
            traits.insert(.updatesFrequently)
        case .image:
            traits.insert(.image)
        }
        if !isEnabled {
            traits.insert(.notEnabled)
        }
        return traits
    }

    private static func accessibilityValue(for semantics: ControlSemantics) -> String? {
        switch semantics {
        case .switchToggle(let isOn):
            return isOn ? "On" : "Off"
        case .disclosure(let expanded):
            return expanded ? "Expanded" : "Collapsed"
        case .popUpButton(let value):
            return value
        case .menuItem(let checked):
            return checked ? "Selected" : nil
        case .slider(let value, let minV, let maxV):
            let span = max(0.0001, maxV - minV)
            let pct = Int(((value - minV) / span * 100.0).rounded())
            return "\(max(0, min(100, pct)))%"
        case .progressIndicator(let value, let minV, let maxV):
            let span = max(0.0001, maxV - minV)
            let pct = Int(((value - minV) / span * 100.0).rounded())
            return "\(max(0, min(100, pct)))%"
        default:
            return nil
        }
    }
}
