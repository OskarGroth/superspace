import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import Darwin
import SuperspaceCore

/// Ephemeral captured image file handed off atomically to `server/desktopBridge.ts:consumeEphemeralImageFile`.
struct DesktopCapturedImageFile: Sendable {
    let imagePath: String
    let mimeType: String
    let width: Int
    let height: Int
    let windowId: UInt32?
    let scaleFactor: Double
    let windowFramePt: CGRect?
}

/// LivemacAppRunner child snapshot returned by `AppWindow` so `list_targets` highlights the user's running Mac app.
struct DesktopLiveRunnerTarget: Sendable {
    let pid: Int32
    let appName: String
    let windowId: UInt32?
    let windowTitle: String?
}

/// ScreenCaptureKit + `LiveMacAppRunner` target enumerator and window-first screenshot capturer.
///
/// Security invariants:
/// - Always checks `DesktopTargetDenylist` and own PID before enumerating or capturing (fail-closed).
/// - Writes overview JPEGs (<= 1280px wide) or cropped 1:1 Retina PNGs atomically to owner-only `0600`
///   files inside a `0700` temp directory (`NSTemporaryDirectory()/ss-desktop-frames/`), verifying
///   non-symlink directory & file ownership via `lstat` and `O_NOFOLLOW`.
final class DesktopObserver: @unchecked Sendable {
    static let maxOverviewWidthPx: Int = 1280
    static let maxEncodedImageBytes: Int = 3_500_000

    private static let systemExcludedAppNames: Set<String> = [
        "window server",
        "windowserver",
        "control center",
        "dock",
        "notification center",
        "spotlight",
        "wallpaper",
        "systemuiserver",
        "windowmanager",
        "loginwindow",
        "screensaverengine"
    ]

