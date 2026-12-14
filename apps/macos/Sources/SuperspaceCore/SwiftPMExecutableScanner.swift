import Foundation
import Darwin

/// One discovered SwiftPM `.executableTarget` inside a workspace checkout.
/// Strictly metadata-only: discovering targets NEVER builds or executes code.
public struct SwiftPMExecutableTarget: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(packageDir)|\(name)" }
    public let name: String
    public let packageDir: String

    public init(name: String, packageDir: String) {
        self.name = name
        self.packageDir = packageDir
    }

    /// Short display folder label (e.g. `"apps/macos"` or last path component).
    public func displayPackageFolder(relativeTo cwd: String?) -> String {
        if let cwd, !cwd.isEmpty {
            let root = URL(fileURLWithPath: cwd).resolvingSymlinksInPath().path
            let pkg = URL(fileURLWithPath: packageDir).resolvingSymlinksInPath().path
            if pkg == root {
                return URL(fileURLWithPath: root).lastPathComponent
            }
            let prefix = root.hasSuffix("/") ? root : (root + "/")
            if pkg.hasPrefix(prefix) {
                return String(pkg.dropFirst(prefix.count))
            }
        }
        return URL(fileURLWithPath: packageDir).lastPathComponent
    }
}

/// Pure-Foundation read-only scanner for local SwiftPM `.executableTarget(name: "...")` declarations.
/// Zero AppKit, zero shell execution, bounded <= 256 KiB per `Package.swift`, and zero symlink escape.
public enum SwiftPMExecutableScanner {
    public static let maxManifestBytes: Int = 256 * 1024

    /// Strictly validates an executable target name against `^[A-Za-z0-9._-]{1,64}$`
    /// (rejecting empty strings, `.` / `..`, whitespace, path separators, and shell metacharacters).
    public static func isValidTargetName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 64 else { return false }
        guard name != ".", name != ".." else { return false }
        return name.unicodeScalars.allSatisfy { sc in
            let v = sc.value
            return (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || (v >= 0x30 && v <= 0x39) // 0-9
                || v == 0x2E // .
                || v == 0x5F // _
                || v == 0x2D // -
        }
    }

    /// Parses valid executable product names (`.executable(name: "...")`, preferred) and
    /// `.executableTarget(name: "...")` names from raw `Package.swift` source.
    /// Comments and multiline string literals are masked out before matching.
    public static func parseExecutableTargetNames(from manifestSource: String) -> [String] {
        guard !manifestSource.isEmpty else { return [] }
        let masked = SwiftUISourceExtractor.maskCommentsAndMultilineStrings(manifestSource)
        let ns = masked as NSString
        var seen: Set<String> = []
        var result: [String] = []

        // Prefer declared executable products first (matches `swift build --product <name>`),
        // then fall back to `.executableTarget(name:)` when no explicit executable product is listed.
        let patterns = [
            #"\.executable\s*\(\s*name\s*:\s*"([^"\r\n]+)""#,
            #"\.executableTarget\s*\(\s*name\s*:\s*"([^"\r\n]+)""#
        ]
        for (idx, pattern) in patterns.enumerated() {
            if idx == 1 && !result.isEmpty { break }
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { continue }
            let matches = regex.matches(in: masked, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges >= 2 {
                let candidate = ns.substring(with: match.range(at: 1))
                guard isValidTargetName(candidate), !seen.contains(candidate) else { continue }
                seen.insert(candidate)
                result.append(candidate)
            }
        }
        return result
    }

    /// Read-only scan of `Package.swift` in `cwd` and immediate `apps/*/` child directories.
    /// Enforces `<= 256 KiB` file size cap, regular-file check, zero symlink escape, and zero shell execution.
    public static func scanExecutableTargets(in cwd: String) -> [SwiftPMExecutableTarget] {
        let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let rootReal = canonicalRealPath(trimmed)
        let rootPrefix = rootReal.hasSuffix("/") ? rootReal : (rootReal + "/")

        // Candidate package directories: cwd itself, then immediate `apps/*/` subdirectories (sorted deterministically).
        var candidateDirs: [String] = [rootReal]
        let appsDir = (rootReal as NSString).appendingPathComponent("apps")
        if isContainedNonSymlinkDirectory(appsDir, rootReal: rootReal, rootPrefix: rootPrefix),
           let children = try? fm.contentsOfDirectory(atPath: appsDir) {
            for child in children.sorted() where !child.hasPrefix(".") {
                let childDir = (appsDir as NSString).appendingPathComponent(child)
                if isContainedNonSymlinkDirectory(childDir, rootReal: rootReal, rootPrefix: rootPrefix) {
                    candidateDirs.append(childDir)
                }
            }
        }

        var targets: [SwiftPMExecutableTarget] = []
        var seenIds: Set<String> = []

        for pkgDir in candidateDirs {
            let manifestPath = (pkgDir as NSString).appendingPathComponent("Package.swift")
            guard let source = readBoundedManifest(atPath: manifestPath, rootReal: rootReal, rootPrefix: rootPrefix) else {
                continue
            }
            for name in parseExecutableTargetNames(from: source) {
                let item = SwiftPMExecutableTarget(name: name, packageDir: pkgDir)
                if seenIds.insert(item.id).inserted {
                    targets.append(item)
                }
            }
        }
        return targets
    }

    // MARK: - Symlink-Safe Bounded File Helpers

    private static func canonicalRealPath(_ path: String) -> String {
        if let ptr = path.withCString({ Darwin.realpath($0, nil) }) {
            defer { free(ptr) }
            return String(cString: ptr)
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    private static func isContainedNonSymlinkDirectory(_ path: String, rootReal: String, rootPrefix: String) -> Bool {
        var lst = stat()
        guard lstat(path, &lst) == 0 else { return false }
        // Reject symlinks directly on `apps` or `apps/<child>`
        guard (lst.st_mode & S_IFMT) == S_IFDIR else { return false }
        let resolved = canonicalRealPath(path)
        return resolved == rootReal || resolved.hasPrefix(rootPrefix)
    }

    private static func readBoundedManifest(atPath path: String, rootReal: String, rootPrefix: String) -> String? {
        // Use O_NONBLOCK | O_NOFOLLOW before fstat so a malicious FIFO named Package.swift can NEVER hang the UI!
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              st.st_size <= maxManifestBytes else {
            return nil
        }

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &pathBuf) != -1 else { return nil }
        let openedPath = String(cString: pathBuf)
        guard openedPath == rootReal || openedPath.hasPrefix(rootPrefix) else { return nil }

        var data = Data(count: Int(st.st_size))
        let ok: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < rawBuf.count {
                let n = Darwin.read(fd, base.advanced(by: total), rawBuf.count - total)
                if n > 0 { total += n }
                else if n == 0 { break }
                else if errno == EINTR { continue }
                else { return false }
            }
            return total == rawBuf.count
        }
        guard ok else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
