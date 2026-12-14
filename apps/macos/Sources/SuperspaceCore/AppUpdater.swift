import CryptoKit
import Foundation

/// Signed update feed manifest served as `updates.json` on GitHub Releases.
/// Field layout and `canonicalPayload()` MUST remain byte-for-byte identical to
/// `tools/sign-update-manifest.swift`.
public struct UpdateManifest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let channel: String
    public let version: String
    public let build: Int
    public let minMacOS: String
    public let downloadURL: String
    public let sha256: String
    public let sizeBytes: Int64
    public let publishedAt: String
    public let notesURL: String
    public let notesSummary: String
    public let signature: String

    public init(
        schemaVersion: Int = 1,
        channel: String = "stable",
        version: String,
        build: Int,
        minMacOS: String = "14.0",
        downloadURL: String,
        sha256: String,
        sizeBytes: Int64,
        publishedAt: String,
        notesURL: String,
        notesSummary: String,
        signature: String
    ) {
        self.schemaVersion = schemaVersion
        self.channel = channel
        self.version = version
        self.build = build
        self.minMacOS = minMacOS
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.publishedAt = publishedAt
        self.notesURL = notesURL
        self.notesSummary = notesSummary
        self.signature = signature
    }

    /// Bijective single-line escaping for `notesSummary` so literal `\n` and actual newlines
    /// can never collide in the canonical signing payload.
    public static func escapeCanonicalNotesSummary(_ notesSummary: String) -> String {
        notesSummary
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Deterministic newline-delimited canonical payload signed with Ed25519.
    /// Must stay bit-for-bit identical to `SignedUpdateManifest.canonicalPayload` in
    /// `tools/sign-update-manifest.swift`.
    public static func canonicalPayload(
        schemaVersion: Int,
        channel: String,
        version: String,
        build: Int,
        minMacOS: String,
        downloadURL: String,
        sha256: String,
        sizeBytes: Int64,
        publishedAt: String,
        notesURL: String,
        notesSummary: String
    ) -> Data {
        let lines = [
            "superspace-update-manifest-v\(schemaVersion)",
            "channel=\(channel)",
            "version=\(version)",
            "build=\(build)",
            "minMacOS=\(minMacOS)",
            "downloadURL=\(downloadURL)",
            "sha256=\(sha256.lowercased())",
            "sizeBytes=\(sizeBytes)",
            "publishedAt=\(publishedAt)",
            "notesURL=\(notesURL)",
            "notesSummary=\(escapeCanonicalNotesSummary(notesSummary))"
        ]
        return Data(lines.joined(separator: "\n").utf8)
    }

    public func canonicalPayload() -> Data {
        Self.canonicalPayload(
            schemaVersion: schemaVersion,
            channel: channel,
            version: version,
            build: build,
            minMacOS: minMacOS,
            downloadURL: downloadURL,
            sha256: sha256,
            sizeBytes: sizeBytes,
            publishedAt: publishedAt,
            notesURL: notesURL,
            notesSummary: notesSummary
        )
    }
}

/// Persisted inside `~/Library/Caches/sh.superspace.app/Updates/last-install-receipt.json`
/// right before spawning the swap trampoline so post-restart cleanup ONLY deletes a backup
/// bundle that Superspace itself created for this exact install transition.
public struct UpdateInstallReceipt: Codable, Equatable, Sendable {
    public let backupPath: String
    public let targetAppPath: String
    public let installedBuild: Int
    public let previousBuild: Int
    public let bundleIdentifier: String
    public let createdAtEpoch: Double

    public init(
        backupPath: String,
        targetAppPath: String,
        installedBuild: Int,
        previousBuild: Int,
        bundleIdentifier: String,
        createdAtEpoch: Double
    ) {
        self.backupPath = backupPath
        self.targetAppPath = targetAppPath
        self.installedBuild = installedBuild
        self.previousBuild = previousBuild
        self.bundleIdentifier = bundleIdentifier
        self.createdAtEpoch = createdAtEpoch
    }
}

