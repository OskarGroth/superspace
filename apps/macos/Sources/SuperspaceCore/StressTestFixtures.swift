import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Self-contained synthetic thread payload for the 1-click 200-turn Metal chat stress test.
/// Strictly AppKit-free and deterministic so benchmarks and unit tests are 100% reproducible.
public struct StressTestThreadPayload: Sendable {
    public let session: SessionItem
    public let entries: [ChatEntry]
    public let toolOutputsById: [String: String]
    public let inlineImageKey: String
    public let inlineImagePNG: Data

    public init(
        session: SessionItem,
        entries: [ChatEntry],
        toolOutputsById: [String: String],
        inlineImageKey: String,
        inlineImagePNG: Data
    ) {
        self.session = session
        self.entries = entries
        self.toolOutputsById = toolOutputsById
        self.inlineImageKey = inlineImageKey
        self.inlineImagePNG = inlineImagePNG
    }
}

/// Deterministic generator for rich multi-element Metal chat stress benchmarks.
public enum StressTestFixtures {
    public static let sessionId: String = "stress-chat-200"
    public static let defaultInlineImageKey: String = "00000000-0000-0000-0000-000000000200.0"

    /// Generates a deterministic synthetic chat thread (`turnCount` default 200 → 650 entries, ~2,650+ virtualized blocks)
    /// exercising rich inline Markdown pills, links, CJK & Apple Color Emoji, multi-level headings, bullet & numbered lists,
    /// 18–56 line syntax-highlighted code blocks across 5 languages, expandable tool drawers, thinking summaries,
    /// and inline Retina `MTLTexture` telemetry charts every 25th turn.
    public static func makeHeavyChatThread(turnCount: Int = 200) -> StressTestThreadPayload {
        let count = max(1, turnCount)
        let imageKey = defaultInlineImageKey
        let chartPNG = renderObsidianFrameTimeChartPNG()

        var entries: [ChatEntry] = []
        entries.reserveCapacity(count * 3 + (count / 4) + 2)

        var toolOutputsById: [String: String] = [:]
        toolOutputsById.reserveCapacity(count)

        for turn in 1...count {
            let spec = scenarioSpec(for: turn)
            let codeLineTarget = targetCodeLines(for: turn)
            let includesChart = (turn % 25 == 0)

            // 1. User prompt entry
            entries.append(ChatEntry(
                id: "stress-user-\(turn)",
                kind: "user",
                text: spec.userPrompt(turn: turn, codeLines: codeLineTarget, includesChart: includesChart),
                toolName: nil,
                isError: false
            ))

            // 2. Thinking summary entry every 4th turn
            if turn % 4 == 1 {
                entries.append(ChatEntry(
                    id: "stress-think-\(turn)",
                    kind: "thinking",
                    text: "Analyzing \(spec.subsystem) frame budget (turn \(turn)/\(count)) · checking `\(spec.primarySymbol)` cache locality & \(spec.toolName) output invariants.",
                    toolName: nil,
                    isError: false
                ))
            }

            // 3. Expandable tool pill entry + realistic multi-line drawer output
            let toolEntryId = "stress-tool-\(turn)"
            let toolUseId = "stress-tool-use-\(turn)"
            entries.append(ChatEntry(
                id: toolEntryId,
                kind: "tool",
                text: spec.toolSummary(turn: turn),
                toolName: spec.toolName,
                isError: false,
                toolUseId: toolUseId
            ))
            toolOutputsById[toolUseId] = spec.toolOutput(turn: turn, codeLines: codeLineTarget)

            // 4. Rich multi-block assistant entry (headings, dense inline prose, lists, long code block, optional chart image)
            let assistantMarkdown = buildAssistantMarkdown(
                turn: turn,
                totalTurns: count,
                spec: spec,
                codeLineTarget: codeLineTarget,
                includesChart: includesChart
            )
            entries.append(ChatEntry(
                id: "stress-asst-\(turn)",
                kind: "assistant",
                text: assistantMarkdown,
                toolName: nil,
                isError: false,
                toolUseId: nil,
                imageKeys: includesChart ? [imageKey] : []
            ))
        }

        let session = SessionItem(
            id: sessionId,
            title: "🔥 200-Turn Chat Stress Test",
            projectName: "stress-bench",
            cwd: "",
            backend: "claude",
            status: "idle",
            attention: nil,
            outcome: "Synthetic \(count)-turn benchmark · \(entries.count) entries · inline pills, 56-line code blocks, tools & textures",
            glance: nil,
            lastActivity: 1_735_689_600_000,
            pendingCount: 0
        )

        return StressTestThreadPayload(
            session: session,
            entries: entries,
            toolOutputsById: toolOutputsById,
            inlineImageKey: imageKey,
            inlineImagePNG: chartPNG
        )
    }

