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

  // Deep obsidian volumetric backdrop (cool midnight indigo -> rich void)
  let bgGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.112, green: 0.125, blue: 0.188, alpha: 1.0),
      CGColor(red: 0.058, green: 0.064, blue: 0.098, alpha: 1.0),
      CGColor(red: 0.028, green: 0.031, blue: 0.048, alpha: 1.0),
    ] as CFArray,
    locations: [0.0, 0.52, 1.0]
  )!
  ctx.drawLinearGradient(
    bgGrad,
    start: CGPoint(x: s * 0.5, y: rect.maxY),
    end: CGPoint(x: s * 0.5, y: rect.minY),
    options: []
  )

  let w = rect.width
  let cx = s * 0.5
  // Deep zoomed-in planetary horizon anchored at bottom center
  let originY = rect.minY - w * 0.14
  let origin = CGPoint(x: cx, y: originY)

  // Soft cool atmospheric glow rising from the bottom horizon
  let horizonGlow = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.52, green: 0.60, blue: 0.90, alpha: 0.34),
      CGColor(red: 0.26, green: 0.32, blue: 0.56, alpha: 0.14),
      CGColor(red: 0.06, green: 0.08, blue: 0.16, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 0.5, 1.0]
  )!
  ctx.drawRadialGradient(
    horizonGlow,
    startCenter: CGPoint(x: cx, y: rect.minY + w * 0.18),
    startRadius: 0,
    endCenter: CGPoint(x: cx, y: rect.minY + w * 0.22),
    endRadius: w * 0.78,
    options: [.drawsBeforeStartLocation]
  )

  // Helper to draw a bold sculpted 3D translucent orbital band (thick body + outer specular rim)
  func drawSculptedBand(radius: CGFloat, bandWidth: CGFloat, startAngle: CGFloat, endAngle: CGFloat, alpha: CGFloat, catchGold: Bool) {
    // 1. Soft dark drop shadow beneath band for layered depth
    ctx.saveGState()
    let bodyPath = CGMutablePath()
    bodyPath.addArc(center: origin, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
    ctx.setShadow(offset: CGSize(width: 0, height: -w * 0.01), blur: w * 0.025, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
    ctx.addPath(bodyPath)
    ctx.setLineWidth(bandWidth)
    ctx.setLineCap(.butt)
    ctx.setStrokeColor(CGColor(red: 0.45, green: 0.52, blue: 0.78, alpha: alpha * 0.32))
    ctx.strokePath()
    ctx.restoreGState()

    // 2. Sculpted frosted gradient fill inside band
    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.setLineWidth(bandWidth)
    ctx.setLineCap(.butt)
    ctx.replacePathWithStrokedPath()
    ctx.clip()

    let bandGrad = CGGradient(
      colorsSpace: colorSpace,
      colors: [
        CGColor(red: 0.44, green: 0.50, blue: 0.74, alpha: alpha * 0.34),
        CGColor(red: 0.78, green: 0.84, blue: 1.0, alpha: alpha * 0.82),
        CGColor(red: 0.44, green: 0.50, blue: 0.74, alpha: alpha * 0.34),
      ] as CFArray,
      locations: [0.0, 0.5, 1.0]
    )!
    ctx.drawLinearGradient(
      bandGrad,
      start: CGPoint(x: rect.minX, y: originY + radius),
      end: CGPoint(x: rect.maxX, y: originY + radius),
      options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )

    // Subtle warm golden light bounce on the outer band near the orb gap
    if catchGold {
      let apex = CGPoint(x: cx, y: originY + radius)
      let warmCatch = CGGradient(
        colorsSpace: colorSpace,
        colors: [
          CGColor(red: 1.0, green: 0.78, blue: 0.36, alpha: 0.58),
          CGColor(red: 1.0, green: 0.72, blue: 0.30, alpha: 0.0),
        ] as CFArray,
        locations: [0.0, 1.0]
      )!
      ctx.drawRadialGradient(
        warmCatch,
        startCenter: apex,
        startRadius: 0,
        endCenter: apex,
        endRadius: w * 0.34,
        options: [.drawsBeforeStartLocation]
      )
    }
    ctx.restoreGState()

    // 3. Crisp outer specular highlight rim along the top edge of the band
    ctx.saveGState()
    let outerRim = CGMutablePath()
    outerRim.addArc(center: origin, radius: radius + bandWidth * 0.46, startAngle: startAngle, endAngle: endAngle, clockwise: false)
    ctx.addPath(outerRim)
    ctx.setStrokeColor(CGColor(red: 0.94, green: 0.96, blue: 1.0, alpha: alpha * 0.58))
    ctx.setLineWidth(max(1.0, w * 0.007))
    ctx.setLineCap(.butt)
    ctx.strokePath()

    // Subtle inner rim catch
    let innerRim = CGMutablePath()
    innerRim.addArc(center: origin, radius: radius - bandWidth * 0.46, startAngle: startAngle, endAngle: endAngle, clockwise: false)
    ctx.addPath(innerRim)
    ctx.setStrokeColor(CGColor(red: 0.80, green: 0.86, blue: 1.0, alpha: alpha * 0.22))
    ctx.setLineWidth(max(0.8, w * 0.005))
    ctx.setLineCap(.butt)
    ctx.strokePath()

    // Warm specular highlight on the two end-caps facing the golden orb
    if catchGold {
      let capAngle = startAngle > (.pi * 0.4) ? startAngle : endAngle
      let p1 = CGPoint(x: origin.x + cos(capAngle) * (radius - bandWidth * 0.46), y: origin.y + sin(capAngle) * (radius - bandWidth * 0.46))
      let p2 = CGPoint(x: origin.x + cos(capAngle) * (radius + bandWidth * 0.46), y: origin.y + sin(capAngle) * (radius + bandWidth * 0.46))
      ctx.move(to: p1)
      ctx.addLine(to: p2)
      ctx.setStrokeColor(CGColor(red: 1.0, green: 0.86, blue: 0.56, alpha: 0.52))
      ctx.setLineWidth(max(1.0, w * 0.008))
      ctx.strokePath()
    }
    ctx.restoreGState()
  }

  // Band 0 (subtle outer whisper arc grazing top corners for cosmic depth)
  drawSculptedBand(
    radius: w * 1.085,
    bandWidth: w * 0.036,
    startAngle: 0.14 * .pi,
    endAngle: 0.86 * .pi,
    alpha: 0.22,
    catchGold: false
  )

  // Band 1 (inner): continuous bold sculpted orbital arc sweeping edge-to-edge above the bottom core
  drawSculptedBand(
    radius: w * 0.60,
    bandWidth: w * 0.056,
    startAngle: 0.02 * .pi,
    endAngle: 0.98 * .pi,
    alpha: 0.48,
    catchGold: false
  )

  // Band 2 (outer hero track): bold sculpted orbital band with clean symmetrical negative-space gap for the centered golden orb
  let heroRingRadius = w * 0.855
  let gapHalfAngle: CGFloat = 0.205
  drawSculptedBand(
    radius: heroRingRadius,
    bandWidth: w * 0.062,
    startAngle: 0.02 * .pi,
    endAngle: (.pi * 0.5) - gapHalfAngle,
    alpha: 0.56,
    catchGold: true
  )
  drawSculptedBand(
    radius: heroRingRadius,
    bandWidth: w * 0.062,
    startAngle: (.pi * 0.5) + gapHalfAngle,
    endAngle: 0.98 * .pi,
    alpha: 0.56,
    catchGold: true
  )

  // Sculpted volumetric bottom planetary core filling the lower horizon cleanly
  let coreR = w * 0.435
  let coreRect = CGRect(x: cx - coreR, y: originY - coreR, width: coreR * 2, height: coreR * 2)

  // Soft silver-blue atmospheric crown just above the core
  let coreAura = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.84, green: 0.90, blue: 1.0, alpha: 0.44),
      CGColor(red: 0.42, green: 0.52, blue: 0.84, alpha: 0.14),
      CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 0.52, 1.0]
  )!
  ctx.drawRadialGradient(
    coreAura,
    startCenter: CGPoint(x: cx, y: originY + coreR * 0.94),
    startRadius: 0,
    endCenter: origin,
    endRadius: coreR * 1.32,
    options: [.drawsBeforeStartLocation]
  )

  // Solid volumetric core body (luminous top-lit cool silver-pearl -> midnight slate)
  ctx.saveGState()
  ctx.addEllipse(in: coreRect)
  ctx.clip()
  let coreBody = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.96, green: 0.97, blue: 1.0, alpha: 1.0),
      CGColor(red: 0.72, green: 0.78, blue: 0.93, alpha: 1.0),
      CGColor(red: 0.30, green: 0.36, blue: 0.54, alpha: 1.0),
      CGColor(red: 0.11, green: 0.13, blue: 0.22, alpha: 1.0),
    ] as CFArray,
    locations: [0.0, 0.28, 0.66, 1.0]
  )!
  ctx.drawRadialGradient(
    coreBody,
    startCenter: CGPoint(x: cx, y: originY + coreR * 0.96),
    startRadius: 0,
    endCenter: CGPoint(x: cx, y: originY + coreR * 0.20),
    endRadius: coreR * 1.08,
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
  )

  // Delicate specular top-rim highlight (soft gradient along top arc, zero harsh wireframe stroke)
  let rimArc = CGMutablePath()
  rimArc.addArc(center: origin, radius: coreR - w * 0.004, startAngle: 0.12 * .pi, endAngle: 0.88 * .pi, clockwise: false)
  ctx.addPath(rimArc)
  ctx.setLineWidth(max(1.2, w * 0.012))
  ctx.replacePathWithStrokedPath()
  ctx.clip()
  let rimGrad = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
      CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.92),
      CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 0.5, 1.0]
  )!
  ctx.drawLinearGradient(
    rimGrad,
    start: CGPoint(x: cx - coreR * 0.78, y: originY + coreR),
    end: CGPoint(x: cx + coreR * 0.78, y: originY + coreR),
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
  )
  ctx.restoreGState()

  // Hero centered golden orbital dot resting cleanly inside the outer band's negative-space gap
  let satX = cx
  let satY = originY + heroRingRadius
  let satCenter = CGPoint(x: satX, y: satY)

  // Warm ambient golden-amber glow around the orb
  let amberGlow = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 1.0, green: 0.76, blue: 0.34, alpha: 0.64),
      CGColor(red: 0.98, green: 0.60, blue: 0.16, alpha: 0.22),
      CGColor(red: 0.98, green: 0.56, blue: 0.12, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 0.44, 1.0]
  )!
  ctx.drawRadialGradient(
    amberGlow,
    startCenter: satCenter,
    startRadius: 0,
    endCenter: satCenter,
    endRadius: w * 0.28,
    options: [.drawsBeforeStartLocation]
  )

  // Sculpted 3D golden jewel sphere (bold Dock-readable scale + soft drop shadow)
  let satR = w * 0.104
  let satRect = CGRect(x: satX - satR, y: satY - satR, width: satR * 2, height: satR * 2)

  ctx.saveGState()
  ctx.setShadow(offset: CGSize(width: 0, height: -w * 0.014), blur: w * 0.032, color: CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.52))
  ctx.setFillColor(CGColor(red: 0.95, green: 0.62, blue: 0.16, alpha: 1.0))
  ctx.fillEllipse(in: satRect)
  ctx.restoreGState()

  ctx.saveGState()
  ctx.addEllipse(in: satRect)
  ctx.clip()
  let goldBody = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 1.0, green: 0.98, blue: 0.88, alpha: 1.0),
      CGColor(red: 1.0, green: 0.82, blue: 0.36, alpha: 1.0),
      CGColor(red: 0.96, green: 0.60, blue: 0.14, alpha: 1.0),
      CGColor(red: 0.72, green: 0.38, blue: 0.06, alpha: 1.0),
    ] as CFArray,
    locations: [0.0, 0.32, 0.74, 1.0]
  )!
  ctx.drawRadialGradient(
    goldBody,
    startCenter: CGPoint(x: satX - satR * 0.28, y: satY + satR * 0.34),
    startRadius: 0,
    endCenter: CGPoint(x: satX + satR * 0.10, y: satY - satR * 0.14),
    endRadius: satR * 1.18,
    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
  )

  // Soft bottom reflected cool bounce light on the golden sphere from the silver core below
  let bounce = CGGradient(
    colorsSpace: colorSpace,
    colors: [
      CGColor(red: 0.96, green: 0.92, blue: 0.80, alpha: 0.35),
      CGColor(red: 0.96, green: 0.92, blue: 0.80, alpha: 0.0),
    ] as CFArray,
    locations: [0.0, 1.0]
  )!
  ctx.drawRadialGradient(
    bounce,
    startCenter: CGPoint(x: satX, y: satY - satR * 0.88),
    startRadius: 0,
    endCenter: CGPoint(x: satX, y: satY - satR * 0.75),
    endRadius: satR * 0.62,
    options: [.drawsBeforeStartLocation]
  )
  ctx.restoreGState()

  // Crisp inner bevel rim on the squircle
  ctx.addPath(squircle)
  ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.16))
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

  let cx = s * 0.5
  let baseY = s * 0.10
  let origin = CGPoint(x: cx, y: baseY)

  ctx.saveGState()
  ctx.clip(to: CGRect(x: 0, y: baseY, width: s, height: s - baseY))

  // Bottom planetary horizon dome (wide, low, unmistakably planetary)
  let coreR = s * 0.26
  ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.fillEllipse(in: CGRect(x: cx - coreR, y: baseY - coreR * 0.55, width: coreR * 2, height: coreR * 1.6))

  // Inner continuous orbital arc
  ctx.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.setLineWidth(max(1.2, s * 0.075))
  ctx.setLineCap(.round)
  ctx.addArc(center: origin, radius: s * 0.44, startAngle: 0.14 * .pi, endAngle: 0.86 * .pi, clockwise: false)
  ctx.strokePath()

  // Outer broken orbital arc framing the zenith dot
  let outerR = s * 0.68
  ctx.addArc(center: origin, radius: outerR, startAngle: 0.14 * .pi, endAngle: 0.36 * .pi, clockwise: false)
  ctx.strokePath()
  ctx.addArc(center: origin, radius: outerR, startAngle: 0.64 * .pi, endAngle: 0.86 * .pi, clockwise: false)
  ctx.strokePath()
  ctx.restoreGState()

  // Centered zenith orbital dot
  let dotR = s * 0.115
  let dotY = baseY + outerR
  ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.fillEllipse(in: CGRect(x: cx - dotR, y: dotY - dotR, width: dotR * 2, height: dotR * 2))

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
