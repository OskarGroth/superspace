// Generates Superspace's macOS Liquid Glass icon (Assets.car + .icns) from Apple Icon Composer's
// desktop/Superspace.icon via Xcode's `actool`, plus monochrome Menu Bar template icons.
// Falls back cleanly to native CoreGraphics (desktop/icon-source.png) on Macs without Xcode.

import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, rmSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ASSETS_DIR = join(__dirname, 'assets');
const ICONSET_DIR = join(ASSETS_DIR, 'Superspace.iconset');
const ICON_BUNDLE = join(__dirname, 'Superspace.icon');
const SOURCE_PNG = join(__dirname, 'icon-source.png');
const ACTOOL_OUT = join(ASSETS_DIR, 'actool-out');
const ICTOOL_PATH = '/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool';
const RAW_DARK_PNG = join(ASSETS_DIR, 'raw-ictool-dark.png');
const RAW_LIGHT_PNG = join(ASSETS_DIR, 'raw-ictool-light.png');
const WEB_PUBLIC_DIR = join(__dirname, '..', 'web', 'public');

mkdirSync(ASSETS_DIR, { recursive: true });
rmSync(ICONSET_DIR, { recursive: true, force: true });
rmSync(ACTOOL_OUT, { recursive: true, force: true });

// 1. Compile genuine macOS Liquid Glass Assets.car + fallback .icns from desktop/Superspace.icon when Xcode actool is available.
let compiledLiquidGlass = false;
if (existsSync(ICON_BUNDLE)) {
  try {
    mkdirSync(ACTOOL_OUT, { recursive: true });
    execFileSync(
      'xcrun',
      [
        'actool',
        ICON_BUNDLE,
        '--compile',
        ACTOOL_OUT,
        '--platform',
        'macosx',
        '--minimum-deployment-target',
        '13.0',
        '--target-device',
        'mac',
        '--app-icon',
        'Superspace',
        '--include-all-app-icons',
        '--output-format',
        'human-readable-text',
        '--output-partial-info-plist',
        join(ACTOOL_OUT, 'partial.plist'),
      ],
      { stdio: 'pipe' },
    );
    const compiledCar = join(ACTOOL_OUT, 'Assets.car');
    const compiledIcns = join(ACTOOL_OUT, 'Superspace.icns');
    if (existsSync(compiledCar) && existsSync(compiledIcns)) {
      copyFileSync(compiledCar, join(ASSETS_DIR, 'Assets.car'));
      copyFileSync(compiledIcns, join(ASSETS_DIR, 'icon.icns'));
      // Export Apple's Liquid Glass rendered 512px PNG for web/landing previews.
      execFileSync('iconutil', ['-c', 'iconset', compiledIcns, '-o', ICONSET_DIR], { stdio: 'pipe' });
      const bestPng = [
        join(ICONSET_DIR, 'icon_512x512.png'),
        join(ICONSET_DIR, 'icon_256x256@2x.png'),
        join(ICONSET_DIR, 'icon_128x128@2x.png'),
      ].find((p) => existsSync(p));
      if (bestPng) {
        copyFileSync(bestPng, join(ASSETS_DIR, 'icon-512.png'));
      }
      rmSync(ICONSET_DIR, { recursive: true, force: true });
      compiledLiquidGlass = true;
    }
  } catch {
    // Fall back to Swift CoreGraphics below if Xcode actool is not installed.
  } finally {
    rmSync(ACTOOL_OUT, { recursive: true, force: true });
  }
}

// Export genuine Apple Liquid Glass Light & Dark 512px renders via Icon Composer's ictool when installed,
// so the desktop app can switch Dock icons live (System / Dark / Light) at exact macOS proportions.
let exportedIcToolRenders = false;
if (existsSync(ICON_BUNDLE) && existsSync(ICTOOL_PATH)) {
  try {
    for (const [rendition, outFile] of [
      ['Dark', RAW_DARK_PNG],
      ['Default', RAW_LIGHT_PNG],
    ]) {
      execFileSync(
        ICTOOL_PATH,
        [
          ICON_BUNDLE,
          '--export-image',
          '--output-file',
          outFile,
          '--platform',
          'macOS',
          '--rendition',
          rendition,
          '--width',
          '512',
          '--height',
          '512',
          '--scale',
          '1',
        ],
        { stdio: 'pipe' },
      );
    }
    exportedIcToolRenders = existsSync(RAW_DARK_PNG) && existsSync(RAW_LIGHT_PNG);
  } catch {
    exportedIcToolRenders = false;
  }
}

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

func renderAppIcon(source: CGImage, size: Int) -> CGImage {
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

  let pad = s * 0.088
  let rect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
  let radius = rect.width * 0.225
  let squircle = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.018),
    blur: s * 0.036,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.44)
  )
  ctx.addPath(squircle)
  ctx.setFillColor(CGColor(red: 0.04, green: 0.05, blue: 0.075, alpha: 1.0))
  ctx.fillPath()
  ctx.restoreGState()

  ctx.saveGState()
  ctx.addPath(squircle)
  ctx.clip()
  let zoom: CGFloat = 1.09
  let dw = rect.width * zoom
  let dh = rect.height * zoom
  ctx.draw(source, in: CGRect(x: rect.midX - dw * 0.5, y: rect.midY - dh * 0.5, width: dw, height: dh))

  ctx.addPath(squircle)
  ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14))
  ctx.setLineWidth(max(1.0, s * 0.006))
  ctx.strokePath()
  ctx.restoreGState()

  return ctx.makeImage()!
}