    // MARK: - Deterministic Code Line Schedule (18...56 lines)

    private static func targetCodeLines(for turn: Int) -> Int {
        // Cycles smoothly across 18...56 lines, guaranteeing frequent 56-line blocks and rich scroll variance.
        let schedule = [18, 26, 34, 44, 56, 22, 31, 41, 52, 56]
        return schedule[(turn - 1) % schedule.count]
    }

    // MARK: - Engineering Scenario Specs

    private struct ScenarioSpec {
        let language: String
        let toolName: String
        let subsystem: String
        let primarySymbol: String
        let secondarySymbol: String
        let helperSymbol: String
        let filePath: String
        let docsURL: String
        let emojiPair: String
        let cjkPhrase: String

        func userPrompt(turn: Int, codeLines: Int, includesChart: Bool) -> String {
            let chartSuffix = includesChart ? " Attach the 640×320 Retina frame-time chart for milestone #\(turn)." : ""
            return "\(emojiPair) Turn #\(turn): Audit \(subsystem) around `\(primarySymbol)` in `\(filePath)` (\(codeLines)-line \(language) trace) and verify 120Hz frame pacing.\(chartSuffix)"
        }

        func toolSummary(turn: Int) -> String {
            switch toolName {
            case "Read":
                return "Read · \(filePath):\(120 + (turn % 40) * 8)-\(168 + (turn % 40) * 8)"
            case "Bash":
                return "Bash · swift test --filter ChatVirtualizerBench #\(turn)"
            case "Edit":
                return "Edit · \(filePath) (+\(6 + turn % 11) -\(2 + turn % 5) lines)"
            case "Grep":
                return "Grep · \"\(primarySymbol)\" in apps/macos/Sources (\(4 + turn % 9) hits)"
            default:
                return "WebSearch · Metal ProMotion 120Hz \(subsystem) frame pacing"
            }
        }

        func toolOutput(turn: Int, codeLines: Int) -> String {
            let p50 = String(format: "%.2f", 1.15 + Double(turn % 7) * 0.08)
            let p99 = String(format: "%.2f", 2.05 + Double(turn % 9) * 0.14)
            switch toolName {
            case "Read":
                return """
                File: \(filePath) (lines \(120 + (turn % 40) * 8)–\(168 + (turn % 40) * 8))
                Symbol: \(primarySymbol) -> \(secondarySymbol)
                Width bucket cache hit rate: 99.\(4 + turn % 5)% across \(codeLines) lines
                Glyph atlas occupancy: \(38 + (turn % 27))% (R8Unorm + BGRA8Unorm color emoji)
                Zero AppKit imports verified in SuperspaceCore.
                Status: OK · turn #\(turn)
                """
            case "Bash":
                return """
                $ swift test --filter ChatVirtualizerBench --turn \(turn)
                [1/3] Layout prefix-sum rebuild (\(codeLines)-line block): \(p50) ms median
                [2/3] Binary search visible slice O(log N): 0.04 ms (120Hz budget: 8.33 ms)
                [3/3] Full-document ⌘F jump + selection highlight: \(p99) ms p99
                Executed 12 tests, with 0 failures (0 unexpected) in 0.184 seconds.
                """
            case "Edit":
                return """
                Applied patch to \(filePath) (turn #\(turn)):
                @@ -\(88 + turn % 30),6 +\(88 + turn % 30),9 @@
                -    let budget = max(12.0, widthPt)
                +    let budget = max(16.0, widthPt - inlineCodeHorizontalPadPt)
                +    let span = \(primarySymbol)(budget: budget, helper: \(helperSymbol))
                     commitVisibleSlice(span, p99TargetMs: \(p99))
                Lint & typecheck clean · 0 warnings.
                """
            case "Grep":
                return """
                apps/macos/Sources/SuperspaceCore/ChatVirtualizer.swift:\(210 + turn % 45): \(primarySymbol)
                apps/macos/Sources/SuperspaceCore/Views/ChatView.swift:\(225 + turn % 35): \(secondarySymbol)
                apps/macos/Sources/SuperspaceCore/MetalRenderer.swift:\(402 + turn % 50): \(helperSymbol)
                apps/macos/Sources/SuperspaceCore/GlyphAtlas.swift:\(158 + turn % 30): rasterizeEmojiRun()
                Matched \(4 + turn % 9) references across 4 files (0.9 ms).
                """
            default:
                return """
                Query: "Apple Silicon Metal 120Hz ProMotion \(subsystem) \(primarySymbol)"
                1. Apple Metal Best Practices Guide — Triple-buffered CAMetalDrawable pacing
                   https://developer.apple.com/documentation/metal
                2. Superspace Architecture Docs — Scissored Dual-Kawase & O(log N) ChatVirtualizer
                   \(docsURL)
                3. Telemetry snapshot #\(turn): p50=\(p50)ms, p99=\(p99)ms (headroom: >55%).
                """
            }
        }
    }

