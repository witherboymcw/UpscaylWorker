import BackgroundTasks
import Darwin
import SwiftUI

@MainActor final class Model: ObservableObject {
  @Published var library = Library()
  @Published var problem: String?
  @Published var current: UUID?
  @Published var selected: UUID?
  @Published var metrics = Metrics()
  @Published var elapsed = 0
  @Published var down = 0
  @Published var up = 0
  @Published var memory = 0
  @Published var pausedReason: String?
  @Published var section = 0
  @Published var pendingAction = ""

  private var control = Control()
  private var started = Date()
  private var previous = Date()
  private var base = 0
  private var idleBefore = false
  private var dirty = false
  private var readOnly = false
  private var resumeAfterResource: UUID?
  private var resumeAfterBackground: UUID?
  private var assertion = UIBackgroundTaskIdentifier.invalid
  private var continued: BGTask?

  private var identifier: String {
    (Bundle.main.bundleIdentifier ?? "org.upscaylworker.mobile") + ".worker.queue"
  }

  var job: Job? {
    library.queued.first { $0.id == (current ?? selected) }
      ?? library.queued.first { $0.state == .pending }
  }

  var running: Bool { current != nil }

  var resourceBlock: String? {
    let s = ProcessInfo.processInfo.thermalState
    let o = library.options
    if (s == .critical && (o.critical || o.thermal)) || (s == .serious && o.thermal) {
      return "Cooling down"
    }
    let b = UIDevice.current.batteryState
    if o.power && b != .charging && b != .full { return "Waiting for external power" }
    return nil
  }

