import Foundation
import Darwin
import CryptoKit
import Metal

/// Active presentation mode inside the `.swiftui` Metal companion slot.
public enum SwiftUIPreviewMode: String, CaseIterable, Equatable, Sendable {
    case artifact
    case projectPreview
    case simulator
    case macApp
}

/// Detected platform hint for a discovered SwiftUI `#Preview` / `PreviewProvider` file.
public enum SwiftUIPlatformTarget: String, CaseIterable, Equatable, Sendable {
    case macos
    case ios

    public var label: String {
        switch self {
        case .macos: return "macOS"
        case .ios: return "iOS"
        }
    }
}

/// Build & runtime lifecycle phase for the native SwiftUI Preview slot.
public enum SwiftUIBuildPhase: String, Equatable, Sendable {
    case idle
    case awaitingApproval
    case compiling
    case running
    case error
}

/// Structured compiler diagnostic mapped back to the user's SwiftUI source lines.
public struct SwiftUICompileDiagnostic: Equatable, Hashable, Sendable {
    public let line: Int
    public let column: Int
    public let severity: String // "error" | "warning" | "note"
    public let message: String

    public init(line: Int, column: Int, severity: String, message: String) {
        self.line = line
        self.column = column
        self.severity = severity
        self.message = message
    }
}

/// One discovered `#Preview` or `PreviewProvider` inside a session's Swift/Xcode repository.
public struct SwiftUIProjectPreviewItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let filePath: String
    public let relativePath: String
    public let line: Int
    public let previewIndex: Int
    public let kind: String // "macro" | "provider"
    public let declarationName: String?
    public let packageRoot: String?
    public let moduleName: String?
    public let xcodeProject: String?
    public let xcodeWorkspace: String?
    public let xcodeScheme: String?
    public let xcodeTarget: String?
    public let platformHint: SwiftUIPlatformTarget

    public var isXcodeBuildTarget: Bool {
        (xcodeWorkspace != nil && !(xcodeWorkspace?.isEmpty ?? true)) ||
        (xcodeProject != nil && !(xcodeProject?.isEmpty ?? true))
    }

    public var requiresProjectBuildConfirmation: Bool {
        if isXcodeBuildTarget { return true }
        return (packageRoot != nil && !(packageRoot?.isEmpty ?? true)) &&
            (moduleName != nil && !(moduleName?.isEmpty ?? true))
    }

    public var buildTargetLabel: String? {
        if let scheme = xcodeScheme, !scheme.isEmpty { return scheme }
        if let mod = moduleName, !mod.isEmpty { return mod }
        if let target = xcodeTarget, !target.isEmpty { return target }
        if let proj = xcodeProject, !proj.isEmpty {
            return URL(fileURLWithPath: proj).deletingPathExtension().lastPathComponent
        }
        if let ws = xcodeWorkspace, !ws.isEmpty {
            return URL(fileURLWithPath: ws).deletingPathExtension().lastPathComponent
        }
        return nil
    }

    public init(
        id: String,
        title: String,
        filePath: String,
        relativePath: String,
        line: Int,
        previewIndex: Int,
        kind: String,
        declarationName: String? = nil,
        packageRoot: String? = nil,
        moduleName: String? = nil,
        xcodeProject: String? = nil,
        xcodeWorkspace: String? = nil,
        xcodeScheme: String? = nil,
        xcodeTarget: String? = nil,
        platformHint: SwiftUIPlatformTarget = .macos
    ) {
        self.id = id
        self.title = title
        self.filePath = filePath
        self.relativePath = relativePath
        self.line = line
        self.previewIndex = previewIndex
        self.kind = kind
        self.declarationName = declarationName
        self.packageRoot = packageRoot
        self.moduleName = moduleName
        self.xcodeProject = xcodeProject
        self.xcodeWorkspace = xcodeWorkspace
        self.xcodeScheme = xcodeScheme
        self.xcodeTarget = xcodeTarget
        self.platformHint = platformHint
    }
}

/// One available Apple iOS/iPadOS Simulator reported by `xcrun simctl`.
public struct SimulatorDeviceInfo: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { udid }
    public let udid: String
    public let name: String
    public let state: String // "Booted" | "Shutdown"
    public let osVersion: String
    public let deviceFamily: String // "iphone" | "ipad" | "other"

    public var isBooted: Bool { state == "Booted" }

    public init(udid: String, name: String, state: String, osVersion: String, deviceFamily: String) {
        self.udid = udid
        self.name = name
        self.state = state
        self.osVersion = osVersion
        self.deviceFamily = deviceFamily
    }
}

