import Foundation

struct OutputSize: Codable, Equatable, Sendable {
  var width: Int
  var height: Int

  enum Axis: String, Codable, Sendable { case width, height }
  var singleAxis: Axis?

  var label: String {
    switch singleAxis {
    case .width: return "Width \(width) px"
    case .height: return "Height \(height) px"
    case nil: return "\(width) × \(height)"
    }
  }

  func resolve(_ w: Int, _ h: Int) throws -> (Int, Int) {
    guard w > 0, h > 0,
      singleAxis == .height || (1...80_000_000).contains(width),
      singleAxis == .width || (1...80_000_000).contains(height)
    else { throw Failure("Enter positive pixel dimensions.") }

    let x: Int, y: Int
    if let singleAxis {
      let ratio = singleAxis == .width ? Double(width) / Double(w) : Double(height) / Double(h)
      let scaledWidth = (Double(w) * ratio).rounded()
      let scaledHeight = (Double(h) * ratio).rounded()
      guard scaledWidth <= 80_000_000, scaledHeight <= 80_000_000 else {
        throw Failure("Output exceeds 80 megapixels.")
      }
      x = max(1, Int(scaledWidth))
      y = max(1, Int(scaledHeight))
    } else {
      (x, y) = (width, height)
    }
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
  case width = "Custom Width"
  case height = "Custom Height"
  case both = "Custom"
}

extension Options {
  var outputPreset: OutputPreset {
    get {
      guard let target else { return scale == 4 ? .native : .double }
      switch target.singleAxis {
      case .width: return .width
      case .height: return .height
      case nil: return .both
      }
    }
    set {
      switch newValue {
      case .double, .native:
        target = nil
      case .width, .height, .both:
        var size = target ?? OutputSize(width: 3840, height: 2160)
        size.singleAxis = newValue == .width ? .width : newValue == .height ? .height : nil
        target = size
      }
      scale = newValue == .native ? 4 : 2
    }
  }
}
