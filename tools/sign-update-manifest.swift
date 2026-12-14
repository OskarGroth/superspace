#!/usr/bin/env swift
import CryptoKit
import Foundation
import Security

/// Superspace Ed25519 Update Manifest Keygen, Signer & Verifier.
///
/// Private key lives strictly in the macOS login Keychain under service
/// `sh.superspace.updater.ed25519-private-key` (never written to disk or git).
/// Only the 32-byte Base64 public key is printed/committed.
///
/// Usage:
///   swift tools/sign-update-manifest.swift keygen
///   swift tools/sign-update-manifest.swift pubkey
///   swift tools/sign-update-manifest.swift sign \
///     --version 0.2.0 --build 232 --min-macos 14.0 \
///     --url https://github.com/OskarGroth/superspace/releases/download/v0.2.0/Superspace-0.2.0-arm64.zip \
///     --archive apps/macos/dist/release/Superspace-0.2.0-arm64.zip \
///     --expected-pubkey-file tools/updater-public-ed25519-key.txt \
///     --notes "Short summary of release highlights." \
///     --out apps/macos/dist/release/updates.json
///   swift tools/sign-update-manifest.swift verify \
///     --manifest apps/macos/dist/release/updates.json \
///     --pubkey-file tools/updater-public-ed25519-key.txt

let keychainService = "sh.superspace.updater.ed25519-private-key"
let keychainAccount = "superspace-release-signing"

struct SignedUpdateManifest: Codable {
    let schemaVersion: Int
    let channel: String
    let version: String
    let build: Int
    let minMacOS: String
    let downloadURL: String
    let sha256: String
    let sizeBytes: Int64
    let publishedAt: String
    let notesURL: String
    let notesSummary: String
    let signature: String

    /// Bijective single-line escaping matching `UpdateManifest.escapeCanonicalNotesSummary` in `AppUpdater.swift`.
    static func escapeCanonicalNotesSummary(_ notesSummary: String) -> String {
        notesSummary
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Deterministic newline-delimited canonical signing payload (must stay bit-for-bit identical to `AppUpdater.swift`!).
    static func canonicalPayload(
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

    func canonicalPayload() -> Data {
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

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("Error: \(msg)\n".utf8))
    exit(1)
}

func parseFlags(_ args: [String]) -> [String: String] {
    var opts: [String: String] = [:]
    var i = 1
    while i < args.count {
        let flag = args[i]
        guard flag.hasPrefix("--"), i + 1 < args.count else {
            fail("Invalid argument: \(flag)")
        }
        opts[String(flag.dropFirst(2))] = args[i + 1]
        i += 2
    }
    return opts
}

func readPublicKeyBase64(fromFile path: String) -> String {
    guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
        fail("Cannot read public key file: \(path)")
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = Data(base64Encoded: trimmed),
          data.count == 32,
          (try? Curve25519.Signing.PublicKey(rawRepresentation: data)) != nil else {
        fail("Invalid 32-byte Base64 Ed25519 public key in: \(path)")
    }
    return trimmed
}

func readPrivateKeyFromKeychain() -> Curve25519.Signing.PrivateKey? {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: keychainAccount,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = item as? Data else {
        fail("Failed to read private key from Keychain (OSStatus \(status)).")
    }
    guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
        fail("Stored Keychain item is not a valid 32-byte Curve25519 private key.")
    }
    return key
}

func storePrivateKeyInKeychain(_ key: Curve25519.Signing.PrivateKey) {
    let attrs: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: keychainService,
        kSecAttrAccount as String: keychainAccount,
        kSecAttrLabel as String: "Superspace Update Signing Key (Ed25519)",
        kSecValueData as String: key.rawRepresentation
    ]
    let status = SecItemAdd(attrs as CFDictionary, nil)
    guard status == errSecSuccess else {
        fail("Failed to store private key in Keychain (OSStatus \(status)).")
    }
}

func sha256AndSize(ofFile path: String) -> (sha256: String, sizeBytes: Int64) {
    guard let fh = FileHandle(forReadingAtPath: path) else {
        fail("Cannot open archive file: \(path)")
    }
    defer { try? fh.close() }
    var hasher = SHA256()
    var total: Int64 = 0
    while true {
        let chunk = fh.readData(ofLength: 1024 * 1024)
        if chunk.isEmpty { break }
        hasher.update(data: chunk)
        total += Int64(chunk.count)
    }
    let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    return (hex, total)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fail("Usage: sign-update-manifest.swift <keygen|pubkey|sign|verify> [options]")
}

