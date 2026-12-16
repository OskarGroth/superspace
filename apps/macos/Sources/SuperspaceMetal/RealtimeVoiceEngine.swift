import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import Speech
import SuperspaceCore

/// Explicit `@unchecked Sendable` handoff box for non-Sendable `AVFoundation` objects transferred
/// strictly onto the serial `audioQueue` (ensures zero Sendable warnings across Xcode 26/27 SDKs).
private struct AudioSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// On-device realtime speech recognition engine powered by macOS 26+ Apple Neural Engine
/// `SpeechAnalyzer` (`SpeechTranscriber` + `SpeechDetector`), with:
/// - Live progressive streaming (`volatile` + `final` results) into the composer capsule
/// - Optional always-on local Wake Phrase standby mode with AirPods/Bluetooth Hi-Fi protection
/// - <20ms warm promotion from standby wake into Hold-to-Talk streaming
/// - Superwhisper-inspired synthesized 45ms tactile micro-chimes (zero external audio files)
/// - Safe CoreAudio output volume ducking ("Lower") with guaranteed restore on stop & teardown
///
/// Strictly local-first: zero cloud audio, zero network calls, zero credential access.
final class RealtimeVoiceEngine: @unchecked Sendable {
    enum ChimeKind: Sendable {
        case start
        case stop
    }

    // MARK: - Tuning Constants

    private static let minMeterInterval: CFAbsoluteTime = 1.0 / 60.0
    private static let silenceAutoCommitSeconds: CFAbsoluteTime = 1.45
    private static let continuousSilenceAutoCommitSeconds: CFAbsoluteTime = 1.15
    private static let maxStreamingDurationSeconds: CFAbsoluteTime = 45.0
    private static let maxEmptyWakeWaitSeconds: CFAbsoluteTime = 6.5
    private static let standbyIdleRecycleSeconds: CFAbsoluteTime = 45.0
    private static let finalizeTimeoutNanoseconds: UInt64 = 600_000_000 // 0.6s hard cap

    // MARK: - Callbacks (Always Invoked on Main Queue)

    var onAudioLevel: ((Float) -> Void)? {
        get { withLock { _onAudioLevel } }
        set { withLock { _onAudioLevel = newValue } }
    }

    var onModeChange: ((VoiceListeningMode) -> Void)? {
        get { withLock { _onModeChange } }
        set { withLock { _onModeChange = newValue } }
    }

    var onLiveTranscript: ((String, String) -> Void)? {
        get { withLock { _onLiveTranscript } }
        set { withLock { _onLiveTranscript = newValue } }
    }

    var onStatusChange: ((String?) -> Void)? {
        get { withLock { _onStatusChange } }
        set { withLock { _onStatusChange = newValue } }
    }

    var onWakeTriggered: ((String) -> Void)? {
        get { withLock { _onWakeTriggered } }
        set { withLock { _onWakeTriggered = newValue } }
    }

    var onCommitTranscript: ((String, Bool, Bool) -> Void)? {
        get { withLock { _onCommitTranscript } }
        set { withLock { _onCommitTranscript = newValue } }
    }

    /// Invoked on main queue the instant real non-echo user speech starts during continuous Voice Mode,
    /// enabling immediate TTS fade-out and active turn interruption before the full sentence commits.
    var onVoiceBargeIn: (() -> Void)? {
        get { withLock { _onVoiceBargeIn } }
        set { withLock { _onVoiceBargeIn = newValue } }
    }

    /// Invoked on main queue strictly after `AVAudioEngine.start()` succeeds AND the first live
    /// audio tap buffer arrives, guaranteeing `● Listening` never appears prematurely.
    var onCaptureReady: (() -> Void)? {
        get { withLock { _onCaptureReady } }
        set { withLock { _onCaptureReady = newValue } }
    }

    /// Invoked on main queue whenever an active capture stream disconnects to recycle/recover,
    /// so UI indicators drop `● Listening` back to `Connecting…` until the replacement stream flows.
    var onCaptureLost: (() -> Void)? {
        get { withLock { _onCaptureLost } }
        set { withLock { _onCaptureLost = newValue } }
    }

    /// Invoked on main queue on unrecoverable session failure (`(message, isMicrophonePermissionDenied)`).
    var onError: ((String, Bool) -> Void)? {
        get { withLock { _onError } }
        set { withLock { _onError = newValue } }
    }

    /// Invoked on main queue if `SpeechAnalyzer` becomes unavailable asynchronously while starting
    /// active streaming so the caller can fall back to `NativeVoiceRecorder` (`POST /api/transcribe`).
    var onFallbackRequired: ((String) -> Void)? {
        get { withLock { _onFallbackRequired } }
        set { withLock { _onFallbackRequired = newValue } }
    }

    // MARK: - Public Thread-Safe State

    var mode: VoiceListeningMode {
        withLock { _mode }
    }

