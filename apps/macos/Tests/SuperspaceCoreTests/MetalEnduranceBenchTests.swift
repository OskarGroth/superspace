import XCTest
import Metal
import CoreGraphics
import Darwin
import SuperspaceCore

final class MetalEnduranceBenchTests: XCTestCase {
    private final class BenchWebProvider: WebTextureProvider {
        var latestTexture: MTLTexture? = nil
        var isAvailable: Bool = false
        var isRunning: Bool = false
        var frameCount: UInt64 = 0
        var statusNote: String = ""
    }

    private final class BenchTerminalProvider: TerminalSurfaceProvider {
        let emulator: TerminalEmulator
        var isRunning: Bool = false
        var title: String = "Terminal"

        init(cols: Int = 80, rows: Int = 24, maxScrollback: Int = 200) {
            self.emulator = TerminalEmulator(cols: cols, rows: rows, maxScrollback: maxScrollback)
        }

        func snapshot() -> TerminalSnapshot { emulator.snapshot() }
        func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
        func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String? {
            emulator.extractCommandOutput(blockId: blockId, maxLines: maxLines)
        }
        func formatAskAgentDraft(blockId: UInt64) -> String? {
            emulator.formatAskAgentDraft(blockId: blockId)
        }
    }

    private struct TimingStats {
        let count: Int
        let avg: Double
        let p50: Double
        let p95: Double
        let p99: Double
        let maxVal: Double

        static func compute(_ samples: [Double]) -> TimingStats {
            guard !samples.isEmpty else {
                return TimingStats(count: 0, avg: 0, p50: 0, p95: 0, p99: 0, maxVal: 0)
            }
            let sorted = samples.sorted()
            let sum = sorted.reduce(0, +)
            func pct(_ q: Double) -> Double {
                let idx = min(sorted.count - 1, max(0, Int(ceil(q * Double(sorted.count))) - 1))
                return sorted[idx]
            }
            return TimingStats(
                count: sorted.count,
                avg: sum / Double(sorted.count),
                p50: pct(0.50),
                p95: pct(0.95),
                p99: pct(0.99),
                maxVal: sorted.last ?? 0
            )
        }

        var summary: String {
            String(
                format: "n=%d avg=%.3fms p50=%.3fms p95=%.3fms p99=%.3fms max=%.3fms",
                count, avg, p50, p95, p99, maxVal
            )
        }
    }

    private struct MemorySnapshot {
        let physFootprintMB: Double
        let residentMB: Double
        let gpuAllocatedMB: Double

        static func capture(device: MTLDevice) -> MemorySnapshot {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
            let kerr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            let physMB = (kerr == KERN_SUCCESS) ? Double(info.phys_footprint) / (1024.0 * 1024.0) : 0
            let resMB = (kerr == KERN_SUCCESS) ? Double(info.resident_size) / (1024.0 * 1024.0) : 0
            let gpuMB = Double(device.currentAllocatedSize) / (1024.0 * 1024.0)
            return MemorySnapshot(physFootprintMB: physMB, residentMB: resMB, gpuAllocatedMB: gpuMB)
        }

        var summary: String {
            String(format: "phys=%.1fMB rss=%.1fMB gpu=%.1fMB", physFootprintMB, residentMB, gpuAllocatedMB)
        }
    }

    // MARK: - Synthetic Endurance Fixtures

    private static func makeSyntheticSessions(count: Int, activeId: String) -> [SessionItem] {
        var sessions: [SessionItem] = []
        sessions.reserveCapacity(count)
        let rootCount = max(1, count / 2)
        for i in 0..<rootCount {
            let sid = (i == 0) ? activeId : "bench-sess-\(i)"
            sessions.append(SessionItem(
                id: sid,
                title: i == 0 ? "1000-Turn Metal Endurance Session" : "Workspace Feature Thread #\(i) — CoreText & Metal Compositor",
                projectName: "superspace",
                cwd: "/tmp/superspace-bench",
                backend: i % 3 == 0 ? "claude" : (i % 3 == 1 ? "codex" : "antigravity"),
                status: i % 7 == 0 ? "working" : "idle",
                attention: i == 2 ? "needs_approval" : nil,
                outcome: "Synthetic endurance thread #\(i)",
                glance: i % 7 == 0 ? "Profiling frame graph & cache locality" : nil,
                lastActivity: 1_735_689_600_000 - Double(i) * 60_000,
                pendingCount: i == 2 ? 1 : 0
            ))
        }
        for i in rootCount..<count {
            let parentIdx = i % max(1, rootCount / 2)
            let parentId = (parentIdx == 0) ? activeId : "bench-sess-\(parentIdx)"
            sessions.append(SessionItem(
                id: "bench-child-\(i)",
                title: "Worker #\(i) · Audit render pass & layout cache",
                projectName: "superspace",
                cwd: "/tmp/superspace-bench",
                backend: i % 2 == 0 ? "codex" : "claude",
                status: i % 5 == 0 ? "working" : "idle",
                attention: nil,
                outcome: nil,
                glance: i % 5 == 0 ? "Checking Metal ring buffer retention" : nil,
                lastActivity: 1_735_689_500_000 - Double(i) * 30_000,
                pendingCount: 0,
                parent: parentId
            ))
        }
        return sessions
    }

