import Foundation
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Pending Attachment Model (Cross-Platform: macOS / iOS / iPadOS / visionOS)

/// A validated, ready-to-send multimodal attachment matching Superspace host's `server/attachments.ts` contract.
public struct PendingAttachment: Identifiable, Equatable, Sendable {
    public let id: String
    /// Sanitized single-line filename (<= 200 UTF-16 code units, no control characters or newlines).
    public let name: String
    /// Lowercased MIME type (e.g. `image/png`, `image/jpeg`, `image/gif`, `image/webp`, `application/pdf`, `text/plain`).
    public let mimeType: String
    /// Original raw bytes of the file or image.
    public let rawData: Data
    /// Standard RFC 4648 base64 string (no line breaks, padded to a multiple of 4).
    public let base64Data: String
    /// Exact raw byte size of `rawData`.
    public let byteSize: Int
    /// Oriented image width in pixels (`0` for non-image attachments).
    public let pixelWidth: Int
    /// Oriented image height in pixels (`0` for non-image attachments).
    public let pixelHeight: Int
    /// Whether this attachment is a supported image (`image/png`, `image/jpeg`, `image/gif`, `image/webp`).
    public let isImage: Bool

    /// JSON payload dictionary expected by `POST /api/sessions/:id/messages` (`attachments` array item).
    public var apiPayload: [String: String] {
        [
            "name": name,
            "type": mimeType,
            "data": base64Data
        ]
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        mimeType: String,
        rawData: Data,
        base64Data: String,
        byteSize: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        isImage: Bool
    ) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.rawData = rawData
        self.base64Data = base64Data
        self.byteSize = byteSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isImage = isImage
    }
}

// MARK: - Validation Errors

public enum AttachmentValidationError: Error, LocalizedError, Equatable, Sendable {
    case tooManyAttachments(max: Int)
    case imageTooLarge(name: String, maxBytes: Int)
    case pdfTooLarge(name: String, maxBytes: Int)
    case textTooLarge(name: String, maxBytes: Int)
    case totalTooLarge(maxBytes: Int)
    case invalidImage(name: String)
    case invalidPdf(name: String)
    case notTextFile(name: String)
    case unsupportedType(name: String)

    public var errorDescription: String? {
        switch self {
        case .tooManyAttachments(let max):
            return "At most \(max) attachments per message"
        case .imageTooLarge(let name, _):
            return "\(name) is larger than 5 MB"
        case .pdfTooLarge(let name, _):
            return "\(name) is larger than 20 MB"
        case .textTooLarge(let name, _):
            return "\(name) is larger than 512 KB"
        case .totalTooLarge:
            return "The attachments are too large together"
        case .invalidImage(let name):
            return "\(name) is not a valid image"
        case .invalidPdf(let name):
            return "\(name) is not a valid PDF"
        case .notTextFile(let name):
            return "\(name) is not a text file"
        case .unsupportedType(let name):
            return "\(name): only images, PDFs and text files can be attached"
        }
    }
}

// MARK: - Attachment Validator (Mirrors `server/attachments.ts`)

public enum AttachmentValidator {
    public static let maxAttachments: Int = 10
    public static let maxImageBytes: Int = 5 * 1024 * 1024
    public static let maxPdfBytes: Int = 20 * 1024 * 1024
    public static let maxTextBytes: Int = 512 * 1024
    public static let maxTotalBytes: Int = 24 * 1024 * 1024

    public static let supportedImageMimeTypes: Set<String> = [
        "image/png",
        "image/jpeg",
        "image/gif",
        "image/webp"
    ]

    private static let supportedTextApplicationTypes: Set<String> = [
        "application/json",
        "application/xml",
        "application/x-yaml",
        "application/yaml",
        "application/javascript",
        "application/typescript",
        "application/x-sh",
        "application/toml"
    ]