public enum UpdateStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(checkedAtEpoch: Double)
    case available(UpdateManifest)
    case downloading(UpdateManifest, progress: Double)
    case verifying(UpdateManifest)
    case readyToInstall(UpdateManifest, stagedAppPath: String)
    case installing(UpdateManifest)
    case error(String)

    public var manifest: UpdateManifest? {
        switch self {
        case .available(let m),
             .downloading(let m, _),
             .verifying(let m),
             .readyToInstall(let m, _),
             .installing(let m):
            return m
        case .idle, .checking, .upToDate, .error:
            return nil
        }
    }
}

public enum UpdateInstallEligibility: Equatable, Sendable {
    case eligible
    case ineligible(reason: String)
}

public enum UpdateValidationError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchema(Int)
    case unsupportedChannel(String)
    case invalidVersion(String)
    case invalidBuild(Int)
    case invalidMinMacOS(String)
    case invalidSize(Int64)
    case invalidSHA256
    case invalidURL(String)
    case controlCharacterInField(String)
    case notesTooLong(Int)
    case invalidPublicKey
    case invalidSignatureEncoding
    case signatureVerificationFailed
    case ioError(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case sha256Mismatch
    case invalidArchiveStructure(String)
    case uncompressedSizeLimitExceeded(Int64)
    case archiveEntryCountLimitExceeded(Int)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let v):
            return "Unsupported update manifest schema v\(v)."
        case .unsupportedChannel(let ch):
            return "Unsupported update channel “\(ch)”."
        case .invalidVersion:
            return "Update manifest contains an invalid version string."
        case .invalidBuild:
            return "Update manifest contains an invalid build number."
        case .invalidMinMacOS:
            return "Update manifest contains an invalid minimum macOS version."
        case .invalidSize:
            return "Update archive size is outside allowed bounds."
        case .invalidSHA256:
            return "Update manifest contains a malformed SHA-256 digest."
        case .invalidURL(let field):
            return "Update manifest contains a disallowed URL in \(field)."
        case .controlCharacterInField(let field):
            return "Update manifest contains disallowed control characters in \(field)."
        case .notesTooLong:
            return "Update manifest release notes exceed maximum length."
        case .invalidPublicKey:
            return "Pinned updater public key is invalid."
        case .invalidSignatureEncoding:
            return "Update manifest signature is malformed."
        case .signatureVerificationFailed:
            return "Update manifest Ed25519 signature verification failed."
        case .ioError(let msg):
            return msg
        case .sizeMismatch(let expected, let actual):
            return "Downloaded archive size mismatch (expected \(expected) bytes, got \(actual))."
        case .sha256Mismatch:
            return "Downloaded archive SHA-256 checksum verification failed."
        case .invalidArchiveStructure(let msg):
            return "Update archive structure is invalid: \(msg)"
        case .uncompressedSizeLimitExceeded:
            return "Update archive uncompressed size exceeds allowed safety limit."
        case .archiveEntryCountLimitExceeded:
            return "Update archive entry count exceeds allowed safety limit."
        }
    }
}

/// Pure-Swift, AppKit-free cryptographic manifest verification, anti-downgrade evaluation,
/// streaming SHA-256 checking, ZIP central-directory expansion bounds checking, URL allowlisting,
/// and install-location eligibility checks.
public enum AppUpdater {
    public static let pinnedPublicKeyBase64 = "MqJ3dThjV99rettxsX/eKNIyhmIeRI6Knf0zYulpLeo="
    public static let expectedBundleIdentifier = "sh.superspace.app"
    public static let expectedTeamIdentifier = "ZQK6SX26CE"
    /// Exact Apple TN3127 Developer ID Application designated requirement (verifies Developer ID CA intermediate
    /// OID `1.2.840.113635.100.6.2.6`, Developer ID Application leaf OID `1.2.840.113635.100.6.1.13`, and Team ID).
    public static let developerIDDesignatedRequirement =
        "identifier \"\(expectedBundleIdentifier)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"\(expectedTeamIdentifier)\""
    public static let defaultFeedURL = URL(string: "https://github.com/OskarGroth/superspace/releases/latest/download/updates.json")!
    public static let maxManifestBytes = 64 * 1024
    public static let maxArchiveBytes: Int64 = 200 * 1024 * 1024
    public static let maxUncompressedArchiveBytes: Int64 = 512 * 1024 * 1024
    public static let maxArchiveEntryCount: Int = 10_000
    public static let maxNotesSummaryChars = 600

