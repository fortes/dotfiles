// Draws AppIcon.icns, which Now Playing badges the album art with. Only rerun
// to change the icon; the .icns is committed:
//   swift make-icon.swift && iconutil --convert icns AppIcon.iconset && rm -r AppIcon.iconset

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Drawn on a 1024-point canvas, with macOS's standard icon inset and corners
func draw(_ context: CGContext) {
  let tile = CGPath(
    roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
    cornerWidth: 185, cornerHeight: 185, transform: nil)
  context.addPath(tile)
  context.clip()
  // Teal to blue, so it isn't mistaken for Music's pink
  let colors = [
    CGColor(red: 0.16, green: 0.80, blue: 0.68, alpha: 1),
    CGColor(red: 0.13, green: 0.32, blue: 0.78, alpha: 1),
  ]
  let gradient = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1])!
  context.drawLinearGradient(
    gradient, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])

  // Two beamed eighth notes
  context.setFillColor(CGColor(gray: 1, alpha: 1))
  for x in [330.0, 610.0] {
    let rise = (x - 330) * 0.15  // The beam slopes up to the right
    context.saveGState()
    context.translateBy(x: x, y: 330 + rise)
    context.rotate(by: 0.45)
    context.fillEllipse(in: CGRect(x: -85, y: -60, width: 170, height: 120))
    context.restoreGState()
    context.fill(CGRect(x: x + 52, y: 340 + rise, width: 34, height: 380))
  }
  let beam = CGMutablePath()
  beam.addLines(between: [
    CGPoint(x: 382, y: 720), CGPoint(x: 696, y: 762),
    CGPoint(x: 696, y: 662), CGPoint(x: 382, y: 620),
  ])
  context.addPath(beam)
  context.fillPath()
}

let iconset = URL(fileURLWithPath: "AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = points * scale
    let context = CGContext(
      data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw(context)
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    let destination = CGImageDestinationCreateWithURL(
      iconset.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
  }
}
