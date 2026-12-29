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
        state.backdropConfig = BackdropConfig(style: .caustics, environment: .obsidian, speed: 1.0, zoom: 1.55, ribbonIntensity: 1.0)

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
                let texA = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                XCTAssertNotNil(texA, "Phase A offscreen encode must succeed")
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
                let texB = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                XCTAssertNotNil(texB, "Phase B offscreen encode must succeed")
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
                let texC = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                XCTAssertNotNil(texC, "Phase C offscreen encode must succeed")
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
                    let texD = renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false)
                    XCTAssertNotNil(texD, "Phase D offscreen encode must succeed")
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
                XCTAssertNotNil(renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: false))
            }
        }
        // Deterministically advance past the 1.2s real-time idle grace window (independent of benchmark runtime speed)
        state.lastActivityWallTime = CFAbsoluteTimeGetCurrent() - 5.0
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

        // 1. Precomposed vs decomposed UTF-16 strings must NEVER alias in lineCache, wrapCache, or truncateCache.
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

        let truncPre = atlas.truncateSingleLine(text: precomposed, role: .regular, sizePt: 13, maxWidthPt: 200)
        let truncDec = atlas.truncateSingleLine(text: decomposed, role: .regular, sizePt: 13, maxWidthPt: 200)
        XCTAssertEqual(truncPre.utf16.count, 4, "truncateCache must preserve precomposed UTF-16 code units")
        XCTAssertEqual(truncDec.utf16.count, 5, "truncateCache must NOT alias decomposed UTF-16 onto precomposed")

        let wrapPre = atlas.wrapLinesDetailed(text: precomposed, role: .regular, sizePt: 13, maxWidthPt: 200)
        let wrapDec = atlas.wrapLinesDetailed(text: decomposed, role: .regular, sizePt: 13, maxWidthPt: 200)
        XCTAssertEqual(wrapPre.first?.text.utf16.count, 4)
        XCTAssertEqual(wrapDec.first?.text.utf16.count, 5, "wrapCache must NOT alias decomposed UTF-16 onto precomposed")

        // Exact width precision in truncateCache (no 0.1pt rounding collision)
        let tightText = "ExactWidthTruncationBoundaryCheck"
        let exactW = atlas.measureWidth(text: tightText, role: .regular, sizePt: 13)
        let fitsExact = atlas.truncateSingleLine(text: tightText, role: .regular, sizePt: 13, maxWidthPt: exactW + 0.01)
        let tightTrunc = atlas.truncateSingleLine(text: tightText, role: .regular, sizePt: 13, maxWidthPt: exactW - 0.01)
        XCTAssertEqual(fitsExact, tightText)
        XCTAssertTrue(tightTrunc.hasSuffix("…"), "Sub-0.1pt narrower maxWidthPt must NOT alias fitting cached truncation")

        // 2. Bounded LRU eviction in lineCache, wrapCache, and truncateCache (hot entries survive eviction).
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
        let countBeforeHotLookup = atlas.cachedLineCount
        _ = atlas.measureWidth(text: hotLine, role: .regular, sizePt: 13)
        XCTAssertEqual(atlas.cachedLineCount, countBeforeHotLookup, "Hot frequently accessed line must survive LRU eviction")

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

        // 3. Baked glyph quad memory stays strictly bounded on long streaming prefixes and clears to 0 on reset.
        var streamVerts: [TextVertexGPU] = []
        for n in 1...120 {
            let longPrefix = String(repeating: "x", count: CoreTextAtlas.maxBakedQuadsPerLine + n)
            streamVerts.removeAll(keepingCapacity: true)
            _ = atlas.appendGlyphQuads(
                text: longPrefix,
                xPt: 0, yPt: 0,
                role: .mono, sizePt: 12,
                color: SIMD4<Float>(1, 1, 1, 1),
                clipPx: .zero, scale: 2.0,
                into: &streamVerts
            )
        }
        XCTAssertLessThanOrEqual(
            atlas.bakedQuadCount,
            CoreTextAtlas.maxTotalBakedQuads,
            "Long streaming lines must bypass baking and stay within the global baked-quad budget"
        )

        // Sparse whitespace-heavy lines must compact over-allocated baked arrays instead of leaking capacity
        atlas.clearAtlas()
        var sparseVerts: [TextVertexGPU] = []
        for i in 0..<100 {
            let sparse = String(format: "%04d", i) + String(repeating: " ", count: 240)
            sparseVerts.removeAll(keepingCapacity: true)
            _ = atlas.appendGlyphQuads(
                text: sparse,
                xPt: 0, yPt: 0,
                role: .mono, sizePt: 13,
                color: SIMD4<Float>(1, 1, 1, 1),
                clipPx: .zero, scale: 2.0,
                into: &sparseVerts
            )
        }
        XCTAssertLessThan(
            atlas.bakedQuadCount,
            2000,
            "Sparse whitespace-heavy lines must compact baked quad arrays rather than retaining 244-slot capacities"
        )

        // 4. Pre-baked glyph quads re-bake with fresh UVs after clearAtlas() + repacking and scale transitions.
        atlas.clearAtlas()
        XCTAssertEqual(atlas.bakedQuadCount, 0, "clearAtlas() must immediately release all baked quad arrays")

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

        // Reset atlas and rasterize a different wide glyph string FIRST so "Hello 🚀 日本語" packs at different UVs!
        atlas.clearAtlas()
        XCTAssertEqual(atlas.bakedQuadCount, 0)
        var spacerVerts: [TextVertexGPU] = []
        _ = atlas.appendGlyphQuads(
            text: "WWWWMMMMQQQQ",
            xPt: 0, yPt: 0,
            role: .bold, sizePt: 28,
            color: SIMD4<Float>(1, 1, 1, 1),
            clipPx: .zero, scale: 2.0,
            into: &spacerVerts
        )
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
        XCTAssertNotEqual(
            vertsBefore.first?.uv,
            vertsAfterReset.first?.uv,
            "Re-baked quads after clearAtlas() + different packing order must emit updated atlas UVs"
        )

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
        XCTAssertLessThan(
            vertsScale1[0].pos.x,
            vertsAfterReset[0].pos.x,
            "1x scale vertex positions must differ cleanly from 2x scale positions"
        )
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

        func assertMatchesUnsplitReference(_ partial: String, maxWidthPt: CGFloat = 460, label: String) {
            incrementalVirt.update(
                entries: baseEntries,
                livePartialText: partial,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                sessionId: "inc-stream-test",
                isWorking: true,
                liveStatusLabel: "Streaming…"
            )

            // Independent reference with incremental prefix splitting explicitly disabled!
            let referenceVirt = ChatVirtualizer()
            referenceVirt.incrementalStreamingSplitEnabled = false
            referenceVirt.update(
                entries: baseEntries,
                livePartialText: partial,
                maxWidthPt: maxWidthPt,
                atlas: atlas,
                sessionId: "inc-stream-test",
                isWorking: true,
                liveStatusLabel: "Streaming…"
            )

            XCTAssertEqual(
                incrementalVirt.blocks,
                referenceVirt.blocks,
                "Incremental blocks must match unsplit reference exactly (\(label))"
            )
            XCTAssertEqual(
                incrementalVirt.totalContentHeight,
                referenceVirt.totalContentHeight,
                accuracy: 0.01,
                "Incremental height must match unsplit reference (\(label))"
            )
            let incSel = incrementalVirt.blocks.flatMap { incrementalVirt.selectableLines(for: $0) }
            let refSel = referenceVirt.blocks.flatMap { referenceVirt.selectableLines(for: $0) }
            XCTAssertEqual(incSel.count, refSel.count, "Selectable line count mismatch (\(label))")
            for (a, b) in zip(incSel, refSel) {
                XCTAssertTrue(
                    a.text.utf16.elementsEqual(b.text.utf16),
                    "Exact UTF-16 selectable text mismatch (\(label)): '\(a.text)' vs '\(b.text)'"
                )
            }
        }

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
        | ```fence-in-table | ok |
        | p99 | 0.91ms |

        ```swift
        let afterTable = 1

        let stillInFence = 2
        ```

        ### Final Section

        Closing paragraph after table and heading.
        """

        let chars = Array(fullMarkdown)
        let checkpoints = stride(from: 17, through: chars.count, by: 23).map { $0 } + [chars.count]
        for len in checkpoints {
            assertMatchesUnsplitReference(String(chars.prefix(len)), label: "prefix len=\(len)")
        }

        // Adversarial regression cases: NBSP before <thinking>, CRLF fences, and canonically equivalent prefix rewrite
        let adversarialCases: [(String, String)] = [
            ("nbsp-thinking-step1", "\u{00A0}<thinking>first\n\n"),
            ("nbsp-thinking-step2", "\u{00A0}<thinking>first\n\nsecret\n</thinking>"),
            ("crlf-fence-step1", "intro\r\n```swift\na\n\n"),
            ("crlf-fence-step2", "intro\r\n```swift\na\n\nb\n```"),
            ("canonical-prefix-1", "e\u{0301}\n\nb"),
            ("canonical-prefix-2", "é\n\nHELLO\n\nworld"),
            ("canonical-noop-check", "e\u{0301}\n\nHELLO\n\nworld"),
            ("table-fence-row", "| A | B |\n| --- | --- |\n| ```x | y |\n\n```swift\nline1\n\nline2\n```"),
        ]
        for (name, sample) in adversarialCases {
            assertMatchesUnsplitReference(sample, label: name)
        }

        // Mid-stream width change and full replacement
        assertMatchesUnsplitReference(
            "## Replaced Reply\n\nDifferent content after rewrite.",
            maxWidthPt: 340,
            label: "width-change-replacement"
        )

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
        state.backdropConfig = BackdropConfig(style: .caustics, environment: .obsidian, speed: 1.0, zoom: 1.55, ribbonIntensity: 1.0)
        state.entries = [
            ChatEntry(id: "u1", kind: "user", text: "Hello", toolName: nil, isError: false),
            ChatEntry(id: "a1", kind: "assistant", text: "World", toolName: nil, isError: false)
        ]

        // 1. Pass 0A caches within 20Hz window (50ms) and refreshes on time, theme, config, working, resize, or target change.
        func stepAndEncode(dt: Double, w: Float = 1000, h: Float = 700, forceContours: Bool = false) {
            state.elapsedTime += dt
            let sc = renderer.prepareScene(state: state, windowW: w, windowH: h, scale: 2.0)
            XCTAssertNotNil(renderer.encodeOffscreen(scene: sc, state: state, forceContoursRefresh: forceContours))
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

        // Working state toggle immediately refreshes Pass 0A
        state.livePhase = "working"
        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 4, "Working state toggle must immediately refresh Pass 0A")
        state.livePhase = "idle"
        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 5)

        // Backdrop config with speed=0 renders once and stays cached indefinitely across time
        state.backdropConfig = BackdropConfig(style: .void, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        stepAndEncode(dt: 0.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 6, "Backdrop config change must immediately refresh Pass 0A")
        stepAndEncode(dt: 10.0)
        XCTAssertEqual(renderer.contoursPassRenderCount, 6, "Zero-speed backdrop must stay cached across time advances")

        // Same-bucket resize (2000px -> 2002px keeps 500px quarter-res target, but aspect ratio changed -> MUST refresh!)
        stepAndEncode(dt: 0.0, w: 1001, h: 700)
        XCTAssertEqual(renderer.contoursPassRenderCount, 7, "Same-bucket drawable resize must invalidate Pass 0A aspect ratio")

        // Sharp `.fold` backdrop hidden -> resized -> restored at new size must re-render freshly allocated sharp target
        state.backdropConfig = BackdropConfig(style: .fold, environment: .obsidian, speed: 0.0, zoom: 1.55, ribbonIntensity: 1.0)
        stepAndEncode(dt: 0.0, w: 1000, h: 700)
        let afterFold = renderer.contoursPassRenderCount
        // Collapse backdrop via transparent OS-plane mode (backdropAlpha == 0)
        state.presentationMode = .osPlane
        state.spaceSummonSpring.snap(to: 0.0)
        stepAndEncode(dt: 0.0, w: 1100, h: 700)
        stepAndEncode(dt: 0.0, w: 1000, h: 700)
        XCTAssertEqual(renderer.contoursPassRenderCount, afterFold, "Hidden OS-plane frames must skip Pass 0A")
        // Reveal backdrop again after idle reclaim -> MUST render newly allocated sharp texture
        renderer.enterIdleMemoryReclaim()
        state.presentationMode = .window
        state.spaceSummonSpring.snap(to: 1.0)
        stepAndEncode(dt: 0.0, w: 1000, h: 700)
        XCTAssertEqual(
            renderer.contoursPassRenderCount,
            afterFold + 1,
            "Restoring a sharp `.fold` backdrop after idle reclaim must render the newly allocated sharp texture"
        )

        // Small nonzero speed (0.0005 > 0) must still advance when dt >= 1/20
        state.backdropConfig = BackdropConfig(style: .caustics, environment: .obsidian, speed: 0.0005, zoom: 1.55, ribbonIntensity: 1.0)
        stepAndEncode(dt: 0.0)
        let afterTinySpeed = renderer.contoursPassRenderCount
        stepAndEncode(dt: 0.1)
        XCTAssertEqual(renderer.contoursPassRenderCount, afterTinySpeed + 1, "Any speed > 0 must refresh past 50ms")

        // forceContoursRefresh=true always renders immediately
        let beforeForce = renderer.contoursPassRenderCount
        stepAndEncode(dt: 0.0, forceContours: true)
        XCTAssertEqual(renderer.contoursPassRenderCount, beforeForce + 1, "forceContoursRefresh must force Pass 0A render")

        // 2. Post-burst ZeroKit GPU ring buffer growth and automatic calm 16-frame hysteresis shrink
        let calmBaselineRingBytes = renderer.totalRingBufferBytes
        let calmEntries = state.entries
        var burstEntries: [ChatEntry] = []
        for i in 0..<28 {
            burstEntries.append(ChatEntry(
                id: "burst-\(i)",
                kind: i % 2 == 0 ? "user" : "assistant",
                text: "Burst frame entry \(i): verifying triple-buffered ZeroKitCore.Compositor glyph and UI instance ring buffers grow cleanly under high-density transcript frames and shrink back to baseline after sustained calm hysteresis.",
                toolName: nil,
                isError: false
            ))
        }
        state.entries = burstEntries
        for _ in 0..<3 {
            stepAndEncode(dt: 1.0 / 120.0)
        }
        let burstRingBytes = renderer.totalRingBufferBytes
        XCTAssertGreaterThan(burstRingBytes, calmBaselineRingBytes, "High-density burst frame must grow ZeroKit GPU ring buffers")

        // Restore calm 2-entry state: 3 slots * 16 hysteresis frames = 48 frames (+ margin) halves oversized burst buffers
        state.entries = calmEntries
        for _ in 0..<60 {
            stepAndEncode(dt: 1.0 / 120.0)
        }
        let afterCalmShrink = renderer.totalRingBufferBytes
        XCTAssertLessThan(
            afterCalmShrink,
            burstRingBytes,
            "ZeroKit GPU ring buffers must shrink after 16-frame hysteresis when burst ends"
        )

        // Collapse to quiet ambient sky (< 256 glyphs) so ZeroKit halves remaining slots all the way back to minGlyphCap baseline
        state.presentationMode = .osPlane
        state.spaceSummonSpring.snap(to: 0.0)
        for _ in 0..<60 {
            stepAndEncode(dt: 1.0 / 120.0)
        }
        XCTAssertEqual(
            renderer.totalRingBufferBytes,
            calmBaselineRingBytes,
            "ZeroKit GPU ring buffers must shrink all the way back to baseline when utilization drops below 25%"
        )
    }

    func testSidebarLineageMemoizationAndDiffSyntaxHighlighterCacheParity() throws {
        let sessions = Self.makeSyntheticSessions(count: 60, activeId: "root-0")
        let first = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: [])
        let second = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: [])
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 60)

        let collapsed = SidebarView.orderedLineageRows(from: sessions, collapsedRootIds: ["root-0"])
        XCTAssertLessThan(collapsed.count, first.count)

        // Mutually parented cyclic sessions must not over-count themselves as descendants or running children
        let cyclicSessions = [
            SessionItem(id: "A", title: "Root A", projectName: "p", cwd: "/tmp", backend: "claude", status: "working", attention: nil, outcome: nil, glance: nil, lastActivity: 1000, pendingCount: 0, parent: "B"),
            SessionItem(id: "B", title: "Node B", projectName: "p", cwd: "/tmp", backend: "codex", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 999, pendingCount: 0, parent: "A"),
            SessionItem(id: "C", title: "Child C", projectName: "p", cwd: "/tmp", backend: "gemini", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 998, pendingCount: 0, parent: "A")
        ]
        let cyclicRows = SidebarView.orderedLineageRows(from: cyclicSessions, collapsedRootIds: [])
        if let rowA = cyclicRows.first(where: { $0.session.id == "A" }) {
            XCTAssertEqual(rowA.totalChildCount, 2, "Cyclic back-edge B->A must not count A as its own descendant")
            XCTAssertEqual(rowA.runningChildCount, 0, "A must not count itself as a running descendant")
        } else {
            XCTFail("Expected row A in cyclic lineage output")
        }
        if let rowB = cyclicRows.first(where: { $0.session.id == "B" }) {
            XCTAssertEqual(rowB.totalChildCount, 0, "Cyclic child B must report 0 descendants in the emitted forest")
            XCTAssertEqual(rowB.runningChildCount, 0, "Cyclic child B must report 0 running descendants")
        } else {
            XCTFail("Expected row B in cyclic lineage output")
        }

        // Verify syntax highlighter returns consistent spans, handles CRLF/NBSP extensions, and preserves exact UTF-16
        let swiftLine = "public func render(frame: Int) -> Bool { return frame > 0 } // comment"
        let s1 = DiffSyntaxHighlighter.tokenize(line: swiftLine, fileExtension: ".swift")
        let s2 = DiffSyntaxHighlighter.tokenize(line: swiftLine, fileExtension: "swift")
        XCTAssertEqual(s1, s2)
        XCTAssertTrue(s1.contains { $0.kind == .keyword && $0.text == "func" })
        XCTAssertTrue(s1.contains { $0.kind == .comment })

        let actorCRLF = DiffSyntaxHighlighter.tokenize(line: "actor Coordinator {}", fileExtension: "swift\r\n")
        let actorNBSP = DiffSyntaxHighlighter.tokenize(line: "actor Coordinator {}", fileExtension: "swift\u{00A0}")
        XCTAssertTrue(actorCRLF.contains { $0.kind == .keyword && $0.text == "actor" })
        XCTAssertTrue(actorNBSP.contains { $0.kind == .keyword && $0.text == "actor" })

        let tokPre = DiffSyntaxHighlighter.tokenize(line: "let s = \"é\"", fileExtension: "swift")
        let tokDec = DiffSyntaxHighlighter.tokenize(line: "let s = \"e\u{0301}\"", fileExtension: "swift")
        XCTAssertEqual(tokPre.map(\.text).joined().utf16.count, 11)
        XCTAssertEqual(
            tokDec.map(\.text).joined().utf16.count,
            12,
            "DiffSyntaxHighlighter tokenCache must NOT alias decomposed UTF-16 onto precomposed"
        )

        for i in 0..<(DiffSyntaxHighlighter.maxCachedTokenLines + 300) {
            let spans = DiffSyntaxHighlighter.tokenize(line: "let v\(i) = \(i) + \"str_\(i)\"", fileExtension: "swift")
            XCTAssertFalse(spans.isEmpty)
        }

        // Streaming growing JSON array prefixes must stay strictly within the global byte budget
        var growingJSON = "["
        for i in 1...512 {
            growingJSON += (i == 1 ? "\(i)" : ", \(i)")
            let spans = DiffSyntaxHighlighter.tokenize(line: growingJSON + "]", fileExtension: "json")
            XCTAssertFalse(spans.isEmpty)
        }
        XCTAssertLessThanOrEqual(
            DiffSyntaxHighlighter.cachedTokenBytes,
            DiffSyntaxHighlighter.maxCachedTokenBytes,
            "Global syntax token cache must enforce retained-byte budget on growing streaming lines"
        )

        // Verify DiffsView strips exactly one ASCII marker scalar without discarding a following combining mark
        if let device = MTLCreateSystemDefaultDevice() {
            let atlas = CoreTextAtlas(device: device)
            let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4319")!, demoMode: false)
            state.sessionChanges = SessionChangesModel(
                git: true,
                branch: "perf/metal-endurance",
                files: [
                    ChangedFileModel(
                        path: "Sources/Combining.swift",
                        oldPath: nil,
                        status: "M",
                        hunks: [DiffHunkModel(oldStart: 1, oldLines: 0, newStart: 1, newLines: 1, lines: ["+\u{0301}value"])],
                        added: 1,
                        removed: 0,
                        binary: false,
                        tier: "core"
                    )
                ],
                note: nil
            )
            ctx.clearFrameLists()
            _ = DiffsView.render(
                ctx: ctx,
                state: state,
                rectPt: CGRect(x: 0, y: 0, width: 500, height: 300),
                isFullscreenSlot: false,
                expClamped: 0,
                alpha: 1.0
            )
            let diffLines = ctx.selection.lines.filter { $0.surface == "diff" }
            XCTAssertTrue(
                diffLines.contains { $0.text.unicodeScalars.first == "\u{0301}" && $0.text.hasSuffix("value") },
                "DiffsView must preserve combining mark after '+' marker instead of dropping the whole grapheme cluster"
            )
        }
    }
}
