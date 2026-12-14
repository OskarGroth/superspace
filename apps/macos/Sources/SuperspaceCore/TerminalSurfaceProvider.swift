import Foundation

/// Platform-agnostic interface supplying an interactive terminal grid snapshot (backed by macOS `forkpty`
/// or a remote Tailscale host PTY stream on iOS/iPadOS/macOS) to `SuperspaceCore.MetalRenderer`.
public protocol TerminalSurfaceProvider: AnyObject {
    var isRunning: Bool { get }
    var title: String { get }
    func snapshot() -> TerminalSnapshot
    func resize(cols: Int, rows: Int)
    func extractCommandOutput(blockId: UInt64, maxLines: Int) -> String?
    func formatAskAgentDraft(blockId: UInt64) -> String?
    func adjacentPromptScrollOffset(fromCurrentScrollLines: Int, direction: Int) -> Int?
}

public extension TerminalSurfaceProvider {
    func extractCommandOutput(blockId: UInt64, maxLines: Int = 120) -> String? { nil }
    func formatAskAgentDraft(blockId: UInt64) -> String? { nil }
    func adjacentPromptScrollOffset(fromCurrentScrollLines: Int, direction: Int) -> Int? { nil }
}
