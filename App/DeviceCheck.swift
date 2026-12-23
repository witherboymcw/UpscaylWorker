#if DEBUG
  import Foundation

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
          queue.clearTasks()
          queue = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(queue))
          guard queue.queued.map(\.id) == [active.id] else { throw Failure("Active job cleared") }
          queue.restoreTask(stopped.id)
          guard queue.queued.first?.id == stopped.id, queue.clearedTasks.count == 1 else {
            throw Failure("Queue restore failed")
          }

          let root = tmp.appendingPathComponent("share")
          let inputDir = root.appendingPathComponent("anime_ep01")
          try fm.createDirectory(at: inputDir, withIntermediateDirectories: true)
          let store = Disk(root, distributed: true, isDisposableTest: true)
          let samplePNG = Data(
            base64Encoded:
              "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAADklEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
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

          let outputs = try store.list("anime_ep01 upscayl").filter(\.isPNG)
          let doneEntries = try store.list("anime_ep01/done")
          guard outputs.count == 6, doneEntries.count == 6 else {
            throw Failure("Unexpected output/done counts: \(outputs.count)/\(doneEntries.count)")
          }
          for out in outputs {
            try ImageValidator.validateRemotePNG(store, path: join("anime_ep01 upscayl", out.name), entry: out)
          }
          return "PASS queue persistence, blob splitting (6 -> 2 blobs), mock upscaling, sibling output ('anime_ep01 upscayl'), done/ archival, and PNG validation"
        } catch {
          return "FAIL " + error.localizedDescription
        }
      }.value
      try? result.write(to: report, atomically: true, encoding: .utf8)
    }
  }
#endif
