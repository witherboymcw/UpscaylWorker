import ActivityKit

@available(iOS 16.2, macOS 27.3, *)
struct WorkerAttributes: ActivityAttributes {
  struct Lane: Codable, Hashable {
    let label: String
    let completed: Int
    let percent: Int
  }

  struct ContentState: Codable, Hashable {
    let lanes: [Lane]
    let holding: Bool
    var count: Int { lanes.reduce(0) { $0 + $1.completed } }
  }
}
