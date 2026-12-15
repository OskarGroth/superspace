import Foundation
import CoreGraphics

// MARK: - Embodied Desktop Phase 4 Engine (Pure Swift — Zero AppKit / SwiftUI / Vision)

// MARK: 1. Strict Loopback MLX Pointer URL Validator (`DesktopLoopbackURLValidator`)

/// Strictly validates optional local MLX pointer server URLs.
///
/// Security invariant (fail-closed):
/// - Accepts ONLY `http://127.0.0.1[:port]/...`, `http://localhost[:port]/...`, and `http://[::1][:port]/...`.
/// - Rejects `https://` and all non-`http` schemes, non-loopback hosts, embedded credentials (`user:pass@`),
///   control characters/whitespace, and invalid ports (`<= 0` or `> 65535`).
public enum DesktopLoopbackURLValidator {
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0.properties.isWhitespace }) else {
            return nil
        }

        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http",
              comps.user == nil,
              comps.password == nil,
              let rawHost = comps.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }

        // Reject embedded '@' inside authority even if URLComponents accepted an unusual encoding.
        if let schemeRange = trimmed.range(of: "://") {
            let afterScheme = trimmed[schemeRange.upperBound...]
            let authority = afterScheme.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first ?? ""
            if authority.contains("@") {
                return nil
            }
        }

        let normalizedHost: String
        if rawHost.hasPrefix("[") && rawHost.hasSuffix("]") {
            normalizedHost = String(rawHost.dropFirst().dropLast())
        } else {
            normalizedHost = rawHost
        }

        guard normalizedHost == "127.0.0.1"
            || normalizedHost == "localhost"
            || normalizedHost == "::1" else {
            return nil
        }

        if let port = comps.port {
            guard port >= 1 && port <= 65_535 else { return nil }
        }

        return comps.url
    }

    public static func isValid(_ raw: String) -> Bool {
        validate(raw) != nil
    }

    public static func isValid(_ url: URL) -> Bool {
        validate(url.absoluteString) != nil
    }

    public static func normalizedURLString(_ raw: String) -> String? {
        validate(raw)?.absoluteString
    }
}

// MARK: 2. Strict Private Tailscale / Loopback Remote Origin Validator (`DesktopRemoteOriginValidator`)

