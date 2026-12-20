import AVFoundation
import Foundation
import Speech
import SuperspaceCore

private struct PilotSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Dedicated, single-purpose on-device voice capture & utterance-scoped Apple `SpeechAnalyzer` engine
/// strictly for Dedicated Desktop Pilot Mode.
///
/// Architectural invariants (eliminating all Ari Voice Mode coupling & soft-commit hazards):
/// - Plain non-AEC `AVAudioEngine` (zero VoiceProcessingIO AGC noise boost, zero TTS echo gate, zero chimes, zero ducking).
/// - Pinned mono channel 0 (zero per-buffer channel hopping).
/// - Utterance-scoped `SpeechAnalyzer` rotation (`modelRetention: .lingering`): every utterance has its own
///   clean `utteranceId` and `SpeechAnalyzer`, finalized via `finalizeAndFinishThroughEndOfInput()` and emitted
///   EXACTLY ONCE — making `_baselineVolatilePrefix` word-splitting (`"Minim"`/`"ize"`) and duplicate commits
///   structurally impossible.
/// - 400 ms pre-roll PCM ring buffer ensures zero dropped syllables during the ~30 ms rotation between commands.
final class DesktopPilotVoiceEngine: @unchecked Sendable {
    // MARK: - Callbacks (Always Invoked on Main Queue)

    var onAudioLevel: ((Float) -> Void)? {
        get { lock.withLock { _onAudioLevel } }
        set { lock.withLock { _onAudioLevel = newValue } }
    }

    var onCaptureReady: (() -> Void)? {
        get { lock.withLock { _onCaptureReady } }
        set { lock.withLock { _onCaptureReady = newValue } }
    }

    var onPartialTranscript: ((UInt64, String) -> Void)? {
        get { lock.withLock { _onPartialTranscript } }
        set { lock.withLock { _onPartialTranscript = newValue } }
    }

    var onCommitTranscript: ((UInt64, String) -> Void)? {
        get { lock.withLock { _onCommitTranscript } }
        set { lock.withLock { _onCommitTranscript = newValue } }
    }

    var onError: ((String) -> Void)? {
        get { lock.withLock { _onError } }
        set { lock.withLock { _onError = newValue } }
    }

    var isRunning: Bool {
        lock.withLock { _running }
    }

