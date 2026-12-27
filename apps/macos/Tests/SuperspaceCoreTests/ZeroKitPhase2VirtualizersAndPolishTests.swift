import XCTest
import Metal
import simd
@testable import SuperspaceCore

final class ZeroKitPhase2VirtualizersAndPolishTests: XCTestCase {

    // MARK: - 1. ChatVirtualizer Zero-Drift Prose Anchor Priority

    func testChatVirtualizerPrefersProseAnchorOverActivityGroupAtFoldWithZeroDrift() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let virt = ChatVirtualizer()

        var entries: [ChatEntry] = []
        for turn in 0..<18 {
            entries.append(ChatEntry(id: "u-\(turn)", kind: "user", text: "Turn \(turn): investigate Metal virtualizer layout stability.", toolName: nil, isError: false))
            entries.append(ChatEntry(id: "t-\(turn)-1", kind: "tool", text: "Read ChatVirtualizer.swift", toolName: "Read", isError: false))
            entries.append(ChatEntry(id: "t-\(turn)-2", kind: "tool", text: "Run swift test", toolName: "Bash", isError: false))
            entries.append(ChatEntry(
                id: "a-\(turn)",
                kind: "assistant",
                text: "Turn \(turn) findings: the virtualized layout computes prefix sums in O(log N) and keeps reading prose anchored across tool expansions and streaming updates without shifting the viewport.",
                toolName: nil,
                isError: false
            ))
        }

        let toolOutputs: [String: String] = Dictionary(uniqueKeysWithValues: (0..<18).flatMap { turn in
            let verboseOutput = (1...24).map { "line \($0): diagnostic output for turn \(turn) tool run" }.joined(separator: "\n")
            return [("t-\(turn)-1", verboseOutput), ("t-\(turn)-2", verboseOutput)]
        })

        let widthPt: CGFloat = 620
        let viewportH: Float = 360
        virt.update(
            entries: entries,
            livePartialText: nil,
            maxWidthPt: widthPt,
            atlas: atlas,
            expandedToolIds: [],
            toolOutputsById: toolOutputs,
            sessionId: "zero-drift-test",
            expandedActivityGroupIds: []
        )

        // Materialize whole thread once so we can position the viewport with an activityGroup right at probeY
        let full = virt.resolveVisibleBlocks(viewportHeight: viewportH, scrollYFromBottom: 0, overscan: 10_000)
        let targetGroupId = "group-t-8-1"
        guard let groupBlk = full.blocks.first(where: { $0.entryId == targetGroupId }),
              let proseBlk = full.blocks.first(where: { $0.entryId == "a-8" && $0.kind.isPreferredScrollAnchor }) else {
            XCTFail("Expected group-t-8-1 and assistant prose a-8 blocks")
            return
        }

        // Position viewport so viewportTopContentY sits inside group-t-8-1 (crossing probeY = top + 12pt)
        let desiredTopY = groupBlk.yOffset + 2.0
        let scrollY = max(40.0, full.totalContentHeight + ChatVirtualizer.topPaddingPt - viewportH - desiredTopY)

        let before = virt.resolveVisibleBlocks(viewportHeight: viewportH, scrollYFromBottom: scrollY, overscan: 120)
        let activeScroll = before.anchoredScrollY ?? scrollY

        // Anchor MUST prefer the visible prose block `a-8`, NOT the collapsible activity group `group-t-8-1`!
        XCTAssertEqual(virt.currentAnchorEntryId, "a-8", "Anchor must prefer visible stable prose over activityGroup at the fold")

        let beforeTopY = (before.totalContentHeight - activeScroll + ChatVirtualizer.topPaddingPt) - viewportH
        guard let proseBefore = before.blocks.first(where: { $0.id == proseBlk.id }) else {
            XCTFail("Prose block must be visible before expansion")
            return
        }
        let proseScreenYBefore = proseBefore.yOffset - beforeTopY

