import Foundation
#if canImport(UIKit)
  import UIKit
#endif

struct Options: Codable, Equatable {
  var worker: String
  var identifier = UUID()
  var workerMode: String?
  var gpuCoreML: Bool?
  var aneModel: String?
  var aneBatchSize: Int?

  // Missing keys include queues saved before dual-worker support.
  var usesCoreMLGPU: Bool {
    if #available(macOS 15, iOS 18, *) { return gpuCoreML ?? true }
    return false
  }
  var newJobMode: String {
    if #available(macOS 15, iOS 18, *) { return workerMode ?? "Both" }
    return workerMode ?? "GPU"
  }
  var coreMLModel: String { aneModel ?? "anime_6B" }

  var target: OutputSize?
  var customSize: Bool?
  var scale = 2
  var modelName = "digital-art-4x"
  var tileSize = 0  // 0 = Auto; otherwise 64, 128, 256, 512
  var device: InferenceDevice = .automatic
  var blobSize = 50
  var awake = true
  var autoResume = true
  var power = false
  var prefetchOneFrame = true
  var verifyTransfers = false
  var maxRetries = 3
  var networkTimeoutSeconds = 30
  var verbose = false

  init() {
    #if canImport(UIKit)
      self.worker = UIDevice.current.name
    #else
      self.worker = Host.current().localizedName ?? "MacWorker"
    #endif
  }

  var inferenceConfiguration: InferenceConfiguration {
    InferenceConfiguration(scale: scale, tileSize: tileSize, device: device, modelName: modelName, target: target)
  }
}

enum StopMode: Sendable {
  case none
  case pause
  case finishFrame
  case finishBlob
  case stop
}

struct Metrics: Sendable, Equatable {
  var status = "Ready"
  var blobNumber = 0
  var currentFilename = ""
  var frameProgress: Double = 0
  var completed = 0
  var secondsPerFrame = 0.0
  var framesPerHour = 0.0
  var outputLabel: String?

  mutating func finishFrame(elapsed: Double, result: InferenceResult) {
    completed += 1
    secondsPerFrame = elapsed / Double(completed)
    framesPerHour = elapsed > 0 ? 3600 * Double(completed) / elapsed : 0
    outputLabel = "\(result.width) × \(result.height)"
    frameProgress = 1
    blobCompleted += 1
    remaining = max(0, remaining - 1)
  }
  var remaining = 0
  var skipped = 0
  var failed = 0
  var publishedPNGs = 0
  var sourceTotal = 0
  var totalInScope = 0
  var blobCompleted = 0
  var blobFrameTotal = 0
  var backendName = "—"
  var deviceName = "—"
  var modelName = "digital-art-4x"
  var scale = 2
  var tileSize = 0
  var supportsGPU = true
  var supportsCPU = true
}

final class Control: @unchecked Sendable {
  private let lock = NSLock()
  // Set before launching a resumed worker. Only a completed frame samples this clock.
  var previousSeconds: Double = 0
  private var _request: StopMode = .none
  private var _metrics = Metrics()
  private var _downBytes = 0
  private var _upBytes = 0
  weak var activeBackend: InferenceBackend?

  var request: StopMode {
    get { lock.withLock { _request } }
    set {
      lock.withLock { _request = newValue }
      if newValue == .stop || newValue == .pause {
        activeBackend?.cancel()
      }
    }
  }

  var snapshot: Metrics {
    get { lock.withLock { _metrics } }
    set { lock.withLock { _metrics = newValue } }
  }

  func updateMetrics(_ body: (inout Metrics) -> Void) {
    lock.withLock { body(&_metrics) }
  }

  func addTransferBytes(down: Int, up: Int) {
    lock.withLock {
      _downBytes += down
      _upBytes += up
    }
  }

  func drainTransferBytes() -> (down: Int, up: Int) {
    lock.withLock {
      let result = (_downBytes, _upBytes)
      _downBytes = 0
      _upBytes = 0
      return result
    }
  }
}