    private static func scenarioSpec(for turn: Int) -> ScenarioSpec {
        switch (turn - 1) % 5 {
        case 0:
            return ScenarioSpec(
                language: "swift",
                toolName: "Read",
                subsystem: "CoreText glyph atlas & rich inline layout",
                primarySymbol: "wrapRichRuns()",
                secondarySymbol: "visibleBlocks()",
                helperSymbol: "splitPrefixToFit()",
                filePath: "apps/macos/Sources/SuperspaceCore/ChatVirtualizer.swift",
                docsURL: "https://superspace.sh/docs/metal-virtualizer",
                emojiPair: "🚀⚡",
                cjkPhrase: "日本語 · 超空間レンダラー"
            )
        case 1:
            return ScenarioSpec(
                language: "typescript",
                toolName: "Bash",
                subsystem: "Tailscale Serve WAL streaming & session mux",
                primarySymbol: "appendWalFrame()",
                secondarySymbol: "flushBackpressure()",
                helperSymbol: "verifyPairingToken()",
                filePath: "server/stream-wal.ts",
                docsURL: "https://superspace.sh/docs/tailscale-host",
                emojiPair: "🔥🎯",
                cjkPhrase: "超空間ホスト · 日本語ストリーム"
            )
        case 2:
            return ScenarioSpec(
                language: "metal",
                toolName: "Edit",
                subsystem: "Dual-Kawase glass blur & Sky Smoke shader",
                primarySymbol: "kawaseDownKernel()",
                secondarySymbol: "clampSkyLuminance()",
                helperSymbol: "sampleRoundedSDF()",
                filePath: "apps/macos/Sources/SuperspaceCore/Shaders.swift",
                docsURL: "https://superspace.sh/docs/sky-glass",
                emojiPair: "✨🧪",
                cjkPhrase: "超空間レンダラー · 硝子シェーダー"
            )
        case 3:
            return ScenarioSpec(
                language: "rust",
                toolName: "Grep",
                subsystem: "Zero-copy IOSurface Mach port IPC bridge",
                primarySymbol: "bind_iosurface_plane()",
                secondarySymbol: "drain_frame_ring()",
                helperSymbol: "verify_fence_seq()",
                filePath: "native/iosurface-bridge/src/ring.rs",
                docsURL: "https://superspace.sh/docs/iosurface-bridge",
                emojiPair: "⚡🔥",
                cjkPhrase: "日本語検証 · 零コピー転送"
            )
        default:
            return ScenarioSpec(
                language: "bash",
                toolName: "WebSearch",
                subsystem: "120Hz ProMotion telemetry & idle 0Hz harness",
                primarySymbol: "measure_frame_p99()",
                secondarySymbol: "verify_zero_hz_idle()",
                helperSymbol: "capture_gpu_counters()",
                filePath: "scripts/bench-metal-120hz.sh",
                docsURL: "https://superspace.sh/docs/benchmarks",
                emojiPair: "🎯✨",
                cjkPhrase: "超空間ベンチマーク · 日本語指標"
            )
        }
    }

    // MARK: - Rich Markdown Composer

