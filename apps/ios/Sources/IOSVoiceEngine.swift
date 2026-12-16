import Foundation
import AVFoundation
import Speech
import os
import SuperspaceCore

/// Native iOS Pocket Ari Voice Mode engine:
/// - Strict on-device speech recognition (`supportsOnDeviceRecognition == true` & `requiresOnDeviceRecognition = true`;
///   never sends audio to cloud speech servers).
/// - Hardware VPIO acoustic echo cancellation (`setVoiceProcessingEnabled(true)`) with hard echo gating fallback
///   whenever VPIO is unavailable.
/// - Lock-protected real-time audio tap state + monotonic recognition/TTS generation tokens so stale callbacks are
///   unconditionally ignored.
/// - Audible TTS playback completion tracking via `scheduleBuffer(_:completionCallbackType: .dataPlayedBack)` and
///   odd-byte PCM carry-over across streaming 24kHz mono 16-bit LE chunks.
final class IOSVoiceEngine {
    private struct TapState {
        var isActive: Bool = false
        var isMuted: Bool = false
        var isSpeakingReply: Bool = false
        var hardwareAECActive: Bool = false
        var recognitionRequest: SFSpeechAudioBufferRecognitionRequest? = nil
    }

    private weak var state: WorkspaceState?
    private weak var client: SuperspaceClient?
    var onSubmitUtterance: ((String) -> Void)?

    private let tapLock = OSAllocatedUnfairLock(initialState: TapState())
    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var playerAttached = false
    private let ttsFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeTTSHandle: SuperspaceClient.TTSStreamHandle?

    private var isActive = false
    private var isMuted = false
    private var hardwareAECActive = false
    private var recognitionGeneration: UInt64 = 0
    private var ttsGeneration: UInt64 = 0
    private var ttsStreamEnded = true
    private var scheduledTTSBufferCount = 0
    private var trailingPCMByte: UInt8? = nil
    private var silenceWorkItem: DispatchWorkItem?
    private var recognitionRestartWorkItem: DispatchWorkItem?
    private var consecutiveRecognitionErrors = 0
    private let maxConsecutiveRecognitionErrors = 2
    private var lastSubmittedText: String = ""

    init(state: WorkspaceState, client: SuperspaceClient) {
        self.state = state
        self.client = client
    }

    func startVoiceMode() {
        guard !isActive else { return }
        isActive = true
        isMuted = false
        consecutiveRecognitionErrors = 0
        lastSubmittedText = ""
        recognitionRestartWorkItem?.cancel()
        recognitionRestartWorkItem = nil
        tapLock.withLock {
            $0.isActive = true
            $0.isMuted = false
            $0.isSpeakingReply = false
            $0.hardwareAECActive = false
            $0.recognitionRequest = nil
        }

        state?.voiceRecording = true
        state?.voiceModeMuted = false
        state?.voiceModeErrorMessage = nil
        state?.voiceModeNeedsMicPermission = false
        state?.voiceLiveFinalText = ""
        state?.voiceLiveVolatileText = ""
        state?.voiceModeSetupStatus = "Listening"
        state?.markDirty()

        #if targetEnvironment(simulator)
        state?.voiceCaptureActive = true
        state?.voiceModeSetupStatus = nil
        state?.markDirty()
        return
        #else
        requestPermissionsAndBeginCapture()
        #endif
    }

    func stopVoiceMode() {
        isActive = false
        isMuted = false
        hardwareAECActive = false
        consecutiveRecognitionErrors = 0
        lastSubmittedText = ""
        recognitionGeneration &+= 1
        silenceWorkItem?.cancel()
        silenceWorkItem = nil
        recognitionRestartWorkItem?.cancel()
        recognitionRestartWorkItem = nil

        tapLock.withLock {
            $0.isActive = false
            $0.isMuted = false
            $0.isSpeakingReply = false
            $0.hardwareAECActive = false
            let current = $0.recognitionRequest
            $0.recognitionRequest = nil
            current?.endAudio()
        }

        stopPlayback()
        stopRecognitionAndEngine()

        state?.voiceRecording = false
        state?.voiceCaptureActive = false
        state?.voiceAudioLevel = 0
        state?.voiceLiveFinalText = ""
        state?.voiceLiveVolatileText = ""
        state?.voiceModeSetupStatus = nil
        state?.markDirty()
    }

    func toggleMute() {
        guard isActive else { return }
        isMuted.toggle()
        tapLock.withLock { $0.isMuted = isMuted }
        state?.voiceModeMuted = isMuted
        if isMuted {
            silenceWorkItem?.cancel()
            silenceWorkItem = nil
            recognitionRestartWorkItem?.cancel()
            recognitionRestartWorkItem = nil
            state?.voiceAudioLevel = 0
            stopRecognitionOnly()
        } else {
            consecutiveRecognitionErrors = 0
            #if !targetEnvironment(simulator)
            _ = beginSpeechRecognitionIfPossible()
            #endif
        }
        state?.markDirty()
    }