    private static func makeSyntheticDiffChanges(fileCount: Int, linesPerFile: Int) -> SessionChangesModel {
        var files: [ChangedFileModel] = []
        files.reserveCapacity(fileCount)
        let exts = ["swift", "ts", "metal", "rs", "py"]
        for f in 0..<fileCount {
            let ext = exts[f % exts.count]
            var hunks: [DiffHunkModel] = []
            let hunkCount = 4
            let perHunk = max(10, linesPerFile / hunkCount)
            var added = 0
            var removed = 0
            for h in 0..<hunkCount {
                var lines: [String] = []
                lines.reserveCapacity(perHunk)
                for l in 0..<perHunk {
                    let lineNo = h * 60 + l + 1
                    switch l % 5 {
                    case 0:
                        lines.append(" let frameMetric_\(f)_\(lineNo) = computePacing(slot: \(h), width: 1440.0) // context line")
                    case 1:
                        lines.append("-    let legacyCacheHit = lookupLinear(key: \"entry_\(f)_\(lineNo)\", bucket: widthBucket)")
                        removed += 1
                    case 2:
                        lines.append("+    let fastCacheHit = lookupLRU(key: \"entry_\(f)_\(lineNo)\", bucket: widthBucket) // O(1)")
                        added += 1
                    case 3:
                        lines.append("+    guard fastCacheHit.isValid && remainingBudgetMs < 8.33 else { return fallback(\(lineNo)) }")
                        added += 1
                    default:
                        lines.append("     commitMetalPass(encoder, target: sceneTex, scissor: bandRect_\(h))")
                    }
                }
                hunks.append(DiffHunkModel(
                    oldStart: h * 60 + 1,
                    oldLines: perHunk,
                    newStart: h * 60 + 1,
                    newLines: perHunk + 2,
                    lines: lines
                ))
            }
            files.append(ChangedFileModel(
                path: "apps/macos/Sources/SuperspaceCore/BenchModule\(f).\(ext)",
                oldPath: nil,
                status: "M",
                hunks: hunks,
                added: added,
                removed: removed,
                binary: false,
                tier: "core"
            ))
        }
        return SessionChangesModel(git: true, branch: "perf/metal-endurance", files: files, note: nil)
    }

