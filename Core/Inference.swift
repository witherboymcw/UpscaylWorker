import Accelerate
import CoreGraphics
import Foundation
import ImageIO
#if canImport(UpscaylEngine)
  import UpscaylEngine
#endif

enum InferenceDevice: String, Sendable, Codable, CaseIterable {
  case automatic
  case gpu
  case cpu
  case neuralEngine

  var displayName: String {
    switch self {
    case .automatic: return "Automatic"
    case .gpu: return "GPU"
    case .neuralEngine: return "Neural Engine"
    case .cpu: return "CPU"
    }
  }
}

struct InferenceConfiguration: Sendable, Equatable {
  static var availableModels: [String] {
    #if canImport(UpscaylEngine)
      UpscaleEngine.availableModels
    #else
      []
    #endif
  }

  let modelName: String
  let target: OutputSize?
  let scale: Int
  let tileSize: Int
  let device: InferenceDevice

  init(scale: Int = 2, tileSize: Int = 0, device: InferenceDevice = .automatic, modelName: String = "digital-art-4x", target: OutputSize? = nil) {
    self.target = target
    self.modelName = modelName
    self.scale = scale == 4 ? 4 : 2
    self.tileSize = tileSize
    self.device = device
  }
}

struct InferenceEngineInfo: Sendable, Equatable {
  let deviceName: String
  let backend: String
  let modelName: String
  let supportsGPU: Bool
  let supportsCPU: Bool
}

struct InferenceResult: Sendable, Equatable {
  let width: Int
  let height: Int
  let elapsedSeconds: Double
}

protocol InferenceBackend: AnyObject, Sendable {
  var isMock: Bool { get }
  func prepare(configuration: InferenceConfiguration) async throws -> InferenceEngineInfo
  func upscale(
    input: URL,
    output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult
  nonisolated func cancel()
  func shutdown() async
}

/// Production adapter for the UpscaylEngine Swift package.
final class RealInferenceBackend: InferenceBackend, @unchecked Sendable {
  let isMock = false
  #if canImport(UpscaylEngine)
    private let engine = UpscaleEngine()
    private var size: OutputSize?
    private var native = false
    private let lock = NSLock()
    private var cancelled = false
  #endif

  func prepare(configuration: InferenceConfiguration) async throws -> InferenceEngineInfo {
    #if canImport(UpscaylEngine)
      let mappedDevice: UpscaleDevice = switch configuration.device {
      case .automatic: .automatic
      case .gpu: .gpu
      case .neuralEngine: throw Failure("Use Core ML for ANE inference")
      case .cpu: .cpu
      }
      lock.withLock { cancelled = false }
      size = configuration.target
      native = configuration.scale == 4 && size == nil
      var tileSize = configuration.tileSize
      #if os(macOS) && arch(arm64)
        // Larger tiles reduce GPU dispatch overhead. Keep explicit and low-memory settings.
        if tileSize == 0, configuration.device != .cpu,
          ProcessInfo.processInfo.physicalMemory >= 16 * 1024 * 1024 * 1024
        {
          tileSize = 256
        }
      #endif
      let cfg = UpscaleConfiguration(
        scale: 4,
        tileSize: tileSize,
        device: mappedDevice, modelName: configuration.modelName)
      let info = try await engine.prepare(configuration: cfg)
      return InferenceEngineInfo(
        deviceName: info.deviceName,
        backend: info.backend,
        modelName: info.modelName,
        supportsGPU: info.supportsGPU,
        supportsCPU: info.supportsCPU)
    #else
      throw Failure(
        "UpscaylEngine is not linked in this build. Add Engine/Package.swift and regenerate the project."
      )
    #endif
  }