/// Strictly validates host origins permitted for Embodied Desktop bridge connections and remote supervision.
///
/// Security invariant (AGENTS.md Private Network Only — fail-closed):
/// - Accepts ONLY:
///   - Loopback: `http://localhost[:port]`, `http://127.0.0.1[:port]`, `http://[::1][:port]`
///   - Tailscale Serve DNS: `https://<label>.ts.net[:port]` (strict valid DNS labels, HTTPS required)
///   - Tailscale CGNAT IPv4 (`100.64.0.0/10`: `100.64.0.0` .. `100.127.255.255`) over `http` or `https`
/// - Rejects ALL public internet domains/IPs, non-Tailscale IPs (`100.63.x.x`, `100.128.x.x`, `8.8.8.8`),
///   embedded credentials, non-HTTP(S) schemes, and invalid ports.
public enum DesktopRemoteOriginValidator {
    /// Returns `true` strictly for valid Tailscale MagicDNS / Serve hostnames (`<label>.<tailnet>.ts.net`).
    public static func isValidTailscaleDomain(_ host: String) -> Bool {
        let h = host.lowercased()
        guard h.count > 7, h.hasSuffix(".ts.net"), !h.hasSuffix("..ts.net"), !h.hasPrefix(".") else {
            return false
        }
        let labels = h.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 3 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63, !label.hasPrefix("-"), !label.hasSuffix("-") else {
                return false
            }
            guard label.unicodeScalars.allSatisfy({
                ($0.value >= 97 && $0.value <= 122) || // a-z
                ($0.value >= 48 && $0.value <= 57) ||  // 0-9
                $0.value == 45                         // -
            }) else {
                return false
            }
        }
        return true
    }

    /// Returns `true` strictly for dotted-quad IPv4 addresses inside Tailscale's CGNAT range `100.64.0.0/10`
    /// (`100.64.0.0` through `100.127.255.255`), rejecting octal leading-zero forms and out-of-range octets.
    public static func isTailscaleCGNATIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return false }
            if part.count > 1 && part.first == "0" {
                return false
            }
            guard part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let val = Int(part),
                  val >= 0 && val <= 255 else {
                return false
            }
            octets.append(val)
        }
        return octets[0] == 100 && octets[1] >= 64 && octets[1] <= 127
    }

    /// Returns `true` for loopback hostnames/IPs (`localhost`, `127.0.0.1`, `::1`).
    public static func isLoopbackHostName(_ host: String) -> Bool {
        let h = stripIPv6Brackets(host.lowercased())
        return h == "localhost" || h == "127.0.0.1" || h == "::1"
    }

    /// Validates a raw URL string and returns its canonical origin URL (`scheme://host[:port]`), or `nil` if rejected.
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return nil }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0.properties.isWhitespace }) else {
            return nil
        }

        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              comps.user == nil,
              comps.password == nil,
              let rawHost = comps.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }

        if let schemeRange = trimmed.range(of: "://") {
            let afterScheme = trimmed[schemeRange.upperBound...]
            let authority = afterScheme.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first ?? ""
            if authority.contains("@") {
                return nil
            }
        }

        if let port = comps.port {
            guard port >= 1 && port <= 65_535 else { return nil }
        }

        let host = stripIPv6Brackets(rawHost)
        let allowed: Bool
        if isLoopbackHostName(host) {
            allowed = (scheme == "http" || scheme == "https")
        } else if isValidTailscaleDomain(host) {
            // Tailscale Serve domains must always use HTTPS.
            allowed = (scheme == "https")
        } else if isTailscaleCGNATIPv4(host) {
            allowed = (scheme == "http" || scheme == "https")
        } else {
            allowed = false
        }
        guard allowed else { return nil }

        let formattedHost = host.contains(":") ? "[\(host)]" : host
        let originString: String
        if let port = comps.port {
            originString = "\(scheme)://\(formattedHost):\(port)"
        } else {
            originString = "\(scheme)://\(formattedHost)"
        }
        return URL(string: originString)
    }

    public static func validate(_ url: URL) -> URL? {
        validate(url.absoluteString)
    }

    public static func isAllowed(_ raw: String) -> Bool {
        validate(raw) != nil
    }

    public static func isAllowed(_ url: URL) -> Bool {
        validate(url) != nil
    }

    /// Returns `true` strictly when `url` is a validated REMOTE Tailscale host (`https://*.ts.net` or `100.64.0.0/10`)
    /// and NOT local loopback. Used to decide when to activate `DesktopRemoteBridgeTransport`.
    public static func isRemoteTailscaleHost(_ url: URL) -> Bool {
        guard let validated = validate(url),
              let rawHost = validated.host?.lowercased() else {
            return false
        }
        let host = stripIPv6Brackets(rawHost)
        return isValidTailscaleDomain(host) || isTailscaleCGNATIPv4(host)
    }

    public static func normalizedOrigin(_ url: URL) -> String? {
        guard let validated = validate(url),
              let scheme = validated.scheme?.lowercased(),
              let rawHost = validated.host?.lowercased() else {
            return nil
        }
        let host = stripIPv6Brackets(rawHost)
        let formattedHost = host.contains(":") ? "[\(host)]" : host
        if let port = validated.port {
            return "\(scheme)://\(formattedHost):\(port)"
        }
        return "\(scheme)://\(formattedHost)"
    }

    private static func stripIPv6Brackets(_ host: String) -> String {
        if host.hasPrefix("[") && host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}

// MARK: 3. Pure-Swift OCR Candidate Ranking & 16pt AX Coordinate Grounding (`DesktopPointerGrounding`)

/// Pure-value OCR text bounding box extracted from an on-device Vision pass (or local MLX pointer),
/// expressed in top-left global screen/window points (`centerX`, `centerY`, `width`, `height`).
public struct DesktopOCRCandidate: Equatable, Sendable, Codable {
    public let text: String
    public let centerX: Double
    public let centerY: Double
    public let width: Double
    public let height: Double
    public let confidence: Double

    public init(
        text: String,
        centerX: Double,
        centerY: Double,
        width: Double,
        height: Double,
        confidence: Double
    ) {
        self.text = text
        self.centerX = centerX
        self.centerY = centerY
        self.width = width
        self.height = height
        self.confidence = confidence
    }

    public var centerPt: CGPoint {
        CGPoint(x: centerX, y: centerY)
    }

