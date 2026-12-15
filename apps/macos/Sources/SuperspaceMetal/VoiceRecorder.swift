import Foundation
import AVFoundation
import CryptoKit
import SuperspaceCore

/// Errors produced by `NativeVoiceRecorder` during audio capture or local Whisper upload.
enum VoiceRecorderError: LocalizedError, Sendable {
    case invalidHostURL(String)
    case microphoneDenied
    case audioEngineUnavailable(String)
    case emptyRecording
    case uploadFailed(statusCode: Int, message: String)
    case invalidResponse
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidHostURL(let msg):
            return msg
        case .microphoneDenied:
            return "Allow Microphone in System Settings"
        case .audioEngineUnavailable(let msg):
            return msg
        case .emptyRecording:
            return "No audio captured"
        case .uploadFailed(_, let message):
            return message
        case .invalidResponse:
            return "Invalid response from transcription host"
        case .cancelled:
            return "Recording cancelled"
        }
    }
}

/// Strictly rejects cross-origin HTTP redirects so `x-superspace-key` and voice audio
/// can never leak off the verified localhost / Tailscale origin.
private final class VoiceRecorderRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowedOrigin: String

    init(allowedOrigin: String) {
        self.allowedOrigin = allowedOrigin
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              let nextOrigin = NativeVoiceRecorder.normalizedOrigin(for: nextURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(nextOrigin == allowedOrigin ? request : nil)
    }
}

private struct TranscribeAPIResponse: Decodable {
    let text: String?
    let error: String?
}

/// Strictly local-first macOS voice-to-text recorder (`AVAudioEngine` -> 16 kHz mono 16-bit PCM WAV
/// -> local Metal Whisper via `POST /api/transcribe`).
///
/// Enforces AGENTS.md security & privacy invariants:
/// - Uploads audio ONLY to `http://localhost:*`, `http://127.0.0.1:*`, `http://[::1]:*`,
///   or `https://*.ts.net` (with a real leading hostname label).
/// - Blocks any cross-origin HTTP redirect via `VoiceRecorderRedirectDelegate`.
/// - Uses an ephemeral, cookie-free `URLSession` invalidated after every request and in `deinit`.
/// - Strictly caps in-memory PCM capture at 10 MiB (safely below host `MAX_AUDIO_BYTES = 15 MiB`).
/// - Handles missing/denied microphone permissions gracefully without crashing.
final class NativeVoiceRecorder: @unchecked Sendable {
    private static let targetSampleRate: Double = 16_000
    private static let targetChannels: AVAudioChannelCount = 1
    private static let targetBitsPerSample: UInt16 = 16
    private static let wavHeaderBytes: Int = 44
    /// 10 MiB total WAV cap (~5 min 27 sec at 16 kHz mono 16-bit PCM), safely under host's 15 MiB limit.
    private static let maxWAVBytes: Int = 10 * 1024 * 1024
    private static let maxPCMBytes: Int = (maxWAVBytes - wavHeaderBytes) & ~1
    /// Minimum interval between main-queue RMS meter callbacks (~60 Hz ceiling).
    private static let minMeterInterval: CFAbsoluteTime = 1.0 / 60.0

    private let lock = NSLock()
    private let audioQueue = DispatchQueue(label: "dev.superspace.metal.voice.audio", qos: .userInitiated)

    // State protected by `lock`
    private var _isRecording: Bool = false
    private var _isPendingPermission: Bool = false
    private var _isTranscribing: Bool = false
    private var _generation: UInt64 = 0
    private var _pcmBuffer = Data()
    private var _hitCap: Bool = false
    private var _smoothedLevel: Float = 0
    private var _lastMeterTime: CFAbsoluteTime = 0
    private var _didFireCaptureReady: Bool = false
    private var _lastActiveChannel: Int = 0
    private var _onAudioLevel: ((Float) -> Void)?
    private var _onStateChange: ((Bool, String?) -> Void)?
    private var _onCaptureReady: (() -> Void)?
    private var _activeSession: URLSession?
    private var _activeTask: URLSessionDataTask?

    // Owned exclusively by `audioQueue` (and torn down in `deinit`)
    private var _engine: AVAudioEngine?
    private var _tapInstalled: Bool = false

    init() {}

