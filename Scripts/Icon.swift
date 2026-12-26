// Build-time vector artwork only. No worker image data passes through this script.
import AppKit
import ImageIO

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let g = CGContext(
  data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0,
  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
  CGColor(red: r / 255, green: g / 255, blue: b / 255, alpha: 1)
}
let indigo = color(26, 23, 68), teal = color(19, 134, 168), cyan = color(114, 242, 235),
  white = color(246, 252, 255)
let gradient = CGGradient(
  colorsSpace: space, colors: [teal, indigo] as CFArray, locations: [0, 1])!
g.drawLinearGradient(
  gradient, start: CGPoint(x: 120, y: 1024), end: CGPoint(x: 900, y: 0),
  options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])

g.setLineWidth(76)
g.setLineCap(.round)
g.setLineJoin(.round)
g.setStrokeColor(white)
g.addPath(
  CGPath(
    roundedRect: CGRect(x: 184, y: 184, width: 656, height: 656), cornerWidth: 168,
    cornerHeight: 168, transform: nil))
g.strokePath()

// Upscale diagonal arrow from bottom-left small frame to top-right large frame
g.setStrokeColor(cyan)
g.addLines(between: [CGPoint(x: 340, y: 340), CGPoint(x: 684, y: 684)])
g.strokePath()
g.addLines(between: [CGPoint(x: 496, y: 684), CGPoint(x: 684, y: 684), CGPoint(x: 684, y: 496)])
g.strokePath()

let url = URL(fileURLWithPath: "App/Assets.xcassets/AppIcon.appiconset/Icon.png")
let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, g.makeImage()!, nil)
precondition(CGImageDestinationFinalize(dest))

// macOS uses a transparent margin around the rounded icon.
let artwork = g.makeImage()!
for points in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = points * scale
    let canvas = CGContext(
      data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let factor = CGFloat(pixels) / 1024
    canvas.scaleBy(x: factor, y: factor)
    let bounds = CGRect(x: 100, y: 100, width: 824, height: 824)
    canvas.addPath(CGPath(roundedRect: bounds, cornerWidth: 185, cornerHeight: 185, transform: nil))
    canvas.clip()
    canvas.interpolationQuality = .high
    canvas.draw(artwork, in: bounds)
    let file = url.deletingLastPathComponent().appendingPathComponent("Mac-\(points)@\(scale)x.png")
    let output = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(output, canvas.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(output))
  }
}