    /// Developer/code extensions mapped explicitly before consulting `UTType`
    /// (prevents macOS UTI quirks such as `.ts` resolving to `video/mp2t`).
    private static let knownTextExtensionMimeTypes: [String: String] = [
        "txt": "text/plain",
        "text": "text/plain",
        "log": "text/plain",
        "md": "text/markdown",
        "markdown": "text/markdown",
        "csv": "text/csv",
        "tsv": "text/tab-separated-values",
        "html": "text/html",
        "htm": "text/html",
        "css": "text/css",
        "scss": "text/plain",
        "less": "text/plain",
        "json": "application/json",
        "jsonl": "text/plain",
        "xml": "application/xml",
        "yaml": "application/yaml",
        "yml": "application/yaml",
        "toml": "application/toml",
        "js": "application/javascript",
        "mjs": "application/javascript",
        "cjs": "application/javascript",
        "jsx": "text/plain",
        "ts": "application/typescript",
        "mts": "application/typescript",
        "cts": "application/typescript",
        "tsx": "text/plain",
        "sh": "application/x-sh",
        "bash": "application/x-sh",
        "zsh": "application/x-sh",
        "fish": "text/plain",
        "swift": "text/plain",
        "metal": "text/plain",
        "glsl": "text/plain",
        "wgsl": "text/plain",
        "rs": "text/plain",
        "go": "text/plain",
        "py": "text/plain",
        "rb": "text/plain",
        "php": "text/plain",
        "java": "text/plain",
        "kt": "text/plain",
        "kts": "text/plain",
        "scala": "text/plain",
        "c": "text/plain",
        "h": "text/plain",
        "cc": "text/plain",
        "cpp": "text/plain",
        "cxx": "text/plain",
        "hpp": "text/plain",
        "m": "text/plain",
        "mm": "text/plain",
        "cs": "text/plain",
        "sql": "text/plain",
        "graphql": "text/plain",
        "gql": "text/plain",
        "proto": "text/plain",
        "ini": "text/plain",
        "cfg": "text/plain",
        "conf": "text/plain",
        "env": "text/plain",
        "diff": "text/plain",
        "patch": "text/plain",
        "dockerfile": "text/plain",
        "makefile": "text/plain",
        "gitignore": "text/plain"
    ]

    private static let knownBinaryExtensions: Set<String> = [
        "zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar",
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "wmv", "flv",
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "aiff",
        "dmg", "pkg", "iso", "img", "app", "exe", "dll", "so", "dylib", "o", "a", "wasm",
        "bin", "dat", "db", "sqlite", "sqlite3",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "pages", "numbers", "key",
        "heic", "heif", "tif", "tiff", "bmp", "ico", "psd", "ai", "eps",
        "ttf", "otf", "woff", "woff2", "metallib"
    ]