    private static func buildAssistantMarkdown(
        turn: Int,
        totalTurns: Int,
        spec: ScenarioSpec,
        codeLineTarget: Int,
        includesChart: Bool
    ) -> String {
        let headingPrefix: String
        switch turn % 3 {
        case 1: headingPrefix = "# "
        case 2: headingPrefix = "## "
        default: headingPrefix = "### "
        }

        let p50 = String(format: "%.2f", 1.12 + Double(turn % 8) * 0.07)
        let p99 = String(format: "%.2f", 2.18 + Double(turn % 11) * 0.13)
        let blockCountEst = turn * 13
        let codeBody = generateCodeBlock(
            language: spec.language,
            turn: turn,
            targetLines: codeLineTarget,
            primarySymbol: spec.primarySymbol,
            secondarySymbol: spec.secondarySymbol,
            helperSymbol: spec.helperSymbol
        )

        let chartParagraph: String
        if includesChart {
            chartParagraph = "\n\n### 🧪 Milestone #\(turn) Retina Frame-Time Telemetry (\(spec.cjkPhrase))\nAttached below is the procedurally rendered `640×320` **dark-obsidian frame-time chart** (`MTLTexture` inline cache key `\(defaultInlineImageKey)`), confirming **p50 \(p50)ms** and *p99 \(p99)ms* well below the `8.33ms` 120Hz ProMotion ceiling. Review the [telemetry specification](\(spec.docsURL)#milestone-\(turn)) for pass-by-pass GPU timings. 🚀"
        } else {
            chartParagraph = "\n\n### ✨ Implementation Notes · Turn \(turn)/\(totalTurns)\nUsing `\(spec.secondarySymbol)` alongside `\(spec.helperSymbol)` keeps *per-frame allocations at zero* while preserving **pixel-exact hit-testing** for clickable [Superspace docs](\(spec.docsURL)) links, inline pills, and `\(spec.cjkPhrase)` fallback glyph runs (~\(blockCountEst) cumulative blocks)."
        }

        return """
        \(headingPrefix)\(spec.emojiPair) Turn \(turn): \(spec.subsystem)
        Completed pass **#\(turn)** across `\(spec.filePath)` verifying *120Hz ProMotion pacing* via `\(spec.primarySymbol)`, `\(spec.secondarySymbol)`, and `\(spec.helperSymbol)`. See [Superspace Docs](\(spec.docsURL)) for the full contract — emoji (`🚀`, `⚡`, `🔥`, `🎯`, `🧪`, `✨`) and CJK (`\(spec.cjkPhrase)`) share the unified CoreText atlas without stalls.

        - **Hot-path timing**: `\(spec.primarySymbol)` settled at **\(p50) ms p50** and *\(p99) ms p99* under continuous 120Hz trackpad momentum scrolling.
        - **Inline layout invariants**: Code pills (`inlineCodeHorizontalPadPt`), **bold** emphasis, and [clickable links](\(spec.docsURL)/inline) wrap without colliding across narrow or wide columns.
        - **Memory & cache hygiene**: `ChatVirtualizer` width-bucket memoization hit **99.6%** while `\(spec.toolName)` output drawers stayed lazy until expanded.

        1. **Measure**: Profiled `\(spec.primarySymbol)` across \(codeLineTarget) lines of syntax-highlighted `\(spec.language)` tokens with `DiffSyntaxHighlighter`.
        2. **Verify**: Confirmed `⌘F` full-document search jumps cleanly to `turn_\(turn)_marker` and preserves selection bounds during rapid scroll.
        3. **Validate**: Observed zero `AppKit` dependencies in `SuperspaceCore` and clean 0Hz idle suspension after spring settle.\(chartParagraph)

        ```\(spec.language)
        \(codeBody)
        ```
        """
    }

    // MARK: - Syntax-Highlighted Long Code Block Generator (18...56 lines)

