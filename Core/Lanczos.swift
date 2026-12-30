import Accelerate
import CoreGraphics
import CoreML
import Foundation
import ImageIO

/// Map destination pixel centers to the native 4× image, never to a rounded tile size.
/// Internal edges omit samples without full filter support. The adjacent tile covers them.
struct LanczosAxis {
  struct Sample {
    let index: Int
    let first: Int
    let weights: [Float]
    let blend: Float
  }
  let samples: [Sample]

  init(input: Int, output: Int, start: Int, length: Int) {
    let step = Double(input) / Double(output)
    let radius = step == 1 ? 0 : 3 * step
    let end = start + length
    let lower = max(0, Int(floor(Double(start) / step)))
    let upper = min(output, Int(ceil(Double(end) / step)))
    var result = [Sample]()
    func sinc(_ x: Double) -> Double {
      if abs(x) < 1e-10 { return 1 }
      return sin(.pi * x) / (.pi * x)
    }
    for index in lower..<upper {
      let center = (Double(index) + 0.5) * step - 0.5
      let left = start == 0 ? 1 : (center - Double(start) + 0.5 - radius) / (128 - radius)
      let right = end == input ? 1 : (Double(end) - 0.5 - center - radius) / (128 - radius)
      let blend = Float(min(left, right, 1))
      guard blend > 0 else { continue }
      if step == 1 {
        result.append(Sample(index: index, first: index - start, weights: [1], blend: blend))
        continue
      }
      let first = max(start, Int(ceil(center - radius)))
      let last = min(end - 1, Int(floor(center + radius)))
      var weights = (first...last).map { p -> Float in
        let x = (Double(p) - center) / step
        return Float(sinc(x) * sinc(x / 3))
      }
      let total = weights.reduce(0, +)
      for i in weights.indices { weights[i] /= total }
      result.append(Sample(index: index, first: first - start, weights: weights, blend: blend))
    }
    samples = result
  }
}

/// One serial CPU consumer per frame. Only the final RGBA bitmap and blend weights
/// span the output. Float planes and convolution scratch space are tile-sized.
final class TileRenderer: @unchecked Sendable {
  let dst: CGContext
  let w: Int, h: Int
  private var accumulated: [Float]
  init(_ dst: CGContext, w: Int, h: Int) {
    self.dst = dst
    self.w = w
    self.h = h
    accumulated = w <= 512 && h <= 512 ? [] : .init(repeating: 0, count: dst.width * dst.height)
  }