/// Platform-agnostic interface supplying live SwiftUI Preview & Embedded iOS Simulator GPU textures
/// (`IOSurface` -> `MTLTexture` or `ScreenCaptureKit` Simulator stream) to `SuperspaceCore.MetalRenderer`.
/// Keeps `SuperspaceCore` completely free of AppKit and SwiftUI dependencies.
public protocol SwiftUIPreviewTextureProvider: AnyObject {
    var latestTexture: MTLTexture? { get }
    var buildPhase: SwiftUIBuildPhase { get }
    /// Canonical identity of the currently displayed/compiling preview or simulator run
    /// (e.g. `"artifact:<id>:<rev>:<digest>"`, `"preview:<id>"`, `"sim:<udid>"`).
    /// Views only display `latestTexture` and `diagnostics` when this matches the active selection.
    var activeRunKey: String? { get }
    /// Canonical identity of `latestTexture` specifically (prevents displaying run A's texture while run B compiles).
    var textureRunKey: String? { get }
    var statusNote: String { get }
    var diagnostics: [SwiftUICompileDiagnostic] { get }
    var frameCount: UInt64 { get }
    var compileDurationMs: Int { get }
    var isSimulatorStreaming: Bool { get }
    /// Acquires the current texture (only when `textureRunKey == expectedRunKey`) together with a
    /// completion callback that retains the backing `IOSurface`/`CVMetalTexture` until Metal's
    /// `MTLCommandBuffer.addCompletedHandler` fires and only then acknowledges helper surface reuse.
    func acquireFrameForGPU(expectedRunKey: String) -> (texture: MTLTexture, onGPUComplete: @Sendable () -> Void)?
}

/// Pure, deterministic SwiftUI source wrapper generator, `#Preview` extractor, diagnostic parser,
/// and deny-by-default macOS Seatbelt sandbox profile builder. 100% unit-testable in `SuperspaceCoreTests`.
public enum SwiftUISourceExtractor {

    public struct WrappedSource: Equatable, Sendable {
        public let source: String
        public let userCodeLineOffset: Int
        public let detectedPlatform: SwiftUIPlatformTarget
    }

    public enum ExtractionError: Error, Equatable, Sendable {
        case previewDeclarationNotFound(String)
        case invalidSwiftIdentifier(String)

        public var message: String {
            switch self {
            case .previewDeclarationNotFound(let desc): return desc
            case .invalidSwiftIdentifier(let name): return "Invalid Swift identifier: \(name)"
            }
        }
    }

    /// Canonical SHA-256 hex digest of Swift source content used to bind approval actions to exact reviewed code.
    public static func contentDigest(_ source: String) -> String {
        let hash = SHA256.hash(data: Data(source.utf8))
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Canonical run key binding an artifact preview run to its exact id, revision, and reviewed source digest.
    public static func artifactRunKey(artifactId: String, revision: Int, contentDigest: String) -> String {
        "artifact:\(artifactId):\(revision):\(contentDigest)"
    }

    public static func projectPreviewRunKey(workspaceKey: String, previewId: String) -> String {
        "preview:\(workspaceKey):\(previewId)"
    }

    public static func simulatorRunKey(udid: String) -> String {
        "sim:\(udid)"
    }

    public static func macAppRunKey(packageDir: String, targetName: String) -> String {
        "macapp:\(packageDir)|\(targetName)"
    }

    /// Validates a Swift identifier (module or struct name) before interpolating into generated Swift source.
    public static func isValidSwiftIdentifier(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128 else { return false }
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first,
              (first == "_" || CharacterSet.letters.contains(first)) else { return false }
        return scalars.allSatisfy { $0 == "_" || CharacterSet.alphanumerics.contains($0) }
    }

    /// Replaces `//...`, nested `/* ... */`, and `"""..."""` with spaces while preserving line breaks.
    public static func maskCommentsAndMultilineStrings(_ source: String) -> String {
        let chars = Array(source)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)
        var i = 0
        var blockDepth = 0
        var inLineComment = false
        var inSingleString = false
        var inMultiString = false

        while i < n {
            let ch = chars[i]
            let next: Character? = (i + 1 < n) ? chars[i + 1] : nil
            let next2: Character? = (i + 2 < n) ? chars[i + 2] : nil

            if inLineComment {
                if ch == "\n" {
                    inLineComment = false
                    out.append("\n")
                } else {
                    out.append(" ")
                }
                i += 1
                continue
            }

            if blockDepth > 0 {
                if ch == "/" && next == "*" {
                    blockDepth += 1
                    out.append(" "); out.append(" ")
                    i += 2
                } else if ch == "*" && next == "/" {
                    blockDepth -= 1
                    out.append(" "); out.append(" ")
                    i += 2
                } else {
                    out.append(ch == "\n" ? "\n" : " ")
                    i += 1
                }
                continue
            }

            if inMultiString {
                if ch == "\\" && next != nil {
                    out.append(" "); out.append(next == "\n" ? "\n" : " ")
                    i += 2
                } else if ch == "\"" && next == "\"" && next2 == "\"" {
                    inMultiString = false
                    out.append(" "); out.append(" "); out.append(" ")
                    i += 3
                } else {
                    out.append(ch == "\n" ? "\n" : " ")
                    i += 1
                }
                continue
            }

            if inSingleString {
                out.append(ch)
                if ch == "\\" && next != nil {
                    out.append(next!)
                    i += 2
                } else {
                    if ch == "\"" || ch == "\n" { inSingleString = false }
                    i += 1
                }
                continue
            }

            if ch == "/" && next == "/" {
                inLineComment = true
                out.append(" "); out.append(" ")
                i += 2
                continue
            }
            if ch == "/" && next == "*" {
                blockDepth = 1
                out.append(" "); out.append(" ")
                i += 2
                continue
            }
            if ch == "\"" && next == "\"" && next2 == "\"" {
                inMultiString = true
                out.append(" "); out.append(" "); out.append(" ")
                i += 3
                continue
            }
            if ch == "\"" {
                inSingleString = true
                out.append(ch)
                i += 1
                continue
            }

            out.append(ch)
            i += 1
        }
        return String(out)
    }