    /// Sanitizes an attachment filename to a non-empty single-line label (<= 200 UTF-16 code units,
    /// no control characters or newlines), matching `server/attachments.ts:sanitizeAttachmentName`.
    public static func sanitizeName(_ raw: String) -> String {
        var replaced = String()
        replaced.reserveCapacity(min(raw.count, 256))
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                replaced.append(" ")
            } else {
                replaced.unicodeScalars.append(scalar)
            }
        }

        // Collapse runs of whitespace (including Unicode whitespace) into a single ASCII space and trim.
        var collapsed = String()
        collapsed.reserveCapacity(min(replaced.count, 256))
        var inWhitespace = true
        for scalar in replaced.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !inWhitespace {
                    collapsed.append(" ")
                    inWhitespace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                inWhitespace = false
            }
        }
        if collapsed.last == " " {
            collapsed.removeLast()
        }

        // Match JS `.slice(0, 200)` UTF-16 limit cleanly on Character boundaries.
        var limited = String()
        var utf16Count = 0
        for ch in collapsed {
            let step = ch.utf16.count
            if utf16Count + step > 200 { break }
            limited.append(ch)
            utf16Count += step
        }

        return limited.isEmpty ? "attachment" : limited
    }

    /// Sniffs supported binary formats (PNG, JPEG, GIF, WebP, PDF) from leading magic bytes.
    public static func sniffMimeType(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let header = [UInt8](data.prefix(12))

        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if header.count >= 8 &&
            header[0] == 0x89 && header[1] == 0x50 && header[2] == 0x4E && header[3] == 0x47 &&
            header[4] == 0x0D && header[5] == 0x0A && header[6] == 0x1A && header[7] == 0x0A {
            return "image/png"
        }

        // JPEG: FF D8 FF
        if header.count >= 3 &&
            header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF {
            return "image/jpeg"
        }

        // GIF: "GIF87a" or "GIF89a"
        if header.count >= 6 &&
            header[0] == 0x47 && header[1] == 0x49 && header[2] == 0x46 && header[3] == 0x38 &&
            (header[4] == 0x37 || header[4] == 0x39) && header[5] == 0x61 {
            return "image/gif"
        }

        // WebP: "RIFF" .... "WEBP"
        if header.count >= 12 &&
            header[0] == 0x52 && header[1] == 0x49 && header[2] == 0x46 && header[3] == 0x46 &&
            header[8] == 0x57 && header[9] == 0x45 && header[10] == 0x42 && header[11] == 0x50 {
            return "image/webp"
        }

        // PDF: "%PDF-"
        if header.count >= 5 &&
            header[0] == 0x25 && header[1] == 0x50 && header[2] == 0x44 && header[3] == 0x46 && header[4] == 0x2D {
            return "application/pdf"
        }

        return nil
    }

    /// Resolves a reliable MIME type from a filename extension (handling developer text extensions
    /// safely before consulting `UTType`).
    public static func mimeType(forFilenameExtension ext: String) -> String? {
        let lower = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        switch lower {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "pdf": return "application/pdf"
        default: break
        }
        if let textMime = knownTextExtensionMimeTypes[lower] {
            return textMime
        }
        if knownBinaryExtensions.contains(lower) {
            return UTType(filenameExtension: lower)?.preferredMIMEType?.lowercased() ?? "application/octet-stream"
        }
        if let ut = UTType(filenameExtension: lower) {
            if let preferred = ut.preferredMIMEType?.lowercased(), !preferred.isEmpty {
                return preferred
            }
            if ut.conforms(to: .text) || ut.conforms(to: .sourceCode) {
                return "text/plain"
            }
        }
        return nil
    }

    /// Matches `server/attachments.ts:isText(type, name)`.
    public static func isTextMimeType(_ mimeType: String, name: String) -> Bool {
        let lower = mimeType.lowercased()
        if lower.hasPrefix("text/") { return true }
        if supportedTextApplicationTypes.contains(lower) { return true }
        if lower.isEmpty {
            return hasSimpleTextLikeExtension(name)
        }
        return false
    }

    /// Validates an attachment against all host rules (`server/attachments.ts`) and builds a `PendingAttachment`.
    public static func validateAndCreate(
        name: String,
        mimeType: String?,
        data: Data,
        existing: [PendingAttachment]
    ) -> Result<PendingAttachment, AttachmentValidationError> {
        guard existing.count < maxAttachments else {
            return .failure(.tooManyAttachments(max: maxAttachments))
        }

        let cleanName = sanitizeName(name)
        let byteSize = data.count
        let existingBytes = existing.reduce(0) { $0 + $1.byteSize }

        let resolvedMime = resolveMimeType(provided: mimeType, name: cleanName, data: data)

        // 1. Supported image types (PNG, JPEG, GIF, WebP)
        if supportedImageMimeTypes.contains(resolvedMime) {
            if byteSize > maxImageBytes {
                return .failure(.imageTooLarge(name: cleanName, maxBytes: maxImageBytes))
            }
            if existingBytes + byteSize > maxTotalBytes {
                return .failure(.totalTooLarge(maxBytes: maxTotalBytes))
            }

            // Require valid image magic bytes matching a supported format; prefer sniffed MIME so
            // media_type always matches actual bytes.
            guard let sniffed = sniffMimeType(from: data), supportedImageMimeTypes.contains(sniffed) else {
                return .failure(.invalidImage(name: cleanName))
            }

            // Inspect image dimensions from header metadata without decoding full bitmap pixels.
            guard let dims = inspectImageDimensions(data: data), dims.width > 0, dims.height > 0 else {
                return .failure(.invalidImage(name: cleanName))
            }

            let base64 = data.base64EncodedString()
            return .success(PendingAttachment(
                name: cleanName,
                mimeType: sniffed,
                rawData: data,
                base64Data: base64,
                byteSize: byteSize,
                pixelWidth: dims.width,
                pixelHeight: dims.height,
                isImage: true
            ))
        }

        // 2. PDF documents
        if resolvedMime == "application/pdf" {
            if byteSize > maxPdfBytes {
                return .failure(.pdfTooLarge(name: cleanName, maxBytes: maxPdfBytes))
            }
            if existingBytes + byteSize > maxTotalBytes {
                return .failure(.totalTooLarge(maxBytes: maxTotalBytes))
            }
            guard sniffMimeType(from: data) == "application/pdf" else {
                return .failure(.invalidPdf(name: cleanName))
            }

            let base64 = data.base64EncodedString()
            return .success(PendingAttachment(
                name: cleanName,
                mimeType: "application/pdf",
                rawData: data,
                base64Data: base64,
                byteSize: byteSize,
                pixelWidth: 0,
                pixelHeight: 0,
                isImage: false
            ))
        }

        // 3. Reject unsupported image/* types explicitly (e.g. TIFF, HEIC, BMP, SVG)
        if resolvedMime.hasPrefix("image/") {
            return .failure(.unsupportedType(name: cleanName))
        }

        // 4. Text files (UTF-8, non-NUL)
        let ext = filenameExtension(of: cleanName)
        let isKnownBinary = !ext.isEmpty && knownBinaryExtensions.contains(ext)
        let canTreatAsText: Bool
        if isTextMimeType(resolvedMime, name: cleanName) {
            canTreatAsText = !isKnownBinary
        } else if isGenericOrEmpty(resolvedMime) && !isKnownBinary {
            // Unknown/generic MIME: allow as text only if bytes are valid NUL-free UTF-8
            canTreatAsText = true
        } else {
            canTreatAsText = false
        }

        if canTreatAsText {
            if byteSize > maxTextBytes {
                return .failure(.textTooLarge(name: cleanName, maxBytes: maxTextBytes))
            }
            if existingBytes + byteSize > maxTotalBytes {
                return .failure(.totalTooLarge(maxBytes: maxTotalBytes))
            }
            guard !data.contains(0), String(data: data, encoding: .utf8) != nil else {
                return .failure(isGenericOrEmpty(resolvedMime)
                    ? .unsupportedType(name: cleanName)
                    : .notTextFile(name: cleanName))
            }

            let finalMime = isGenericOrEmpty(resolvedMime) ? "text/plain" : resolvedMime
            let base64 = data.base64EncodedString()
            return .success(PendingAttachment(
                name: cleanName,
                mimeType: finalMime,
                rawData: data,
                base64Data: base64,
                byteSize: byteSize,
                pixelWidth: 0,
                pixelHeight: 0,
                isImage: false
            ))
        }

        return .failure(.unsupportedType(name: cleanName))
    }

    // MARK: - Private Helpers

    private static func normalizeMime(_ raw: String?) -> String {
        guard let raw else { return "" }
        let base = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? raw
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "image/jpg" { return "image/jpeg" }
        return trimmed
    }

    private static func isGenericOrEmpty(_ mime: String) -> Bool {
        mime.isEmpty ||
        mime == "application/octet-stream" ||
        mime == "binary/octet-stream" ||
        mime == "application/x-unknown"
    }

    private static func filenameExtension(of name: String) -> String {
        let lower = name.lowercased()
        if lower == "dockerfile" || lower == "makefile" { return lower }
        guard let dot = lower.lastIndex(of: "."), dot != lower.startIndex else { return "" }
        let afterDot = lower.index(after: dot)
        guard afterDot < lower.endIndex else { return "" }
        return String(lower[afterDot...])
    }

    private static func hasSimpleTextLikeExtension(_ name: String) -> Bool {
        let ext = filenameExtension(of: name)
        guard !ext.isEmpty, ext.count <= 8 else { return false }
        return ext.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || // 0-9
            ($0.value >= 0x41 && $0.value <= 0x5A) || // A-Z
            ($0.value >= 0x61 && $0.value <= 0x7A) || // a-z
            $0.value == 0x5F                          // _
        }
    }

    private static func resolveMimeType(provided: String?, name: String, data: Data) -> String {
        let normalized = normalizeMime(provided)
        if !isGenericOrEmpty(normalized) {
            return normalized
        }

        // Sniff magic bytes first (PNG/JPEG/GIF/WebP/PDF).
        if let sniffed = sniffMimeType(from: data) {
            return sniffed
        }

        // Fall back to filename extension if available.
        let ext = filenameExtension(of: name)
        if !ext.isEmpty, let extMime = mimeType(forFilenameExtension: ext) {
            return extMime
        }

        return normalized
    }

    private static func inspectImageDimensions(data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              rawW > 0, rawH > 0 else {
            return nil
        }

        // Respect EXIF orientation 5..8 (90°/270° rotated) so reported dimensions match rendered orientation.
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation >= 5 && orientation <= 8 {
            return (width: rawH, height: rawW)
        }
        return (width: rawW, height: rawH)
    }
}

