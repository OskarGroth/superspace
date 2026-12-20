import CoreGraphics
import Foundation

// MARK: - Deterministic Semantic HitRegion IDs & Ghost-Click Diagnostics

public extension ControlSemantics {
    var kindName: String {
        switch self {
        case .button: return "button"
        case .switchToggle: return "switch"
        case .radioOption: return "radio"
        case .disclosure: return "disclosure"
        case .tab: return "tab"
        case .link: return "link"
        case .slider: return "slider"
        case .popUpButton: return "popUpButton"
        case .menuItem: return "menuItem"
        case .progressIndicator: return "progressIndicator"
        case .image: return "image"
        }
    }
}

public extension HitRegion {
    /// Visible clickable intersection between `rectPt` and optional `clipRectPt`.
    var effectiveClickableRectPt: CGRect {
        guard let clip = clipRectPt else { return rectPt }
        let inter = rectPt.intersection(clip)
        return inter.isNull ? .zero : inter
    }

    /// Deterministic base semantic ID used by `--agent-inspect` and `diagnoseClick`.
    /// Prefers explicit `id`, then `controlKey`, then a stable canonical slug from `action`/`region`/`accessibilityLabel`.
    var baseResolvedID: String {
        if let explicit = id, !explicit.isEmpty {
            return explicit
        }
        if let key = controlKey, !key.isEmpty {
            return key
        }
        return Self.deriveCanonicalID(action: action, region: region, label: accessibilityLabel)
    }

    private static func slug(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, 48))
        var prevSep = false
        for scalar in raw.lowercased().unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 48 && scalar.value <= 57) {
                out.unicodeScalars.append(scalar)
                prevSep = false
            } else if !prevSep && !out.isEmpty {
                out.append("-")
                prevSep = true
            }
            if out.count >= 48 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out
    }

    private static func deriveCanonicalID(action: HitAction, region: FocusRegion, label: String?) -> String {
        switch action {
        case .focusComposer:
            return "composer.focus"
        case .focusTerminal:
            return "terminal.focus"
        case .sendPrompt:
            return "composer.send"
        case .interruptTurn:
            return "composer.interrupt"
        case .toggleVoice:
            return "composer.voice"
        case .toggleTheme:
            return "topbar.theme"
        case .toggleFullscreen:
            return "stage.fullscreen"
        case .toggleSettings:
            return "topbar.settings"
        case .closeSettings:
            return "settings.close"
        case .toggleCommandPalette:
            return "topbar.command-palette"
        case .promptNewSession:
            return "sidebar.new-session"
        case .promptPairing:
            return "topbar.pair-host"
        case .selectSession(let sid):
            return "session.\(slug(sid))"
        case .selectArtifact(let aid):
            return "artifact.\(slug(aid))"
        case .toggleSlot(let kind):
            return "slot.toggle.\(slug(String(describing: kind)))"
        case .focusSlot(let idx):
            return "slot.focus.\(idx)"
        case .approveRequest(let reqId, let remember, let mode, _, _):
            let suffix = mode ?? remember ?? "allow"
            return "approval.allow.\(slug(reqId)).\(slug(suffix))"
        case .denyRequest(let reqId, let cancel, _, _):
            return "approval.\(cancel ? "cancel" : "deny").\(slug(reqId))"
        case .selectDiffFile(let path):
            return "diff.file.\(slug(path))"
        case .refreshDiffs:
            return "diff.refresh"
        case .toggleOrbQuickMenu:
            return "orb.quick-menu"
        case .dismissOrbQuickMenu:
            return "orb.quick-menu.dismiss"
        case .scrollToLatest:
            return "chat.scroll-latest"
        case .artifactArea:
            return "slot.artifact-area"
        default:
            if let lbl = label, !lbl.isEmpty {
                let s = slug(lbl)
                if !s.isEmpty {
                    return "\(region.rawValue).\(s)"
                }
            }
            let actionStr = slug(String(describing: action))
            return actionStr.isEmpty ? "\(region.rawValue).control" : "\(region.rawValue).\(actionStr)"
        }
    }
}

