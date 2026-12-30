import CoreGraphics
import CoreML
import Foundation
import ImageIO
#if os(iOS)
import os
#endif

func makeBackend(for options: Options) -> InferenceBackend {
  if options.device == .neuralEngine || options.usesCoreMLGPU { return CoreMLInferenceBackend() }
  return RealInferenceBackend()
}

actor CoreMLInferenceBackend: InferenceBackend {
  nonisolated let isMock = false
  static let names = ["general", "animevideo", "anime_6B", "x4plus"]
  private let directory: URL?
  private var predictor: Predictor?
  private var scale = 2
  private var target: OutputSize?
  private var cached: (URL, Task<Tile?, Never>)?
  // Prediction is serialized: the next call consumes or drains the one outstanding task.
  private struct Predictor: @unchecked Sendable {
    let model: MLModel
    let lock = NSLock()
    let tensor: MLMultiArray
    let provider: MLDictionaryFeatureProvider
    let outputKey: String
  }
  private struct Tile: @unchecked Sendable {
    // A prediction owns this read-only array until the CPU consumer finishes.
    let values: MLMultiArray
  }
  private final class Flag: @unchecked Sendable {
    let lock = NSLock()
    var value = false
  }
  private let flag = Flag()
  #if os(iOS)
  private static let pauseUntil = OSAllocatedUnfairLock(initialState: 0.0)
  static func memoryWarning() {
    pauseUntil.withLock { $0 = ProcessInfo.processInfo.systemUptime + 30 }
  }
  #endif
  private nonisolated var mayPrefetch: Bool {
    #if os(iOS)
    guard Self.pauseUntil.withLock({ $0 <= ProcessInfo.processInfo.systemUptime }),
      os_proc_available_memory() >= 384 << 20 else { return false }
    #endif
    return ProcessInfo.processInfo.physicalMemory >= 4_000_000_000
  }
  init(directory: URL? = nil) { self.directory = directory }
  nonisolated func cancel() { flag.lock.withLock { flag.value = true } }
  private nonisolated func check() throws {
    if Task.isCancelled || flag.lock.withLock({ flag.value }) { throw CancellationError() }
  }
  func shutdown() async {
    await discardPrefetch()
    predictor = nil
  }

  private func discardPrefetch() async {
    let prior = cached
    cached = nil
    prior?.1.cancel()
    _ = await prior?.1.value
  }

  func prepare(configuration c: InferenceConfiguration) async throws -> InferenceEngineInfo {
    guard #available(macOS 15, iOS 18, *) else {
      throw Failure("These Core ML models require macOS 15 or iOS 18.")
    }
    await discardPrefetch()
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
    guard preferred > 0, gpu || preferred == ops.count else {
      throw Failure("Core ML · \(coverage)")
    }
    let loaded = try await MLModel.load(contentsOf: url, configuration: config)
    func key(_ features: [String: MLFeatureDescription], _ size: Int) throws -> String {
      guard features.count == 1, let feature = features.first,
        let tensor = feature.value.multiArrayConstraint,
        tensor.shape.map({ $0.intValue }) == [1, 3, size, size], tensor.dataType == .float16
      else { throw Failure("Unexpected Core ML tensor: \(features)") }
      return feature.key
    }
    let inputKey = try key(loaded.modelDescription.inputDescriptionsByName, 522)
    let outputKey = try key(loaded.modelDescription.outputDescriptionsByName, 2088)
    scale = c.scale
    target = c.target
    cached = nil
    let tensor = try MLMultiArray(shape: [1, 3, 522, 522], dataType: .float16)
    let provider = try MLDictionaryFeatureProvider(dictionary: [inputKey: tensor])
    predictor = Predictor(model: loaded, tensor: tensor, provider: provider, outputKey: outputKey)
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

  private nonisolated func reflected(_ i: Int, _ n: Int) -> Int {
    guard n > 1 else { return 0 }
    let x = i % (2 * n - 2)
    return min(x, 2 * n - 2 - x)
  }

  func upscale(input: URL, output: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    -> InferenceResult
  {
    try await upscale(input: input, output: output, next: nil, progress: progress)
  }

  func upscale(
    input: URL, output: URL, next: (@Sendable () -> URL?)?,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult {
    let start = Date()
    try check()
    guard let predictor, let source = CGImageSourceCreateWithURL(input as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { throw Failure("Missing model or unreadable input") }
    let w = image.width
    let h = image.height
    let (ow, oh) = try (target ?? OutputSize(width: w * scale, height: h * scale)).resolve(w, h)
    guard ow > 0, oh > 0, ow <= 80_000_000 / oh else {
      throw Failure("Image exceeds the Core ML size limit")
    }
    let src = try bitmap(image, w, h)
    let renderer = TileRenderer(try bitmap(image, ow, oh), w: w, h: h)
    let xs = starts(w)
    let ys = starts(h)
    let count = xs.count * ys.count
    var done = 0
    var cpu: Task<Void, Error>?
    if cached?.0 != input { await discardPrefetch() }
    do {
      for y in ys {
        for x in xs {
          try check()
          if cpu != nil && !mayPrefetch {
            try await cpu?.value
            cpu = nil
          }
          let tile: Tile
          if done == 0, let previous = cached {
            cached = nil
            let ready = await previous.1.value
            try check()
            tile = try ready ?? predict(predictor, src, x, y)
          } else {
            tile = try predict(predictor, src, x, y)
          }
          // Let the previous CPU pass overlap this prediction, but never queue
          // an entire frame's predictions or write the same overlap concurrently.
          try await cpu?.value
          cpu = Task.detached(priority: .worker) { [self] in
            try renderer.consume(tile.values, x: x, y: y, check: check)
          }
          done += 1
          progress(0.98 * Double(done) / Double(count))
        }
      }
      try check()
      // Only speculate one tile inside this claim. The worker rechecks the
      // frame gate and stop controls before using it. No future output is written.
      if let nextInput = next?(), mayPrefetch {
        let task = Task.detached(priority: .worker) { [self] () -> Tile? in
          try? autoreleasepool {
            try check()
            guard let source = CGImageSourceCreateWithURL(nextInput as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.height > 0, image.width <= 20_000_000 / image.height
            else { return nil }
            let nextSource = try bitmap(image, image.width, image.height)
            try check()
            guard mayPrefetch, next?() == nextInput else { return nil }
            return try predict(predictor, nextSource, 0, 0)
          }
        }
        cached = (nextInput, task)
      }
      try await cpu?.value
      let result = try encode(renderer.dst, output: output, start: start)
      progress(1)
      return result
    } catch {
      cpu?.cancel()
      _ = await cpu?.result
      await discardPrefetch()
      throw error
    }
  }

  private nonisolated func bitmap(_ image: CGImage, _ width: Int, _ height: Int) throws -> CGContext
  {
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

  private nonisolated func predict(_ predictor: Predictor, _ src: CGContext, _ x: Int, _ y: Int)
    throws -> Tile
  {
    // The speculative task and the actor share one reusable tensor.
    predictor.lock.lock()
    defer { predictor.lock.unlock() }
    try check()
    return try autoreleasepool {
      let w = src.width
      let h = src.height
      let rgba = src.data!.assumingMemoryBound(to: UInt8.self)
      let tensor = predictor.tensor
      let provider = predictor.provider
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
      let result = try predictor.model.prediction(from: provider)
      guard let values = result.featureValue(for: predictor.outputKey)?.multiArrayValue else {
        throw Failure("Missing Core ML prediction")
      }
      return Tile(values: values)
    }
  }

  private nonisolated func encode(_ dst: CGContext, output: URL, start: Date) throws
    -> InferenceResult
  {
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
    return InferenceResult(
      width: dst.width, height: dst.height, elapsedSeconds: Date().timeIntervalSince(start))
  }
}