// Frame a full-bleed ictool Liquid Glass render into Apple's exact macOS Dock canvas proportions
// (82% squircle inside transparent 512px canvas + authentic soft Dock drop shadow) for app.dock.setIcon().
func frameDockIcon(source: CGImage, size: Int) -> CGImage {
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

  let iconW = s * 0.8203
  let x = (s - iconW) * 0.5
  let y = (s - iconW) * 0.456
  let rect = CGRect(x: x, y: y, width: iconW, height: iconW)

  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.015),
    blur: s * 0.028,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
  )
  ctx.draw(source, in: rect)
  ctx.restoreGState()

  return ctx.makeImage()!
}

func resizeImage(_ source: CGImage, size: Int) -> CGImage {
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
  ctx.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
  return ctx.makeImage()!
}

// Crisp monochrome dual-crescent interlocking portal matching the Platinum Portal app icon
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
  let cy = s * 0.5
  let outerR = s * 0.41
  let innerR = s * 0.27
  let offset = s * 0.065

  ctx.saveGState()
  ctx.beginPath()
  ctx.addArc(center: CGPoint(x: cx, y: cy), radius: outerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
  ctx.addArc(center: CGPoint(x: cx + offset, y: cy - offset * 0.45), radius: innerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
  ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1.0))
  ctx.fillPath(using: .evenOdd)
  ctx.restoreGState()

  ctx.saveGState()
  ctx.setBlendMode(.clear)
  ctx.setLineWidth(max(1.1, s * 0.062))
  ctx.setLineCap(.round)
  ctx.addArc(
    center: CGPoint(x: cx - offset * 0.65, y: cy + offset * 0.4),
    radius: outerR * 0.78,
    startAngle: -0.78 * .pi,
    endAngle: -0.20 * .pi,
    clockwise: false
  )
  ctx.strokePath()
  ctx.restoreGState()

  return ctx.makeImage()!
}

let args = CommandLine.arguments
let iconsetDir = args[1]
let assetsDir = args[2]
let sourcePath = args[3]
let renderFallbackAppIcon = args[4] == "1"
let rawDarkPath = args[5]
let rawLightPath = args[6]
let webPublicDir = args[7]

if renderFallbackAppIcon {
  guard let nsImg = NSImage(contentsOfFile: sourcePath),
        let cgSource = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load source icon: \\(sourcePath)\\n", stderr)
    exit(1)
  }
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
    savePNG(renderAppIcon(source: cgSource, size: item.px), to: iconsetDir + "/" + item.name)
  }
  savePNG(renderAppIcon(source: cgSource, size: 512), to: assetsDir + "/icon-512.png")
}

if !rawDarkPath.isEmpty,
   let darkImg = NSImage(contentsOfFile: rawDarkPath),
   let darkCg = darkImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
  savePNG(frameDockIcon(source: darkCg, size: 512), to: assetsDir + "/dock-icon-dark.png")
  if !webPublicDir.isEmpty {
    savePNG(resizeImage(darkCg, size: 128), to: webPublicDir + "/icon-dark.png")
  }
}

if !rawLightPath.isEmpty,
   let lightImg = NSImage(contentsOfFile: rawLightPath),
   let lightCg = lightImg.cgImage(forProposedRect: nil, context: nil, hints: nil) {
  savePNG(frameDockIcon(source: lightCg, size: 512), to: assetsDir + "/dock-icon-light.png")
  if !webPublicDir.isEmpty {
    savePNG(resizeImage(lightCg, size: 128), to: webPublicDir + "/icon-light.png")
  }
}

savePNG(renderTrayTemplate(size: 18), to: assetsDir + "/trayTemplate.png")
savePNG(renderTrayTemplate(size: 36), to: assetsDir + "/trayTemplate@2x.png")
`;

if (!compiledLiquidGlass) {
  if (!existsSync(SOURCE_PNG)) {
    throw new Error(`Missing fallback icon source: ${SOURCE_PNG}`);
  }
  mkdirSync(ICONSET_DIR, { recursive: true });
}

execFileSync(
  'swift',
  [
    '-e',
    swiftSource,
    ICONSET_DIR,
    ASSETS_DIR,
    SOURCE_PNG,
    compiledLiquidGlass ? '0' : '1',
    exportedIcToolRenders ? RAW_DARK_PNG : '',
    exportedIcToolRenders ? RAW_LIGHT_PNG : '',
    exportedIcToolRenders && existsSync(WEB_PUBLIC_DIR) ? WEB_PUBLIC_DIR : '',
  ],
  { stdio: 'inherit' },
);
rmSync(RAW_DARK_PNG, { force: true });
rmSync(RAW_LIGHT_PNG, { force: true });

const icnsPath = join(ASSETS_DIR, 'icon.icns');
if (!compiledLiquidGlass) {
  execFileSync('iconutil', ['-c', 'icns', ICONSET_DIR, '-o', icnsPath], { stdio: 'inherit' });
  rmSync(ICONSET_DIR, { recursive: true, force: true });
}

if (!existsSync(icnsPath)) {
  throw new Error('Failed to generate desktop/assets/icon.icns');
}
console.log(
  compiledLiquidGlass
    ? `Compiled macOS Liquid Glass Assets.car + ${icnsPath} via Xcode actool, plus Menu Bar icons.`
    : `Generated ${icnsPath} and Menu Bar template icons (CoreGraphics fallback).`,
);