    public var rectPt: CGRect {
        let w = width.isFinite ? max(0, width) : 0
        let h = height.isFinite ? max(0, height) : 0
        let cx = centerX.isFinite ? centerX : 0
        let cy = centerY.isFinite ? centerY : 0
        return CGRect(x: cx - w * 0.5, y: cy - h * 0.5, width: w, height: h)
    }
}

/// Outcome of verifying a predicted pointer coordinate against live `DesktopElementTable` controls.
public struct DesktopGroundingVerification: Equatable, Sendable, Codable {
    public let verifiedWithinPt: Bool
    public let matchedElementNumber: Int?
    public let distancePt: Double?

    public init(
        verifiedWithinPt: Bool,
        matchedElementNumber: Int?,
        distancePt: Double?
    ) {
        self.verifiedWithinPt = verifiedWithinPt
        self.matchedElementNumber = matchedElementNumber
        self.distancePt = distancePt
    }
}

/// Ranked OCR match selected by `DesktopPointerGrounding.bestOCRMatch(instruction:candidates:)`.
public struct DesktopOCRMatchResult: Equatable, Sendable, Codable {
    public let candidate: DesktopOCRCandidate
    public let score: Double

    public init(candidate: DesktopOCRCandidate, score: Double) {
        self.candidate = candidate
        self.score = score
    }
}

/// Ranked AX element fallback match selected when OCR text is unavailable or does not match.
public struct DesktopElementMatchResult: Equatable, Sendable, Codable {
    public let element: DesktopElementInfo
    public let score: Double

    public init(element: DesktopElementInfo, score: Double) {
        self.element = element
        self.score = score
    }
}

/// Pure-Swift coordinate grounding and OCR/AX instruction matching engine.
///
/// Contains ZERO Vision/AppKit/SwiftUI imports so all scoring and 16pt AX verification logic is
/// 100% deterministic and unit-testable inside `SuperspaceCore`.
public enum DesktopPointerGrounding {
    public static let defaultTolerancePt: Double = 16.0
    public static let defaultMinOCRConfidence: Double = 0.25

    private static let instructionStopWords: Set<String> = [
        "click", "press", "tap", "select", "choose", "hit", "push", "open", "focus",
        "toggle", "check", "uncheck", "hover", "point", "find", "locate", "go", "to",
        "on", "in", "into", "at", "the", "a", "an", "button", "link", "tab", "menu",
        "item", "field", "input", "box", "icon", "control", "option", "row", "label"
    ]

    /// Checks whether `pointPt` falls inside or within `tolerancePt` (default `16.0pt`) of any live
    /// `DesktopElementInfo` bounding rectangle.
    ///
    /// Breaks exact distance ties deterministically in favor of smaller bounding area (preferring
    /// a concrete button inside a larger container row), then lower element number `#n`.
    public static func verifyGrounding(
        pointPt: CGPoint,
        elements: [DesktopElementInfo],
        tolerancePt: Double = defaultTolerancePt
    ) -> DesktopGroundingVerification {
        guard pointPt.x.isFinite, pointPt.y.isFinite, !elements.isEmpty else {
            return DesktopGroundingVerification(verifiedWithinPt: false, matchedElementNumber: nil, distancePt: nil)
        }
        let tol = tolerancePt.isFinite ? max(0.0, tolerancePt) : defaultTolerancePt
        let px = Double(pointPt.x)
        let py = Double(pointPt.y)

        var bestElement: DesktopElementInfo? = nil
        var bestDistance: Double = .infinity
        var bestArea: Double = .infinity

        for el in elements {
            guard el.x.isFinite, el.y.isFinite, el.w.isFinite, el.h.isFinite, el.w >= 0, el.h >= 0 else {
                continue
            }
            let dist = pointToRectDistance(px: px, py: py, rx: el.x, ry: el.y, rw: el.w, rh: el.h)
            let area = el.w * el.h

            let isBetter: Bool
            if bestElement == nil {
                isBetter = true
            } else if abs(dist - bestDistance) > 1e-6 {
                isBetter = dist < bestDistance
            } else if abs(area - bestArea) > 1e-6 {
                isBetter = area < bestArea
            } else {
                isBetter = el.n < (bestElement?.n ?? Int.max)
            }

            if isBetter {
                bestElement = el
                bestDistance = dist
                bestArea = area
            }
        }

        guard let matched = bestElement, bestDistance.isFinite else {
            return DesktopGroundingVerification(verifiedWithinPt: false, matchedElementNumber: nil, distancePt: nil)
        }

        let verified = bestDistance <= tol + 1e-9
        return DesktopGroundingVerification(
            verifiedWithinPt: verified,
            matchedElementNumber: verified ? matched.n : nil,
            distancePt: bestDistance
        )
    }

