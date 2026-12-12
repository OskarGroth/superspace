import Darwin
import Foundation
@preconcurrency import MLX
import MLXAudioCore
import MLXAudioTTS
import NaturalLanguage

// MARK: - Resident Native Swift MLX TTS Daemon (0700 Unix Domain Socket)
//
// Runs on the Superspace Mac Studio host (zero Python, zero open TCP ports):
// - Keeps Kyutai Pocket-TTS (`mlx-community/pocket-tts`) warm in memory with our synthetic
//   Jarvis reference clip (~80-150ms streaming TTFA).
// - Lazy-loads OmniVoice (`mlx-community/OmniVoice-bf16`) on first Swedish reply using the
//   exact same Jarvis reference clip.
// - Streams 24kHz mono signed 16-bit LE PCM chunks over HTTP/1.1 chunked transfer encoding
//   and immediately cancels GPU synthesis if the client disconnects (barge-in).

private let jarvisReferenceTranscript =
    "Good evening. All background checks are green, the Mac Studio host is synced, " +
    "and your workspace is ready whenever you'd like to begin."

private let pocketRepo = "mlx-community/pocket-tts"
private let omniVoiceRepo = "mlx-community/OmniVoice-bf16"
private let outputSampleRate = 24_000

struct SynthRequest: Decodable, Sendable {
    let text: String
    let voice: String?
    let language: String?
}

struct HealthStatus: Encodable, Sendable {
    let ok: Bool
    let status: String
    let sampleRate: Int
    let pocketLoaded: Bool
    let omniVoiceLoaded: Bool
    let hasJarvisRef: Bool
    let lastError: String?
}

