import Foundation
import CoreGraphics

public struct EdgeInsets: Equatable {
    public var top: Float
    public var right: Float
    public var bottom: Float
    public var left: Float

    public init(top: Float, right: Float, bottom: Float, left: Float) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    public static let zero = EdgeInsets(top: 0, right: 0, bottom: 0, left: 0)

    public static func all(_ value: Float) -> EdgeInsets {
        EdgeInsets(top: value, right: value, bottom: value, left: value)
    }

    public static func xy(_ horizontal: Float, _ vertical: Float) -> EdgeInsets {
        EdgeInsets(top: vertical, right: horizontal, bottom: vertical, left: horizontal)
    }

    public var horizontal: Float { left + right }
    public var vertical: Float { top + bottom }
}

/// First-class cross-platform hardware safe-area insets (macOS MacBook Pro camera notch,
/// future iOS Dynamic Island & Home Indicator) expressed in window-local top-left points.
public struct SafeAreaInsets: Equatable, Sendable {
    public var top: Float
    public var left: Float
    public var bottom: Float
    public var right: Float
    /// Exact hardware cutout rectangle in window-local top-left points (e.g., MBP notch `185×32pt`), or `.zero`.
    public var topCutoutRectPt: CGRect

    public init(
        top: Float = 0,
        left: Float = 0,
        bottom: Float = 0,
        right: Float = 0,
        topCutoutRectPt: CGRect = .zero
    ) {
        self.top = max(0, top)
        self.left = max(0, left)
        self.bottom = max(0, bottom)
        self.right = max(0, right)
        self.topCutoutRectPt = topCutoutRectPt
    }

    public static let zero = SafeAreaInsets()

    public var isEmpty: Bool {
        top <= 0.1 && left <= 0.1 && bottom <= 0.1 && right <= 0.1 && topCutoutRectPt.isEmpty
    }

    /// Returns the safe inner frame inside a `(windowW × windowH)` viewport.
    public func safeRect(windowW: Float, windowH: Float) -> CGRect {
        CGRect(
            x: CGFloat(left),
            y: CGFloat(top),
            width: CGFloat(max(1, windowW - left - right)),
            height: CGFloat(max(1, windowH - top - bottom))
        )
    }

    /// Computes exact hardware safe-area overlap between a window frame and its display (both in AppKit bottom-left screen coords).
    public static func computeOverlap(
        windowFrameScreen: CGRect,
        screenFrame: CGRect,
        screenSafeTop: CGFloat,
        screenSafeLeft: CGFloat = 0,
        screenSafeBottom: CGFloat = 0,
        screenSafeRight: CGFloat = 0,
        auxiliaryTopLeftScreen: CGRect? = nil,
        auxiliaryTopRightScreen: CGRect? = nil
    ) -> SafeAreaInsets {
        guard windowFrameScreen.width > 0 && windowFrameScreen.height > 0 else { return .zero }

        let unsafeTopMinY = screenFrame.maxY - max(0, screenSafeTop)
        let topOverlap = Float(max(0, min(windowFrameScreen.maxY, screenFrame.maxY) - max(windowFrameScreen.minY, unsafeTopMinY)))

        let unsafeBottomMaxY = screenFrame.minY + max(0, screenSafeBottom)
        let bottomOverlap = Float(max(0, min(windowFrameScreen.maxY, unsafeBottomMaxY) - max(windowFrameScreen.minY, screenFrame.minY)))

        let unsafeLeftMaxX = screenFrame.minX + max(0, screenSafeLeft)
        let leftOverlap = Float(max(0, min(windowFrameScreen.maxX, unsafeLeftMaxX) - max(windowFrameScreen.minX, screenFrame.minX)))

        let unsafeRightMinX = screenFrame.maxX - max(0, screenSafeRight)
        let rightOverlap = Float(max(0, min(windowFrameScreen.maxX, screenFrame.maxX) - max(windowFrameScreen.minX, unsafeRightMinX)))

        var cutoutLocal: CGRect = .zero
        if topOverlap > 0.5, let auxL = auxiliaryTopLeftScreen, let auxR = auxiliaryTopRightScreen, auxR.minX > auxL.maxX {
            let cutoutScreen = CGRect(
                x: auxL.maxX,
                y: min(auxL.minY, auxR.minY),
                width: auxR.minX - auxL.maxX,
                height: max(auxL.height, auxR.height)
            )
            let inter = cutoutScreen.intersection(windowFrameScreen)
            if !inter.isNull && inter.width > 1 && inter.height > 1 {
                // Convert from AppKit bottom-left screen coords into flipped top-left window-local points
                cutoutLocal = CGRect(
                    x: inter.minX - windowFrameScreen.minX,
                    y: windowFrameScreen.maxY - inter.maxY,
                    width: inter.width,
                    height: inter.height
                )
            }
        }

        return SafeAreaInsets(
            top: topOverlap,
            left: leftOverlap,
            bottom: bottomOverlap,
            right: rightOverlap,
            topCutoutRectPt: cutoutLocal
        )
    }
}

