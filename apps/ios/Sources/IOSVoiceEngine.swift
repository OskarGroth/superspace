import Foundation
import AVFoundation
import Speech
import SuperspaceCore

/// Native iOS Pocket Ari Voice Mode engine:
/// - Configures `AVAudioSession` (`.playAndRecord`, mode `.voiceChat` for iPhone hardware VPIO AEC,
///   `.defaultToSpeaker`, `.allowBluetoothHFP` / `.allowBluetooth`).
/// - Captures live mic RMS into `WorkspaceState.voiceAudioLevel` -> Living Metal Orb.
/// - Streams live speech-to-text via `SFSpeechRecognizer` with silence auto-send.
/// - Streams Pocket-TTS 24kHz mono 16-bit LE PCM from the Superspace host with instant barge-in.
final class IOSVoiceEngine {
    private weak var state: WorkspaceState?
    private weak var client: SuperspaceClient?
    var onSubmitUtterance: ((String) -> Void)?

    private let audioEngine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var playerAttached = false
    private let ttsFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeTTSHandle: SuperspaceClient.TTSStreamHandle?

    private var isActive = false
    private var isMuted = false
    private var silenceWorkItem: DispatchWorkItem?
    private var lastSubmittedText: String = ""

    init(state: WorkspaceState, client: SuperspaceClient) {
        self.state = state
        self.client = client
    }

    func startVoiceMode() {
        guard !isActive else { return }
        isActive = true
        isMuted = false

        state?.voiceRecording = true
        state?.voiceModeMuted = false
        state?.voiceModeErrorMessage = nil
        state?.voiceModeNeedsMicPermission = false
        state?.voiceLiveFinalText = ""
        state?.voiceLiveVolatileText = ""
        state?.voiceModeSetupStatus = "Listening"
        state?.markDirty()

        #if targetEnvironment(simulator)
        // Simulator has no real hardware VPIO mic loop; keep Voice Mode calm, responsive, and crash-free.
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
        silenceWorkItem?.cancel()
        silenceWorkItem = nil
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
        state?.voiceModeMuted = isMuted
        if isMuted {
            state?.voiceAudioLevel = 0
            stopRecognitionOnly()
        } else {
            #if !targetEnvironment(simulator)
            beginSpeechRecognitionIfPossible()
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
            commitCurrentTranscript()
            return
        }
        toggleMute()
    }

    func speakReply(_ text: String, persona: VoiceReplyPersona) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client else { return }

        stopPlayback()
        configureAudioSessionForVoice()
        ensurePlayerAttachedAndRunning()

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
                    self?.state?.voiceModeLastSpokenText = spoken
                    self?.state?.markDirty()
                }
            },
            onPCMChunk: { [weak self] pcmData, _ in
                self?.enqueueInt16PCMChunk(pcmData)
            },
            onComplete: { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.state?.isSpeakingReply = false
                    self.state?.voiceAudioLevel = 0
                    self.state?.markDirty()
                }
            }
        )
    }

    func stopPlayback() {
        activeTTSHandle?.cancel()
        activeTTSHandle = nil
        if playerAttached && playerNode.isPlaying {
            playerNode.stop()
        }
        if state?.isSpeakingReply == true {
            state?.isSpeakingReply = false
            state?.markDirty()
        }
    }

    // MARK: - Private Audio & Speech Pipeline

    private func requestPermissionsAndBeginCapture() {
        AVAudioApplication.requestRecordPermission { [weak self] micGranted in
            DispatchQueue.main.async {
                guard let self, self.isActive else { return }
                guard micGranted else {
                    self.state?.voiceModeNeedsMicPermission = true
                    self.state?.voiceModeErrorMessage = "Microphone access is required for Voice Mode."
                    self.state?.voiceCaptureActive = false
                    self.state?.markDirty()
                    return
                }
                SFSpeechRecognizer.requestAuthorization { [weak self] status in
                    DispatchQueue.main.async {
                        guard let self, self.isActive else { return }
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
            // Fall back cleanly without crashing if audio route refuses voiceChat
        }
    }

    private func ensurePlayerAttachedAndRunning() {
        if !playerAttached {
            audioEngine.attach(playerNode)
            audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: ttsFormat)
            playerAttached = true
        }
        if !audioEngine.isRunning {
            try? audioEngine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func startAudioEngineCapture(enableSpeech: Bool) {
        configureAudioSessionForVoice()
        ensurePlayerAttachedAndRunning()

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)

        if enableSpeech {
            beginSpeechRecognitionIfPossible()
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self, self.isActive else { return }
            if !self.isMuted {
                self.recognitionRequest?.append(buffer)
            }
            let rms = Self.computeNormalizedRMS(buffer)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isActive, let state = self.state else { return }
                let level: Float = self.isMuted ? 0 : rms
                state.voiceAudioLevel = level
                // Instant barge-in if user speaks clearly while Ari is speaking
                if !self.isMuted && state.isSpeakingReply && rms > 0.28 {
                    self.stopPlayback()
                }
                state.markDirty()
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            state?.voiceCaptureActive = true
            state?.voiceModeSetupStatus = nil
            state?.markDirty()
        } catch {
            state?.voiceCaptureActive = false
            state?.voiceModeErrorMessage = "Could not start audio capture."
            state?.markDirty()
        }
    }

    private func beginSpeechRecognitionIfPossible() {
        stopRecognitionOnly()
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return }
        speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.isActive, let state = self.state else { return }
                if let result {
                    let transcript = result.bestTranscription.formattedString
                    if result.isFinal {
                        state.voiceLiveFinalText = transcript
                        state.voiceLiveVolatileText = ""
                        self.commitCurrentTranscript()
                    } else {
                        state.voiceLiveVolatileText = transcript
                        if state.voiceAutoSend {
                            self.armSilenceAutoSend()
                        }
                    }
                    state.markDirty()
                }
                if error != nil && self.isActive && !self.isMuted {
                    self.stopRecognitionOnly()
                }
            }
        }
    }

    private func armSilenceAutoSend() {
        silenceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.commitCurrentTranscript()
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

    private func commitCurrentTranscript() {
        silenceWorkItem?.cancel()
        silenceWorkItem = nil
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
        }
        #endif
    }

    private func stopRecognitionOnly() {
        recognitionRequest?.endAudio()
        recognitionRequest = nil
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

    private func enqueueInt16PCMChunk(_ data: Data) {
        let sampleCount = data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channel = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)
        var sumSq: Float = 0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let s = Float(samples[i]) / 32768.0
                channel[i] = s
                sumSq += s * s
            }
        }
        let rms = min(1.0, sqrt(sumSq / Float(sampleCount)) * 3.8)
        playerNode.scheduleBuffer(buffer)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state?.isSpeakingReply == true else { return }
            self.state?.voiceAudioLevel = rms
            self.state?.markDirty()
        }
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