        // 1. Expand the activityGroup AND its nested tool outputs right above/at the fold
        virt.update(
            entries: entries,
            livePartialText: nil,
            maxWidthPt: widthPt,
            atlas: atlas,
            expandedToolIds: ["t-8-1", "t-8-2"],
            toolOutputsById: toolOutputs,
            sessionId: "zero-drift-test",
            expandedActivityGroupIds: [targetGroupId]
        )
        let afterExpand = virt.resolveVisibleBlocks(viewportHeight: viewportH, scrollYFromBottom: activeScroll, overscan: 120)
        let scrollAfterExpand = afterExpand.anchoredScrollY ?? activeScroll
        let topAfterExpand = (afterExpand.totalContentHeight - scrollAfterExpand + ChatVirtualizer.topPaddingPt) - viewportH
        guard let proseAfterExpand = afterExpand.blocks.first(where: { $0.id == proseBlk.id }) else {
            XCTFail("Prose block must remain visible after expanding tool group at fold")
            return
        }
        let proseScreenYAfterExpand = proseAfterExpand.yOffset - topAfterExpand
        XCTAssertGreaterThan(afterExpand.totalContentHeight, before.totalContentHeight + 60.0, "Expanded tool group should add height")
        XCTAssertEqual(
            proseScreenYAfterExpand,
            proseScreenYBefore,
            accuracy: 0.25,
            "Expanding activityGroup at the top fold must keep reading prose at 0.0 pt drift"
        )

        // 2. Append new streaming assistant turn at the bottom while scrolled up -> 0.0 pt drift!
        var appendedEntries = entries
        appendedEntries.append(ChatEntry(id: "u-18", kind: "user", text: "Follow-up turn at bottom", toolName: nil, isError: false))
        appendedEntries.append(ChatEntry(
            id: "a-18",
            kind: "assistant",
            text: "A freshly streamed response arriving at the bottom while the reader inspects turn 8 far above.",
            toolName: nil,
            isError: false
        ))
        virt.update(
            entries: appendedEntries,
            livePartialText: nil,
            maxWidthPt: widthPt,
            atlas: atlas,
            expandedToolIds: ["t-8-1", "t-8-2"],
            toolOutputsById: toolOutputs,
            sessionId: "zero-drift-test",
            expandedActivityGroupIds: [targetGroupId]
        )
        let afterAppend = virt.resolveVisibleBlocks(viewportHeight: viewportH, scrollYFromBottom: scrollAfterExpand, overscan: 120)
        let scrollAfterAppend = afterAppend.anchoredScrollY ?? scrollAfterExpand
        XCTAssertGreaterThan(scrollAfterAppend, scrollAfterExpand + 20.0, "Bottom-anchored scrollY must increase to compensate appended bottom entries")
        let topAfterAppend = (afterAppend.totalContentHeight - scrollAfterAppend + ChatVirtualizer.topPaddingPt) - viewportH
        guard let proseAfterAppend = afterAppend.blocks.first(where: { $0.id == proseBlk.id }) else {
            XCTFail("Prose block must remain visible after bottom append")
            return
        }
        XCTAssertEqual(
            proseAfterAppend.yOffset - topAfterAppend,
            proseScreenYBefore,
            accuracy: 0.25,
            "Appending new messages at bottom while scrolled up must keep reading prose at 0.0 pt drift"
        )

        // 3. Collapse the activityGroup back -> still 0.0 pt drift!
        virt.update(
            entries: appendedEntries,
            livePartialText: nil,
            maxWidthPt: widthPt,
            atlas: atlas,
            expandedToolIds: [],
            toolOutputsById: toolOutputs,
            sessionId: "zero-drift-test",
            expandedActivityGroupIds: []
        )
        let afterCollapse = virt.resolveVisibleBlocks(viewportHeight: viewportH, scrollYFromBottom: scrollAfterAppend, overscan: 120)
        let scrollAfterCollapse = afterCollapse.anchoredScrollY ?? scrollAfterAppend
        let topAfterCollapse = (afterCollapse.totalContentHeight - scrollAfterCollapse + ChatVirtualizer.topPaddingPt) - viewportH
        guard let proseAfterCollapse = afterCollapse.blocks.first(where: { $0.id == proseBlk.id }) else {
            XCTFail("Prose block must remain visible after collapsing activity group")
            return
        }
        XCTAssertEqual(
            proseAfterCollapse.yOffset - topAfterCollapse,
            proseScreenYBefore,
            accuracy: 0.25,
            "Collapsing activityGroup at fold must keep reading prose at 0.0 pt drift"
        )

