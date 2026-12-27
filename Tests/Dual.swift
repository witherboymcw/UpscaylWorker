import Foundation
import ImageIO

@main enum DualTest {
  static func main() async {
    do { try await test() } catch {
      print(error)
      exit(1)
    }
  }

  static func test() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let store = Disk(root, distributed: true, isDisposableTest: true)
    let input = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let resources = URL(fileURLWithPath: CommandLine.arguments[2])
    let count = 16
    for mode in ["ANE", "GPU", "Both"] {
      try store.mkdir(mode)
      for i in 0..<count {
        let blob = "\(mode)/blob_\(i/2)"
        try store.ensure(blob)
        try store.write("\(blob)/frame_\(i).png", data: input)
      }
      let workers = try ["GPU", "ANE"].filter { mode == "Both" || mode == $0 }.map { name in
        var options = Options()
        options.worker = "Test · " + name
        options.device = name == "GPU" ? .gpu : .neuralEngine
        let ncnn = name == "GPU" && CommandLine.arguments.contains("--ncnn")
        if !ncnn { options.modelName = "general" }
        let backend: InferenceBackend =
          ncnn ? RealInferenceBackend() : CoreMLInferenceBackend(directory: resources)
        return try Worker(
          storage: store, inputFolder: mode, options: options, control: Control(),
          journalFolder: root.appendingPathComponent(mode + name), backend: backend,
          onClaimChange: { if let claim = $0 { print(claim) } })
      }
      let start = Date()
      try await withThrowingTaskGroup(of: Void.self) { group in
        for worker in workers { group.addTask { try await worker.run() } }
        try await group.waitForAll()
      }
      let elapsed = Date().timeIntervalSince(start)
      let counts = workers.map { $0.control.snapshot.completed }
      print(mode, counts, elapsed, "seconds", Double(count) / elapsed, "fps")
      guard counts.allSatisfy({ $0 > 0 }), counts.reduce(0, +) == count,
        try store.list(mode + "/done").filter(\.isPNG).count == count
      else { throw Failure("Missing frames") }
      for i in 0..<count {
        let url = root.appendingPathComponent("\(mode) upscayl/frame_\(i).png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
          img.width == 1024, img.height == 1024
        else { throw Failure("Invalid PNG") }
      }
    }
  }
}
