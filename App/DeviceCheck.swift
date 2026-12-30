#if DEBUG
  import Foundation
  import ImageIO

  enum DeviceCheck {
    static func run() async {
      let report = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DeviceCheck.txt")
      try? "RUNNING".write(to: report, atomically: true, encoding: .utf8)
      let result = await Task.detached { () -> String in
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("aus-devicecheck-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        do {
          var queue = Library()
          let source = Location(label: "Queue test", path: "frames")
          let stopped = Job(location: source, state: .stopped, count: 12)
          let active = Job(location: source, state: .active)
          queue.jobs = [stopped, active, Job(location: source)]
          queue.clearTasks(stopped.id)
          guard queue.queued.count == 2 else { throw Failure("Single clear failed") }
          let first = queue.queued[1]
          let added = Job(location: Location(label: "Added during processing"))
          queue.jobs.append(added)
          queue.movePendingJobs(from: IndexSet(integer: 1), to: 0)
          guard queue.queued.map(\.id) == [active.id, added.id, first.id],
            queue.queued.first?.state == .active else {
            throw Failure("Reordering pending folders disturbed the active job")
          }
          queue.clearTasks()
          queue = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(queue))
          guard queue.queued.map(\.id) == [active.id] else { throw Failure("Active job cleared") }
          queue.restoreTask(stopped.id)
          guard queue.queued.first?.id == stopped.id, queue.clearedTasks.count == 2 else {
            throw Failure("Queue restore failed")
          }

          let root = tmp.appendingPathComponent("share")
          let inputDir = root.appendingPathComponent("anime_ep01")
          try fm.createDirectory(at: inputDir, withIntermediateDirectories: true)
          let store = Disk(root, distributed: true, isDisposableTest: true)
          let samplePNG = Data(
            base64Encoded:
              "iVBORw0KGgoAAAANSUhEUgAAABAAAAAMCAIAAADkharWAAABbklEQVR4nBXOIaGGMBhG4RMBsQDISQJMEOGLgFgA5CQBJojwRUAsAHKSABNEoMF7/1vgPAdgQjMsaAVDG+zogBM5XOiGB73wIQiaAnPQEliDLLAF7YEj6Ax40BW4g57AG/SFXz8yRc2RJWqNWNQW2aOOyBnlkSvqjjxRb+SLPyFpSsxJS2JNssSWtCeOpDPhSVfiTnoSb9KX+L+eTLOxmFbDTJuxmw7jNLlxmW7jMb3GZz8ha8rMWUtmzbLMlrVnjqwz41lX5s56Mm/Wl39CYSqaC0vRWrCirbAXHYWzyAtX0V14it7CV35C1VSZq5bKWmWVrWqvHFVnxauuyl31VN6qr/4EZ3LNzuJaHXNtzu46nNPlzuW6ncf1Op//hKapMTctjbXJGlvT3jiazoY3XY276Wm8TV/7CZ2pa+4sXWvHurbO3nV0zi7vXF135+l6O1//CUPTYB5aBuuQDbahfXAMnQMfugb30DN4h77BH8V+DDCHWtVMAAAAAElFTkSuQmCC"
          )!
          for i in 1...6 {
            try store.write("anime_ep01/frame_\(String(format: "%03d", i)).png", data: samplePNG)
          }

          var options = Options()
          options.blobSize = 3
          options.scale = 2
          let control = Control()
          let backend = MockInferenceBackend(processingDuration: 0.01)
          let worker = try Worker(
            storage: store,
            inputFolder: "anime_ep01",
            options: options,
            control: control,
            journalFolder: tmp.appendingPathComponent("journal"),
            backend: backend)
          try await worker.run()

          guard control.snapshot.sourceTotal == 6, control.snapshot.publishedPNGs == 6 else {
            throw Failure("Expected six published PNGs across two batches")
          }
          let outputs = try store.list("anime_ep01 upscayl").filter(\.isPNG)
          let doneEntries = try store.list("anime_ep01/done")
          guard outputs.count == 6, doneEntries.count == 6 else {
            throw Failure("Unexpected output/done counts: \(outputs.count)/\(doneEntries.count)")
          }
          for out in outputs {
            try ImageValidator.validateRemotePNG(store, path: join("anime_ep01 upscayl", out.name), entry: out)
          }
          if CommandLine.arguments.contains("--verify-gpu") {
            let input = tmp.appendingPathComponent("input.png")
            try samplePNG.write(to: input)
            let engine = RealInferenceBackend()
            var results = [String]()
            let models = InferenceConfiguration.availableModels
            guard !models.isEmpty else { throw Failure("No models installed") }
            for name in models {
              for scale in [2, 4] {
                options.modelName = name
                options.scale = scale
                options.tileSize = scale == 2 ? 0 : 64
                options.device = .gpu
                let info = try await engine.prepare(configuration: options.inferenceConfiguration)
                guard info.modelName == name else { throw Failure("Incorrect model selected") }
                let output = tmp.appendingPathComponent("gpu-\(name)-\(scale).png")
                let result = try await engine.upscale(input: input, output: output) { _ in }
                guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      image.width == 16 * scale, image.height == 12 * scale else {
                  throw Failure("Invalid GPU output at \(scale)x")
                }
                results.append("\(info.deviceName) \(info.modelName) \(image.width)x\(image.height) in \(result.elapsedSeconds)s")
              }
            }
            await engine.shutdown()
            return "PASS worker and GPU " + results.joined(separator: ", ")
          }
          return "PASS queue persistence, batch claims (6 -> 2 batches), mock upscaling, sibling output ('anime_ep01 upscayl'), done/ archival, and PNG validation"
        } catch {
          return "FAIL " + error.localizedDescription
        }
      }.value
      try? result.write(to: report, atomically: true, encoding: .utf8)
    }
  }
#endif