// MARK: - Inline Chat Image GPU Texture Cache

/// Thread-safe LRU GPU texture cache for inline chat images and pending attachment thumbnails.
/// Bounds decode resolution via ImageIO thumbnails (EXIF-aware) and enforces both texture-count
/// and GPU-memory budgets so large screenshots never exhaust VRAM.
public final class ChatImageTextureCache: @unchecked Sendable {
    public struct CachedTexture: @unchecked Sendable {
        public let texture: MTLTexture
        public let width: Int
        public let height: Int

        public init(texture: MTLTexture, width: Int, height: Int) {
            self.texture = texture
            self.width = width
            self.height = height
        }
    }

    public static let defaultMaxTextureCount: Int = 32
    public static let defaultMaxMemoryBytes: Int = 64 * 1024 * 1024

    private struct CacheEntry {
        let cached: CachedTexture
        let byteSize: Int
        var lastUsedTick: UInt64
    }

    private let device: MTLDevice
    private let maxTextureCount: Int
    private let maxMemoryBytes: Int
    private let lock = NSLock()
    private var entries: [String: CacheEntry] = [:]
    private var inFlightKeys: Set<String> = []
    private var currentMemoryBytes: Int = 0
    private var accessTick: UInt64 = 0

    public init(
        device: MTLDevice,
        maxTextureCount: Int = defaultMaxTextureCount,
        maxMemoryBytes: Int = defaultMaxMemoryBytes
    ) {
        self.device = device
        self.maxTextureCount = max(1, maxTextureCount)
        self.maxMemoryBytes = max(4 * 1024, maxMemoryBytes)
    }