    private static func makeStreamingMarkdownCorpus() -> String {
        var parts: [String] = []
        parts.append("## Live Streaming Endurance Turn — Metal Frame Graph & Cache Audit 🚀")
        parts.append("Evaluating sustained **120Hz ProMotion** frame pacing across `ChatVirtualizer`, `CoreTextAtlas`, `SceneBuilder`, and `MetalRenderer`. See [Metal Architecture](apps/macos/ARCHITECTURE.md) and [Apple Metal Docs](https://developer.apple.com/documentation/metal) for exact invariants — CJK (`超空間レンダラー · 日本語`) and emoji (`⚡🔥✨🧪`) stream continuously.")
        parts.append("""
        | Subsystem | Hot Path | Target Budget | Cache Strategy |
        | --- | --- | ---: | --- |
        | CoreTextAtlas | `appendGlyphQuads` + `cachedLine` | < 0.8 ms | LRU bounded |
        | ChatVirtualizer | `rebuildLiveTail` + `resolveVisibleBlocks` | < 0.5 ms | Incremental |
        | MetalRenderer | Pass 0A + Pass 1/2 + Pass 3 | < 2.0 ms | Scissored + cached |
        """)
        for section in 1...4 {
            parts.append("### Section \(section): Incremental Layout & Shader Pacing (`stage_\(section)`)")
            parts.append("- **Observation \(section).1**: Streaming into `rebuildLiveTail()` must avoid quadratic re-parsing of settled blocks (`MarkdownParser.parseRich`) while keeping `TextSelection` and *soft-wrap joins* byte-exact.")
            parts.append("- **Observation \(section).2**: Bounded LRU eviction prevents wholesale `removeAll()` frame spikes after hours of multi-session switching across `1000+` turns.")
            parts.append("""
            ```swift
            // Streaming benchmark block #\(section) — 30 lines of Swift
            public struct StreamStageMetrics_\(section): Sendable {
                public let stage: Int
                public let cpuPrepareMs: Double
                public let gpuEncodeMs: Double
                public let residentMB: Double
            }

            public func evaluateStage_\(section)(frames: [Double], thresholdMs: Double = 8.33) -> StreamStageMetrics_\(section) {
                var peak = 0.0
                var sum = 0.0
                for (idx, sample) in frames.enumerated() {
                    let weighted = sample * (1.0 + Double(idx % 3) * 0.01)
                    if weighted > peak { peak = weighted }
                    sum += weighted
                }
                let avg = frames.isEmpty ? 0.0 : sum / Double(frames.count)
                return StreamStageMetrics_\(section)(stage: \(section), cpuPrepareMs: avg, gpuEncodeMs: peak * 0.45, residentMB: 96.0)
            }
            ```
            """)
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Opt-in Release Endurance Benchmark (`SUPERSPACE_BENCH=1`)

    func testMetalEnduranceBenchmark() throws {
        guard ProcessInfo.processInfo.environment["SUPERSPACE_BENCH"] == "1" else {
            throw XCTSkip("Set SUPERSPACE_BENCH=1 to run the Metal endurance benchmark suite")
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }

        let runId = ProcessInfo.processInfo.environment["SUPERSPACE_BENCH_RUN"] ?? "1"
        let webProvider = BenchWebProvider()
        let terminalProvider = BenchTerminalProvider()
        let renderer = try MetalRenderer(
            device: device,
            webProvider: webProvider,
            terminalProvider: terminalProvider
        )

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4319")!, demoMode: false)
        state.presentationMode = .window
        state.themeSpring.snap(to: 0.0)
        state.expansionSpring.snap(to: 0.0)
        state.spaceSummonSpring.snap(to: 1.0)
        state.backdropConfig = BackdropConfig(style: .contours, environment: .obsidian, speed: 1.0, zoom: 1.55, ribbonIntensity: 1.0)

        let startMem = MemorySnapshot.capture(device: device)
        var peakPhysMB = startMem.physFootprintMB
        var peakRssMB = startMem.residentMB
        var peakGpuMB = startMem.gpuAllocatedMB

        func sampleMemory() -> MemorySnapshot {
            let m = MemorySnapshot.capture(device: device)
            if m.physFootprintMB > peakPhysMB { peakPhysMB = m.physFootprintMB }
            if m.residentMB > peakRssMB { peakRssMB = m.residentMB }
            if m.gpuAllocatedMB > peakGpuMB { peakGpuMB = m.gpuAllocatedMB }
            return m
        }

        let winW: Float = 1440
        let winH: Float = 900
        let scale: Float = 2.0

        // Warmup 3 frames so Metal pipelines & initial fonts are hot before timing
        let payload1000 = StressTestFixtures.makeHeavyChatThread(turnCount: 1000)
        state.sessions = Self.makeSyntheticSessions(count: 80, activeId: payload1000.session.id)
        state.activeSessionId = payload1000.session.id
        state.entries = payload1000.entries
        state.toolOutputsById = payload1000.toolOutputsById
        _ = renderer.imageCache.insertImageData(
            payload1000.inlineImagePNG,
            forKey: "\(payload1000.session.id)/\(payload1000.inlineImageKey)",
            maxDimension: 1024
        )
        for _ in 0..<3 {
            autoreleasepool {
                state.elapsedTime += 1.0 / 120.0
                let sc = renderer.prepareScene(state: state, windowW: winW, windowH: winH, scale: scale)
                state.applyScrollMetrics(from: sc)
                _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
            }
        }
        let postWarmMem = sampleMemory()

        // =========================================================================
        // Phase A: 1,000-Turn Thread 120Hz Scroll Sweep (Dark Obsidian + Light Opal)
        // =========================================================================
        var scrollCpuMs: [Double] = []
        var scrollGpuMs: [Double] = []
        var scrollTotalMs: [Double] = []
        scrollCpuMs.reserveCapacity(120)
        scrollGpuMs.reserveCapacity(120)
        scrollTotalMs.reserveCapacity(120)

        let atlasResetsBeforeA = renderer.atlas.resetCount
        for frame in 0..<120 {
            autoreleasepool {
                state.elapsedTime += 1.0 / 120.0
                // Toggle Light Opal halfway through to exercise both themes
                state.themeSpring.snap(to: frame >= 60 ? 1.0 : 0.0)
                let maxScroll = max(1.0, state.threadMaxScrollY)
                let t = Double(frame % 60) / 59.0
                let sweepFrac = t < 0.5 ? (t * 2.0) : ((1.0 - t) * 2.0)
                state.threadScrollY = sweepFrac * min(maxScroll, 45_000.0)

                let t0 = CFAbsoluteTimeGetCurrent()
                let sc = renderer.prepareScene(state: state, windowW: winW, windowH: winH, scale: scale)
                let t1 = CFAbsoluteTimeGetCurrent()
                state.applyScrollMetrics(from: sc)
                _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                let t2 = CFAbsoluteTimeGetCurrent()

                scrollCpuMs.append((t1 - t0) * 1000.0)
                scrollGpuMs.append(renderer.lastOffscreenGpuMs)
                scrollTotalMs.append((t2 - t0) * 1000.0)
            }
        }
        let atlasResetsA = renderer.atlas.resetCount - atlasResetsBeforeA
        let memAfterA = sampleMemory()
        state.themeSpring.snap(to: 0.0)
        state.threadScrollY = 0

        // =========================================================================
        // Phase B: Sustained Fast Streaming (80 tok/s into rich multi-block reply)
        // =========================================================================
        let streamCorpus = Self.makeStreamingMarkdownCorpus()
        let corpusChars = Array(streamCorpus)
        let streamTicks = 200
        state.livePhase = "working"
        state.liveFocus = "Writing Metal endurance analysis…"
        state.liveTurnStartedAt = Date().timeIntervalSince1970 * 1000.0 - 4000.0
        state.liveThoughtPreview = "Checking CoreText line cache hit rate, incremental streaming parse stability, and GPU pass reuse across sustained 120Hz sessions."

        var streamCpuMs: [Double] = []
        var streamGpuMs: [Double] = []
        var streamTotalMs: [Double] = []
        streamCpuMs.reserveCapacity(streamTicks)
        streamGpuMs.reserveCapacity(streamTicks)
        streamTotalMs.reserveCapacity(streamTicks)

        let atlasResetsBeforeB = renderer.atlas.resetCount
        for tick in 1...streamTicks {
            autoreleasepool {
                state.elapsedTime += 1.0 / 60.0
                let prefixLen = max(1, (corpusChars.count * tick) / streamTicks)
                state.livePartialText = String(corpusChars.prefix(prefixLen))

                let t0 = CFAbsoluteTimeGetCurrent()
                let sc = renderer.prepareScene(state: state, windowW: winW, windowH: winH, scale: scale)
                let t1 = CFAbsoluteTimeGetCurrent()
                state.applyScrollMetrics(from: sc)
                _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                let t2 = CFAbsoluteTimeGetCurrent()

                streamCpuMs.append((t1 - t0) * 1000.0)
                streamGpuMs.append(renderer.lastOffscreenGpuMs)
                streamTotalMs.append((t2 - t0) * 1000.0)
            }
        }
        let atlasResetsB = renderer.atlas.resetCount - atlasResetsBeforeB
        let memAfterB = sampleMemory()

        // Commit streamed turn cleanly
        state.livePhase = "idle"
        state.livePartialText = nil
        state.liveFocus = nil
        state.liveThoughtPreview = nil
        state.entries.append(ChatEntry(id: "stream-commit-1", kind: "assistant", text: streamCorpus, toolName: nil, isError: false))

        // =========================================================================
        // Phase C: Rapid Live Window Resizing + Splitter Drag (60 frames, scrolled mid-thread)
        // =========================================================================
        state.threadScrollY = min(state.threadMaxScrollY * 0.45, 22_000.0)
        state.isLiveResizing = true
        var resizeCpuMs: [Double] = []
        var resizeGpuMs: [Double] = []
        var resizeTotalMs: [Double] = []
        resizeCpuMs.reserveCapacity(60)
        resizeGpuMs.reserveCapacity(60)
        resizeTotalMs.reserveCapacity(60)

        for frame in 0..<60 {
            autoreleasepool {
                state.elapsedTime += 1.0 / 120.0
                let frac = Float(frame) / 59.0
                let wave = 0.5 - 0.5 * cos(frac * Float.pi * 2.0)
                let curW = (960.0 + wave * 720.0).rounded()
                let curH = (660.0 + wave * 390.0).rounded()
                state.sidebarWidthPt = 190.0 + wave * 60.0

                let t0 = CFAbsoluteTimeGetCurrent()
                let sc = renderer.prepareScene(state: state, windowW: curW, windowH: curH, scale: scale)
                let t1 = CFAbsoluteTimeGetCurrent()
                state.applyScrollMetrics(from: sc)
                _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                let t2 = CFAbsoluteTimeGetCurrent()

                resizeCpuMs.append((t1 - t0) * 1000.0)
                resizeGpuMs.append(renderer.lastOffscreenGpuMs)
                resizeTotalMs.append((t2 - t0) * 1000.0)
            }
        }
        state.isLiveResizing = false
        state.sidebarWidthPt = 220.0
        let memAfterC = sampleMemory()

        // =========================================================================
        // Phase D: Multi-Session Switching (10 heavy sessions) + Large Diffs Companion Slot
        // =========================================================================
        var altPayloads: [StressTestThreadPayload] = []
        altPayloads.reserveCapacity(10)
        for sIdx in 0..<10 {
            let base = StressTestFixtures.makeHeavyChatThread(turnCount: 180)
            let sid = "bench-switch-\(sIdx)"
            let remappedEntries = base.entries.map { e in
                ChatEntry(
                    id: "\(sid)-\(e.id)",
                    kind: e.kind,
                    text: "\(e.text)\n<!-- session:\(sIdx) -->",
                    toolName: e.toolName,
                    isError: e.isError,
                    toolUseId: e.toolUseId.map { "\(sid)-\($0)" },
                    imageKeys: e.imageKeys
                )
            }
            let remappedSession = SessionItem(
                id: sid,
                title: "Session Switch #\(sIdx)",
                projectName: "superspace",
                cwd: "/tmp/superspace-bench",
                backend: "claude",
                status: "idle",
                attention: nil,
                outcome: nil,
                glance: nil,
                lastActivity: 1_735_689_600_000,
                pendingCount: 0
            )
            altPayloads.append(StressTestThreadPayload(
                session: remappedSession,
                entries: remappedEntries,
                toolOutputsById: [:],
                inlineImageKey: base.inlineImageKey,
                inlineImagePNG: base.inlineImagePNG
            ))
        }

        let syntheticDiffs = Self.makeSyntheticDiffChanges(fileCount: 25, linesPerFile: 160)
        state.setPrimarySlot(.diffs)
        state.snapSpaceSlotTransitions()
        state.sessionChanges = syntheticDiffs
        state.selectedDiffFilePath = syntheticDiffs.files.first?.path

        var switchDiffCpuMs: [Double] = []
        var switchDiffGpuMs: [Double] = []
        var switchDiffTotalMs: [Double] = []
        switchDiffCpuMs.reserveCapacity(80)
        switchDiffGpuMs.reserveCapacity(80)
        switchDiffTotalMs.reserveCapacity(80)

        let atlasResetsBeforeD = renderer.atlas.resetCount
        for round in 0..<20 {
            let p = altPayloads[round % altPayloads.count]
            state.activeSessionId = p.session.id
            state.entries = p.entries
            state.threadScrollY = Double((round % 5) * 1800)
            state.selectedDiffFilePath = syntheticDiffs.files[round % syntheticDiffs.files.count].path

            for step in 0..<4 {
                autoreleasepool {
                    state.elapsedTime += 1.0 / 120.0
                    state.diffScrollY = Double(step * 420)
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let sc = renderer.prepareScene(state: state, windowW: winW, windowH: winH, scale: scale)
                    let t1 = CFAbsoluteTimeGetCurrent()
                    state.applyScrollMetrics(from: sc)
                    _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                    let t2 = CFAbsoluteTimeGetCurrent()

                    switchDiffCpuMs.append((t1 - t0) * 1000.0)
                    switchDiffGpuMs.append(renderer.lastOffscreenGpuMs)
                    switchDiffTotalMs.append((t2 - t0) * 1000.0)
                }
            }
        }
        let atlasResetsD = renderer.atlas.resetCount - atlasResetsBeforeD
        let memAfterD = sampleMemory()

        // =========================================================================
        // Phase E: Return to Calm Session & Settle to 0Hz Idle (Memory Retention)
        // =========================================================================
        altPayloads.removeAll(keepingCapacity: false)
        state.companionSlots = []
        state.snapSpaceSlotTransitions()
        state.sessionChanges = nil
        state.activeSessionId = "calm-idle"
        state.entries = [
            ChatEntry(id: "idle-u1", kind: "user", text: "Status check?", toolName: nil, isError: false),
            ChatEntry(id: "idle-a1", kind: "assistant", text: "All systems calm and settled at **0Hz idle**.", toolName: nil, isError: false)
        ]
        state.threadScrollY = 0
        state.livePhase = "idle"
        state.livePartialText = nil
        state.backdropConfig = BackdropConfig(style: .void, environment: .obsidian, speed: 1.0, zoom: 1.55, ribbonIntensity: 1.0)
        // Step springs cleanly to settled state
        for _ in 0..<180 {
            state.stepSprings(dt: 1.0 / 120.0)
        }
        // Render 4 calm frames after returning to idle
        for _ in 0..<4 {
            autoreleasepool {
                state.elapsedTime += 1.0 / 120.0
                let sc = renderer.prepareScene(state: state, windowW: 1280, windowH: 800, scale: scale)
                state.applyScrollMetrics(from: sc)
                _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
            }
        }
        let memIdle = sampleMemory()

        // Print structured benchmark summary
        print("=== [MetalEnduranceBench Run \(runId)] ===")
        print("[Phase A: 1000-Turn Scroll 120f] CPU:   \(TimingStats.compute(scrollCpuMs).summary)")
        print("[Phase A: 1000-Turn Scroll 120f] GPU:   \(TimingStats.compute(scrollGpuMs).summary)")
        print("[Phase A: 1000-Turn Scroll 120f] Total: \(TimingStats.compute(scrollTotalMs).summary) atlasResets=\(atlasResetsA)")
        print("[Phase B: Fast Stream 200t]      CPU:   \(TimingStats.compute(streamCpuMs).summary)")
        print("[Phase B: Fast Stream 200t]      GPU:   \(TimingStats.compute(streamGpuMs).summary)")
        print("[Phase B: Fast Stream 200t]      Total: \(TimingStats.compute(streamTotalMs).summary) atlasResets=\(atlasResetsB)")
        print("[Phase C: Live Resize 60f]       CPU:   \(TimingStats.compute(resizeCpuMs).summary)")
        print("[Phase C: Live Resize 60f]       GPU:   \(TimingStats.compute(resizeGpuMs).summary)")
        print("[Phase C: Live Resize 60f]       Total: \(TimingStats.compute(resizeTotalMs).summary)")
        print("[Phase D: Switch+Diffs 80f]      CPU:   \(TimingStats.compute(switchDiffCpuMs).summary)")
        print("[Phase D: Switch+Diffs 80f]      GPU:   \(TimingStats.compute(switchDiffGpuMs).summary)")
        print("[Phase D: Switch+Diffs 80f]      Total: \(TimingStats.compute(switchDiffTotalMs).summary) atlasResets=\(atlasResetsD)")
        print("[Memory] start: \(startMem.summary) | postWarm: \(postWarmMem.summary)")
        print("[Memory] afterA: \(memAfterA.summary) | afterB: \(memAfterB.summary) | afterC: \(memAfterC.summary) | afterD: \(memAfterD.summary)")
        print("[Memory] peak: phys=\(String(format: "%.1f", peakPhysMB))MB rss=\(String(format: "%.1f", peakRssMB))MB gpu=\(String(format: "%.1f", peakGpuMB))MB | retainedIdle: \(memIdle.summary)")
        print("[Atlas]  cachedGlyphs=\(renderer.atlas.cachedGlyphCount) totalResets=\(renderer.atlas.resetCount)")
        print("=== [/MetalEnduranceBench Run \(runId)] ===")

        XCTAssertTrue(state.canSuspendTo0Hz, "Calm settled state must be eligible for 0Hz idle suspension")
    }

    // MARK: - Deterministic Structural Invariants (Always Run in CI — Zero Wall-Clock Thresholds)

    func testCoreTextAtlasUTF16ExactIdentityBoundedLRUAndBakedQuadConsistency() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let atlas = CoreTextAtlas(device: device)

        // 1. Precomposed vs decomposed UTF-16 strings must NEVER alias in lineCache.
        let precomposed = "éXYZ"
        let decomposed = "e\u{0301}XYZ"
        XCTAssertEqual(precomposed, decomposed, "Swift String equality treats canonical forms as equal")
        XCTAssertEqual(precomposed.utf16.count, 4)
        XCTAssertEqual(decomposed.utf16.count, 5)
        let xPre = atlas.xOffset(in: precomposed, atUTF16Index: 4, role: .regular, sizePt: 13)
        let xDec = atlas.xOffset(in: decomposed, atUTF16Index: 5, role: .regular, sizePt: 13)
        XCTAssertGreaterThan(xPre, 10)
        XCTAssertGreaterThan(xDec, 10)
        let idxPre = atlas.characterIndex(in: precomposed, atXPt: xPre + 10, role: .regular, sizePt: 13)
        let idxDec = atlas.characterIndex(in: decomposed, atXPt: xDec + 10, role: .regular, sizePt: 13)
        XCTAssertEqual(idxPre, 4)
        XCTAssertEqual(idxDec, 5)

        // 2. Bounded LRU eviction in lineCache, wrapCache, and truncateCache (never wholesale-wipes to 0).
        let hotLine = "Hot visible anchor line"
        _ = atlas.measureWidth(text: hotLine, role: .regular, sizePt: 13)
        for i in 0..<(CoreTextAtlas.maxLineCacheEntries + 400) {
            _ = atlas.measureWidth(text: "unique-line-\(i)", role: .regular, sizePt: 13)
            if i % 200 == 0 {
                _ = atlas.measureWidth(text: hotLine, role: .regular, sizePt: 13)
            }
        }
        XCTAssertLessThanOrEqual(atlas.cachedLineCount, CoreTextAtlas.maxLineCacheEntries)
        XCTAssertGreaterThan(
            atlas.cachedLineCount,
            CoreTextAtlas.maxLineCacheEntries / 2,
            "LRU eviction must trim oldest slice instead of wholesale-wiping lineCache"
        )

        for i in 0..<(CoreTextAtlas.maxWrapCacheEntries + 200) {
            _ = atlas.wrapLinesDetailed(
                text: "Wrap sample line \(i) with enough prose to wrap across lines cleanly.",
                role: .regular,
                sizePt: 13,
                maxWidthPt: 140
            )
        }
        XCTAssertLessThanOrEqual(atlas.cachedWrapCount, CoreTextAtlas.maxWrapCacheEntries)
        XCTAssertGreaterThan(atlas.cachedWrapCount, CoreTextAtlas.maxWrapCacheEntries / 2)

        for i in 0..<(CoreTextAtlas.maxTruncateCacheEntries + 200) {
            let truncated = atlas.truncateSingleLine(
                text: "Long truncatable title number \(i) — Superspace Native Metal Endurance",
                role: .medium,
                sizePt: 12,
                maxWidthPt: 96
            )
            XCTAssertTrue(truncated.hasSuffix("…"))
        }
        XCTAssertLessThanOrEqual(atlas.cachedTruncateCount, CoreTextAtlas.maxTruncateCacheEntries)
        XCTAssertGreaterThan(atlas.cachedTruncateCount, CoreTextAtlas.maxTruncateCacheEntries / 2)

        // 3. Pre-baked glyph quads re-bake cleanly after clearAtlas() and scale transitions.
        var vertsBefore: [TextVertexGPU] = []
        let adv1 = atlas.appendGlyphQuads(
            text: "Hello 🚀 日本語",
            xPt: 10, yPt: 20,
            role: .regular, sizePt: 13,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &vertsBefore
        )
        XCTAssertGreaterThan(adv1, 20)
        XCTAssertGreaterThan(vertsBefore.count, 0)
        XCTAssertEqual(vertsBefore.count % 6, 0)

        atlas.clearAtlas()
        var vertsAfterReset: [TextVertexGPU] = []
        let adv2 = atlas.appendGlyphQuads(
            text: "Hello 🚀 日本語",
            xPt: 10, yPt: 20,
            role: .regular, sizePt: 13,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &vertsAfterReset
        )
        XCTAssertEqual(adv1, adv2, accuracy: 0.001)
        XCTAssertEqual(vertsBefore.count, vertsAfterReset.count)

        var vertsScale1: [TextVertexGPU] = []
        _ = atlas.appendGlyphQuads(
            text: "Hello 🚀 日本語",
            xPt: 10, yPt: 20,
            role: .regular, sizePt: 13,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 1.0,
            into: &vertsScale1
        )
        XCTAssertEqual(vertsBefore.count, vertsScale1.count)
    }

    func testChatVirtualizerIncrementalStreamingMatchesFreshFullParseExactly() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let atlas = CoreTextAtlas(device: device)
        let incrementalVirt = ChatVirtualizer()

        let baseEntries = [
            ChatEntry(id: "u-1", kind: "user", text: "Stream a rich multi-block answer.", toolName: nil, isError: false)
        ]

        let fullMarkdown = """
        # Streaming Heading 1 🚀

        Intro paragraph with **bold**, *italic*, `inlineCode()`, and [Docs](https://superspace.sh/docs).

        <thinking>
        Checking fence boundaries and blank lines inside thinking tags.

        Second paragraph inside thinking tag must not split prematurely.
        </thinking>

        ## Code Block Section

        ```swift
        func sample() -> Int {
            // Blank line inside code fence must NOT split!

            return 42
        }
        ```

        - First bullet with `token`
        - [x] Checked task item

        > Quoted observation line
        > continued on next line

        | Key | Value |
        | --- | ---: |
        | p50 | 0.22ms |
        | p99 | 0.91ms |

        ### Final Section

        Closing paragraph after table and heading.
        """

        let chars = Array(fullMarkdown)
        let checkpoints = stride(from: 17, through: chars.count, by: 23).map { $0 } + [chars.count]

        for len in checkpoints {
            let partial = String(chars.prefix(len))
            incrementalVirt.update(
                entries: baseEntries,
                livePartialText: partial,
                maxWidthPt: 460,
                atlas: atlas,
                sessionId: "inc-stream-test",
                isWorking: true,
                liveStatusLabel: "Streaming…"
            )

            let freshVirt = ChatVirtualizer()
            freshVirt.update(
                entries: baseEntries,
                livePartialText: partial,
                maxWidthPt: 460,
                atlas: atlas,
                sessionId: "inc-stream-test",
                isWorking: true,
                liveStatusLabel: "Streaming…"
            )

            XCTAssertEqual(
                incrementalVirt.blocks,
                freshVirt.blocks,
                "Incremental live-tail blocks must match fresh full parse exactly at prefix len=\(len)"
            )
            XCTAssertEqual(
                incrementalVirt.totalContentHeight,
                freshVirt.totalContentHeight,
                accuracy: 0.01,
                "Incremental live-tail total height must match fresh full parse at prefix len=\(len)"
            )
        }

        // Also verify mid-stream width change and full replacement produce exact parity
        let replacement = "## Replaced Reply\n\nDifferent content after rewrite."
        incrementalVirt.update(
            entries: baseEntries,
            livePartialText: replacement,
            maxWidthPt: 340,
            atlas: atlas,
            sessionId: "inc-stream-test",
            isWorking: true,
            liveStatusLabel: "Streaming…"
        )
        let freshReplaced = ChatVirtualizer()
        freshReplaced.update(
            entries: baseEntries,
            livePartialText: replacement,
            maxWidthPt: 340,
            atlas: atlas,
            sessionId: "inc-stream-test",
            isWorking: true,
            liveStatusLabel: "Streaming…"
        )
        XCTAssertEqual(incrementalVirt.blocks, freshReplaced.blocks)

        // Verify bounded LRU eviction on ChatVirtualizer caches
        let bigPayload = StressTestFixtures.makeHeavyChatThread(turnCount: 220)
        incrementalVirt.update(
            entries: bigPayload.entries,
            livePartialText: nil,
            maxWidthPt: 460,
            atlas: atlas,
            sessionId: "lru-cache-test"
        )
        _ = incrementalVirt.blocks // materializes all slots (~660 entries > maxCacheEntries=512)
        XCTAssertLessThanOrEqual(incrementalVirt.cachedLayoutCount, ChatVirtualizer.maxCacheEntries)
        XCTAssertLessThanOrEqual(incrementalVirt.cachedParsedEntryCount, ChatVirtualizer.maxParsedEntries)
        XCTAssertGreaterThan(incrementalVirt.cachedLayoutCount, ChatVirtualizer.maxCacheEntries / 2)
        XCTAssertGreaterThan(incrementalVirt.cachedParsedEntryCount, ChatVirtualizer.maxParsedEntries / 2)
    }