        // 4. Concurrent user scroll DURING a streaming append must NOT be swallowed (P1 #3 fix)!
        let userDeltaUp: Float = 55.0
        var secondAppend = appendedEntries
        secondAppend.append(ChatEntry(
            id: "a-19",
            kind: "assistant",
            text: "Another streamed turn arriving on the exact same frame the user scrolls up 55pt.",
            toolName: nil,
            isError: false
        ))
        virt.update(
            entries: secondAppend,
            livePartialText: nil,
            maxWidthPt: widthPt,
            atlas: atlas,
            expandedToolIds: [],
            toolOutputsById: toolOutputs,
            sessionId: "zero-drift-test",
            expandedActivityGroupIds: []
        )
        let afterConcurrentScroll = virt.resolveVisibleBlocks(
            viewportHeight: viewportH,
            scrollYFromBottom: scrollAfterCollapse + userDeltaUp,
            overscan: 120
        )
        let scrollAfterConcurrent = afterConcurrentScroll.anchoredScrollY ?? (scrollAfterCollapse + userDeltaUp)
        let topAfterConcurrent = (afterConcurrentScroll.totalContentHeight - scrollAfterConcurrent + ChatVirtualizer.topPaddingPt) - viewportH
        if let proseConcurrent = afterConcurrentScroll.blocks.first(where: { $0.id == proseBlk.id }) {
            // Because user scrolled UP by 55pt, prose moves DOWN in screen-space by +55pt!
            XCTAssertEqual(
                proseConcurrent.yOffset - topAfterConcurrent,
                proseScreenYBefore + userDeltaUp,
                accuracy: 0.5,
                "Concurrent user scroll during streaming update must be preserved, not swallowed"
            )
        }
    }

    // MARK: - 2. LargeDocumentVirtualizer (16-Byte Block, mmap, O(N/256) Reflow, SIMD16 Search, dragMaxOffset)

    func testLargeDocumentVirtualizerBlockStrideIsExactly16Bytes() {
        XCTAssertEqual(MemoryLayout<LargeDocumentVirtualizer.Block>.stride, 16)
    }

    func testLargeDocumentVirtualizerMmapIndexingChunkReflowMVCPAndDragFreeze() throws {
        // Build a synthetic ~1.1 MB Markdown document with headings, paragraphs, bullets, quotes,
        // dividers, and a large fenced code block spanning parallel worker boundaries.
        var md = String()
        md.reserveCapacity(1_200_000)
        for sec in 0..<1200 {
            md += "# Section \(sec): Direct-to-Metal Compositor Notes\n\n"
            md += "This paragraph describes the \(sec)-th subsystem pass including 256-block prefix sum chunking, zero-copy memory mapping, and optical typography alignment for Dark Obsidian and Light Opal surfaces.\n\n"
            md += "- Bullet item \(sec) with needle token ZeroKitMarker_\(sec)\n"
            md += "> Blockquote note for section \(sec) validating quote indexing.\n\n"
            md += "---\n\n"
            if sec == 600 {
                // Deliberately huge code fence spanning across parallel chunk boundaries!
                md += "```customlang\n"
                for ln in 0..<1200 {
                    md += "let boundaryLine_\(ln) = \"giant fence line \(ln) spanning worker slices\"\n"
                }
                md += "```\n\n"
            } else {
                md += "```swift\nfunc pass_\(sec)(_ x: Float) -> Float {\n    return x * 2.0 + \(sec)\n}\n```\n\n"
            }
        }

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("superspace-large-doc-\(UUID().uuidString).md")
        try Data(md.utf8).write(to: tmpURL)
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let virt = LargeDocumentVirtualizer()
        try virt.loadFile(at: tmpURL)

        XCTAssertGreaterThan(virt.rawUTF8.count, 512 * 1024, "Test document should exercise multi-core parallel indexing")
        XCTAssertGreaterThan(virt.blocks.count, 1000)
        XCTAssertEqual(virt.chunks.count, (virt.blocks.count + LargeDocumentVirtualizer.chunkSize - 1) / LargeDocumentVirtualizer.chunkSize)

        // Verify the giant custom-language code fence at section 120 survived parallel boundary adjustment intact!
        let customCodeBlocks = virt.blocks.enumerated().filter { $0.element.kind == .codeBlock && virt.languageName(for: $0.element) == "customlang" }
        XCTAssertEqual(customCodeBlocks.count, 1, "Giant code fence spanning parallel slices must remain a single intact codeBlock")
        if let giant = customCodeBlocks.first {
            XCTAssertEqual(giant.element.lineCount, 1200)
            XCTAssertTrue(virt.decodedText(at: giant.offset).contains("boundaryLine_1199"))
        }

        // Initial layout + O(N/256) live resize reflow with MVCP anchor preservation
        virt.ensureLayout(widthPt: 720, fontScale: 1.0)
        let totalAt720 = virt.totalContentHeight
        XCTAssertGreaterThan(totalAt720, 20_000)

        let midBlock = virt.blocks.count / 2
        let midYBefore = Double(virt.blockTopY(at: midBlock)) + 4.0
        let t0 = CFAbsoluteTimeGetCurrent()
        let reflowedY = virt.ensureLayout(widthPt: 420, fontScale: 1.0, preserveAnchorScrollY: midYBefore)
        let reflowMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        let reflowBudgetMs: Double = ProcessInfo.processInfo.environment["CI"] != nil ? 200.0 : 50.0
        XCTAssertLessThan(reflowMs, reflowBudgetMs, "O(N/256) chunk reflow must stay under \(reflowBudgetMs) ms (observed \(reflowMs) ms)")
        XCTAssertGreaterThan(virt.totalContentHeight, totalAt720, "Narrowing column should increase total height")
        let anchoredScroll = try XCTUnwrap(reflowedY)
        let locatedAfterReflow = virt.locateBlock(atY: Float(anchoredScroll))
        XCTAssertEqual(locatedAfterReflow, midBlock, "MVCP resize reflow must keep the reader on the exact same block")

        // MVCP backward height patch compensation when NOT thumb-dragging
        let viewportH: Float = 600
        let anchorIdx = midBlock
        let scrollBeforePatch = Double(virt.blockTopY(at: anchorIdx))
        let aboveIdx = max(0, anchorIdx - 2)
        let oldAboveH = virt.blockHeight(at: aboveIdx)
        let newAboveH = oldAboveH + 45.0
        let compensated = virt.patchMeasuredHeight(
            blockIndex: aboveIdx,
            measuredHeight: newAboveH,
            currentScrollY: scrollBeforePatch,
            topVisibleBlockIndex: anchorIdx
        )
        XCTAssertEqual(compensated - scrollBeforePatch, 45.0, accuracy: 0.5, "Patching a block above anchor must shift scrollY by exact delta")

        // `dragMaxOffset` scrollbar freeze: during thumb drag, maxOffset stays frozen and scrollY is NOT mutated by patches
        virt.beginThumbDrag(viewportHeight: viewportH)
        let frozenMax = virt.effectiveMaxScrollOffset(viewportHeight: viewportH)
        let scrollDuringDrag = Double(virt.updateThumbDragScrollY(fraction: 0.5, viewportHeight: viewportH))
        let afterDragPatch = virt.patchMeasuredHeight(
            blockIndex: aboveIdx,
            measuredHeight: newAboveH + 120.0,
            currentScrollY: scrollDuringDrag,
            topVisibleBlockIndex: anchorIdx
        )
        XCTAssertEqual(afterDragPatch, scrollDuringDrag, accuracy: 0.001, "Height patches during thumb drag must not jitter scrollY")
        XCTAssertEqual(virt.effectiveMaxScrollOffset(viewportHeight: viewportH), frozenMax, accuracy: 0.001, "effectiveMaxScrollOffset must stay frozen during thumb drag")
        virt.endThumbDrag()
        XCTAssertGreaterThan(virt.effectiveMaxScrollOffset(viewportHeight: viewportH), frozenMax + 100.0, "Ending thumb drag should expose updated maxOffset")

        // ARM64 NEON SIMD16 parallel case-insensitive UTF-8 search + cancellation
        let hit1 = virt.search(query: "zerokitmarker_1199")
        XCTAssertFalse(hit1.cancelled)
        XCTAssertFalse(hit1.truncated)
        XCTAssertEqual(hit1.matchingBlockIndices.count, 1)
        XCTAssertTrue(virt.decodedText(at: hit1.matchingBlockIndices[0]).contains("ZeroKitMarker_1199"))

        let hitAll = virt.search(query: "zerokitmarker_", maxMatches: 50)
        XCTAssertFalse(hitAll.cancelled)
        XCTAssertTrue(hitAll.truncated)
        XCTAssertEqual(hitAll.matchingBlockIndices.count, 50)
        XCTAssertEqual(hitAll.matchingBlockIndices, hitAll.matchingBlockIndices.sorted(), "Search results must stay in strict ascending block order")

        let cancelBox = LargeDocumentVirtualizer.SearchCancelBox()
        let staleGen = cancelBox.bump()
        _ = cancelBox.bump() // immediately supersede staleGen
        let cancelledRes = virt.search(query: "section", cancelBox: cancelBox, generation: staleGen)
        XCTAssertTrue(cancelledRes.cancelled)
        XCTAssertTrue(cancelledRes.matchingBlockIndices.isEmpty)
    }

    func testNativeSurfaceViewRendersLargeMarkdownArtifactViaVirtualizer() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
        state.populateOfflineFallbackIfEmpty()

        // Generate a >36 KiB Markdown artifact to trigger the LargeDocumentVirtualizer path
        var bigMd = "# Architecture Audit\n\n"
        for i in 0..<180 {
            bigMd += "## Section \(i)\n\nDetailed findings paragraph \(i) covering Metal command buffer isolation, virtualized rendering, and quiet obsidian surfaces.\n\n- Check item \(i)\n\n```swift\nlet v\(i) = \(i) * 2\n```\n\n"
        }
        XCTAssertGreaterThanOrEqual(bigMd.utf8.count, LargeDocumentVirtualizer.activationThresholdBytes)

        let artifact = SpaceArtifact(
            id: "art-large-doc",
            kind: "document",
            title: "Large Architecture Audit",
            content: bigMd,
            sessionId: "sess-large",
            updatedAt: 1_700_000_000,
            surfacePayload: nil,
            revision: 1,
            reviewState: nil
        )
        state.spaceArtifacts = [artifact]
        state.selectedArtifactId = artifact.id
        state.companionSlots = [.surface]

        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        let maxScroll = NativeSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 640, height: 520),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0
        )

        XCTAssertGreaterThan(maxScroll, 5_000, "Large Markdown artifact should report full virtualized scroll height")
        XCTAssertGreaterThan(state.surfaceDocumentVirtualizer.blocks.count, 500)
        XCTAssertTrue(ctx.layerText.contains(where: { !$0.isEmpty }), "Visible blocks should emit text vertices")
        XCTAssertTrue(ctx.axStaticTexts.contains(where: { $0.id.hasPrefix("surface-md-art-large-doc-") }), "Visible virtualized blocks should register AX static texts")

        // Same-length, same-timestamp, same-revision mid-document edit MUST invalidate cache (P1 #2 fix)
        let editedMd = bigMd.replacingOccurrences(of: "Section 90", with: "Section XX")
        XCTAssertEqual(editedMd.utf8.count, bigMd.utf8.count)
        let editedArtifact = SpaceArtifact(
            id: "art-large-doc",
            kind: "document",
            title: "Large Architecture Audit",
            content: editedMd,
            sessionId: "sess-large",
            updatedAt: 1_700_000_000,
            surfacePayload: nil,
            revision: 1,
            reviewState: nil
        )
        state.spaceArtifacts = [editedArtifact]
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        _ = NativeSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 640, height: 520),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0
        )
        let searchEdited = state.surfaceDocumentVirtualizer.search(query: "Section XX")
        XCTAssertEqual(searchEdited.matchingBlockIndices.count, 1, "Same-length mid-doc edit must invalidate virtualizer cache")
    }

    func testLargeDocumentLocateBlockAcrossShrunkChunkAndCRLFCodeSlice() throws {
        // 400 uniform 100-byte paragraphs where chunk 0's closed-form estimate exceeds exact sum (P2 #4 fix)
        var md = ""
        for i in 0..<400 {
            md += String(format: "Paragraph %03d: ", i) + String(repeating: "a", count: 85) + "\n\n"
        }
        md += "```swift\r\nline0\r\nline1\r\nline2\r\n```\r\n"
        let virt = LargeDocumentVirtualizer()
        try virt.loadData(Data(md.utf8))
        virt.ensureLayout(widthPt: 736, fontScale: 1.0)
        // Pick a Y near the end of chunk 0's initial estimate that falls into chunk 1 after chunk 0 reconciles
        let chunk1PreY = virt.chunks[1].yStart
        let probeY = chunk1PreY - 200.0
        let foundIdx = virt.locateBlock(atY: probeY)
        let foundTop = virt.blockTopY(at: foundIdx)
        let foundBottom = foundTop + virt.blockHeight(at: foundIdx) + LargeDocumentVirtualizer.blockGapPt
        XCTAssertLessThanOrEqual(foundTop, probeY + 0.5)
        XCTAssertGreaterThan(foundBottom, probeY - 0.5, "locateBlock must advance past shrunk chunk into true containing block")

        // Verify CRLF line-virtualized code slicing strips \r cleanly (P2 #6 fix)
        let codeIdx = try XCTUnwrap(virt.blocks.lastIndex(where: { $0.kind == .codeBlock }))
        XCTAssertEqual(virt.decodedCodeLines(at: codeIdx, lineRange: 1..<3), ["line1", "line2"])
    }

    // MARK: - 3. ScrollAxisLockTracker & HoverAnimator

    func testScrollAxisLockSuppressesOrthogonalJitterAcrossGestureAndMomentum() {
        var tracker = ScrollAxisLockTracker()

        // Horizontal-dominant diagonal swipe -> locks horizontal and suppresses deltaY across gesture + momentum
        let f1 = tracker.filter(deltaX: 3.0, deltaY: 0.8, hasPreciseDeltas: true, phase: .began, isMomentum: false, horizontalZoneID: "diff")
        XCTAssertEqual(f1.deltaY, 0, accuracy: 0.0001)

        let f2 = tracker.filter(deltaX: 6.0, deltaY: 2.0, hasPreciseDeltas: true, phase: .changed, isMomentum: false, horizontalZoneID: "diff")
        XCTAssertEqual(f2.lock, .horizontal(zoneID: "diff"))
        XCTAssertEqual(f2.deltaX, 6.0, accuracy: 0.0001)
        XCTAssertEqual(f2.deltaY, 0, accuracy: 0.0001)

        // Even if finger drifts vertically later in the same swipe or momentum, vertical stays locked at 0!
        let f3 = tracker.filter(deltaX: 2.0, deltaY: 9.0, hasPreciseDeltas: true, phase: .none, isMomentum: true, horizontalZoneID: "diff")
        XCTAssertEqual(f3.lock, .horizontal(zoneID: "diff"))
        XCTAssertEqual(f3.deltaY, 0, accuracy: 0.0001)

        // New gesture .began resets lock and allows vertical locking
        let v1 = tracker.filter(deltaX: 1.0, deltaY: 5.5, hasPreciseDeltas: true, phase: .began, isMomentum: false)
        XCTAssertEqual(v1.lock, .vertical)
        XCTAssertEqual(v1.deltaX, 0, accuracy: 0.0001)
        XCTAssertEqual(v1.deltaY, 5.5, accuracy: 0.0001)

        // Discrete mouse wheel passes straight through without locking
        let w = tracker.filter(deltaX: 2.0, deltaY: -3.0, hasPreciseDeltas: false, phase: .none, isMomentum: false)
        XCTAssertEqual(w.lock, .undecided)
        XCTAssertEqual(w.deltaX, 2.0, accuracy: 0.0001)
        XCTAssertEqual(w.deltaY, -3.0, accuracy: 0.0001)

        // Ambiguous diagonal swipe (5.1, 5.0) must bias .vertical so vertical-only panes never stall (P2 #8 fix)
        let diag1 = tracker.filter(deltaX: 5.1, deltaY: 5.0, hasPreciseDeltas: true, phase: .began, isMomentum: false)
        XCTAssertEqual(diag1.lock, .vertical)
        XCTAssertEqual(diag1.deltaY, 5.0, accuracy: 0.0001)
    }

    func testHoverAnimatorRampsSmoothlyAndPrunesToZeroHzWhenIdle() {
        let animator = HoverAnimator()
        let rect = CGRect(x: 100, y: 100, width: 200, height: 100)
        animator.update(hoveredID: "card-1", pointerPt: CGPoint(x: 250, y: 125), rectsByID: ["card-1": rect])
        XCTAssertEqual(animator.activeCount, 1)

        for _ in 0..<45 {
            _ = animator.step(dt: 1.0 / 60.0)
        }
        XCTAssertGreaterThan(animator.hoverAmount(for: "card-1"), 0.95)
        let tilt = animator.tiltNorm(for: "card-1")
        XCTAssertEqual(tilt.x, 0.5, accuracy: 0.08)
        XCTAssertEqual(tilt.y, -0.5, accuracy: 0.08)

        // Clear hover -> must settle to 0 and prune completely so idle loop drops to 0 Hz!
        animator.update(hoveredID: nil, pointerPt: nil, rectsByID: ["card-1": rect])
        var stillActive = true
        for _ in 0..<180 {
            stillActive = animator.step(dt: 1.0 / 60.0)
            if !stillActive { break }
        }
        XCTAssertFalse(stillActive, "HoverAnimator must settle cleanly so idle GPU loop drops to 0 Hz")
        XCTAssertEqual(animator.activeCount, 0, "Settled zero-hover entries must be pruned automatically")
        XCTAssertEqual(animator.hoverAmount(for: "card-1"), 0, accuracy: 0.0001)
    }
}
