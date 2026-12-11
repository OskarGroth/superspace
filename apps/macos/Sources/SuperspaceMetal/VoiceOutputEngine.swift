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
    private var activeCompletion: ((Bool) -> Void)?

    // ~160ms jitter buffer at 24kHz s16le (24000 * 2 * 0.16 = 7680 bytes) prevents chunk underruns over Tailscale
    private let minPrebufferBytes = 7_680
    // Gentle pitch-preserved cadence lift so Jarvis feels crisp and conversational
    private let playbackRate: Float = 1.08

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
        completion: ((Bool) -> Void)? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion?(false)
            return
        }

        // Interrupt any prior speech immediately
        stop(fadeMs: 0)

        let gen: UInt64 = lock.withLock {
            generation &+= 1
            activeEntryId = entryId
            isSpeakingFlag = true
            hasStartedPlaying = false
            receivedAnyAudio = false
            streamCompleted = false
            scheduledBuffers = 0
            pendingPCMBytes.removeAll(keepingCapacity: true)
            leftoverByte = nil
            activeCompletion = completion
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

    /// Immediately stops playback with an optional brief fade-out (default 25ms for click-free barge-in)
    /// and cancels the upstream HTTP request so Mac Studio halts MLX GPU synthesis.
    func stop(fadeMs: Int = 25) {
        let (handleToCancel, wasSpeaking, nodeToStop, engToStop, pendingComp): (
            SuperspaceClient.TTSStreamHandle?,
            Bool,
            AVAudioPlayerNode?,
            AVAudioEngine?,
            ((Bool) -> Void)?
        ) = lock.withLock {
            generation &+= 1
            let h = activeHandle
            activeHandle = nil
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
            return (h, was, playerNode, engine, comp)
        }

        handleToCancel?.cancel()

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
            DispatchQueue.main.async {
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
                let isCurrent = self.lock.withLock { self.generation == gen }
                if isCurrent {
                    let msg = error.localizedDescription
                    let noteCb = self.onStatusNote
                    DispatchQueue.main.async {
                        noteCb?("Voice reply: \(msg)")
                    }
                    self.stop(fadeMs: 10)
                }
                return
            }

            let (isCurrent, remainingBytes, sampleRate, activeBufs): (Bool, Data?, Double, Int) = self.lock.withLock {
                guard self.generation == gen else { return (false, nil, 24_000, 0) }
                self.streamCompleted = true
                let rem = self.pendingPCMBytes.isEmpty ? nil : self.pendingPCMBytes
                self.pendingPCMBytes.removeAll(keepingCapacity: false)
                if rem != nil && !self.hasStartedPlaying {
                    self.hasStartedPlaying = true
                }
                return (true, rem, self.currentSampleRate, self.scheduledBuffers)
            }
            guard isCurrent else { return }

            if let rem = remainingBytes, !rem.isEmpty {
                self.schedulePCMDataOnAudioQueue(rem, sampleRate: sampleRate, startPlayback: true, generation: gen)
            } else if activeBufs == 0 {
                self.finishIfDone(generation: gen)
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

        let stillCurrent: Bool = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return false }
            receivedAnyAudio = true
            scheduledBuffers += 1
            return true
        }
        guard stillCurrent else { return }

        if let levelCb = onAudioLevel {
            DispatchQueue.main.async {
                levelCb(normalizedLevel)
            }
        }

        node.scheduleBuffer(buffer) { [weak self] in
            self?.audioQueue.async {
                guard let self else { return }
                let shouldFinish: Bool = self.lock.withLock {
                    guard self.generation == gen else { return false }
                    self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
                    return self.streamCompleted && self.scheduledBuffers == 0
                }
                if shouldFinish {
                    self.finishIfDone(generation: gen)
                }
            }
        }

        if startPlayback || !node.isPlaying {
            node.volume = 1.0
            node.play()
        }
    }

    private func ensureAudioGraph(sampleRate: Double) -> Bool {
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
            newTimePitch.rate = playbackRate
            newTimePitch.pitch = 0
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
        if let eng = lock.withLock({ engine }), !eng.isRunning {
            do {
                try eng.start()
            } catch {
                return false
            }
        }
        return true
    }

    private func finishIfDone(generation gen: UInt64) {
        let (didFinish, hadAudio, comp): (Bool, Bool, ((Bool) -> Void)?) = lock.withLock {
            guard generation == gen, isSpeakingFlag else { return (false, false, nil) }
            isSpeakingFlag = false
            activeEntryId = nil
            activeHandle = nil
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
        DispatchQueue.main.async {
            levelCb?(0.0)
            stateCb?(false, nil, nil)
            comp?(hadAudio)
        }
    }
}