    func handleOrbTap() {
        if state?.isSpeakingReply == true {
            stopPlayback()
            state?.markDirty()
            return
        }
        let pending = combinedTranscript()
        if !pending.isEmpty {
            commitCurrentTranscript(explicitTap: true)
            return
        }
        // If voice capture paused after recognition error, tapping the orb retries capture cleanly.
        if isActive && !isMuted && state?.voiceCaptureActive == false {
            consecutiveRecognitionErrors = 0
            state?.voiceModeErrorMessage = nil
            state?.voiceModeSetupStatus = "Listening"
            state?.markDirty()
            #if !targetEnvironment(simulator)
            if audioEngine.isRunning {
                _ = beginSpeechRecognitionIfPossible()
            } else {
                requestPermissionsAndBeginCapture()
            }
            #else
            state?.voiceCaptureActive = true
            state?.voiceModeSetupStatus = nil
            state?.markDirty()
            #endif
            return
        }
        toggleMute()
    }

    func speakReply(_ text: String, persona: VoiceReplyPersona) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client else { return }

        stopPlayback()
        configureAudioSessionForVoice()
        guard ensurePlayerAttachedAndRunning() else {
            state?.voiceModeErrorMessage = "Could not start audio playback."
            state?.markDirty()
            return
        }

        ttsGeneration &+= 1
        let gen = ttsGeneration
        ttsStreamEnded = false
        scheduledTTSBufferCount = 0
        trailingPCMByte = nil

        tapLock.withLock { $0.isSpeakingReply = true }
        state?.isSpeakingReply = true
        state?.voiceModeLastSpokenText = trimmed
        state?.markDirty()