public enum Axis: Hashable {
    case horizontal
    case vertical
}

public enum Align: Hashable {
    case start
    case center
    case end
    case stretch
}

public enum Justify: Hashable {
    case start
    case center
    case end
    case spaceBetween
}

public struct LayoutBox {
    public var id: String?
    public var axis: Axis
    public var gap: Float
    public var padding: EdgeInsets
    public var align: Align
    public var justify: Justify
    public var width: Float?
    public var height: Float?
    public var minWidth: Float
    public var maxWidth: Float
    public var minHeight: Float
    public var flexGrow: Float
    public var flexShrink: Float
    public var children: [LayoutBox]

    public init(
        id: String? = nil,
        axis: Axis = .vertical,
        gap: Float = 0,
        padding: EdgeInsets = .zero,
        align: Align = .stretch,
        justify: Justify = .start,
        width: Float? = nil,
        height: Float? = nil,
        minWidth: Float = 0,
        maxWidth: Float = .greatestFiniteMagnitude,
        minHeight: Float = 0,
        flexGrow: Float = 0,
        flexShrink: Float = 1,
        children: [LayoutBox] = []
    ) {
        self.id = id
        self.axis = axis
        self.gap = gap
        self.padding = padding
        self.align = align
        self.justify = justify
        self.width = width
        self.height = height
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.minHeight = minHeight
        self.flexGrow = flexGrow
        self.flexShrink = flexShrink
        self.children = children
    }
}

public struct ResolvedRect {
    public let id: String?
    public let frame: CGRect
    public let children: [ResolvedRect]

    public init(id: String?, frame: CGRect, children: [ResolvedRect]) {
        self.id = id
        self.frame = frame
        self.children = children
    }

    public func rect(for id: String) -> CGRect? {
        if self.id == id { return frame }
        for child in children {
            if let found = child.rect(for: id) {
                return found
            }
        }
        return nil
    }
}

/// Zero-dependency Flexbox / Stack / Grid layout engine for Metal UI surfaces.
public enum FlexLayout {
    public struct ScrollViewport: Equatable {
        public var contentHeight: Float
        public var viewportHeight: Float
        public var scrollOffset: Float

        public init(contentHeight: Float = 0, viewportHeight: Float = 0, scrollOffset: Float = 0) {
            self.contentHeight = contentHeight
            self.viewportHeight = viewportHeight
            self.scrollOffset = scrollOffset
        }

        public var maxOffset: Float {
            max(0, contentHeight - viewportHeight)
        }

        public func isVisible(y: Float, height: Float, margin: Float = 40) -> Bool {
            let viewTop = scrollOffset - margin
            let viewBottom = scrollOffset + viewportHeight + margin
            return (y + height) >= viewTop && y <= viewBottom
        }

        public mutating func clampOffset() {
            scrollOffset = min(maxOffset, max(0, scrollOffset))
        }
    }