    deinit {
        if let engine = _engine {
            if _tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                _tapInstalled = false
            }
            if engine.isRunning {
                engine.stop()
            }
            _engine = nil
        }
        _activeTask?.cancel()
        _activeTask = nil
        _activeSession?.invalidateAndCancel()
        _activeSession = nil
    }

    // MARK: - Public Thread-Safe State & Callbacks

    /// Whether the microphone is currently recording audio. Thread-safe via `NSLock`.
    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRecording
    }

    /// Invoked on the main queue at ~30–60 Hz with smoothed normalized RMS amplitude in `[0, 1]`.
    var onAudioLevel: ((Float) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onAudioLevel
        }
        set {
            lock.lock()
            _onAudioLevel = newValue
            lock.unlock()
        }
    }

    /// Invoked on the main queue when recording/transcription state changes: `(isRecording, statusNote)`.
    var onStateChange: ((Bool, String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onStateChange
        }
        set {
            lock.lock()
            _onStateChange = newValue
            lock.unlock()
        }
    }

    /// Invoked on the main queue strictly once `AVAudioEngine.start()` succeeds and the first audio tap buffer arrives.
    var onCaptureReady: (() -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onCaptureReady
        }
        set {
            lock.lock()
            _onCaptureReady = newValue
            lock.unlock()
        }
    }

    // MARK: - Public Recording Controls

    /// Toggles voice capture: starts recording when idle, or stops and uploads to `POST /api/transcribe` when recording.
    func toggleRecording(
        baseURL: URL,
        keyProvider: @escaping @Sendable () -> String?,
        hint: String? = nil,
        onTranscribed: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        enum Action {
            case start
            case stop
            case cancelPending
            case ignoreBusy
        }

        let action: Action
        lock.lock()
        if _isRecording {
            action = .stop
        } else if _isPendingPermission {
            action = .cancelPending
        } else if _isTranscribing {
            action = .ignoreBusy
        } else {
            action = .start
        }
        lock.unlock()

        switch action {
        case .stop:
            stopAndTranscribe(
                baseURL: baseURL,
                keyProvider: keyProvider,
                hint: hint,
                completion: onTranscribed
            )
        case .cancelPending:
            cancel()
        case .ignoreBusy:
            return
        case .start:
            startRecording { message in
                if message == VoiceRecorderError.microphoneDenied.localizedDescription {
                    onTranscribed(.failure(VoiceRecorderError.microphoneDenied))
                } else {
                    onTranscribed(.failure(VoiceRecorderError.audioEngineUnavailable(message)))
                }
            }
        }
    }

    /// Requests microphone permission if needed and starts capturing 16 kHz mono 16-bit PCM audio.
    func startRecording(onError: @escaping @Sendable (String) -> Void) {
        lock.lock()
        if _isRecording || _isPendingPermission {
            lock.unlock()
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            _generation &+= 1
            let gen = _generation
            _isRecording = true
            _pcmBuffer.removeAll(keepingCapacity: true)
            _hitCap = false
            _smoothedLevel = 0
            _lastMeterTime = 0
            _didFireCaptureReady = false
            _lastActiveChannel = 0
            lock.unlock()

            notifyStateChange(isRecording: true, statusNote: "Connecting…")
            beginAudioCapture(generation: gen, onError: onError)

        case .notDetermined:
            _generation &+= 1
            let gen = _generation
            _isPendingPermission = true
            lock.unlock()

            notifyStateChange(isRecording: false, statusNote: "Allow Microphone access…")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self else { return }
                self.lock.lock()
                guard self._generation == gen, self._isPendingPermission else {
                    self.lock.unlock()
                    return
                }
                self._isPendingPermission = false
                guard granted else {
                    self.lock.unlock()
                    let deniedMsg = VoiceRecorderError.microphoneDenied.localizedDescription
                    self.notifyStateChange(isRecording: false, statusNote: deniedMsg)
                    DispatchQueue.main.async { onError(deniedMsg) }
                    return
                }
                self._isRecording = true
                self._pcmBuffer.removeAll(keepingCapacity: true)
                self._hitCap = false
                self._smoothedLevel = 0
                self._lastMeterTime = 0
                self._didFireCaptureReady = false
                self._lastActiveChannel = 0
                self.lock.unlock()

                self.notifyStateChange(isRecording: true, statusNote: "Connecting…")
                self.beginAudioCapture(generation: gen, onError: onError)
            }

        case .denied, .restricted:
            lock.unlock()
            let deniedMsg = VoiceRecorderError.microphoneDenied.localizedDescription
            notifyStateChange(isRecording: false, statusNote: deniedMsg)
            DispatchQueue.main.async { onError(deniedMsg) }

        @unknown default:
            lock.unlock()
            let deniedMsg = VoiceRecorderError.microphoneDenied.localizedDescription
            notifyStateChange(isRecording: false, statusNote: deniedMsg)
            DispatchQueue.main.async { onError(deniedMsg) }
        }
    }

    /// Stops recording, encodes the captured PCM as a 44-byte RIFF/WAVE clip, and uploads to `POST /api/transcribe`.
    func stopAndTranscribe(
        baseURL: URL,
        keyProvider: @escaping @Sendable () -> String?,
        hint: String? = nil,
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        lock.lock()
        guard _isRecording else {
            lock.unlock()
            DispatchQueue.main.async {
                completion(.failure(VoiceRecorderError.emptyRecording))
            }
            return
        }
        _isRecording = false
        _isTranscribing = true
        _generation &+= 1
        let uploadGen = _generation
        _smoothedLevel = 0
        _lastMeterTime = 0
        lock.unlock()

        notifyAudioLevel(0)
        notifyStateChange(isRecording: false, statusNote: "Transcribing…")

        audioQueue.async { [weak self] in
            guard let self else { return }
            self.tearDownEngineOnAudioQueue()

            self.lock.lock()
            guard self._generation == uploadGen else {
                self.lock.unlock()
                return
            }
            let capturedPCM = self._pcmBuffer
            self._pcmBuffer.removeAll(keepingCapacity: false)
            self._hitCap = false
            self.lock.unlock()

            guard !capturedPCM.isEmpty else {
                self.lock.lock()
                if self._generation == uploadGen {
                    self._isTranscribing = false
                }
                self.lock.unlock()
                self.notifyStateChange(isRecording: false, statusNote: "No audio captured")
                DispatchQueue.main.async {
                    completion(.failure(VoiceRecorderError.emptyRecording))
                }
                return
            }

            let wavData = Self.encodeWAV(
                pcmData: capturedPCM,
                sampleRate: UInt32(Self.targetSampleRate),
                channels: UInt16(Self.targetChannels),
                bitsPerSample: Self.targetBitsPerSample
            )
            self.uploadWAV(
                wavData,
                baseURL: baseURL,
                keyProvider: keyProvider,
                hint: hint,
                generation: uploadGen,
                completion: completion
            )
        }
    }

    /// Stops `AVAudioEngine` cleanly, cancels any in-flight upload, discards captured audio, and resets level to `0`.
    func cancel() {
        lock.lock()
        _isRecording = false
        _isPendingPermission = false
        _isTranscribing = false
        _generation &+= 1
        _pcmBuffer.removeAll(keepingCapacity: false)
        _hitCap = false
        _smoothedLevel = 0
        _lastMeterTime = 0
        let task = _activeTask
        let session = _activeSession
        _activeTask = nil
        _activeSession = nil
        lock.unlock()

        task?.cancel()
        session?.invalidateAndCancel()

        audioQueue.async { [weak self] in
            self?.tearDownEngineOnAudioQueue()
        }

        notifyAudioLevel(0)
        notifyStateChange(isRecording: false, statusNote: nil)
    }

    // MARK: - AVAudioEngine Capture & Resampling

    private func beginAudioCapture(generation: UInt64, onError: @escaping @Sendable (String) -> Void) {
        audioQueue.async { [weak self] in
            guard let self else { return }

            self.lock.lock()
            let stillActive = (self._generation == generation && self._isRecording)
            self.lock.unlock()
            guard stillActive else { return }

            self.tearDownEngineOnAudioQueue()

            do {
                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let hardwareInputFormat = inputNode.inputFormat(forBus: 0)
                let hardwareFormat = inputNode.outputFormat(forBus: 0)

                guard hardwareInputFormat.sampleRate > 0, hardwareInputFormat.channelCount > 0,
                      hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
                    engine.reset()
                    throw VoiceRecorderError.audioEngineUnavailable("No audio input device available")
                }

                guard let targetFormat = AVAudioFormat(
                    commonFormat: .pcmFormatInt16,
                    sampleRate: Self.targetSampleRate,
                    channels: Self.targetChannels,
                    interleaved: true
                ) else {
                    throw VoiceRecorderError.audioEngineUnavailable("Could not configure 16 kHz PCM audio format")
                }

                let converter: AVAudioConverter
                let fallbackMonoFormat: AVAudioFormat?
                let directFallbackConverter = AVAudioConverter(from: hardwareFormat, to: targetFormat)
                // CRITICAL: On MacBook Pro / multi-channel audio interfaces, `AVAudioConverter` from
                // discrete multi-channel -> 1ch Int16 can silently output all zeros.
                // ALWAYS extract the active channel into a clean 1-channel Float32 mono buffer whenever `channelCount > 1`!
                if hardwareFormat.channelCount > 1,
                   let monoFormat = AVAudioFormat(
                       commonFormat: .pcmFormatFloat32,
                       sampleRate: hardwareFormat.sampleRate,
                       channels: 1,
                       interleaved: false
                   ),
                   let monoConverter = AVAudioConverter(from: monoFormat, to: targetFormat) {
                    converter = monoConverter
                    fallbackMonoFormat = monoFormat
                } else if let direct = directFallbackConverter {
                    converter = direct
                    fallbackMonoFormat = nil
                } else if let monoFormat = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: hardwareFormat.sampleRate,
                    channels: 1,
                    interleaved: false
                ), let monoConverter = AVAudioConverter(from: monoFormat, to: targetFormat) {
                    converter = monoConverter
                    fallbackMonoFormat = monoFormat
                } else {
                    throw VoiceRecorderError.audioEngineUnavailable("Could not initialize audio resampler")
                }

                // 1024 frames @ 48 kHz yields ~47 Hz metering callbacks for the Metal Pearl Sky Orb.
                let tapBufferSize: AVAudioFrameCount = 1024
                inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: hardwareFormat) { [weak self] buffer, _ in
                    self?.handleAudioTap(
                        buffer: buffer,
                        converter: converter,
                        directFallbackConverter: directFallbackConverter,
                        targetFormat: targetFormat,
                        fallbackMonoFormat: fallbackMonoFormat,
                        generation: generation
                    )
                }
                self._engine = engine
                self._tapInstalled = true

                engine.prepare()
                try engine.start()

                // Re-check generation in case `cancel()` or `stopAndTranscribe()` ran during startup.
                self.lock.lock()
                let keepRunning = (self._generation == generation && self._isRecording)
                self.lock.unlock()
                if !keepRunning {
                    self.tearDownEngineOnAudioQueue()
                }
            } catch {
                self.tearDownEngineOnAudioQueue()

                self.lock.lock()
                let wasCurrent = (self._generation == generation)
                if wasCurrent {
                    self._isRecording = false
                    self._pcmBuffer.removeAll(keepingCapacity: false)
                    self._smoothedLevel = 0
                }
                self.lock.unlock()

                if wasCurrent {
                    let message = error.localizedDescription.isEmpty
                        ? "Could not start microphone capture"
                        : error.localizedDescription
                    self.notifyAudioLevel(0)
                    self.notifyStateChange(isRecording: false, statusNote: message)
                    DispatchQueue.main.async { onError(message) }
                }
            }
        }
    }

    private func tearDownEngineOnAudioQueue() {
        guard let engine = _engine else { return }
        if _tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            _tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
        _engine = nil
    }

    private func handleAudioTap(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        directFallbackConverter: AVAudioConverter?,
        targetFormat: AVAudioFormat,
        fallbackMonoFormat: AVAudioFormat?,
        generation: UInt64
    ) {
        guard buffer.frameLength > 0 else { return }

        let analysis = Self.analyzeInputChannel(buffer: buffer)
        var fireCaptureReady = false
        var chosenChannel = analysis.activeChannel
        lock.lock()
        let isCurrent = (_generation == generation && _isRecording)
        if isCurrent {
            if !_didFireCaptureReady {
                _didFireCaptureReady = true
                fireCaptureReady = true
            }
            let chCount = max(1, Int(buffer.format.channelCount))
            if analysis.normalizedRMS > 0.005 {
                _lastActiveChannel = min(analysis.activeChannel, chCount - 1)
                chosenChannel = _lastActiveChannel
            } else {
                chosenChannel = min(_lastActiveChannel, chCount - 1)
            }
        }
        lock.unlock()
        guard isCurrent else { return }
        if fireCaptureReady {
            notifyCaptureReady()
        }

        var activeConverter = converter
        let sourceBuffer: AVAudioPCMBuffer
        if let monoFormat = fallbackMonoFormat {
            if let monoBuffer = Self.extractMonoFloat32Buffer(
                from: buffer,
                channel: chosenChannel,
                monoFormat: monoFormat
            ) {
                sourceBuffer = monoBuffer
            } else if let direct = directFallbackConverter ?? AVAudioConverter(from: buffer.format, to: targetFormat) {
                activeConverter = direct
                sourceBuffer = buffer
            } else {
                return
            }
        } else {
            sourceBuffer = buffer
        }

        let ratio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(estimatedFrames, 64)) else {
            return
        }

        var didProvideInput = false
        var conversionError: NSError?
        let status = activeConverter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
            if didProvideInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didProvideInput = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }

        guard conversionError == nil,
              (status == .haveData || status == .inputRanDry),
              outputBuffer.frameLength > 0,
              let channelPtr = outputBuffer.int16ChannelData?[0] else {
            return
        }

        let frameCount = Int(outputBuffer.frameLength)
        let samplePtr = UnsafePointer(channelPtr)
        let targetLevel = Self.normalizedRMSLevel(samples: samplePtr, count: frameCount)
        let now = CFAbsoluteTimeGetCurrent()

        var emitLevel: Float?
        var emitCapReached = false

        lock.lock()
        guard _generation == generation, _isRecording else {
            lock.unlock()
            return
        }

        let remainingBytes = Self.maxPCMBytes - _pcmBuffer.count
        let remainingSamples = remainingBytes / MemoryLayout<Int16>.size
        let samplesToCopy = min(frameCount, remainingSamples)
        if samplesToCopy > 0 {
            _pcmBuffer.append(UnsafeBufferPointer(start: samplePtr, count: samplesToCopy))
        }
        if !_hitCap && _pcmBuffer.count >= Self.maxPCMBytes {
            _hitCap = true
            emitCapReached = true
        }

        // Fast attack / smooth release EMA so the Pearl Sky Orb breathes organically with speech.
        let alpha: Float = targetLevel > _smoothedLevel ? 0.45 : 0.22
        _smoothedLevel += (targetLevel - _smoothedLevel) * alpha
        if now - _lastMeterTime >= Self.minMeterInterval {
            _lastMeterTime = now
            emitLevel = _smoothedLevel
        }
        lock.unlock()

        if let level = emitLevel {
            notifyAudioLevel(level)
        }
        if emitCapReached {
            notifyStateChange(isRecording: true, statusNote: "Max 5m limit reached — tap to transcribe")
        }
    }

    // MARK: - Host Upload (`POST /api/transcribe`)

    private func uploadWAV(
        _ wavData: Data,
        baseURL: URL,
        keyProvider: @escaping @Sendable () -> String?,
        hint: String?,
        generation: UInt64,
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) {
        guard let allowedOrigin = Self.validatedHostOrigin(for: baseURL),
              let endpointURL = URL(string: "/api/transcribe", relativeTo: baseURL)?.absoluteURL,
              Self.normalizedOrigin(for: endpointURL) == allowedOrigin else {
            lock.lock()
            let isCurrent = (_generation == generation)
            if isCurrent { _isTranscribing = false }
            lock.unlock()

            guard isCurrent else { return }
            let message = "Voice upload requires localhost or Tailscale (.ts.net)"
            notifyStateChange(isRecording: false, statusNote: message)
            DispatchQueue.main.async {
                completion(.failure(VoiceRecorderError.invalidHostURL(message)))
            }
            return
        }

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.setValue(allowedOrigin, forHTTPHeaderField: "Origin")
        if let key = keyProvider(), !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: "x-superspace-key")
        }
        if let sanitizedHint = Self.sanitizeHintHeader(hint) {
            request.setValue(sanitizedHint, forHTTPHeaderField: "x-superspace-hint")
        }
        request.httpBody = wavData

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 75
        cfg.timeoutIntervalForResource = 90

        let delegate = VoiceRecorderRedirectDelegate(allowedOrigin: allowedOrigin)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        let task = session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else {
                session.invalidateAndCancel()
                return
            }

            self.lock.lock()
            let isCurrent = (self._generation == generation)
            if self._activeSession === session {
                self._activeSession = nil
                self._activeTask = nil
            }
            if isCurrent {
                self._isTranscribing = false
            }
            self.lock.unlock()

            // Break the URLSession -> delegate retain cycle unconditionally after completion.
            session.invalidateAndCancel()

            guard isCurrent else { return }

            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    return
                }
                let msg = error.localizedDescription.isEmpty ? "Voice transcription failed" : error.localizedDescription
                self.notifyStateChange(isRecording: false, statusNote: msg)
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                let err = VoiceRecorderError.invalidResponse
                self.notifyStateChange(isRecording: false, statusNote: err.localizedDescription)
                DispatchQueue.main.async {
                    completion(.failure(err))
                }
                return
            }

            let statusCode = httpResponse.statusCode
            let decoded = data.flatMap { try? JSONDecoder().decode(TranscribeAPIResponse.self, from: $0) }

            if (200..<300).contains(statusCode) {
                guard let rawText = decoded?.text else {
                    let err = VoiceRecorderError.invalidResponse
                    self.notifyStateChange(isRecording: false, statusNote: err.localizedDescription)
                    DispatchQueue.main.async {
                        completion(.failure(err))
                    }
                    return
                }
                let cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                self.notifyStateChange(isRecording: false, statusNote: cleaned.isEmpty ? "No speech detected" : nil)
                DispatchQueue.main.async {
                    completion(.success(cleaned))
                }
                return
            }

            let serverMessage = decoded?.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackMessage: String
            if let serverMessage, !serverMessage.isEmpty {
                fallbackMessage = serverMessage
            } else if statusCode == 401 {
                fallbackMessage = "Host pairing required (401)"
            } else if (300..<400).contains(statusCode) {
                fallbackMessage = "Blocked cross-origin redirect (\(statusCode))"
            } else {
                fallbackMessage = "Voice transcription failed (HTTP \(statusCode))"
            }

            let err = VoiceRecorderError.uploadFailed(statusCode: statusCode, message: fallbackMessage)
            self.notifyStateChange(isRecording: false, statusNote: fallbackMessage)
            DispatchQueue.main.async {
                completion(.failure(err))
            }
        }

        lock.lock()
        guard _generation == generation else {
            lock.unlock()
            session.invalidateAndCancel()
            return
        }
        _activeSession = session
        _activeTask = task
        lock.unlock()

        task.resume()
    }

    // MARK: - Helpers

    private func notifyAudioLevel(_ level: Float) {
        let clamped = min(max(level, 0), 1)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let callback = self._onAudioLevel
            self.lock.unlock()
            callback?(clamped)
        }
    }

    private func notifyStateChange(isRecording: Bool, statusNote: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let callback = self._onStateChange
            self.lock.unlock()
            callback?(isRecording, statusNote)
        }
    }

    private func notifyCaptureReady() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let callback = self._onCaptureReady
            self.lock.unlock()
            callback?()
        }
    }

    private static func analyzeInputChannel(buffer: AVAudioPCMBuffer) -> VoiceAudioDSP.ChannelEnergyAnalysis {
        let count = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard count > 0, chCount > 0 else {
            return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let data = buffer.floatChannelData else { return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedFloat32(data[0], frameCount: count, channelCount: chCount)
            }
            return VoiceAudioDSP.analyzeFloat32(channelPointers: (0..<chCount).map { UnsafePointer(data[$0]) }, frameCount: count)
        case .pcmFormatInt16:
            guard let data = buffer.int16ChannelData else { return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedInt16(data[0], frameCount: count, channelCount: chCount)
            }
            return VoiceAudioDSP.analyzeInt16(channelPointers: (0..<chCount).map { UnsafePointer(data[$0]) }, frameCount: count)
        case .pcmFormatInt32:
            guard let data = buffer.int32ChannelData else { return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0) }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedInt32(data[0], frameCount: count, channelCount: chCount)
            }
            return VoiceAudioDSP.analyzeInt32(channelPointers: (0..<chCount).map { UnsafePointer(data[$0]) }, frameCount: count)
        default:
            return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }
    }

    private static func extractMonoFloat32Buffer(
        from buffer: AVAudioPCMBuffer,
        channel: Int,
        monoFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frameCount = Int(buffer.frameLength)
        let chCount = max(1, Int(buffer.format.channelCount))
        let safeChannel = max(0, min(channel, chCount - 1))
        guard frameCount > 0,
              let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = monoBuffer.floatChannelData?[0] else {
            return nil
        }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let srcChannels = buffer.floatChannelData else { return nil }
            if buffer.format.isInterleaved {
                let src = srcChannels[0]
                for i in 0..<frameCount { dst[i] = src[i * chCount + safeChannel] }
            } else {
                dst.update(from: srcChannels[safeChannel], count: frameCount)
            }
        case .pcmFormatInt16:
            guard let srcChannels = buffer.int16ChannelData else { return nil }
            let invScale: Float = 1.0 / 32768.0
            if buffer.format.isInterleaved {
                let src = srcChannels[0]
                for i in 0..<frameCount { dst[i] = Float(src[i * chCount + safeChannel]) * invScale }
            } else {
                let src = srcChannels[safeChannel]
                for i in 0..<frameCount { dst[i] = Float(src[i]) * invScale }
            }
        case .pcmFormatInt32:
            guard let srcChannels = buffer.int32ChannelData else { return nil }
            let invScale: Float = 1.0 / 2_147_483_648.0
            if buffer.format.isInterleaved {
                let src = srcChannels[0]
                for i in 0..<frameCount { dst[i] = Float(src[i * chCount + safeChannel]) * invScale }
            } else {
                let src = srcChannels[safeChannel]
                for i in 0..<frameCount { dst[i] = Float(src[i]) * invScale }
            }
        default:
            return nil
        }
        monoBuffer.frameLength = buffer.frameLength
        return monoBuffer
    }

    /// Computes a perceptually normalized `[0, 1]` RMS level from 16-bit signed PCM samples.
    private static func normalizedRMSLevel(samples: UnsafePointer<Int16>, count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sumSquares: Double = 0
        let invScale = 1.0 / 32768.0
        for i in 0..<count {
            let s = Double(samples[i]) * invScale
            sumSquares += s * s
        }
        let rms = sqrt(sumSquares / Double(count))
        guard rms > 1e-5 else { return 0 }
        let db = 20.0 * log10(rms)
        let normalized = (db + 50.0) / 44.0
        return Float(min(max(normalized, 0.0), 1.0))
    }

    /// Prepends a standard 44-byte RIFF/WAVE PCM header to raw little-endian PCM bytes.
    private static func encodeWAV(
        pcmData: Data,
        sampleRate: UInt32,
        channels: UInt16,
        bitsPerSample: UInt16
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(min(pcmData.count, Int(UInt32.max - 36)))
        let riffChunkSize = 36 &+ dataSize

        var wav = Data(capacity: wavHeaderBytes + Int(dataSize))
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        withUnsafeBytes(of: riffChunkSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) } // PCM format
        withUnsafeBytes(of: channels.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(pcmData.prefix(Int(dataSize)))
        return wav
    }

    /// Validates that `baseURL` strictly targets localhost or a real `https://*.ts.net` Tailscale host,
    /// returning its canonical `Origin` string or `nil`.
    private static func validatedHostOrigin(for url: URL) -> String? {
        guard url.user == nil, url.password == nil,
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        let isLocal = scheme == "http" && (host == "localhost" || host == "127.0.0.1" || host == "::1")
        let isTailnet = scheme == "https" && isRealTailnetHost(host)
        guard isLocal || isTailnet else { return nil }
        return normalizedOrigin(for: url)
    }

    /// Ensures `host` ends with `.ts.net` AND has a real non-empty leading hostname label.
    private static func isRealTailnetHost(_ host: String) -> Bool {
        let h = host.lowercased()
        guard h.hasSuffix(".ts.net") else { return false }
        let prefixEnd = h.index(h.endIndex, offsetBy: -7)
        let prefix = h[..<prefixEnd]
        guard !prefix.isEmpty,
              !prefix.hasPrefix("."),
              !prefix.hasSuffix("."),
              !prefix.contains("..") else {
            return false
        }
        return true
    }

    fileprivate static func normalizedOrigin(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.contains(":") ? "[\(rawHost)]" : rawHost
        if let port = url.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            return isDefaultPort ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// Sanitizes an optional vocabulary hint into a single-line header value (<= 140 chars, zero CR/LF/control chars).
    private static func sanitizeHintHeader(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(min(raw.count, 140))
        var prevWasSpace = false
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                if !prevWasSpace && !out.isEmpty {
                    out.append(" ")
                    prevWasSpace = true
                }
                continue
            }
            if scalar == " " {
                if !prevWasSpace && !out.isEmpty {
                    out.append(" ")
                    prevWasSpace = true
                }
                continue
            }
            out.append(Character(scalar))
            prevWasSpace = false
            if out.count >= 140 { break }
        }
        let trimmed = out.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }
}
