import Foundation

/// Platform-agnostic interface supplying an interactive terminal grid snapshot (backed by macOS `forkpty`
/// or a remote Tailscale host PTY stream on iOS/iPadOS/macOS) to `SuperspaceCore.MetalRenderer`.
public protocol TerminalSurfaceProvider: AnyObject {
    var isRunning: Bool { get }
    var title: String { get }
    func snapshot() -> TerminalSnapshot
    func resize(cols: Int, rows: Int)
}