    public static func compute(_ root: LayoutBox, in bounds: CGRect) -> ResolvedRect {
        let clampedMaxW = max(root.minWidth, root.maxWidth)
        let rootW: Float = root.width.map { clamp($0, min: root.minWidth, max: clampedMaxW) }
            ?? clamp(Float(bounds.width), min: root.minWidth, max: clampedMaxW)
        let rootH: Float = root.height.map { max($0, root.minHeight) }
            ?? max(Float(bounds.height), root.minHeight)
        let rootFrame = CGRect(
            x: bounds.origin.x,
            y: bounds.origin.y,
            width: CGFloat(max(0, rootW)),
            height: CGFloat(max(0, rootH))
        )
        return resolve(root, in: rootFrame)
    }

    public static func computeGrid(
        itemCount: Int,
        columns: Int,
        gapX: Float,
        gapY: Float,
        itemHeight: Float,
        in bounds: CGRect
    ) -> [CGRect] {
        guard itemCount > 0, columns > 0 else { return [] }
        let totalGapX = gapX * Float(columns - 1)
        let cellW = max(0, (Float(bounds.width) - totalGapX) / Float(columns))
        let cellH = max(0, itemHeight)
        let stepX = cellW + gapX
        let stepY = cellH + gapY

        var rects: [CGRect] = []
        rects.reserveCapacity(itemCount)
        for i in 0..<itemCount {
            let col = i % columns
            let row = i / columns
            let x = bounds.origin.x + CGFloat(Float(col) * stepX)
            let y = bounds.origin.y + CGFloat(Float(row) * stepY)
            rects.append(CGRect(x: x, y: y, width: CGFloat(cellW), height: CGFloat(cellH)))
        }
        return rects
    }

    // MARK: - Two-pass flex layout