  init() {
    UIDevice.current.isBatteryMonitoringEnabled = true
    if FileManager.default.fileExists(atPath: Library.file.path) {
      do {
        library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Library.file))
        for i in library.jobs.indices where library.jobs[i].state == .active {
          library.jobs[i].state = .paused
          library.jobs[i].issue = "Interrupted. Resume to reconcile and continue."
          selected = library.jobs[i].id
        }
        if library.lastClaim == nil {
          for job in library.jobs.reversed() where job.state != .completed {
            if let claim = Self.activeClaim(job) {
              library.lastClaim = RememberedClaim(
                location: job.location, workName: claim, jobID: job.id)
              break
            }
          }
        }
        if selected == nil, let lastID = library.lastClaim?.jobID,
          library.queued.contains(where: { $0.id == lastID && $0.state != .completed })
        {
          selected = lastID
        }
      } catch {
        readOnly = true
        problem =
          "Cannot load queue. Local records have been preserved. \(error.localizedDescription)"
      }
    }

    if #available(iOS 26.0, *) {
      let registered = BGTaskScheduler.shared.register(
        forTaskWithIdentifier: identifier, using: .main
      ) { [weak self] task in
        Task { @MainActor in
          guard let self, self.running else {
            task.setTaskCompleted(success: false)
            return
          }
          self.continued = task
          task.expirationHandler = { [weak self] in
            Task { @MainActor in self?.expire() }
          }
          self.progress()
        }
      }
      if !registered { event("Continued processing unavailable") }
    }
    save()
  }

  func save() {
    guard !readOnly else { return }
    do {
      try library.save()
      dirty = false
    } catch {
      problem = error.localizedDescription
      control.request = .pause
    }
  }

  func event(_ text: String) {
    library.events.append(Date().ISO8601Format() + "  " + text)
    if library.events.count > 500 { library.events.removeFirst(library.events.count - 500) }
    dirty = true
  }

  func clearTasks(_ id: UUID? = nil) {
    guard !readOnly else { return }
    let previous = job?.id
    library.clearTasks(id)
    let removed = Set(library.clearedTasks.map(\.id))
    if let pending = resumeAfterResource, removed.contains(pending) { resumeAfterResource = nil }
    if let pending = resumeAfterBackground, removed.contains(pending) { resumeAfterBackground = nil }
    if !running, let previous, removed.contains(previous) {
      selected = library.queued.first { $0.state == .pending }?.id
      metrics = Metrics()
      elapsed = 0
      pausedReason = nil
      up = 0
      down = 0
    }
    save()
  }

  func restoreTask(_ id: UUID) {
    guard !readOnly else { return }
    library.restoreTask(id)
    save()
  }

  func removeJob(_ id: UUID) {
    guard !readOnly else { return }
    library.removeJob(id)
    if selected == id {
      selected = library.queued.first { $0.state == .pending }?.id
    }
    save()
  }

  func movePendingJobs(from source: IndexSet, to destination: Int) {
    guard !readOnly else { return }
    library.movePendingJobs(from: source, to: destination)
    save()
  }

  func enqueue(_ place: Location, adoption: String? = nil) {
    if adoption == nil, let last = library.lastClaim,
      last.location.server?.id == place.server?.id, last.location.path == place.path,
      let jobID = last.jobID,
      let idx = library.jobs.firstIndex(where: {
        $0.id == jobID && $0.state != .completed && Self.activeClaim($0) == last.workName
      })
    {
      library.jobs[idx].cleared = nil
      selected = jobID
      if !running {
        metrics = Metrics()
        elapsed = 0
      }
      event("Continuing \(last.workName) in \(place.source)")
      save()
      section = 0
      return
    }
    if let adoption,
      library.jobs.contains(where: {
        $0.state != .completed && $0.location.server?.id == place.server?.id
          && $0.location.path == place.path
          && ($0.adoption == adoption || Self.activeClaim($0) == adoption)
      })
    {
      problem = "This claimed folder already has a job. Check Queue and Cleared Tasks."
      return
    }
    let added = Job(location: place, adoption: adoption)
    library.jobs.append(added)
    library.recent.removeAll { $0.server?.id == place.server?.id && $0.source == place.source }
    library.recent.insert(place, at: 0)
    library.recent = Array(library.recent.prefix(12))
    if !running {
      selected = library.queued.first { $0.state == .pending }?.id
      metrics = Metrics()
      elapsed = 0
    }
    event("Queued \(place.source)")
    save()
    section = 0
  }

  func rememberClaim(_ job: Job, _ workName: String?) {
    if let workName, !workName.isEmpty {
      library.lastClaim = RememberedClaim(
        location: job.location, workName: workName, jobID: job.id, updated: Date())
      dirty = true
    } else if library.lastClaim?.jobID == job.id {
      library.lastClaim = nil
      dirty = true
    }
  }

  func continueLastClaim() {
    guard !running, let last = library.lastClaim else { return }
    if let jobID = last.jobID,
      let idx = library.jobs.firstIndex(where: { $0.id == jobID && $0.state != .completed })
    {
      library.jobs[idx].cleared = nil
      selected = jobID
      section = 0
      save()
      start(jobID)
    } else {
      enqueue(last.location, adoption: last.workName)
      start()
    }
  }

  static func activeClaim(_ job: Job) -> String? {
    (try? Journal.load(from: job.folder))?.claim?.workName
  }

  func start(_ id: UUID? = nil) {
    guard !running, !readOnly,
      let idx = library.jobs.firstIndex(where: {
        $0.cleared != true && (id == nil ? $0.state == .pending : $0.id == id && $0.state != .completed)
      })
    else { return }
    let job = library.jobs[idx]
    selected = job.id
    if let reason = resourceBlock {
      pausedReason = reason
      resumeAfterResource = job.id
      return
    }
    resumeAfterResource = nil
    resumeAfterBackground = nil
    pausedReason = nil
    current = job.id
    library.jobs[idx].state = .active
    library.jobs[idx].issue = nil
    pendingAction = ""
    control = Control()
    metrics = Metrics()
    metrics.scale = library.options.scale
    metrics.tileSize = library.options.tileSize
    metrics.modelName = library.options.modelName
    base = job.seconds
    elapsed = base
    previous = Date()
    started = previous
    let options = library.options
    let token = control
    idleBefore = UIApplication.shared.isIdleTimerDisabled
    if options.awake { UIApplication.shared.isIdleTimerDisabled = true }
    event("Starting \(job.location.source)")
    save()

    if #available(iOS 26.0, *), UIApplication.shared.applicationState == .active {
      let request = BGContinuedProcessingTaskRequest(
        identifier: identifier, title: "Upscaling images", subtitle: job.location.source)
      request.strategy = .fail
      do { try BGTaskScheduler.shared.submit(request) } catch {
        event("Continued processing not granted — \(error.localizedDescription)")
      }
    }

    let report: @Sendable (String) -> Void = { [weak self] message in
      Task { @MainActor in self?.event(message) }
    }
    let onClaimChange: @Sendable (String?) -> Void = { [weak self] workName in
      Task { @MainActor in self?.rememberClaim(job, workName) }
    }

    Task {
      let result = await Task.detached(priority: .userInitiated) { () -> Result<Void, Error> in
        do {
          let (store, inputFolder) = try job.location.open(
            timeoutSeconds: Int32(options.networkTimeoutSeconds),
            maxRetries: options.maxRetries)
          if let network = store as? Network {
            network.report = report
            network.onBytesTransferred = { [token] d, u in
              token.addTransferBytes(down: d, up: u)
            }
          }
          let backend = RealInferenceBackend()
          let worker = try Worker(
            storage: store,
            inputFolder: inputFolder,
            options: options,
            control: token,
            journalFolder: job.folder,
            backend: backend,
            adoptionWorkName: job.adoption,
            report: report,
            onClaimChange: onClaimChange)
          try await worker.run()
          return .success(())
        } catch {
          return .failure(error)
        }
      }.value
      finish(job.id, result)
    }
  }

  private func finish(_ id: UUID, _ result: Result<Void, Error>) {
    let wasCancelled = (try? result.get()) == nil && (control.request == .pause || control.request == .stop)
    let snap = control.snapshot
    metrics = snap
    current = nil
    pendingAction = ""
    UIApplication.shared.isIdleTimerDisabled = idleBefore
    if assertion != .invalid {
      UIApplication.shared.endBackgroundTask(assertion)
      assertion = .invalid
    }
    continued?.setTaskCompleted(success: {
      if case .success = result { return true }
      return false
    }())
    continued = nil

    guard let idx = library.jobs.firstIndex(where: { $0.id == id }) else { return }
    library.jobs[idx].seconds = elapsed
    library.jobs[idx].count = snap.completed

    switch result {
    case .success:
      switch control.request {
      case .pause:
        library.jobs[idx].state = .paused
        event("Paused \(library.jobs[idx].location.source)")
      case .finishFrame, .finishBlob, .stop:
        library.jobs[idx].state = .stopped
        event("Stopped \(library.jobs[idx].location.source)")
      case .none:
        library.jobs[idx].state = .completed
        library.jobs[idx].adoption = nil
        event("Completed \(library.jobs[idx].location.source)")
        if let next = library.queued.first(where: { $0.state == .pending }) {
          save()
          start(next.id)
          return
        }
      }
    case .failure(let error):
      if wasCancelled || error is CancellationError {
        if control.request == .pause {
          library.jobs[idx].state = .paused
          event("Paused \(library.jobs[idx].location.source)")
        } else {
          library.jobs[idx].state = .stopped
          event("Stopped \(library.jobs[idx].location.source)")
        }
      } else {
        library.jobs[idx].state = .failed
        library.jobs[idx].issue = error.localizedDescription
        event("Failed \(library.jobs[idx].location.source) — \(error.localizedDescription)")
      }
    }
    save()
  }

  func stop(_ mode: StopMode) {
    guard running else { return }
    control.request = mode
    switch mode {
    case .pause: pendingAction = "Pausing..."
    case .finishFrame: pendingAction = "Finishing frame..."
    case .finishBlob: pendingAction = "Finishing blob..."
    case .stop: pendingAction = "Stopping..."
    case .none: pendingAction = ""
    }
  }

  func tick() {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let kerr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    if kerr == KERN_SUCCESS { memory = Int(info.resident_size) }

    if running {
      elapsed = base + Int(Date().timeIntervalSince(started))
      metrics = control.snapshot
      let (d, u) = control.drainTransferBytes()
      down = d
      up = u
      if let reason = resourceBlock, control.request == .none {
        pausedReason = reason
        resumeAfterResource = current
        stop(.pause)
      }
      if Date().timeIntervalSince(previous) >= 5, dirty {
        previous = Date()
        save()
      }
    } else {
      down = 0
      up = 0
      if let resumeID = resumeAfterResource, resourceBlock == nil, library.options.autoResume {
        pausedReason = nil
        resumeAfterResource = nil
        start(resumeID)
      }
    }
  }

  func background() {
    guard running else { return }
    save()
    if continued == nil && assertion == .invalid {
      assertion = UIApplication.shared.beginBackgroundTask(withName: "UpscaylWorker") {
        [weak self] in
        Task { @MainActor in self?.expire() }
      }
    }
  }

  func foreground() {
    if assertion != .invalid {
      UIApplication.shared.endBackgroundTask(assertion)
      assertion = .invalid
    }
    if let id = resumeAfterBackground, !running {
      resumeAfterBackground = nil
      pausedReason = nil
      start(id)
    }
  }

  func expire() {
    guard running else { return }
    resumeAfterBackground = current
    pausedReason = "Background time expired"
    event("Background execution time expired; checkpointing")
    stop(.pause)
  }

  func pressure() {
    event("Memory warning received (\(bytes(memory)))")
    if running && library.options.prefetchOneFrame {
      // Log pressure; Worker bounds buffers to 1 frame + 1 compressed prefetch.
    }
  }

  private func progress() {
    // BGTask continued processing hook
  }

  func temporaryStorageBytes() -> Int {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory
    guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.fileSizeKey])
    else { return 0 }
    var total = 0
    for item in items where item.lastPathComponent.hasPrefix("aus-") {
      if let vals = try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]) {
        total += vals.totalFileAllocatedSize ?? vals.fileSize ?? 0
      }
    }
    return total
  }

  func clearTemporaryStorage() -> Int {
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory
    guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)
    else { return 0 }
    var removed = 0
    for item in items where item.lastPathComponent.hasPrefix("aus-") {
      if (try? fm.removeItem(at: item)) != nil { removed += 1 }
    }
    event("Cleared \(removed) temporary items")
    save()
    return removed
  }
}
