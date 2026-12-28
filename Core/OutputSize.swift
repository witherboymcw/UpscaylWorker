import Foundation

struct OutputSize: Codable, Equatable, Sendable {
  var width: Int
  var height: Int
  var preserveAspect = true

  var label: String { "\(width) × \(height)" + (preserveAspect ? " (fit)" : "") }

  func resolve(_ w: Int, _ h: Int) throws -> (Int, Int) {
    guard width > 0, height > 0, w > 0, h > 0,
      width <= 80_000_000, height <= 80_000_000
    else {
      throw Failure("Enter positive pixel dimensions.")
    }
    let ratio = min(Double(width) / Double(w), Double(height) / Double(h))
    let x = preserveAspect ? max(1, Int((Double(w) * ratio).rounded())) : width
    let y = preserveAspect ? max(1, Int((Double(h) * ratio).rounded())) : height
    guard x <= w * 4, y <= h * 4 else {
      throw Failure("Output exceeds the model’s 4× limit for \(w) × \(h). Choose a smaller target.")
    }
    guard x * 4 >= w, y * 4 >= h, x <= 80_000_000 / y else {
      throw Failure("Choose an output between ¼× and 4×, up to 80 megapixels.")
    }
    return (x, y)
  }
}

enum OutputPreset: String, CaseIterable {
  case double = "2×"
  case native = "4×"
  case uhd = "4K UHD"
  case five = "5K"
  case eight = "8K"
  case custom = "Custom"
  var bounds: OutputSize? {
    switch self {
    case .uhd: return OutputSize(width: 3840, height: 2160)
    case .five: return OutputSize(width: 5120, height: 2880)
    case .eight: return OutputSize(width: 7680, height: 4320)
    default: return nil
    }
  }
}

extension Options {
  var outputPreset: OutputPreset {
    get {
      guard let target else { return scale == 4 ? .native : .double }
      return OutputPreset.allCases.first { $0.bounds == target && customSize != true } ?? .custom
    }
    set {
      if newValue == .custom {
        target = target ?? OutputPreset.uhd.bounds
      } else {
        target = newValue.bounds
      }
      customSize = newValue == .custom
      scale = newValue == .native ? 4 : 2
    }
  }
}