    /// Tokenizes and ranks OCR text boxes against a natural-language pointing instruction,
    /// preferring exact and substring matches while rejecting low-confidence noise.
    public static func bestOCRMatch(
        instruction: String,
        candidates: [DesktopOCRCandidate],
        minConfidence: Double = defaultMinOCRConfidence
    ) -> DesktopOCRMatchResult? {
        let query = buildQuery(from: instruction)
        guard !query.rawNormalized.isEmpty else { return nil }
        let floorConf = minConfidence.isFinite ? max(0.0, min(1.0, minConfidence)) : defaultMinOCRConfidence

        var best: DesktopOCRMatchResult? = nil
        var bestArea: Double = .infinity

        for cand in candidates {
            guard cand.centerX.isFinite, cand.centerY.isFinite,
                  cand.width.isFinite, cand.height.isFinite,
                  cand.confidence.isFinite else {
                continue
            }
            let conf = max(0.0, min(1.0, cand.confidence))
            guard conf >= floorConf else { continue }

            guard let textScore = scoreCandidateText(cand.text, against: query) else {
                continue
            }
            // Combine textual relevance with OCR confidence so exact matches beat noisy high-confidence text
            // while cleanly breaking ties in favor of higher OCR confidence.
            let combined = textScore * (0.72 + 0.28 * conf)
            guard combined >= 0.28 else { continue }

            let area = max(0, cand.width) * max(0, cand.height)
            let isBetter: Bool
            if let existing = best {
                if abs(combined - existing.score) > 1e-6 {
                    isBetter = combined > existing.score
                } else if abs(conf - existing.candidate.confidence) > 1e-6 {
                    isBetter = conf > existing.candidate.confidence
                } else if cand.text.count != existing.candidate.text.count {
                    isBetter = cand.text.count < existing.candidate.text.count
                } else {
                    isBetter = area < bestArea
                }
            } else {
                isBetter = true
            }

            if isBetter {
                best = DesktopOCRMatchResult(candidate: cand, score: min(1.0, combined))
                bestArea = area
            }
        }

        return best
    }

    /// Pure-Swift AX fallback matcher ranking live `DesktopElementInfo` controls against an instruction
    /// when Vision OCR finds no matching text.
    public static func bestElementMatch(
        instruction: String,
        elements: [DesktopElementInfo]
    ) -> DesktopElementMatchResult? {
        let query = buildQuery(from: instruction)
        guard !query.rawNormalized.isEmpty else { return nil }

        var best: DesktopElementMatchResult? = nil

        for el in elements {
            guard el.x.isFinite, el.y.isFinite, el.w.isFinite, el.h.isFinite, el.w > 0, el.h > 0 else {
                continue
            }
            guard el.name != "[redacted]" else { continue }
            guard let textScore = scoreCandidateText(el.name, against: query) else {
                continue
            }
            let actionableBoost: Double = DesktopElementOrdering.isActionableRole(el.role) ? 1.0 : 0.88
            let enabledBoost: Double = (el.enabled == false) ? 0.85 : 1.0
            let combined = textScore * actionableBoost * enabledBoost
            guard combined >= 0.30 else { continue }

            if let existing = best {
                if abs(combined - existing.score) > 1e-6 {
                    if combined > existing.score {
                        best = DesktopElementMatchResult(element: el, score: min(1.0, combined))
                    }
                } else if el.n < existing.element.n {
                    best = DesktopElementMatchResult(element: el, score: min(1.0, combined))
                }
            } else {
                best = DesktopElementMatchResult(element: el, score: min(1.0, combined))
            }
        }

        return best
    }

    // MARK: Private Helpers

    private struct NormalizedQuery {
        let rawNormalized: String
        let targetNormalized: String
        let targetTokens: [String]
    }

    private static func pointToRectDistance(
        px: Double,
        py: Double,
        rx: Double,
        ry: Double,
        rw: Double,
        rh: Double
    ) -> Double {
        let dx: Double
        if px < rx {
            dx = rx - px
        } else if px > rx + rw {
            dx = px - (rx + rw)
        } else {
            dx = 0.0
        }

        let dy: Double
        if py < ry {
            dy = ry - py
        } else if py > ry + rh {
            dy = py - (ry + rh)
        } else {
            dy = 0.0
        }

        return hypot(dx, dy)
    }