        activeTTSHandle = client.streamTTS(
            text: trimmed,
            voice: persona,
            sanitize: true,
            summaryMode: false,
            onSpokenText: { [weak self] spoken in
                DispatchQueue.main.async {
                    guard let self, self.ttsGeneration == gen else { return }
                    self.state?.voiceModeLastSpokenText = spoken
                    self.state?.markDirty()
                }
            },
            onPCMChunk: { [weak self] pcmData, _ in
                DispatchQueue.main.async {
                    self?.enqueueInt16PCMChunk(pcmData, generation: gen)
                }
            },
            onComplete: { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, self.ttsGeneration == gen else { return }
                    self.ttsStreamEnded = true
                    self.trailingPCMByte = nil
                    self.finishTTSPlaybackIfDrained(generation: gen)
                }
            }
        )
    }

    func stopPlayback() {
        ttsGeneration &+= 1
        ttsStreamEnded = true
        scheduledTTSBufferCount = 0
        trailingPCMByte = nil
        activeTTSHandle?.cancel()
        activeTTSHandle = nil
        if playerAttached && playerNode.isPlaying {
            playerNode.stop()
        }
        tapLock.withLock { $0.isSpeakingReply = false }
        if state?.isSpeakingReply == true {
            state?.isSpeakingReply = false
            state?.voiceAudioLevel = 0
            state?.markDirty()
        }
    }

    // MARK: - Private Audio & Strict On-Device Speech Pipeline

    private func requestPermissionsAndBeginCapture() {
        let startGen = recognitionGeneration
        AVAudioApplication.requestRecordPermission { [weak self] micGranted in
            DispatchQueue.main.async {
                guard let self, self.isActive, self.recognitionGeneration == startGen else { return }
                guard micGranted else {
                    self.state?.voiceModeNeedsMicPermission = true
                    self.state?.voiceModeErrorMessage = "Microphone access is required for Voice Mode."
                    self.state?.voiceCaptureActive = false
                    self.state?.markDirty()
                    return
                }
                SFSpeechRecognizer.requestAuthorization { [weak self] status in
                    DispatchQueue.main.async {
                        guard let self, self.isActive, self.recognitionGeneration == startGen else { return }
                        if status != .authorized {
                            self.state?.voiceModeErrorMessage = "Speech recognition permission is off."
                        }
                        self.startAudioEngineCapture(enableSpeech: status == .authorized)
                    }
                }
            }
        }
    }

    private func configureAudioSessionForVoice() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
            try session.setActive(true, options: [])
        } catch {
            // Fall back cleanly without crashing if route refuses voiceChat
        }
    }

    @discardableResult
    private func ensurePlayerAttachedAndRunning() -> Bool {
        if !playerAttached {
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: ttsFormat)
            playerAttached = true
        }
        if !audioEngine.isRunning {
            do {
                audioEngine.prepare()
                try audioEngine.start()
            } catch {
                return false
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
        return true
    }

    private func startAudioEngineCapture(enableSpeech: Bool) {
        configureAudioSessionForVoice()

        let inputNode = audioEngine.inputNode
        var aecEnabled = false
        do {
            try inputNode.setVoiceProcessingEnabled(true)
            try? audioEngine.outputNode.setVoiceProcessingEnabled(true)
            aecEnabled = inputNode.isVoiceProcessingEnabled
        } catch {
            aecEnabled = false
        }
        hardwareAECActive = aecEnabled
        tapLock.withLock { $0.hardwareAECActive = aecEnabled }

        if !playerAttached {
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: ttsFormat)
            playerAttached = true
        }

        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0 && format.sampleRate > 0 else {
            state?.voiceCaptureActive = false
            state?.voiceModeErrorMessage = "Audio input device is unavailable."
            state?.markDirty()
            return
        }

        inputNode.removeTap(onBus: 0)
        var speechStarted = !enableSpeech
        if enableSpeech {
            speechStarted = beginSpeechRecognitionIfPossible()
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let (active, allowMicRecognition, hardwareAEC, speakingReply) = self.tapLock.withLock { st -> (Bool, Bool, Bool, Bool) in
                guard st.isActive else { return (false, false, false, false) }
                // When hardware VPIO AEC is unavailable, hard-gate recognition & barge-in during playback to prevent self-echo.
                let allowMic = !st.isMuted && (st.hardwareAECActive || !st.isSpeakingReply)
                if allowMic {
                    // Serialized under `tapLock` with `endAudio()` so `append(buffer)` can never race after `endAudio()`.
                    st.recognitionRequest?.append(buffer)
                }
                return (true, allowMic, st.hardwareAECActive, st.isSpeakingReply)
            }
            guard active else { return }

            let rms = allowMicRecognition ? Self.computeNormalizedRMS(buffer) : 0
            let shouldBargeIn = allowMicRecognition && hardwareAEC && speakingReply && rms > 0.30

            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, let state = self.state else { return }
                if !state.isSpeakingReply {
                    state.voiceAudioLevel = rms
                }
                if shouldBargeIn && state.isSpeakingReply {
                    self.stopPlayback()
                }
                state.markDirty()
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            if !playerNode.isPlaying {
                playerNode.play()
            }
            state?.voiceCaptureActive = speechStarted
            state?.voiceModeSetupStatus = nil
            state?.markDirty()
        } catch {
            inputNode.removeTap(onBus: 0)
            stopRecognitionOnly()
            state?.voiceCaptureActive = false
            state?.voiceModeErrorMessage = "Could not start audio capture."
            state?.markDirty()
        }
    }

    @discardableResult
    private func beginSpeechRecognitionIfPossible() -> Bool {
        stopRecognitionOnly()
        lastSubmittedText = ""

        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            state?.voiceCaptureActive = false
            state?.voiceAudioLevel = 0
            state?.voiceModeSetupStatus = nil
            state?.voiceModeErrorMessage = "On-device speech recognition is currently unavailable."
            state?.markDirty()
            return false
        }
        // Hard privacy invariant: NEVER stream microphone audio to cloud speech servers.
        guard recognizer.supportsOnDeviceRecognition else {
            state?.voiceCaptureActive = false
            state?.voiceAudioLevel = 0
            state?.voiceModeSetupStatus = nil
            state?.voiceModeErrorMessage = "On-device speech recognition is unavailable for this language."
            state?.markDirty()
            return false
        }
        speechRecognizer = recognizer

        recognitionGeneration &+= 1
        let gen = recognitionGeneration

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        tapLock.withLock { $0.recognitionRequest = request }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self,
                      self.isActive,
                      !self.isMuted,
                      self.recognitionGeneration == gen,
                      let state = self.state else { return }

                if let result {
                    let transcript = result.bestTranscription.formattedString
                    if !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.consecutiveRecognitionErrors = 0
                    }
                    if result.isFinal {
                        state.voiceLiveFinalText = transcript
                        state.voiceLiveVolatileText = ""
                        if state.voiceAutoSend {
                            self.commitCurrentTranscript(explicitTap: false)
                        }
                    } else {
                        state.voiceLiveVolatileText = transcript
                        if state.voiceAutoSend {
                            self.armSilenceAutoSend(generation: gen)
                        }
                    }
                    state.markDirty()
                }
                if error != nil && self.isActive && !self.isMuted && self.recognitionGeneration == gen {
                    self.handleRecognitionError()
                }
            }
        }
        if audioEngine.isRunning {
            state?.voiceCaptureActive = true
            state?.voiceModeSetupStatus = nil
            state?.voiceModeErrorMessage = nil
            state?.markDirty()
        }
        return true
    }

    private func handleRecognitionError() {
        stopRecognitionOnly()
        guard isActive, !isMuted else { return }

        if consecutiveRecognitionErrors < maxConsecutiveRecognitionErrors {
            consecutiveRecognitionErrors += 1
            let scheduledGen = recognitionGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self,
                      self.isActive,
                      !self.isMuted,
                      self.recognitionGeneration == scheduledGen else { return }
                self.recognitionRestartWorkItem = nil
                if !self.beginSpeechRecognitionIfPossible() {
                    self.pauseVoiceCaptureAfterError()
                }
            }
            recognitionRestartWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        } else {
            pauseVoiceCaptureAfterError()
        }
    }

    private func pauseVoiceCaptureAfterError() {
        stopRecognitionOnly()
        state?.voiceCaptureActive = false
        state?.voiceAudioLevel = 0
        state?.voiceModeSetupStatus = nil
        if state?.voiceModeErrorMessage == nil {
            state?.voiceModeErrorMessage = "Voice paused · tap orb to retry"
        }
        state?.markDirty()
    }

    private func armSilenceAutoSend(generation gen: UInt64) {
        silenceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isActive,
                  !self.isMuted,
                  self.recognitionGeneration == gen,
                  self.state?.voiceAutoSend == true else { return }
            self.commitCurrentTranscript(explicitTap: false)
        }
        silenceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35, execute: item)
    }

    private func combinedTranscript() -> String {
        let final = state?.voiceLiveFinalText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let volatile = state?.voiceLiveVolatileText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !final.isEmpty && !volatile.isEmpty {
            return "\(final) \(volatile)"
        }
        return final.isEmpty ? volatile : final
    }

    private func commitCurrentTranscript(explicitTap: Bool) {
        silenceWorkItem?.cancel()
        silenceWorkItem = nil
        guard isActive else { return }
        if !explicitTap {
            guard !isMuted, state?.voiceAutoSend == true else { return }
        }
        let text = combinedTranscript()
        guard !text.isEmpty, text != lastSubmittedText else { return }
        lastSubmittedText = text
        state?.voiceLiveFinalText = ""
        state?.voiceLiveVolatileText = ""
        state?.markDirty()
        onSubmitUtterance?(text)
        #if !targetEnvironment(simulator)
        if isActive && !isMuted {
            beginSpeechRecognitionIfPossible()
        } else {
            lastSubmittedText = ""
        }
        #else
        lastSubmittedText = ""
        #endif
    }

    private func stopRecognitionOnly() {
        recognitionGeneration &+= 1
        silenceWorkItem?.cancel()
        silenceWorkItem = nil
        recognitionRestartWorkItem?.cancel()
        recognitionRestartWorkItem = nil
        tapLock.withLock { state in
            let current = state.recognitionRequest
            state.recognitionRequest = nil
            current?.endAudio()
        }
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func stopRecognitionAndEngine() {
        stopRecognitionOnly()
        audioEngine.inputNode.removeTap(onBus: 0)
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func enqueueInt16PCMChunk(_ rawChunk: Data, generation gen: UInt64) {
        guard ttsGeneration == gen, !rawChunk.isEmpty else { return }

        var bytes = Data()
        bytes.reserveCapacity(rawChunk.count + 1)
        if let carry = trailingPCMByte {
            bytes.append(carry)
            trailingPCMByte = nil
        }
        bytes.append(rawChunk)
        if bytes.count % 2 == 1 {
            trailingPCMByte = bytes.removeLast()
        }

        let sampleCount = bytes.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channel = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        var sumSq: Float = 0
        bytes.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let s = Float(samples[i]) / 32768.0
                channel[i] = s
                sumSq += s * s
            }
        }
        let rms = min(1.0, sqrt(sumSq / Float(sampleCount)) * 3.8)
        scheduledTTSBufferCount += 1
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.ttsGeneration == gen else { return }
                self.scheduledTTSBufferCount = max(0, self.scheduledTTSBufferCount - 1)
                self.finishTTSPlaybackIfDrained(generation: gen)
            }
        }
        if !playerNode.isPlaying && audioEngine.isRunning {
            playerNode.play()
        }
        if state?.isSpeakingReply == true {
            state?.voiceAudioLevel = rms
            state?.markDirty()
        }
    }

    private func finishTTSPlaybackIfDrained(generation gen: UInt64) {
        guard ttsGeneration == gen, ttsStreamEnded, scheduledTTSBufferCount == 0 else { return }
        tapLock.withLock { $0.isSpeakingReply = false }
        state?.isSpeakingReply = false
        state?.voiceAudioLevel = 0
        state?.markDirty()
    }

    private static func computeNormalizedRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var sumSq: Float = 0
        for i in 0..<frameCount {
            let s = channel[i]
            sumSq += s * s
        }
        let rms = sqrt(sumSq / Float(frameCount))
        return min(1.0, max(0.0, rms * 6.5))
    }
}