/// Structured Agent Ghost-Click diagnostic explaining why a click at `pointPt` succeeded or
/// was intercepted by another region (higher z-order, disabled, or clipped).
public struct GhostClickDiagnostic: Codable, Equatable, Sendable {
    public let target: String
    public let pointPt: [Double]
    public let visible: Bool
    public let enabled: Bool
    public let reachable: Bool
    public let actualWinner: String?
    public let interceptedBy: String?
    public let reason: String
    public let candidateCount: Int

    public init(
        target: String,
        pointPt: [Double],
        visible: Bool,
        enabled: Bool,
        reachable: Bool,
        actualWinner: String?,
        interceptedBy: String?,
        reason: String,
        candidateCount: Int
    ) {
        self.target = target
        self.pointPt = pointPt
        self.visible = visible
        self.enabled = enabled
        self.reachable = reachable
        self.actualWinner = actualWinner
        self.interceptedBy = interceptedBy
        self.reason = reason
        self.candidateCount = candidateCount
    }
}

/// Scope-aware pointer click resolution shared between AppKit click dispatch, `--agent-inspect`,
/// and `diagnoseClick` so overlay ownership (Command Palette, Document Review modal) is never bypassed.
public enum ScopedClickOutcome: Equatable {
    case hit(index: Int, region: HitRegion)
    case interceptedByOverlay(overlayID: String, dismissesOverlay: Bool)
    case none
}

public extension RenderScene {
    /// Returns a 1:1 array of unique deterministic semantic IDs parallel to `hitRegions`.
    /// Explicit `HitRegion.id` values are reserved first so generated `#2`, `#3`, ... suffixes
    /// can never collide with an explicit ID.
    static func deduplicatedHitRegionIDs(for regions: [HitRegion]) -> [String] {
        var reservedExplicit = Set<String>()
        reservedExplicit.reserveCapacity(regions.count)
        for region in regions {
            if let explicit = region.id, !explicit.isEmpty {
                reservedExplicit.insert(explicit)
            }
        }

        var assigned = Set<String>()
        assigned.reserveCapacity(regions.count)
        var baseCounters: [String: Int] = [:]
        var out: [String] = []
        out.reserveCapacity(regions.count)

        for region in regions {
            let hasExplicit = (region.id.map { !$0.isEmpty } ?? false)
            let base = region.baseResolvedID

            if hasExplicit && !assigned.contains(base) {
                assigned.insert(base)
                baseCounters[base] = max(baseCounters[base] ?? 0, 1)
                out.append(base)
                continue
            }

            if !hasExplicit && !reservedExplicit.contains(base) && !assigned.contains(base) {
                assigned.insert(base)
                baseCounters[base] = max(baseCounters[base] ?? 0, 1)
                out.append(base)
                continue
            }

            var k = max(2, (baseCounters[base] ?? 1) + 1)
            while true {
                let candidate = "\(base)#\(k)"
                if !reservedExplicit.contains(candidate) && !assigned.contains(candidate) {
                    assigned.insert(candidate)
                    baseCounters[base] = k
                    out.append(candidate)
                    break
                }
                k += 1
            }
        }
        return out
    }

    func deduplicatedHitRegionIDs() -> [String] {
        Self.deduplicatedHitRegionIDs(for: hitRegions)
    }

    func hitRegion(forID targetID: String) -> (index: Int, region: HitRegion)? {
        let ids = deduplicatedHitRegionIDs()
        for (idx, id) in ids.enumerated() where id == targetID {
            return (idx, hitRegions[idx])
        }
        return nil
    }