actor TTSEngine {
    private let voicesDir: URL
    private let hfToken: String?
    private var pocketModel: SpeechGenerationModel?
    private var omniModel: SpeechGenerationModel?
    private var customRefsPocket: [String: (audio: MaterializedArray, text: String)] = [:]
    private var customRefsOmni: [String: (audio: MaterializedArray, text: String)] = [:]
    private var isWarming: Bool = true
    private var lastError: String?
    private var activeTask: Task<Void, Never>?

    init(voicesDir: URL) {
        self.voicesDir = voicesDir
        self.hfToken = ProcessInfo.processInfo.environment["HF_TOKEN"]
    }

    private func loadCustomRefs(sampleRate: Int) -> [String: (audio: MaterializedArray, text: String)] {
        var result: [String: (audio: MaterializedArray, text: String)] = [:]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: voicesDir, includingPropertiesForKeys: nil) else {
            return result
        }
        for url in entries where url.lastPathComponent.hasSuffix("-ref.wav") {
            let name = String(url.lastPathComponent.dropLast("-ref.wav".count)).lowercased()
            guard !name.isEmpty else { continue }
            guard let (_, arr) = try? loadAudioArray(from: url, sampleRate: sampleRate) else { continue }
            let txtURL = voicesDir.appendingPathComponent("\(name)-ref.txt")
            let sidecar = (try? String(contentsOf: txtURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let transcript: String
            if let sidecar, !sidecar.isEmpty {
                transcript = sidecar
            } else if name == "jarvis" {
                transcript = jarvisReferenceTranscript
            } else {
                transcript = ""
            }
            result[name] = (audio: arr, text: transcript)
            fputs("[tts-helper] Loaded custom voice '\(name)' (\(url.path))\n", stderr)
        }
        return result
    }

    func warmUp() async {
        Memory.cacheLimit = 512 * 1024 * 1024
        do {
            fputs("[tts-helper] Loading \(pocketRepo)...\n", stderr)
            let model = try await TTS.loadModel(modelRepo: pocketRepo, hfToken: hfToken)
            self.pocketModel = model
            self.customRefsPocket = loadCustomRefs(sampleRate: model.sampleRate)
            let warmRef = customRefsPocket["ari"] ?? customRefsPocket["jarvis"]
            // Tiny warmup pass compiles Metal shaders once so first real reply is sub-150ms
            let warmupStream = model.generateStream(
                text: "Ready.",
                voice: warmRef == nil ? "alba" : nil,
                refAudio: warmRef?.audio,
                refText: (warmRef?.text.isEmpty == false) ? warmRef?.text : nil,
                language: nil,
                generationParameters: model.defaultGenerationParameters,
                streamingInterval: 0.32
            )
            for try await _ in warmupStream {}
            self.isWarming = false
            self.lastError = nil
            fputs("[tts-helper] Ready (Pocket-TTS warm, sampleRate=\(model.sampleRate), customVoices=\(customRefsPocket.keys.sorted()))\n", stderr)
        } catch {
            self.isWarming = false
            self.lastError = String(describing: error)
            fputs("[tts-helper] Warmup error: \(error)\n", stderr)
        }
    }

    func health() -> HealthStatus {
        let ready = pocketModel != nil
        return HealthStatus(
            ok: ready || isWarming,
            status: ready ? "ready" : (isWarming ? "warming" : "error"),
            sampleRate: pocketModel?.sampleRate ?? outputSampleRate,
            pocketLoaded: pocketModel != nil,
            omniVoiceLoaded: omniModel != nil,
            hasJarvisRef: customRefsPocket["jarvis"] != nil || customRefsPocket["ari"] != nil,
            lastError: lastError
        )
    }

    private func ensurePocket() async throws -> SpeechGenerationModel {
        if let pocketModel { return pocketModel }
        let model = try await TTS.loadModel(modelRepo: pocketRepo, hfToken: hfToken)
        self.pocketModel = model
        if customRefsPocket.isEmpty {
            self.customRefsPocket = loadCustomRefs(sampleRate: model.sampleRate)
        }
        return model
    }

    private func ensureOmniVoice() async throws -> SpeechGenerationModel {
        if let omniModel { return omniModel }
        fputs("[tts-helper] Lazy-loading \(omniVoiceRepo) for Swedish...\n", stderr)
        let model = try await TTS.loadModel(modelRepo: omniVoiceRepo, hfToken: hfToken)
        self.omniModel = model
        if customRefsOmni.isEmpty {
            self.customRefsOmni = loadCustomRefs(sampleRate: model.sampleRate)
        }
        fputs("[tts-helper] OmniVoice ready (sampleRate=\(model.sampleRate))\n", stderr)
        return model
    }

    func synthesize(
        request: SynthRequest,
        writePCMChunk: @escaping @Sendable ([Int16]) -> Bool
    ) async throws -> (engine: String, sampleRate: Int) {
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ("pocket-tts", outputSampleRate)
        }

        let detectedLang = Self.resolveLanguage(requested: request.language, text: trimmed)
        let voiceChoice = (request.voice ?? "jarvis").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let model: SpeechGenerationModel
        let engineName: String
        let voiceArg: String?
        let refAudio: MaterializedArray?
        let refText: String?
        let langArg: String?

        if detectedLang == "sv" {
            model = try await ensureOmniVoice()
            engineName = "omnivoice-sv"
            voiceArg = nil
            let chosenRef = customRefsOmni[voiceChoice] ?? customRefsOmni["ari"] ?? customRefsOmni["jarvis"]
            refAudio = chosenRef?.audio
            refText = (chosenRef?.text.isEmpty == false) ? chosenRef?.text : nil
            langArg = "sv"
        } else {
            model = try await ensurePocket()
            engineName = "pocket-tts"
            langArg = nil
            if voiceChoice == "alba" || voiceChoice == "marius" || voiceChoice == "javert" || voiceChoice == "jean" {
                voiceArg = voiceChoice
                refAudio = nil
                refText = nil
            } else if let chosenRef = customRefsPocket[voiceChoice] ?? customRefsPocket["jarvis"] {
                voiceArg = nil
                refAudio = chosenRef.audio
                refText = chosenRef.text.isEmpty ? nil : chosenRef.text
            } else {
                voiceArg = "marius"
                refAudio = nil
                refText = nil
            }
        }

        let stream = model.generateStream(
            text: trimmed,
            voice: voiceArg,
            refAudio: refAudio,
            refText: refText,
            language: langArg,
            generationParameters: model.defaultGenerationParameters,
            streamingInterval: 0.16
        )

        for try await event in stream {
            if Task.isCancelled { break }
            if case .audio(let chunk) = event {
                let pcm = Self.convertToPCM16(chunk)
                guard !pcm.isEmpty else { continue }
                if !writePCMChunk(pcm) {
                    // Client disconnected (barge-in) — immediately stop GPU generation
                    break
                }
            }
        }

        return (engineName, model.sampleRate)
    }

    private static func convertToPCM16(_ array: MLXArray) -> [Int16] {
        let flat = array.reshaped([-1]).asType(.float32)
        eval(flat)
        let floats = flat.asArray(Float.self)
        guard !floats.isEmpty else { return [] }
        var out = [Int16](repeating: 0, count: floats.count)
        for i in 0..<floats.count {
            let clamped = max(-1.0 as Float, min(1.0 as Float, floats[i]))
            out[i] = Int16(clamped * 32767.0)
        }
        return out
    }

    private static func resolveLanguage(requested: String?, text: String) -> String {
        if let req = requested?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !req.isEmpty, req != "auto" {
            if req.hasPrefix("sv") || req == "swedish" { return "sv" }
            if req.hasPrefix("en") || req == "english" { return "en" }
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if recognizer.dominantLanguage == .swedish {
            return "sv"
        }
        // Lightweight Swedish diacritic fallback for short phrases where NLLanguageRecognizer is uncertain
        let lower = text.lowercased()
        let swedishChars = lower.filter { $0 == "å" || $0 == "ä" || $0 == "ö" }.count
        if swedishChars >= 2 {
            return "sv"
        }
        return "en"
    }
}

// MARK: - Minimal POSIX Unix Domain Socket HTTP/1.1 Server (0700 owner-only)

private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return true }
        var sent = 0
        let total = rawBuf.count
        while sent < total {
            let n = Darwin.write(fd, base.advanced(by: sent), total - sent)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }
}