  func upscale(
    input: URL,
    output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult {
    #if canImport(UpscaylEngine)
      if native {
        let res = try await engine.upscale(input: input, output: output, progress: progress)
        return InferenceResult(width: res.width, height: res.height, elapsedSeconds: res.elapsedSeconds)
      }
      let start = Date()
      guard let source = CGImageSourceCreateWithURL(input as CFURL,nil),
        let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
        let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int
      else { throw Failure("Missing image dimensions") }
      let (ow,oh) = try (size ?? OutputSize(width:w*2,height:h*2)).resolve(w,h)
      let temp = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".png")
      defer { try? FileManager.default.removeItem(at:temp) }
      _ = try await engine.upscale(input:input,output:temp) { progress($0*0.95) }
      if lock.withLock({cancelled}) { throw CancellationError() }
      guard let src = CGImageSourceCreateWithURL(temp as CFURL,nil),
        let image = CGImageSourceCreateImageAtIndex(src,0,nil),
        image.width == w*4, image.height == h*4 else { throw Failure("Unexpected native output size") }
      let data = try resizePNG(image, width:ow,height:oh)
      if lock.withLock({cancelled}) { throw CancellationError() }
      try data.write(to:output,options:.withoutOverwriting)
      progress(1)
      return InferenceResult(width:ow,height:oh,elapsedSeconds:Date().timeIntervalSince(start))
    #else
      throw Failure(
        "UpscaylEngine is not linked in this build. Add Engine/Package.swift and regenerate the project."
      )
    #endif
  }

  nonisolated func cancel() {
    #if canImport(UpscaylEngine)
      lock.withLock { cancelled = true }
      engine.cancel()
    #endif
  }

  func shutdown() async {
    #if canImport(UpscaylEngine)
      await engine.shutdown()
    #endif
  }
}

/// Disposable-test-only mock inference backend.
/// Never allowed on non-disposable production workloads.
final class MockInferenceBackend: InferenceBackend, @unchecked Sendable {
  let isMock = true
  var processingDuration: TimeInterval
  var simulatedError: Error?
  var failAfterFrames: Int?
  private let lock = NSLock()
  private var cancelled = false
  private var scale = 2
  private var framesRun = 0

  init(
    processingDuration: TimeInterval = 0.05,
    simulatedError: Error? = nil,
    failAfterFrames: Int? = nil
  ) {
    self.processingDuration = processingDuration
    self.simulatedError = simulatedError
    self.failAfterFrames = failAfterFrames
  }

  func prepare(configuration: InferenceConfiguration) async throws -> InferenceEngineInfo {
    lock.withLock {
      cancelled = false
      scale = configuration.scale
    }
    return InferenceEngineInfo(
      deviceName: "Mock Apple GPU (Disposable Test)",
      backend: "MockEngine (Test Only)",
      modelName: configuration.modelName,
      supportsGPU: true,
      supportsCPU: true)
  }

  func upscale(
    input: URL,
    output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult {
    let start = Date()
    let currentScale = lock.withLock { () -> Int in
      cancelled = false
      return scale
    }
    guard !FileManager.default.fileExists(atPath: output.path) else {
      throw Failure("Output already exists: \(output.lastPathComponent)")
    }
    if let err = simulatedError { throw err }
    let count = lock.withLock { () -> Int in
      framesRun += 1
      return framesRun
    }
    if let limit = failAfterFrames, count > limit {
      throw Failure("Simulated mock failure after \(limit) images")
    }

    let steps = 5
    for step in 1...steps {
      if lock.withLock({ cancelled }) || Task.isCancelled {
        throw CancellationError()
      }
      if processingDuration > 0 {
        try await Task.sleep(nanoseconds: UInt64((processingDuration / Double(steps)) * 1_000_000_000))
      }
      if lock.withLock({ cancelled }) || Task.isCancelled {
        throw CancellationError()
      }
      progress(Double(step) / Double(steps))
    }

    let (w, h) = try Self.writeScaledPNG(input: input, output: output, scale: currentScale)
    return InferenceResult(width: w, height: h, elapsedSeconds: Date().timeIntervalSince(start))
  }

  nonisolated func cancel() {
    lock.withLock { cancelled = true }
  }

  func shutdown() async {}

  private static func writeScaledPNG(input: URL, output: URL, scale: Int) throws -> (Int, Int) {
    var width = 16
    var height = 16
    if let src = CGImageSourceCreateWithURL(input as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    {
      width = img.width * scale
      height = img.height * scale
      let colorSpace = CGColorSpaceCreateDeviceRGB()
      if let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      {
        ctx.interpolationQuality = .none
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let outImg = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(output as CFURL, "public.png" as CFString, 1, nil)
        {
          CGImageDestinationAddImage(dest, outImg, nil)
          if CGImageDestinationFinalize(dest) {
            return (width, height)
          }
        }
      }
    }
    // Fallback minimal valid 1x1 RGBA PNG if input wasn't decodable by ImageIO in a unit test
    let minimalPNG = Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    )!
    try minimalPNG.write(to: output, options: .atomic)
    return (1, 1)
  }
}