    /// Infers whether a SwiftUI snippet targets iOS (UIKit/iOS-only modifiers) or macOS.
    public static func inferPlatform(from source: String) -> SwiftUIPlatformTarget {
        let masked = maskCommentsAndMultilineStrings(source)
        if masked.range(of: #"\bimport\s+UIKit\b"#, options: .regularExpression) != nil
            || masked.range(of: #"\b(UIColor|UIApplication|UIScreen|navigationBarTitleDisplayMode|\.navigationBarTrailing)\b"#, options: .regularExpression) != nil {
            return .ios
        }
        return .macos
    }

    /// Extracts the body of the N-th non-comment `#Preview` macro block using a brace-balanced lexical scan
    /// that respects string literals and `//` / nested `/* */` comments.
    public static func extractMacroPreviewBody(from source: String, previewIndex: Int = 0) -> (body: String, strippedSource: String)? {
        let chars = Array(source)
        let n = chars.count
        var i = 0
        var macroCount = 0

        func skipStringOrComment(at idx: Int) -> Int? {
            if idx + 1 < n && chars[idx] == "/" && chars[idx + 1] == "/" {
                var j = idx + 2
                while j < n && chars[j] != "\n" { j += 1 }
                return j
            }
            if idx + 1 < n && chars[idx] == "/" && chars[idx + 1] == "*" {
                var j = idx + 2
                var depth = 1
                while j + 1 < n && depth > 0 {
                    if chars[j] == "/" && chars[j + 1] == "*" { depth += 1; j += 2 }
                    else if chars[j] == "*" && chars[j + 1] == "/" { depth -= 1; j += 2 }
                    else { j += 1 }
                }
                return j
            }
            if chars[idx] == "\"" {
                if idx + 2 < n && chars[idx + 1] == "\"" && chars[idx + 2] == "\"" {
                    var j = idx + 3
                    while j + 2 < n {
                        if chars[j] == "\\" { j += 2; continue }
                        if chars[j] == "\"" && chars[j + 1] == "\"" && chars[j + 2] == "\"" {
                            return j + 3
                        }
                        j += 1
                    }
                    return n
                }
                var j = idx + 1
                while j < n {
                    if chars[j] == "\\" { j += 2; continue }
                    if chars[j] == "\"" { return j + 1 }
                    if chars[j] == "\n" { return j + 1 }
                    j += 1
                }
                return n
            }
            return nil
        }

        let needle = Array("#Preview")
        var allMacroRanges: [Range<Int>] = []
        var capturedBody: String?

        while i < n {
            if let jumped = skipStringOrComment(at: i) {
                i = jumped
                continue
            }
            if i + needle.count <= n && Array(chars[i..<(i + needle.count)]) == needle {
                let after = i + needle.count
                let boundaryOK = (after >= n) || !(chars[after].isLetter || chars[after].isNumber || chars[after] == "_")
                if boundaryOK {
                    var j = after
                    while j < n {
                        if let jumped = skipStringOrComment(at: j) { j = jumped; continue }
                        if chars[j] == " " || chars[j] == "\t" || chars[j] == "\n" || chars[j] == "\r" { j += 1; continue }
                        break
                    }
                    if j < n && chars[j] == "(" {
                        var pDepth = 1
                        j += 1
                        while j < n && pDepth > 0 {
                            if let jumped = skipStringOrComment(at: j) { j = jumped; continue }
                            if chars[j] == "(" { pDepth += 1 }
                            else if chars[j] == ")" { pDepth -= 1 }
                            j += 1
                        }
                    }
                    while j < n {
                        if let jumped = skipStringOrComment(at: j) { j = jumped; continue }
                        if chars[j] == " " || chars[j] == "\t" || chars[j] == "\n" || chars[j] == "\r" { j += 1; continue }
                        break
                    }
                    if j < n && chars[j] == "{" {
                        let bodyStart = j + 1
                        var bDepth = 1
                        j += 1
                        while j < n && bDepth > 0 {
                            if let jumped = skipStringOrComment(at: j) { j = jumped; continue }
                            if chars[j] == "{" { bDepth += 1 }
                            else if chars[j] == "}" { bDepth -= 1 }
                            j += 1
                        }
                        let bodyEnd = max(bodyStart, j - 1)
                        allMacroRanges.append(i..<j)
                        if macroCount == previewIndex {
                            capturedBody = String(chars[bodyStart..<bodyEnd])
                        }
                        macroCount += 1
                        i = j
                        continue
                    }
                }
            }
            i += 1
        }

        guard let body = capturedBody else { return nil }
        var strippedChars = chars
        for range in allMacroRanges {
            for k in range {
                if strippedChars[k] != "\n" {
                    strippedChars[k] = " "
                }
            }
        }
        return (body: body.trimmingCharacters(in: .whitespacesAndNewlines), strippedSource: String(strippedChars))
    }

    /// Finds all non-comment `PreviewProvider` struct names in declaration order.
    public static func previewProviderNames(in source: String) -> [String] {
        let masked = maskCommentsAndMultilineStrings(source)
        guard let re = try? NSRegularExpression(
            pattern: #"(?m)^\s*(?:public\s+|internal\s+|private\s+|fileprivate\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bPreviewProvider\b"#
        ) else { return [] }
        let ns = masked as NSString
        return re.matches(in: masked, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            guard m.numberOfRanges >= 2 else { return nil }
            return ns.substring(with: m.range(at: 1))
        }
    }

    /// Finds the primary non-comment `: View` struct name in source (preferring `ContentView`, `PreviewView`, or `ArtifactView`).
    public static func primaryViewStructName(in source: String) -> String? {
        let masked = maskCommentsAndMultilineStrings(source)
        guard let re = try? NSRegularExpression(
            pattern: #"(?m)^\s*(?:public\s+|internal\s+|private\s+|fileprivate\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*[^{]*\bView\b"#
        ) else { return nil }
        let ns = masked as NSString
        let matches = re.matches(in: masked, range: NSRange(location: 0, length: ns.length))
        var names: [String] = []
        for m in matches where m.numberOfRanges >= 2 {
            let name = ns.substring(with: m.range(at: 1))
            if !name.hasPrefix("_Superspace") {
                names.append(name)
            }
        }
        for preferred in ["ContentView", "PreviewView", "ArtifactView", "RootView"] {
            if names.contains(preferred) { return preferred }
        }
        return names.first
    }

    /// Extracts validated unconditional top-level `import <Module>` statements (handling trailing comments and scoped imports).
    public static func extractTopLevelImports(from source: String, excluding excludeModule: String? = nil) -> [String] {
        var seen: Set<String> = ["import " + "AppKit", "import " + "SwiftUI"]
        var excludedWhole: Set<String> = ["AppKit", "SwiftUI"]
        if let ex = excludeModule, !ex.isEmpty { excludedWhole.insert(ex) }
        guard let re = try? NSRegularExpression(
            pattern: #"^import\s+(?:(typealias|struct|class|enum|protocol|let|var|func)\s+)?([A-Za-z_][A-Za-z0-9_.]*)$"#
        ) else { return [] }
        var out: [String] = []
        var condDepth = 0
        for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let stripped: String
            if let commentRange = rawLine.range(of: "//") {
                stripped = String(rawLine[..<commentRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            } else {
                stripped = rawLine.trimmingCharacters(in: .whitespaces)
            }
            guard !stripped.isEmpty else { continue }
            if stripped.hasPrefix("#if ") || stripped == "#if" { condDepth += 1; continue }
            if stripped.hasPrefix("#endif") { condDepth = max(0, condDepth - 1); continue }
            guard condDepth == 0, stripped.hasPrefix("import ") else { continue }
            let normalized = stripped.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            let ns = normalized as NSString
            guard let m = re.firstMatch(in: normalized, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 3 else { continue }
            let isScoped = m.range(at: 1).location != NSNotFound
            let modPath = ns.substring(with: m.range(at: 2))
            let rootMod = modPath.split(separator: ".").first.map(String.init) ?? modPath
            if !isScoped && excludedWhole.contains(rootMod) { continue }
            guard !seen.contains(normalized) else { continue }
            seen.insert(normalized)
            out.append(normalized)
        }
        return out
    }

    /// Hoists `@Previewable` property declarations (including multiline balanced initializers) out of a `#Preview`
    /// body into struct-level properties so `_SuperspacePreviewRoot: View` compiles cleanly.
    public static func hoistPreviewableDeclarations(from body: String) -> (properties: [String], body: String) {
        var props: [String] = []
        var kept: [String] = []
        guard let re = try? NSRegularExpression(pattern: #"^\s*@Previewable\s+(.+)$"#) else {
            return ([], body)
        }
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let ns = line as NSString
            if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
               m.numberOfRanges >= 2 {
                let firstDecl = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                var declLines = ["    \(firstDecl)"]
                var balance = 0
                func updateBalance(_ s: String) {
                    for ch in s {
                        if ch == "(" || ch == "[" || ch == "{" { balance += 1 }
                        else if ch == ")" || ch == "]" || ch == "}" { balance -= 1 }
                    }
                }
                updateBalance(firstDecl)
                i += 1
                while i < lines.count && balance > 0 {
                    declLines.append(lines[i])
                    updateBalance(lines[i])
                    i += 1
                }
                props.append(declLines.joined(separator: "\n"))
            } else {
                kept.append(line)
                i += 1
            }
        }
        return (props, kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Generates a compilable macOS `.dylib` source exporting `@_cdecl("superspace_make_view")`.
    /// When `declarationKind` (`"macro"` or `"provider"`) is explicitly specified (project `#Preview` selection),
    /// resolves that exact declaration and fails cleanly if it cannot be matched instead of running the wrong preview.
    public static func generateMacOSDylibSource(
        userSource: String,
        previewIndex: Int = 0,
        declarationKind: String? = nil,
        declarationName: String? = nil,
        moduleImport: String? = nil
    ) -> Result<WrappedSource, ExtractionError> {
        let platform = inferPlatform(from: userSource)
        let appKitImport = "import " + "AppKit"
        let swiftUIImport = "import " + "SwiftUI"
        var headerLines = [appKitImport, swiftUIImport]
        if let mod = moduleImport, !mod.isEmpty {
            guard isValidSwiftIdentifier(mod) else {
                return .failure(.invalidSwiftIdentifier(mod))
            }
            headerLines.append(contentsOf: extractTopLevelImports(from: userSource, excluding: mod))
            headerLines.append("@testable import \(mod)")
        }
        let header = headerLines.joined(separator: "\n") + "\n"
        let headerLineCount = headerLines.count

        // Explicit project preview selection (`macro` or `provider`): resolve exact target or fail cleanly!
        if let explicitKind = declarationKind {
            if explicitKind == "macro" {
                guard let macro = extractMacroPreviewBody(from: userSource, previewIndex: previewIndex) else {
                    return .failure(.previewDeclarationNotFound("Could not find #Preview #\(previewIndex + 1) in source."))
                }
                let hoisted = hoistPreviewableDeclarations(from: macro.body)
                let propBlock = hoisted.properties.isEmpty ? "" : (hoisted.properties.joined(separator: "\n") + "\n")
                if moduleImport != nil && !(moduleImport!.isEmpty) {
                    let code = """
                    \(header)
                    private struct _SuperspacePreviewRoot: View {
                    \(propBlock)    var body: some View {
                            \(hoisted.body)
                        }
                    }

                    @_cdecl("superspace_make_view")
                    public func superspace_make_view() -> UnsafeMutableRawPointer {
                        let hosting = NSHostingView(rootView: AnyView(_SuperspacePreviewRoot()))
                        return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
                    }
                    """
                    return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount + 2 + hoisted.properties.count, detectedPlatform: platform))
                } else {
                    let code = """
                    \(header)\(macro.strippedSource)

                    private struct _SuperspacePreviewRoot: View {
                    \(propBlock)    var body: some View {
                            \(hoisted.body)
                        }
                    }

                    @_cdecl("superspace_make_view")
                    public func superspace_make_view() -> UnsafeMutableRawPointer {
                        let hosting = NSHostingView(rootView: AnyView(_SuperspacePreviewRoot()))
                        return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
                    }
                    """
                    return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
                }
            } else if explicitKind == "provider" {
                let providers = previewProviderNames(in: userSource)
                let chosen: String?
                if let explicitName = declarationName, !explicitName.isEmpty {
                    guard isValidSwiftIdentifier(explicitName) else {
                        return .failure(.invalidSwiftIdentifier(explicitName))
                    }
                    chosen = providers.contains(explicitName) ? explicitName : nil
                } else if previewIndex >= 0 && previewIndex < providers.count {
                    chosen = providers[previewIndex]
                } else {
                    chosen = nil
                }
                guard let provider = chosen else {
                    let desc = declarationName ?? "PreviewProvider #\(previewIndex + 1)"
                    return .failure(.previewDeclarationNotFound("Could not resolve PreviewProvider '\(desc)' in source."))
                }
                if moduleImport != nil && !(moduleImport!.isEmpty) {
                    let code = """
                    \(header)
                    @_cdecl("superspace_make_view")
                    public func superspace_make_view() -> UnsafeMutableRawPointer {
                        let hosting = NSHostingView(rootView: AnyView(\(provider).previews))
                        return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
                    }
                    """
                    return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
                } else {
                    let code = """
                    \(header)\(userSource)

                    @_cdecl("superspace_make_view")
                    public func superspace_make_view() -> UnsafeMutableRawPointer {
                        let hosting = NSHostingView(rootView: AnyView(\(provider).previews))
                        return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
                    }
                    """
                    return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
                }
            } else {
                return .failure(.previewDeclarationNotFound("Unsupported preview declaration kind '\(explicitKind)'."))
            }
        }

        // Standalone agent artifact compilation (auto-detect `#Preview`, `PreviewProvider`, `: View`, or inline View body)
        // Strip `@main` if an agent included an App entry point so `-emit-library` compiles cleanly.
        let cleanedSource = userSource.replacingOccurrences(of: #"(?m)^(\s*)@main\b"#, with: "$1", options: .regularExpression)
        if let macro = extractMacroPreviewBody(from: cleanedSource, previewIndex: previewIndex) {
            let hoisted = hoistPreviewableDeclarations(from: macro.body)
            let propBlock = hoisted.properties.isEmpty ? "" : (hoisted.properties.joined(separator: "\n") + "\n")
            let code = """
            \(header)\(macro.strippedSource)

            private struct _SuperspacePreviewRoot: View {
            \(propBlock)    var body: some View {
                    \(hoisted.body)
                }
            }

            @_cdecl("superspace_make_view")
            public func superspace_make_view() -> UnsafeMutableRawPointer {
                let hosting = NSHostingView(rootView: AnyView(_SuperspacePreviewRoot()))
                return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
            }
            """
            return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
        }

        if let provider = previewProviderNames(in: cleanedSource).first {
            let code = """
            \(header)\(cleanedSource)

            @_cdecl("superspace_make_view")
            public func superspace_make_view() -> UnsafeMutableRawPointer {
                let hosting = NSHostingView(rootView: AnyView(\(provider).previews))
                return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
            }
            """
            return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
        }

        if let viewName = primaryViewStructName(in: cleanedSource) {
            let code = """
            \(header)\(cleanedSource)

            @_cdecl("superspace_make_view")
            public func superspace_make_view() -> UnsafeMutableRawPointer {
                let hosting = NSHostingView(rootView: AnyView(\(viewName)()))
                return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
            }
            """
            return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount, detectedPlatform: platform))
        }

        let code = """
        \(header)private struct _SuperspaceInlineView: View {
            var body: some View {
        \(cleanedSource)
            }
        }

        @_cdecl("superspace_make_view")
        public func superspace_make_view() -> UnsafeMutableRawPointer {
            let hosting = NSHostingView(rootView: AnyView(_SuperspaceInlineView()))
            return Unmanaged<AnyObject>.passRetained(hosting).toOpaque()
        }
        """
        return .success(WrappedSource(source: code, userCodeLineOffset: headerLineCount + 2, detectedPlatform: platform))
    }

    /// Strict SBPL string literal escaping (strips control chars/newlines and escapes backslashes/quotes).
    public static func escapeSBPLPath(_ path: String) -> String {
        let cleaned = String(path.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
        return cleaned
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Resolves a filesystem path to the true kernel realpath expected by macOS Seatbelt (`sandbox-exec`).
    /// Unlike `URL.resolvingSymlinksInPath()`, which strips `/private` from `/var`, `/tmp`, and `/etc`
    /// on Apple platforms, `Darwin.realpath` preserves `/private/...` so Seatbelt rules match kernel vnode paths.
    public static func canonicalSeatbeltPath(_ path: String) -> String {
        if !path.isEmpty, let cPtr = path.withCString({ Darwin.realpath($0, nil) }) {
            defer { free(cPtr) }
            return String(cString: cPtr)
        }
        if path == "/var" || path.hasPrefix("/var/") ||
           path == "/tmp" || path.hasPrefix("/tmp/") ||
           path == "/etc" || path.hasPrefix("/etc/") {
            return "/private" + path
        }
        return path
    }

    private static func seatbeltPathVariants(_ path: String) -> [String] {
        guard !path.isEmpty else { return [] }
        let canon = canonicalSeatbeltPath(path)
        return (canon == path) ? [path] : [path, canon]
    }

    /// Builds a strict **deny-by-default** macOS Seatbelt sandbox profile for compiling SwiftUI artifacts
    /// and local SwiftPM targets. Zero network access, zero `$HOME` access, zero Keychain access,
    /// and file writes strictly confined to the canonical per-run `scratchDir` and `/dev/null`.
    public static func buildCompilerSeatbeltProfile(
        scratchDir: String,
        readOnlyExtraDirs: [String] = [],
        developerDir: String? = nil
    ) -> String {
        let sDirs = seatbeltPathVariants(scratchDir)
        let sDirSubpaths = sDirs
            .map { "    (subpath \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        var extraReadList: [String] = []
        for dir in readOnlyExtraDirs where !dir.isEmpty {
            extraReadList.append(contentsOf: seatbeltPathVariants(dir))
        }
        var extraMapList: [String] = []
        if let dev = developerDir, !dev.isEmpty {
            let devVariants = seatbeltPathVariants(dev)
            extraReadList.append(contentsOf: devVariants)
            extraMapList.append(contentsOf: devVariants)
        }
        let extraReads = extraReadList
            .map { "    (subpath \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        let extraMaps = extraMapList
            .map { "    (subpath \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        return """
        (version 1)
        (deny default)
        (import "system.sb")
        (allow process-exec* process-fork)
        (allow process-info* (target same-sandbox))
        (allow signal (target same-sandbox))
        (allow file-read-metadata)
        (allow file-map-executable
            (subpath "/System")
            (subpath "/usr")
            (subpath "/Library/Developer")
            (subpath "/Applications/Xcode.app")
            (subpath "/Library/Apple")
        \(sDirSubpaths)
        \(extraMaps)
        )
        (allow file-read*
            (subpath "/System")
            (subpath "/usr")
            (subpath "/bin")
            (subpath "/sbin")
            (subpath "/Library/Developer")
            (subpath "/Applications/Xcode.app")
            (subpath "/Library/Apple")
            (subpath "/Library/Preferences")
            (subpath "/private/var/db")
            (subpath "/private/var/select")
            (subpath "/private/etc")
            (literal "/dev/null")
            (literal "/dev/urandom")
            (literal "/dev/random")
            (literal "/dev/zero")
        \(sDirSubpaths)
        \(extraReads)
        )
        (allow file-write*
        \(sDirSubpaths)
            (literal "/dev/null")
        )
        """
    }

    /// Builds a strict **deny-by-default** macOS Seatbelt sandbox profile for running the isolated
    /// `superspace-swiftui-host` helper.
    /// - Zero network access
    /// - Zero process spawning (only `hostBinaryPath` may exec)
    /// - Zero `$HOME` reads, zero Keychain / SecurityServer mach lookups, zero unrelated `/tmp` access
    /// - Writes restricted strictly to `<scratchDir>/tmp` and `/dev/null`
    /// - Mach IPC restricted to the exact per-run `machServiceName` plus essential macOS UI/CoreAnimation/Font services.
    public static func buildHostSeatbeltProfile(
        scratchDir: String,
        hostBinaryPath: String,
        machServiceName: String,
        readOnlyExtraDirs: [String] = []
    ) -> String {
        let sDirs = seatbeltPathVariants(scratchDir)
        let sDirSubpaths = sDirs
            .map { "    (subpath \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        let sDirTmpSubpaths = sDirs
            .map { "    (subpath \"\(escapeSBPLPath($0))/tmp\")" }
            .joined(separator: "\n")
        var extraList: [String] = []
        for dir in readOnlyExtraDirs where !dir.isEmpty {
            extraList.append(contentsOf: seatbeltPathVariants(dir))
        }
        let extraSubpaths = extraList
            .map { "    (subpath \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        let bins = seatbeltPathVariants(hostBinaryPath)
        let binLiterals = bins
            .map { "    (literal \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        // Allow literal directory read of the helper binary's parent dir (NOT subpath!) so
        // `CFBundleGetMainBundle()` succeeds and SwiftUI `LocalizedStringKey` literals (`Text("...")`,
        // `Button("...")`, `Toggle("...")`) resolve cleanly without exposing sibling files.
        let binParentDir = URL(fileURLWithPath: hostBinaryPath).deletingLastPathComponent().path
        let binParentLiterals = seatbeltPathVariants(binParentDir)
            .map { "    (literal \"\(escapeSBPLPath($0))\")" }
            .joined(separator: "\n")
        let svc = escapeSBPLPath(machServiceName)
        return """
        (version 1)
        (deny default)
        (import "system.sb")
        (allow process-exec*
        \(binLiterals)
        )
        (allow process-info* (target self))
        (allow signal (target self))
        (allow file-read-metadata)
        (allow file-map-executable
            (subpath "/System")
            (subpath "/usr")
            (subpath "/Library/Frameworks")
            (subpath "/Library/Apple")
        \(sDirSubpaths)
        \(extraSubpaths)
        \(binLiterals)
        )
        (allow file-read*
            (subpath "/System")
            (subpath "/usr")
            (subpath "/Library/Fonts")
            (subpath "/Library/Frameworks")
            (subpath "/Library/Apple")
            (subpath "/Library/Preferences")
            (subpath "/Library/Application Support/Apple")
            (subpath "/private/var/db")
            (literal "/dev/null")
            (literal "/dev/urandom")
            (literal "/dev/zero")
        \(sDirSubpaths)
        \(extraSubpaths)
        \(binLiterals)
        \(binParentLiterals)
        )
        (allow file-write*
        \(sDirTmpSubpaths)
            (literal "/dev/null")
        )
        (allow mach-lookup
            (global-name "\(svc)")
            (global-name "com.apple.windowserver.active")
            (global-name "com.apple.CARenderServer")
            (global-name "com.apple.CoreServices.coreservicesd")
            (global-name "com.apple.fonts")
            (global-name "com.apple.FontObjectsServer")
            (global-name "com.apple.lsd.mapdb")
            (global-name "com.apple.system.opendirectoryd.libinfo")
            (global-name "com.apple.system.logger")
            (global-name "com.apple.cfprefsd.daemon")
            (global-name "com.apple.tccd")
            (global-name "com.apple.tccd.system")
            (global-name "com.apple.coremedia.videocompositor")
            (global-name "com.apple.audio.systemsoundserver")
        )
        (allow iokit-open
            (iokit-user-client-class "IOSurfaceRootUserClient")
            (iokit-user-client-class "AGXDeviceUserClient")
            (iokit-user-client-class "IOAccelContext")
            (iokit-user-client-class "IOAccelDevice")
            (iokit-user-client-class "IOAccelSharedUserClient")
        )
        (allow ipc-posix-shm-read-data)
        """
    }
}

/// Parses `swiftc` compiler stderr output into clean structured diagnostics mapped back to user lines.
public enum SwiftUICompilerDiagnosticParser {
    public static func parse(_ stderr: String, lineOffset: Int = 0) -> [SwiftUICompileDiagnostic] {
        guard let re = try? NSRegularExpression(
            pattern: #"^.+?:(\d+):(\d+):\s+(error|warning|note):\s+(.+)$"#
        ) else { return [] }
        var out: [SwiftUICompileDiagnostic] = []
        for rawLine in stderr.split(separator: "\n", omittingEmptySubsequences: true) {
            let lineStr = String(rawLine)
            let ns = lineStr as NSString
            guard let m = re.firstMatch(in: lineStr, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges >= 5 else { continue }
            let rawNum = Int(ns.substring(with: m.range(at: 1))) ?? 1
            let col = Int(ns.substring(with: m.range(at: 2))) ?? 1
            let sev = ns.substring(with: m.range(at: 3))
            let msg = ns.substring(with: m.range(at: 4)).trimmingCharacters(in: .whitespacesAndNewlines)
            if sev == "note" && out.count >= 6 { continue }
            out.append(SwiftUICompileDiagnostic(
                line: max(1, rawNum - lineOffset),
                column: max(1, col),
                severity: sev,
                message: msg
            ))
            if out.count >= 16 { break }
        }
        return out
    }
}
