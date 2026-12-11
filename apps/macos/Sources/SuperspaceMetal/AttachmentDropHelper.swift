import Foundation
import AppKit
import UniformTypeIdentifiers
import SuperspaceCore

// MARK: - macOS Pasteboard & Drag-and-Drop Attachment Extraction

/// Extracts and validates multimodal attachments from macOS `NSPasteboard` (⌘V) and `NSDraggingInfo`
/// (drag-and-drop), guarding against oversized files before reading bytes into memory.
public enum AttachmentDropHelper {
    public static let supportedDragTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        .png,
        .tiff
    ]

    private static let jpegPasteboardType = NSPasteboard.PasteboardType(UTType.jpeg.identifier)
    private static let gifPasteboardType = NSPasteboard.PasteboardType(UTType.gif.identifier)
    private static let webpPasteboardType = NSPasteboard.PasteboardType(UTType.webP.identifier)

    /// Extracts file or image attachments from the macOS pasteboard.
    /// Returns `(added: [], error: nil)` when the pasteboard only contains plain/rich text so normal
    /// text paste (`⌘V`) continues uninterrupted.
    public static func extractFromPasteboard(
        _ pb: NSPasteboard,
        existing: [PendingAttachment]
    ) -> (added: [PendingAttachment], error: String?) {
        // 1. Check copied file URLs first (Finder copies include both `.fileURL` and an icon `.tiff`).
        let fileURLs = readFileURLs(from: pb)
        if !fileURLs.isEmpty {
            return extractFromFileURLs(fileURLs, existing: existing)
        }

        // 2. Check raw image data (screenshots, Preview, Chrome "Copy Image", Figma, etc.).
        if let imagePayload = readRawImage(from: pb) {
            switch AttachmentValidator.validateAndCreate(
                name: imagePayload.name,
                mimeType: imagePayload.mimeType,
                data: imagePayload.data,
                existing: existing
            ) {
            case .success(let attachment):
                return (added: [attachment], error: nil)
            case .failure(let error):
                return (added: [], error: error.localizedDescription)
            }
        }

        // Plain/rich text only: leave normal text paste untouched.
        return (added: [], error: nil)
    }

    /// Extracts file or image attachments from an AppKit drag-and-drop operation (`NSDraggingInfo`).
    /// Inspects file metadata and size BEFORE loading any file bytes into memory so multi-gigabyte
    /// drops never cause out-of-memory failures.
    @MainActor
    public static func extractFromDraggingInfo(
        _ sender: NSDraggingInfo,
        existing: [PendingAttachment]
    ) -> (added: [PendingAttachment], error: String?) {
        let pb = sender.draggingPasteboard

        let fileURLs = readFileURLs(from: pb)
        if !fileURLs.isEmpty {
            return extractFromFileURLs(fileURLs, existing: existing)
        }

        if let imagePayload = readRawImage(from: pb) {
            switch AttachmentValidator.validateAndCreate(
                name: imagePayload.name,
                mimeType: imagePayload.mimeType,
                data: imagePayload.data,
                existing: existing
            ) {
            case .success(let attachment):
                return (added: [attachment], error: nil)
            case .failure(let error):
                return (added: [], error: error.localizedDescription)
            }
        }

        return (added: [], error: nil)
    }

    // MARK: - Private Pasteboard & File Helpers

    private static func readFileURLs(from pb: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        guard let objects = pb.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return []
        }
        return objects.filter(\.isFileURL)
    }

    private static func readRawImage(from pb: NSPasteboard) -> (name: String, mimeType: String, data: Data)? {
        let stamp = timestampTag()

        if let pngData = pb.data(forType: .png), !pngData.isEmpty {
            return (name: "clipboard-\(stamp).png", mimeType: "image/png", data: pngData)
        }
        if let jpegData = pb.data(forType: jpegPasteboardType), !jpegData.isEmpty {
            return (name: "clipboard-\(stamp).jpg", mimeType: "image/jpeg", data: jpegData)
        }
        if let gifData = pb.data(forType: gifPasteboardType), !gifData.isEmpty {
            return (name: "clipboard-\(stamp).gif", mimeType: "image/gif", data: gifData)
        }
        if let webpData = pb.data(forType: webpPasteboardType), !webpData.isEmpty {
            return (name: "clipboard-\(stamp).webp", mimeType: "image/webp", data: webpData)
        }
        if let tiffData = pb.data(forType: .tiff), !tiffData.isEmpty {
            if let pngData = convertTiffToPng(tiffData), !pngData.isEmpty {
                return (name: "clipboard-\(stamp).png", mimeType: "image/png", data: pngData)
            }
        }

        return nil
    }

    private static func convertTiffToPng(_ tiffData: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: tiffData) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private static func extractFromFileURLs(
        _ urls: [URL],
        existing: [PendingAttachment]
    ) -> (added: [PendingAttachment], error: String?) {
        var current = existing
        var added: [PendingAttachment] = []
        var firstError: String?

        func recordError(_ message: String) {
            if firstError == nil {
                firstError = message
            }
        }

        for url in urls {
            guard current.count < AttachmentValidator.maxAttachments else {
                recordError(AttachmentValidationError.tooManyAttachments(max: AttachmentValidator.maxAttachments).localizedDescription)
                break
            }

            let fallbackName = AttachmentValidator.sanitizeName(url.lastPathComponent)

            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isPackageKey,
                    .fileSizeKey,
                    .contentTypeKey,
                    .nameKey
                ])
            } catch {
                recordError("\(fallbackName): could not inspect file")
                continue
            }

            let rawName = values.name ?? url.lastPathComponent
            let cleanName = AttachmentValidator.sanitizeName(rawName)

            guard values.isRegularFile == true,
                  values.isDirectory != true,
                  values.isPackage != true else {
                recordError("\(cleanName): only regular files can be attached")
                continue
            }

            guard let fileSize = values.fileSize, fileSize >= 0 else {
                recordError("\(cleanName): could not determine file size")
                continue
            }

            // Determine preliminary MIME type (preferring AttachmentValidator's developer-extension map
            // over macOS UTI so `.ts` is recognized as TypeScript rather than MPEG-2 transport stream).
            let ext = url.pathExtension.lowercased()
            let preliminaryMime = AttachmentValidator.mimeType(forFilenameExtension: ext)
                ?? values.contentType?.preferredMIMEType?.lowercased()

            // Pre-flight type and size checks BEFORE allocating or reading file bytes into RAM!
            if let rejection = preflightSizeAndTypeCheck(
                cleanName: cleanName,
                preliminaryMime: preliminaryMime,
                fileSize: fileSize,
                existing: current
            ) {
                recordError(rejection.localizedDescription)
                continue
            }

            let maxReadBytes = preflightReadLimit(for: preliminaryMime)
            guard let data = readBoundedFileData(from: url, maxBytes: maxReadBytes) else {
                recordError("\(cleanName): could not read file")
                continue
            }

            switch AttachmentValidator.validateAndCreate(
                name: rawName,
                mimeType: preliminaryMime,
                data: data,
                existing: current
            ) {
            case .success(let attachment):
                added.append(attachment)
                current.append(attachment)
            case .failure(let error):
                recordError(error.localizedDescription)
            }
        }

        return (added: added, error: firstError)
    }

    private static func preflightSizeAndTypeCheck(
        cleanName: String,
        preliminaryMime: String?,
        fileSize: Int,
        existing: [PendingAttachment]
    ) -> AttachmentValidationError? {
        let existingBytes = existing.reduce(0) { $0 + $1.byteSize }

        if let mime = preliminaryMime, !mime.isEmpty {
            if AttachmentValidator.supportedImageMimeTypes.contains(mime) {
                if fileSize > AttachmentValidator.maxImageBytes {
                    return .imageTooLarge(name: cleanName, maxBytes: AttachmentValidator.maxImageBytes)
                }
            } else if mime == "application/pdf" {
                if fileSize > AttachmentValidator.maxPdfBytes {
                    return .pdfTooLarge(name: cleanName, maxBytes: AttachmentValidator.maxPdfBytes)
                }
            } else if mime.hasPrefix("image/") || mime.hasPrefix("video/") || mime.hasPrefix("audio/") {
                return .unsupportedType(name: cleanName)
            } else if AttachmentValidator.isTextMimeType(mime, name: cleanName) {
                if fileSize > AttachmentValidator.maxTextBytes {
                    return .textTooLarge(name: cleanName, maxBytes: AttachmentValidator.maxTextBytes)
                }
            } else if mime != "application/octet-stream" && mime != "binary/octet-stream" {
                return .unsupportedType(name: cleanName)
            } else if fileSize > AttachmentValidator.maxPdfBytes {
                return .unsupportedType(name: cleanName)
            }
        } else if fileSize > AttachmentValidator.maxPdfBytes {
            return .totalTooLarge(maxBytes: AttachmentValidator.maxTotalBytes)
        }

        if existingBytes + fileSize > AttachmentValidator.maxTotalBytes {
            return .totalTooLarge(maxBytes: AttachmentValidator.maxTotalBytes)
        }

        return nil
    }

    private static func preflightReadLimit(for preliminaryMime: String?) -> Int {
        guard let mime = preliminaryMime else { return AttachmentValidator.maxPdfBytes }
        if AttachmentValidator.supportedImageMimeTypes.contains(mime) {
            return AttachmentValidator.maxImageBytes
        }
        if mime == "application/pdf" {
            return AttachmentValidator.maxPdfBytes
        }
        if AttachmentValidator.isTextMimeType(mime, name: "") {
            return AttachmentValidator.maxTextBytes
        }
        return AttachmentValidator.maxPdfBytes
    }

    /// Reads at most `maxBytes + 1` bytes from `url` via `FileHandle` so a growing or deceptive file
    /// can never cause unbounded memory allocation.
    private static func readBoundedFileData(from url: URL, maxBytes: Int) -> Data? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            return try handle.read(upToCount: maxBytes + 1) ?? Data()
        } catch {
            return nil
        }
    }

    private static func timestampTag() -> String {
        let secs = Int(Date().timeIntervalSince1970)
        return String(secs)
    }
}