    private static func resolve(_ box: LayoutBox, in frame: CGRect) -> ResolvedRect {
        let count = box.children.count
        if count == 0 {
            return ResolvedRect(id: box.id, frame: frame, children: [])
        }

        let innerX = frame.origin.x + CGFloat(box.padding.left)
        let innerY = frame.origin.y + CGFloat(box.padding.top)
        let innerW = max(0, Float(frame.size.width) - box.padding.horizontal)
        let innerH = max(0, Float(frame.size.height) - box.padding.vertical)

        let isHorizontal = (box.axis == .horizontal)
        let availMain = isHorizontal ? innerW : innerH
        let availCross = isHorizontal ? innerH : innerW
        let totalGap = count > 1 ? box.gap * Float(count - 1) : 0
        let usableMain = max(0, availMain - totalGap)

        // Pass 1: Measure base main-axis sizes (fixed sizes + intrinsic/min sizes)
        var mainSizes = [Float](repeating: 0, count: count)
        var minMains = [Float](repeating: 0, count: count)
        var maxMains = [Float](repeating: .greatestFiniteMagnitude, count: count)
        var usedMain: Float = 0

        for i in 0..<count {
            let child = box.children[i]
            if isHorizontal {
                let minM = max(0, child.minWidth)
                let maxM = max(minM, child.maxWidth)
                minMains[i] = minM
                maxMains[i] = maxM
                let base: Float
                if let explicitW = child.width {
                    base = clamp(explicitW, min: minM, max: maxM)
                } else if child.flexGrow > 0 {
                    base = minM
                } else {
                    base = clamp(intrinsicWidth(of: child), min: minM, max: maxM)
                }
                mainSizes[i] = base
                usedMain += base
            } else {
                let minM = max(0, child.minHeight)
                minMains[i] = minM
                maxMains[i] = .greatestFiniteMagnitude
                let base: Float
                if let explicitH = child.height {
                    base = max(minM, explicitH)
                } else if child.flexGrow > 0 {
                    base = minM
                } else {
                    base = max(minM, intrinsicHeight(of: child))
                }
                mainSizes[i] = base
                usedMain += base
            }
        }

        // Pass 2: Distribute remaining space via flexGrow, or shrink proportionally via flexShrink
        let delta = usableMain - usedMain
        if delta > 0.001 {
            distributeGrow(
                children: box.children,
                mainSizes: &mainSizes,
                maxMains: maxMains,
                remaining: delta
            )
        } else if delta < -0.001 {
            distributeShrink(
                children: box.children,
                mainSizes: &mainSizes,
                minMains: minMains,
                overflow: -delta
            )
        }

        // Compute main-axis justification
        var sumFinalMain: Float = 0
        for s in mainSizes { sumFinalMain += s }
        let freeMain = max(0, availMain - (sumFinalMain + totalGap))

        var cursor: Float = 0
        var stepGap: Float = box.gap
        switch box.justify {
        case .start:
            cursor = 0
        case .center:
            cursor = freeMain * 0.5
        case .end:
            cursor = freeMain
        case .spaceBetween:
            cursor = 0
            if count > 1 {
                stepGap = box.gap + (freeMain / Float(count - 1))
            }
        }

        // Position children along main & cross axes and recurse
        var resolvedChildren: [ResolvedRect] = []
        resolvedChildren.reserveCapacity(count)

        for i in 0..<count {
            let child = box.children[i]
            let mainSize = max(0, mainSizes[i])

            let crossSize: Float
            if isHorizontal {
                let minC = max(0, child.minHeight)
                if let explicitH = child.height {
                    crossSize = max(minC, explicitH)
                } else if box.align == .stretch {
                    crossSize = max(minC, availCross)
                } else {
                    crossSize = max(minC, intrinsicHeight(of: child))
                }
            } else {
                let minC = max(0, child.minWidth)
                let maxC = max(minC, child.maxWidth)
                if let explicitW = child.width {
                    crossSize = clamp(explicitW, min: minC, max: maxC)
                } else if box.align == .stretch {
                    crossSize = clamp(availCross, min: minC, max: maxC)
                } else {
                    crossSize = clamp(intrinsicWidth(of: child), min: minC, max: maxC)
                }
            }

            let crossOffset: Float
            switch box.align {
            case .start, .stretch:
                crossOffset = 0
            case .center:
                crossOffset = (availCross - crossSize) * 0.5
            case .end:
                crossOffset = availCross - crossSize
            }

            let childFrame: CGRect
            if isHorizontal {
                childFrame = CGRect(
                    x: innerX + CGFloat(cursor),
                    y: innerY + CGFloat(crossOffset),
                    width: CGFloat(mainSize),
                    height: CGFloat(crossSize)
                )
            } else {
                childFrame = CGRect(
                    x: innerX + CGFloat(crossOffset),
                    y: innerY + CGFloat(cursor),
                    width: CGFloat(crossSize),
                    height: CGFloat(mainSize)
                )
            }

            resolvedChildren.append(resolve(child, in: childFrame))
            cursor += mainSize + stepGap
        }

        return ResolvedRect(id: box.id, frame: frame, children: resolvedChildren)
    }

    private static func distributeGrow(
        children: [LayoutBox],
        mainSizes: inout [Float],
        maxMains: [Float],
        remaining: Float
    ) {
        let count = children.count
        var frozen = [Bool](repeating: false, count: count)
        for i in 0..<count {
            if children[i].flexGrow <= 0 || mainSizes[i] >= maxMains[i] {
                frozen[i] = true
            }
        }

        var leftover = remaining
        for _ in 0..<count {
            if leftover <= 0.001 { break }
            var totalGrow: Float = 0
            for i in 0..<count where !frozen[i] {
                totalGrow += children[i].flexGrow
            }
            if totalGrow <= 0 { break }

            var hitClamp = false
            var consumed: Float = 0
            for i in 0..<count where !frozen[i] {
                let add = leftover * (children[i].flexGrow / totalGrow)
                let candidate = mainSizes[i] + add
                if candidate > maxMains[i] {
                    let clampedAdd = max(0, maxMains[i] - mainSizes[i])
                    mainSizes[i] = maxMains[i]
                    frozen[i] = true
                    consumed += clampedAdd
                    hitClamp = true
                }
            }

            if hitClamp {
                leftover = max(0, leftover - consumed)
            } else {
                for i in 0..<count where !frozen[i] {
                    mainSizes[i] += leftover * (children[i].flexGrow / totalGrow)
                }
                break
            }
        }
    }