    private static func tokenize(_ raw: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in raw.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func buildQuery(from instruction: String) -> NormalizedQuery {
        let rawTokens = tokenize(instruction)
        let rawNorm = rawTokens.joined(separator: " ")
        let filtered = rawTokens.filter { !instructionStopWords.contains($0) }
        let targetTokens = filtered.isEmpty ? rawTokens : filtered
        let targetNorm = targetTokens.joined(separator: " ")
        return NormalizedQuery(rawNormalized: rawNorm, targetNormalized: targetNorm, targetTokens: targetTokens)
    }

    private static func scoreCandidateText(_ candidateText: String, against query: NormalizedQuery) -> Double? {
        let candTokens = tokenize(candidateText)
        guard !candTokens.isEmpty else { return nil }
        let candNorm = candTokens.joined(separator: " ")

        // 1. Exact match against stripped target phrase or full instruction
        if candNorm == query.targetNormalized || candNorm == query.rawNormalized {
            return 1.0
        }

        // 2. Whole-token phrase containment (e.g. candidate "Save Changes" for target "save")
        if containsPhrase(haystack: candNorm, needle: query.targetNormalized) {
            let ratio = Double(query.targetNormalized.count) / Double(max(1, candNorm.count))
            return 0.84 + 0.12 * min(1.0, ratio)
        }

        // 3. Reverse whole-token containment when instruction contains candidate label (e.g. "click the Submit button" vs "Submit")
        if candNorm.count >= 2 && containsPhrase(haystack: query.targetNormalized, needle: candNorm) {
            let ratio = Double(candNorm.count) / Double(max(1, query.targetNormalized.count))
            return 0.78 + 0.14 * min(1.0, ratio)
        }

        // 4. Raw substring containment (e.g. "settings" inside "mysettings")
        if query.targetNormalized.count >= 3 && candNorm.contains(query.targetNormalized) {
            let ratio = Double(query.targetNormalized.count) / Double(max(1, candNorm.count))
            return 0.72 + 0.10 * min(1.0, ratio)
        }
        if candNorm.count >= 3 && query.targetNormalized.contains(candNorm) {
            let ratio = Double(candNorm.count) / Double(max(1, query.targetNormalized.count))
            return 0.66 + 0.10 * min(1.0, ratio)
        }

        // 5. Token overlap (exact token hits + prefix token hits)
        let candSet = Set(candTokens)
        let targetSet = Set(query.targetTokens)
        guard !targetSet.isEmpty else { return nil }

        var matchedWeight: Double = 0.0
        for tok in targetSet {
            if candSet.contains(tok) {
                matchedWeight += 1.0
            } else if tok.count >= 3 && candTokens.contains(where: { $0.hasPrefix(tok) || ( $0.count >= 3 && tok.hasPrefix($0)) }) {
                matchedWeight += 0.65
            }
        }
        guard matchedWeight > 0 else { return nil }

        let recall = matchedWeight / Double(targetSet.count)
        let precision = min(1.0, matchedWeight / Double(candSet.count))
        let f1 = (recall + precision) > 0 ? (2.0 * recall * precision) / (recall + precision) : 0.0
        let score = 0.65 * recall + 0.35 * f1
        return score * 0.72
    }

    private static func containsPhrase(haystack: String, needle: String) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        let paddedHaystack = " \(haystack) "
        let paddedNeedle = " \(needle) "
        return paddedHaystack.contains(paddedNeedle)
    }
}

// MARK: 4. Mobile Peek Sizing & Quality Ladder (`DesktopPeekSizing`)

/// A single `(widthPx, heightPx, jpegQuality)` attempt in the mobile `"Peek Live"` encoding ladder.
public struct DesktopPeekEncodeStep: Equatable, Sendable, Codable {
    public let widthPx: Int
    public let heightPx: Int
    public let jpegQuality: Double

    public init(widthPx: Int, heightPx: Int, jpegQuality: Double) {
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.jpegQuality = jpegQuality
    }
}

/// Complete deterministic sizing and JPEG compression ladder targeting `<= maxBytes` (default 256 KB).
public struct DesktopPeekPlan: Equatable, Sendable, Codable {
    public let targetWidthPx: Int
    public let targetHeightPx: Int
    public let maxBytes: Int
    public let steps: [DesktopPeekEncodeStep]