    func testMetalRendererPass0ACachingAndPostBurstRingBufferShrink() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: BenchWebProvider(),
            terminalProvider: BenchTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4319")!, demoMode: false)
        state.presentationMode = .window
        state.themeSpring.snap(to: 0.0)
        state.expansionSpring.snap(to: 0.0)
        state.spaceSummonSpring.snap(to: 1.0)
        state.backdropConfig = BackdropConfig(style: .contours, environment: .obsidian, speed: 1.0, zoom: 1.55, ribbonIntensity: 1.0)
        state.entries = [
            ChatEntry(id: "u1", kind: "user", text: "Hello", toolName: nil, isError: false),
            ChatEntry(id: "a1", kind: "assistant", text: "World", toolName: nil, isError: false)
        ]

        let initialRingBytes = renderer.totalRingBufferBytes

        // 1. Pass 0A caches within 20Hz window (50ms) and refreshes on time, theme, config, working, or resize.
        func stepAndEncode(dt: Double, w: Float = 1000, h: Float = 700, forceContours: Bool = false) {
            state.elapsedTime += dt
            let sc = renderer.prepareScene(state: state, windowW: w, windowH: h, scale: 2.0)
            _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: forceContours)
        }

        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 1, "First frame must render Pass 0A backdrop")

        // Three 120Hz frames (+8.33ms each = 25ms < 50ms) must reuse cached Pass 0A backdrop
        stepAndEncode(dt: 1.0 / 120.0)
        stepAndEncode(dt: 1.0 / 120.0)
        stepAndEncode(dt: 1.0 / 120.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 1, "120Hz frames inside 20Hz interval must skip Pass 0A")

        // Crossing 50ms interval refreshes Pass 0A
        stepAndEncode(dt: 0.04)
        XCTAssertEqual(renderer.contoursPassRenderCount, 2, "Advancing past 50ms must refresh Pass 0A")

        // Theme change immediately refreshes Pass 0A even with dt=0
        state.themeSpring.snap(to: 1.0)
        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 3, "Theme transition must immediately refresh Pass 0A")

        // Backdrop config with speed=0 renders once and stays cached indefinitely across time
        state.backdropConfig = BackdropConfig(style: .void, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 4, "Backdrop config change must immediately refresh Pass 0A")
        stepAndEncode(dt: 10.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 4, "Zero-speed backdrop must stay cached across time advances")

        // forceContoursRefresh=true always renders immediately
        stepAndEncode(dt: 0.0, forceContours: true)
        XCTAssertEqual(renderer.contoursPassRenderCount, 5, "forceContoursRefresh must force Pass 0A render")

        // 2. Post-burst GPU ring buffer growth and automatic calm hysteresis shrink
        let burstVerts = [TextVertexGPU](
            repeating: TextVertexGPU(pos: .zero, uv: .zero, color: SIMD4<Float>(1, 1, 1, 1), clipRect: .zero),
            count: 72_000
        )
        for _ in 0..<3 {
            let sc = renderer.prepareScene(state: state, windowW: 1000, windowH: 700, scale: 2.0)
            renderer.ctx.layerText[RenderLayer.base.rawValue].append(contentsOf: burstVerts)
            _ = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
        }
        let burstRingBytes = renderer.totalRingBufferBytes
        XCTAssertGreaterThan(burstRingBytes, initialRingBytes, "Burst frame must grow GPU text ring buffers")

        // Sustained calm frames (3 slots * 16 hysteresis frames = 48 frames + margin) must shrink ring buffers back
        for _ in 0..<60 {
            stepAndEncode(dt: 1.0 / 120.0)
        }
        XCTAssertEqual(
            renderer.totalRingBufferBytes,
            initialRingBytes,
            "Ring buffers must automatically shrink back to baseline after sustained calm usage"
        )
    }

    func testSidebarLineageMemoizationAndDiffSyntaxHighlighterCacheParity() {
        let sessions = Self.makeSyntheticSessions(count: 60, activeId: "root-0")
        let first = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: [])
        let second = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: [])
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 60)

        let collapsed = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: ["root-0"])
        XCTAssertLessThan(collapsed.count, first.count)

        // Verify syntax highlighter returns consistent spans across repeated & high-volume calls
        let swiftLine = "public func render(frame: Int) -> Bool { return frame > 0 } // comment"
        let s1 = DiffSyntaxHighlighter.tokenize(line: swiftLine, fileExtension: ".swift")
        let s2 = DiffSyntaxHighlighter.tokenize(line: swiftLine, fileExtension: "swift")
        XCTAssertEqual(s1, s2)
        XCTAssertTrue(s1.contains { $0.kind == .keyword && $0.text == "func" })
        XCTAssertTrue(s1.contains { $0.kind == .comment })

        for i in 0..<(DiffSyntaxHighlighter.maxCachedTokenLines + 300) {
            let spans = DiffSyntaxHighlighter.tokenize(line: "let v\(i) = \(i) + \"str_\(i)\"", fileExtension: "swift")
            XCTAssertFalse(spans.isEmpty)
        }
    }
}