    /// Number of currently cached GPU textures.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// Approximate GPU memory currently held by cached textures in bytes.
    public var totalMemoryBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return currentMemoryBytes
    }

    /// Returns a cached texture for `key` and marks it as most-recently used.
    public func texture(forKey key: String) -> CachedTexture? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        accessTick &+= 1
        entry.lastUsedTick = accessTick
        entries[key] = entry
        return entry.cached
    }

    /// Decodes image bytes into a bounded, EXIF-oriented premultiplied BGRA8 `MTLTexture`,
    /// inserts it under `key`, and evicts LRU entries if over the count or memory budget.
    /// Decoding and upload occur outside the cache lock so the render loop is never stalled.
    @discardableResult
    public func insertImageData(_ data: Data, forKey key: String, maxDimension: Int = 1024) -> CachedTexture? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let boundedMax = max(1, min(maxDimension, 4096))
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedMax
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        var pixels = [UInt8](repeating: 0, count: byteCount)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        #if os(macOS) && arch(x86_64)
        desc.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        desc.storageMode = .shared
        #endif

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }

        pixels.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: bytesPerRow
            )
        }

        let cached = CachedTexture(texture: texture, width: width, height: height)

        lock.lock()
        if let existing = entries.removeValue(forKey: key) {
            currentMemoryBytes = max(0, currentMemoryBytes - existing.byteSize)
        }
        accessTick &+= 1
        entries[key] = CacheEntry(cached: cached, byteSize: byteCount, lastUsedTick: accessTick)
        currentMemoryBytes += byteCount
        evictIfNeededLocked(preserving: key)
        lock.unlock()

        return cached
    }

    /// Marks an image fetch as in flight. Returns `true` if the caller acquired the fetch slot,
    /// or `false` if another fetch for `key` is already in progress.
    public func markFetchInFlight(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inFlightKeys.insert(key).inserted
    }

    /// Releases the in-flight fetch marker for `key`.
    public func finishFetch(_ key: String) {
        lock.lock()
        inFlightKeys.remove(key)
        lock.unlock()
    }

    /// Removes a single cached texture entry, if present.
    public func remove(forKey key: String) {
        lock.lock()
        if let removed = entries.removeValue(forKey: key) {
            currentMemoryBytes = max(0, currentMemoryBytes - removed.byteSize)
        }
        lock.unlock()
    }

    /// Clears all cached textures and in-flight fetch markers.
    public func clear() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        inFlightKeys.removeAll(keepingCapacity: false)
        currentMemoryBytes = 0
        lock.unlock()
    }

    // MARK: - Private LRU Eviction (Must be called with `lock` held)

    private func evictIfNeededLocked(preserving protectedKey: String) {
        while entries.count > maxTextureCount || currentMemoryBytes > maxMemoryBytes {
            var oldestKey: String?
            var oldestTick: UInt64 = .max
            for (k, entry) in entries where k != protectedKey {
                if entry.lastUsedTick < oldestTick {
                    oldestTick = entry.lastUsedTick
                    oldestKey = k
                }
            }
            guard let evictKey = oldestKey, let removed = entries.removeValue(forKey: evictKey) else {
                break
            }
            currentMemoryBytes = max(0, currentMemoryBytes - removed.byteSize)
        }
    }
}
