import AVFoundation
import Foundation
import SuperspaceCore

// MARK: - Zero-Dependency Streaming Voice Output Engine (`AVAudioEngine` + `AVAudioPlayerNode`)
//
// Consumes chunked 24kHz mono signed 16-bit LE PCM frames from the Mac Studio host's
// `POST /api/tts/stream` endpoint and plays them cleanly with:
// - Tiny ~80ms initial jitter buffer so playback is glitch-free over Tailscale
// - Smooth 25ms fade-out on barge-in (`stop()`) in <10ms perceived latency
// - Immediate HTTP task cancellation so Mac Studio halts MLX GPU synthesis instantly
// - 60Hz output RMS metering to pulse the Liquid Glass Pearl Orb calmly while speaking

final class VoiceOutputEngine: @unchecked Sendable {
    struct SpeechSequenceItem: Sendable {
        let text: String
        let cue: LivingOrbSpeechCue?
        let sanitize: Bool
    }

    private let lock = NSLock()
    private let audioQueue = DispatchQueue(label: "dev.superspace.voice-output", qos: .userInitiated)

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var currentSampleRate: Double = 24_000
    private var activeHandle: SuperspaceClient.TTSStreamHandle?
    private var generation: UInt64 = 0
    private var activeEntryId: String?
    private var isSpeakingFlag: Bool = false
    private var hasStartedPlaying: Bool = false
    private var receivedAnyAudio: Bool = false
    private var streamCompleted: Bool = false
    private var scheduledBuffers: Int = 0
    private var pendingPCMBytes = Data()
    private var leftoverByte: UInt8?
    private var activeCompletion: (@MainActor @Sendable (Bool) -> Void)?

    // Multi-segment audio-synced cue sequence state (protected by `lock`)
    private var sequenceItems: [SpeechSequenceItem] = []
    private var sequenceIndex: Int = 0
    private var sequenceVoice: VoiceReplyPersona = .ari
    private weak var sequenceClient: SuperspaceClient?
    private var onSequenceItemStart: (@MainActor @Sendable (Int, SpeechSequenceItem) -> Void)?
    private var itemPlaybackNotified: Bool = false

    // 1-ahead PCM prefetch buffer for gapless segment handoffs (protected by `lock`)
    private var prefetchIndex: Int? = nil
    private var prefetchHandle: SuperspaceClient.TTSStreamHandle? = nil
    private var prefetchPCM = Data()
    private var prefetchSampleRate: Double = 24_000
    private var prefetchCompleted: Bool = false
    private var prefetchFailed: Bool = false
    private var prefetchSpokenText: String? = nil

    // ~160ms jitter buffer at 24kHz s16le (24000 * 2 * 0.16 = 7680 bytes) prevents chunk underruns over Tailscale
    private let minPrebufferBytes = 7_680
    // Per-persona playback rate: Jarvis keeps a subtle 1.08x lift; Ari plays at natural 1.0x with time-pitch bypassed
    private var activePlaybackRate: Float = 1.0

    private static func playbackRate(for voice: VoiceReplyPersona) -> Float {
        switch voice {
        case .jarvis: return 1.08
        default: return 1.0
        }
    }

    var onSpeakingStateChanged: ((_ isSpeaking: Bool, _ entryId: String?, _ spokenText: String?) -> Void)?
    var onSpokenTextResolved: ((String) -> Void)?
    var onAudioLevel: ((Float) -> Void)?
    var onStatusNote: ((String) -> Void)?