    private static let maxCentralDirectoryBytes: Int64 = 32 * 1024 * 1024

    private static let allowedHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "superspace.sh",
        "www.superspace.sh"
    ]

    /// Strictly allows HTTPS URLs with no embedded credentials (`user`/`password`)
    /// and a host matching the pinned Superspace / GitHub Release allowlist.
    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard !raw.isEmpty,
              !containsDisallowedControlOrWhitespace(raw) else {
            return false
        }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        guard let scheme = comps.scheme?.lowercased(),
              scheme == "https",
              url.scheme?.lowercased() == "https" else {
            return false
        }
        guard comps.user == nil,
              comps.password == nil,
              url.user == nil,
              url.password == nil else {
            return false
        }
        if let port = comps.port, port != 443 {
            return false
        }
        guard let host = comps.host?.lowercased(),
              !host.isEmpty,
              host == url.host?.lowercased(),
              allowedHosts.contains(host) else {
            return false
        }
        return true
    }

    /// Validates all manifest fields and verifies the Ed25519 signature over `canonicalPayload()`.
    public static func verifyManifest(
        _ manifest: UpdateManifest,
        publicKeyBase64: String = pinnedPublicKeyBase64
    ) -> Result<Void, UpdateValidationError> {
        guard manifest.schemaVersion == 1 else {
            return .failure(.unsupportedSchema(manifest.schemaVersion))
        }
        guard manifest.channel == "stable" else {
            return .failure(.unsupportedChannel(manifest.channel))
        }
        guard manifest.build > 0 else {
            return .failure(.invalidBuild(manifest.build))
        }
        guard manifest.sizeBytes > 0 && manifest.sizeBytes <= maxArchiveBytes else {
            return .failure(.invalidSize(manifest.sizeBytes))
        }

        let singleLineFields: [(String, String)] = [
            ("channel", manifest.channel),
            ("version", manifest.version),
            ("minMacOS", manifest.minMacOS),
            ("downloadURL", manifest.downloadURL),
            ("sha256", manifest.sha256),
            ("publishedAt", manifest.publishedAt),
            ("notesURL", manifest.notesURL)
        ]
        for (name, value) in singleLineFields {
            if containsControlCharacters(value) {
                return .failure(.controlCharacterInField(name))
            }
        }

        let trimmedVersion = manifest.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVersion.isEmpty,
              trimmedVersion == manifest.version,
              trimmedVersion.count <= 64,
              !trimmedVersion.contains("/"),
              !trimmedVersion.contains("\\") else {
            return .failure(.invalidVersion(manifest.version))
        }

        guard parseDottedVersion(manifest.minMacOS) != nil else {
            return .failure(.invalidMinMacOS(manifest.minMacOS))
        }

        guard manifest.notesSummary.count <= maxNotesSummaryChars else {
            return .failure(.notesTooLong(manifest.notesSummary.count))
        }
        if containsDisallowedNotesControl(manifest.notesSummary) {
            return .failure(.controlCharacterInField("notesSummary"))
        }

        guard isExact64HexASCII(manifest.sha256) else {
            return .failure(.invalidSHA256)
        }

        guard let dlURL = URL(string: manifest.downloadURL),
              isAllowedDownloadURL(dlURL) else {
            return .failure(.invalidURL("downloadURL"))
        }
        guard let notesURL = URL(string: manifest.notesURL),
              isAllowedDownloadURL(notesURL) else {
            return .failure(.invalidURL("notesURL"))
        }

        guard let pubKeyData = Data(base64Encoded: publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              pubKeyData.count == 32,
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData) else {
            return .failure(.invalidPublicKey)
        }

        guard let sigData = Data(base64Encoded: manifest.signature.trimmingCharacters(in: .whitespacesAndNewlines)),
              sigData.count == 64 else {
            return .failure(.invalidSignatureEncoding)
        }

        let payload = manifest.canonicalPayload()
        guard pubKey.isValidSignature(sigData, for: payload) else {
            return .failure(.signatureVerificationFailed)
        }

        return .success(())
    }

    /// Monotonic anti-downgrade check (`manifest.build > currentBuild`, failing closed if `currentBuild <= 0`)
    /// combined with minimum macOS version compatibility (`currentOSVersion >= manifest.minMacOS`).
    public static func isNewer(
        _ manifest: UpdateManifest,
        currentBuild: Int,
        currentOSVersion: String
    ) -> Bool {
        guard manifest.build > 0, currentBuild > 0 else { return false }
        guard manifest.build > currentBuild else { return false }
        guard parseDottedVersion(currentOSVersion) != nil,
              parseDottedVersion(manifest.minMacOS) != nil else {
            return false
        }
        return compareDottedVersion(currentOSVersion, manifest.minMacOS) >= 0
    }

    /// Compares two dotted numeric version strings (e.g. `"15.2"` vs `"14.0.1"`).
    /// Returns `-1` if `lhs < rhs`, `0` if equal, `1` if `lhs > rhs`.
    public static func compareDottedVersion(_ lhs: String, _ rhs: String) -> Int {
        let a = parseDottedVersion(lhs) ?? []
        let b = parseDottedVersion(rhs) ?? []
        let count = max(a.count, b.count)
        for i in 0..<count {
            let va = i < a.count ? a[i] : 0
            let vb = i < b.count ? b[i] : 0
            if va < vb { return -1 }
            if va > vb { return 1 }
        }
        return 0
    }

    /// Streams a file in 1 MB chunks using `CryptoKit.SHA256`, verifying both exact
    /// byte length and constant-time SHA-256 digest match.
    public static func verifySHA256(
        fileURL: URL,
        expectedHex: String,
        expectedSizeBytes: Int64
    ) -> Result<Void, UpdateValidationError> {
        guard let expectedBytes = decode64HexBytes(expectedHex) else {
            return .failure(.invalidSHA256)
        }
        guard expectedSizeBytes > 0 && expectedSizeBytes <= maxArchiveBytes else {
            return .failure(.invalidSize(expectedSizeBytes))
        }

        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: fileURL)
        } catch {
            return .failure(.ioError("Cannot open downloaded archive: \(error.localizedDescription)"))
        }
        defer { try? fh.close() }

        var hasher = SHA256()
        var total: Int64 = 0
        let chunkSize = 1024 * 1024

        while true {
            let chunk: Data
            do {
                guard let read = try fh.read(upToCount: chunkSize) else {
                    break
                }
                chunk = read
            } catch {
                return .failure(.ioError("Failed reading downloaded archive: \(error.localizedDescription)"))
            }
            if chunk.isEmpty { break }
            total += Int64(chunk.count)
            if total > maxArchiveBytes || total > expectedSizeBytes {
                return .failure(.sizeMismatch(expected: expectedSizeBytes, actual: total))
            }
            hasher.update(data: chunk)
        }

        guard total == expectedSizeBytes else {
            return .failure(.sizeMismatch(expected: expectedSizeBytes, actual: total))
        }

        let digest = Array(hasher.finalize())
        guard digest.count == expectedBytes.count else {
            return .failure(.sha256Mismatch)
        }
        var diff: UInt8 = 0
        for i in 0..<digest.count {
            diff |= (digest[i] ^ expectedBytes[i])
        }
        guard diff == 0 else {
            return .failure(.sha256Mismatch)
        }
        return .success(())
    }

    /// Inspects a ZIP archive's End-of-Central-Directory & Central Directory records (including ZIP64)
    /// BEFORE extraction to enforce strict uncompressed byte-size and entry-count bounds (anti-zip-bomb).
    public static func inspectZipBounds(
        fileURL: URL,
        maxUncompressedBytes: Int64 = maxUncompressedArchiveBytes,
        maxEntries: Int = maxArchiveEntryCount
    ) -> Result<(entryCount: Int, totalUncompressedBytes: Int64), UpdateValidationError> {
        guard maxUncompressedBytes > 0, maxEntries > 0 else {
            return .failure(.invalidArchiveStructure("Invalid zip inspection bounds."))
        }
        let fh: FileHandle
        do {
            fh = try FileHandle(forReadingFrom: fileURL)
        } catch {
            return .failure(.ioError("Cannot open archive for inspection: \(error.localizedDescription)"))
        }
        defer { try? fh.close() }

        let fileSizeU64: UInt64
        do {
            fileSizeU64 = try fh.seekToEnd()
        } catch {
            return .failure(.ioError("Cannot determine archive length: \(error.localizedDescription)"))
        }
        guard fileSizeU64 >= 22, fileSizeU64 <= UInt64(maxArchiveBytes) else {
            return .failure(.invalidArchiveStructure("Archive size out of ZIP bounds."))
        }

        // Read trailing window up to 65,557 bytes (22-byte EOCD + 65,535 max comment)
        let tailReadLen = Int(min(fileSizeU64, 65_557))
        let tailStartOffset = fileSizeU64 - UInt64(tailReadLen)
        let tailData: Data
        do {
            try fh.seek(toOffset: tailStartOffset)
            tailData = try fh.read(upToCount: tailReadLen) ?? Data()
        } catch {
            return .failure(.ioError("Failed reading ZIP trailer: \(error.localizedDescription)"))
        }
        guard tailData.count == tailReadLen else {
            return .failure(.invalidArchiveStructure("Truncated ZIP trailer."))
        }

        // Scan backwards for EOCD signature `0x06054b50` with exact comment length match
        var eocdLocalIdx: Int?
        var idx = tailData.count - 22
        while idx >= 0 {
            if readUInt32LE(tailData, at: idx) == 0x0605_4b50 {
                let commentLen = Int(readUInt16LE(tailData, at: idx + 20))
                if idx + 22 + commentLen == tailData.count {
                    eocdLocalIdx = idx
                    break
                }
            }
            idx -= 1
        }
        guard let eocdIdx = eocdLocalIdx else {
            return .failure(.invalidArchiveStructure("Missing ZIP End-of-Central-Directory record."))
        }

        var declaredEntries = UInt64(readUInt16LE(tailData, at: eocdIdx + 10))
        var cdSize = UInt64(readUInt32LE(tailData, at: eocdIdx + 12))
        var cdOffset = UInt64(readUInt32LE(tailData, at: eocdIdx + 16))

        // Handle ZIP64 EOCD Locator if any field is saturated
        if declaredEntries == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocdIdx >= 20, readUInt32LE(tailData, at: eocdIdx - 20) == 0x0706_4b50 else {
                return .failure(.invalidArchiveStructure("Missing ZIP64 EOCD locator."))
            }
            let z64Offset = readUInt64LE(tailData, at: eocdIdx - 12)
            guard z64Offset + 56 <= fileSizeU64 else {
                return .failure(.invalidArchiveStructure("Invalid ZIP64 EOCD offset."))
            }
            let z64Data: Data
            do {
                try fh.seek(toOffset: z64Offset)
                z64Data = try fh.read(upToCount: 56) ?? Data()
            } catch {
                return .failure(.ioError("Failed reading ZIP64 EOCD: \(error.localizedDescription)"))
            }
            guard z64Data.count == 56, readUInt32LE(z64Data, at: 0) == 0x0606_4b50 else {
                return .failure(.invalidArchiveStructure("Corrupt ZIP64 EOCD record."))
            }
            declaredEntries = readUInt64LE(z64Data, at: 32)
            cdSize = readUInt64LE(z64Data, at: 40)
            cdOffset = readUInt64LE(z64Data, at: 48)
        }

        guard declaredEntries <= UInt64(maxEntries) else {
            return .failure(.archiveEntryCountLimitExceeded(Int(min(declaredEntries, UInt64(Int.max)))))
        }
        guard cdSize <= UInt64(maxCentralDirectoryBytes),
              cdOffset <= fileSizeU64,
              cdSize <= fileSizeU64 - cdOffset else {
            return .failure(.invalidArchiveStructure("Central directory bounds exceed archive size."))
        }

        let cdData: Data
        do {
            try fh.seek(toOffset: cdOffset)
            cdData = try fh.read(upToCount: Int(cdSize)) ?? Data()
        } catch {
            return .failure(.ioError("Failed reading ZIP central directory: \(error.localizedDescription)"))
        }
        guard cdData.count == Int(cdSize) else {
            return .failure(.invalidArchiveStructure("Truncated ZIP central directory."))
        }

        var cursor = 0
        var count = 0
        var totalUncompressed: Int64 = 0

        while cursor < cdData.count {
            guard cursor + 46 <= cdData.count else {
                return .failure(.invalidArchiveStructure("Truncated central directory file header."))
            }
            guard readUInt32LE(cdData, at: cursor) == 0x0201_4b50 else {
                return .failure(.invalidArchiveStructure("Invalid central directory header signature."))
            }
            count += 1
            if count > maxEntries {
                return .failure(.archiveEntryCountLimitExceeded(count))
            }

            let compressedSize32 = readUInt32LE(cdData, at: cursor + 20)
            let uncompressedSize32 = readUInt32LE(cdData, at: cursor + 24)
            let nameLen = Int(readUInt16LE(cdData, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cdData, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cdData, at: cursor + 32))

            let headerTotal = 46 + nameLen + extraLen + commentLen
            guard cursor + headerTotal <= cdData.count else {
                return .failure(.invalidArchiveStructure("Central directory entry exceeds directory bounds."))
            }

            var entryUncompressed: UInt64 = UInt64(uncompressedSize32)
            if uncompressedSize32 == 0xFFFF_FFFF {
                let extraStart = cursor + 46 + nameLen
                let extraEnd = extraStart + extraLen
                guard let z64Uncompressed = parseZip64UncompressedSize(
                    in: cdData,
                    extraStart: extraStart,
                    extraEnd: extraEnd,
                    compressedNeeds64: (compressedSize32 == 0xFFFF_FFFF)
                ) else {
                    return .failure(.invalidArchiveStructure("Missing ZIP64 uncompressed size extra field."))
                }
                entryUncompressed = z64Uncompressed
            }

            guard entryUncompressed <= UInt64(maxUncompressedBytes) else {
                return .failure(.uncompressedSizeLimitExceeded(maxUncompressedBytes + 1))
            }
            let (nextTotal, overflow) = totalUncompressed.addingReportingOverflow(Int64(entryUncompressed))
            if overflow || nextTotal > maxUncompressedBytes {
                return .failure(.uncompressedSizeLimitExceeded(overflow ? Int64.max : nextTotal))
            }
            totalUncompressed = nextTotal
            cursor += headerTotal
        }

        guard UInt64(count) == declaredEntries else {
            return .failure(.invalidArchiveStructure("Central directory entry count mismatch."))
        }
        return .success((entryCount: count, totalUncompressedBytes: totalUncompressed))
    }

    /// Evaluates whether the currently running bundle path is eligible for in-place 1-click updates.
    public static func evaluateInstallEligibility(bundlePath: String) -> UpdateInstallEligibility {
        let trimmed = bundlePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .ineligible(reason: "Move Superspace.app into /Applications to enable 1-click updates.")
        }
        let standardized = (trimmed as NSString).standardizingPath
        if standardized.contains("/.build/") || trimmed.contains("/.build/") {
            return .ineligible(reason: "Move Superspace.app into /Applications to enable 1-click updates.")
        }
        if standardized.hasPrefix("/Volumes/") || trimmed.hasPrefix("/Volumes/") {
            return .ineligible(reason: "Move Superspace.app into /Applications to enable 1-click updates.")
        }
        if standardized.contains("/AppTranslocation/") || trimmed.contains("/AppTranslocation/") {
            return .ineligible(reason: "Move Superspace.app into /Applications to enable 1-click updates.")
        }
        guard standardized.hasSuffix(".app") else {
            return .ineligible(reason: "Move Superspace.app into /Applications to enable 1-click updates.")
        }
        return .eligible
    }

    // MARK: - Internal Helpers

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let b0 = UInt16(data[data.startIndex + offset])
        let b1 = UInt16(data[data.startIndex + offset + 1])
        return b0 | (b1 << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func parseZip64UncompressedSize(
        in data: Data,
        extraStart: Int,
        extraEnd: Int,
        compressedNeeds64: Bool
    ) -> UInt64? {
        var pos = extraStart
        while pos + 4 <= extraEnd {
            let headerId = readUInt16LE(data, at: pos)
            let fieldSize = Int(readUInt16LE(data, at: pos + 2))
            let fieldDataStart = pos + 4
            guard fieldDataStart + fieldSize <= extraEnd else { return nil }
            if headerId == 0x0001 {
                // Per APPNOTE 4.5.3: Original Size comes first when uncompressedSize == 0xFFFFFFFF
                let needed = compressedNeeds64 ? 16 : 8
                guard fieldSize >= needed else { return nil }
                return readUInt64LE(data, at: fieldDataStart)
            }
            pos = fieldDataStart + fieldSize
        }
        return nil
    }

    private static func containsControlCharacters(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F {
                return true
            }
        }
        return false
    }

    private static func containsDisallowedControlOrWhitespace(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v <= 0x20 || v == 0x7F {
                return true
            }
        }
        return false
    }

    private static func containsDisallowedNotesControl(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 {
                continue
            }
            if v < 0x20 || v == 0x7F {
                return true
            }
        }
        return false
    }

    private static func isExact64HexASCII(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard bytes.count == 64 else { return false }
        for b in bytes {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isLowerHex = (b >= 0x61 && b <= 0x66)
            let isUpperHex = (b >= 0x41 && b <= 0x46)
            if !(isDigit || isLowerHex || isUpperHex) {
                return false
            }
        }
        return true
    }

    private static func decode64HexBytes(_ s: String) -> [UInt8]? {
        let bytes = Array(s.utf8)
        guard bytes.count == 64 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(32)
        func nibble(_ b: UInt8) -> UInt8? {
            if b >= 0x30 && b <= 0x39 { return b - 0x30 }
            if b >= 0x61 && b <= 0x66 { return b - 0x61 + 10 }
            if b >= 0x41 && b <= 0x46 { return b - 0x41 + 10 }
            return nil
        }
        var i = 0
        while i < 64 {
            guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private static func parseDottedVersion(_ raw: String) -> [Int]? {
        guard !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.utf8.count <= 6 else { return nil }
            for b in part.utf8 {
                guard b >= 0x30 && b <= 0x39 else { return nil }
            }
            guard let v = Int(part), v >= 0 else { return nil }
            nums.append(v)
        }
        return nums
    }
}
