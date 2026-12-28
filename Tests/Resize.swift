import CoreGraphics
import Foundation
import ImageIO

@main enum ResizeTest {
  static func main() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let source = dir.appendingPathComponent("input.png")
    let src = CGContext(
      data: nil, width: 1000, height: 550, bitsPerComponent: 8, bytesPerRow: 4000,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    src.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
    src.fill(CGRect(x: 0, y: 0, width: 1000, height: 550))
    let dest = CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, src.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { throw Failure("Fixture") }
    for device in [InferenceDevice.neuralEngine, .gpu] {
      let backend = CoreMLInferenceBackend(
        directory: URL(fileURLWithPath: CommandLine.arguments[1]))
      let config = InferenceConfiguration(
        device: device, modelName: "animevideo",
        target: OutputSize(width: 1501, height: 829, preserveAspect: false))
      _ = try await backend.prepare(configuration: config)
      let second = dir.appendingPathComponent("next.png")
      try FileManager.default.copyItem(at: source, to: second)
      for (i, input) in [source, second].enumerated() {
        let out = dir.appendingPathComponent("out-\(i).png")
        _ = try await backend.upscale(
          input: input, output: out, next: { i == 0 ? second : nil }, progress: { _ in })
        guard let s = CGImageSourceCreateWithURL(out as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(s, 0, nil),
          img.width == 1501, img.height == 829
        else { throw Failure("Invalid output") }
        let ctx = CGContext(
          data: nil, width: 1501, height: 829, bitsPerComponent: 8, bytesPerRow: 6004,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1501, height: 829))
        let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
        for p in 0..<(1501 * 829) {
          guard abs(Int(pixels[4 * p + 3]) - 128) <= 2, pixels[4 * p] > 90 else {
            throw Failure("Color or alpha failure at \(p)")
          }
        }
        try FileManager.default.removeItem(at: out)
      }
      try FileManager.default.removeItem(at: second)
      await backend.shutdown()
      print("PASS", device, "fractional resize, overlap, alpha and next frame")
    }
    if CommandLine.arguments.contains("--4k") {
      let backend = CoreMLInferenceBackend(
        directory: URL(fileURLWithPath: CommandLine.arguments[1]))
      _ = try await backend.prepare(
        configuration: .init(
          device: .neuralEngine, modelName: "anime_6B", target: OutputPreset.uhd.bounds))
      let input = dir.appendingPathComponent("1440.png")
      let output = dir.appendingPathComponent("uhd.png")
      try resizePNG(src.makeImage()!, width: 2560, height: 1440).write(to: input)
      let r = try await backend.upscale(input: input, output: output) { _ in }
      guard let file = CGImageSourceCreateWithURL(output as CFURL, nil),
        let img = CGImageSourceCreateImageAtIndex(file, 0, nil), img.width == 3840,
        img.height == 2160
      else { throw Failure("4K output dimensions") }
      print("PASS 1440p to UHD", r.elapsedSeconds)
      await backend.shutdown()
    }
    #if canImport(UpscaylEngine)
      let native = RealInferenceBackend()
      _ = try await native.prepare(
        configuration: .init(
          device: .gpu, modelName: "upscayl-lite-4x", target: OutputSize(width: 1500, height: 825)))
      let result = try await native.upscale(
        input: source, output: dir.appendingPathComponent("ncnn.png")
      ) { _ in }
      guard result.width == 1500, result.height == 825 else { throw Failure("NCNN size") }
      await native.shutdown()
      print("PASS NCNN Lanczos resize")
    #endif
  }
}
