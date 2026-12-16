import AppKit
import AVFoundation
import Foundation
import SuperspaceCore

/// Dedicated Skydive / OpenDive Desktop Pilot controller.
///
/// Runs cleanly separated from Ari's conversational Voice Mode:
/// - Captures live 16 kHz mono Int16 PCM via `AVAudioEngine` with a 240 ms pre-roll ring buffer
///   and adaptive local RMS VAD (0 bytes sent during silence; 480 ms trailing silence commits).
/// - Uses a **lossless PCM coalescing buffer** (sending 160 ms batches or coalescing any audio
///   recorded while a Tailscale RTT is in flight) so ZERO audio frames are ever dropped!
/// - Streams to Mac Studio's `/api/desktop/fast-cu/audio` (`Earlybird-29M` + `NameBias` ->
///   `BiencWhen` -> `Valen-2B` in ONE hop) + instant Rule 0 (`DesktopAppFastPath`) app switching.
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

    // Audio resampling & 80 ms (1,280-sample) VAD analysis frames
    private var pcmAccumulator = [Int16]()
    private let chunkSamples = 1280 // 80 ms @ 16 kHz
    private var preRollRing: [Data] = []
    private let maxPreRollChunks = 3 // 240 ms pre-roll
    private var speechActive = false
    private var silentChunksAfterSpeech = 0
    private let eosSilentChunks = 6 // 480 ms trailing silence -> commit!
    private let maxUtteranceChunks = 110 // ~8.8s safety cap
    private var utteranceChunkCount = 0
    private var speechChunksSinceFlush = 0
    private var noiseFloorRMS: Float = 0.005

    // Lossless PCM coalescing queue: audio thread appends PCM bytes; consumer drains ALL bytes at once!
    private var queuedUtterances: [(pcm: Data, endOfUtterance: Bool)] = []
    private var livePCMBuffer = Data()
    private var signalContinuation: AsyncStream<Void>.Continuation?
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

        let (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(2))

        stateLock.withLock {
            self.sessionId = newSession
            self.engine = audioEngine
            self.isRunning = true
            self.pcmAccumulator.removeAll(keepingCapacity: true)
            self.preRollRing.removeAll(keepingCapacity: true)
            self.queuedUtterances.removeAll(keepingCapacity: true)
            self.livePCMBuffer.removeAll(keepingCapacity: true)
            self.speechActive = false
            self.silentChunksAfterSpeech = 0
            self.utteranceChunkCount = 0
            self.speechChunksSinceFlush = 0
            self.noiseFloorRMS = 0.005
            self.signalContinuation = wakeContinuation
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.processAudioBuffer(buffer, converter: converter, targetFormat: targetFormat)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            wakeContinuation.finish()
            stateLock.withLock {
                self.engine = nil
                self.isRunning = false
                self.signalContinuation = nil
            }
            return false
        }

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

            for await _ in wakeStream {
                while !Task.isCancelled && self.active {
                    guard let next = self.dequeueNextCoalescedBatch() else { break }
                    await self.handleStreamedBatch(
                        pcmData: next.pcm,
                        endOfUtterance: next.endOfUtterance,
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
        }

        return true
    }

    func stop() {
        let (eng, cont, task): (AVAudioEngine?, AsyncStream<Void>.Continuation?, Task<Void, Never>?) = stateLock.withLock {
            let e = engine
            let c = signalContinuation
            let t = consumerTask
            engine = nil
            signalContinuation = nil
            consumerTask = nil
            isRunning = false
            speechActive = false
            silentChunksAfterSpeech = 0
            pcmAccumulator.removeAll(keepingCapacity: false)
            preRollRing.removeAll(keepingCapacity: false)
            queuedUtterances.removeAll(keepingCapacity: false)
            livePCMBuffer.removeAll(keepingCapacity: false)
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

    private func dequeueNextCoalescedBatch() -> (pcm: Data, endOfUtterance: Bool)? {
        stateLock.withLock {
            // Always finish any completed utterance batch first (in strict FIFO order!)
            if !queuedUtterances.isEmpty {
                return queuedUtterances.removeFirst()
            }
            if !livePCMBuffer.isEmpty {
                let data = livePCMBuffer
                livePCMBuffer = Data()
                return (data, false)
            }
            return nil
        }
    }

    // MARK: - Audio Tap & Adaptive Local RMS VAD (Real-Time Safe, Zero Dropped Audio!)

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

        var shouldWake = false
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
                levelToPublish = min(1.0, rms * 10.0)

                let data = slice.withUnsafeBufferPointer { buf in
                    Data(bytes: buf.baseAddress!, count: buf.count * MemoryLayout<Int16>.size)
                }

                // Tuned for MacBook Pro & Mac Studio mics (quiet voice starts cleanly, ambient fan doesn't latch)
                let startThreshold = max(0.008, noiseFloorRMS * 2.2)
                let keepThreshold = max(0.006, noiseFloorRMS * 1.5)

                if !speechActive {
                    noiseFloorRMS = noiseFloorRMS * 0.96 + min(rms, 0.025) * 0.04
                    preRollRing.append(data)
                    if preRollRing.count > maxPreRollChunks {
                        preRollRing.removeFirst()
                    }
                    if rms >= startThreshold {
                        speechActive = true
                        silentChunksAfterSpeech = 0
                        utteranceChunkCount = preRollRing.count
                        speechChunksSinceFlush = 0
                        for r in preRollRing { livePCMBuffer.append(r) }
                        preRollRing.removeAll(keepingCapacity: true)
                        shouldWake = true
                    }
                } else {
                    utteranceChunkCount += 1
                    livePCMBuffer.append(data)
                    speechChunksSinceFlush += 1

                    if rms >= keepThreshold {
                        silentChunksAfterSpeech = 0
                        // Wake every 160 ms (2 chunks) during active speech so Tailscale never backs up!
                        if speechChunksSinceFlush >= 2 {
                            speechChunksSinceFlush = 0
                            shouldWake = true
                        }
                    } else {
                        silentChunksAfterSpeech += 1
                        let forceEnd = (silentChunksAfterSpeech >= eosSilentChunks) || (utteranceChunkCount >= maxUtteranceChunks)
                        if forceEnd {
                            let finalPCM = livePCMBuffer
                            livePCMBuffer = Data()
                            queuedUtterances.append((finalPCM, true))
                            speechActive = false
                            silentChunksAfterSpeech = 0
                            utteranceChunkCount = 0
                            speechChunksSinceFlush = 0
                            shouldWake = true
                        } else if speechChunksSinceFlush >= 2 {
                            speechChunksSinceFlush = 0
                            shouldWake = true
                        }
                    }
                }
            }
        }

        if let cb = onAudioLevel {
            let lvl = levelToPublish
            Task { @MainActor in cb(lvl) }
        }
        if shouldWake {
            let cont = stateLock.withLock { signalContinuation }
            cont?.yield(())
        }
    }

    // MARK: - Sequential 3-Stage Earlybird -> BiencWhen -> Valen-2B Execution Loop

    private func handleStreamedBatch(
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
            if endOfUtterance, let cb = onStatusNote {
                await cb("FastCU host unreachable")
            }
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

        // Rule 0 (0 ms): Instant app open on "open Finder" / "open Safari" / "switch to Chrome"
        if !resp.pendingText.isEmpty,
           let appHit = DesktopAppFastPath.matchInstalled(words: resp.pendingText, apps: apps),
           let screen {
            let appCand = DesktopFastCandidate(
                id: "app:\(appHit.app.name)",
                kind: .app,
                title: appHit.app.name,
                detail: appHit.app.running ? "running" : "launch app",
                tier: .look,
                bundleId: appHit.app.bundleId
            )
            let execResult = await fastCU.executeCandidate(
                appCand,
                utterance: resp.pendingText,
                screen: screen,
                executor: executor,
                selfImmunity: selfImmunityProvider()
            )
            if case .executed(let summary) = execResult {
                fastCU.invalidateScreenCache()
                if !endOfUtterance {
                    _ = await fastCU.sendAudioChunk(
                        backend: backend,
                        sessionId: sessionId,
                        screen: nil,
                        pcm16Data: Data(),
                        endOfUtterance: false,
                        reset: true
                    )
                }
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                if let cb = onActionExecuted {
                    await cb(summary, elapsedMs, !endOfUtterance)
                }
                return
            }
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
                    await cb("Heard \"\(resp.pendingText.prefix(28))\" · no control")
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
        case .failed(let reason):
            if let cb = onStatusNote {
                await cb("Couldn't run \(cand.title) (\(reason))")
            }
        }
    }
}