    var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isSpeakingFlag
    }

    deinit {
        stop(fadeMs: 0)
    }

    /// Streams and plays spoken audio from the Superspace host for `text`.
    /// Cancels any currently playing speech cleanly before starting.
    /// Calls `completion(true)` ONLY if audio actually streamed and completed without error.
    func speak(
        text: String,
        entryId: String?,
        voice: VoiceReplyPersona,
        sanitize: Bool = true,
        summaryMode: Bool,
        using client: SuperspaceClient,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if let completion {
                Task { @MainActor in completion(false) }
            }
            return
        }

        // Interrupt any prior speech immediately
        stop(fadeMs: 0)

        let rate = Self.playbackRate(for: voice)
        let gen: UInt64 = lock.withLock {
            generation &+= 1
            activeEntryId = entryId
            activePlaybackRate = rate
            isSpeakingFlag = true
            hasStartedPlaying = false
            receivedAnyAudio = false
            streamCompleted = false
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: true)
            leftoverByte = nil
            activeCompletion = completion
            clearSequenceStateLocked()
            return generation
        }

        let stateCallback = onSpeakingStateChanged
        DispatchQueue.main.async {
            // Pass nil spokenText initially until host returns exact `X-Superspace-TTS-Spoken`
            stateCallback?(true, entryId, sanitize ? nil : trimmed)
        }

        let handle = client.streamTTS(
            text: trimmed,
            voice: voice,
            language: "auto",
            sanitize: sanitize,
            summaryMode: summaryMode,
            maxSentences: summaryMode ? 3 : nil,
            onSpokenText: { [weak self] actualSpoken in
                guard let self else { return }
                let isCurrent = self.lock.withLock { self.generation == gen && self.isSpeakingFlag }
                guard isCurrent else { return }
                let cb = self.onSpokenTextResolved
                DispatchQueue.main.async {
                    cb?(actualSpoken)
                }
            },
            onPCMChunk: { [weak self] data, sampleRate in
                self?.enqueuePCMChunk(data, sampleRate: Double(sampleRate), generation: gen)
            },
            onComplete: { [weak self] error in
                self?.handleStreamCompleted(error: error, generation: gen)
            }
        )

        lock.withLock {
            if generation == gen {
                activeHandle = handle
            } else {
                handle.cancel()
            }
        }
    }

    /// Streams and plays an ordered sequence of `(text, cue)` segments with 1-ahead PCM prefetching
    /// and exact playback-locked `onItemStart` callbacks fired the millisecond each segment's audio
    /// begins playing out of `AVAudioPlayerNode`.
    func speakSequence(
        items: [SpeechSequenceItem],
        entryId: String?,
        voice: VoiceReplyPersona,
        using client: SuperspaceClient,
        onItemStart: (@MainActor @Sendable (_ index: Int, _ item: SpeechSequenceItem) -> Void)? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let validItems = items.compactMap { item -> SpeechSequenceItem? in
            let cleaned = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return SpeechSequenceItem(text: cleaned, cue: item.cue, sanitize: item.sanitize)
        }
        guard !validItems.isEmpty else {
            if let completion {
                Task { @MainActor in completion(false) }
            }
            return
        }

        stop(fadeMs: 0)

        let rate = Self.playbackRate(for: voice)
        let gen: UInt64 = lock.withLock {
            generation &+= 1
            activeEntryId = entryId
            activePlaybackRate = rate
            isSpeakingFlag = true
            hasStartedPlaying = false
            receivedAnyAudio = false
            streamCompleted = false
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: true)
            leftoverByte = nil
            activeCompletion = completion
            clearSequenceStateLocked()
            sequenceItems = validItems
            sequenceIndex = 0
            sequenceVoice = voice
            sequenceClient = client
            onSequenceItemStart = onItemStart
            itemPlaybackNotified = false
            return generation
        }

        let stateCallback = onSpeakingStateChanged
        let firstText = validItems[0].text
        DispatchQueue.main.async {
            stateCallback?(true, entryId, firstText)
        }

        beginSequenceItem(index: 0, generation: gen)
    }

    private func clearSequenceStateLocked() {
        sequenceItems.removeAll(keepingCapacity: false)
        sequenceIndex = 0
        sequenceClient = nil
        onSequenceItemStart = nil
        itemPlaybackNotified = false
        prefetchIndex = nil
        prefetchHandle?.cancel()
        prefetchHandle = nil
        prefetchPCM.removeAll(keepingCapacity: false)
        prefetchSampleRate = 24_000
        prefetchCompleted = false
        prefetchFailed = false
        prefetchSpokenText = nil
    }

    private func beginSequenceItem(index idx: Int, generation gen: UInt64) {
        enum LaunchMode {
            case finish
            case useCompletedPrefetch(pcm: Data, sampleRate: Double, spoken: String?)
            case promoteInFlightPrefetch(pcmSoFar: Data, sampleRate: Double, spoken: String?)
            case skipFailedPrefetch
            case startFresh(item: SpeechSequenceItem, voice: VoiceReplyPersona, client: SuperspaceClient)
        }

        let launch: LaunchMode = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return .finish }
            guard idx < sequenceItems.count else { return .finish }
            sequenceIndex = idx
            hasStartedPlaying = false
            streamCompleted = false
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: true)
            leftoverByte = nil
            itemPlaybackNotified = false

            if prefetchIndex == idx {
                let pcm = prefetchPCM
                let sr = prefetchSampleRate
                let spoken = prefetchSpokenText
                let done = prefetchCompleted
                let failed = prefetchFailed
                let handle = prefetchHandle
                prefetchIndex = nil
                prefetchHandle = nil
                prefetchPCM.removeAll(keepingCapacity: false)
                prefetchCompleted = false
                prefetchFailed = false
                prefetchSpokenText = nil

                if failed {
                    return .skipFailedPrefetch
                }
                if done {
                    activeHandle = nil
                    streamCompleted = true
                    return pcm.isEmpty ? .skipFailedPrefetch : .useCompletedPrefetch(pcm: pcm, sampleRate: sr, spoken: spoken)
                }
                // Still streaming in background: seamlessly promote to active stream!
                activeHandle = handle
                return .promoteInFlightPrefetch(pcmSoFar: pcm, sampleRate: sr, spoken: spoken)
            }

            guard let client = sequenceClient else { return .finish }
            return .startFresh(item: sequenceItems[idx], voice: sequenceVoice, client: client)
        }

        switch launch {
        case .finish:
            audioQueue.async { [weak self] in
                self?.finishIfDone(generation: gen)
            }

        case .skipFailedPrefetch:
            beginSequenceItem(index: idx + 1, generation: gen)

        case .useCompletedPrefetch(let pcm, let sr, let spoken):
            if let spoken, !spoken.isEmpty {
                let cb = onSpokenTextResolved
                DispatchQueue.main.async { cb?(spoken) }
            }
            // Start prefetching idx + 1 immediately while idx plays!
            startPrefetchIfNeeded(nextIndex: idx + 1, generation: gen)
            audioQueue.async { [weak self] in
                guard let self else { return }
                let stillOK: Bool = self.lock.withLock {
                    guard self.generation == gen, self.isSpeakingFlag, self.sequenceIndex == idx else { return false }
                    self.hasStartedPlaying = true
                    return true
                }
                guard stillOK else { return }
                self.schedulePCMDataOnAudioQueue(pcm, sampleRate: sr, startPlayback: true, generation: gen)
            }

        case .promoteInFlightPrefetch(let pcmSoFar, let sr, let spoken):
            if let spoken, !spoken.isEmpty {
                let cb = onSpokenTextResolved
                DispatchQueue.main.async { cb?(spoken) }
            }
            if !pcmSoFar.isEmpty {
                enqueuePCMChunk(pcmSoFar, sampleRate: sr, generation: gen)
            }

        case .startFresh(let item, let voice, let client):
            let handle = client.streamTTS(
                text: item.text,
                voice: voice,
                language: "auto",
                sanitize: item.sanitize,
                summaryMode: false,
                maxSentences: nil,
                onSpokenText: { [weak self] actualSpoken in
                    guard let self else { return }
                    let isCurrent = self.lock.withLock {
                        self.generation == gen && self.isSpeakingFlag && self.sequenceIndex == idx
                    }
                    guard isCurrent else { return }
                    let cb = self.onSpokenTextResolved
                    DispatchQueue.main.async { cb?(actualSpoken) }
                },
                onPCMChunk: { [weak self] data, sampleRate in
                    guard let self else { return }
                    let isCurrent = self.lock.withLock {
                        self.generation == gen && self.isSpeakingFlag && self.sequenceIndex == idx
                    }
                    guard isCurrent else { return }
                    self.enqueuePCMChunk(data, sampleRate: Double(sampleRate), generation: gen)
                },
                onComplete: { [weak self] error in
                    guard let self else { return }
                    let isCurrent = self.lock.withLock {
                        self.generation == gen && self.isSpeakingFlag && self.sequenceIndex == idx
                    }
                    guard isCurrent else { return }
                    self.handleStreamCompleted(error: error, generation: gen)
                }
            )
            lock.withLock {
                if generation == gen && isSpeakingFlag && sequenceIndex == idx {
                    activeHandle = handle
                } else {
                    handle.cancel()
                }
            }
        }
    }

    private func startPrefetchIfNeeded(nextIndex idx: Int, generation gen: UInt64) {
        let req: (item: SpeechSequenceItem, voice: VoiceReplyPersona, client: SuperspaceClient)? = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return nil }
            guard idx < sequenceItems.count, prefetchIndex != idx, let client = sequenceClient else { return nil }
            prefetchHandle?.cancel()
            prefetchHandle = nil
            prefetchIndex = idx
            prefetchPCM.removeAll(keepingCapacity: true)
            prefetchSampleRate = 24_000
            prefetchCompleted = false
            prefetchFailed = false
            prefetchSpokenText = nil
            return (sequenceItems[idx], sequenceVoice, client)
        }
        guard let req else { return }

        let handle = req.client.streamTTS(
            text: req.item.text,
            voice: req.voice,
            language: "auto",
            sanitize: req.item.sanitize,
            summaryMode: false,
            maxSentences: nil,
            onSpokenText: { [weak self] actualSpoken in
                guard let self else { return }
                let promoted: Bool = self.lock.withLock {
                    guard self.generation == gen, self.isSpeakingFlag else { return false }
                    if self.prefetchIndex == idx {
                        self.prefetchSpokenText = actualSpoken
                        return false
                    }
                    return self.sequenceIndex == idx
                }
                if promoted {
                    let cb = self.onSpokenTextResolved
                    DispatchQueue.main.async { cb?(actualSpoken) }
                }
            },
            onPCMChunk: { [weak self] data, sampleRate in
                guard let self else { return }
                let promoted: Bool = self.lock.withLock {
                    guard self.generation == gen, self.isSpeakingFlag else { return false }
                    if self.prefetchIndex == idx {
                        self.prefetchSampleRate = Double(sampleRate)
                        self.prefetchPCM.append(data)
                        return false
                    }
                    return self.sequenceIndex == idx
                }
                if promoted {
                    self.enqueuePCMChunk(data, sampleRate: Double(sampleRate), generation: gen)
                }
            },
            onComplete: { [weak self] error in
                guard let self else { return }
                let promoted: Bool = self.lock.withLock {
                    guard self.generation == gen, self.isSpeakingFlag else { return false }
                    if self.prefetchIndex == idx {
                        self.prefetchCompleted = true
                        self.prefetchFailed = (error != nil)
                        self.prefetchHandle = nil
                        return false
                    }
                    return self.sequenceIndex == idx
                }
                if promoted {
                    self.handleStreamCompleted(error: error, generation: gen)
                }
            }
        )

        lock.withLock {
            if generation == gen && isSpeakingFlag && prefetchIndex == idx {
                prefetchHandle = handle
            } else if generation == gen && isSpeakingFlag && sequenceIndex == idx && activeHandle == nil {
                activeHandle = handle
            } else {
                handle.cancel()
            }
        }
    }

    /// Immediately stops playback with an optional brief fade-out (default 25ms for click-free barge-in)
    /// and cancels the upstream HTTP request so Mac Studio halts MLX GPU synthesis.
    func stop(fadeMs: Int = 25) {
        let (handleToCancel, prefetchToCancel, wasSpeaking, nodeToStop, engToStop, pendingComp): (
            SuperspaceClient.TTSStreamHandle?,
            SuperspaceClient.TTSStreamHandle?,
            Bool,
            AVAudioPlayerNode?,
            AVAudioEngine?,
            (@MainActor @Sendable (Bool) -> Void)?
        ) = lock.withLock {
            generation &+= 1
            let h = activeHandle
            activeHandle = nil
            let ph = prefetchHandle
            prefetchHandle = nil
            clearSequenceStateLocked()
            let was = isSpeakingFlag
            isSpeakingFlag = false
            activeEntryId = nil
            hasStartedPlaying = false
            receivedAnyAudio = false
            streamCompleted = true
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: false)
            leftoverByte = nil
            let comp = activeCompletion
            activeCompletion = nil
            return (h, ph, was, playerNode, engine, comp)
        }

        handleToCancel?.cancel()
        prefetchToCancel?.cancel()

        if let node = nodeToStop {
            audioQueue.async {
                if fadeMs > 0 && node.isPlaying {
                    let steps = 5
                    let startVol = node.volume
                    let stepUs = UInt32(max(1, (fadeMs * 1000) / steps))
                    for step in 1...steps {
                        node.volume = startVol * Float(steps - step) / Float(steps)
                        usleep(stepUs)
                    }
                }
                node.stop()
                node.reset()
                node.volume = 1.0
                if let eng = engToStop, eng.isRunning {
                    eng.pause()
                }
            }
        }

        if let pendingComp {
            Task { @MainActor in
                pendingComp(false)
            }
        }
        if wasSpeaking {
            let stateCallback = onSpeakingStateChanged
            let levelCallback = onAudioLevel
            DispatchQueue.main.async {
                levelCallback?(0.0)
                stateCallback?(false, nil, nil)
            }
        }
    }

    private func enqueuePCMChunk(_ data: Data, sampleRate: Double, generation gen: UInt64) {
        audioQueue.async { [weak self] in
            guard let self else { return }

            let (shouldProceed, chunkToSchedule, shouldStartPlayback): (Bool, Data?, Bool) = self.lock.withLock {
                guard self.generation == gen, self.isSpeakingFlag else {
                    return (false, nil, false)
                }

                // Re-align odd-byte boundary across TCP packet splits
                var aligned = Data()
                if let carry = self.leftoverByte {
                    aligned.append(carry)
                    self.leftoverByte = nil
                }
                aligned.append(data)
                if aligned.count % 2 == 1 {
                    self.leftoverByte = aligned.removeLast()
                }
                guard !aligned.isEmpty else {
                    return (true, nil, false)
                }

                if !self.hasStartedPlaying {
                    self.pendingPCMBytes.append(aligned)
                    if self.pendingPCMBytes.count >= self.minPrebufferBytes {
                        let flush = self.pendingPCMBytes
                        self.pendingPCMBytes.removeAll(keepingCapacity: true)
                        self.hasStartedPlaying = true
                        return (true, flush, true)
                    }
                    return (true, nil, false)
                }

                return (true, aligned, false)
            }

            guard shouldProceed, let pcmData = chunkToSchedule, !pcmData.isEmpty else { return }
            self.schedulePCMDataOnAudioQueue(pcmData, sampleRate: sampleRate, startPlayback: shouldStartPlayback, generation: gen)
        }
    }

    private func handleStreamCompleted(error: Error?, generation gen: UInt64) {
        audioQueue.async { [weak self] in
            guard let self else { return }

            if let error {
                let (isCurrent, nextSeqIdx): (Bool, Int?) = self.lock.withLock {
                    guard self.generation == gen else { return (false, nil) }
                    if !self.sequenceItems.isEmpty && self.sequenceIndex + 1 < self.sequenceItems.count {
                        return (true, self.sequenceIndex + 1)
                    }
                    return (true, nil)
                }
                if isCurrent {
                    if let nextIdx = nextSeqIdx {
                        self.beginSequenceItem(index: nextIdx, generation: gen)
                        return
                    }
                    let msg = error.localizedDescription
                    let noteCb = self.onStatusNote
                    DispatchQueue.main.async {
                        noteCb?("Voice reply: \(msg)")
                    }
                    self.stop(fadeMs: 10)
                }
                return
            }

            let (isCurrent, remainingBytes, sampleRate, activeBufs, nextPrefetchIdx): (Bool, Data?, Double, Int, Int?) = self.lock.withLock {
                guard self.generation == gen else { return (false, nil, 24_000, 0, nil) }
                self.streamCompleted = true
                let rem = self.pendingPCMBytes.isEmpty ? nil : self.pendingPCMBytes
                self.pendingPCMBytes.removeAll(keepingCapacity: false)
                if rem != nil && !self.hasStartedPlaying {
                    self.hasStartedPlaying = true
                }
                let nextIdx: Int? = (!self.sequenceItems.isEmpty && self.sequenceIndex + 1 < self.sequenceItems.count)
                    ? (self.sequenceIndex + 1)
                    : nil
                return (true, rem, self.currentSampleRate, self.scheduledBuffers, nextIdx)
            }
            guard isCurrent else { return }

            // Start prefetching the next segment while the current segment's buffered audio finishes playing!
            if let nextIdx = nextPrefetchIdx {
                self.startPrefetchIfNeeded(nextIndex: nextIdx, generation: gen)
            }

            if let rem = remainingBytes, !rem.isEmpty {
                self.schedulePCMDataOnAudioQueue(rem, sampleRate: sampleRate, startPlayback: true, generation: gen)
            } else if activeBufs == 0 {
                self.advanceSequenceOrFinishOnAudioQueue(generation: gen)
            }
        }
    }

    private func schedulePCMDataOnAudioQueue(
        _ pcmData: Data,
        sampleRate: Double,
        startPlayback: Bool,
        generation gen: UInt64
    ) {
        guard ensureAudioGraph(sampleRate: sampleRate),
              let node = lock.withLock({ playerNode }) else {
            stop(fadeMs: 0)
            return
        }

        let frameCount = pcmData.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        var sumSq: Float = 0
        if let dst = buffer.floatChannelData?[0] {
            pcmData.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in 0..<frameCount {
                    let sample = Float(Int16(littleEndian: src[i])) / 32768.0
                    dst[i] = sample
                    sumSq += sample * sample
                }
            }
        }
        let rms = sqrt(sumSq / Float(max(1, frameCount)))
        let normalizedLevel = min(1.0 as Float, rms * 3.8)

        let (stillCurrent, itemNotification): (Bool, (Int, SpeechSequenceItem, (@MainActor @Sendable (Int, SpeechSequenceItem) -> Void)?)?) = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return (false, nil) }
            receivedAnyAudio = true
            scheduledBuffers += 1
            var notify: (Int, SpeechSequenceItem, (@MainActor @Sendable (Int, SpeechSequenceItem) -> Void)?)? = nil
            if !sequenceItems.isEmpty && !itemPlaybackNotified && sequenceIndex < sequenceItems.count {
                itemPlaybackNotified = true
                notify = (sequenceIndex, sequenceItems[sequenceIndex], onSequenceItemStart)
            }
            return (true, notify)
        }
        guard stillCurrent else { return }

        if let (idx, item, itemStartCb) = itemNotification {
            let spokenCb = onSpokenTextResolved
            Task { @MainActor in
                spokenCb?(item.text)
                itemStartCb?(idx, item)
            }
        }

        if let levelCb = onAudioLevel {
            DispatchQueue.main.async {
                levelCb(normalizedLevel)
            }
        }

        node.scheduleBuffer(buffer) { [weak self] in
            self?.audioQueue.async {
                guard let self else { return }
                let shouldAdvance: Bool = self.lock.withLock {
                    guard self.generation == gen else { return false }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    return self.streamCompleted && self.scheduledBuffers == 0
                }
                if shouldAdvance {
                    self.advanceSequenceOrFinishOnAudioQueue(generation: gen)
                }
            }
        }

        if startPlayback || !node.isPlaying {
            node.volume = 1.0
            node.play()
        }
    }

    private func ensureAudioGraph(sampleRate: Double) -> Bool {
        let (needsRebuild, targetRate): (Bool, Float) = lock.withLock {
            (engine == nil || playerNode == nil || abs(currentSampleRate - sampleRate) > 1.0, activePlaybackRate)
        }
        if needsRebuild {
            if let old = lock.withLock({ engine }) {
                old.stop()
            }
            let newEngine = AVAudioEngine()
            let newPlayer = AVAudioPlayerNode()
            let newTimePitch = AVAudioUnitTimePitch()
            newTimePitch.rate = targetRate
            newTimePitch.pitch = 0
            newTimePitch.bypass = abs(targetRate - 1.0) < 0.001
            newEngine.attach(newPlayer)
            newEngine.attach(newTimePitch)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
                return false
            }
            newEngine.connect(newPlayer, to: newTimePitch, format: format)
            newEngine.connect(newTimePitch, to: newEngine.mainMixerNode, format: format)
            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                return false
            }
            lock.withLock {
                engine = newEngine
                playerNode = newPlayer
                timePitchNode = newTimePitch
                currentSampleRate = sampleRate
            }
            return true
        }
        if let tp = lock.withLock({ timePitchNode }) {
            tp.rate = targetRate
            tp.bypass = abs(targetRate - 1.0) < 0.001
        }
        if let eng = lock.withLock({ engine }), !eng.isRunning {
            do {
                try eng.start()
            } catch {
                return false
            }
        }
        return true
    }

    private func advanceSequenceOrFinishOnAudioQueue(generation gen: UInt64) {
        let nextIdx: Int? = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return nil }
            if !sequenceItems.isEmpty && sequenceIndex + 1 < sequenceItems.count {
                return sequenceIndex + 1
            }
            return nil
        }
        if let nextIdx {
            // Brief 110ms natural conversational pause between mode/emote beats (keeping engine warm!)
            audioQueue.asyncAfter(deadline: .now() + 0.11) { [weak self] in
                self?.beginSequenceItem(index: nextIdx, generation: gen)
            }
            return
        }
        finishIfDone(generation: gen)
    }

    private func finishIfDone(generation gen: UInt64) {
        let (didFinish, hadAudio, comp): (Bool, Bool, (@MainActor @Sendable (Bool) -> Void)?) = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return (false, false, nil) }
            isSpeakingFlag = false
            activeEntryId = nil
            activeHandle = nil
            clearSequenceStateLocked()
            hasStartedPlaying = false
            let audio = receivedAnyAudio
            receivedAnyAudio = false
            let c = activeCompletion
            activeCompletion = nil
            return (true, audio, c)
        }
        guard didFinish else { return }

        if let eng = lock.withLock({ engine }), eng.isRunning {
            eng.pause()
        }

        let stateCb = onSpeakingStateChanged
        let levelCb = onAudioLevel
        Task { @MainActor in
            levelCb?(0.0)
            stateCb?(false, nil, nil)
            comp?(hadAudio)
        }
    }
}