    /// Lists non-denied target windows/apps on this Mac, flagging any active human-launched
    /// `LiveMacAppRunner` child process with `isLiveRunnerChild: true`.
    func listTargets(
        deviceId: String,
        liveRunnerTarget: DesktopLiveRunnerTarget?
    ) async -> [[String: Any]] {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()
        var out: [[String: Any]] = []
        var seenLiveRunnerPid = false

        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
            var candidates: [(entry: [String: Any], isLiveRunner: Bool, onScreen: Bool, area: CGFloat)] = []
            candidates.reserveCapacity(content.windows.count)

            for win in content.windows {
                guard win.windowLayer == 0 else { continue }
                guard let app = win.owningApplication else { continue }
                let pid = app.processID
                guard pid > 0, pid != ownPid else { continue }

                let appName = app.applicationName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty else { continue }
                if Self.systemExcludedAppNames.contains(appName.lowercased()) { continue }

                let bundleId = app.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
                if let ownBundle, !ownBundle.isEmpty, bundleId.lowercased() == ownBundle { continue }
                if DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) { continue }

                let frame = win.frame
                guard frame.width >= 100, frame.height >= 80 else { continue }

                let isLiveChild = (liveRunnerTarget?.pid == pid)
                if isLiveChild { seenLiveRunnerPid = true }

                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(pid),
                    "windowId": Int(win.windowID)
                ]
                if !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                let trimmedTitle = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedTitle.isEmpty {
                    dict["windowTitle"] = String(trimmedTitle.prefix(200))
                }
                if isLiveChild {
                    dict["isLiveRunnerChild"] = true
                }
                candidates.append((dict, isLiveChild, win.isOnScreen, frame.width * frame.height))
            }

            candidates.sort { lhs, rhs in
                if lhs.isLiveRunner != rhs.isLiveRunner { return lhs.isLiveRunner }
                if lhs.onScreen != rhs.onScreen { return lhs.onScreen }
                return lhs.area > rhs.area
            }
            out = candidates.map { $0.entry }
        } else {
            // Fallback when Screen Recording isn't granted yet: expose non-denied regular GUI apps.
            for app in NSWorkspace.shared.runningApplications {
                guard app.activationPolicy == .regular else { continue }
                let pid = app.processIdentifier
                guard pid > 0, pid != ownPid else { continue }
                let appName = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !appName.isEmpty else { continue }
                let bundleId = (app.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let ownBundle, !ownBundle.isEmpty, bundleId.lowercased() == ownBundle { continue }
                if DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) { continue }

                let isLiveChild = (liveRunnerTarget?.pid == pid)
                if isLiveChild { seenLiveRunnerPid = true }

                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(pid)
                ]
                if !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                if isLiveChild {
                    dict["isLiveRunnerChild"] = true
                }
                out.append(dict)
            }
        }

        // Always surface an active human-launched LiveMacAppRunner child if not already enumerated.
        if let runner = liveRunnerTarget,
           runner.pid > 0,
           runner.pid != ownPid,
           !seenLiveRunnerPid {
            let running = NSRunningApplication(processIdentifier: runner.pid)
            let bundleId = running?.bundleIdentifier
            let appName = (running?.localizedName ?? runner.appName).trimmingCharacters(in: .whitespacesAndNewlines)
            if !appName.isEmpty && !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) {
                var dict: [String: Any] = [
                    "deviceId": deviceId,
                    "appName": appName,
                    "pid": Int(runner.pid),
                    "isLiveRunnerChild": true
                ]
                if let bundleId, !bundleId.isEmpty {
                    dict["bundleId"] = bundleId
                }
                if let wid = runner.windowId, wid > 0 {
                    dict["windowId"] = Int(wid)
                }
                if let title = runner.windowTitle, !title.isEmpty {
                    dict["windowTitle"] = title
                }
                out.insert(dict, at: 0)
            }
        }

        return out
    }

    /// Captures a bounded overview JPEG (<= 1280px wide) or a cropped lossless 1:1 Retina PNG for
    /// the granted `(pid, optional windowId)` and writes it atomically to an owner-only `0600` temp file.
    func captureImage(
        pid: Int32,
        windowId: UInt32?,
        bundleId: String?,
        appName: String?,
        cropRectPt: CGRect? = nil
    ) async throws -> DesktopCapturedImageFile {
        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

        guard CGPreflightScreenCaptureAccess() else {
            throw DesktopAXError(
                status: 403,
                code: "screen_recording_denied",
                message: "Screen Recording permission is required to capture macOS app windows."
            )
        }

        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)

        // Match exact windowId when specified, else pick the largest on-screen normal window for pid.
        let pidWindows = content.windows.filter { win in
            win.owningApplication?.processID == pid && win.windowLayer == 0 && win.frame.width >= 32 && win.frame.height >= 32
        }

        let selectedWindow: SCWindow?
        if let requestedWid = windowId {
            selectedWindow = pidWindows.first(where: { $0.windowID == requestedWid })
            if selectedWindow == nil {
                throw DesktopAXError(
                    status: 404,
                    code: "window_not_found",
                    message: "Granted window \(requestedWid) for PID \(pid) is no longer available."
                )
            }
        } else {
            selectedWindow = pidWindows.sorted { lhs, rhs in
                if lhs.isOnScreen != rhs.isOnScreen { return lhs.isOnScreen }
                return (lhs.frame.width * lhs.frame.height) > (rhs.frame.width * rhs.frame.height)
            }.first
        }

        let filter: SCContentFilter
        let targetFramePt: CGRect
        let resolvedWindowId: UInt32?

        if let scWin = selectedWindow {
            // Double-check owning app against denylist right before creating SCContentFilter.
            if let owner = scWin.owningApplication,
               DesktopTargetDenylist.isDenied(bundleId: owner.bundleIdentifier, appName: owner.applicationName) {
                throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
            }
            filter = SCContentFilter(desktopIndependentWindow: scWin)
            targetFramePt = scWin.frame
            resolvedWindowId = scWin.windowID
        } else if let scApp = content.applications.first(where: { $0.processID == pid }),
                  let primaryDisplay = content.displays.first {
            if DesktopTargetDenylist.isDenied(bundleId: scApp.bundleIdentifier, appName: scApp.applicationName) {
                throw DesktopAXError(status: 403, code: "target_denied", message: "Target app is permanently denied.")
            }
            filter = SCContentFilter(display: primaryDisplay, including: [scApp], exceptingWindows: [])
            targetFramePt = primaryDisplay.frame
            resolvedWindowId = nil
        } else {
            throw DesktopAXError(
                status: 404,
                code: "target_not_found",
                message: "No capturable window or running application found for PID \(pid)."
            )
        }

        let backingScale = Self.backingScaleForRect(targetFramePt)
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.scalesToFit = true

        let nativeW = max(1, Int((targetFramePt.width * backingScale).rounded()))
        let nativeH = max(1, Int((targetFramePt.height * backingScale).rounded()))

        if cropRectPt != nil {
            // 1:1 Retina capture for lossless cropped PNG inspection.
            config.width = min(4096, nativeW)
            config.height = min(4096, nativeH)
        } else {
            // Overview mode: bound width <= 1280px preserving aspect ratio.
            if nativeW > Self.maxOverviewWidthPx {
                let ratio = Double(Self.maxOverviewWidthPx) / Double(nativeW)
                config.width = Self.maxOverviewWidthPx
                config.height = max(1, Int((Double(nativeH) * ratio).rounded()))
            } else {
                config.width = nativeW
                config.height = nativeH
            }
        }

        let capturedCG: CGImage
        do {
            capturedCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw DesktopAXError(
                status: 502,
                code: "capture_failed",
                message: "ScreenCaptureKit capture failed: \(error.localizedDescription)"
            )
        }

        let finalImage: CGImage
        let usePNG: Bool
        if let cropPt = cropRectPt, cropPt.width > 0, cropPt.height > 0 {
            let scaleX = CGFloat(capturedCG.width) / max(1, targetFramePt.width)
            let scaleY = CGFloat(capturedCG.height) / max(1, targetFramePt.height)
            // Interpret cropRectPt relative to the captured window's top-left corner (or global if inside window frame).
            let localOriginX: CGFloat
            let localOriginY: CGFloat
            if targetFramePt.contains(cropPt.origin) {
                localOriginX = cropPt.origin.x - targetFramePt.origin.x
                localOriginY = cropPt.origin.y - targetFramePt.origin.y
            } else {
                localOriginX = cropPt.origin.x
                localOriginY = cropPt.origin.y
            }
            let cropPx = CGRect(
                x: max(0, (localOriginX * scaleX).rounded(.down)),
                y: max(0, (localOriginY * scaleY).rounded(.down)),
                width: max(1, (cropPt.width * scaleX).rounded(.up)),
                height: max(1, (cropPt.height * scaleY).rounded(.up))
            ).intersection(CGRect(x: 0, y: 0, width: capturedCG.width, height: capturedCG.height))

            if !cropPx.isNull, cropPx.width >= 1, cropPx.height >= 1, let cropped = capturedCG.cropping(to: cropPx) {
                finalImage = cropped
            } else {
                finalImage = capturedCG
            }
            usePNG = true
        } else {
            finalImage = capturedCG
            usePNG = false
        }

        let encoded: (data: Data, mimeType: String, ext: String)
        if usePNG, let png = Self.encodeImage(finalImage, type: UTType.png.identifier, quality: nil), png.count <= Self.maxEncodedImageBytes {
            encoded = (png, "image/png", "png")
        } else if let jpg = Self.encodeImage(finalImage, type: UTType.jpeg.identifier, quality: 0.82), jpg.count <= Self.maxEncodedImageBytes {
            encoded = (jpg, "image/jpeg", "jpg")
        } else if let jpgLow = Self.encodeImage(finalImage, type: UTType.jpeg.identifier, quality: 0.62), jpgLow.count <= Self.maxEncodedImageBytes {
            encoded = (jpgLow, "image/jpeg", "jpg")
        } else {
            throw DesktopAXError(
                status: 413,
                code: "image_too_large",
                message: "Captured frame exceeded ephemeral image size limit."
            )
        }

        let path = try Self.writeOwnerOnlyTempImage(data: encoded.data, ext: encoded.ext)
        return DesktopCapturedImageFile(
            imagePath: path,
            mimeType: encoded.mimeType,
            width: finalImage.width,
            height: finalImage.height,
            windowId: resolvedWindowId,
            scaleFactor: Double(backingScale),
            windowFramePt: targetFramePt
        )
    }

    // MARK: - Private Encoding & Atomic 0600 File Handoff

    private static func backingScaleForRect(_ rect: CGRect) -> CGFloat {
        let screens = NSScreen.screens
        if let primary = screens.first {
            let primaryMaxY = primary.frame.maxY
            // Convert CG top-left origin to AppKit bottom-left origin for screen matching.
            let midX = rect.midX
            let appKitMidY = primaryMaxY - rect.midY
            let pt = NSPoint(x: midX, y: appKitMidY)
            if let match = screens.first(where: { $0.frame.contains(pt) }) {
                return max(1.0, match.backingScaleFactor)
            }
            return max(1.0, primary.backingScaleFactor)
        }
        return 2.0
    }

    private static func encodeImage(_ image: CGImage, type: String, quality: Double?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, 1, nil) else {
            return nil
        }
        if let quality {
            let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        } else {
            CGImageDestinationAddImage(dest, image, nil)
        }
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Writes image bytes atomically to an owner-only `0600` regular file inside `0700`
    /// `NSTemporaryDirectory()/ss-desktop-frames/`. Rejects any symlink along the leaf directory/file.
    static func writeOwnerOnlyTempImage(data: Data, ext: String) throws -> String {
        let dirURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-desktop-frames", isDirectory: true)
        let dirPath = dirURL.path
        let uid = getuid()

        var dirSt = stat()
        if lstat(dirPath, &dirSt) == 0 {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR, dirSt.st_uid == uid else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_unsafe",
                    message: "Ephemeral desktop frame directory failed owner/type verification."
                )
            }
            _ = Darwin.chmod(dirPath, 0o700)
        } else {
            guard Darwin.mkdir(dirPath, 0o700) == 0 || errno == EEXIST else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_create_failed",
                    message: "Failed to create ephemeral desktop frame directory."
                )
            }
            var createdSt = stat()
            guard lstat(dirPath, &createdSt) == 0,
                  (createdSt.st_mode & S_IFMT) == S_IFDIR,
                  createdSt.st_uid == uid else {
                throw DesktopAXError(
                    status: 500,
                    code: "temp_dir_unsafe",
                    message: "Created ephemeral desktop frame directory failed owner/type verification."
                )
            }
            _ = Darwin.chmod(dirPath, 0o700)
        }

        let token = UUID().uuidString.lowercased()
        let tmpPath = dirURL.appendingPathComponent(".tmp-\(token).\(ext)").path
        let finalPath = dirURL.appendingPathComponent("frame-\(token).\(ext)").path

        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw DesktopAXError(
                status: 500,
                code: "temp_file_create_failed",
                message: "Failed to create ephemeral 0600 frame file."
            )
        }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOK = false
                    break
                }
            }
        }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        _ = Darwin.close(fd)

        guard writeOK else {
            _ = Darwin.unlink(tmpPath)
            throw DesktopAXError(
                status: 500,
                code: "temp_file_write_failed",
                message: "Failed to write ephemeral frame bytes."
            )
        }

        guard Darwin.rename(tmpPath, finalPath) == 0 else {
            _ = Darwin.unlink(tmpPath)
            throw DesktopAXError(
                status: 500,
                code: "temp_file_rename_failed",
                message: "Failed to atomically publish ephemeral frame file."
            )
        }
        _ = Darwin.chmod(finalPath, mode_t(0o600))
        return finalPath
    }
}
