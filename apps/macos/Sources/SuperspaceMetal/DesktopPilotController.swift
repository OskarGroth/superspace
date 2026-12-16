import AppKit
import AVFoundation
import Foundation
import SuperspaceCore

/// Dedicated Skydive / OpenDive Desktop Pilot controller.
///
/// Runs cleanly separated from Ari's conversational Voice Mode:
/// - Captures live 16 kHz mono Int16 PCM in 80 ms (`1,280`-sample, `2,560`-byte) chunks via `AVAudioEngine`.
/// - Keeps a 240 ms pre-roll ring buffer and adaptive local RMS VAD so silence costs 0 bytes and
///   opening consonants are never clipped.
/// - Streams chunks over keep-alive HTTP/2 to Mac Studio's `/api/desktop/fast-cu/audio`
///   (`Earlybird-29M` ~9 ms -> `BiencWhen` ~3 ms -> `Valen-2B` ~48 ms in ONE round-trip!).
/// - Executes actions silently with `⚡ <Action> · <ms> ms` + haptic feedback — zero Ari chat spam,
///   zero TTS chatter, and zero Ari-vs-CUA ambiguity.
/// - Enforces every `AGENTS.md` Hard Limit (`DesktopTargetDenylist`, `.final`-tier confirmation gate,
///   `IsSecureEventInputEnabled()`, `DesktopSelfImmunity`, `"stop"` / `"exit pilot"` voice exit).
final class DesktopPilotController: @unchecked Sendable {
    private let fastCU: DesktopFastCUClient
    private let stateLock = NSLock()

    private var engine: AVAudioEngine?
    private var isRunning = false
    private var sessionId: String = UUID().uuidString

    // Audio resampling & 80 ms (1,280-sample) chunk accumulator
    private var pcmAccumulator = [Int16]()
    private let chunkSamples = 1280 // 80 ms @ 16 kHz
    private var preRollRing: [Data] = []
    private let maxPreRollChunks = 3 // 240 ms pre-roll
    private var speechActive = false
    private var silentChunksAfterSpeech = 0
    private let eosSilentChunks = 5 // 400 ms trailing silence -> commit!
    private let maxUtteranceChunks = 110 // ~8.8s safety cap per utterance
    private var utteranceChunkCount = 0
    private var noiseFloorRMS: Float = 0.008

    // Sequential async chunk queue (keeps exact PCM order without blocking audio thread!)
    private var chunkContinuation: AsyncStream<(Data, Bool)>.Continuation?
    private var consumerTask: Task<Void, Never>?

    // Live UI callbacks (invoked on MainActor)
    var onAudioLevel: (@MainActor @Sendable (Float) -> Void)?
    var onLiveTranscript: (@MainActor @Sendable (String, String) -> Void)?
    var onActionExecuted: (@MainActor @Sendable (String, Double, Bool) -> Void)?
    var onStatusNote: (@MainActor @Sendable (String) -> Void)?
    var onNeedsApproval: (@MainActor @Sendable (String, String) -> Void)?
    var onAskAri: (@MainActor @Sendable (String) -> Void)?
    var onExitRequested: (@MainActor @Sendable (String) -> Void)?

    init(fastCU: DesktopFastCUClient) {
        self.fastCU = fastCU
    }

    var active: Bool {
        stateLock.withLock { isRunning }
    }

    /// Starts dedicated Desktop Pilot mode on the live microphone.
    func start(
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunityProvider: @escaping @Sendable () -> DesktopSelfImmunitySnapshot,
        hostBaseURLProvider: @escaping @Sendable () -> URL?,
        hostPairingKeyProvider: @escaping @Sendable () -> String?
    ) -> Bool {
        let already = stateLock.withLock { isRunning }
        if already { return true }

        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            return false
        }
        guard micStatus == .authorized else {
            return false
        }