  func consume(_ values: MLMultiArray, x: Int, y: Int, check: () throws -> Void) throws {
    let tw = min(w, 512) * 4
    let th = min(h, 512) * 4
    let xs = LanczosAxis(input: w * 4, output: dst.width, start: x * 4, length: tw).samples
    let ys = LanczosAxis(input: h * 4, output: dst.height, start: y * 4, length: th).samples
    guard !xs.isEmpty, !ys.isEmpty else { return }
    let out = dst.data!.assumingMemoryBound(to: UInt8.self)
    // When downsampling, convert only a few source rows at a time.
    let direct = dst.width == w * 4
    let rows = direct ? th : min(16, th)
    var plane = [Float](repeating: 0, count: tw * rows)
    var horizontal = [Float](repeating: 0, count: direct ? 0 : xs.count * th)
    var row = [Float](repeating: 0, count: xs.count)
    try values.withUnsafeBytes { raw in
      let stride = values.strides.map { $0.intValue }
      guard stride[3] == 1 else { throw Failure("Unsupported Core ML pixel stride") }
      for c in 0..<3 {
        try check()
        try plane.withUnsafeMutableBufferPointer { pixels in
          for start in Swift.stride(from: 0, to: th, by: rows) {
            if start % 128 == 0 { try check() }
            let count = min(rows, th - start)
            let offset = 2 * (c * stride[1] + start * stride[2])
            var src = vImage_Buffer(
              data: UnsafeMutableRawPointer(mutating: raw.baseAddress!.advanced(by: offset)),
              height: UInt(count), width: UInt(tw), rowBytes: 2 * stride[2])
            var target = vImage_Buffer(
              data: pixels.baseAddress!, height: UInt(count), width: UInt(tw), rowBytes: tw * 4)
            guard vImageConvert_Planar16FtoPlanarF(&src, &target, vImage_Flags(kvImageNoFlags)) == kvImageNoError
            else { throw Failure("Unable to unpack Core ML tile") }
            var lo: Float = 0, hi: Float = 1
            vDSP_vclip(pixels.baseAddress!, 1, &lo, &hi, pixels.baseAddress!, 1, vDSP_Length(count * tw))
            if direct { continue }
            for j in 0..<count {
              let source = pixels.baseAddress! + j * tw
              let base = (start + j) * xs.count
              if dst.width != w * 2 {
                for (i, sample) in xs.enumerated() {
                  var value: Float = 0
                  let p = source + sample.first
                  for k in sample.weights.indices { value += p[k] * sample.weights[k] }
                  horizontal[base + i] = value
                }
                continue
              }
              var i = 0
              while i < xs.count {
                let sample = xs[i]
                let p = source + sample.first
                // For 2× output, four adjacent centers share the same twelve
                // coefficients. Keep each lane's original summation order.
                if i + 3 < xs.count, sample.weights.count == 12,
                  xs[i+3].weights.count == 12, xs[i+3].first == sample.first + 6 {
                  var sum = SIMD4<Float>.zero
                  for k in 0..<12 {
                    let q = p + k
                    sum += SIMD4(q[0], q[2], q[4], q[6]) * sample.weights[k]
                  }
                  for n in 0..<4 { horizontal[base+i+n] = sum[n] }
                  i += 4
                } else {
                  var value: Float = 0
                  for k in sample.weights.indices { value += p[k] * sample.weights[k] }
                  horizontal[base+i] = value
                  i += 1
                }
              }
            }
          }
        }
        let intermediate = dst.width == w * 4 ? plane : horizontal
        try intermediate.withUnsafeBufferPointer { data in
          try row.withUnsafeMutableBufferPointer { line in
            let n = vDSP_Length(xs.count)
            for sy in ys {
              if sy.index % 128 == 0 { try check() }
              vDSP_vclr(line.baseAddress!, 1, n)
              for k in sy.weights.indices {
                var coefficient = sy.weights[k]
                let source = data.baseAddress! + (sy.first + k) * xs.count
                vDSP_vsma(source, 1, &coefficient, line.baseAddress!, 1, line.baseAddress!, 1, n)
              }
              if accumulated.isEmpty {
                let offset = sy.index * dst.width
                for i in xs.indices {
                  let pos = 4 * (offset + xs[i].index)
                  let value = min(1, max(0, line[i])) * Float(out[pos + 3])
                  out[pos + c] = UInt8(clamping: Int(value.rounded()))
                }
                continue
              }
              for (i, sx) in xs.enumerated() {
                let pos = sy.index * dst.width + sx.index
                let weight = sx.blend * sy.blend
                let previous = accumulated[pos]
                let alpha = Float(out[4 * pos + 3])
                let old = previous == 0 ? 0 : Float(out[4 * pos + c])
                let value = min(1, max(0, line[i])) * alpha
                out[4 * pos + c] = UInt8(
                  clamping: Int(((value * weight + old * previous) / (previous + weight)).rounded())
                )
                if c == 2 { accumulated[pos] = previous + weight }
              }
            }
          }
        }
      }
    }
  }
}

// NCNN produces a complete PNG. Use the normal vImage Lanczos3 kernel here;
// kvImageHighQualityResampling selects a wider kernel.
func resizePNG(_ image: CGImage, width: Int, height: Int) throws -> Data {
  func bitmap(_ w: Int, _ h: Int) throws -> CGContext {
    guard
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
          | CGBitmapInfo.byteOrder32Big.rawValue)
    else { throw Failure("Cannot allocate resize buffer") }
    return ctx
  }
  let src = try bitmap(image.width, image.height)
  let dst = try bitmap(width, height)
  src.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
  var a = vImage_Buffer(
    data: src.data, height: UInt(src.height), width: UInt(src.width), rowBytes: src.bytesPerRow)
  var b = vImage_Buffer(
    data: dst.data, height: UInt(height), width: UInt(width), rowBytes: dst.bytesPerRow)
  defer { withExtendedLifetime(src) {} }
  let data = NSMutableData()
  guard vImageScale_ARGB8888(&a, &b, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
    let result = dst.makeImage(),
    let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
  else { throw Failure("Lanczos resize failed") }
  CGImageDestinationAddImage(dest, result, nil)
  guard CGImageDestinationFinalize(dest) else { throw Failure("PNG encoding failed") }
  return data as Data
}
