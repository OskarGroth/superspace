import Foundation
import Metal

/// Platform-agnostic interface supplying a live GPU web surface texture (e.g. macOS Chromium IOSurface OSR
/// or an iPadOS/visionOS offscreen compositor) to `SuperspaceCore.MetalRenderer`.
public protocol WebTextureProvider: AnyObject {
    var latestTexture: MTLTexture? { get }
    var isAvailable: Bool { get }
    var isRunning: Bool { get }
    var frameCount: UInt64 { get }
    var statusNote: String { get }
}
