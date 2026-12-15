import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision
import SuperspaceCore

/// Grounded coordinate result returned by `DesktopVisionPointer` for the `point` RPC.
struct DesktopPointerResult: Sendable {
    let frameId: String
    let x: Double
    let y: Double
    let confidence: Double
    let matchedText: String?
    let verifiedWithinPt: Bool
    let matchedElementNumber: Int?
    /// Wire-contract source token: strictly `"vision_ocr"` or `"ax_fallback"`.
    let source: String
}

/// Rejects ALL HTTP redirects on the optional loopback MLX pointer client so requests never leave loopback.
private final class LoopbackNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// On-device Apple `Vision` OCR coordinate pointer with optional loopback-only MLX grounding
/// and pure-Swift `16pt` AX verification (`DesktopPointerGrounding`).
///
/// Privacy & safety invariants:
/// - Vision OCR runs 100% on-device (`VNRecognizeTextRequest`, `.accurate`, zero network).
/// - Optional MLX pointer calls are strictly validated by `DesktopLoopbackURLValidator`
///   (`http://127.0.0.1`, `localhost`, `[::1]` only) with redirects disabled and a short timeout,
///   falling back seamlessly to on-device Vision OCR or live AX controls.
final class DesktopVisionPointer: @unchecked Sendable {
    private let loopbackSession: URLSession
    private let redirectDelegate: LoopbackNoRedirectDelegate

    init() {
        let del = LoopbackNoRedirectDelegate()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 2.5
        cfg.timeoutIntervalForResource = 3.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieAcceptPolicy = .never
        self.redirectDelegate = del
        self.loopbackSession = URLSession(configuration: cfg, delegate: del, delegateQueue: nil)
    }

    deinit {
        loopbackSession.invalidateAndCancel()
    }

    /// Runs 100% on-device Apple Vision OCR (`.accurate`) over a masked `CGImage`, converting Vision's
    /// bottom-left normalized bounding boxes cleanly into top-left global/window screen points.
    func recognizeTextCandidates(
        in cgImage: CGImage,
        targetFramePt: CGRect
    ) throws -> [DesktopOCRCandidate] {
        guard targetFramePt.width > 0, targetFramePt.height > 0 else {
            return []
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        var candidates: [DesktopOCRCandidate] = []
        candidates.reserveCapacity(observations.count)

        let frameX = Double(targetFramePt.origin.x)
        let frameY = Double(targetFramePt.origin.y)
        let frameW = Double(targetFramePt.width)
        let frameH = Double(targetFramePt.height)

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let trimmed = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // Vision normalized boundingBox has origin at bottom-left `(0, 0) ... (1, 1)`.
            // Convert strictly to top-left screen/window points matching macOS Quartz & AX geometry.
            let box = obs.boundingBox
            let topLeftNormX = Double(box.origin.x)
            let topLeftNormY = 1.0 - Double(box.origin.y) - Double(box.size.height)
            let boxW = Double(box.size.width) * frameW
            let boxH = Double(box.size.height) * frameH
            let ptX = frameX + topLeftNormX * frameW
            let ptY = frameY + topLeftNormY * frameH
            let centerX = ptX + boxW * 0.5
            let centerY = ptY + boxH * 0.5

            guard centerX.isFinite, centerY.isFinite, boxW.isFinite, boxH.isFinite else { continue }
            candidates.append(DesktopOCRCandidate(
                text: trimmed,
                centerX: centerX,
                centerY: centerY,
                width: max(0, boxW),
                height: max(0, boxH),
                confidence: Double(top.confidence)
            ))
        }

        return candidates
    }

