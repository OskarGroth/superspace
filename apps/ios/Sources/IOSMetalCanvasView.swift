import UIKit
import Metal
import QuartzCore

/// Pure `CAMetalLayer`-backed `UIView` driving `SuperspaceCore.MetalRenderer` directly at native Retina scale
/// with zero `SwiftUI` or `MTKView` overhead.
final class IOSMetalCanvasView: UIView {
    override class var layerClass: AnyClass {
        CAMetalLayer.self
    }

    var metalLayer: CAMetalLayer {
        guard let layer = super.layer as? CAMetalLayer else {
            fatalError("IOSMetalCanvasView.layerClass must be CAMetalLayer")
        }
        return layer
    }

    var onGeometryChanged: (() -> Void)?

    init(device: MTLDevice) {
        super.init(frame: .zero)
        isOpaque = true
        backgroundColor = UIColor(red: 0.028, green: 0.030, blue: 0.036, alpha: 1.0)
        isMultipleTouchEnabled = false

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.isOpaque = true
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "drawableSize": NSNull(),
            "isOpaque": NSNull()
        ]
        syncScaleAndDrawableSize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncScaleAndDrawableSize()
        onGeometryChanged?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncScaleAndDrawableSize()
        onGeometryChanged?()
    }

    @discardableResult
    func syncScaleAndDrawableSize() -> (windowW: Float, windowH: Float, scale: Float, pxW: Int, pxH: Int) {
        let scale = max(1.0, window?.screen.scale ?? traitCollection.displayScale)
        if abs(metalLayer.contentsScale - scale) > 0.001 {
            metalLayer.contentsScale = scale
        }
        let w = max(1.0, bounds.width)
        let h = max(1.0, bounds.height)
        let pxW = max(4, Int((w * scale).rounded()))
        let pxH = max(4, Int((h * scale).rounded()))
        let targetDrawable = CGSize(width: pxW, height: pxH)
        if metalLayer.drawableSize != targetDrawable {
            metalLayer.drawableSize = targetDrawable
        }
        return (Float(w), Float(h), Float(scale), pxW, pxH)
    }
}