    private static func distributeShrink(
        children: [LayoutBox],
        mainSizes: inout [Float],
        minMains: [Float],
        overflow: Float
    ) {
        let count = children.count
        var frozen = [Bool](repeating: false, count: count)
        for i in 0..<count {
            if children[i].flexShrink <= 0 || mainSizes[i] <= minMains[i] {
                frozen[i] = true
            }
        }

        var remainingOverflow = overflow
        for _ in 0..<count {
            if remainingOverflow <= 0.001 { break }
            var totalWeight: Float = 0
            for i in 0..<count where !frozen[i] {
                let basis = max(1, mainSizes[i])
                totalWeight += children[i].flexShrink * basis
            }
            if totalWeight <= 0 { break }

            var hitClamp = false
            var reduced: Float = 0
            for i in 0..<count where !frozen[i] {
                let weight = children[i].flexShrink * max(1, mainSizes[i])
                let sub = remainingOverflow * (weight / totalWeight)
                let candidate = mainSizes[i] - sub
                if candidate < minMains[i] {
                    let actualSub = max(0, mainSizes[i] - minMains[i])
                    mainSizes[i] = minMains[i]
                    frozen[i] = true
                    reduced += actualSub
                    hitClamp = true
                }
            }

            if hitClamp {
                remainingOverflow = max(0, remainingOverflow - reduced)
            } else {
                for i in 0..<count where !frozen[i] {
                    let weight = children[i].flexShrink * max(1, mainSizes[i])
                    mainSizes[i] = max(minMains[i], mainSizes[i] - remainingOverflow * (weight / totalWeight))
                }
                break
            }
        }
    }

    private static func intrinsicWidth(of box: LayoutBox) -> Float {
        let minW = max(0, box.minWidth)
        let maxW = max(minW, box.maxWidth)
        if let explicitW = box.width {
            return clamp(explicitW, min: minW, max: maxW)
        }
        guard !box.children.isEmpty else {
            return clamp(box.padding.horizontal, min: minW, max: maxW)
        }
        let contentW: Float
        if box.axis == .horizontal {
            var sum: Float = 0
            for child in box.children {
                sum += intrinsicWidth(of: child)
            }
            let totalGap = box.children.count > 1 ? box.gap * Float(box.children.count - 1) : 0
            contentW = sum + totalGap
        } else {
            var widest: Float = 0
            for child in box.children {
                widest = max(widest, intrinsicWidth(of: child))
            }
            contentW = widest
        }
        return clamp(contentW + box.padding.horizontal, min: minW, max: maxW)
    }

    private static func intrinsicHeight(of box: LayoutBox) -> Float {
        let minH = max(0, box.minHeight)
        if let explicitH = box.height {
            return max(minH, explicitH)
        }
        guard !box.children.isEmpty else {
            return max(minH, box.padding.vertical)
        }
        let contentH: Float
        if box.axis == .vertical {
            var sum: Float = 0
            for child in box.children {
                sum += intrinsicHeight(of: child)
            }
            let totalGap = box.children.count > 1 ? box.gap * Float(box.children.count - 1) : 0
            contentH = sum + totalGap
        } else {
            var tallest: Float = 0
            for child in box.children {
                tallest = max(tallest, intrinsicHeight(of: child))
            }
            contentH = tallest
        }
        return max(minH, contentH + box.padding.vertical)
    }

    @inline(__always)
    private static func clamp(_ value: Float, min lo: Float, max hi: Float) -> Float {
        Swift.min(hi, Swift.max(lo, value))
    }
}

public typealias ScrollViewport = FlexLayout.ScrollViewport