    public init(
        targetWidthPx: Int,
        targetHeightPx: Int,
        maxBytes: Int,
        steps: [DesktopPeekEncodeStep]
    ) {
        self.targetWidthPx = targetWidthPx
        self.targetHeightPx = targetHeightPx
        self.maxBytes = maxBytes
        self.steps = steps
    }
}

/// Pure-Swift sizing & JPEG quality ladder for mobile-friendly `"Peek Live"` frames and approval crops.
///
/// Targets `<= 256 KB` (`262_144` bytes) by default while preserving aspect ratio and never upscaling.
public enum DesktopPeekSizing {
    public static let defaultMaxBytes: Int = 262_144
    public static let minMaxBytes: Int = 16_384
    /// Hard ceiling of `256 KB` (`262_144` bytes) regardless of caller-supplied `maxBytes`.
    public static let maxAllowedBytes: Int = 262_144
    public static let defaultMaxWidthPx: Int = 960
    public static let minScaledDimensionPx: Int = 64

    /// Clamps a requested byte budget strictly to `[16 KB, 256 KB]` (`[16_384, 262_144]`),
    /// defaulting to `256 KB` (`262_144` bytes).
    public static func clampMaxBytes(_ requested: Int?) -> Int {
        guard let requested else { return defaultMaxBytes }
        return max(minMaxBytes, min(maxAllowedBytes, requested))
    }

    /// Computes aspect-preserving scaled pixel dimensions that never upscale past the source image.
    public static func scaledDimensions(
        sourceWidthPx: Int,
        sourceHeightPx: Int,
        maxWidthPx: Int = defaultMaxWidthPx
    ) -> (widthPx: Int, heightPx: Int) {
        let srcW = max(1, sourceWidthPx)
        let srcH = max(1, sourceHeightPx)
        let capW = max(1, maxWidthPx)

        if srcW <= capW {
            return (srcW, srcH)
        }
        let ratio = Double(capW) / Double(srcW)
        let scaledH = max(1, Int((Double(srcH) * ratio).rounded()))
        return (capW, scaledH)
    }

    /// Builds a deterministic `(dimensions, jpegQuality)` encoding ladder calibrated to hit `<= maxBytes`.
    public static func planEncoding(
        sourceWidthPx: Int,
        sourceHeightPx: Int,
        maxBytes: Int? = nil
    ) -> DesktopPeekPlan {
        let budget = clampMaxBytes(maxBytes)
        let srcW = max(1, sourceWidthPx)
        let srcH = max(1, sourceHeightPx)

        let initialMaxWidth: Int
        if budget <= 65_536 {
            initialMaxWidth = 640
        } else if budget <= 131_072 {
            initialMaxWidth = 768
        } else {
            initialMaxWidth = defaultMaxWidthPx
        }

        let base = scaledDimensions(sourceWidthPx: srcW, sourceHeightPx: srcH, maxWidthPx: initialMaxWidth)
        let scaleFactors: [Double] = [1.0, 0.80, 0.62, 0.45, 0.32]
        let qualities: [Double] = [0.76, 0.62, 0.48, 0.36, 0.26]
        let minDimW = min(srcW, minScaledDimensionPx)
        let minDimH = min(srcH, minScaledDimensionPx)

        var steps: [DesktopPeekEncodeStep] = []
        steps.reserveCapacity(scaleFactors.count * qualities.count)
        var seenPairs: Set<String> = []

        for scale in scaleFactors {
            let w: Int
            let h: Int
            if scale >= 0.999 {
                w = base.widthPx
                h = base.heightPx
            } else {
                w = max(minDimW, min(base.widthPx, Int((Double(base.widthPx) * scale).rounded())))
                h = max(minDimH, min(base.heightPx, Int((Double(base.heightPx) * scale).rounded())))
            }
            for q in qualities {
                let key = "\(w)x\(h)@\(Int((q * 100).rounded()))"
                if seenPairs.insert(key).inserted {
                    steps.append(DesktopPeekEncodeStep(widthPx: w, heightPx: h, jpegQuality: q))
                }
            }
        }

        return DesktopPeekPlan(
            targetWidthPx: base.widthPx,
            targetHeightPx: base.heightPx,
            maxBytes: budget,
            steps: steps
        )
    }
}
