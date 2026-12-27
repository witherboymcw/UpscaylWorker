import Foundation
import ImageIO
import CoreGraphics

@main enum CoreMLSmoke {
  static func main() async {
    do { try await test() }
    catch { print(error); exit(1) }
  }

  static func test() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let input = root.appendingPathComponent("alpha.png")
    let ctx = CGContext(data: nil, width: 533, height: 37, bitsPerComponent: 8,
      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
    ctx.fill(CGRect(x: 0, y: 0, width: 533, height: 37))
    let dest = CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    guard CGImageDestinationFinalize(dest) else { throw Failure("Fixture failed") }
    let backend = CoreMLInferenceBackend(directory: URL(fileURLWithPath: CommandLine.arguments[1]))
    for device in [InferenceDevice.gpu, .neuralEngine] {
      try await exercise(backend, device, root, input, ctx)
    }
  }

  static func exercise(_ backend: CoreMLInferenceBackend, _ device: InferenceDevice,
                       _ root: URL, _ input: URL, _ ctx: CGContext) async throws {
    for name in CoreMLInferenceBackend.names {
      let config = InferenceConfiguration(scale: 4, device: device, modelName: name)
      let info = try await backend.prepare(configuration: config)
      let output = root.appendingPathComponent(device.rawValue + name + ".png")
      _ = try await backend.upscale(input: input, output: output) { _ in }
      guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
        let result = CGImageSourceCreateImageAtIndex(source, 0, nil),
        result.width == 2132, result.height == 148 else { throw Failure("Bad size") }
      ctx.clear(CGRect(x: 0, y: 0, width: 533, height: 37))
      ctx.draw(result, in: CGRect(x: 0, y: 0, width: 533, height: 37))
      let pixels = ctx.data!.assumingMemoryBound(to: UInt8.self)
      for x in 1..<532 {
        let i = 18 * ctx.bytesPerRow + 4*x
        guard abs(Int(pixels[i+3])-128) <= 2, pixels[i] > 90 else {
          throw Failure("Alpha or color error at x=\(x)")
        }
      }
      backend.cancel()
      do {
        _ = try await backend.upscale(input: input, output: input) { _ in }
        throw Failure("Cancellation ignored")
      } catch is CancellationError {}
      print("PASS", name, info.deviceName)
      await backend.shutdown()
    }
  }
}