    /// Resolves a natural-language pointing instruction against a masked frame + live AX element table:
    /// 1. Optional loopback-only MLX pointer (ONLY when explicitly enabled & loopback-validated).
    /// 2. On-device Apple Vision OCR (`VNRecognizeTextRequest`) ranked via `DesktopPointerGrounding.bestOCRMatch`.
    /// 3. Live AX fallback (`DesktopPointerGrounding.bestElementMatch`) when Vision OCR has no match.
    /// Every predicted point is verified within `16pt` against live AX elements via `DesktopPointerGrounding.verifyGrounding`.
    func locateTarget(
        instruction: String,
        frameId: String,
        cgImage: CGImage?,
        targetFramePt: CGRect?,
        elements: [DesktopElementInfo],
        mlxPointerEnabled: Bool = false,
        mlxPointerURLString: String = ""
    ) async -> DesktopPointerResult? {
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInstruction.isEmpty else { return nil }

        // 1. Optional loopback-only local MLX pointer server (never connects off-loopback).
        if mlxPointerEnabled,
           let validLoopbackURL = DesktopLoopbackURLValidator.validate(mlxPointerURLString),
           let cgImage,
           let targetFramePt,
           let mlxHit = await queryLoopbackMLXPointer(
               url: validLoopbackURL,
               instruction: trimmedInstruction,
               cgImage: cgImage,
               targetFramePt: targetFramePt
           ) {
            let verification = DesktopPointerGrounding.verifyGrounding(
                pointPt: CGPoint(x: mlxHit.x, y: mlxHit.y),
                elements: elements,
                tolerancePt: DesktopPointerGrounding.defaultTolerancePt
            )
            return DesktopPointerResult(
                frameId: frameId,
                x: mlxHit.x,
                y: mlxHit.y,
                confidence: mlxHit.confidence,
                matchedText: mlxHit.matchedText,
                verifiedWithinPt: verification.verifiedWithinPt,
                matchedElementNumber: verification.matchedElementNumber,
                source: "vision_ocr"
            )
        }

        // 2. Primary on-device Apple Vision OCR grounding (100% local, zero network).
        if let cgImage, let targetFramePt {
            let candidates = (try? recognizeTextCandidates(in: cgImage, targetFramePt: targetFramePt)) ?? []
            if let match = DesktopPointerGrounding.bestOCRMatch(
                instruction: trimmedInstruction,
                candidates: candidates
            ) {
                let pt = match.candidate.centerPt
                let verification = DesktopPointerGrounding.verifyGrounding(
                    pointPt: pt,
                    elements: elements,
                    tolerancePt: DesktopPointerGrounding.defaultTolerancePt
                )
                return DesktopPointerResult(
                    frameId: frameId,
                    x: match.candidate.centerX,
                    y: match.candidate.centerY,
                    confidence: match.score,
                    matchedText: match.candidate.text,
                    verifiedWithinPt: verification.verifiedWithinPt,
                    matchedElementNumber: verification.matchedElementNumber,
                    source: "vision_ocr"
                )
            }
        }

        // 3. AX element table fallback when Vision OCR cannot match text (e.g. unlabeled icon button).
        if let axMatch = DesktopPointerGrounding.bestElementMatch(
            instruction: trimmedInstruction,
            elements: elements
        ) {
            let el = axMatch.element
            let cx = el.x + el.w * 0.5
            let cy = el.y + el.h * 0.5
            let verification = DesktopPointerGrounding.verifyGrounding(
                pointPt: CGPoint(x: cx, y: cy),
                elements: elements,
                tolerancePt: DesktopPointerGrounding.defaultTolerancePt
            )
            return DesktopPointerResult(
                frameId: frameId,
                x: cx,
                y: cy,
                confidence: axMatch.score,
                matchedText: el.name.isEmpty ? nil : el.name,
                verifiedWithinPt: verification.verifiedWithinPt,
                matchedElementNumber: verification.matchedElementNumber,
                source: "ax_fallback"
            )
        }

        return nil
    }

    // MARK: - Optional Loopback MLX Pointer Client

    private struct LoopbackMLXHit {
        let x: Double
        let y: Double
        let confidence: Double
        let matchedText: String?
    }

    private func queryLoopbackMLXPointer(
        url: URL,
        instruction: String,
        cgImage: CGImage,
        targetFramePt: CGRect
    ) async -> LoopbackMLXHit? {
        guard DesktopLoopbackURLValidator.isValid(url) else { return nil }
        guard let jpegData = encodeCompactJPEG(cgImage: cgImage, quality: 0.72) else { return nil }

        let body: [String: Any] = [
            "instruction": instruction,
            "imageBase64": jpegData.base64EncodedString(),
            "mimeType": "image/jpeg",
            "width": cgImage.width,
            "height": cgImage.height
        ]
        guard let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload
        req.timeoutInterval = 2.5

        do {
            let (data, response) = try await loopbackSession.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return nil
            }
            guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                return nil
            }
            guard let rawX = DesktopIntegerParsing.parseFiniteDouble(json["x"]),
                  let rawY = DesktopIntegerParsing.parseFiniteDouble(json["y"]) else {
                return nil
            }

            let resolvedX: Double
            let resolvedY: Double
            if rawX >= 0.0 && rawX <= 1.0 && rawY >= 0.0 && rawY <= 1.0 {
                // Normalized [0...1] top-left coordinates within the captured target frame.
                resolvedX = Double(targetFramePt.origin.x) + rawX * Double(targetFramePt.width)
                resolvedY = Double(targetFramePt.origin.y) + rawY * Double(targetFramePt.height)
            } else {
                // Pixel coordinates within the captured image mapped back to global screen points.
                let scaleX = Double(targetFramePt.width) / Double(max(1, cgImage.width))
                let scaleY = Double(targetFramePt.height) / Double(max(1, cgImage.height))
                resolvedX = Double(targetFramePt.origin.x) + rawX * scaleX
                resolvedY = Double(targetFramePt.origin.y) + rawY * scaleY
            }
            guard resolvedX.isFinite, resolvedY.isFinite else { return nil }

            let confRaw = DesktopIntegerParsing.parseFiniteDouble(json["confidence"]) ?? 0.85
            let conf = max(0.0, min(1.0, confRaw))
            let matchedText = (json["matchedText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return LoopbackMLXHit(
                x: resolvedX,
                y: resolvedY,
                confidence: conf,
                matchedText: (matchedText?.isEmpty == false) ? matchedText : nil
            )
        } catch {
            return nil
        }
    }

    private func encodeCompactJPEG(cgImage: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