    var isNativeSpeechAvailable: Bool {
        if #available(macOS 26.0, *) {
            return SpeechTranscriber.isAvailable && !withLock { _markedUnavailable }
        }
        return false
    }

    // MARK: - Internal State

    private let lock = NSLock()
    private let audioQueue = DispatchQueue(label: "dev.superspace.metal.realtime-voice.audio", qos: .userInitiated)
    private let watchdogQueue = DispatchQueue(label: "dev.superspace.metal.realtime-voice.watchdog", qos: .utility)

    private var _mode: VoiceListeningMode = .idle
    private var _generation: UInt64 = 0
    private var _markedUnavailable: Bool = false
    private var _isShuttingDown: Bool = false

    // Wake standby configuration
    private var _standbyDesired: Bool = false
    private var _standbyPhrase: String = "Hey Superspace"
    private var _standbyVocabulary: [String] = []

    // Active streaming options
    private var _autoCommitOnSilence: Bool = false
    private var _continuousMode: Bool = false
    private var _fastEndpointing: Bool = false
    private var _bargeInFiredForUtterance: Bool = false
    private var _utteranceStartTime: CFAbsoluteTime = 0
    private var _softCommitQuietUntil: CFAbsoluteTime = 0
    private var _lastSoftCommittedWords: Set<String> = []
    private var _continuousVocabulary: [String] = []
    private var _wakeTriggerPhrase: String? = nil
    private var _isCommitting: Bool = false
    private var _pendingRestartAfterCommit: (vocabulary: [String], autoCommit: Bool, continuous: Bool, fastEndpointing: Bool)? = nil

    // Raw & projected transcript tracking
    private var _rawCommitted: String = ""
    private var _rawVolatile: String = ""
    private var _consumedCommittedCount: Int = 0
    private var _baselineVolatilePrefix: String = ""
    private var _lastDisplayFinal: String = ""
    private var _lastDisplayVolatile: String = ""

    // Voice activity & silence watchdog timestamps
    private var _sessionStartTime: CFAbsoluteTime = 0
    private var _streamingStartTime: CFAbsoluteTime = 0
    private var _lastVoiceActivityTime: CFAbsoluteTime = 0
    private var _lastTranscriptChangeTime: CFAbsoluteTime = 0
    private var _lastStandbySpeechTime: CFAbsoluteTime = 0
    private var _speechDetected: Bool = false
    private var _receivedAnyTranscriptInSession: Bool = false
    private var _aecLoudWithoutTranscriptSeconds: Double = 0
    private var _aecDisabledFallbackForSession: Bool = false
    private var _plainEngineRetryAttemptedForSession: Bool = false
    private var _configChangeGuard = VoiceConfigChangeGuard()
    private var _engineStartedAt: CFAbsoluteTime = 0
    private var _lastAudioBufferTime: CFAbsoluteTime = 0
    private var _audioBuffersReceivedCount: Int = 0
    private var _didFireCaptureReadyForGeneration: Bool = false
    private var _transcriberRecoveryAttemptedForSession: Bool = false
    private var _lastActiveChannel: Int = 0

    // Perceptual RMS meter
    private var _smoothedLevel: Float = 0
    private var _lastMeterTime: CFAbsoluteTime = 0

    // Callbacks storage
    private var _onAudioLevel: ((Float) -> Void)?
    private var _onModeChange: ((VoiceListeningMode) -> Void)?
    private var _onLiveTranscript: ((String, String) -> Void)?
    private var _onStatusChange: ((String?) -> Void)?
    private var _onWakeTriggered: ((String) -> Void)?
    private var _onCommitTranscript: ((String, Bool, Bool) -> Void)?
    private var _onVoiceBargeIn: (() -> Void)?
    private var _onAcousticSoftDuckChanged: ((Bool) -> Void)?
    private var _onCaptureReady: (() -> Void)?
    private var _onCaptureLost: (() -> Void)?
    private var _onError: ((String, Bool) -> Void)?
    private var _onFallbackRequired: ((String) -> Void)?

    // Clean-AEC 60Hz acoustic onset soft-duck state (protected by `lock`)
    private var _aecOnsetFrames: Int = 0
    private var _aecSoftDuckActive: Bool = false
    private var _aecQuietSince: CFAbsoluteTime = 0

    var onAcousticSoftDuckChanged: ((Bool) -> Void)? {
        get { withLock { _onAcousticSoftDuckChanged } }
        set { withLock { _onAcousticSoftDuckChanged = newValue } }
    }

    /// Shared full-duplex playback nodes attached to the active Hardware AEC `AVAudioEngine`
    /// so macOS `VoiceProcessingIO` uses Ari's exact speaker waveform as its AEC reference signal.
    struct SharedAECPlaybackNodes: @unchecked Sendable {
        let engine: AVAudioEngine
        let playerNode: AVAudioPlayerNode
        let timePitchNode: AVAudioUnitTimePitch
        let sampleRate: Double
    }

    // Audio engine owned exclusively by `audioQueue` (and torn down in `deinit`)
    private var _engine: AVAudioEngine?
    private var _engineGeneration: UInt64 = 0
    private var _tapInstalled: Bool = false
    private var _engineUsingBuiltInOverride: Bool = false
    private var _engineConfigObserver: NSObjectProtocol?
    private var _pendingConfigRecycleWork: DispatchWorkItem?
    // Protected by `lock` so `VoiceOutputEngine` can safely read/detach across threads
    private var _sharedPlaybackNodes: SharedAECPlaybackNodes?
    private var _isHardwareAECActive: Bool = false
    private var _onSharedAudioEngineWillTeardown: (() -> Void)?

    var isHardwareAECActive: Bool {
        withLock { _isHardwareAECActive }
    }

    func currentSharedAECPlaybackNodes() -> SharedAECPlaybackNodes? {
        withLock { _sharedPlaybackNodes }
    }

    var onSharedAudioEngineWillTeardown: (() -> Void)? {
        get { withLock { _onSharedAudioEngineWillTeardown } }
        set { withLock { _onSharedAudioEngineWillTeardown = newValue } }
    }

    // Type-erased `@available(macOS 26.0, *)` analyzer session handle
    private var _analyzerSessionBox: AnyObject?
    private var _startupTask: Task<Void, Never>?
    private var _watchdogTimer: DispatchSourceTimer?

    // System output volume ducking snapshot (protected by `lock`)
    private struct DuckingEntry {
        let selector: AudioObjectPropertySelector
        let element: AudioObjectPropertyElement
        let originalVolume: Float32
    }
    private struct DuckingSnapshot {
        let deviceID: AudioDeviceID
        let entries: [DuckingEntry]
    }
    private var _duckingSnapshot: DuckingSnapshot?

    // Pre-synthesized 45ms tactile micro-chimes (zero external audio files)
    private let startChimeWAV: Data
    private let stopChimeWAV: Data
    private var _activeChimeSound: NSSound?

    // TTS voice-back echo guard: prevents built-in speakers from triggering our own passive wake word
    private var _isTTSPlaybackActive: Bool = false
    private var _ttsUsingSharedAEC: Bool = false
    private var _ttsHardGateWasActive: Bool = false
    private var _ttsAcousticTailUntil: CFAbsoluteTime = 0
    private var _ttsRecentWords: Set<String> = []
    private var _hasUnconfirmedEchoCandidate: Bool = false

    init() {
        self.startChimeWAV = Self.synthesizeChimeWAV(kind: .start)
        self.stopChimeWAV = Self.synthesizeChimeWAV(kind: .stop)
    }

    deinit {
        restoreSystemAudio()
        if let timer = _watchdogTimer {
            timer.cancel()
            _watchdogTimer = nil
        }
        _startupTask?.cancel()
        _startupTask = nil
        if #available(macOS 26.0, *), let session = _analyzerSessionBox as? AnalyzerSessionHandle {
            session.cancelImmediately()
        }
        _analyzerSessionBox = nil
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
    }

    // MARK: - Public Controls

    /// Coordinates voice-back TTS playback with passive wake-word listening and Voice Mode echo gating:
    /// - Restores system audio before Ari speaks (never ducks our own output).
    /// - Suppresses built-in speaker self-triggering during TTS + a 650ms acoustic tail.
    /// - Tracks whether TTS is routed through `SharedAECPlaybackNodes` (`usingSharedAEC`) so non-AEC
    ///   playback hard-gates `SpeechAnalyzer` input and makes self-hearing echo physically impossible.
    func setTTSPlaybackActive(_ active: Bool, spokenText: String?, usingSharedAEC: Bool? = nil) {
        if active {
            restoreSystemAudio()
        }
        let now = CFAbsoluteTimeGetCurrent()
        withLock {
            _isTTSPlaybackActive = active
            if let usingSharedAEC {
                _ttsUsingSharedAEC = usingSharedAEC
            }
            if active {
                _ttsAcousticTailUntil = now + VoiceEchoGatePolicy.acousticTailSeconds
                if let spokenText, !spokenText.isEmpty {
                    let words = VoiceBargeInFilter.words(in: spokenText, minLength: 2)
                    _ttsRecentWords = Set(words)
                }
            } else {
                // Preserve `_ttsUsingSharedAEC` for the ending playback and skip the 650ms tail
                // on genuine Shared-AEC barge-in so zero milliseconds of the user's interrupting sentence are muted!
                _ttsAcousticTailUntil = VoiceEchoGatePolicy.tailExpiryOnPlaybackEnd(
                    now: now,
                    bargeInFiredForUtterance: _bargeInFiredForUtterance,
                    isHardwareAECActive: _isHardwareAECActive,
                    ttsUsingSharedAEC: _ttsUsingSharedAEC
                )
            }
        }
    }

    private func isNonAECHardGateActiveLocked(now: CFAbsoluteTime) -> Bool {
        VoiceEchoGatePolicy.isNonAECHardGateActive(
            continuousMode: _continuousMode,
            isTTSPlaybackActive: _isTTSPlaybackActive,
            now: now,
            ttsAcousticTailUntil: _ttsAcousticTailUntil,
            isHardwareAECActive: _isHardwareAECActive,
            ttsUsingSharedAEC: _ttsUsingSharedAEC
        )
    }

    /// Synchronously updates whether the active TTS playback graph is attached to `SharedAECPlaybackNodes`.
    /// Called by `VoiceOutputEngine` before `node.play()` so non-AEC playback hard-gates immediately with zero race window.
    func setTTSUsingSharedAEC(_ usingSharedAEC: Bool) {
        withLock {
            _ttsUsingSharedAEC = usingSharedAEC
        }
    }

    /// Starts (or updates) always-on local Wake Phrase standby listening.
    func startStandbyWake(phrase: String, vocabulary: [String]) {
        guard #available(macOS 26.0, *), isNativeSpeechAvailable else { return }

        let cleanedPhrase = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePhrase = cleanedPhrase.isEmpty ? "Hey Superspace" : cleanedPhrase

        enum Action {
            case startFresh(UInt64)
            case updateContextOnly(AnyObject?)
            case noop
        }

        let action: Action = withLock {
            guard !_isShuttingDown else { return .noop }
            _standbyDesired = true
            _standbyPhrase = effectivePhrase
            _standbyVocabulary = vocabulary

            switch _mode {
            case .streaming:
                // Don't interrupt active dictation; standby will resume cleanly after commit/cancel.
                return .noop
            case .standbyWake:
                if _analyzerSessionBox != nil {
                    return .updateContextOnly(_analyzerSessionBox)
                }
                _generation &+= 1
                resetTranscriptTrackingLocked()
                return .startFresh(_generation)
            case .idle:
                _generation &+= 1
                _mode = .standbyWake
                _isCommitting = false
                resetTranscriptTrackingLocked()
                return .startFresh(_generation)
            }
        }

        switch action {
        case .noop:
            return
        case .updateContextOnly(let box):
            if let handle = box as? AnalyzerSessionHandle {
                Task {
                    await handle.updateVocabulary(vocabulary)
                }
            }
        case .startFresh(let gen):
            emitModeChange(.standbyWake)
            launchSession(
                generation: gen,
                targetMode: .standbyWake,
                vocabulary: vocabulary,
                preferBuiltInMicForBluetooth: true
            )
        }
    }

    /// Stops local Wake Phrase standby mode (without cancelling active dictation if currently streaming).
    func stopStandbyWake() {
        let shouldTearDown: Bool = withLock {
            _standbyDesired = false
            guard _mode == .standbyWake else { return false }
            _generation &+= 1
            _mode = .idle
            resetTranscriptTrackingLocked()
            return true
        }
        guard shouldTearDown else { return }

        tearDownActiveSession(cancelAnalyzer: true)
        emitAudioLevel(0)
        emitLiveTranscript("", "")
        emitModeChange(.idle)
    }

    /// Starts realtime streaming immediately. If already warm in `.standbyWake`, promotes the live
    /// analyzer stream with <20ms latency. Returns `false` if native `SpeechAnalyzer` is unavailable.
    /// Pass `continuousMode: true` for dedicated full-duplex Voice Mode (no volume ducking, no chimes,
    /// Bluetooth Hi-Fi preservation, echo-safe barge-in, and zero-teardown utterance commits).
    @discardableResult
    func startStreaming(vocabulary: [String], autoCommitOnSilence: Bool, continuousMode: Bool = false, fastEndpointing: Bool = false) -> Bool {
        guard #available(macOS 26.0, *), isNativeSpeechAvailable else {
            return false
        }

        enum Action {
            case promoteWarm(AnyObject?, captureAlreadyFlowing: Bool)
            case startFresh(UInt64)
            case alreadyStreaming(restoreAudio: Bool, captureAlreadyFlowing: Bool)
            case queuedBehindCommit
            case unavailable
        }

        let now = CFAbsoluteTimeGetCurrent()
        let action: Action = withLock {
            guard !_isShuttingDown else { return .unavailable }
            // Serialize restart behind an in-flight `stopAndCommit()` so rapid mute -> unmute
            // never drops the utterance currently finalizing!
            if _isCommitting {
                _pendingRestartAfterCommit = (vocabulary: vocabulary, autoCommit: autoCommitOnSilence, continuous: continuousMode, fastEndpointing: fastEndpointing)
                return .queuedBehindCommit
            }
            if _mode == .streaming {
                let wasNonContinuous = !_continuousMode
                _autoCommitOnSilence = autoCommitOnSilence
                _continuousMode = continuousMode
                _fastEndpointing = fastEndpointing
                _continuousVocabulary = vocabulary
                _bargeInFiredForUtterance = false
                let flowing = _audioBuffersReceivedCount > 0 && _didFireCaptureReadyForGeneration
                return .alreadyStreaming(
                    restoreAudio: continuousMode && wasNonContinuous,
                    captureAlreadyFlowing: flowing
                )
            }

            // Warm promotion from active standby session (<20ms latency!)
            // Skip warm promotion when entering continuous Voice Mode on built-in speakers without Hardware AEC,
            // so Voice Mode gets a fresh full-duplex `VoiceProcessingIO` engine!
            // Dedicated Pilot Mode (`fastEndpointing == true`) plays zero TTS and wants clean non-AEC mic audio.
            let wantHardwareAEC = continuousMode && !fastEndpointing
            let needsFreshAECEngine = wantHardwareAEC && Self.canUseHardwareVoiceProcessingAEC() && !_isHardwareAECActive
            if _mode == .standbyWake, let existing = _analyzerSessionBox, !_isCommitting, !needsFreshAECEngine {
                _mode = .streaming
                _autoCommitOnSilence = autoCommitOnSilence
                _continuousMode = continuousMode
                _fastEndpointing = fastEndpointing
                _continuousVocabulary = vocabulary
                _bargeInFiredForUtterance = false
                _utteranceStartTime = 0
                _wakeTriggerPhrase = nil
                _consumedCommittedCount = _rawCommitted.count
                _baselineVolatilePrefix = _rawVolatile
                _lastDisplayFinal = ""
                _lastDisplayVolatile = ""
                _streamingStartTime = now
                _lastVoiceActivityTime = now
                _lastTranscriptChangeTime = 0
                _smoothedLevel = 0
                _lastMeterTime = 0
                let flowing = _audioBuffersReceivedCount > 0
                _didFireCaptureReadyForGeneration = flowing
                return .promoteWarm(existing, captureAlreadyFlowing: flowing)
            }

            _generation &+= 1
            _mode = .streaming
            _autoCommitOnSilence = autoCommitOnSilence
            _continuousMode = continuousMode
            _fastEndpointing = fastEndpointing
            _continuousVocabulary = vocabulary
            _bargeInFiredForUtterance = false
            _utteranceStartTime = 0
            _wakeTriggerPhrase = nil
            _isCommitting = false
            _aecDisabledFallbackForSession = false
            _plainEngineRetryAttemptedForSession = false
            _configChangeGuard.reset()
            _transcriberRecoveryAttemptedForSession = false
            resetTranscriptTrackingLocked()
            _streamingStartTime = now
            _lastVoiceActivityTime = now
            return .startFresh(_generation)
        }

        switch action {
        case .unavailable:
            return false
        case .queuedBehindCommit:
            return true
        case .alreadyStreaming(let restoreAudio, let captureAlreadyFlowing):
            if restoreAudio { restoreSystemAudio() }
            if captureAlreadyFlowing {
                emitCaptureReady()
            } else {
                emitStatusChange("Connecting…")
            }
            ensureWatchdogRunning()
            return true
        case .promoteWarm(let box, let captureAlreadyFlowing):
            if !continuousMode {
                playChime(.start)
                duckSystemAudio()
            } else {
                restoreSystemAudio()
            }
            emitModeChange(.streaming)
            emitLiveTranscript("", "")
            if captureAlreadyFlowing {
                emitCaptureReady()
            } else {
                emitStatusChange("Connecting…")
            }
            ensureWatchdogRunning()
            if let handle = box as? AnalyzerSessionHandle {
                Task {
                    await handle.updateVocabulary(vocabulary)
                }
            }
            return true
        case .startFresh(let gen):
            if !continuousMode {
                playChime(.start)
                duckSystemAudio()
            } else {
                restoreSystemAudio()
            }
            emitModeChange(.streaming)
            emitStatusChange("Connecting…")
            emitLiveTranscript("", "")
            launchSession(
                generation: gen,
                targetMode: .streaming,
                vocabulary: vocabulary,
                preferBuiltInMicForBluetooth: continuousMode,
                enableHardwareAEC: continuousMode && !fastEndpointing
            )
            return true
        }
    }

    /// Soft-commits the current spoken utterance in continuous Voice Mode without tearing down
    /// `AVAudioEngine` or `SpeechAnalyzer`, keeping full-duplex listening hot at 0ms latency.
    func commitContinuousUtteranceNow() {
        let now = CFAbsoluteTimeGetCurrent()
        let committedText: String? = withLock {
            guard _mode == .streaming, !_isCommitting else { return nil }
            let projected = projectCurrentDisplayTranscriptLocked()
            let rawCombined = Self.joinTranscript(projected.finalText, projected.volatileText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var combined = rawCombined
            if _hasUnconfirmedEchoCandidate {
                let decision = VoiceBargeInFilter.evaluate(
                    candidateText: rawCombined,
                    ttsSpokenWords: _ttsRecentWords,
                    usingBuiltInSpeaker: Self.isDefaultOutputBuiltInSpeaker()
                )
                if decision != .allowBargeIn {
                    combined = ""
                }
            }
            if combined.rangeOfCharacter(from: .alphanumerics) == nil {
                combined = ""
            }
            _consumedCommittedCount = _rawCommitted.count
            _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
            _lastSoftCommittedWords = Set(VoiceBargeInFilter.words(in: combined, minLength: 2))
            let quietWindow: CFAbsoluteTime = _fastEndpointing ? 0.55 : 1.8
            _softCommitQuietUntil = combined.isEmpty ? 0 : (now + quietWindow)
            _hasUnconfirmedEchoCandidate = false
            _lastDisplayFinal = ""
            _lastDisplayVolatile = ""
            _bargeInFiredForUtterance = false
            _utteranceStartTime = 0
            _streamingStartTime = now
            _lastVoiceActivityTime = now
            _lastTranscriptChangeTime = 0
            return combined
        }
        guard let text = committedText else { return }
        emitLiveTranscript("", "")
        guard !text.isEmpty else { return }
        let isCancel = WakePhraseMatcher.isCancelPhrase(text)
        emitCommitTranscript(text, autoSendEligible: !isCancel, originatedInVoiceMode: true)
    }

    /// Finalizes active streaming with a 0.6s safety timeout, plays `.stop` chime, restores output
    /// volume, emits `onCommitTranscript`, and resumes `.standbyWake` if enabled.
    func stopAndCommit() {
        guard #available(macOS 26.0, *) else { return }

        struct CommitContext {
            let generation: UInt64
            let session: AnalyzerSessionHandle?
            let resumeStandby: Bool
            let standbyPhrase: String
            let standbyVocab: [String]
        }

        let ctx: CommitContext? = withLock {
            // Rapid mute -> unmute -> mute must cancel any queued post-commit restart!
            _pendingRestartAfterCommit = nil
            guard _mode == .streaming, !_isCommitting else { return nil }
            _isCommitting = true
            let handle = _analyzerSessionBox as? AnalyzerSessionHandle
            return CommitContext(
                generation: _generation,
                session: handle,
                resumeStandby: _standbyDesired && !_isShuttingDown,
                standbyPhrase: _standbyPhrase,
                standbyVocab: _standbyVocabulary
            )
        }
        guard let ctx else { return }

        let wasContinuous = withLock { _continuousMode }
        // Immediate tactile feedback & audio restoration on stop/key-release
        if !wasContinuous {
            playChime(.stop)
        }
        restoreSystemAudio()
        emitAudioLevel(0)

        // Stop feeding new audio buffers immediately
        audioQueue.async { [weak self] in
            self?.tearDownEngineOnAudioQueue()
        }
        ctx.session?.finishInputStream()

        Task { [weak self] in
            guard let self else { return }

            // Race finalization against a hard 0.6s safety cap so releasing Right ⌥ never hangs
            if let session = ctx.session {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await session.finalizeAndWaitForDrain()
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: Self.finalizeTimeoutNanoseconds)
                    }
                    _ = await group.next()
                    group.cancelAll()
                }
                session.cancelImmediately()
            }

            struct FinalizedCommit {
                let text: String
                let autoSendEligible: Bool
                let originatedInVoiceMode: Bool
                let shouldResumeStandby: Bool
                let phrase: String
                let vocab: [String]
                let pendingRestart: (vocabulary: [String], autoCommit: Bool, continuous: Bool, fastEndpointing: Bool)?
            }

            let commitResult: FinalizedCommit? = self.withLock {
                guard self._generation == ctx.generation, self._isCommitting else { return nil }
                let projected = self.projectCurrentDisplayTranscriptLocked()
                var combined = Self.joinTranscript(projected.finalText, projected.volatileText)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if self._hasUnconfirmedEchoCandidate {
                    let decision = VoiceBargeInFilter.evaluate(
                        candidateText: combined,
                        ttsSpokenWords: self._ttsRecentWords,
                        usingBuiltInSpeaker: Self.isDefaultOutputBuiltInSpeaker()
                    )
                    if decision != .allowBargeIn {
                        combined = ""
                    }
                }
                if combined.rangeOfCharacter(from: .alphanumerics) == nil {
                    combined = ""
                }
                let isCancel = WakePhraseMatcher.isCancelPhrase(combined)
                let pendingRestart = self._isShuttingDown ? nil : self._pendingRestartAfterCommit
                self._pendingRestartAfterCommit = nil
                let resume = (pendingRestart == nil) && self._standbyDesired && !self._isShuttingDown

                self._generation &+= 1
                self._mode = .idle
                self._continuousMode = false
                self._bargeInFiredForUtterance = false
                self._utteranceStartTime = 0
                self._isCommitting = false
                self._analyzerSessionBox = nil
                self._startupTask?.cancel()
                self._startupTask = nil
                self._configChangeGuard.reset()
                self._transcriberRecoveryAttemptedForSession = false
                self.resetTranscriptTrackingLocked()

                let wasVoiceMode = self._continuousMode
                return FinalizedCommit(
                    text: combined,
                    autoSendEligible: !isCancel,
                    originatedInVoiceMode: wasVoiceMode,
                    shouldResumeStandby: resume,
                    phrase: self._standbyPhrase,
                    vocab: self._standbyVocabulary,
                    pendingRestart: pendingRestart
                )
            }

            // Never stop a newer generation's watchdog if our generation was superseded!
            guard let result = commitResult else { return }
            self.stopWatchdog()

            self.emitLiveTranscript("", "")
            self.emitModeChange(.idle)
            self.emitCommitTranscript(
                result.text,
                autoSendEligible: result.autoSendEligible,
                originatedInVoiceMode: result.originatedInVoiceMode
            )

            if let restart = result.pendingRestart {
                _ = self.startStreaming(
                    vocabulary: restart.vocabulary,
                    autoCommitOnSilence: restart.autoCommit,
                    continuousMode: restart.continuous,
                    fastEndpointing: restart.fastEndpointing
                )
            } else if result.shouldResumeStandby {
                self.startStandbyWake(phrase: result.phrase, vocabulary: result.vocab)
            }
        }
    }

    /// Cancels active streaming immediately without committing text, restores volume, and resumes
    /// `.standbyWake` if enabled.
    func cancelStreaming() {
        let resumeInfo: (shouldResume: Bool, phrase: String, vocab: [String]) = withLock {
            _pendingRestartAfterCommit = nil
            guard _mode == .streaming else {
                return (false, _standbyPhrase, _standbyVocabulary)
            }
            _generation &+= 1
            _mode = .idle
            _continuousMode = false
            _bargeInFiredForUtterance = false
            _utteranceStartTime = 0
            _isCommitting = false
            _configChangeGuard.reset()
            _transcriberRecoveryAttemptedForSession = false
            resetTranscriptTrackingLocked()
            return (_standbyDesired && !_isShuttingDown, _standbyPhrase, _standbyVocabulary)
        }

        restoreSystemAudio()
        tearDownActiveSession(cancelAnalyzer: true)
        emitAudioLevel(0)
        emitLiveTranscript("", "")
        emitModeChange(.idle)

        if resumeInfo.shouldResume {
            startStandbyWake(phrase: resumeInfo.phrase, vocabulary: resumeInfo.vocab)
        }
    }

    /// Full teardown for window close / app termination. Always restores system output volume.
    func shutdown() {
        withLock {
            _isShuttingDown = true
            _standbyDesired = false
            _pendingRestartAfterCommit = nil
            _generation &+= 1
            _mode = .idle
            _continuousMode = false
            _bargeInFiredForUtterance = false
            _utteranceStartTime = 0
            _isCommitting = false
            _configChangeGuard.reset()
            _transcriberRecoveryAttemptedForSession = false
            resetTranscriptTrackingLocked()
        }
        restoreSystemAudio()
        tearDownActiveSession(cancelAnalyzer: true)
        emitAudioLevel(0)
        emitLiveTranscript("", "")
        emitModeChange(.idle)
    }

    // MARK: - Tactile Micro-Chimes & CoreAudio Output Volume Ducking

    /// Plays a 45ms synthesized glassy harmonic sine-bell at low gain (`0.10`), zero external files.
    func playChime(_ kind: ChimeKind) {
        let wavData = (kind == .start) ? startChimeWAV : stopChimeWAV
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard let sound = NSSound(data: wavData) else { return }
            sound.volume = 1.0
            self._activeChimeSound = sound
            sound.play()
        }
    }

    /// Gently lowers the default macOS output volume by 55% if > 0.18 and unmuted.
    /// Completely non-throwing and safe on HDMI/external DACs without scalar volume control.
    func duckSystemAudio() {
        lock.lock()
        let alreadyDucked = (_duckingSnapshot != nil)
        lock.unlock()
        guard !alreadyDucked else { return }

        guard let outputDeviceID = Self.defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return
        }
        if Self.isOutputDeviceMuted(outputDeviceID) {
            return
        }

        let controls = Self.discoverSettableVolumeControls(deviceID: outputDeviceID)
        guard !controls.isEmpty else { return }

        // Only duck when current volume is above 0.18 so quiet setups aren't muted into silence.
        guard let maxCurrent = controls.map(\.originalVolume).max(), maxCurrent > 0.18 else {
            return
        }

        var applied: [DuckingEntry] = []
        for entry in controls {
            let lowered = Float32(max(0.05, entry.originalVolume * 0.45))
            if Self.setVolumeScalar(deviceID: outputDeviceID, selector: entry.selector, element: entry.element, value: lowered) {
                applied.append(entry)
            }
        }

        guard !applied.isEmpty else { return }
        lock.lock()
        if _duckingSnapshot == nil {
            _duckingSnapshot = DuckingSnapshot(deviceID: outputDeviceID, entries: applied)
        }
        lock.unlock()
    }

    /// Restores the exact output volume saved by `duckSystemAudio()`. Safe to call repeatedly.
    func restoreSystemAudio() {
        lock.lock()
        let snapshot = _duckingSnapshot
        _duckingSnapshot = nil
        lock.unlock()

        guard let snapshot else { return }
        for entry in snapshot.entries {
            _ = Self.setVolumeScalar(
                deviceID: snapshot.deviceID,
                selector: entry.selector,
                element: entry.element,
                value: entry.originalVolume
            )
        }
    }

    // MARK: - macOS 26+ SpeechAnalyzer Session Management

    @available(macOS 26.0, *)
    private final class AnalyzerSessionHandle: @unchecked Sendable {
        let analyzer: SpeechAnalyzer
        let transcriber: SpeechTranscriber
        let detector: SpeechDetector
        let continuation: AsyncStream<AnalyzerInput>.Continuation

        private let stateLock = NSLock()
        private var _transcriberTask: Task<Void, Never>?
        private var _detectorTask: Task<Void, Never>?
        private var _finishedInput = false

        init(
            analyzer: SpeechAnalyzer,
            transcriber: SpeechTranscriber,
            detector: SpeechDetector,
            continuation: AsyncStream<AnalyzerInput>.Continuation
        ) {
            self.analyzer = analyzer
            self.transcriber = transcriber
            self.detector = detector
            self.continuation = continuation
        }

        func setTasks(transcriberTask: Task<Void, Never>, detectorTask: Task<Void, Never>) {
            stateLock.lock()
            _transcriberTask = transcriberTask
            _detectorTask = detectorTask
            stateLock.unlock()
        }

        func finishInputStream() {
            stateLock.lock()
            let shouldFinish = !_finishedInput
            _finishedInput = true
            stateLock.unlock()
            if shouldFinish {
                continuation.finish()
            }
        }

        func updateVocabulary(_ vocabulary: [String]) async {
            let context = AnalysisContext()
            if !vocabulary.isEmpty {
                context.contextualStrings[.general] = vocabulary
            }
            try? await analyzer.setContext(context)
        }

        func finalizeAndWaitForDrain() async {
            finishInputStream()
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            let tTask = stateLock.withLock { _transcriberTask }
            _ = await tTask?.value
        }

        func cancelImmediately() {
            finishInputStream()
            stateLock.lock()
            let tTask = _transcriberTask
            let dTask = _detectorTask
            _transcriberTask = nil
            _detectorTask = nil
            stateLock.unlock()
            tTask?.cancel()
            dTask?.cancel()
            let analyzerRef = analyzer
            Task.detached(priority: .utility) {
                await analyzerRef.cancelAndFinishNow()
            }
        }
    }

    @available(macOS 26.0, *)
    private func launchSession(
        generation: UInt64,
        targetMode: VoiceListeningMode,
        vocabulary: [String],
        preferBuiltInMicForBluetooth: Bool,
        enableHardwareAEC: Bool = false
    ) {
        // Atomically validate generation + detach previous session resources under lock so a stale
        // recovery can NEVER tear down a newer recording session!
        let detached: (startupTask: Task<Void, Never>?, box: AnyObject?)? = withLock {
            guard _generation == generation, !_isShuttingDown else { return nil }
            let t = _startupTask
            let b = _analyzerSessionBox
            _startupTask = nil
            _analyzerSessionBox = nil
            return (t, b)
        }
        guard let detached else { return }

        stopWatchdog()
        detached.startupTask?.cancel()
        if let handle = detached.box as? AnalyzerSessionHandle {
            handle.cancelImmediately()
        }
        audioQueue.async { [weak self] in
            self?.tearDownEngineOnAudioQueue(ifGenerationLessThan: generation)
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSessionSetup(
                generation: generation,
                targetMode: targetMode,
                vocabulary: vocabulary,
                preferBuiltInMicForBluetooth: preferBuiltInMicForBluetooth,
                enableHardwareAEC: enableHardwareAEC
            )
        }
        withLock {
            if _generation == generation && !_isShuttingDown {
                _startupTask = task
            } else {
                task.cancel()
            }
        }
    }

    @available(macOS 26.0, *)
    private func runSessionSetup(
        generation: UInt64,
        targetMode: VoiceListeningMode,
        vocabulary: [String],
        preferBuiltInMicForBluetooth: Bool,
        enableHardwareAEC: Bool = false
    ) async {
        // 1. Verify microphone permission cleanly
        let micGranted = await ensureMicrophoneAccess(generation: generation)
        guard micGranted else {
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "Allow Microphone in System Settings",
                triggerFallback: false,
                isMicrophonePermissionDenied: true
            )
            return
        }
        guard isGenerationCurrent(generation) else { return }

        // 2. Verify SpeechTranscriber availability & resolve locale
        guard SpeechTranscriber.isAvailable else {
            withLock { _markedUnavailable = true }
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "On-device SpeechAnalyzer unavailable",
                triggerFallback: (targetMode == .streaming)
            )
            return
        }

        let supportedLocales = await SpeechTranscriber.supportedLocales
        var resolvedLocale: Locale
        if let deterministic = VoiceAudioDSP.resolveDeterministicSpeechLocale(
            preferred: Locale.current,
            supported: supportedLocales
        ) {
            resolvedLocale = deterministic
        } else if let current = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
            resolvedLocale = current
        } else if let enUS = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en_US")) {
            resolvedLocale = enUS
        } else if let first = supportedLocales.sorted(by: { $0.identifier < $1.identifier }).first {
            resolvedLocale = first
        } else {
            withLock { _markedUnavailable = true }
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "No supported on-device speech locale",
                triggerFallback: (targetMode == .streaming)
            )
            return
        }
        guard isGenerationCurrent(generation) else { return }

        // Ensure locale asset slot is reserved cleanly if not already reserved.
        // If `AssetInventory.reserve(locale:)` throws (e.g. macOS 5-locale cap reached),
        // fall back cleanly to an already-reserved or already-installed locale (preferring en_US / en_GB).
        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(resolvedLocale) {
            do {
                try await AssetInventory.reserve(locale: resolvedLocale)
            } catch {
                fputs("[Superspace] AssetInventory.reserve(\(resolvedLocale.identifier)) failed: \(error.localizedDescription)\n", stderr)
                let installed = await SpeechTranscriber.installedLocales
                let fallbackCandidates = reserved + installed.filter { !reserved.contains($0) }
                if let fallbackLocale = VoiceAudioDSP.pickPreferredFallbackLocale(
                    from: fallbackCandidates,
                    preferred: resolvedLocale
                ) {
                    resolvedLocale = fallbackLocale
                }
            }
        }
        guard isGenerationCurrent(generation) else { return }

        // 3. Configure progressive transcriber (volatile + fast results) + speech detector
        var preset = SpeechTranscriber.Preset.progressiveTranscription
        preset.reportingOptions.insert(.volatileResults)
        preset.reportingOptions.insert(.fastResults)

        let transcriber = SpeechTranscriber(locale: resolvedLocale, preset: preset)
        let detector = SpeechDetector(
            detectionOptions: .init(sensitivityLevel: .medium),
            reportResults: true
        )

        // 4. Verify / install on-device Apple Neural Engine voice model via AssetInventory
        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        switch assetStatus {
        case .installed:
            break
        case .supported, .downloading:
            emitStatusChange("Preparing on-device voice model…")
            do {
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch {
                handleSessionFailure(
                    generation: generation,
                    targetMode: targetMode,
                    message: "On-device voice model unavailable",
                    triggerFallback: (targetMode == .streaming)
                )
                return
            }
            guard isGenerationCurrent(generation) else { return }
            emitStatusChange(nil)
        case .unsupported:
            withLock { _markedUnavailable = true }
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "On-device voice model unsupported",
                triggerFallback: (targetMode == .streaming)
            )
            return
        @unknown default:
            break
        }

        // 5. Build SpeechAnalyzer + contextual vocabulary ("Supervocab")
        let modules: [any SpeechModule] = [transcriber, detector]
        let analyzer = SpeechAnalyzer(
            modules: modules,
            options: .init(priority: .userInitiated, modelRetention: .lingering)
        )

        if !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try? await analyzer.setContext(context)
        }
        guard isGenerationCurrent(generation) else {
            await analyzer.cancelAndFinishNow()
            return
        }

        // 6. Prepare AVAudioEngine (with AirPods/Bluetooth Hi-Fi protection & optional Hardware AEC)
        let preparedAudio: (engine: AVAudioEngine, hardwareFormat: AVAudioFormat, sharedNodes: SharedAECPlaybackNodes?)
        do {
            preparedAudio = try await prepareAudioEngine(
                preferBuiltInMicForBluetooth: preferBuiltInMicForBluetooth,
                enableHardwareAEC: enableHardwareAEC
            )
        } catch {
            await analyzer.cancelAndFinishNow()
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: error.localizedDescription.isEmpty ? "No audio input device available" : error.localizedDescription,
                triggerFallback: false
            )
            return
        }

        guard isGenerationCurrent(generation) else {
            let engineBox = AudioSendableBox(value: preparedAudio.engine)
            audioQueue.async {
                engineBox.value.stop()
                engineBox.value.reset()
            }
            await analyzer.cancelAndFinishNow()
            return
        }

        // 7. Negotiate optimal analyzer audio format & prepare analyzer
        let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: modules,
            considering: preparedAudio.hardwareFormat
        )
        guard let targetFormat = bestFormat ?? AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else {
            await analyzer.cancelAndFinishNow()
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "Could not configure speech audio format",
                triggerFallback: (targetMode == .streaming)
            )
            return
        }

        do {
            try await analyzer.prepareToAnalyze(in: targetFormat)
        } catch {
            await analyzer.cancelAndFinishNow()
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "SpeechAnalyzer preparation failed",
                triggerFallback: (targetMode == .streaming)
            )
            return
        }
        guard isGenerationCurrent(generation) else {
            await analyzer.cancelAndFinishNow()
            return
        }

        // 8. Wire AsyncStream<AnalyzerInput> and launch transcriber + detector consumers
        let (inputSequence, continuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )
        let handle = AnalyzerSessionHandle(
            analyzer: analyzer,
            transcriber: transcriber,
            detector: detector,
            continuation: continuation
        )

        let transcriberTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { break }
                    self.handleTranscriberResult(
                        text: String(result.text.characters),
                        isFinal: result.isFinal,
                        generation: generation
                    )
                }
                self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: nil)
            } catch is CancellationError {
                // Only treat CancellationError as expected teardown when OUR task was cancelled.
                // SpeechAnalyzer can propagate internal failures as CancellationError to result streams!
                if !Task.isCancelled {
                    self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: CancellationError())
                }
            } catch {
                self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: error)
            }
        }

        let detectorTask = Task { [weak self] in
            do {
                for try await result in detector.results {
                    guard let self else { break }
                    self.handleDetectorResult(
                        speechDetected: result.speechDetected,
                        generation: generation
                    )
                }
            } catch {
                // Cancellation or stream completion ends the detector loop cleanly.
            }
        }
        handle.setTasks(transcriberTask: transcriberTask, detectorTask: detectorTask)

        do {
            try await analyzer.start(inputSequence: inputSequence)
        } catch {
            handle.cancelImmediately()
            handleSessionFailure(
                generation: generation,
                targetMode: targetMode,
                message: "Could not start SpeechAnalyzer",
                triggerFallback: (targetMode == .streaming)
            )
            return
        }

        let installed = withLock { () -> Bool in
            guard _generation == generation, !_isShuttingDown else { return false }
            _analyzerSessionBox = handle
            let now = CFAbsoluteTimeGetCurrent()
            _sessionStartTime = now
            if _mode == .streaming && _streamingStartTime == 0 {
                _streamingStartTime = now
                _lastVoiceActivityTime = now
            }
            return true
        }
        guard installed else {
            handle.cancelImmediately()
            return
        }

        // 9. Install AVAudioEngine input tap & start capturing (with automatic non-VP retry if CoreAudio VP fails on start)
        do {
            try await startAudioCaptureTap(
                engine: preparedAudio.engine,
                hardwareFormat: preparedAudio.hardwareFormat,
                sharedNodes: preparedAudio.sharedNodes,
                targetFormat: targetFormat,
                continuation: continuation,
                generation: generation
            )
        } catch {
            if preparedAudio.sharedNodes != nil, isGenerationCurrent(generation) {
                // Retry once without VoiceProcessingIO so unusual CoreAudio setups never fail to capture mic!
                withLock { _aecDisabledFallbackForSession = true }
                do {
                    let plainAudio = try await prepareAudioEngine(
                        preferBuiltInMicForBluetooth: preferBuiltInMicForBluetooth,
                        enableHardwareAEC: false
                    )
                    guard isGenerationCurrent(generation) else {
                        let engineBox = AudioSendableBox(value: plainAudio.engine)
                        audioQueue.async {
                            engineBox.value.stop()
                            engineBox.value.reset()
                        }
                        handle.cancelImmediately()
                        return
                    }
                    let retryBest = await SpeechAnalyzer.bestAvailableAudioFormat(
                        compatibleWith: modules,
                        considering: plainAudio.hardwareFormat
                    )
                    var activeTargetFormat = targetFormat
                    var activeContinuation = continuation

                    if let retryTarget = retryBest, retryTarget != targetFormat {
                        // Re-prepare a fresh SpeechAnalyzer for the plain-audio hardware format so sample rate/channels align cleanly.
                        handle.cancelImmediately()
                        let retryTranscriber = SpeechTranscriber(locale: resolvedLocale, preset: preset)
                        let retryDetector = SpeechDetector(
                            detectionOptions: .init(sensitivityLevel: .medium),
                            reportResults: true
                        )
                        let retryModules: [any SpeechModule] = [retryTranscriber, retryDetector]
                        let retryAnalyzer = SpeechAnalyzer(
                            modules: retryModules,
                            options: .init(priority: .userInitiated, modelRetention: .lingering)
                        )
                        if !vocabulary.isEmpty {
                            let context = AnalysisContext()
                            context.contextualStrings[.general] = vocabulary
                            try? await retryAnalyzer.setContext(context)
                        }
                        try await retryAnalyzer.prepareToAnalyze(in: retryTarget)
                        let (retrySeq, retryCont) = AsyncStream<AnalyzerInput>.makeStream(
                            bufferingPolicy: .bufferingNewest(64)
                        )
                        let newHandle = AnalyzerSessionHandle(
                            analyzer: retryAnalyzer,
                            transcriber: retryTranscriber,
                            detector: retryDetector,
                            continuation: retryCont
                        )
                        let retryTranscriberTask = Task { [weak self] in
                            do {
                                for try await result in retryTranscriber.results {
                                    guard let self else { break }
                                    self.handleTranscriberResult(
                                        text: String(result.text.characters),
                                        isFinal: result.isFinal,
                                        generation: generation
                                    )
                                }
                                self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: nil)
                            } catch is CancellationError {
                                if !Task.isCancelled {
                                    self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: CancellationError())
                                }
                            } catch {
                                self?.handleTranscriberStreamEndedUnexpectedly(generation: generation, error: error)
                            }
                        }
                        let retryDetectorTask = Task { [weak self] in
                            do {
                                for try await result in retryDetector.results {
                                    guard let self else { break }
                                    self.handleDetectorResult(
                                        speechDetected: result.speechDetected,
                                        generation: generation
                                    )
                                }
                            } catch {
                                // Cancellation or completion
                            }
                        }
                        newHandle.setTasks(transcriberTask: retryTranscriberTask, detectorTask: retryDetectorTask)
                        do {
                            try await retryAnalyzer.start(inputSequence: retrySeq)
                        } catch {
                            newHandle.cancelImmediately()
                            throw error
                        }
                        let swapped = withLock { () -> Bool in
                            guard _generation == generation, !_isShuttingDown else { return false }
                            _analyzerSessionBox = newHandle
                            return true
                        }
                        guard swapped else {
                            newHandle.cancelImmediately()
                            return
                        }
                        activeTargetFormat = retryTarget
                        activeContinuation = retryCont
                    }

                    try await startAudioCaptureTap(
                        engine: plainAudio.engine,
                        hardwareFormat: plainAudio.hardwareFormat,
                        sharedNodes: nil,
                        targetFormat: activeTargetFormat,
                        continuation: activeContinuation,
                        generation: generation
                    )
                } catch {
                    handle.cancelImmediately()
                    handleSessionFailure(
                        generation: generation,
                        targetMode: targetMode,
                        message: error.localizedDescription.isEmpty ? "Could not start microphone capture" : error.localizedDescription,
                        triggerFallback: false
                    )
                    return
                }
            } else {
                handle.cancelImmediately()
                handleSessionFailure(
                    generation: generation,
                    targetMode: targetMode,
                    message: error.localizedDescription.isEmpty ? "Could not start microphone capture" : error.localizedDescription,
                    triggerFallback: false
                )
                return
            }
        }

        ensureWatchdogRunning()
    }

    // MARK: - Transcriber & Detector Result Handling

    @available(macOS 26.0, *)
    private func handleTranscriberStreamEndedUnexpectedly(generation: UInt64, error: Error?) {
        enum RecoveryAction {
            case ignore
            case recoverOnce(nextGen: UInt64, vocab: [String], continuous: Bool, pendingText: String)
            case fail(message: String)
        }

        let action: RecoveryAction = withLock {
            guard _generation == generation,
                  _mode == .streaming,
                  !_isCommitting,
                  !_isShuttingDown else {
                return .ignore
            }
            if !_transcriberRecoveryAttemptedForSession {
                _transcriberRecoveryAttemptedForSession = true
                if _isHardwareAECActive {
                    _aecDisabledFallbackForSession = true
                }
                let projected = projectCurrentDisplayTranscriptLocked()
                var pendingText = Self.joinTranscript(projected.finalText, projected.volatileText)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if _hasUnconfirmedEchoCandidate || pendingText.rangeOfCharacter(from: .alphanumerics) == nil {
                    pendingText = ""
                }
                _generation &+= 1
                resetTranscriptTrackingLocked()
                _bargeInFiredForUtterance = false
                _utteranceStartTime = 0
                return .recoverOnce(
                    nextGen: _generation,
                    vocab: _continuousVocabulary,
                    continuous: _continuousMode,
                    pendingText: pendingText
                )
            }
            return .fail(message: "Speech recognition interrupted — tap mic to retry")
        }

        switch action {
        case .ignore:
            return
        case .recoverOnce(let nextGen, let vocab, let continuous, let pendingText):
            let detail = error?.localizedDescription ?? "unexpected EOF"
            fputs("[Superspace] SpeechTranscriber stream ended unexpectedly (\(detail)); recovering once without Hardware AEC\n", stderr)
            emitCaptureLost()
            emitLiveTranscript("", "")
            if !pendingText.isEmpty {
                let isCancel = WakePhraseMatcher.isCancelPhrase(pendingText)
                emitCommitTranscript(pendingText, autoSendEligible: !isCancel, originatedInVoiceMode: continuous)
            }
            emitStatusChange("Connecting…")
            launchSession(
                generation: nextGen,
                targetMode: .streaming,
                vocabulary: vocab,
                preferBuiltInMicForBluetooth: continuous,
                enableHardwareAEC: false
            )
        case .fail(let message):
            let detail = error?.localizedDescription ?? "unexpected EOF"
            fputs("[Superspace] SpeechTranscriber stream failed after recovery (\(detail))\n", stderr)
            handleSessionFailure(
                generation: generation,
                targetMode: .streaming,
                message: message,
                triggerFallback: false
            )
        }
    }

    private func handleTranscriberResult(text: String, isFinal: Bool, generation: UInt64) {
        enum Event {
            case none
            case wakeTriggered(trailingPrompt: String)
            case liveTranscript(finalText: String, volatileText: String, bargeIn: Bool)
        }

        let now = CFAbsoluteTimeGetCurrent()
        let event: Event = withLock {
            guard _generation == generation, !_isShuttingDown else { return .none }

            if isFinal {
                let prevCount = _rawCommitted.count
                _rawCommitted = Self.joinTranscript(_rawCommitted, text)
                _rawVolatile = ""
                let newlyCommitted = String(_rawCommitted.dropFirst(min(prevCount, _rawCommitted.count)))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // Permanently advance `_consumedCommittedCount` when finalizing a volatile prefix
                // that was already soft-committed (or echoed/discarded), eliminating duplicate resends!
                if !_baselineVolatilePrefix.isEmpty {
                    let baseLower = _baselineVolatilePrefix.lowercased()
                    let newLower = newlyCommitted.lowercased()
                    if newLower == baseLower || newLower.hasPrefix(baseLower) {
                        let prefixAdvance = min(newlyCommitted.count, _baselineVolatilePrefix.count)
                        let tail = String(newlyCommitted.dropFirst(prefixAdvance))
                        if tail.rangeOfCharacter(from: .alphanumerics) == nil {
                            // Absorb trailing punctuation (e.g. "Open Calendar" -> "Open Calendar.") completely
                            _consumedCommittedCount = _rawCommitted.count
                        } else {
                            let leadingGap = max(0, _rawCommitted.count - prevCount - newlyCommitted.count)
                            _consumedCommittedCount = min(_rawCommitted.count, prevCount + leadingGap + prefixAdvance)
                        }
                        _baselineVolatilePrefix = ""
                    } else if now <= _softCommitQuietUntil {
                        let newWords = Set(VoiceBargeInFilter.words(in: newlyCommitted, minLength: 2))
                        if !newWords.isEmpty && !_lastSoftCommittedWords.isEmpty {
                            let overlap = newWords.intersection(_lastSoftCommittedWords).count
                            if Double(overlap) / Double(newWords.count) >= 0.70 {
                                _consumedCommittedCount = _rawCommitted.count
                                _baselineVolatilePrefix = ""
                            }
                        }
                    }
                } else if now <= _softCommitQuietUntil && !_lastSoftCommittedWords.isEmpty {
                    // Absorb late ASR finalization spelling/punctuation revisions arriving after soft-commit
                    let newWords = Set(VoiceBargeInFilter.words(in: newlyCommitted, minLength: 2))
                    if newlyCommitted.rangeOfCharacter(from: .alphanumerics) == nil {
                        _consumedCommittedCount = _rawCommitted.count
                    } else if !newWords.isEmpty {
                        let overlap = newWords.intersection(_lastSoftCommittedWords).count
                        if Double(overlap) / Double(newWords.count) >= 0.70 {
                            _consumedCommittedCount = _rawCommitted.count
                        }
                    }
                }
            } else {
                _rawVolatile = text
                // If ASR revises volatile text immediately after soft-commit with high overlap, absorb cleanly
                if !_baselineVolatilePrefix.isEmpty && now <= _softCommitQuietUntil {
                    let volLower = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let baseLower = _baselineVolatilePrefix.lowercased()
                    if !volLower.isEmpty && !volLower.hasPrefix(baseLower) {
                        let volWords = Set(VoiceBargeInFilter.words(in: volLower, minLength: 2))
                        if !volWords.isEmpty && !_lastSoftCommittedWords.isEmpty {
                            let overlap = volWords.intersection(_lastSoftCommittedWords).count
                            if Double(overlap) / Double(volWords.count) >= 0.75 {
                                _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    }
                }
            }

            switch _mode {
            case .idle:
                return .none

            case .standbyWake:
                _lastStandbySpeechTime = now
                // Prevent built-in speaker voice-back from waking Superspace on its own voice
                if _isTTSPlaybackActive || now < _ttsAcousticTailUntil {
                    if Self.isDefaultOutputBuiltInSpeaker() {
                        return .none
                    }
                    let activeCommittedCheck = activeCommittedSliceLocked()
                    let combinedCheck = Self.joinTranscript(activeCommittedCheck, _rawVolatile)
                    let candWords = combinedCheck
                        .lowercased()
                        .components(separatedBy: CharacterSet.alphanumerics.inverted)
                        .filter { $0.count >= 3 }
                    if !candWords.isEmpty && !_ttsRecentWords.isEmpty {
                        let hits = candWords.filter { _ttsRecentWords.contains($0) }.count
                        if Double(hits) / Double(candWords.count) > 0.55 {
                            return .none
                        }
                    }
                }
                let activeCommitted = activeCommittedSliceLocked()
                let combined = Self.joinTranscript(activeCommitted, _rawVolatile)
                guard let match = WakePhraseMatcher.match(transcript: combined, wakePhrase: _standbyPhrase) else {
                    return .none
                }

                // Instant wake promotion -> `.streaming` keeping any trailing prompt in the same breath!
                _mode = .streaming
                _autoCommitOnSilence = true
                _continuousMode = false
                _wakeTriggerPhrase = _standbyPhrase
                _streamingStartTime = now
                _lastVoiceActivityTime = now
                _lastDisplayFinal = ""
                _lastDisplayVolatile = match.trailingPrompt
                return .wakeTriggered(trailingPrompt: match.trailingPrompt)

            case .streaming:
                let projected = projectCurrentDisplayTranscriptLocked()
                let combined = Self.joinTranscript(projected.finalText, projected.volatileText)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                var shouldBargeIn = false
                if _continuousMode {
                    // Hard fail-safe echo gate: suppress ALL delayed ASR callbacks while non-AEC TTS
                    // (or its 650ms acoustic tail) is active — NEVER call VoiceBargeInFilter or clear `_isTTSPlaybackActive`!
                    if isNonAECHardGateActiveLocked(now: now) {
                        _consumedCommittedCount = _rawCommitted.count
                        _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                        _hasUnconfirmedEchoCandidate = false
                        _lastDisplayFinal = ""
                        _lastDisplayVolatile = ""
                        return .none
                    }
                    let ttsGuarded = _isTTSPlaybackActive || now < _ttsAcousticTailUntil
                    if ttsGuarded {
                        if _isHardwareAECActive {
                            // Hardware VoiceProcessingIO AEC already subtracted Ari's speaker playback in CoreAudio!
                            // Only guard against brief non-interruptive backchannels ("mhm", "yeah") or extreme speaker overdrive.
                            if !_bargeInFiredForUtterance && VoiceTurnEndpointer.isBackchannelOnly(combined) {
                                _hasUnconfirmedEchoCandidate = true
                                return .none
                            }
                            // AEC is not perfect: residual speaker leakage still reaches ASR, and early 1-2 word
                            // partials ("Sure we") used to bypass any vocabulary check and self-interrupt Ari.
                            // Run the same echo filter as the non-AEC path (external-speaker thresholds).
                            let echoDecision = _ttsRecentWords.isEmpty
                                ? VoiceBargeInDecision.allowBargeIn
                                : VoiceBargeInFilter.evaluate(
                                    candidateText: combined,
                                    ttsSpokenWords: _ttsRecentWords,
                                    usingBuiltInSpeaker: false
                                )
                            if echoDecision != .allowBargeIn {
                                _consumedCommittedCount = _rawCommitted.count
                                _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                                _hasUnconfirmedEchoCandidate = false
                                _lastDisplayFinal = ""
                                _lastDisplayVolatile = ""
                                return .none
                            }
                            if combined.count >= 2 && combined.rangeOfCharacter(from: .alphanumerics) != nil {
                                _isTTSPlaybackActive = false
                                _ttsAcousticTailUntil = 0
                                _hasUnconfirmedEchoCandidate = false
                                _aecOnsetFrames = 0
                                _aecSoftDuckActive = false
                                _aecQuietSince = 0
                                if !_bargeInFiredForUtterance {
                                    _bargeInFiredForUtterance = true
                                    shouldBargeIn = true
                                }
                            } else {
                                return .none
                            }
                        } else {
                            if !_bargeInFiredForUtterance && VoiceTurnEndpointer.isBackchannelOnly(combined) {
                                _hasUnconfirmedEchoCandidate = true
                                return .none
                            }
                            let decision = VoiceBargeInFilter.evaluate(
                                candidateText: combined,
                                ttsSpokenWords: _ttsRecentWords,
                                usingBuiltInSpeaker: Self.isDefaultOutputBuiltInSpeaker()
                            )
                            switch decision {
                            case .dropEcho:
                                // Confirmed echo: consume cleanly so speaker leakage never contaminates captions or the next prompt
                                _consumedCommittedCount = _rawCommitted.count
                                _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                                _hasUnconfirmedEchoCandidate = false
                                _lastDisplayFinal = ""
                                _lastDisplayVolatile = ""
                                return .none
                            case .uncertain:
                                // Single non-echo word on built-in speakers: keep accumulating without consuming so progressive ASR
                                // can deliver the second word and confirm genuine barge-in, while blocking auto-commit!
                                _hasUnconfirmedEchoCandidate = true
                                return .none
                            case .allowBargeIn:
                                // Real user barge-in detected over TTS! Drop TTS echo gate immediately so the full sentence flows cleanly.
                                _isTTSPlaybackActive = false
                                _ttsAcousticTailUntil = 0
                                _hasUnconfirmedEchoCandidate = false
                                if !_bargeInFiredForUtterance {
                                    _bargeInFiredForUtterance = true
                                    shouldBargeIn = true
                                }
                            }
                        }
                    } else {
                        if _hasUnconfirmedEchoCandidate {
                            // TTS just ended while holding an unconfirmed single-word candidate:
                            // accept only if multi-word speech now confirms genuine barge-in; otherwise discard the echo residue.
                            let decision = VoiceBargeInFilter.evaluate(
                                candidateText: combined,
                                ttsSpokenWords: _ttsRecentWords,
                                usingBuiltInSpeaker: Self.isDefaultOutputBuiltInSpeaker()
                            )
                            if decision == .allowBargeIn {
                                _hasUnconfirmedEchoCandidate = false
                            } else {
                                _consumedCommittedCount = _rawCommitted.count
                                _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                                _hasUnconfirmedEchoCandidate = false
                                _lastDisplayFinal = ""
                                _lastDisplayVolatile = ""
                                return .none
                            }
                        }
                        if !_bargeInFiredForUtterance && combined.count >= 2 && combined.rangeOfCharacter(from: .alphanumerics) != nil {
                            _bargeInFiredForUtterance = true
                            shouldBargeIn = true
                        }
                    }
                    if !combined.isEmpty && _utteranceStartTime == 0 {
                        _utteranceStartTime = now
                    }
                }

                if shouldBargeIn || projected.finalText != _lastDisplayFinal || projected.volatileText != _lastDisplayVolatile {
                    _lastDisplayFinal = projected.finalText
                    _lastDisplayVolatile = projected.volatileText
                    _lastVoiceActivityTime = now
                    _lastTranscriptChangeTime = now
                    _receivedAnyTranscriptInSession = true
                    _aecLoudWithoutTranscriptSeconds = 0
                    return .liveTranscript(finalText: projected.finalText, volatileText: projected.volatileText, bargeIn: shouldBargeIn)
                }
                return .none
            }
        }

        switch event {
        case .none:
            return
        case .wakeTriggered(let trailingPrompt):
            playChime(.start)
            duckSystemAudio()
            emitModeChange(.streaming)
            emitWakeTriggered(trailingPrompt)
            emitLiveTranscript("", trailingPrompt)
            ensureWatchdogRunning()
        case .liveTranscript(let finalText, let volatileText, let bargeIn):
            if bargeIn {
                emitVoiceBargeIn()
            }
            emitLiveTranscript(finalText, volatileText)
        }
    }

    private func handleDetectorResult(speechDetected: Bool, generation: UInt64) {
        let now = CFAbsoluteTimeGetCurrent()
        withLock {
            guard _generation == generation, !_isShuttingDown else { return }
            _speechDetected = speechDetected
            if speechDetected {
                if _mode == .streaming {
                    _lastVoiceActivityTime = now
                } else if _mode == .standbyWake {
                    _lastStandbySpeechTime = now
                }
            }
        }
    }

    /// Projects raw `SpeechTranscriber` output into clean user-visible `(finalText, volatileText)`,
    /// stripping pre-promotion standby audio or the matched wake phrase seamlessly.
    private func projectCurrentDisplayTranscriptLocked() -> (finalText: String, volatileText: String) {
        let activeCommitted = activeCommittedSliceLocked()

        if let wakePhrase = _wakeTriggerPhrase {
            if let matchInCommitted = WakePhraseMatcher.match(transcript: activeCommitted, wakePhrase: wakePhrase) {
                return (matchInCommitted.trailingPrompt, _rawVolatile.trimmingCharacters(in: .whitespaces))
            }
            let combined = Self.joinTranscript(activeCommitted, _rawVolatile)
            if let matchInCombined = WakePhraseMatcher.match(transcript: combined, wakePhrase: wakePhrase) {
                return ("", matchInCombined.trailingPrompt)
            }
            return (_lastDisplayFinal, _lastDisplayVolatile)
        }

        var committedOut = activeCommitted
        var volatileOut = _rawVolatile

        // Strictly side-effect-free projection (cursor advancement happens on finalization in handleTranscriberResult).
        if !_baselineVolatilePrefix.isEmpty {
            if !committedOut.isEmpty {
                if committedOut.lowercased().hasPrefix(_baselineVolatilePrefix.lowercased()) {
                    committedOut = String(committedOut.dropFirst(_baselineVolatilePrefix.count))
                        .trimmingCharacters(in: .whitespaces)
                }
            } else if volatileOut.lowercased().hasPrefix(_baselineVolatilePrefix.lowercased()) {
                volatileOut = String(volatileOut.dropFirst(_baselineVolatilePrefix.count))
                    .trimmingCharacters(in: .whitespaces)
            }
        }

        return (committedOut, volatileOut)
    }

    private func activeCommittedSliceLocked() -> String {
        guard _consumedCommittedCount > 0 else { return _rawCommitted }
        guard _consumedCommittedCount < _rawCommitted.count else { return "" }
        return String(_rawCommitted.dropFirst(_consumedCommittedCount))
            .trimmingCharacters(in: .whitespaces)
    }

    private func resetTranscriptTrackingLocked() {
        _rawCommitted = ""
        _rawVolatile = ""
        _consumedCommittedCount = 0
        _baselineVolatilePrefix = ""
        _lastDisplayFinal = ""
        _lastDisplayVolatile = ""
        _wakeTriggerPhrase = nil
        _softCommitQuietUntil = 0
        _lastSoftCommittedWords.removeAll(keepingCapacity: true)
        _hasUnconfirmedEchoCandidate = false
        _speechDetected = false
        _lastTranscriptChangeTime = 0
        _receivedAnyTranscriptInSession = false
        _aecLoudWithoutTranscriptSeconds = 0
        _engineStartedAt = 0
        _lastAudioBufferTime = 0
        _audioBuffersReceivedCount = 0
        _didFireCaptureReadyForGeneration = false
        _lastActiveChannel = 0
        _smoothedLevel = 0
        _lastMeterTime = 0
    }

    // MARK: - Silence & Standby Recycle Watchdog

    private func ensureWatchdogRunning() {
        watchdogQueue.async { [weak self] in
            guard let self else { return }
            if self._watchdogTimer != nil { return }
            let timer = DispatchSource.makeTimerSource(queue: self.watchdogQueue)
            timer.schedule(deadline: .now() + 0.15, repeating: 0.15, leeway: .milliseconds(30))
            timer.setEventHandler { [weak self] in
                self?.tickWatchdog()
            }
            self._watchdogTimer = timer
            timer.resume()
        }
    }

    private func stopWatchdog() {
        watchdogQueue.async { [weak self] in
            guard let self else { return }
            self._watchdogTimer?.cancel()
            self._watchdogTimer = nil
        }
    }

    private func tickWatchdog() {
        enum WatchdogAction {
            case none
            case commitStreaming
            case softCommitContinuous
            case cancelEmptyWake
            case recycleStandby(generation: UInt64, phrase: String, vocabulary: [String])
            case recycleContinuous(generation: UInt64, vocabulary: [String], continuous: Bool)
            case failNoInput(generation: UInt64, message: String)
            case stopTimer
        }

        let now = CFAbsoluteTimeGetCurrent()
        let action: WatchdogAction = withLock {
            if _isShuttingDown || _mode == .idle {
                return .stopTimer
            }

            switch _mode {
            case .idle:
                return .stopTimer

            case .streaming:
                if !_isCommitting && _engineStartedAt > 0 {
                    let sinceLastBuf: Double? = (_audioBuffersReceivedCount > 0 && _lastAudioBufferTime > 0)
                        ? (now - _lastAudioBufferTime)
                        : nil
                    let tapHealth = VoiceAudioWatchdogPolicy.evaluateTapHealth(
                        elapsedSinceEngineStart: now - _engineStartedAt,
                        buffersReceivedCount: _audioBuffersReceivedCount,
                        elapsedSinceLastBuffer: sinceLastBuf,
                        isHardwareAECActive: _isHardwareAECActive,
                        aecDisabledForSession: _aecDisabledFallbackForSession,
                        plainRetryAttemptedForSession: _plainEngineRetryAttemptedForSession
                    )
                    switch tapHealth {
                    case .none:
                        break
                    case .fallbackDisableAEC:
                        _aecDisabledFallbackForSession = true
                        _generation &+= 1
                        resetTranscriptTrackingLocked()
                        _bargeInFiredForUtterance = false
                        _utteranceStartTime = 0
                        return .recycleContinuous(
                            generation: _generation,
                            vocabulary: _continuousVocabulary,
                            continuous: _continuousMode
                        )
                    case .recycleEngine:
                        _plainEngineRetryAttemptedForSession = true
                        _generation &+= 1
                        resetTranscriptTrackingLocked()
                        _bargeInFiredForUtterance = false
                        _utteranceStartTime = 0
                        return .recycleContinuous(
                            generation: _generation,
                            vocabulary: _continuousVocabulary,
                            continuous: _continuousMode
                        )
                    case .failNoInput(let message):
                        return .failNoInput(generation: _generation, message: message)
                    }
                }

                guard _autoCommitOnSilence, !_isCommitting else { return .none }
                let projected = projectCurrentDisplayTranscriptLocked()
                let hasPromptText = !Self.joinTranscript(projected.finalText, projected.volatileText)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .isEmpty

                if _continuousMode {
                    // Block watchdog auto-commit while non-AEC TTS hard gate is active
                    if isNonAECHardGateActiveLocked(now: now) {
                        return .none
                    }
                    if _hasUnconfirmedEchoCandidate {
                        if !_isTTSPlaybackActive && now >= _ttsAcousticTailUntil {
                            // Unconfirmed single-word echo artifact after TTS ended — discard silently instead of sending!
                            _consumedCommittedCount = _rawCommitted.count
                            _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                            _hasUnconfirmedEchoCandidate = false
                            _lastDisplayFinal = ""
                            _lastDisplayVolatile = ""
                            _utteranceStartTime = 0
                        }
                        return .none
                    }
                    if hasPromptText {
                        let uttAge = _utteranceStartTime > 0 ? (now - _utteranceStartTime) : 0
                        if uttAge >= Self.maxStreamingDurationSeconds {
                            return .softCommitContinuous
                        }
                        let combinedPrompt = Self.joinTranscript(projected.finalText, projected.volatileText)
                        let quietSinceActivity = now - _lastVoiceActivityTime
                        let quietSinceText = (_lastTranscriptChangeTime > 0) ? (now - _lastTranscriptChangeTime) : quietSinceActivity
                        if _fastEndpointing {
                            if VoicePilotEndpointingPolicy.shouldSoftCommit(
                                speechDetected: _speechDetected,
                                quietSinceActivity: quietSinceActivity,
                                quietSinceText: quietSinceText,
                                smoothedLevel: _smoothedLevel
                            ) {
                                return .softCommitContinuous
                            }
                        } else {
                            let adaptiveSilence = VoiceTurnEndpointer.recommendedSilenceTimeout(for: combinedPrompt)
                            // Fast commit once SpeechDetector reports silence, OR hard fallback if SpeechDetector stays noisy
                            // in background fan/room noise while no new words arrive and mic RMS is quiet!
                            if (!_speechDetected && quietSinceActivity >= adaptiveSilence)
                                || (quietSinceText >= (adaptiveSilence + 0.90) && _smoothedLevel < 0.10) {
                                return .softCommitContinuous
                            }
                        }
                    } else if _isHardwareAECActive,
                              !_receivedAnyTranscriptInSession,
                              !_aecDisabledFallbackForSession,
                              !_isTTSPlaybackActive,
                              now >= _ttsAcousticTailUntil {
                        // Self-healing guard: if Hardware AEC receives 2.0s cumulative speech energy (>= 0.08)
                        // with ZERO SpeechTranscriber output, transparently retry without VoiceProcessingIO!
                        if VoiceAudioWatchdogPolicy.accumulateAECSilentSpeech(
                            currentCumulativeSeconds: &_aecLoudWithoutTranscriptSeconds,
                            smoothedLevel: _smoothedLevel,
                            tickSeconds: 0.15
                        ) {
                            _aecDisabledFallbackForSession = true
                            _generation &+= 1
                            resetTranscriptTrackingLocked()
                            _bargeInFiredForUtterance = false
                            _utteranceStartTime = 0
                            return .recycleContinuous(
                                generation: _generation,
                                vocabulary: _continuousVocabulary,
                                continuous: true
                            )
                        }
                    } else if _sessionStartTime > 0,
                              !_speechDetected,
                              !_isTTSPlaybackActive,
                              now >= _ttsAcousticTailUntil,
                              (now - _sessionStartTime) >= Self.standbyIdleRecycleSeconds {
                        _generation &+= 1
                        resetTranscriptTrackingLocked()
                        _bargeInFiredForUtterance = false
                        _utteranceStartTime = 0
                        return .recycleContinuous(
                            generation: _generation,
                            vocabulary: _continuousVocabulary,
                            continuous: true
                        )
                    }
                    return .none
                }

                if _streamingStartTime > 0 && (now - _streamingStartTime) >= Self.maxStreamingDurationSeconds {
                    return .commitStreaming
                }

                if hasPromptText {
                    if !_speechDetected && (now - _lastVoiceActivityTime) >= Self.silenceAutoCommitSeconds {
                        return .commitStreaming
                    }
                } else if _wakeTriggerPhrase != nil {
                    if !_speechDetected && _streamingStartTime > 0 && (now - _streamingStartTime) >= Self.maxEmptyWakeWaitSeconds {
                        return .cancelEmptyWake
                    }
                }
                return .none

            case .standbyWake:
                guard _sessionStartTime > 0 else { return .none }
                let sessionAge = now - _sessionStartTime
                let quietTime = now - max(_sessionStartTime, _lastStandbySpeechTime)
                if sessionAge >= Self.standbyIdleRecycleSeconds && !_speechDetected && quietTime >= 1.5 {
                    _generation &+= 1
                    resetTranscriptTrackingLocked()
                    return .recycleStandby(
                        generation: _generation,
                        phrase: _standbyPhrase,
                        vocabulary: _standbyVocabulary
                    )
                }
                return .none
            }
        }

        switch action {
        case .none:
            return
        case .stopTimer:
            stopWatchdog()
        case .commitStreaming:
            stopAndCommit()
        case .softCommitContinuous:
            commitContinuousUtteranceNow()
        case .cancelEmptyWake:
            playChime(.stop)
            cancelStreaming()
        case .recycleContinuous(let gen, let vocab, let continuous):
            if #available(macOS 26.0, *) {
                let (allowAEC, isFastPilot) = withLock { (!_aecDisabledFallbackForSession, _fastEndpointing) }
                emitCaptureLost()
                emitStatusChange("Connecting…")
                launchSession(
                    generation: gen,
                    targetMode: .streaming,
                    vocabulary: vocab,
                    preferBuiltInMicForBluetooth: continuous,
                    enableHardwareAEC: continuous && allowAEC && !isFastPilot
                )
            }
        case .failNoInput(let gen, let message):
            handleSessionFailure(
                generation: gen,
                targetMode: .streaming,
                message: message,
                triggerFallback: false
            )
        case .recycleStandby(let gen, _, let vocab):
            if #available(macOS 26.0, *) {
                launchSession(
                    generation: gen,
                    targetMode: .standbyWake,
                    vocabulary: vocab,
                    preferBuiltInMicForBluetooth: true
                )
            }
        }
    }

    // MARK: - AVAudioEngine Setup, AirPods Hi-Fi Protection & Buffer Tap

    private func ensureMicrophoneAccess(generation: UInt64) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            emitStatusChange("Allow Microphone access…")
            let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    cont.resume(returning: ok)
                }
            }
            if isGenerationCurrent(generation) {
                emitStatusChange(nil)
            }
            return granted
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func prepareAudioEngine(
        preferBuiltInMicForBluetooth: Bool,
        enableHardwareAEC: Bool = false
    ) async throws -> (engine: AVAudioEngine, hardwareFormat: AVAudioFormat, sharedNodes: SharedAECPlaybackNodes?) {
        try await withCheckedThrowingContinuation { cont in
            audioQueue.async { [weak self] in
                guard let self else {
                    cont.resume(throwing: VoiceRecorderError.cancelled)
                    return
                }
                self.tearDownEngineOnAudioQueue()

                var engine = AVAudioEngine()
                var inputNode = engine.inputNode
                var usedBuiltInOverride = false
                var sharedNodes: SharedAECPlaybackNodes? = nil

                // AirPods / Bluetooth Hi-Fi protection:
                // Prefer MacBook built-in microphone so Bluetooth headphones stay in stereo AAC instead of HFP!
                if preferBuiltInMicForBluetooth,
                   let defaultIn = Self.defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice),
                   let transport = Self.transportType(for: defaultIn),
                   (transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE),
                   let builtInMic = Self.findBuiltInInputDevice(),
                   let audioUnit = inputNode.audioUnit {
                    var devID = builtInMic
                    let status = AudioUnitSetProperty(
                        audioUnit,
                        kAudioOutputUnitProperty_CurrentDevice,
                        kAudioUnitScope_Global,
                        0,
                        &devID,
                        UInt32(MemoryLayout<AudioDeviceID>.size)
                    )
                    if status == noErr {
                        usedBuiltInOverride = true
                    }
                }

                // Hardware Acoustic Echo Cancellation (Apple VoiceProcessingIO):
                // Enabled ONLY in full-duplex continuous Voice Mode on built-in / same-device speakers
                // (never on Bluetooth headphones, preserving AirPods A2DP Hi-Fi!).
                if enableHardwareAEC && !usedBuiltInOverride && Self.canUseHardwareVoiceProcessingAEC() {
                    if let playbackFormat = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) {
                        let playerNode = AVAudioPlayerNode()
                        let timePitchNode = AVAudioUnitTimePitch()
                        timePitchNode.rate = 1.0
                        timePitchNode.pitch = 0
                        timePitchNode.bypass = true
                        engine.attach(playerNode)
                        engine.attach(timePitchNode)
                        engine.connect(playerNode, to: timePitchNode, format: playbackFormat)
                        engine.connect(timePitchNode, to: engine.mainMixerNode, format: playbackFormat)
                        do {
                            try inputNode.setVoiceProcessingEnabled(true)
                            inputNode.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                                enableAdvancedDucking: false,
                                duckingLevel: .min
                            )
                            let vpFormat = inputNode.outputFormat(forBus: 0)
                            if vpFormat.sampleRate > 0 && vpFormat.channelCount > 0 {
                                sharedNodes = SharedAECPlaybackNodes(
                                    engine: engine,
                                    playerNode: playerNode,
                                    timePitchNode: timePitchNode,
                                    sampleRate: 24_000
                                )
                            } else {
                                engine.reset()
                                engine = AVAudioEngine()
                                inputNode = engine.inputNode
                            }
                        } catch {
                            // Graceful fallback to plain AVAudioEngine if VoiceProcessingIO is rejected
                            engine.reset()
                            engine = AVAudioEngine()
                            inputNode = engine.inputNode
                        }
                    }
                }

                let hardwareFormat = inputNode.outputFormat(forBus: 0)
                guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
                    engine.reset()
                    cont.resume(throwing: VoiceRecorderError.audioEngineUnavailable("No audio input device available"))
                    return
                }

                self._engineUsingBuiltInOverride = usedBuiltInOverride
                cont.resume(returning: (engine, hardwareFormat, sharedNodes))
            }
        }
    }

    @available(macOS 26.0, *)
    private func startAudioCaptureTap(
        engine: AVAudioEngine,
        hardwareFormat: AVAudioFormat,
        sharedNodes: SharedAECPlaybackNodes?,
        targetFormat: AVAudioFormat,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        generation: UInt64
    ) async throws {
        let engineBox = AudioSendableBox(value: engine)
        let hardwareFormatBox = AudioSendableBox(value: hardwareFormat)
        let targetFormatBox = AudioSendableBox(value: targetFormat)
        let sharedNodesBox = AudioSendableBox(value: sharedNodes)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            audioQueue.async { [weak self] in
                let engine = engineBox.value
                let hardwareFormat = hardwareFormatBox.value
                let targetFormat = targetFormatBox.value
                let sharedNodes = sharedNodesBox.value
                guard let self else {
                    cont.resume(throwing: VoiceRecorderError.cancelled)
                    return
                }
                guard self.isGenerationCurrent(generation) else {
                    engine.reset()
                    cont.resume(throwing: VoiceRecorderError.cancelled)
                    return
                }

                let inputNode = engine.inputNode
                // Strictly validate live hardware input AND output formats right before `installTap`.
                // Never substitute a stale cached format if a microphone disconnected mid-setup!
                let liveInputFormat = inputNode.inputFormat(forBus: 0)
                let liveBusFormat = inputNode.outputFormat(forBus: 0)
                guard liveInputFormat.sampleRate > 0, liveInputFormat.channelCount > 0,
                      liveBusFormat.sampleRate > 0, liveBusFormat.channelCount > 0 else {
                    engine.reset()
                    cont.resume(throwing: VoiceRecorderError.audioEngineUnavailable("No audio input device available"))
                    return
                }
                let tapFormat = liveBusFormat
                _ = hardwareFormat

                let isHardwareAEC = (sharedNodes != nil)
                let needsConversion = (tapFormat != targetFormat)
                var converter: AVAudioConverter? = nil
                var fallbackMonoFormat: AVAudioFormat? = nil
                // Under Hardware AEC with multi-channel VPIO (9ch), NEVER allow a direct multichannel fallback converter
                // that could leak uncancelled channels 1..8 into SpeechAnalyzer!
                let directFallbackConverter: AVAudioConverter? = (needsConversion && !(isHardwareAEC && tapFormat.channelCount > 1))
                    ? AVAudioConverter(from: tapFormat, to: targetFormat)
                    : nil

                // CRITICAL: On macOS, `VoiceProcessingIO` exposes a 9-channel discrete aggregate format
                // (`kAudioChannelLayoutTag_DiscreteInOrder | 9`) and MacBook/Studio mics expose 2-3 channels.
                // `AVAudioConverter` from discrete multi-channel -> 1ch Int16 silently outputs ALL ZEROS (`maxAbsInt16=0`)!
                // ALWAYS extract the active mono channel into a clean 1-channel Float32 buffer whenever `channelCount > 1`!
                if needsConversion {
                    if tapFormat.channelCount > 1,
                       let monoFormat = AVAudioFormat(
                           commonFormat: .pcmFormatFloat32,
                           sampleRate: tapFormat.sampleRate,
                           channels: 1,
                           interleaved: false
                       ),
                       let monoConv = AVAudioConverter(from: monoFormat, to: targetFormat) {
                        converter = monoConv
                        fallbackMonoFormat = monoFormat
                    } else if let direct = directFallbackConverter {
                        converter = direct
                    } else {
                        engine.reset()
                        cont.resume(throwing: VoiceRecorderError.audioEngineUnavailable("Could not initialize speech audio converter"))
                        return
                    }
                }

                let tapBufferSize: AVAudioFrameCount = 1024
                inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: tapFormat) { [weak self] buffer, _ in
                    self?.handleAudioTap(
                        buffer: buffer,
                        converter: converter,
                        directFallbackConverter: directFallbackConverter,
                        targetFormat: targetFormat,
                        fallbackMonoFormat: fallbackMonoFormat,
                        isHardwareAEC: isHardwareAEC,
                        continuation: continuation,
                        generation: generation
                    )
                }
                self._engine = engine
                self._engineGeneration = generation
                self._tapInstalled = true

                do {
                    engine.prepare()
                    try engine.start()
                    if !self.isGenerationCurrent(generation) {
                        self.tearDownEngineOnAudioQueue()
                        cont.resume(throwing: VoiceRecorderError.cancelled)
                        return
                    }
                    let startedNow = CFAbsoluteTimeGetCurrent()
                    self.withLock {
                        self._sharedPlaybackNodes = sharedNodes
                        self._isHardwareAECActive = (sharedNodes != nil)
                        self._engineStartedAt = startedNow
                        self._lastAudioBufferTime = 0
                        self._audioBuffersReceivedCount = 0
                        self._didFireCaptureReadyForGeneration = false
                    }
                    self._engineConfigObserver = NotificationCenter.default.addObserver(
                        forName: .AVAudioEngineConfigurationChange,
                        object: engine,
                        queue: nil
                    ) { [weak self, weak engine] _ in
                        self?.handleAudioEngineConfigurationChange(expectedGeneration: generation, engine: engine)
                    }
                    cont.resume(returning: ())
                } catch {
                    self.tearDownEngineOnAudioQueue()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    @available(macOS 26.0, *)
    private func handleAudioEngineConfigurationChange(expectedGeneration: UInt64, engine: AVAudioEngine?) {
        // Coalesce rapid CoreAudio route changes onto a 0.35s debounced check:
        // - Ignore benign startup VPIO notifications when the engine stayed running and is actively delivering buffers.
        // - Tolerate 1–2 benign VPIO bring-up recycles via `VoiceConfigChangeGuard`, breaking rapid loops (>= 3 in 4s).
        let engineBox = AudioSendableBox(value: engine)
        audioQueue.async { [weak self] in
            guard let self else { return }
            self._pendingConfigRecycleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let nowCheck = CFAbsoluteTimeGetCurrent()
                if let activeEngine = engineBox.value,
                   self._engine === activeEngine,
                   activeEngine.isRunning,
                   self.withLock({
                       self._generation == expectedGeneration
                           && VoiceAudioWatchdogPolicy.isCaptureBufferFresh(
                               buffersReceivedCount: self._audioBuffersReceivedCount,
                               elapsedSinceLastBuffer: self._lastAudioBufferTime > 0 ? (nowCheck - self._lastAudioBufferTime) : .infinity
                           )
                   }) {
                    // Engine stayed running and delivered a fresh audio buffer within 1.5s — benign CoreAudio notification.
                    return
                }
                enum RecycleOutcome {
                    case ignore
                    case recycle(gen: UInt64, vocab: [String], pendingText: String, enableAEC: Bool)
                    case abort(message: String)
                }
                let now = CFAbsoluteTimeGetCurrent()
                let outcome: RecycleOutcome = self.withLock {
                    guard self._generation == expectedGeneration,
                          self._mode == .streaming,
                          self._continuousMode,
                          !self._isCommitting,
                          !self._isShuttingDown else { return .ignore }

                    let evaluation = self._configChangeGuard.evaluateRecycle(
                        at: now,
                        isHardwareAECActive: self._isHardwareAECActive,
                        aecDisabledForSession: self._aecDisabledFallbackForSession
                    )
                    if evaluation.disableAECForSession {
                        self._aecDisabledFallbackForSession = true
                    }

                    switch evaluation.decision {
                    case .abort(let message):
                        return .abort(message: message)
                    case .recycle(let enableAEC):
                        let projected = self.projectCurrentDisplayTranscriptLocked()
                        var combined = Self.joinTranscript(projected.finalText, projected.volatileText)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if self._hasUnconfirmedEchoCandidate || combined.rangeOfCharacter(from: .alphanumerics) == nil {
                            combined = ""
                        }
                        self._generation &+= 1
                        self.resetTranscriptTrackingLocked()
                        self._bargeInFiredForUtterance = false
                        self._utteranceStartTime = 0
                        return .recycle(
                            gen: self._generation,
                            vocab: self._continuousVocabulary,
                            pendingText: combined,
                            enableAEC: enableAEC && !self._aecDisabledFallbackForSession
                        )
                    }
                }
                switch outcome {
                case .ignore:
                    return
                case .abort(let message):
                    self.handleSessionFailure(
                        generation: expectedGeneration,
                        targetMode: .streaming,
                        message: message,
                        triggerFallback: false
                    )
                case .recycle(let gen, let vocab, let pendingText, let enableAEC):
                    self.emitCaptureLost()
                    self.emitLiveTranscript("", "")
                    if !pendingText.isEmpty {
                        let isCancel = WakePhraseMatcher.isCancelPhrase(pendingText)
                        self.emitCommitTranscript(pendingText, autoSendEligible: !isCancel, originatedInVoiceMode: true)
                    }
                    self.emitStatusChange("Connecting…")
                    self.launchSession(
                        generation: gen,
                        targetMode: .streaming,
                        vocabulary: vocab,
                        preferBuiltInMicForBluetooth: true,
                        enableHardwareAEC: enableAEC
                    )
                }
            }
            self._pendingConfigRecycleWork = work
            self.audioQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    @available(macOS 26.0, *)
    private func handleAudioTap(
        buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter?,
        directFallbackConverter: AVAudioConverter?,
        targetFormat: AVAudioFormat,
        fallbackMonoFormat: AVAudioFormat?,
        isHardwareAEC: Bool,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        generation: UInt64
    ) {
        guard buffer.frameLength > 0 else { return }

        // 1. Compute perceptual RMS amplitude:
        //    - When Hardware AEC (VoiceProcessingIO) is active on 9-channel MBP mic, STRICTLY pin RMS & capture
        //      to Channel 0 (the AEC-cleaned mic channel) so channels 1..8 (raw/reference) NEVER cause Ari to hear itself!
        //    - Only scan multiple channels when Hardware AEC is NOT active.
        let analysis = Self.analyzeBufferRMSAndChannel(buffer: buffer, pinToChannelZero: isHardwareAEC)
        let rawLevel = analysis.normalizedRMS
        let now = CFAbsoluteTimeGetCurrent()
        var emitLevel: Float? = nil
        var softDuckEvent: Bool? = nil
        var fireCaptureReady = false
        var active = false
        var hardGatedForNonAECTTS = false
        var chosenChannel = isHardwareAEC ? 0 : analysis.activeChannel

        lock.lock()
        if _generation == generation && !_isShuttingDown && !_isCommitting {
            active = true
            _audioBuffersReceivedCount += 1
            _lastAudioBufferTime = now
            if _audioBuffersReceivedCount >= 10 {
                _plainEngineRetryAttemptedForSession = false
            }
            let chCount = max(1, Int(buffer.format.channelCount))
            if isHardwareAEC {
                _lastActiveChannel = 0
                chosenChannel = 0
            } else if rawLevel > 0.005 {
                _lastActiveChannel = min(analysis.activeChannel, chCount - 1)
                chosenChannel = _lastActiveChannel
            } else {
                chosenChannel = min(_lastActiveChannel, chCount - 1)
            }
            if _mode == .streaming {
                if !_didFireCaptureReadyForGeneration {
                    _didFireCaptureReadyForGeneration = true
                    fireCaptureReady = true
                }

                // Hard fail-safe echo gate: whenever TTS is speaking (plus 650ms acoustic tail) AND
                // either Hardware AEC is inactive OR TTS is playing outside `SharedAECPlaybackNodes`,
                // DO NOT feed mic buffers to `SpeechAnalyzer` and hold meter level at 0 so self-hearing is impossible!
                if isNonAECHardGateActiveLocked(now: now) {
                    hardGatedForNonAECTTS = true
                    _ttsHardGateWasActive = true
                    if _smoothedLevel > 0.001 {
                        _smoothedLevel = 0
                        emitLevel = 0
                    }
                    if _aecSoftDuckActive {
                        _aecSoftDuckActive = false
                        _aecOnsetFrames = 0
                        _aecQuietSince = 0
                        softDuckEvent = false
                    }
                } else {
                    if _ttsHardGateWasActive {
                        _ttsHardGateWasActive = false
                        _consumedCommittedCount = _rawCommitted.count
                        _baselineVolatilePrefix = _rawVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
                        _hasUnconfirmedEchoCandidate = false
                        _lastDisplayFinal = ""
                        _lastDisplayVolatile = ""
                    }
                    let alpha: Float = rawLevel > _smoothedLevel ? 0.45 : 0.22
                    _smoothedLevel += (rawLevel - _smoothedLevel) * alpha
                    if now - _lastMeterTime >= Self.minMeterInterval {
                        _lastMeterTime = now
                        emitLevel = _smoothedLevel
                    }

                    // When Hardware AEC is stripping Ari's speakers in CoreAudio, Channel 0 energy above 0.14
                    // for ~65ms (3 buffers) is genuine human acoustic onset -> immediately soft-duck Ari to 18%!
                    // If no real speech confirms within 480ms of quiet (cough / desk bump / "mhm"), smoothly swell back to 100%!
                    if _continuousMode && _isHardwareAECActive && _ttsUsingSharedAEC && _isTTSPlaybackActive && !_bargeInFiredForUtterance {
                        if rawLevel >= 0.14 {
                            _aecOnsetFrames += 1
                            _aecQuietSince = 0
                            if !_aecSoftDuckActive && _aecOnsetFrames >= 3 {
                                _aecSoftDuckActive = true
                                softDuckEvent = true
                            }
                        } else if rawLevel < 0.08 {
                            _aecOnsetFrames = 0
                            if _aecSoftDuckActive {
                                if _aecQuietSince == 0 {
                                    _aecQuietSince = now
                                } else if (now - _aecQuietSince) >= 0.48 {
                                    _aecSoftDuckActive = false
                                    _aecQuietSince = 0
                                    softDuckEvent = false
                                }
                            }
                        }
                    } else if _aecSoftDuckActive {
                        _aecSoftDuckActive = false
                        _aecOnsetFrames = 0
                        _aecQuietSince = 0
                        softDuckEvent = false
                    }
                }
            }
        }
        lock.unlock()

        guard active else { return }
        if fireCaptureReady {
            emitCaptureReady()
        }
        if let duck = softDuckEvent {
            let cb = withLock { _onAcousticSoftDuckChanged }
            DispatchQueue.main.async { cb?(duck) }
        }
        if let level = emitLevel {
            emitAudioLevel(level)
        }
        if hardGatedForNonAECTTS {
            return
        }

        // 2. Convert (or copy) buffer cleanly into `targetFormat` and feed `SpeechAnalyzer`
        let outputBuffer: AVAudioPCMBuffer
        if let converter {
            var activeConverter = converter
            let sourceBuffer: AVAudioPCMBuffer
            if let monoFormat = fallbackMonoFormat {
                if let extracted = Self.extractMonoFloat32Buffer(
                    from: buffer,
                    channel: chosenChannel,
                    monoFormat: monoFormat
                ) {
                    sourceBuffer = extracted
                } else if !isHardwareAEC,
                          let direct = directFallbackConverter ?? AVAudioConverter(from: buffer.format, to: targetFormat) {
                    // Clean fallback for exotic PCM formats ONLY when Hardware AEC is inactive.
                    // Under Hardware AEC, NEVER feed multichannel buffer directly (would leak channels 1..8 echo!).
                    activeConverter = direct
                    sourceBuffer = buffer
                } else {
                    return
                }
            } else {
                if isHardwareAEC && buffer.format.channelCount > 1 {
                    return
                }
                sourceBuffer = buffer
            }

            let ratio = targetFormat.sampleRate / sourceBuffer.format.sampleRate
            let estimatedFrames = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 64
            guard let converted = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: max(estimatedFrames, 64)
            ) else {
                return
            }

            var provided = false
            var conversionError: NSError?
            let status = activeConverter.convert(to: converted, error: &conversionError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return sourceBuffer
            }
            guard conversionError == nil,
                  (status == .haveData || status == .inputRanDry),
                  converted.frameLength > 0 else {
                return
            }
            outputBuffer = converted
        } else {
            guard let copy = Self.copyPCMBuffer(buffer) else { return }
            outputBuffer = copy
        }

        continuation.yield(AnalyzerInput(buffer: outputBuffer))
    }

    private func tearDownActiveSession(cancelAnalyzer: Bool) {
        stopWatchdog()
        let (startupTask, box): (Task<Void, Never>?, AnyObject?) = withLock {
            let t = _startupTask
            let b = _analyzerSessionBox
            _startupTask = nil
            _analyzerSessionBox = nil
            return (t, b)
        }
        startupTask?.cancel()
        if #available(macOS 26.0, *), let handle = box as? AnalyzerSessionHandle {
            if cancelAnalyzer {
                handle.cancelImmediately()
            } else {
                handle.finishInputStream()
            }
        }
        audioQueue.async { [weak self] in
            self?.tearDownEngineOnAudioQueue()
        }
    }

    private func tearDownEngineOnAudioQueue(ifGenerationLessThan minKeepGeneration: UInt64? = nil) {
        if let minKeep = minKeepGeneration, _engine != nil, _engineGeneration >= minKeep {
            // A newer generation's engine is already installed — never tear it down from a stale cleanup!
            return
        }
        _pendingConfigRecycleWork?.cancel()
        _pendingConfigRecycleWork = nil
        if let obs = _engineConfigObserver {
            NotificationCenter.default.removeObserver(obs)
            _engineConfigObserver = nil
        }
        let teardownCb: (() -> Void)? = withLock {
            let hadShared = (_sharedPlaybackNodes != nil)
            _sharedPlaybackNodes = nil
            _isHardwareAECActive = false
            return hadShared ? _onSharedAudioEngineWillTeardown : nil
        }
        teardownCb?()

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
        _engineGeneration = 0
        _engineUsingBuiltInOverride = false
    }

    private func handleSessionFailure(
        generation: UInt64,
        targetMode: VoiceListeningMode,
        message: String,
        triggerFallback: Bool,
        isMicrophonePermissionDenied: Bool = false
    ) {
        let detached: (startupTask: Task<Void, Never>?, box: AnyObject?)? = withLock {
            guard _generation == generation else { return nil }
            let oldTask = _startupTask
            let oldBox = _analyzerSessionBox
            _pendingRestartAfterCommit = nil
            _generation &+= 1
            _mode = .idle
            _continuousMode = false
            _bargeInFiredForUtterance = false
            _utteranceStartTime = 0
            _isCommitting = false
            _analyzerSessionBox = nil
            _startupTask = nil
            _configChangeGuard.reset()
            _transcriberRecoveryAttemptedForSession = false
            resetTranscriptTrackingLocked()
            return (oldTask, oldBox)
        }
        guard let detached else { return }

        detached.startupTask?.cancel()
        if #available(macOS 26.0, *), let handle = detached.box as? AnalyzerSessionHandle {
            handle.cancelImmediately()
        }

        if targetMode == .streaming {
            restoreSystemAudio()
        }
        let nextGeneration = generation &+ 1
        audioQueue.async { [weak self] in
            self?.tearDownEngineOnAudioQueue(ifGenerationLessThan: nextGeneration)
        }
        stopWatchdog()
        emitAudioLevel(0)
        emitLiveTranscript("", "")
        emitModeChange(.idle)

        if triggerFallback {
            emitFallbackRequired(message)
        } else if !message.isEmpty {
            emitError(message, isMicrophonePermissionDenied: isMicrophonePermissionDenied)
            emitStatusChange(message)
        }
    }

    // MARK: - Lock & Main-Queue Callback Dispatch Helpers

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func isGenerationCurrent(_ generation: UInt64) -> Bool {
        withLock { _generation == generation && !_isShuttingDown }
    }

    private func emitAudioLevel(_ level: Float) {
        let clamped = min(max(level, 0), 1)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onAudioLevel }
            cb?(clamped)
        }
    }

    private func emitModeChange(_ mode: VoiceListeningMode) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onModeChange }
            cb?(mode)
        }
    }

    private func emitLiveTranscript(_ finalText: String, _ volatileText: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onLiveTranscript }
            cb?(finalText, volatileText)
        }
    }

    private func emitVoiceBargeIn() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onVoiceBargeIn }
            cb?()
        }
    }

    private func emitStatusChange(_ note: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onStatusChange }
            cb?(note)
        }
    }

    private func emitWakeTriggered(_ trailingPrompt: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onWakeTriggered }
            cb?(trailingPrompt)
        }
    }

    private func emitCommitTranscript(_ text: String, autoSendEligible: Bool, originatedInVoiceMode: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onCommitTranscript }
            cb?(text, autoSendEligible, originatedInVoiceMode)
        }
    }

    private func emitCaptureReady() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onCaptureReady }
            cb?()
        }
    }

    private func emitCaptureLost() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onCaptureLost }
            cb?()
        }
    }

    private func emitError(_ message: String, isMicrophonePermissionDenied: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onError }
            cb?(message, isMicrophonePermissionDenied)
        }
    }

    private func emitFallbackRequired(_ reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let cb = self.withLock { self._onFallbackRequired }
            cb?(reason)
        }
    }

    // MARK: - Audio DSP, Buffer Copying & Transcript Formatting

    private static func joinTranscript(_ lhs: String, _ rhs: String) -> String {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if let first = b.first, ",.!?;:)]}".contains(first) {
            return a + b
        }
        return a + " " + b
    }

    private static func copyPCMBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: source.frameLength) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard srcList.count == dstList.count else { return nil }
        for i in 0..<srcList.count {
            let byteCount = Int(min(srcList[i].mDataByteSize, dstList[i].mDataByteSize))
            if let s = srcList[i].mData, let d = dstList[i].mData, byteCount > 0 {
                memcpy(d, s, byteCount)
                dstList[i].mDataByteSize = UInt32(byteCount)
            }
        }
        return copy
    }

    private static func analyzeBufferRMSAndChannel(
        buffer: AVAudioPCMBuffer,
        pinToChannelZero: Bool
    ) -> VoiceAudioDSP.ChannelEnergyAnalysis {
        let count = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        guard count > 0, chCount > 0 else {
            return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
        }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let floatData = buffer.floatChannelData else {
                return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedFloat32(
                    floatData[0],
                    frameCount: count,
                    channelCount: chCount,
                    pinToChannelZero: pinToChannelZero
                )
            }
            var ptrs: [UnsafePointer<Float>] = []
            let limit = pinToChannelZero ? 1 : chCount
            ptrs.reserveCapacity(limit)
            for ch in 0..<limit {
                ptrs.append(UnsafePointer(floatData[ch]))
            }
            return VoiceAudioDSP.analyzeFloat32(channelPointers: ptrs, frameCount: count, pinToChannelZero: pinToChannelZero)

        case .pcmFormatInt16:
            guard let int16Data = buffer.int16ChannelData else {
                return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedInt16(
                    int16Data[0],
                    frameCount: count,
                    channelCount: chCount,
                    pinToChannelZero: pinToChannelZero
                )
            }
            var ptrs: [UnsafePointer<Int16>] = []
            let limit = pinToChannelZero ? 1 : chCount
            ptrs.reserveCapacity(limit)
            for ch in 0..<limit {
                ptrs.append(UnsafePointer(int16Data[ch]))
            }
            return VoiceAudioDSP.analyzeInt16(channelPointers: ptrs, frameCount: count, pinToChannelZero: pinToChannelZero)

        case .pcmFormatInt32:
            guard let int32Data = buffer.int32ChannelData else {
                return VoiceAudioDSP.ChannelEnergyAnalysis(normalizedRMS: 0, activeChannel: 0)
            }
            if buffer.format.isInterleaved {
                return VoiceAudioDSP.analyzeInterleavedInt32(
                    int32Data[0],
                    frameCount: count,
                    channelCount: chCount,
                    pinToChannelZero: pinToChannelZero
                )
            }
            var ptrs: [UnsafePointer<Int32>] = []
            let limit = pinToChannelZero ? 1 : chCount
            ptrs.reserveCapacity(limit)
            for ch in 0..<limit {
                ptrs.append(UnsafePointer(int32Data[ch]))
            }
            return VoiceAudioDSP.analyzeInt32(channelPointers: ptrs, frameCount: count, pinToChannelZero: pinToChannelZero)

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
                for i in 0..<frameCount {
                    dst[i] = src[i * chCount + safeChannel]
                }
            } else {
                dst.update(from: srcChannels[safeChannel], count: frameCount)
            }
        case .pcmFormatInt16:
            guard let srcChannels = buffer.int16ChannelData else { return nil }
            let invScale: Float = 1.0 / 32768.0
            if buffer.format.isInterleaved {
                let src = srcChannels[0]
                for i in 0..<frameCount {
                    dst[i] = Float(src[i * chCount + safeChannel]) * invScale
                }
            } else {
                let src = srcChannels[safeChannel]
                for i in 0..<frameCount {
                    dst[i] = Float(src[i]) * invScale
                }
            }
        case .pcmFormatInt32:
            guard let srcChannels = buffer.int32ChannelData else { return nil }
            let invScale: Float = 1.0 / 2_147_483_648.0
            if buffer.format.isInterleaved {
                let src = srcChannels[0]
                for i in 0..<frameCount {
                    dst[i] = Float(src[i * chCount + safeChannel]) * invScale
                }
            } else {
                let src = srcChannels[safeChannel]
                for i in 0..<frameCount {
                    dst[i] = Float(src[i]) * invScale
                }
            }
        default:
            return nil
        }

        monoBuffer.frameLength = buffer.frameLength
        return monoBuffer
    }

    /// Synthesizes a crisp 45ms 48 kHz mono 16-bit PCM glassy harmonic chime in memory.
    private static func synthesizeChimeWAV(kind: ChimeKind) -> Data {
        let sampleRate = 48_000
        let durationSec = 0.045
        let totalSamples = Int(Double(sampleRate) * durationSec)
        let gain = 0.10
        let f1: Double = (kind == .start) ? 587.33 : 659.25 // D5 -> A5 (start), E5 -> B4 (stop)
        let f2: Double = (kind == .start) ? 880.00 : 493.88

        var pcm = Data(capacity: totalSamples * MemoryLayout<Int16>.size)
        var phase1 = 0.0
        var phase2 = 0.0
        let invRate = 1.0 / Double(sampleRate)

        for i in 0..<totalSamples {
            let t = Double(i) * invRate
            let u = Double(i) / Double(max(1, totalSamples - 1))
            // Smooth two-note pitch glide across the 45ms glassy shimmer
            let freq = (u < 0.45) ? f1 : f2
            phase1 += 2.0 * Double.pi * freq * invRate
            phase2 += 2.0 * Double.pi * (freq * 2.0) * invRate

            // Click-free 4ms raised-cosine attack + exponential bell decay
            let attack = min(1.0, t / 0.004)
            let attackEnv = 0.5 - 0.5 * cos(Double.pi * attack)
            let decayEnv = exp(-u * 4.2) * (1.0 - pow(u, 6.0))
            let sample = (0.78 * sin(phase1) + 0.22 * sin(phase2)) * gain * attackEnv * decayEnv
            let clamped = max(-1.0, min(1.0, sample))
            var int16Sample = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16Sample) { pcm.append(contentsOf: $0) }
        }

        // Standard 44-byte RIFF/WAVE PCM header
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sr = UInt32(sampleRate)
        let byteRate = sr * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm.count)
        let riffSize = 36 &+ dataSize

        var wav = Data(capacity: 44 + pcm.count)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        withUnsafeBytes(of: riffSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt
        withUnsafeBytes(of: UInt32(16).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt16(1).littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: channels.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: sr.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: byteRate.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: blockAlign.littleEndian) { wav.append(contentsOf: $0) }
        withUnsafeBytes(of: bitsPerSample.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        withUnsafeBytes(of: dataSize.littleEndian) { wav.append(contentsOf: $0) }
        wav.append(pcm)
        return wav
    }

    // MARK: - CoreAudio Device Discovery & Volume Helpers

    private static func defaultAudioDevice(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    private static func findBuiltInInputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr, size > 0 else {
            return nil
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &devices
        ) == noErr else {
            return nil
        }

        for deviceID in devices where deviceID != AudioDeviceID(kAudioObjectUnknown) {
            if transportType(for: deviceID) == kAudioDeviceTransportTypeBuiltIn && deviceHasInputChannels(deviceID) {
                return deviceID
            }
        }
        return nil
    }

    private static func isDefaultOutputBuiltInSpeaker() -> Bool {
        guard let outID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return true
        }
        return transportType(for: outID) == kAudioDeviceTransportTypeBuiltIn
    }

    private static func isDefaultOutputBluetooth() -> Bool {
        guard let outID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice),
              let transport = transportType(for: outID) else {
            return false
        }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// True when default input & output share the same physical device or built-in Mac audio context
    /// (and output is NOT Bluetooth), allowing macOS `VoiceProcessingIO` hardware AEC without
    /// split-device aggregate failures or AirPods HFP audio degradation.
    private static func canUseHardwareVoiceProcessingAEC() -> Bool {
        guard !isDefaultOutputBluetooth() else { return false }
        guard let inID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultInputDevice),
              let outID = defaultAudioDevice(selector: kAudioHardwarePropertyDefaultOutputDevice) else {
            return false
        }
        if inID == outID { return true }
        let inBuiltIn = transportType(for: inID) == kAudioDeviceTransportTypeBuiltIn
        let outBuiltIn = transportType(for: outID) == kAudioDeviceTransportTypeBuiltIn
        return inBuiltIn && outBuiltIn
    }

    private static func deviceHasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private static func isOutputDeviceMuted(_ deviceID: AudioDeviceID) -> Bool {
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &muted) == noErr {
                return muted != 0
            }
        }
        return false
    }

    private static func discoverSettableVolumeControls(deviceID: AudioDeviceID) -> [DuckingEntry] {
        // 1. Try standard main scalar volume
        if let v = readSettableVolumeScalar(
            deviceID: deviceID,
            selector: kAudioDevicePropertyVolumeScalar,
            element: kAudioObjectPropertyElementMain
        ) {
            return [DuckingEntry(selector: kAudioDevicePropertyVolumeScalar, element: kAudioObjectPropertyElementMain, originalVolume: v)]
        }

        // 2. Try AudioToolbox virtual main volume (works across Apple built-in speakers & AirPods)
        if let v = readSettableVolumeScalar(
            deviceID: deviceID,
            selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            element: kAudioObjectPropertyElementMain
        ) {
            return [DuckingEntry(selector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, element: kAudioObjectPropertyElementMain, originalVolume: v)]
        }

        // 3. Fallback to individual stereo channels (1 & 2)
        var stereo: [DuckingEntry] = []
        for ch: AudioObjectPropertyElement in [1, 2] {
            if let v = readSettableVolumeScalar(
                deviceID: deviceID,
                selector: kAudioDevicePropertyVolumeScalar,
                element: ch
            ) {
                stereo.append(DuckingEntry(selector: kAudioDevicePropertyVolumeScalar, element: ch, originalVolume: v))
            }
        }
        return stereo
    }

    private static func readSettableVolumeScalar(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement
    ) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &isSettable) == noErr,
              isSettable.boolValue else {
            return nil
        }
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume) == noErr else {
            return nil
        }
        return volume
    }

    private static func setVolumeScalar(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        element: AudioObjectPropertyElement,
        value: Float32
    ) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        var clamped = min(max(value, 0.0), 1.0)
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped) == noErr
    }
}