    /// Resolves what actually receives a pointer click at `pointPt` given the active modal/overlay scope.
    static func resolveScopedClick(
        in regions: [HitRegion],
        at pointPt: CGPoint,
        commandPaletteOpen: Bool = false,
        commandPaletteRectPt: CGRect = .zero,
        documentReviewActive: Bool = false
    ) -> ScopedClickOutcome {
        var winnerIndex: Int = -1
        var winnerZ: Int = Int.min
        for (idx, region) in regions.enumerated() {
            if let clip = region.clipRectPt, !clip.contains(pointPt) { continue }
            guard region.rectPt.contains(pointPt) else { continue }
            let effZ = region.zOrder ?? idx
            if winnerIndex < 0 || effZ > winnerZ || (effZ == winnerZ && idx > winnerIndex) {
                winnerIndex = idx
                winnerZ = effZ
            }
        }

        if commandPaletteOpen {
            if winnerIndex >= 0 {
                let top = regions[winnerIndex]
                switch top.action {
                case .executePaletteItem, .exitPaletteActionPanel:
                    return .hit(index: winnerIndex, region: top)
                default:
                    break
                }
            }
            if commandPaletteRectPt.contains(pointPt) {
                return .interceptedByOverlay(overlayID: "command-palette.surface", dismissesOverlay: false)
            }
            return .interceptedByOverlay(overlayID: "command-palette.backdrop", dismissesOverlay: true)
        }

        if documentReviewActive {
            if winnerIndex >= 0 {
                let top = regions[winnerIndex]
                switch top.action {
                case .submitDocumentReview, .openDocumentReviewFeedback, .cancelDocumentReviewFeedback, .retryDocumentReviewDelivery:
                    return .hit(index: winnerIndex, region: top)
                default:
                    return .interceptedByOverlay(overlayID: "document-review.modal", dismissesOverlay: false)
                }
            }
            return .interceptedByOverlay(overlayID: "document-review.modal", dismissesOverlay: false)
        }

        if winnerIndex >= 0 {
            return .hit(index: winnerIndex, region: regions[winnerIndex])
        }
        return .none
    }

    func resolveScopedClick(
        at pointPt: CGPoint,
        commandPaletteOpen: Bool = false,
        documentReviewActive: Bool = false
    ) -> ScopedClickOutcome {
        Self.resolveScopedClick(
            in: hitRegions,
            at: pointPt,
            commandPaletteOpen: commandPaletteOpen,
            commandPaletteRectPt: commandPaletteRectPt,
            documentReviewActive: documentReviewActive
        )
    }

    static func diagnoseClick(
        in regions: [HitRegion],
        at pointPt: CGPoint,
        intendedTargetID: String,
        commandPaletteOpen: Bool = false,
        commandPaletteRectPt: CGRect = .zero,
        documentReviewActive: Bool = false
    ) -> GhostClickDiagnostic {
        let ids = deduplicatedHitRegionIDs(for: regions)
        let targetIndex = ids.firstIndex(of: intendedTargetID)
        let targetRegion = targetIndex.map { regions[$0] }
        let visible = targetRegion != nil
        let enabled = targetRegion?.isEnabled ?? false

        var candidateCount = 0
        for region in regions {
            if let clip = region.clipRectPt, !clip.contains(pointPt) { continue }
            if region.rectPt.contains(pointPt) {
                candidateCount += 1
            }
        }

        let scoped = resolveScopedClick(
            in: regions,
            at: pointPt,
            commandPaletteOpen: commandPaletteOpen,
            commandPaletteRectPt: commandPaletteRectPt,
            documentReviewActive: documentReviewActive
        )

        let winnerIndex: Int?
        let winnerID: String?
        let overlayInterceptorID: String?
        switch scoped {
        case .hit(let idx, _):
            winnerIndex = idx
            winnerID = ids[idx]
            overlayInterceptorID = nil
        case .interceptedByOverlay(let overlayID, _):
            winnerIndex = nil
            winnerID = overlayID
            overlayInterceptorID = overlayID
        case .none:
            winnerIndex = nil
            winnerID = nil
            overlayInterceptorID = nil
        }

        let reachable: Bool
        let interceptedBy: String?
        let reason: String

        if !visible {
            reachable = false
            interceptedBy = winnerID
            reason = "targetNotInScene"
        } else if !enabled {
            reachable = false
            interceptedBy = (winnerIndex == targetIndex) ? nil : winnerID
            reason = "targetDisabled"
        } else if let tr = targetRegion, !tr.rectPt.contains(pointPt) {
            reachable = false
            interceptedBy = winnerID
            reason = "pointOutsideTargetBounds"
        } else if let tr = targetRegion, let clip = tr.clipRectPt, !clip.contains(pointPt) {
            reachable = false
            interceptedBy = winnerID
            reason = "clippedByAncestor"
        } else if let overlayID = overlayInterceptorID {
            reachable = false
            interceptedBy = overlayID
            reason = "interceptedByOverlay"
        } else if let wIdx = winnerIndex, let tIdx = targetIndex, wIdx == tIdx {
            reachable = true
            interceptedBy = nil
            reason = "ok"
        } else {
            reachable = false
            interceptedBy = winnerID
            reason = "higherZOrder"
        }

        return GhostClickDiagnostic(
            target: intendedTargetID,
            pointPt: [(Double(pointPt.x) * 10).rounded() / 10, (Double(pointPt.y) * 10).rounded() / 10],
            visible: visible,
            enabled: enabled,
            reachable: reachable,
            actualWinner: winnerID,
            interceptedBy: interceptedBy,
            reason: reason,
            candidateCount: candidateCount
        )
    }

