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
    // Serializes audio-graph access (`ensurePlaybackNode`/`scheduleBuffer`/`play`) against
    // `handleSharedEngineWillTeardown()` so capture teardown can never race with playback scheduling.
    private let playerGraphLock = NSLock()
    private let audioQueue = DispatchQueue(label: "dev.superspace.voice-output", qos: .userInitiated)
    private let volumeRampQueue = DispatchQueue(label: "dev.superspace.voice-volume-ramp", qos: .userInteractive)
    private var volumeRampGen: UInt64 = 0

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var currentSampleRate: Double = 24_000
    // Shared full-duplex Hardware AEC playback nodes (owned by RealtimeVoiceEngine when active)
    var sharedAECNodesProvider: (() -> RealtimeVoiceEngine.SharedAECPlaybackNodes?)?
    private var activeSharedNodes: RealtimeVoiceEngine.SharedAECPlaybackNodes? = nil
    private var usingSharedAECEngine: Bool = false
    private var playbackEngineLockedForGeneration: Bool = false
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

    // ~160ms jitter buffer at 24kHz s16le (24000 * 2 * 0.16 = 7680 bytes) prevents Tailscale Wi-Fi underruns/crackles
    private let minPrebufferBytes = 7_680
    // Coalesce subsequent streaming TCP packets into >=60ms buffers (2880 bytes @ 24kHz s16le) so AVAudioPlayerNode
    // never starves or glitches its resampler on tiny 1-3ms network fragments.
    private let minStreamingChunkBytes = 2_880
    // Per-persona playback rate: Jarvis keeps a subtle 1.08x lift; Ari plays at natural 1.0x with time-pitch bypassed
    private var activePlaybackRate: Float = 1.0
    private var isAcousticSoftDucked: Bool = false

    private static func playbackRate(for voice: VoiceReplyPersona) -> Float {
        switch voice {
        case .jarvis: return 1.08
        default: return 1.0
        }
    }

    var onSpeakingStateChanged: ((_ isSpeaking: Bool, _ entryId: String?, _ spokenText: String?) -> Void)?
    /// Invoked immediately (thread-safe) whenever VoiceOutputEngine commits to or detaches from
    /// `RealtimeVoiceEngine`'s shared Hardware AEC playback nodes (`true` = AEC reference active; `false` = standalone/bypassing AEC).
    var onPlaybackAECModeChanged: ((Bool) -> Void)?
    var onSpokenTextResolved: ((String) -> Void)?
    var onAudioLevel: ((Float) -> Void)?
    var onStatusNote: ((String) -> Void)?

    var isSpeaking: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isSpeakingFlag
    }

    /// True when the active (or immediately pending) TTS stream is routed through `RealtimeVoiceEngine`'s
    /// shared Hardware AEC playback graph so CoreAudio VoiceProcessingIO cancels Ari's speaker output.
    var isUsingSharedAECEngine: Bool {
        lock.withLock { usingSharedAECEngine }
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
        // Stay conservatively `usingSharedAECEngine = false` until `ensurePlaybackNodeLocked` actually locks onto
        // `shared.playerNode`, so standalone fallbacks never prematurely reopen capture during a prior tail!
        let gen: UInt64 = lock.withLock {
            generation &+= 1
            activeEntryId = entryId
            activePlaybackRate = rate
            playbackEngineLockedForGeneration = false
            usingSharedAECEngine = false
            isAcousticSoftDucked = false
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
        onPlaybackAECModeChanged?(false)

        let stateCallback = onSpeakingStateChanged
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.generation == gen && self.isSpeakingFlag }) else { return }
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
            playbackEngineLockedForGeneration = false
            usingSharedAECEngine = false
            isAcousticSoftDucked = false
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
        onPlaybackAECModeChanged?(false)

        let stateCallback = onSpeakingStateChanged
        let firstText = validItems[0].text
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.generation == gen && self.isSpeakingFlag }) else { return }
            stateCallback?(true, entryId, firstText)
        }

        beginSequenceItem(index: 0, generation: gen)
    }

    /// Appends live-streamed sentences to the active sequence (kicking off 1-ahead prefetch immediately)
    /// OR starts a new sequence if currently idle — enabling sub-second Time-To-First-Audio while the LLM streams!
    func enqueueStreamingItems(
        _ newItems: [SpeechSequenceItem],
        entryId: String?,
        voice: VoiceReplyPersona,
        using client: SuperspaceClient,
        onItemStart: (@MainActor @Sendable (_ index: Int, _ item: SpeechSequenceItem) -> Void)? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let validItems = newItems.compactMap { item -> SpeechSequenceItem? in
            let cleaned = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return nil }
            return SpeechSequenceItem(text: cleaned, cue: item.cue, sanitize: item.sanitize)
        }
        guard !validItems.isEmpty else { return }

        enum EnqueueResult {
            case startFresh
            case appended(prefetchNext: (idx: Int, gen: UInt64)?)
        }

        let res: EnqueueResult = lock.withLock {
            guard isSpeakingFlag, !sequenceItems.isEmpty else {
                return .startFresh
            }
            if activeEntryId == nil, let eid = entryId {
                activeEntryId = eid
            }
            sequenceItems.append(contentsOf: validItems)
            if let onItemStart {
                onSequenceItemStart = onItemStart
            }
            if streamCompleted && prefetchIndex == nil && sequenceIndex + 1 < sequenceItems.count {
                return .appended(prefetchNext: (sequenceIndex + 1, generation))
            }
            return .appended(prefetchNext: nil)
        }

        switch res {
        case .startFresh:
            speakSequence(
                items: validItems,
                entryId: entryId,
                voice: voice,
                using: client,
                onItemStart: onItemStart,
                completion: completion
            )
        case .appended(let prefetchNext):
            if let p = prefetchNext {
                startPrefetchIfNeeded(nextIndex: p.idx, generation: p.gen)
            }
        }
    }

    /// Smoothly ducks Ari's speaker volume to ~18% on immediate clean-AEC acoustic speech onset (<80ms)
    /// and swells back to 100% if it turns out to be a cough, desk bump, or backchannel ("mhm").
    /// Runs on a dedicated queue without holding `playerGraphLock` across sleeps so PCM scheduling never stalls.
    func setAcousticSoftDuck(_ ducked: Bool) {
        let rampParams: (gen: UInt64, rampGen: UInt64, node: AVAudioPlayerNode)? = lock.withLock {
            guard isSpeakingFlag, isAcousticSoftDucked != ducked else { return nil }
            isAcousticSoftDucked = ducked
            volumeRampGen &+= 1
            guard let node = usingSharedAECEngine ? activeSharedNodes?.playerNode : playerNode else { return nil }
            return (generation, volumeRampGen, node)
        }
        guard let rampParams else { return }
        let targetVol: Float = ducked ? 0.18 : 1.0
        volumeRampQueue.async { [weak self] in
            guard let self else { return }
            let startVol: Float? = self.playerGraphLock.withLock {
                let valid = self.lock.withLock {
                    self.isSpeakingFlag && self.generation == rampParams.gen && self.volumeRampGen == rampParams.rampGen
                }
                guard valid, rampParams.node.isPlaying else { return nil }
                return rampParams.node.volume
            }
            guard let startVol else { return }
            let steps = 12
            for step in 1...steps {
                let u = Float(step) / Float(steps)
                let smooth = u * u * (3.0 - 2.0 * u)
                let nextVol = startVol + (targetVol - startVol) * smooth
                let applied: Bool = self.playerGraphLock.withLock {
                    let stillValid = self.lock.withLock {
                        self.isSpeakingFlag && self.generation == rampParams.gen && self.volumeRampGen == rampParams.rampGen
                    }
                    guard stillValid, rampParams.node.isPlaying else { return false }
                    rampParams.node.volume = nextVol
                    return true
                }
                guard applied else { return }
                usleep(3_000)
            }
        }
    }

    /// Called synchronously by `RealtimeVoiceEngine` right before tearing down the shared AEC engine.
    /// Synchronized with `playerGraphLock` so `scheduleBuffer`/`play` can never target a stopped engine,
    /// and cleanly replays the interrupted sequence item on the standalone audio route instead of truncating it!
    func handleSharedEngineWillTeardown() {
        playerGraphLock.lock()
        let (sharedNode, handleToCancel, replaySeq): (
            AVAudioPlayerNode?,
            SuperspaceClient.TTSStreamHandle?,
            (idx: Int, gen: UInt64)?
        ) = lock.withLock {
            guard usingSharedAECEngine, let shared = activeSharedNodes else { return (nil, nil, nil) }
            usingSharedAECEngine = false
            activeSharedNodes = nil
            playbackEngineLockedForGeneration = false
            let wasSpeakingSeq = isSpeakingFlag && !sequenceItems.isEmpty && sequenceIndex < sequenceItems.count
            let h = wasSpeakingSeq ? activeHandle : nil
            if wasSpeakingSeq {
                activeHandle = nil
                scheduledBuffers = 0
                streamCompleted = false
                hasStartedPlaying = false
                pendingPCMBytes.removeAll(keepingCapacity: true)
                leftoverByte = nil
            }
            return (shared.playerNode, h, wasSpeakingSeq ? (sequenceIndex, generation) : nil)
        }
        if let sharedNode {
            sharedNode.stop()
            sharedNode.reset()
        }
        playerGraphLock.unlock()
        if sharedNode != nil {
            onPlaybackAECModeChanged?(false)
        }

        handleToCancel?.cancel()
        if let replay = replaySeq {
            audioQueue.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                self?.beginSequenceItem(index: replay.idx, generation: replay.gen)
            }
        }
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
                self.schedulePCMDataOnAudioQueue(pcm, sampleRate: sr, startPlayback: true, isFinalChunk: true, generation: gen)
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
        let (stopGen, handleToCancel, prefetchToCancel, wasSpeaking, sharedNodeToStop, standaloneNodeToStop, standaloneEngToStop, pendingComp): (
            UInt64,
            SuperspaceClient.TTSStreamHandle?,
            SuperspaceClient.TTSStreamHandle?,
            Bool,
            AVAudioPlayerNode?,
            AVAudioPlayerNode?,
            AVAudioEngine?,
            (@MainActor @Sendable (Bool) -> Void)?
        ) = lock.withLock {
            generation &+= 1
            let g = generation
            let h = activeHandle
            activeHandle = nil
            let ph = prefetchHandle
            prefetchHandle = nil
            clearSequenceStateLocked()
            let was = isSpeakingFlag
            isSpeakingFlag = false
            playbackEngineLockedForGeneration = false
            isAcousticSoftDucked = false
            activeEntryId = nil
            hasStartedPlaying = false
            receivedAnyAudio = false
            streamCompleted = true
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: false)
            leftoverByte = nil
            let comp = activeCompletion
            activeCompletion = nil
            let sharedNode = activeSharedNodes?.playerNode
            return (g, h, ph, was, sharedNode, playerNode, engine, comp)
        }

        handleToCancel?.cancel()
        prefetchToCancel?.cancel()

        if sharedNodeToStop != nil || standaloneNodeToStop != nil {
            audioQueue.async { [weak self] in
                guard let self else { return }
                self.playerGraphLock.lock()
                defer { self.playerGraphLock.unlock() }
                let activeNodes = [sharedNodeToStop, standaloneNodeToStop].compactMap { $0 }
                let playingNodes = activeNodes.filter { $0.isPlaying }
                if fadeMs > 0 && !playingNodes.isEmpty {
                    let steps = 5
                    let startVols = playingNodes.map(\.volume)
                    let stepUs = UInt32(max(1, (fadeMs * 1000) / steps))
                    for step in 1...steps {
                        let scale = Float(steps - step) / Float(steps)
                        for (idx, n) in playingNodes.enumerated() {
                            n.volume = startVols[idx] * scale
                        }
                        usleep(stepUs)
                    }
                }
                for n in activeNodes {
                    n.stop()
                    n.reset()
                    n.volume = 1.0
                }
                if let eng = standaloneEngToStop, eng.isRunning {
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
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lock.withLock({ self.generation == stopGen }) else { return }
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

                // Coalesce tiny streaming TCP packets into smooth >=60ms buffers to avoid resampler/underrun crackles
                self.pendingPCMBytes.append(aligned)
                if self.pendingPCMBytes.count >= self.minStreamingChunkBytes {
                    let flush = self.pendingPCMBytes
                    self.pendingPCMBytes.removeAll(keepingCapacity: true)
                    return (true, flush, false)
                }
                return (true, nil, false)
            }

            guard shouldProceed, let pcmData = chunkToSchedule, !pcmData.isEmpty else { return }
            self.schedulePCMDataOnAudioQueue(pcmData, sampleRate: sampleRate, startPlayback: shouldStartPlayback, isFinalChunk: false, generation: gen)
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

            let (isCurrent, remainingBytes, wasAlreadyPlaying, sampleRate, activeBufs, nextPrefetchIdx): (Bool, Data?, Bool, Double, Int, Int?) = self.lock.withLock {
                guard self.generation == gen else { return (false, nil, false, 24_000, 0, nil) }
                self.streamCompleted = true
                let rem = self.pendingPCMBytes.isEmpty ? nil : self.pendingPCMBytes
                self.pendingPCMBytes.removeAll(keepingCapacity: false)
                let already = self.hasStartedPlaying
                if rem != nil && !self.hasStartedPlaying {
                    self.hasStartedPlaying = true
                }
                let nextIdx: Int? = (!self.sequenceItems.isEmpty && self.sequenceIndex + 1 < self.sequenceItems.count)
                    ? (self.sequenceIndex + 1)
                    : nil
                return (true, rem, already, self.currentSampleRate, self.scheduledBuffers, nextIdx)
            }
            guard isCurrent else { return }

            // Start prefetching the next segment while the current segment's buffered audio finishes playing!
            if let nextIdx = nextPrefetchIdx {
                self.startPrefetchIfNeeded(nextIndex: nextIdx, generation: gen)
            }

            if let rem = remainingBytes, !rem.isEmpty {
                self.schedulePCMDataOnAudioQueue(rem, sampleRate: sampleRate, startPlayback: !wasAlreadyPlaying, isFinalChunk: true, generation: gen)
            } else if activeBufs == 0 {
                self.advanceSequenceOrFinishOnAudioQueue(generation: gen)
            }
        }
    }

    private func schedulePCMDataOnAudioQueue(
        _ pcmData: Data,
        sampleRate: Double,
        startPlayback: Bool,
        isFinalChunk: Bool = false,
        generation gen: UInt64
    ) {
        let frameCount = pcmData.count / MemoryLayout<Int16>.size
        guard frameCount > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        // Apply a silky 3ms cosine micro-ramp on fresh playback starts / underrun recovery and final chunks,
        // plus soft-knee headroom clamping so hot TTS plosives never hard-clip VoiceProcessingIO's 0dBFS ceiling.
        let needFadeIn: Bool = lock.withLock {
            startPlayback || scheduledBuffers == 0
        }
        let rampSamples = min(frameCount / 2, max(16, Int((sampleRate * 0.003).rounded())))

        var sumSq: Float = 0
        if let dst = buffer.floatChannelData?[0] {
            pcmData.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                for i in 0..<frameCount {
                    var sample = Float(Int16(littleEndian: src[i])) / 32768.0
                    // Soft-knee limiter above 0.92 prevents harsh digital clipping inside CoreAudio VoiceProcessingIO
                    let mag = abs(sample)
                    if mag > 0.92 {
                        let excess = (mag - 0.92) / 0.08
                        let limited = 0.92 + 0.06 * tanhf(excess)
                        sample = sample >= 0 ? limited : -limited
                    }
                    if needFadeIn && i < rampSamples {
                        let u = Float(i) / Float(rampSamples)
                        sample *= 0.5 - 0.5 * cosf(Float.pi * u)
                    }
                    if isFinalChunk && i >= frameCount - rampSamples {
                        let rem = frameCount - 1 - i
                        let u = Float(rem) / Float(rampSamples)
                        sample *= 0.5 - 0.5 * cosf(Float.pi * u)
                    }
                    dst[i] = sample
                    sumSq += sample * sample
                }
            }
        }
        let rms = sqrt(sumSq / Float(max(1, frameCount)))
        let normalizedLevel = min(1.0 as Float, rms * 3.8)

        playerGraphLock.lock()
        guard lock.withLock({ generation == gen && isSpeakingFlag }) else {
            playerGraphLock.unlock()
            return
        }
        guard let node = ensurePlaybackNodeLocked(sampleRate: sampleRate, generation: gen) else {
            playerGraphLock.unlock()
            if lock.withLock({ generation == gen && isSpeakingFlag }) {
                stop(fadeMs: 0)
            }
            return
        }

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
        guard stillCurrent else {
            playerGraphLock.unlock()
            return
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

        if !node.isPlaying {
            let ducked = lock.withLock { isAcousticSoftDucked }
            node.volume = ducked ? 0.18 : 1.0
            node.play()
        } else if startPlayback {
            node.play()
        }
        playerGraphLock.unlock()

        if let (idx, item, itemStartCb) = itemNotification {
            let spokenCb = onSpokenTextResolved
            Task { @MainActor [weak self] in
                guard let self, self.lock.withLock({ self.generation == gen && self.isSpeakingFlag }) else { return }
                spokenCb?(item.text)
                itemStartCb?(idx, item)
            }
        }

        if let levelCb = onAudioLevel {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lock.withLock({ self.generation == gen && self.isSpeakingFlag }) else { return }
                levelCb(normalizedLevel)
            }
        }
    }

    /// Caller MUST hold `playerGraphLock`.
    /// Locks the playback engine choice once per active generation so an in-flight sentence
    /// never splits audio across both the standalone player and the shared AEC player.
    private func ensurePlaybackNodeLocked(sampleRate: Double, generation gen: UInt64) -> AVAudioPlayerNode? {
        let stateSnapshot: (Float, Bool, Bool, RealtimeVoiceEngine.SharedAECPlaybackNodes?)? = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return nil }
            return (activePlaybackRate, playbackEngineLockedForGeneration, usingSharedAECEngine, activeSharedNodes)
        }
        guard let (targetRate, alreadyLocked, currentlyUsingShared, existingShared) = stateSnapshot else {
            return nil
        }

        // If we already committed to the shared AEC engine for this generation and it's still running, keep using it!
        let desiredBypass = abs(targetRate - 1.0) < 0.001
        if alreadyLocked && currentlyUsingShared,
           let shared = existingShared,
           abs(shared.sampleRate - sampleRate) <= 1.0,
           shared.engine.isRunning {
            if abs(shared.timePitchNode.rate - targetRate) > 0.001 {
                shared.timePitchNode.rate = targetRate
            }
            if shared.timePitchNode.bypass != desiredBypass {
                shared.timePitchNode.bypass = desiredBypass
            }
            return shared.playerNode
        }

        // On first chunk of a generation (not yet locked), prefer the shared full-duplex Hardware AEC engine.
        if !alreadyLocked,
           let shared = sharedAECNodesProvider?(),
           abs(shared.sampleRate - sampleRate) <= 1.0,
           shared.engine.isRunning {
            // Ensure standalone player is completely silent before playing on shared AEC player
            if let oldStandalone = lock.withLock({ playerNode }), oldStandalone.isPlaying {
                oldStandalone.stop()
                oldStandalone.reset()
            }
            if abs(shared.timePitchNode.rate - targetRate) > 0.001 {
                shared.timePitchNode.rate = targetRate
            }
            if shared.timePitchNode.bypass != desiredBypass {
                shared.timePitchNode.bypass = desiredBypass
            }
            let committedShared = lock.withLock { () -> Bool in
                guard generation == gen, isSpeakingFlag else { return false }
                activeSharedNodes = shared
                usingSharedAECEngine = true
                playbackEngineLockedForGeneration = true
                return true
            }
            guard committedShared else { return nil }
            onPlaybackAECModeChanged?(true)
            return shared.playerNode
        }

        let committedStandalone = lock.withLock { () -> Bool in
            guard generation == gen, isSpeakingFlag else { return false }
            activeSharedNodes = nil
            usingSharedAECEngine = false
            playbackEngineLockedForGeneration = true
            return true
        }
        guard committedStandalone else { return nil }
        onPlaybackAECModeChanged?(false)

        let needsRebuild = lock.withLock {
            engine == nil || playerNode == nil || abs(currentSampleRate - sampleRate) > 1.0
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
                return nil
            }
            newEngine.connect(newPlayer, to: newTimePitch, format: format)
            newEngine.connect(newTimePitch, to: newEngine.mainMixerNode, format: format)
            newEngine.prepare()
            do {
                try newEngine.start()
            } catch {
                return nil
            }
            lock.withLock {
                engine = newEngine
                playerNode = newPlayer
                timePitchNode = newTimePitch
                currentSampleRate = sampleRate
            }
            return newPlayer
        }
        if let tp = lock.withLock({ timePitchNode }) {
            if abs(tp.rate - targetRate) > 0.001 {
                tp.rate = targetRate
            }
            if tp.bypass != desiredBypass {
                tp.bypass = desiredBypass
            }
        }
        if let eng = lock.withLock({ engine }), !eng.isRunning {
            do {
                try eng.start()
            } catch {
                return nil
            }
        }
        return lock.withLock { playerNode }
    }

    /// Atomically advances to the next sequence item OR finishes playback under a single lock acquisition
    /// so an intervening `enqueueStreamingItems` append can NEVER be dropped during sequence completion!
    private func advanceSequenceOrFinishOnAudioQueue(generation gen: UInt64) {
        enum NextStep {
            case ignore
            case advance(index: Int, hasCueChange: Bool)
            case finish(hadAudio: Bool, isShared: Bool, comp: (@MainActor @Sendable (Bool) -> Void)?)
        }

        let step: NextStep = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return .ignore }
            if !sequenceItems.isEmpty && sequenceIndex + 1 < sequenceItems.count {
                let nextIdx = sequenceIndex + 1
                let curCue = sequenceItems[sequenceIndex].cue?.key
                let nextCue = sequenceItems[nextIdx].cue?.key
                return .advance(index: nextIdx, hasCueChange: (nextCue != nil && nextCue != curCue))
            }
            isSpeakingFlag = false
            playbackEngineLockedForGeneration = false
            isAcousticSoftDucked = false
            activeEntryId = nil
            activeHandle = nil
            clearSequenceStateLocked()
            hasStartedPlaying = false
            let audio = receivedAnyAudio
            receivedAnyAudio = false
            let shared = usingSharedAECEngine
            let c = activeCompletion
            activeCompletion = nil
            return .finish(hadAudio: audio, isShared: shared, comp: c)
        }

        switch step {
        case .ignore:
            return
        case .advance(let nextIdx, let hasCueChange):
            // Crisp 45ms seamless handoff between prose sentences; 95ms breath when switching orb cue!
            let pauseSec: TimeInterval = hasCueChange ? 0.095 : 0.045
            audioQueue.asyncAfter(deadline: .now() + pauseSec) { [weak self] in
                self?.beginSequenceItem(index: nextIdx, generation: gen)
            }
        case .finish(let hadAudio, let isShared, let comp):
            // NEVER pause the shared full-duplex AEC engine while RealtimeVoiceEngine is capturing mic audio!
            if !isShared, let eng = lock.withLock({ engine }), eng.isRunning {
                eng.pause()
            }
            let stateCb = onSpeakingStateChanged
            let levelCb = onAudioLevel
            Task { @MainActor [weak self] in
                guard let self else { return }
                let stillCurrent = self.lock.withLock { self.generation == gen && !self.isSpeakingFlag }
                if stillCurrent {
                    levelCb?(0.0)
                    stateCb?(false, nil, nil)
                }
                comp?(hadAudio)
            }
        }
    }

    private func finishIfDone(generation gen: UInt64) {
        advanceSequenceOrFinishOnAudioQueue(generation: gen)
    }
}