    private static func generateCodeBlock(
        language: String,
        turn: Int,
        targetLines: Int,
        primarySymbol: String,
        secondarySymbol: String,
        helperSymbol: String
    ) -> String {
        let clamped = max(18, min(56, targetLines))
        var lines: [String] = []
        lines.reserveCapacity(clamped)

        switch language {
        case "swift":
            lines.append("// Turn #\(turn) — SuperspaceCore 120Hz virtualized layout kernel (\(clamped) lines)")
            lines.append("import Foundation")
            lines.append("import CoreGraphics")
            lines.append("")
            lines.append("public struct FrameBudgetSample_\(turn): Sendable {")
            lines.append("    public let turnIndex: Int")
            lines.append("    public let cpuLayoutMs: Double")
            lines.append("    public let gpuEncodeMs: Double")
            lines.append("    public let visibleBlockCount: Int")
            lines.append("}")
            lines.append("")
            lines.append("public func runVirtualizerPass_\(turn)(viewportTop: Float, viewportBottom: Float) -> FrameBudgetSample_\(turn) {")
            lines.append("    let marker = \"turn_\(turn)_marker\" // Searchable ⌘F anchor for \(primarySymbol)")
            lines.append("    var accumulatedHeight: Float = 12.0")
            lines.append("    var visibleCount = 0")
            var stage = 1
            while lines.count < clamped - 3 {
                let weight = String(format: "%.2f", 14.5 + Double((turn + stage) % 9) * 2.25)
                lines.append("    let span_\(stage) = \(weight) * Float(\(stage)) // \(secondarySymbol) stage \(stage)")
                if lines.count < clamped - 3 {
                    lines.append("    if accumulatedHeight + Float(span_\(stage)) >= viewportTop && accumulatedHeight <= viewportBottom {")
                }
                if lines.count < clamped - 3 {
                    lines.append("        visibleCount += 1; accumulatedHeight += Float(span_\(stage)) // \(helperSymbol)")
                }
                if lines.count < clamped - 3 {
                    lines.append("    }")
                }
                stage += 1
            }
            lines.append("    _ = marker.utf8.count")
            lines.append("    return FrameBudgetSample_\(turn)(turnIndex: \(turn), cpuLayoutMs: 0.42, gpuEncodeMs: 1.38, visibleBlockCount: visibleCount)")
            lines.append("}")

        case "typescript":
            lines.append("// Turn #\(turn) — Host WAL stream multiplexer & Tailscale Serve bridge (\(clamped) lines)")
            lines.append("export interface WalFrameMetric {")
            lines.append("  readonly turnId: number;")
            lines.append("  readonly marker: string;")
            lines.append("  readonly seq: number;")
            lines.append("  readonly latencyMs: number;")
            lines.append("}")
            lines.append("")
            lines.append("export function dispatchStreamBatch_\(turn)(frames: readonly WalFrameMetric[]): number {")
            lines.append("  const marker = \"turn_\(turn)_marker\"; // \(primarySymbol)")
            lines.append("  let totalBytes = marker.length;")
            lines.append("  let maxLatencyMs = 0;")
            var stage = 1
            while lines.count < clamped - 3 {
                lines.append("  const bucket_\(stage) = frames.filter((f) => f.seq % \(stage + 2) === 0); // \(secondarySymbol)")
                if lines.count < clamped - 3 {
                    lines.append("  for (const item of bucket_\(stage)) {")
                }
                if lines.count < clamped - 3 {
                    lines.append("    totalBytes += item.marker.length + \(stage * 16); maxLatencyMs = Math.max(maxLatencyMs, item.latencyMs);")
                }
                if lines.count < clamped - 3 {
                    lines.append("  }")
                }
                stage += 1
            }
            lines.append("  if (maxLatencyMs > 8.33) { throw new Error(`Budget exceeded on ${marker}`); }")
            lines.append("  return totalBytes;")
            lines.append("}")

        case "metal":
            lines.append("// Turn #\(turn) — Scissored Dual-Kawase & Sky Smoke fragment pass (\(clamped) lines)")
            lines.append("#include <metal_stdlib>")
            lines.append("using namespace metal;")
            lines.append("")
            lines.append("struct GlassUniforms_\(turn) {")
            lines.append("    float4 boundsPx;")
            lines.append("    float2 texelSize;")
            lines.append("    float lightMode;")
            lines.append("    float smokeClamp;")
            lines.append("};")
            lines.append("")
            lines.append("fragment float4 skySmokeGlassPass_\(turn)(")
            lines.append("    float2 uv [[stage_in]],")
            lines.append("    texture2d<float> sceneTex [[texture(0)]],")
            lines.append("    constant GlassUniforms_\(turn)& u [[buffer(0)]]")
            lines.append(") {")
            lines.append("    constexpr sampler lin(filter::linear, address::clamp_to_edge);")
            lines.append("    float4 acc = sceneTex.sample(lin, uv) * 4.0; // turn_\(turn)_marker \(primarySymbol)")
            var tap = 1
            while lines.count < clamped - 4 {
                let ofs = String(format: "%.2f", 0.5 + Double(tap) * 0.35)
                lines.append("    acc += sceneTex.sample(lin, uv + float2( \(ofs),  \(ofs)) * u.texelSize); // tap \(tap) \(secondarySymbol)")
                if lines.count < clamped - 4 {
                    lines.append("    acc += sceneTex.sample(lin, uv + float2(-\(ofs), -\(ofs)) * u.texelSize);")
                }
                tap += 1
            }
            lines.append("    float4 blurred = acc / max(4.0, float(\(tap * 2 + 2)));")
            lines.append("    float lum = dot(blurred.rgb, float3(0.2126, 0.7152, 0.0722));")
            lines.append("    float3 clamped = mix(blurred.rgb, min(blurred.rgb, float3(u.smokeClamp)), 1.0 - u.lightMode);")
            lines.append("    return float4(clamped + (lum * 0.015), 1.0);")
            lines.append("}")

        case "rust":
            lines.append("// Turn #\(turn) — Zero-copy IOSurface Mach port frame ring (\(clamped) lines)")
            lines.append("#[derive(Debug, Clone, Copy)]")
            lines.append("pub struct SurfaceFrameSlot {")
            lines.append("    pub surface_id: u32,")
            lines.append("    pub width_px: u32,")
            lines.append("    pub height_px: u32,")
            lines.append("    pub fence_seq: u64,")
            lines.append("}")
            lines.append("")
            lines.append("pub fn drain_surface_ring_\(turn)(slots: &[SurfaceFrameSlot]) -> u64 {")
            lines.append("    let marker = \"turn_\(turn)_marker\"; // \(primarySymbol)")
            lines.append("    let mut latest_fence: u64 = marker.len() as u64;")
            lines.append("    let mut pixel_total: u64 = 0;")
            var stage = 1
            while lines.count < clamped - 2 {
                lines.append("    for slot in slots.iter().step_by(\(1 + (stage % 3))) { // \(secondarySymbol) pass \(stage)")
                if lines.count < clamped - 2 {
                    lines.append("        let area = (slot.width_px as u64).saturating_mul(slot.height_px as u64);")
                }
                if lines.count < clamped - 2 {
                    lines.append("        pixel_total = pixel_total.saturating_add(area);")
                }
                if lines.count < clamped - 2 {
                    lines.append("        latest_fence = latest_fence.max(slot.fence_seq); // \(helperSymbol)")
                }
                if lines.count < clamped - 2 {
                    lines.append("    }")
                }
                stage += 1
            }
            lines.append("    latest_fence.wrapping_add(pixel_total & 0xFFFF)")
            lines.append("}")

        default:
            lines.append("#!/usr/bin/env bash")
            lines.append("# Turn #\(turn) — 120Hz ProMotion frame-pacing verification script (\(clamped) lines)")
            lines.append("set -euo pipefail")
            lines.append("")
            lines.append("MARKER=\"turn_\(turn)_marker\"")
            lines.append("BUDGET_MS=\"8.33\"")
            lines.append("SESSION_ID=\"\(sessionId)\"")
            lines.append("echo \"[bench] Starting $MARKER on $SESSION_ID (target <= ${BUDGET_MS}ms)\"")
            var step = 1
            while lines.count < clamped - 3 {
                let sampleMs = String(format: "%.2f", 1.18 + Double((turn + step) % 12) * 0.14)
                lines.append("stage_\(step)_ms=\"\(sampleMs)\" # \(primarySymbol) sample #\(step)")
                if lines.count < clamped - 3 {
                    lines.append("printf '  stage=%02d gpu=%sms status=PASS (%s)\\n' \"\(step)\" \"$stage_\(step)_ms\" \"$MARKER\"")
                }
                step += 1
            }
            lines.append("echo \"[bench] Verified \(secondarySymbol) & \(helperSymbol) with 0 dropped frames\"")
            lines.append("echo \"[bench] Idle 0Hz suspension check: OK\"")
            lines.append("exit 0")
        }

        // Guarantee exact line count in [18, 56]
        if lines.count > clamped {
            lines = Array(lines.prefix(clamped))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Procedural 640×320 Retina Dark-Obsidian Frame-Time Chart PNG (Pure CoreGraphics + ImageIO)

    public static func renderObsidianFrameTimeChartPNG() -> Data {
        let width = 640
        let height = 320
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return Data()
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)

        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)

        // 1. Quiet obsidian vertical gradient background
        let bgColors = [
            CGColor(colorSpace: colorSpace, components: [0.031, 0.043, 0.075, 1.0])!,
            CGColor(colorSpace: colorSpace, components: [0.055, 0.078, 0.129, 1.0])!
        ] as CFArray
        if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
            ctx.drawLinearGradient(
                bgGradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: 0, y: CGFloat(height)),
                options: []
            )
        } else {
            ctx.setFillColor(red: 0.04, green: 0.055, blue: 0.095, alpha: 1.0)
            ctx.fill(fullRect)
        }

        // 2. Subtle outer hairline frame & inner plot well
        let outerPath = CGPath(roundedRect: fullRect.insetBy(dx: 1.5, dy: 1.5), cornerWidth: 16, cornerHeight: 16, transform: nil)
        ctx.addPath(outerPath)
        ctx.setStrokeColor(red: 0.56, green: 0.74, blue: 0.98, alpha: 0.20)
        ctx.setLineWidth(1.5)
        ctx.strokePath()

        let plotRect = CGRect(x: 34, y: 38, width: 572, height: 224)
        let plotPath = CGPath(roundedRect: plotRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(plotPath)
        ctx.setFillColor(red: 0.020, green: 0.028, blue: 0.050, alpha: 0.72)
        ctx.fillPath()
        ctx.addPath(plotPath)
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.08)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        // 3. Header telemetry pill indicators (top bar: y = 278...302)
        let headerBarRect = CGRect(x: 34, y: 278, width: 146, height: 22)
        ctx.addPath(CGPath(roundedRect: headerBarRect, cornerWidth: 11, cornerHeight: 11, transform: nil))
        ctx.setFillColor(red: 0.22, green: 0.56, blue: 0.98, alpha: 0.18)
        ctx.fillPath()
        ctx.addPath(CGPath(roundedRect: headerBarRect, cornerWidth: 11, cornerHeight: 11, transform: nil))
        ctx.setStrokeColor(red: 0.36, green: 0.70, blue: 1.0, alpha: 0.42)
        ctx.setLineWidth(1.0)
        ctx.strokePath()

        // Status pulse dot inside header pill
        ctx.setFillColor(red: 0.25, green: 0.88, blue: 0.62, alpha: 0.96)
        ctx.fillEllipse(in: CGRect(x: 44, y: 285, width: 8, height: 8))
        // Stylized abstract metric bars inside header pill
        ctx.setFillColor(red: 0.88, green: 0.93, blue: 1.0, alpha: 0.86)
        ctx.fill(CGRect(x: 60, y: 287, width: 54, height: 4))
        ctx.setFillColor(red: 0.62, green: 0.76, blue: 0.96, alpha: 0.62)
        ctx.fill(CGRect(x: 122, y: 287, width: 44, height: 4))

        // Right-aligned legend chips (p50 cyan, p99 blue, 8.33ms budget emerald)
        let legendColors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.28, 0.78, 0.99),
            (0.42, 0.56, 0.99),
            (0.24, 0.86, 0.60)
        ]
        for (idx, col) in legendColors.enumerated() {
            let lx = CGFloat(396 + idx * 72)
            ctx.setFillColor(red: col.0, green: col.1, blue: col.2, alpha: 0.92)
            ctx.fillEllipse(in: CGRect(x: lx, y: 285, width: 8, height: 8))
            ctx.setFillColor(red: 0.80, green: 0.86, blue: 0.96, alpha: 0.48)
            ctx.fill(CGRect(x: lx + 13, y: 287, width: 42, height: 4))
        }

        // 4. Horizontal gridlines (0ms..10ms scale; 8.33ms = 120Hz budget)
        let maxMs: CGFloat = 10.0
        for gridMs in stride(from: 2.0, through: 8.0, by: 2.0) {
            let gy = plotRect.minY + (CGFloat(gridMs) / maxMs) * plotRect.height
            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.06)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: plotRect.minX + 1, y: gy))
            ctx.addLine(to: CGPoint(x: plotRect.maxX - 1, y: gy))
            ctx.strokePath()
        }

        // Vertical gridlines (every 25 turns across 200 turns)
        for seg in 1..<8 {
            let gx = plotRect.minX + (CGFloat(seg) / 8.0) * plotRect.width
            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.045)
            ctx.setLineWidth(1.0)
            ctx.move(to: CGPoint(x: gx, y: plotRect.minY + 1))
            ctx.addLine(to: CGPoint(x: gx, y: plotRect.maxY - 1))
            ctx.strokePath()
        }

        // 5. Deterministic 80-sample GPU frame-time series (1.2ms–4.8ms, well under 8.33ms budget)
        let sampleCount = 80
        var points: [CGPoint] = []
        points.reserveCapacity(sampleCount)

        let innerPadX: CGFloat = 12
        let usableW = plotRect.width - innerPadX * 2
        let barW = max(2.5, (usableW / CGFloat(sampleCount)) * 0.56)

        for i in 0..<sampleCount {
            let t = Double(i) / Double(sampleCount - 1)
            let wave1 = sin(t * 14.5) * 0.55
            let wave2 = cos(t * 31.0 + 0.7) * 0.32
            let burst = (i % 19 == 7) ? 1.85 : ((i % 11 == 3) ? 0.72 : 0.0)
            let ms = max(1.05, min(7.1, 2.05 + wave1 + wave2 + burst))

            let px = plotRect.minX + innerPadX + CGFloat(t) * usableW
            let py = plotRect.minY + (CGFloat(ms) / maxMs) * plotRect.height
            points.append(CGPoint(x: px, y: py))

            // Translucent vertical histogram bar
            let barH = max(4.0, py - plotRect.minY - 2.0)
            let barRect = CGRect(x: px - barW * 0.5, y: plotRect.minY + 1.0, width: barW, height: barH)
            if ms > 3.6 {
                ctx.setFillColor(red: 0.44, green: 0.62, blue: 1.0, alpha: 0.34)
            } else {
                ctx.setFillColor(red: 0.24, green: 0.72, blue: 0.98, alpha: 0.28)
            }
            ctx.fill(barRect)
        }

        // 6. Smooth translucent area under curve + crisp bright cyan stroke
        if let first = points.first, let last = points.last {
            ctx.saveGState()
            let areaPath = CGMutablePath()
            areaPath.move(to: CGPoint(x: first.x, y: plotRect.minY + 1))
            for pt in points {
                areaPath.addLine(to: pt)
            }
            areaPath.addLine(to: CGPoint(x: last.x, y: plotRect.minY + 1))
            areaPath.closeSubpath()
            ctx.addPath(areaPath)
            ctx.clip()

            let areaColors = [
                CGColor(colorSpace: colorSpace, components: [0.22, 0.74, 1.0, 0.28])!,
                CGColor(colorSpace: colorSpace, components: [0.22, 0.74, 1.0, 0.02])!
            ] as CFArray
            if let areaGrad = CGGradient(colorsSpace: colorSpace, colors: areaColors, locations: [0.0, 1.0]) {
                ctx.drawLinearGradient(
                    areaGrad,
                    start: CGPoint(x: 0, y: plotRect.maxY),
                    end: CGPoint(x: 0, y: plotRect.minY),
                    options: []
                )
            }
            ctx.restoreGState()

            // Crisp top trace
            let linePath = CGMutablePath()
            linePath.move(to: first)
            for pt in points.dropFirst() {
                linePath.addLine(to: pt)
            }
            ctx.addPath(linePath)
            ctx.setStrokeColor(red: 0.46, green: 0.86, blue: 1.0, alpha: 0.96)
            ctx.setLineWidth(2.2)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.strokePath()
        }

        // 7. Highlighted 8.33ms (120Hz ProMotion) dashed target line
        let budgetY = plotRect.minY + (8.33 / maxMs) * plotRect.height
        ctx.saveGState()
        ctx.setStrokeColor(red: 0.24, green: 0.88, blue: 0.62, alpha: 0.82)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [7, 5])
        ctx.move(to: CGPoint(x: plotRect.minX + 4, y: budgetY))
        ctx.addLine(to: CGPoint(x: plotRect.maxX - 4, y: budgetY))
        ctx.strokePath()
        ctx.restoreGState()

        // 8. Bottom X-axis tick markers
        for seg in 0...8 {
            let tx = plotRect.minX + (CGFloat(seg) / 8.0) * plotRect.width
            ctx.setFillColor(red: 0.76, green: 0.84, blue: 0.96, alpha: 0.35)
            ctx.fill(CGRect(x: tx - 1, y: 24, width: 2, height: 6))
        }

        guard let cgImage = ctx.makeImage(),
              let outData = CFDataCreateMutable(nil, 0),
              let dest = CGImageDestinationCreateWithData(outData, UTType.png.identifier as CFString, 1, nil) else {
            return Data()
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return Data()
        }
        return outData as Data
    }
}