    static var isNativeSpeechAvailable: Bool {
        if #available(macOS 26.0, *) {
            return SpeechTranscriber.isAvailable
        }
        return false
    }

    // MARK: - Internal State

    private let lock = NSLock()
    private let audioQueue = DispatchQueue(label: "dev.superspace.pilot.voice.audio", qos: .userInitiated)
    private let watchdogQueue = DispatchQueue(label: "dev.superspace.pilot.voice.watchdog", qos: .utility)

    private var _running: Bool = false
    private var _sessionGen: UInt64 = 0
    private var _utteranceId: UInt64 = 0
    private var _vocabulary: [String] = []

    // Current utterance analyzer state
    private var _utteranceBox: AnyObject?
    private var _isRotating: Bool = false
    private var _committedText: String = ""
    private var _volatileText: String = ""
    private var _lastEmittedPartial: String = ""
    private var _speechDetected: Bool = false
    private var _lastVoiceEnergyTime: CFAbsoluteTime = 0
    private var _lastTextChangeTime: CFAbsoluteTime = 0
    private var _utteranceStartedAt: CFAbsoluteTime = 0
    private var _adaptiveNoiseFloor: Float = 0.008
    private var _smoothedLevel: Float = 0
    private var _rmsActive: Bool = false
    private var _lastMeterTime: CFAbsoluteTime = 0
    private var _didEmitCaptureReady: Bool = false

    // Pending buffers collected while rotating SpeechAnalyzer (~30-150 ms) so zero syllables are dropped
    private var _pendingRotationBuffers: [AVAudioPCMBuffer] = []
    private let maxPendingRotationBuffers = 24

    // Audio engine & target format guarded strictly by `lock` (never read unlocked from CoreAudio tap thread!)
    private var _engine: AVAudioEngine?
    private var _tapInstalled: Bool = false
    private var _targetFormat: AVAudioFormat?
    private var _watchdogTimer: DispatchSourceTimer?

    // Callbacks storage
    private var _onAudioLevel: ((Float) -> Void)?
    private var _onCaptureReady: (() -> Void)?
    private var _onPartialTranscript: ((UInt64, String) -> Void)?
    private var _onCommitTranscript: ((UInt64, String) -> Void)?
    private var _onError: ((String) -> Void)?

    deinit {
        stop()
    }

    // MARK: - Public Lifecycle

    @discardableResult
    func start(vocabulary: [String]) -> Bool {
        guard #available(macOS 26.0, *), SpeechTranscriber.isAvailable else {
            return false
        }
        let gen: UInt64 = lock.withLock {
            if _running { return 0 }
            _running = true
            _sessionGen &+= 1
            _utteranceId &+= 1
            _vocabulary = vocabulary
            _isRotating = true
            _didEmitCaptureReady = false
            _adaptiveNoiseFloor = 0.008
            _smoothedLevel = 0
            _rmsActive = false
            _pendingRotationBuffers.removeAll(keepingCapacity: true)
            resetCurrentUtteranceStateLocked(now: CFAbsoluteTimeGetCurrent())
            return _sessionGen
        }
        guard gen > 0 else { return true }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.bootstrapSession(sessionGen: gen, vocabulary: vocabulary)
        }
        return true
    }

    func stop() {
        let (box, timer, engineToStop, hadTap): (AnyObject?, DispatchSourceTimer?, AVAudioEngine?, Bool) = lock.withLock {
            _running = false
            _sessionGen &+= 1
            _isRotating = false
            _pendingRotationBuffers.removeAll(keepingCapacity: false)
            let b = _utteranceBox
            _utteranceBox = nil
            let t = _watchdogTimer
            _watchdogTimer = nil
            let e = _engine
            _engine = nil
            let tap = _tapInstalled
            _tapInstalled = false
            _targetFormat = nil
            _smoothedLevel = 0
            _rmsActive = false
            return (b, t, e, tap)
        }
        timer?.cancel()
        if #available(macOS 26.0, *), let handle = box as? UtteranceHandle {
            handle.cancelImmediately()
        }
        // Capture `engineToStop` strongly (independent of `[weak self]`) so `deinit` and immediate release
        // ALWAYS remove the audio tap and stop the live microphone!
        if let engineToStop {
            let engineBox = PilotSendableBox(value: engineToStop)
            audioQueue.async {
                let engine = engineBox.value
                if hadTap {
                    engine.inputNode.removeTap(onBus: 0)
                }
                if engine.isRunning {
                    engine.stop()
                }
                engine.reset()
            }
        }
        emitAudioLevel(0)
    }

    // MARK: - Utterance Handle (macOS 26+ SpeechAnalyzer)

    @available(macOS 26.0, *)
    private final class UtteranceHandle: @unchecked Sendable {
        let sessionGen: UInt64
        let utteranceId: UInt64
        let analyzer: SpeechAnalyzer
        let transcriber: SpeechTranscriber
        let detector: SpeechDetector
        let continuation: AsyncStream<AnalyzerInput>.Continuation
        private let taskLock = NSLock()
        private var transcriberTask: Task<Void, Never>?
        private var detectorTask: Task<Void, Never>?
        private var finished = false

        init(
            sessionGen: UInt64,
            utteranceId: UInt64,
            analyzer: SpeechAnalyzer,
            transcriber: SpeechTranscriber,
            detector: SpeechDetector,
            continuation: AsyncStream<AnalyzerInput>.Continuation
        ) {
            self.sessionGen = sessionGen
            self.utteranceId = utteranceId
            self.analyzer = analyzer
            self.transcriber = transcriber
            self.detector = detector
            self.continuation = continuation
        }

        func setTasks(transcriber: Task<Void, Never>, detector: Task<Void, Never>) {
            taskLock.withLock {
                transcriberTask = transcriber
                detectorTask = detector
            }
        }

        func yield(_ buffer: AVAudioPCMBuffer) {
            let isDone = taskLock.withLock { finished }
            guard !isDone else { return }
            continuation.yield(AnalyzerInput(buffer: buffer))
        }

        func finishAndFinalize(timeoutNs: UInt64 = 380_000_000) async {
            let tasks: (Task<Void, Never>?, Task<Void, Never>?) = taskLock.withLock {
                if finished { return (nil, nil) }
                finished = true
                return (transcriberTask, detectorTask)
            }
            continuation.finish()

            // Race finalization against a hard deadline without letting `withTaskGroup` hang on an
            // unstructured `tasks.0.value` wait: on timeout we immediately cancel the analyzer and tasks
            // and resume the continuation so Pilot voice rotation can NEVER wedge.
            final class ResumeOnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                func claim() -> Bool {
                    lock.withLock {
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                }
            }
            let gate = ResumeOnceGate()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let finishOnce: @Sendable () -> Void = {
                    if gate.claim() {
                        cont.resume()
                    }
                }
                let timeoutTask = Task.detached { [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    guard !Task.isCancelled else { return }
                    self?.cancelImmediately()
                    finishOnce()
                }
                Task.detached { [analyzer] in
                    try? await analyzer.finalizeAndFinishThroughEndOfInput()
                    if let t = tasks.0 { _ = await t.value }
                    timeoutTask.cancel()
                    finishOnce()
                }
            }
            tasks.0?.cancel()
            tasks.1?.cancel()
        }

        func cancelImmediately() {
            let tasks: (Task<Void, Never>?, Task<Void, Never>?) = taskLock.withLock {
                finished = true
                let pair = (transcriberTask, detectorTask)
                transcriberTask = nil
                detectorTask = nil
                return pair
            }
            continuation.finish()
            tasks.0?.cancel()
            tasks.1?.cancel()
            Task.detached { [analyzer] in
                await analyzer.cancelAndFinishNow()
            }
        }
    }

    // MARK: - Session Bootstrap & Utterance Rotation

    @available(macOS 26.0, *)
    private func bootstrapSession(sessionGen: UInt64, vocabulary: [String]) async {
        // 1. Verify mic permission
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            if !granted {
                failSession(sessionGen: sessionGen, message: "Microphone permission required for Pilot")
                return
            }
        } else if micStatus != .authorized {
            failSession(sessionGen: sessionGen, message: "Allow Microphone access in System Settings")
            return
        }

        guard isSessionCurrent(sessionGen) else { return }

        // 2. Resolve locale (en_US preferred for consistent desktop command recognition)
        let locale: Locale
        if let enUS = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) {
            locale = enUS
        } else if let cur = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
            locale = cur
        } else {
            failSession(sessionGen: sessionGen, message: "On-device Speech model unavailable")
            return
        }

        guard isSessionCurrent(sessionGen) else { return }

        // 3. Spin up first utterance analyzer + negotiate audio format
        let firstUttId = lock.withLock { _utteranceId }
        guard let (handle, targetFormat) = await createUtteranceAnalyzer(
            sessionGen: sessionGen,
            utteranceId: firstUttId,
            locale: locale,
            vocabulary: vocabulary,
            hintFormat: nil
        ) else {
            failSession(sessionGen: sessionGen, message: "Could not start Apple SpeechAnalyzer")
            return
        }

        guard isSessionCurrent(sessionGen) else {
            handle.cancelImmediately()
            return
        }

        lock.withLock {
            _utteranceBox = handle
            _targetFormat = targetFormat
            _isRotating = false
            resetCurrentUtteranceStateLocked(now: CFAbsoluteTimeGetCurrent())
        }

        // 4. Start plain non-AEC AVAudioEngine tap (single stable capture engine across all utterances!)
        let fmtBox = PilotSendableBox(value: targetFormat)
        let engineError: String? = await withCheckedContinuation { cont in
            audioQueue.async { [weak self] in
                guard let self else { cont.resume(returning: "cancelled"); return }
                // Re-check session currency on audioQueue BEFORE touching AVAudioEngine so a concurrent
                // stop() can NEVER leave a leaked live microphone running!
                guard self.isSessionCurrent(sessionGen) else {
                    cont.resume(returning: nil)
                    return
                }
                // Defensive teardown of any stale engine before creating a fresh one.
                let stale: (AVAudioEngine?, Bool) = self.lock.withLock {
                    let e = self._engine
                    let tap = self._tapInstalled
                    self._engine = nil
                    self._tapInstalled = false
                    return (e, tap)
                }
                if let oldEngine = stale.0 {
                    if stale.1 { oldEngine.inputNode.removeTap(onBus: 0) }
                    if oldEngine.isRunning { oldEngine.stop() }
                    oldEngine.reset()
                }

                let engine = AVAudioEngine()
                let inputNode = engine.inputNode
                let hwFormat = inputNode.outputFormat(forBus: 0)
                guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
                    cont.resume(returning: "No microphone input available")
                    return
                }
                guard let monoHw = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: hwFormat.sampleRate,
                    channels: 1,
                    interleaved: false
                ) else {
                    cont.resume(returning: "Unsupported microphone format")
                    return
                }
                // Capture immutable format & converter directly into the tap closure so CoreAudio's tap
                // thread NEVER reads mutable instance properties (zero 3-thread ARC race!).
                let localTargetFmt = fmtBox.value
                let localConverter = (monoHw == localTargetFmt) ? nil : AVAudioConverter(from: monoHw, to: localTargetFmt)
                let bufSize = AVAudioFrameCount(max(1024, Int(hwFormat.sampleRate * 0.06)))
                inputNode.installTap(onBus: 0, bufferSize: bufSize, format: hwFormat) { [weak self] buffer, _ in
                    self?.handleAudioTapBuffer(
                        buffer,
                        sessionGen: sessionGen,
                        monoFormat: monoHw,
                        targetFormat: localTargetFmt,
                        converter: localConverter
                    )
                }
                do {
                    engine.prepare()
                    try engine.start()
                    let committed: Bool = self.lock.withLock {
                        guard self._running, self._sessionGen == sessionGen else { return false }
                        self._engine = engine
                        self._tapInstalled = true
                        return true
                    }
                    if !committed {
                        inputNode.removeTap(onBus: 0)
                        if engine.isRunning { engine.stop() }
                        engine.reset()
                    }
                    cont.resume(returning: nil)
                } catch {
                    inputNode.removeTap(onBus: 0)
                    cont.resume(returning: error.localizedDescription)
                }
            }
        }

        if let engineError {
            failSession(sessionGen: sessionGen, message: engineError)
            return
        }

        startWatchdog(sessionGen: sessionGen, locale: locale)
    }

    @available(macOS 26.0, *)
    private func createUtteranceAnalyzer(
        sessionGen: UInt64,
        utteranceId: UInt64,
        locale: Locale,
        vocabulary: [String],
        hintFormat: AVAudioFormat?
    ) async -> (UtteranceHandle, AVAudioFormat)? {
        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: true)
        let modules: [any SpeechModule] = [transcriber, detector]
        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .lingering)
        )
        if !vocabulary.isEmpty {
            let ctx = AnalysisContext()
            ctx.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(ctx)
        }
        let targetFormat: AVAudioFormat
        if let hintFormat {
            targetFormat = hintFormat
        } else if let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: nil) {
            targetFormat = best
        } else if let fallback = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false) {
            targetFormat = fallback
        } else {
            return nil
        }

        do {
            try await analyzer.prepareToAnalyze(in: targetFormat)
        } catch {
            return nil
        }

        let (inputSeq, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(64))
        let handle = UtteranceHandle(
            sessionGen: sessionGen,
            utteranceId: utteranceId,
            analyzer: analyzer,
            transcriber: transcriber,
            detector: detector,
            continuation: continuation
        )

        let tTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { break }
                    self.handleTranscriberUpdate(
                        sessionGen: sessionGen,
                        utteranceId: utteranceId,
                        text: String(result.text.characters),
                        isFinal: result.isFinal
                    )
                }
            } catch {}
        }

        let dTask = Task { [weak self] in
            do {
                for try await result in detector.results {
                    guard let self else { break }
                    self.handleDetectorUpdate(
                        sessionGen: sessionGen,
                        utteranceId: utteranceId,
                        speechDetected: result.speechDetected
                    )
                }
            } catch {}
        }
        handle.setTasks(transcriber: tTask, detector: dTask)

        do {
            try await analyzer.start(inputSequence: inputSeq)
        } catch {
            handle.cancelImmediately()
            return nil
        }
        return (handle, targetFormat)
    }

    // MARK: - Audio Tap (Pinned Mono Ch 0 + Adaptive RMS VAD + Pre-Roll Buffering)

    private func handleAudioTapBuffer(
        _ buffer: AVAudioPCMBuffer,
        sessionGen: UInt64,
        monoFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        converter: AVAudioConverter?
    ) {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let floatData = buffer.floatChannelData else { return }

        // Always pin channel 0 (zero channel-hopping phase artifacts) and compute perceptual RMS
        let ch0 = floatData[0]
        var sumSq: Float = 0
        for i in 0..<frameCount {
            let s = ch0[i]
            sumSq += s * s
        }
        let rms = sqrtf(sumSq / Float(frameCount))
        let now = CFAbsoluteTimeGetCurrent()

        // Convert to mono Float32 buffer matching targetFormat
        guard let monoBuf = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength) else { return }
        monoBuf.frameLength = buffer.frameLength
        if let dst = monoBuf.floatChannelData?[0] {
            dst.update(from: ch0, count: frameCount)
        }

        let convertedBuf: AVAudioPCMBuffer
        if targetFormat != monoFormat, let conv = converter {
            let ratio = targetFormat.sampleRate / monoFormat.sampleRate
            let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }
            var err: NSError?
            var consumed = false
            conv.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return monoBuf
            }
            guard outBuf.frameLength > 0 else { return }
            convertedBuf = outBuf
        } else {
            convertedBuf = monoBuf
        }

        var emitReady = false
        var emitLvl: Float? = nil
        var activeHandle: AnyObject? = nil

        lock.withLock {
            guard _running, _sessionGen == sessionGen else { return }
            if !_didEmitCaptureReady {
                _didEmitCaptureReady = true
                emitReady = true
            }
            // Adaptive noise floor tracks background ambience when quiet (adapts to both silent rooms and MBP fans)
            let voiceThreshold = max(Float(0.016), _adaptiveNoiseFloor * 2.5)
            let isVoice = rms >= voiceThreshold
            if !isVoice {
                _adaptiveNoiseFloor = _adaptiveNoiseFloor * 0.96 + rms * 0.04
            } else {
                _lastVoiceEnergyTime = now
            }
            _rmsActive = isVoice
            let norm = min(1.0, max(0.0, rms * 14.0))
            _smoothedLevel = _smoothedLevel * 0.72 + norm * 0.28
            if now - _lastMeterTime >= (1.0 / 30.0) {
                _lastMeterTime = now
                emitLvl = _smoothedLevel
            }

            if _isRotating {
                _pendingRotationBuffers.append(convertedBuf)
                if _pendingRotationBuffers.count > maxPendingRotationBuffers {
                    _pendingRotationBuffers.removeFirst(_pendingRotationBuffers.count - maxPendingRotationBuffers)
                }
            } else {
                activeHandle = _utteranceBox
            }
        }

        if emitReady {
            DispatchQueue.main.async { [weak self] in
                self?.onCaptureReady?()
            }
        }
        if let lvl = emitLvl {
            emitAudioLevel(lvl)
        }
        if #available(macOS 26.0, *), let handle = activeHandle as? UtteranceHandle {
            handle.yield(convertedBuf)
        }
    }

    // MARK: - Transcriber / Detector Updates (Utterance-Scoped, Zero Prefix Hacks!)

    private func handleTranscriberUpdate(sessionGen: UInt64, utteranceId: UInt64, text: String, isFinal: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let partialToEmit: String? = lock.withLock {
            guard _running, _sessionGen == sessionGen, _utteranceId == utteranceId else { return nil }
            if isFinal {
                if !cleaned.isEmpty {
                    _committedText = _committedText.isEmpty ? cleaned : "\(_committedText) \(cleaned)"
                }
                _volatileText = ""
            } else {
                _volatileText = cleaned
            }
            let combined = [_committedText, _volatileText].filter { !$0.isEmpty }.joined(separator: " ")
            if combined != _lastEmittedPartial {
                _lastEmittedPartial = combined
                _lastTextChangeTime = now
                if _utteranceStartedAt == 0 && !combined.isEmpty {
                    _utteranceStartedAt = now
                }
                return combined
            }
            return nil
        }

        if let partial = partialToEmit, !partial.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.onPartialTranscript?(utteranceId, partial)
            }
        }
    }

    private func handleDetectorUpdate(sessionGen: UInt64, utteranceId: UInt64, speechDetected: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        lock.withLock {
            guard _running, _sessionGen == sessionGen, _utteranceId == utteranceId else { return }
            _speechDetected = speechDetected
            if speechDetected {
                _lastVoiceEnergyTime = now
            }
        }
    }

    // MARK: - Utterance Endpointing Watchdog & Clean Finalize-and-Rotate

    @available(macOS 26.0, *)
    private func startWatchdog(sessionGen: UInt64, locale: Locale) {
        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 0.10, repeating: 0.10, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            self?.tickWatchdog(sessionGen: sessionGen, locale: locale)
        }
        lock.withLock {
            guard _running, _sessionGen == sessionGen else {
                timer.cancel()
                return
            }
            _watchdogTimer?.cancel()
            _watchdogTimer = timer
        }
        timer.resume()
    }

    @available(macOS 26.0, *)
    private func tickWatchdog(sessionGen: UInt64, locale: Locale) {
        let now = CFAbsoluteTimeGetCurrent()
        let commitJob: (handle: UtteranceHandle, utteranceId: UInt64)? = lock.withLock {
            guard _running, _sessionGen == sessionGen, !_isRotating,
                  let handle = _utteranceBox as? UtteranceHandle else { return nil }
            let combined = [_committedText, _volatileText].filter { !$0.isEmpty }.joined(separator: " ")
            guard !combined.isEmpty else { return nil }

            let quietVoice = _lastVoiceEnergyTime > 0 ? max(0, now - _lastVoiceEnergyTime) : 0
            let quietText = _lastTextChangeTime > 0 ? max(0, now - _lastTextChangeTime) : 0
            let maxAgeExceeded = _utteranceStartedAt > 0 && (now - _utteranceStartedAt) >= 14.0

            let shouldCommit = maxAgeExceeded || VoicePilotEndpointingPolicy.shouldCommit(
                transcript: combined,
                speechDetected: _speechDetected,
                rmsActive: _rmsActive,
                quietSinceVoice: quietVoice,
                quietSinceText: quietText
            )
            guard shouldCommit else { return nil }
            _isRotating = true
            _pendingRotationBuffers.removeAll(keepingCapacity: true)
            return (handle, _utteranceId)
        }

        guard let job = commitJob else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.finalizeAndRotate(
                sessionGen: sessionGen,
                completedHandle: job.handle,
                completedUtteranceId: job.utteranceId,
                locale: locale
            )
        }
    }

    @available(macOS 26.0, *)
    private func finalizeAndRotate(
        sessionGen: UInt64,
        completedHandle: UtteranceHandle,
        completedUtteranceId: UInt64,
        locale: Locale
    ) async {
        // 1. Flush the utterance's SpeechAnalyzer so the final word finishes decoding cleanly!
        await completedHandle.finishAndFinalize(timeoutNs: 380_000_000)

        let (finalText, vocab, nextUttId, hintFmt): (String, [String], UInt64, AVAudioFormat?) = lock.withLock {
            guard _running, _sessionGen == sessionGen else { return ("", [], 0, nil) }
            let text = [_committedText, _volatileText].filter { !$0.isEmpty }.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _utteranceId &+= 1
            resetCurrentUtteranceStateLocked(now: CFAbsoluteTimeGetCurrent())
            return (text, _vocabulary, _utteranceId, _targetFormat)
        }

        // 2. Emit finalized utterance EXACTLY ONCE
        if !finalText.isEmpty && finalText.rangeOfCharacter(from: .alphanumerics) != nil {
            DispatchQueue.main.async { [weak self] in
                self?.onPartialTranscript?(completedUtteranceId, "")
                self?.onCommitTranscript?(completedUtteranceId, finalText)
            }
        }

        guard isSessionCurrent(sessionGen), nextUttId > 0 else { return }

        // 3. Spin up fresh utterance analyzer (reusing warm .lingering Neural Engine model) & replay buffered frames
        guard let (nextHandle, _) = await createUtteranceAnalyzer(
            sessionGen: sessionGen,
            utteranceId: nextUttId,
            locale: locale,
            vocabulary: vocab,
            hintFormat: hintFmt
        ) else {
            failSession(sessionGen: sessionGen, message: "SpeechAnalyzer failed to re-arm")
            return
        }

        // Drain all pre-roll rotation buffers in strict FIFO order WHILE `_isRotating` stays `true`
        // (so live tap callbacks keep appending to `_pendingRotationBuffers` rather than racing ahead
        // of older pre-roll buffers!), then flip `_utteranceBox = nextHandle; _isRotating = false`
        // atomically once the pending queue is empty.
        while true {
            let step: (active: Bool, batch: [AVAudioPCMBuffer]) = lock.withLock {
                guard _running, _sessionGen == sessionGen else { return (false, []) }
                if _pendingRotationBuffers.isEmpty {
                    _utteranceBox = nextHandle
                    _isRotating = false
                    return (true, [])
                }
                let copy = _pendingRotationBuffers
                _pendingRotationBuffers.removeAll(keepingCapacity: true)
                return (true, copy)
            }
            if !step.active {
                nextHandle.cancelImmediately()
                return
            }
            if step.batch.isEmpty {
                return
            }
            for b in step.batch {
                nextHandle.yield(b)
            }
        }
    }

    // MARK: - Helpers

    private func isSessionCurrent(_ sessionGen: UInt64) -> Bool {
        lock.withLock { _running && _sessionGen == sessionGen }
    }

    private func resetCurrentUtteranceStateLocked(now: CFAbsoluteTime) {
        _committedText = ""
        _volatileText = ""
        _lastEmittedPartial = ""
        _speechDetected = false
        _lastVoiceEnergyTime = now
        _lastTextChangeTime = now
        _utteranceStartedAt = 0
    }

    private func failSession(sessionGen: UInt64, message: String) {
        let shouldNotify: Bool = lock.withLock {
            guard _running, _sessionGen == sessionGen else { return false }
            return true
        }
        guard shouldNotify else { return }
        stop()
        DispatchQueue.main.async { [weak self] in
            self?.onError?(message)
        }
    }

    private func emitAudioLevel(_ level: Float) {
        DispatchQueue.main.async { [weak self] in
            self?.onAudioLevel?(level)
        }
    }

    // MARK: - Real-Time Production Stream Verification (No Hardware Mic Required)

    /// Feeds a real spoken WAV file in real-time 60ms PCM frames through the EXACT SAME
    /// `handleAudioTapBuffer` -> adaptive RMS VAD -> Apple `SpeechAnalyzer` -> `VoicePilotEndpointingPolicy`
    /// -> `finalizeAndRotate` pipeline used in live Pilot Mode.
    @available(macOS 26.0, *)
    func runVerificationWAVStream(url: URL, vocabulary: [String]) async -> Bool {
        guard SpeechTranscriber.isAvailable else { return false }
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        let srcFmt = file.processingFormat
        guard let monoFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: srcFmt.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return false }

        let gen: UInt64 = lock.withLock {
            _running = true
            _sessionGen &+= 1
            _utteranceId &+= 1
            _vocabulary = vocabulary
            _isRotating = true
            _didEmitCaptureReady = false
            _adaptiveNoiseFloor = 0.008
            _smoothedLevel = 0
            _rmsActive = false
            _pendingRotationBuffers.removeAll(keepingCapacity: true)
            resetCurrentUtteranceStateLocked(now: CFAbsoluteTimeGetCurrent())
            return _sessionGen
        }

        let locale: Locale
        if let enUS = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) {
            locale = enUS
        } else if let cur = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
            locale = cur
        } else {
            stop()
            return false
        }

        let firstUtt = lock.withLock { _utteranceId }
        guard let (handle, targetFmt) = await createUtteranceAnalyzer(
            sessionGen: gen,
            utteranceId: firstUtt,
            locale: locale,
            vocabulary: vocabulary,
            hintFormat: nil
        ) else {
            stop()
            return false
        }

        let fmtBox = PilotSendableBox(value: targetFmt)
        let monoBox = PilotSendableBox(value: monoFmt)
        let wavConverterBox = PilotSendableBox(value: (monoFmt == targetFmt) ? nil : AVAudioConverter(from: monoFmt, to: targetFmt))
        lock.withLock {
            _utteranceBox = handle
            _targetFormat = targetFmt
            _isRotating = false
            resetCurrentUtteranceStateLocked(now: CFAbsoluteTimeGetCurrent())
        }
        startWatchdog(sessionGen: gen, locale: locale)

        // Feed real-time 60ms chunks (plus 1.8s trailing silence so the final utterance commits via the real watchdog!)
        let chunkFrames = AVAudioFrameCount(max(512, Int(srcFmt.sampleRate * 0.06)))
        let srcToMono = (srcFmt == monoFmt) ? nil : AVAudioConverter(from: srcFmt, to: monoFmt)

        while file.framePosition < file.length {
            let rem = AVAudioFrameCount(min(Int64(chunkFrames), file.length - file.framePosition))
            guard let rawBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: rem) else { break }
            do { try file.read(into: rawBuf, frameCount: rem) } catch { break }
            if rawBuf.frameLength == 0 { break }

            let monoBuf: AVAudioPCMBuffer
            if let conv = srcToMono,
               let out = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: rawBuf.frameLength + 32) {
                var err: NSError?
                var done = false
                let rawBox = PilotSendableBox(value: rawBuf)
                conv.convert(to: out, error: &err) { _, st in
                    if done { st.pointee = .noDataNow; return nil }
                    done = true; st.pointee = .haveData; return rawBox.value
                }
                monoBuf = out
            } else {
                monoBuf = rawBuf
            }
            let bufBox = PilotSendableBox(value: monoBuf)
            audioQueue.sync {
                self.handleAudioTapBuffer(
                    bufBox.value,
                    sessionGen: gen,
                    monoFormat: monoBox.value,
                    targetFormat: fmtBox.value,
                    converter: wavConverterBox.value
                )
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // Feed 1.8s of quiet frames so the real watchdog commits the final utterance naturally
        for _ in 0..<30 {
            if let sil = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: chunkFrames) {
                sil.frameLength = chunkFrames
                let silBox = PilotSendableBox(value: sil)
                audioQueue.sync {
                    self.handleAudioTapBuffer(
                        silBox.value,
                        sessionGen: gen,
                        monoFormat: monoBox.value,
                        targetFormat: fmtBox.value,
                        converter: wavConverterBox.value
                    )
                }
            }
            try? await Task.sleep(nanoseconds: 60_000_000)
        }

        // Brief drain for final rotation callback to deliver on MainActor
        try? await Task.sleep(nanoseconds: 500_000_000)
        stop()
        return true
    }
}