private func writeChunkedData(_ fd: Int32, _ payload: Data) -> Bool {
    guard !payload.isEmpty else { return true }
    let header = Data(String(format: "%x\r\n", payload.count).utf8)
    let crlf = Data("\r\n".utf8)
    return writeAll(fd, header) && writeAll(fd, payload) && writeAll(fd, crlf)
}

private func writeChunkedEnd(_ fd: Int32) {
    _ = writeAll(fd, Data("0\r\n\r\n".utf8))
}

private func sendJSONResponse(_ fd: Int32, status: String, body: Data) {
    let headers = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    _ = writeAll(fd, Data(headers.utf8))
    _ = writeAll(fd, body)
}

private func readHTTPRequest(_ fd: Int32) -> (method: String, path: String, body: Data)? {
    var buffer = Data()
    var tmp = [UInt8](repeating: 0, count: 8192)
    var headerEndIndex: Int? = nil
    var contentLength = 0
    let maxBytes = 256 * 1024

    while buffer.count < maxBytes {
        let n = Darwin.read(fd, &tmp, tmp.count)
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }
            break
        }
        buffer.append(tmp, count: n)
        if headerEndIndex == nil, let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
            headerEndIndex = range.upperBound
            let headerStr = String(data: buffer.subdata(in: 0..<range.lowerBound), encoding: .utf8) ?? ""
            for line in headerStr.split(separator: "\r\n") {
                if line.lowercased().hasPrefix("content-length:") {
                    let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                    contentLength = Int(val) ?? 0
                }
            }
        }
        if let endIdx = headerEndIndex, buffer.count - endIdx >= contentLength {
            break
        }
    }

    guard let endIdx = headerEndIndex else { return nil }
    let headerStr = String(data: buffer.subdata(in: 0..<endIdx), encoding: .utf8) ?? ""
    guard let firstLine = headerStr.split(separator: "\r\n").first else { return nil }
    let parts = firstLine.split(separator: " ")
    guard parts.count >= 2 else { return nil }
    let method = String(parts[0])
    let path = String(parts[1])
    let bodyEnd = min(buffer.count, endIdx + contentLength)
    let body = buffer.subdata(in: endIdx..<bodyEnd)
    return (method, path, body)
}