    func diagnoseClick(
        at pointPt: CGPoint,
        intendedTargetID: String,
        commandPaletteOpen: Bool = false,
        documentReviewActive: Bool = false
    ) -> GhostClickDiagnostic {
        Self.diagnoseClick(
            in: hitRegions,
            at: pointPt,
            intendedTargetID: intendedTargetID,
            commandPaletteOpen: commandPaletteOpen,
            commandPaletteRectPt: commandPaletteRectPt,
            documentReviewActive: documentReviewActive
        )
    }
}

// MARK: - Headless Framebuffer Non-Blank Verification

public struct FramebufferCheckResult: Codable, Equatable, Sendable {
    public let passed: Bool
    public let lumaRange: Double
    public let minLuma: Double
    public let maxLuma: Double
    public let widthPx: Int
    public let heightPx: Int

    public init(passed: Bool, lumaRange: Double, minLuma: Double, maxLuma: Double, widthPx: Int, heightPx: Int) {
        self.passed = passed
        self.lumaRange = lumaRange
        self.minLuma = minLuma
        self.maxLuma = maxLuma
        self.widthPx = widthPx
        self.heightPx = heightPx
    }
}

public extension MetalRenderer {
    /// Verifies that a rendered `CGImage` is non-blank (contains meaningful luminance variation across a 32×32 grid).
    static func verifyNonBlankFramebuffer(_ image: CGImage) -> FramebufferCheckResult {
        let w = image.width
        let h = image.height
        guard w >= 4, h >= 4, let dataProvider = image.dataProvider, let cfData = dataProvider.data else {
            return FramebufferCheckResult(passed: false, lumaRange: 0, minLuma: 0, maxLuma: 0, widthPx: w, heightPx: h)
        }
        let bytesPerRow = image.bytesPerRow
        let bpp = max(4, image.bitsPerPixel / 8)
        let isLittleEndian32 = image.bitmapInfo.contains(.byteOrder32Little)
        guard let ptr = CFDataGetBytePtr(cfData) else {
            return FramebufferCheckResult(passed: false, lumaRange: 0, minLuma: 0, maxLuma: 0, widthPx: w, heightPx: h)
        }
        let byteLen = CFDataGetLength(cfData)

        let stepsX = min(32, w)
        let stepsY = min(32, h)
        var minL = 1.0
        var maxL = 0.0
        for sy in 0..<stepsY {
            let y = min(h - 1, (sy * h) / stepsY)
            let rowStart = y * bytesPerRow
            for sx in 0..<stepsX {
                let x = min(w - 1, (sx * w) / stepsX)
                let off = rowStart + x * bpp
                guard off + 3 < byteLen else { continue }
                let r: Double
                let g: Double
                let b: Double
                if isLittleEndian32 {
                    b = Double(ptr[off + 0]) / 255.0
                    g = Double(ptr[off + 1]) / 255.0
                    r = Double(ptr[off + 2]) / 255.0
                } else {
                    r = Double(ptr[off + 0]) / 255.0
                    g = Double(ptr[off + 1]) / 255.0
                    b = Double(ptr[off + 2]) / 255.0
                }
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if luma < minL { minL = luma }
                if luma > maxL { maxL = luma }
            }
        }
        let range = max(0.0, maxL - minL)
        return FramebufferCheckResult(
            passed: range > 0.025,
            lumaRange: (range * 1000.0).rounded() / 1000.0,
            minLuma: (minL * 1000.0).rounded() / 1000.0,
            maxLuma: (maxL * 1000.0).rounded() / 1000.0,
            widthPx: w,
            heightPx: h
        )
    }
}