        let newSession = "pilot-\(UUID().uuidString.prefix(8))"
        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else { return false }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            return false
        }

        let (stream, continuation) = AsyncStream<(Data, Bool)>.makeStream(bufferingPolicy: .bufferingNewest(24))

        stateLock.withLock {
            self.sessionId = newSession
            self.engine = audioEngine
            self.isRunning = true
            self.pcmAccumulator.removeAll(keepingCapacity: true)
            self.preRollRing.removeAll(keepingCapacity: true)
            self.speechActive = false
            self.silentChunksAfterSpeech = 0
            self.utteranceChunkCount = 0
            self.noiseFloorRMS = 0.008
            self.chunkContinuation = continuation
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processAudioBuffer(buffer, converter: converter, targetFormat: targetFormat)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            continuation.finish()
            stateLock.withLock {
                self.engine = nil
                self.isRunning = false
                self.chunkContinuation = nil
            }
            return false
        }

        // Pre-warm the current screen immediately so the very first command has 0 ms screen encode delay!
        consumerTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            if let backend = self.fastCU.resolvedBackend(
                hostBaseURL: hostBaseURLProvider(),
                hostPairingKey: hostPairingKeyProvider()
            ) {
                let apps = await MainActor.run { DesktopInstalledAppScanner.shared.snapshot() }
                _ = await self.fastCU.ensureFreshScreen(
                    backend: backend,
                    inspector: inspector,
                    deviceId: deviceId,
                    installedApps: apps
                )
            }

            for await (pcmData, endOfUtterance) in stream {
                guard !Task.isCancelled, self.active else { break }
                await self.handleStreamedChunk(
                    pcmData: pcmData,
                    endOfUtterance: endOfUtterance,
                    sessionId: newSession,
                    inspector: inspector,
                    executor: executor,
                    deviceId: deviceId,
                    selfImmunityProvider: selfImmunityProvider,
                    hostBaseURLProvider: hostBaseURLProvider,
                    hostPairingKeyProvider: hostPairingKeyProvider
                )
            }
        }

        return true
    }

    func stop() {
        let (eng, cont, task): (AVAudioEngine?, AsyncStream<(Data, Bool)>.Continuation?, Task<Void, Never>?) = stateLock.withLock {
            let e = engine
            let c = chunkContinuation
            let t = consumerTask
            engine = nil
            chunkContinuation = nil
            consumerTask = nil
            isRunning = false
            speechActive = false
            silentChunksAfterSpeech = 0
            pcmAccumulator.removeAll(keepingCapacity: false)
            preRollRing.removeAll(keepingCapacity: false)
            return (e, c, t)
        }
        eng?.inputNode.removeTap(onBus: 0)
        eng?.stop()
        cont?.finish()
        task?.cancel()
        if let cb = onAudioLevel {
            Task { @MainActor in cb(0) }
        }
    }

    // MARK: - Audio Tap & Local Adaptive RMS VAD (Real-Time Safe)

    private func processAudioBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else { return }

        var error: NSError?
        var consumed = false
        converter.convert(to: outBuf, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard error == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else { return }

        let count = Int(outBuf.frameLength)
        let incoming = Array(UnsafeBufferPointer(start: int16Ptr, count: count))

        var chunksToEmit: [(Data, Bool)] = []
        var levelToPublish: Float = 0

        stateLock.withLock {
            guard isRunning else { return }
            pcmAccumulator.append(contentsOf: incoming)
            while pcmAccumulator.count >= chunkSamples {
                let slice = Array(pcmAccumulator.prefix(chunkSamples))
                pcmAccumulator.removeFirst(chunkSamples)

                var sumSq: Double = 0
                for s in slice {
                    let f = Double(s) / 32768.0
                    sumSq += f * f
                }
                let rms = Float(sqrt(sumSq / Double(chunkSamples)))
                levelToPublish = min(1.0, rms * 8.5)

                let data = slice.withUnsafeBufferPointer { buf in
                    Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<Int16>.size)
                }

                // Adaptive noise floor (tracks quiet room ambient gently when not speaking)
                let startThreshold = max(0.014, noiseFloorRMS * 2.6)
                let keepThreshold = max(0.010, noiseFloorRMS * 1.9)

                if !speechActive {
                    noiseFloorRMS = noiseFloorRMS * 0.96 + min(rms, 0.03) * 0.04
                    preRollRing.append(data)
                    if preRollRing.count > maxPreRollChunks {
                        preRollRing.removeFirst()
                    }
                    if rms >= startThreshold {
                        speechActive = true
                        silentChunksAfterSpeech = 0
                        utteranceChunkCount = preRollRing.count
                        // Flush 240 ms pre-roll as one merged opening chunk so first syllable is intact!
                        var opening = Data()
                        for r in preRollRing { opening.append(r) }
                        preRollRing.removeAll(keepingCapacity: true)
                        chunksToEmit.append((opening, false))
                    }
                } else {
                    utteranceChunkCount += 1
                    if rms >= keepThreshold {
                        silentChunksAfterSpeech = 0
                        chunksToEmit.append((data, false))
                    } else {
                        silentChunksAfterSpeech += 1
                        let forceEnd = (silentChunksAfterSpeech >= eosSilentChunks) || (utteranceChunkCount >= maxUtteranceChunks)
                        chunksToEmit.append((data, forceEnd))
                        if forceEnd {
                            speechActive = false
                            silentChunksAfterSpeech = 0
                            utteranceChunkCount = 0
                        }
                    }
                }
            }
        }

        if let cb = onAudioLevel {
            let lvl = levelToPublish
            Task { @MainActor in cb(lvl) }
        }
        if !chunksToEmit.isEmpty {
            let cont = stateLock.withLock { chunkContinuation }
            for item in chunksToEmit {
                cont?.yield(item)
            }
        }
    }

    // MARK: - Sequential 3-Stage Earlybird -> BiencWhen -> Valen-2B Execution Loop

    private func handleStreamedChunk(
        pcmData: Data,
        endOfUtterance: Bool,
        sessionId: String,
        inspector: DesktopAXInspector,
        executor: DesktopActionExecutor,
        deviceId: String,
        selfImmunityProvider: @escaping @Sendable () -> DesktopSelfImmunitySnapshot,
        hostBaseURLProvider: @escaping @Sendable () -> URL?,
        hostPairingKeyProvider: @escaping @Sendable () -> String?
    ) async {
        guard !DesktopAXInspector.isSecureEventInputActive() else {
            fastCU.invalidateScreenCache()
            return
        }
        guard let backend = fastCU.resolvedBackend(
            hostBaseURL: hostBaseURLProvider(),
            hostPairingKey: hostPairingKeyProvider()
        ) else {
            if endOfUtterance, let cb = onStatusNote {
                await cb("FastCU service unavailable")
            }
            return
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let apps = await MainActor.run { DesktopInstalledAppScanner.shared.snapshot() }
        let screen = await fastCU.ensureFreshScreen(
            backend: backend,
            inspector: inspector,
            deviceId: deviceId,
            installedApps: apps
        )

        guard let resp = await fastCU.sendAudioChunk(
            backend: backend,
            sessionId: sessionId,
            screen: screen,
            pcm16Data: pcmData,
            endOfUtterance: endOfUtterance,
            profile: "eager"
        ) else {
            return
        }

        // Update live Earlybird transcript in the pill!
        if !resp.text.isEmpty, let cb = onLiveTranscript {
            await cb(resp.text, resp.guess)
        }

        // Instant voice exit / emergency stop reflex ("stop", "exit pilot", "cancel desktop")
        let lowerPending = resp.pendingText.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lowerPending == "exit pilot" || lowerPending == "stop pilot" || lowerPending == "leave pilot"
            || DesktopLocalReflexMatcher.match(lowerPending) == .emergencyStop {
            if let cb = onExitRequested {
                await cb("voice_stop")
            }
            return
        }

        // Explicit Ari escalation ONLY when the user explicitly says "ask ari ..." / "hey ari ..."
        if endOfUtterance {
            let trimmedFull = resp.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowFull = trimmedFull.lowercased()
            for wake in ["ask ari ", "hey ari ", "tell ari "] {
                if lowFull.hasPrefix(wake) {
                    let prompt = String(trimmedFull.dropFirst(wake.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prompt.isEmpty, let cb = onAskAri {
                        await cb(prompt)
                    }
                    return
                }
            }
        }

        // Concrete action decided by Earlybird -> BiencWhen -> Valen-2B!
        let actionId = resp.action
        guard !DesktopFastSpecials.isSpecial(actionId),
              let screen,
              let cand = screen.candidatesById[actionId] else {
            if endOfUtterance && actionId == DesktopFastSpecials.handOff && !resp.pendingText.isEmpty {
                if let cb = onStatusNote {
                    await cb("No matching control · say \"ask Ari …\"")
                }
            }
            return
        }

        // HARD LIMIT (`AGENTS.md`): `.final`-tier destructive/outbound actions NEVER auto-execute!
        if cand.tier == .final {
            if endOfUtterance, let cb = onNeedsApproval {
                await cb(cand.title, resp.text)
            }
            return
        }

        let imm = selfImmunityProvider()
        let execResult = await fastCU.executeCandidate(
            cand,
            utterance: resp.pendingText.isEmpty ? resp.text : resp.pendingText,
            screen: screen,
            executor: executor,
            selfImmunity: imm
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        switch execResult {
        case .executed(let summary):
            fastCU.invalidateScreenCache()
            if let cb = onActionExecuted {
                await cb(summary, elapsedMs, resp.firedMid)
            }
        case .requiresApproval(let reason):
            if let cb = onNeedsApproval {
                await cb(reason, resp.text)
            }
        case .failed:
            if endOfUtterance, let cb = onStatusNote {
                await cb("Couldn't run \(cand.title)")
            }
        }
    }
}