private func handleConnection(fd: Int32, engine: TTSEngine) async {
    defer { Darwin.close(fd) }
    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    guard let req = readHTTPRequest(fd) else { return }

    if req.method == "GET" && (req.path == "/health" || req.path.hasPrefix("/health?")) {
        let h = await engine.health()
        let encoded = (try? JSONEncoder().encode(h)) ?? Data("{}".utf8)
        sendJSONResponse(fd, status: "200 OK", body: encoded)
        return
    }

    if req.method == "POST" && (req.path == "/synthesize" || req.path.hasPrefix("/synthesize?")) {
        guard let payload = try? JSONDecoder().decode(SynthRequest.self, from: req.body) else {
            sendJSONResponse(fd, status: "400 Bad Request", body: Data("{\"error\":\"Invalid JSON body\"}".utf8))
            return
        }

        // Write streaming HTTP/1.1 headers immediately before synthesis emits first PCM chunk
        let headersSent = AtomicFlag()
        let sampleRateBox = AtomicInt(outputSampleRate)

        do {
            _ = try await engine.synthesize(request: payload) { pcmSamples in
                if !headersSent.setIfFalse() {
                    let sr = sampleRateBox.get()
                    let hdr = "HTTP/1.1 200 OK\r\n" +
                        "Content-Type: audio/pcm; rate=\(sr); channels=1; encoding=s16le\r\n" +
                        "X-Sample-Rate: \(sr)\r\n" +
                        "Transfer-Encoding: chunked\r\n" +
                        "Connection: close\r\n\r\n"
                    if !writeAll(fd, Data(hdr.utf8)) {
                        return false
                    }
                }
                let byteCount = pcmSamples.count * MemoryLayout<Int16>.size
                let data = pcmSamples.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: byteCount) }
                return writeChunkedData(fd, data)
            }
            if !headersSent.setIfFalse() {
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: audio/pcm; rate=24000; channels=1; encoding=s16le\r\nX-Sample-Rate: 24000\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                _ = writeAll(fd, Data(hdr.utf8))
            }
            writeChunkedEnd(fd)
        } catch {
            if !headersSent.isSet {
                let errMsg = String(describing: error).replacingOccurrences(of: "\"", with: "'")
                sendJSONResponse(fd, status: "500 Internal Server Error", body: Data("{\"error\":\"\(errMsg)\"}".utf8))
            } else {
                writeChunkedEnd(fd)
            }
        }
        return
    }

    sendJSONResponse(fd, status: "404 Not Found", body: Data("{\"error\":\"Not found\"}".utf8))
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    /// Returns `true` if already set, `false` if this call flipped it from false -> true.
    func setIfFalse() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value { return true }
        value = true
        return false
    }
}

final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ v: Int) { self.value = v }
    func get() -> Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

@main
struct SuperspaceTTSHelperMain {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)

        let args = CommandLine.arguments
        let defaultSocket = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/Superspace/tts-helper.sock")
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        var socketPath = defaultSocket
        var voicesDir = exeDir.appendingPathComponent("Voices")

        var idx = 1
        while idx < args.count {
            if args[idx] == "--socket", idx + 1 < args.count {
                socketPath = args[idx + 1]
                idx += 2
            } else if args[idx] == "--voices-dir", idx + 1 < args.count {
                voicesDir = URL(fileURLWithPath: args[idx + 1])
                idx += 2
            } else {
                idx += 1
            }
        }

        // Ensure parent directory exists
        let parentDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        unlink(socketPath)

        let serverFd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverFd >= 0 else {
            fputs("[tts-helper] socket() failed: \(errno)\n", stderr)
            exit(1)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            fputs("[tts-helper] Socket path too long: \(socketPath)\n", stderr)
            exit(1)
        }
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            for i in 0..<pathBytes.count {
                ptr[i] = CChar(bitPattern: pathBytes[i])
            }
            ptr[pathBytes.count] = 0
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(serverFd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            fputs("[tts-helper] bind(\(socketPath)) failed: \(errno)\n", stderr)
            exit(1)
        }
        // Strictly owner-only 0700 Unix socket
        chmod(socketPath, 0o700)

        guard Darwin.listen(serverFd, 16) == 0 else {
            fputs("[tts-helper] listen() failed: \(errno)\n", stderr)
            exit(1)
        }

        fputs("[tts-helper] Listening on unix://\(socketPath)\n", stderr)
        let engine = TTSEngine(voicesDir: voicesDir)
        Task { await engine.warmUp() }

        // Clean unlink on SIGTERM/SIGINT
        let sigTermSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGTERM, SIG_IGN)
        sigTermSrc.setEventHandler {
            unlink(socketPath)
            exit(0)
        }
        sigTermSrc.resume()

        let sigIntSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        signal(SIGINT, SIG_IGN)
        sigIntSrc.setEventHandler {
            unlink(socketPath)
            exit(0)
        }
        sigIntSrc.resume()

        // Blocking accept loop on dedicated background thread so Swift async tasks run smoothly
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let clientFd = Darwin.accept(serverFd, nil, nil)
                if clientFd < 0 {
                    if errno == EINTR { continue }
                    break
                }
                Task {
                    await handleConnection(fd: clientFd, engine: engine)
                }
            }
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3600))
        }
    }
}