switch cmd {
case "keygen":
    if let existing = readPrivateKeyFromKeychain() {
        print(existing.publicKey.rawRepresentation.base64EncodedString())
        exit(0)
    }
    let key = Curve25519.Signing.PrivateKey()
    storePrivateKeyInKeychain(key)
    print(key.publicKey.rawRepresentation.base64EncodedString())

case "pubkey":
    guard let key = readPrivateKeyFromKeychain() else {
        fail("No Ed25519 signing key in Keychain. Run `swift tools/sign-update-manifest.swift keygen` first.")
    }
    print(key.publicKey.rawRepresentation.base64EncodedString())

case "sign":
    guard let key = readPrivateKeyFromKeychain() else {
        fail("No Ed25519 signing key in Keychain. Run `swift tools/sign-update-manifest.swift keygen` first.")
    }
    let opts = parseFlags(args)
    if let expectedPubFile = opts["expected-pubkey-file"] {
        let expectedB64 = readPublicKeyBase64(fromFile: expectedPubFile)
        let actualB64 = key.publicKey.rawRepresentation.base64EncodedString()
        guard actualB64 == expectedB64 else {
            fail("Keychain Ed25519 public key (\(actualB64)) does NOT match pinned key in \(expectedPubFile) (\(expectedB64)).")
        }
    }
    guard let version = opts["version"], !version.isEmpty,
          let buildStr = opts["build"], let build = Int(buildStr), build > 0,
          let downloadURL = opts["url"], downloadURL.hasPrefix("https://"),
          let archivePath = opts["archive"],
          let outPath = opts["out"] else {
        fail("Required flags: --version --build --url (https://) --archive --out [--expected-pubkey-file]")
    }
    let channel = opts["channel"] ?? "stable"
    let minMacOS = opts["min-macos"] ?? "14.0"
    let notesURL = opts["notes-url"] ?? "https://github.com/OskarGroth/superspace/releases/tag/v\(version)"
    let notesSummary = opts["notes"] ?? "Superspace v\(version)"
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    let publishedAt = opts["published-at"] ?? iso.string(from: Date())

    let (digestHex, sizeBytes) = sha256AndSize(ofFile: archivePath)
    let payload = SignedUpdateManifest.canonicalPayload(
        schemaVersion: 1,
        channel: channel,
        version: version,
        build: build,
        minMacOS: minMacOS,
        downloadURL: downloadURL,
        sha256: digestHex,
        sizeBytes: sizeBytes,
        publishedAt: publishedAt,
        notesURL: notesURL,
        notesSummary: notesSummary
    )
    guard let sig = try? key.signature(for: payload) else {
        fail("Failed to sign canonical manifest payload.")
    }
    guard key.publicKey.isValidSignature(sig, for: payload) else {
        fail("Self-verification of generated Ed25519 signature failed.")
    }
    let manifest = SignedUpdateManifest(
        schemaVersion: 1,
        channel: channel,
        version: version,
        build: build,
        minMacOS: minMacOS,
        downloadURL: downloadURL,
        sha256: digestHex,
        sizeBytes: sizeBytes,
        publishedAt: publishedAt,
        notesURL: notesURL,
        notesSummary: notesSummary,
        signature: sig.base64EncodedString()
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let json = try? enc.encode(manifest) else {
        fail("Failed to encode manifest JSON.")
    }
    try json.write(to: URL(fileURLWithPath: outPath), options: .atomic)
    print("Signed update manifest -> \(outPath) (v\(version) build \(build), sha256=\(digestHex.prefix(12))…)")

case "verify":
    let opts = parseFlags(args)
    guard let manifestPath = opts["manifest"],
          let pubkeyFile = opts["pubkey-file"] else {
        fail("Required flags: --manifest <path> --pubkey-file <path> [--archive <path>]")
    }
    let pubB64 = readPublicKeyBase64(fromFile: pubkeyFile)
    guard let pubData = Data(base64Encoded: pubB64),
          let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
        fail("Invalid public key in \(pubkeyFile)")
    }
    guard let manifestData = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
          let manifest = try? JSONDecoder().decode(SignedUpdateManifest.self, from: manifestData) else {
        fail("Cannot read or decode update manifest: \(manifestPath)")
    }
    guard manifest.schemaVersion == 1,
          manifest.channel == "stable",
          manifest.build > 0,
          manifest.sizeBytes > 0,
          manifest.sha256.utf8.count == 64,
          manifest.downloadURL.hasPrefix("https://"),
          manifest.notesURL.hasPrefix("https://") else {
        fail("Update manifest failed basic field validation.")
    }
    guard let sigData = Data(base64Encoded: manifest.signature.trimmingCharacters(in: .whitespacesAndNewlines)),
          sigData.count == 64 else {
        fail("Update manifest signature is not a valid 64-byte Base64 Ed25519 signature.")
    }
    guard pubKey.isValidSignature(sigData, for: manifest.canonicalPayload()) else {
        fail("Ed25519 signature verification FAILED for \(manifestPath).")
    }
    if let archivePath = opts["archive"] {
        let (actualSha, actualSize) = sha256AndSize(ofFile: archivePath)
        guard actualSize == manifest.sizeBytes else {
            fail("Archive size mismatch: manifest=\(manifest.sizeBytes), archive=\(actualSize)")
        }
        guard actualSha.lowercased() == manifest.sha256.lowercased() else {
            fail("Archive SHA-256 mismatch: manifest=\(manifest.sha256), archive=\(actualSha)")
        }
    }
    print("Verified update manifest \(manifestPath) (v\(manifest.version) build \(manifest.build), sha256=\(manifest.sha256.prefix(12))…)")

default:
    fail("Unknown subcommand: \(cmd)")
}
