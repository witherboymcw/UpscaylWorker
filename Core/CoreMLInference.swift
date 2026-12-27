import CoreGraphics
import CoreML
import Foundation
import ImageIO

func makeBackend(for options: Options) -> InferenceBackend {
  if options.device == .neuralEngine || options.usesCoreMLGPU { return CoreMLInferenceBackend() }
  return RealInferenceBackend()
}

actor CoreMLInferenceBackend: InferenceBackend {
  nonisolated let isMock = false
  static let names = ["general", "animevideo", "anime_6B", "x4plus"]
  private let directory: URL?
  private var model: MLModel?
  private var inputKey = "", outputKey = ""
  private var scale = 2
  private final class Flag: @unchecked Sendable {
    let lock = NSLock()
    var value = false
  }
  private let flag = Flag()
  init(directory: URL? = nil) { self.directory = directory }
  nonisolated func cancel() { flag.lock.withLock { flag.value = true } }
  private func check() throws {
    if Task.isCancelled || flag.lock.withLock({ flag.value }) { throw CancellationError() }
  }
  func shutdown() async { model = nil }

  func prepare(configuration c: InferenceConfiguration) async throws -> InferenceEngineInfo {
    guard #available(macOS 15, iOS 18, *) else {
      throw Failure("These Core ML models require macOS 15 or iOS 18.")
    }
    flag.lock.withLock { flag.value = false }
    let name = "RealESRGAN_\(c.modelName)_522_fp16"
    guard Self.names.contains(c.modelName),
      let url = directory?.appendingPathComponent(name + ".mlmodelc")
        ?? Bundle.main.url(forResource: name, withExtension: "mlmodelc")
    else { throw Failure("Missing compiled model: \(name)") }
    let config = MLModelConfiguration()
    let gpu = c.device == .gpu
    config.computeUnits = gpu ? .cpuAndGPU : .cpuAndNeuralEngine
    let plan = try await MLComputePlan.load(contentsOf: url, configuration: config)
    guard case .program(let program) = plan.modelStructure else {
      throw Failure("Expected ML program")
    }
    let ops = program.functions.values.flatMap { $0.block.operations }.filter {
      $0.operatorName != "const"
    }
    let preferred = ops.filter {
      let device = plan.deviceUsage(for: $0)?.preferred
      if case .gpu = device { return gpu }
      if case .neuralEngine = device { return !gpu }
      return false
    }.count
    let coverage = (gpu ? "GPU" : "ANE") + " preferred for \(preferred)/\(ops.count) operations"
    NSLog("%@", "\(name) · \(coverage)")
    guard preferred > 0, gpu || preferred == ops.count else { throw Failure("Core ML · \(coverage)") }
    let loaded = try await MLModel.load(contentsOf: url, configuration: config)
    func key(_ features: [String: MLFeatureDescription], _ size: Int) throws -> String {
      guard features.count == 1, let feature = features.first,
        let tensor = feature.value.multiArrayConstraint,
        tensor.shape.map({ $0.intValue }) == [1, 3, size, size], tensor.dataType == .float16
      else { throw Failure("Unexpected Core ML tensor: \(features)") }
      return feature.key
    }
    inputKey = try key(loaded.modelDescription.inputDescriptionsByName, 522)
    outputKey = try key(loaded.modelDescription.outputDescriptionsByName, 2088)
    scale = c.scale
    model = loaded
    return InferenceEngineInfo(
      deviceName: coverage, backend: "Core ML", modelName: c.modelName,
      supportsGPU: gpu, supportsCPU: false)
  }

  private func starts(_ size: Int) -> [Int] {
    var positions = [0]
    while let last = positions.last, last + 512 < size {
      positions.append(min(last + 480, size - 512))
    }
    return positions
  }

  private func reflected(_ i: Int, _ n: Int) -> Int {
    guard n > 1 else { return 0 }
    let x = i % (2 * n - 2)
    return min(x, 2 * n - 2 - x)
  }

  func upscale(input: URL, output: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    -> InferenceResult
  {
    let start = Date()
    try check()
    guard let model, let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { throw Failure("Missing model or unreadable input") }
    let w = image.width
    let h = image.height
    let ow = w * scale
    let oh = h * scale
    guard ow > 0, oh > 0, ow <= 80_000_000 / oh else {
      throw Failure("Image exceeds Core ML frame limit")
    }
    func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
      guard
        let ctx = CGContext(
          data: nil, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: 4 * width, space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue)
      else { throw Failure("Cannot allocate image") }
      ctx.interpolationQuality = .high
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return ctx
    }
    let src = try bitmap(w, h)
    let dst = try bitmap(ow, oh)
    defer { withExtendedLifetime(src) {} }
    let rgba = src.data!.assumingMemoryBound(to: UInt8.self)
    let out = dst.data!.assumingMemoryBound(to: UInt8.self)
    let xs = starts(w)
    let ys = starts(h)
    var sum = [SIMD4<Float>](repeating: .zero, count: ow * oh)
    let tensor = try MLMultiArray(shape: [1, 3, 522, 522], dataType: .float16)
    let provider = try MLDictionaryFeatureProvider(dictionary: [inputKey: tensor])
    var done = 0
    for y in ys {
      for x in xs {
        try check()
        try autoreleasepool {
          let tw = min(w, 512)
          let th = min(h, 512)
          let p = tensor.dataPointer.assumingMemoryBound(to: Float16.self)
          for j in 0..<522 {
            let row = y + reflected(reflected(j, th + 10), th)
            for i in 0..<522 {
              let a = 4 * (row * w + x + reflected(reflected(i, tw + 10), tw))
              let alpha = Float(max(1, rgba[a + 3]))
              for c in 0..<3 {
                p[c * 522 * 522 + j * 522 + i] = Float16(Float(rgba[a + c]) / alpha)
              }
            }
          }
          let result = try model.prediction(from: provider)
          guard let values = result.featureValue(for: outputKey)?.multiArrayValue else {
            throw Failure("Missing Core ML prediction")
          }
          let step = 4 / scale
          func ramp(_ offset: Int, _ length: Int, _ origin: Int, _ size: Int) -> Float {
            let left = origin == 0 ? 1 : Float(offset) / Float(32 * scale)
            let right =
              origin + length == size ? 1 : Float(length * scale - 1 - offset) / Float(32 * scale)
            return min(1, left, right)
          }
          try values.withUnsafeBytes { bytes in
            let v = bytes.bindMemory(to: Float16.self)
            let strides = values.strides.map { $0.intValue }
            let plane = strides[1]
            let line = strides[2]
            let pixel = strides[3]
            for j in 0..<th * scale {
              if j % 128 == 0 { try check() }
              let wy = ramp(j, th, y, h)
              for i in 0..<tw * scale {
                let weight = wy * ramp(i, tw, x, w)
                let base = (j * line + i * pixel) * step
                var color = SIMD4<Float>.zero
                for c in 0..<3 {
                  let k = base + c * plane
                  var value = Float(v[k])
                  if step == 2 {
                    value =
                      (value + Float(v[k + pixel]) + Float(v[k + line]) + Float(v[k + line + pixel]))
                      * 0.25
                  }
                  color[c] = min(1, max(0, value))
                }
                color[3] = 1
                sum[(y * scale + j) * ow + x * scale + i] += color * weight
              }
            }
          }
        }
        done += 1
        progress(Double(done) / Double(xs.count * ys.count))
      }
    }
    for i in sum.indices {
      let color = sum[i]
      let factor = Float(out[4 * i + 3]) / color[3]
      for c in 0..<3 { out[4 * i + c] = UInt8(clamping: Int((color[c] * factor).rounded())) }
    }
    try check()
    let data = NSMutableData()
    guard let img = dst.makeImage(),
      let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
    else { throw Failure("Cannot encode PNG") }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest),
      (data as Data).starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
      (data as Data).suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130])
    else { throw Failure("Invalid PNG") }
    try check()
    try (data as Data).write(to: output, options: .withoutOverwriting)
    return InferenceResult(width: ow, height: oh, elapsedSeconds: Date().timeIntervalSince(start))
  }
}
