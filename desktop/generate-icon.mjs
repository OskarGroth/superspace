// Generates Superspace's macOS app icon (.icns) and monochrome Menu Bar template icons
// using native macOS CoreGraphics (Swift) + iconutil — zero external image dependencies.

import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ASSETS_DIR = join(__dirname, 'assets');
const ICONSET_DIR = join(ASSETS_DIR, 'Superspace.iconset');

mkdirSync(ASSETS_DIR, { recursive: true });
rmSync(ICONSET_DIR, { recursive: true, force: true });
mkdirSync(ICONSET_DIR, { recursive: true });

const swiftSource = `
import AppKit
import CoreGraphics
import Foundation

func savePNG(_ image: CGImage, to path: String) {
  let rep = NSBitmapImageRep(cgImage: image)
  guard let data = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG: \\(path)\\n", stderr)
    exit(1)
  }
  try! data.write(to: URL(fileURLWithPath: path))
}

func renderAppIcon(size: Int) -> CGImage {
  let s = CGFloat(size)
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)
  ctx.interpolationQuality = .high

  // Apple macOS HIG icon safe inset (~10% padding) + continuous squircle corner radius (~22.5%)
  let pad = s * 0.088
  let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
  let radius = rect.width * 0.225
  let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

  // Soft outer drop shadow
  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.036, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
  ctx.addPath(squircle)
  ctx.setFillColor(CGColor(red: 0.055, green: 0.06, blue: 0.085, alpha: 1.0))
  ctx.fillPath()
  ctx.restoreGState()

  // Clip interior of squircle
  ctx.saveGState()
  ctx.addPath(squircle)
  ctx.clip()

  // Deep obsidian volumetric gradient (top-left cool slate sheen -> deep obsidian void)
  let bgGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.135, green: 0.148, blue: 0.205, alpha: 1.0),
      CGColor(red: 0.068, green: 0.073, blue: 0.102, alpha: 1.0),
      CGColor(red: 0.035, green: 0.037, blue: 0.050, alpha: 1.0),
    ] as CFArray,
    locations: [0.0, 0.48, 1.0]
  )!
  ctx.drawLinearGradient(
    bgGrad,
    start: CGPoint(x: rect.minX, y: rect.maxY),
    end: CGPoint(x: rect.maxX, y: rect.minY),
    options: []
  )

  // Subtle atmospheric radial lift from center-top
  let center = CGPoint(x: s * 0.5, y: s * 0.51)
  let glowGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.42, green: 0.48, blue: 0.72, alpha: 0.24),
      CGColor(red: 0.20, green: 0.24, blue: 0.40, alpha: 0.06),
      CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 0.55, 1.0]
  )!
  ctx.drawRadialGradient(
    glowGrad,
    startCenter: CGPoint(x: s * 0.5, y: s * 0.58),
    startRadius: 0,
    endCenter: center,
    endRadius: rect.width * 0.58,
    options: []
  )

  // Sculpted concentric contour ellipses (echoing Superspace's Contours living surface)
  let rings: [(rx: CGFloat, ry: CGFloat, rot: CGFloat, alpha: CGFloat, width: CGFloat)] = [
    (0.355, 0.255, -0.32, 0.18, 0.011),
    (0.285, 0.205, -0.32, 0.30, 0.013),
    (0.210, 0.150, -0.32, 0.52, 0.016),
    (0.130, 0.095, -0.32, 0.82, 0.019),
  ]
  for ring in rings {
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: ring.rot)
    let rw = rect.width * ring.rx * 2
    let rh = rect.height * ring.ry * 2
    let ellipse = CGRect(x: -rw / 2, y: -rh / 2, width: rw, height: rh)
    ctx.setStrokeColor(CGColor(red: 0.88, green: 0.91, blue: 1.0, alpha: ring.alpha))
    ctx.setLineWidth(max(1.0, rect.width * ring.width))
    ctx.strokeEllipse(in: ellipse)
    ctx.restoreGState()
  }

  // Quiet luminous core dot + warm amber orbital satellite (Superspace attention motif)
  let coreR = rect.width * 0.042
  ctx.setFillColor(CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 0.96))
  ctx.fillEllipse(in: CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2))

  let satX = center.x + rect.width * 0.185
  let satY = center.y + rect.height * 0.125
  let satGlowR = rect.width * 0.085
  let amberGlow = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 1.0, green: 0.68, blue: 0.28, alpha: 0.48),
      CGColor(red: 1.0, green: 0.68, blue: 0.28, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 1.0]
  )!
  ctx.drawRadialGradient(
    amberGlow,
    startCenter: CGPoint(x: satX, y: satY),
    startRadius: 0,
    endCenter: CGPoint(x: satX, y: satY),
    endRadius: satGlowR,
    options: []
  )
  let satR = rect.width * 0.032
  ctx.setFillColor(CGColor(red: 0.98, green: 0.69, blue: 0.30, alpha: 1.0))
  ctx.fillEllipse(in: CGRect(x: satX - satR, y: satY - satR, width: satR * 2, height: satR * 2))

  // Whisper inner rim highlight
  ctx.addPath(squircle)
  ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
  ctx.setLineWidth(max(1.0, s * 0.008))
  ctx.strokePath()
  ctx.restoreGState()

  return ctx.makeImage()!
}

func renderTrayTemplate(size: Int) -> CGImage {
  let s = CGFloat(size)
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)

  let center = CGPoint(x: s * 0.5, y: s * 0.5)
  ctx.saveGState()
  ctx.translateBy(x: center.x, y: center.y)
  ctx.rotate(by: -0.32)
  ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.setLineWidth(s * 0.095)
  ctx.strokeEllipse(in: CGRect(x: -s * 0.40, y: -s * 0.27, width: s * 0.80, height: s * 0.54))
  ctx.restoreGState()

  // Center node
  let coreR = s * 0.14
  ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.fillEllipse(in: CGRect(x: center.x - coreR, y: center.y - coreR, width: coreR * 2, height: coreR * 2))

  return ctx.makeImage()!
}

let args = CommandLine.arguments
let iconsetDir = args[1]
let assetsDir = args[2]

let sizes: [(name: String, px: Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]

for item in sizes {
  savePNG(renderAppIcon(size: item.px), to: iconsetDir + "/" + item.name)
}
savePNG(renderAppIcon(size: 512), to: assetsDir + "/icon-512.png")
savePNG(renderTrayTemplate(size: 18), to: assetsDir + "/trayTemplate.png")
savePNG(renderTrayTemplate(size: 36), to: assetsDir + "/trayTemplate@2x.png")
`;

execFileSync('swift', ['-e', swiftSource, ICONSET_DIR, ASSETS_DIR], { stdio: 'inherit' });
const icnsPath = join(ASSETS_DIR, 'icon.icns');
execFileSync('iconutil', ['-c', 'icns', ICONSET_DIR, '-o', icnsPath], { stdio: 'inherit' });
rmSync(ICONSET_DIR, { recursive: true, force: true });

if (!existsSync(icnsPath)) {
  throw new Error('Failed to generate desktop/assets/icon.icns');
}
console.log(`Generated ${icnsPath} and Menu Bar template icons.`);
