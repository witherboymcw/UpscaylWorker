#if os(iOS)
import BackgroundTasks
import os
#else
import IOKit
import IOKit.ps
import Darwin

import Foundation

private actor MacThermals {
  private var connection: io_connect_t = 0

  init?() {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
  }

  deinit {
    if connection != 0 { IOServiceClose(connection) }
  }

  private lazy var sensors = discoverSensors()

  func hottestCelsius() -> Int? {
    let peak = sensors.compactMap { key -> Float? in
      guard let reply = call(command: 5, key: key) else { return nil }
      let value = reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 48, as: Float.self) }
      return (1...125).contains(value) ? value : nil
    }.max()
    return peak.map { Int($0.rounded()) }
  }

  private func discoverSensors() -> [UInt32] {
    // Apple silicon exposes different keys per chip. Cache the keys, never the readings.
    var keys: [UInt32] = []
    for index in UInt32(0)..<16384 {
      guard let reply = call(command: 8, index: index) else { break }
      guard reply[3] == 0x54 else { continue } // 'T' in the native-endian key
      let name = String(decoding: reply[0..<4].reversed(), as: UTF8.self)
      // Die aggregates and numbered on-chip sensors. Exclude board, battery,
      // proximity and thermal headroom keys, which aren't die temperatures.
      let numbered = name.range(
        of: "^T[pegnsdhm][0-9][0-9A-Za-z]$", options: .regularExpression) != nil
      guard !["Ts0P", "Ts1P"].contains(name),
        numbered || ["TCMz", "TCMb", "TCDX"].contains(name) else { continue }
      keys.append(reply.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
    }
    return keys
  }

  private func call(command: UInt8, key: UInt32 = 0, index: UInt32 = 0) -> [UInt8]? {
    // AppleSMC method 2 uses the same 80-byte layout for requests and replies.
    var request = [UInt8](repeating: 0, count: 80)
    var reply = request
    var size = reply.count
    request.withUnsafeMutableBytes {
      $0.storeBytes(of: key, as: UInt32.self)
      $0.storeBytes(of: UInt32(4), toByteOffset: 28, as: UInt32.self) // Float size
      $0[42] = command // 5 reads a value, 8 looks up a key by index
      $0.storeBytes(of: index, toByteOffset: 44, as: UInt32.self)
    }
    guard IOConnectCallStructMethod(connection, 2, request, request.count, &reply, &size)
      == KERN_SUCCESS, size >= 52, reply[40] == 0 else { return nil }
    return reply
  }
}

struct MacPower: Equatable {
  let external: Bool
  let label: String

  static func read() -> MacPower {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
      return MacPower(external: false, label: "Unavailable")
    }
    let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
    let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [AnyObject]? ?? []
    for item in sources {
      guard let battery = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue()
        as? [String: Any], battery[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
        battery[kIOPSIsPresentKey] as? Bool != false else { continue }
      return status(source: source, battery: battery)
    }
    return status(source: source, battery: [:])
  }

  static func status(source: String?, battery: [String: Any]) -> MacPower {
    let external = source == kIOPSACPowerValue
    let fallback = external ? "External power" : source == kIOPSBatteryPowerValue ? "On battery" : "Unavailable"
    guard let capacity = battery[kIOPSCurrentCapacityKey] as? Int, capacity >= 0,
      let maximum = battery[kIOPSMaxCapacityKey] as? Int, maximum > 0 else {
      return MacPower(external: external, label: fallback)
    }
    let percent = min(100, Int((100 * Double(capacity) / Double(maximum)).rounded()))
    let state: String
    if battery[kIOPSIsChargingKey] as? Bool == true {
      state = "Charging"
    } else if external {
      state = percent == 100 ? "Full" : "Plugged in, not charging"
    } else {
      state = fallback
    }
    return MacPower(external: external, label: "\(percent)% · \(state)")
  }
}
#endif
import Darwin
import SwiftUI

// Use installed RAM, not fluctuating free memory, so a queued job retains its worker.
struct WorkerPolicy {
  let exclusive: Bool
  let jobs: [Job]

  init(jobs: [Job], physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) {
    exclusive = physicalMemory <= 5 * 1024 * 1024 * 1024
    self.jobs = jobs
  }

  func blocksAssignment(ane: Bool) -> Bool {
    exclusive && jobs.contains {
      $0.cleared != true && ($0.state == .active || $0.state == .pending) && ($0.ane == true) != ane
    }
  }

  func allowsStart(_ job: Job) -> Bool {
    guard exclusive else { return true }
    if jobs.contains(where: { $0.state == .active }) { return false }
    // A pre-existing mixed queue must still be able to drain in queue order.
    if job.state == .pending { return true }
    return !blocksAssignment(ane: job.ane == true)
  }

  func queueMode(_ requested: String, adoption: String?) -> String {
    guard exclusive, requested == "Both" else { return requested }
    if let adoption { return adoption.hasSuffix(" · ANE") ? "ANE" : "GPU" }
    return blocksAssignment(ane: false) ? "ANE" : "GPU"
  }
}

@MainActor final class Model: ObservableObject {
  @Published var library = Library()
  @Published var problem: String?
  struct GPUStartPrompt {
    let jobID: UUID
    let together: Bool
  }
  @Published var gpuStartPrompt: GPUStartPrompt?
  struct WorkerSlot: Identifiable {
    let id: UUID
    let ane: Bool
    let control = Control()
    let gate = FrameGate()
    var batchFolder = ""
    let started = Date()
    let base: Int
    var elapsed: Int { base + Int(Date().timeIntervalSince(started)) }
    var label: String { ane ? "ANE" : "GPU" }
  }
  @Published private(set) var slots = [WorkerSlot]()
  var current: UUID? { slots.first?.id }
  private var otherResume: UUID?
  @Published var selected: UUID?
  @Published var metrics = Metrics()
  @Published var elapsed = 0
  @Published var down = 0
  @Published var up = 0
  #if os(macOS)
  @Published private(set) var macPower = MacPower.read()

  private func refreshPower() {
    let power = MacPower.read()
    if power != macPower { macPower = power }
  }
  #endif
  @Published var memory = 0
  #if os(macOS)
  private let thermals = MacThermals()
  @Published private(set) var temperature: Int?
  #endif
  @Published var pausedReason: String?
  enum Assignment {
    case gpu, npu
    var name: String { self == .gpu ? "GPU" : "NPU" }
    var available: Bool {
      if #available(iOS 18, macOS 15, *) { return true }
      return self == .gpu
    }
  }
  var workerPolicy: WorkerPolicy { WorkerPolicy(jobs: library.jobs) }

  private func allowAssignment(ane: Bool) -> Bool {
    guard workerPolicy.blocksAssignment(ane: ane) else { return true }
    problem = "This device can use one worker at a time. Finish or clear the other worker’s pending jobs first."
    return false
  }

  func assignmentTitle(_ target: Assignment) -> String {
    let busy = slots.contains { $0.ane == (target == .npu) }
    return (busy ? "Queue " : "Assign ") + target.name
  }
  var sourceTitle: String? { assignment.map { assignmentTitle($0) } }
  @Published var assignment: Assignment?
  @Published var section = 0 {
    didSet { if section != 1 { assignment = nil } }
  }
  @Published var pendingAction = ""

  private var previous = Date()
  private var idleBefore = false
  private var dirty = false
  private var readOnly = false
  private var resumeAfterResource: UUID?
#if os(iOS)
  private var assertion = UIBackgroundTaskIdentifier.invalid
  private let continuation = ContinuedProcessing()
#else
  private var activity: NSObjectProtocol?
#endif
  private let workerActivity = WorkerActivity()
  private var inBackground = false

  var job: Job? {
    library.queued.first { $0.id == (current ?? selected) }
      ?? library.queued.first { $0.state == .pending }
  }

  var dashboardStatus: String {
    if let pausedReason { return pausedReason }
    if running { return pendingAction.isEmpty ? metrics.status : pendingAction }
    return job?.state.rawValue.capitalized ?? metrics.status
  }

  func clearLogs() {
    guard !readOnly else { return }
    library.events.removeAll()
    save()
  }

  var workerName: String {
    let name = library.options.worker.trimmingCharacters(in: .whitespacesAndNewlines)
    guard name.isEmpty || name == "UpscaylWorker" else { return name }
    #if os(macOS)
      return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    #else
      return UIDevice.current.name
    #endif
  }

  var running: Bool { current != nil }

  var resourceBlock: String? {
#if os(iOS)
    let b = UIDevice.current.batteryState
    if library.options.power && b != .charging && b != .full { return "Waiting for external power" }
#else
    if library.options.power && !macPower.external { return "Waiting for external power" }
#endif
    return nil
  }

  init() {
    #if os(macOS)
    // Match a normal process launched via nice -n 19, without a QoS clamp.
    if setpriority(PRIO_PROCESS, 0, 19) != 0 {
      problem = "Could not set process niceness to 19: " + String(cString: strerror(errno))
    }
    #elseif os(iOS)
    TaskPriority.setWorkerForeground(UIApplication.shared.applicationState != .background)
    #endif
#if os(iOS)
    UIDevice.current.isBatteryMonitoringEnabled = true
#endif
    if FileManager.default.fileExists(atPath: Library.file.path) {
      do {
        library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Library.file))
        for i in library.jobs.indices where library.jobs[i].state == .active {
          library.jobs[i].state = .paused
          library.jobs[i].issue = "Interrupted. Resume to reconcile and continue."
          selected = library.jobs[i].id
        }
        if library.continueDismissed != true, library.lastClaim == nil {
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

#if os(iOS)
    continuation.onChange = { [weak self] in self?.applyFrameGate() }
    continuation.onEnd = { [weak self] end in self?.continuationEnded(end) }
#endif
    library.options.worker = workerName
    save()
  }

  func save() {
    guard !readOnly else { return }
    do {
      try library.save()
      dirty = false
    } catch {
      problem = error.localizedDescription
      stop(.pause)
    }
  }

  func saveConnection(_ server: Server, credentials: Credentials, reset: Bool) throws {
    guard !readOnly else { throw Failure("The queue is read-only.") }
    var destination = server
    if reset { destination.id = UUID() }
    var updated = library
    let removed = try updated.updateConnection(destination, replacing: server.id)
    let previous = job?.id
    let existing = library.servers.contains { $0.id == destination.id }
    let original = existing ? try? Vault.read(destination.id) : nil
    try Vault.save(credentials, destination.id)
    do {
      try updated.save()
    } catch {
      if let original { try Vault.save(original, destination.id) }
      else if !existing { Vault.remove(destination.id) }
      throw error
    }
    library = updated
    dirty = false
    guard reset else { return }

    let ids = Set(removed.map(\.id))
    if let selected, ids.contains(selected) { self.selected = nil }
    if let id = resumeAfterResource, ids.contains(id) {
      resumeAfterResource = nil
      pausedReason = nil
    }
    if let otherResume, ids.contains(otherResume) { self.otherResume = nil }
    if !running, let previous, ids.contains(previous) {
      metrics = Metrics()
      elapsed = 0
      up = 0
      down = 0
      pausedReason = nil
    }
    // Only remove app-owned job directories after the new queue is on disk.
    var failures = [String]()
    if !Vault.remove(server.id) { failures.append("the old Keychain entry") }
    for job in removed where FileManager.default.fileExists(atPath: job.folder.path) {
      do { try FileManager.default.removeItem(at: job.folder) }
      catch { failures.append(job.folder.path) }
    }
    if !failures.isEmpty {
      problem = "Connection saved. Could not remove " + failures.joined(separator: ", ")
    }
  }

  func event(_ text: String) {
    library.events.append(Date().ISO8601Format() + "  " + text)
    if library.events.count > 500 { library.events.removeFirst(library.events.count - 500) }
    dirty = true
  }

  func dismissContinue() {
    guard !readOnly else { return }
    library.continueDismissed = true
    save()
  }

  func clearHistory() {
    guard !readOnly else { return }
    library.recent.removeAll()
    library.events.removeAll()
    library.continueDismissed = true
    library.lastClaim = nil
    library.jobs.removeAll { job in
      guard job.state != .active, job.state != .pending || job.cleared == true else { return false }
      // Never discard an outstanding claim or an unreadable recovery journal.
      let file = job.folder.appendingPathComponent("state.json")
      guard FileManager.default.fileExists(atPath: file.path) else { return true }
      guard let data = try? Data(contentsOf: file),
        let journal = try? JSONDecoder().decode(Journal.self, from: data) else { return false }
      return journal.claim == nil && journal.frame == nil
    }
    if let selected, !library.queued.contains(where: { $0.id == selected }) { self.selected = nil }
    if let id = resumeAfterResource, !library.queued.contains(where: { $0.id == id }) {
      resumeAfterResource = nil
      pausedReason = nil
    }
    if !running { metrics = Metrics(); elapsed = 0 }
    save()
  }

  func clearTasks(_ id: UUID? = nil) {
    guard !readOnly else { return }
    let previous = job?.id
    library.clearTasks(id)
    let removed = Set(library.clearedTasks.map(\.id))
    if let pending = resumeAfterResource, removed.contains(pending) { resumeAfterResource = nil }
    if let otherResume, removed.contains(otherResume) { self.otherResume = nil }
    if let lastID = library.lastClaim?.jobID, removed.contains(lastID) {
      library.continueDismissed = true
    }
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
    if let job = library.jobs.first(where: { $0.id == id }), job.state == .pending,
      !allowAssignment(ane: job.ane == true) { return }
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
    if !running, resumeAfterResource == nil, job?.state == .pending {
      selected = library.queued.first { $0.state == .pending }?.id
    }
    save()
  }

  func enqueue(_ place: Location, adoption: String? = nil) {
    if adoption == nil, let last = library.lastClaim,
      last.location.server?.id == place.server?.id, last.location.path == place.path,
      let jobID = last.jobID,
      let idx = library.jobs.firstIndex(where: {
        $0.id == jobID && $0.state != .completed && Self.activeClaim($0) == last.workName
          && matchesAssignment($0)
      })
    {
      guard allowAssignment(ane: library.jobs[idx].ane == true) else { return }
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
    enqueueFolders([place], adoption: adoption)
  }

  private func matchesAssignment(_ job: Job) -> Bool {
    assignment == nil || (job.ane == true) == (assignment == .npu)
  }

  func hasUnfinishedJob(_ place: Location) -> Bool {
    library.jobs.contains {
      $0.cleared != true && $0.state != .completed &&
        $0.location.server?.id == place.server?.id &&
        $0.location.bookmark == place.bookmark && $0.location.path == place.path && matchesAssignment($0)
    }
  }

  func enqueueFolders(_ places: [Location], adoption: String? = nil) {
    guard !readOnly, !places.isEmpty else { return }
    let requested = assignment.map { $0 == .npu ? "ANE" : "GPU" } ?? library.options.newJobMode
    let mode = workerPolicy.queueMode(requested, adoption: adoption)
    let useANE = mode == "ANE" || (adoption?.hasSuffix(" · ANE") == true && mode == "Both")
    guard allowAssignment(ane: useANE) else { return }
    for place in places {
      library.jobs.append(Job(location: place, ane: useANE, adoption: adoption))
      if mode == "Both", adoption == nil {
        library.jobs.append(Job(location: place, ane: true))
      }
      library.recent.removeAll { $0.server?.id == place.server?.id && $0.source == place.source }
      library.recent.insert(place, at: 0)
      library.recent = Array(library.recent.prefix(12))
      event("Queued \(place.source)")
    }
    if !running {
      selected = library.queued.first { $0.state == .pending }?.id
      metrics = Metrics()
      elapsed = 0
    }
    save()
    section = 0
  }

  func rememberClaim(_ job: Job, _ workName: String?) {
    if let index = slots.firstIndex(where: { $0.id == job.id }) {
      slots[index].batchFolder = workName ?? ""
    }
    if let workName, !workName.isEmpty {
      if library.lastClaim?.jobID != job.id || library.lastClaim?.workName != workName {
        library.continueDismissed = nil
      }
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
      guard allowAssignment(ane: library.jobs[idx].ane == true) else { return }
      library.jobs[idx].cleared = nil
      selected = jobID
      section = 0
      save()
      requestStart(jobID)
    } else {
      enqueue(last.location, adoption: last.workName)
      if problem == nil { requestStart() }
    }
  }

  static func activeClaim(_ job: Job) -> String? {
    (try? Journal.load(from: job.folder))?.claim?.workName
  }

  func canStart(_ job: Job) -> Bool {
    pendingAction.isEmpty && workerPolicy.allowsStart(job)
      && !slots.contains { workerPolicy.exclusive || $0.ane == (job.ane == true) }
  }

  func requestStart(_ id: UUID? = nil, together: Bool = true) {
    guard !readOnly, pendingAction.isEmpty,
      let job = library.queued.first(where: {
        id == nil ? $0.state == .pending && canStart($0) : $0.id == id && $0.state != .completed && $0.state != .active
      }), canStart(job) else { return }

    let anotherNPUTask = library.queued.contains {
      $0.id != job.id && $0.cleared != true && $0.ane == true
        && ($0.state == .active || $0.state == .pending)
    }
    let blocksNPUAssignment = WorkerPolicy(
      jobs: library.jobs.filter { $0.id != job.id },
      physicalMemory: ProcessInfo.processInfo.physicalMemory
    ).blocksAssignment(ane: true)
    guard job.ane != true, library.options.usesCoreMLGPU,
      Assignment.npu.available, !anotherNPUTask, !blocksNPUAssignment
    else {
      start(job.id, together: together)
      return
    }
    gpuStartPrompt = GPUStartPrompt(jobID: job.id, together: together)
  }

  func startPromptOnNPU() {
    guard let prompt = gpuStartPrompt,
      let index = library.jobs.firstIndex(where: { $0.id == prompt.jobID && $0.state != .active })
    else {
      gpuStartPrompt = nil
      return
    }
    gpuStartPrompt = nil
    let otherJobs = library.jobs.filter { $0.id != prompt.jobID }
    guard !WorkerPolicy(jobs: otherJobs).blocksAssignment(ane: true) else {
      problem = "This device can use one worker at a time. Finish or clear the other worker’s pending jobs first."
      return
    }
    library.jobs[index].ane = true
    save()
    start(prompt.jobID, together: prompt.together)
  }

  func startPromptOnGPU() {
    guard let prompt = gpuStartPrompt else { return }
    gpuStartPrompt = nil
    start(prompt.jobID, together: prompt.together)
  }

  func startPromptOnBoth() {
    guard let prompt = gpuStartPrompt, !workerPolicy.exclusive,
      let job = library.jobs.first(where: { $0.id == prompt.jobID && $0.state != .active })
    else {
      gpuStartPrompt = nil
      return
    }
    let npuJob = Job(location: job.location, ane: true)
    library.jobs.append(npuJob)
    gpuStartPrompt = nil
    save()
    start(job.id)
  }

  func start(_ id: UUID? = nil, together: Bool = true) {
    #if os(macOS)
    refreshPower()
    #endif
    guard !readOnly, pendingAction.isEmpty,
      let job = library.queued.first(where: {
        id == nil ? $0.state == .pending && canStart($0) : $0.id == id && $0.state != .completed && $0.state != .active
      }), canStart(job) else { return }
    if let reason = resourceBlock {
      pausedReason = reason
      resumeAfterResource = job.id
      return
    }
    pausedReason = nil
    resumeAfterResource = nil
    launch(job)
    guard together, !workerPolicy.exclusive else { return }
    if let peer = library.queued.first(where: {
      $0.location.id == job.location.id && canStart($0) &&
        ($0.state == .pending || ($0.state == .paused && job.state == .paused))
    }) ?? library.queued.first(where: { $0.state == .pending && canStart($0) }) {
      launch(peer)
    }
  }

  private func launch(_ job: Job) {
    let ane = job.ane == true
    guard canStart(job),
      let idx = library.jobs.firstIndex(where: { $0.id == job.id && $0.state != .active }) else { return }
    let first = !running
    let slot = WorkerSlot(id: job.id, ane: ane, base: job.seconds)
    slots.append(slot)
    selected = current
    library.jobs[idx].state = .active
    library.jobs[idx].issue = nil
    pendingAction = ""
    var settings = library.options.configuredForWorker(ane: ane)
    var owner = workerName
    while owner.utf8.count > 224 { owner.removeLast() }
    settings.worker = owner + " · " + slot.label
    let options = settings
    let token = slot.control
    token.previousSeconds = Double(slot.base)
    if first {
      metrics = Metrics()
      metrics.scale = options.scale
      metrics.tileSize = options.tileSize
      metrics.modelName = options.modelName
      elapsed = slot.base
      previous = Date()
#if os(iOS)
    idleBefore = UIApplication.shared.isIdleTimerDisabled
    if options.awake { UIApplication.shared.isIdleTimerDisabled = true }
#else
    activity = ProcessInfo.processInfo.beginActivity(
      options: options.awake ? [.userInitiated, .idleDisplaySleepDisabled] : .userInitiatedAllowingIdleSystemSleep,
      reason: "Upscaling images")

#endif
    }
    event("[\(slot.label)] Starting \(job.location.source)")
    save()

#if os(iOS)
    applyFrameGate()
    if first { submitContinuation() }
#else
    updateActivity(force: true)
#endif

    let report: @Sendable (String) -> Void = { [weak self] message in
      Task { @MainActor in self?.event("[\(slot.label)] " + message) }
    }
    let onClaimChange: @Sendable (String?) -> Void = { [weak self] workName in
      Task { @MainActor in self?.rememberClaim(job, workName) }
    }
    let frameGate = slot.gate

    // Keep the long-lived coordinator from elevating later background work.
    Task(priority: .workerCoordinator) {
      let result = await Task.detached(priority: .workerCoordinator) { () -> Result<Void, Error> in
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
          let backend = makeBackend(for: options)
          let worker = try Worker(
            storage: store,
            inputFolder: inputFolder,
            options: options,
            control: token,
            journalFolder: job.folder,
            backend: backend,
            frameGate: frameGate,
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
    guard let slot = slots.first(where: { $0.id == id }) else { return }
    let control = slot.control
    let wasCancelled = (try? result.get()) == nil && (control.request == .pause || control.request == .stop)
    let snap = control.snapshot
    slots.removeAll { $0.id == id }
    updateActivity(force: true)
    metrics = slots.first?.control.snapshot ?? snap
    elapsed = slots.first?.elapsed ?? slot.elapsed
    if !running {
      selected = id
      pendingAction = ""
#if os(iOS)
    UIApplication.shared.isIdleTimerDisabled = idleBefore
    if assertion != .invalid {
      UIApplication.shared.endBackgroundTask(assertion)
      assertion = .invalid
    }
    continuation.finish()
#else
    if let activity { ProcessInfo.processInfo.endActivity(activity) }
    activity = nil

#endif

    }
    guard let idx = library.jobs.firstIndex(where: { $0.id == id }) else { return }
    library.jobs[idx].seconds = slot.elapsed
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
        if let next = library.queued.first(where: {
          $0.state == .pending && (workerPolicy.exclusive || ($0.ane == true) == slot.ane)
        }) {
          save()
          if resourceBlock == nil { launch(next) } else { start(next.id) }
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

  func stopWorker(_ id: UUID, _ mode: StopMode) {
    slots.first(where: { $0.id == id })?.control.request = mode
    slots.first(where: { $0.id == id })?.gate.open()
    objectWillChange.send()
  }

  func stop(_ mode: StopMode) {
    guard running else { return }
    for slot in slots {
      slot.control.request = mode
      if mode == .pause || mode == .stop { slot.gate.open() }
    }
    switch mode {
    case .pause: pendingAction = "Pausing..."
    case .finishFrame: pendingAction = "Finishing image..."
    case .finishBlob: pendingAction = "Finishing batch..."
    case .stop: pendingAction = "Stopping..."
    case .none: pendingAction = ""
    }
  }

  func tick() {
    #if os(macOS)
    Task {
      let degrees = await thermals?.hottestCelsius()
      if temperature != degrees { temperature = degrees }
    }
    refreshPower()
    #endif
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
    let kerr = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
      }
    }
    if kerr == KERN_SUCCESS { memory = Int(info.resident_size) }

    if let primary = slots.first {
      elapsed = primary.elapsed
      metrics = primary.control.snapshot
      down = 0
      up = 0
      for slot in slots {
        let (d, u) = slot.control.drainTransferBytes()
        down += d
        up += u
      }
#if os(iOS)
      reportContinuation()
#endif
      updateActivity()
      if let reason = resourceBlock, slots.contains(where: { $0.control.request == .none }) {
        pausedReason = reason
        let active = slots.filter { $0.control.request == .none }
        resumeAfterResource = active.first?.id
        otherResume = active.dropFirst().first?.id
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
        start(resumeID, together: false)
        if let otherResume { start(otherResume, together: false) }
        otherResume = nil
      }
    }
  }

  private func updateActivity(force: Bool = false) {
    #if os(iOS)
    let holding = inBackground && !continuation.hasExecutionGrant
    #else
    let holding = false
    #endif
    do {
      try workerActivity.sync(slots, holding: holding, force: force)
    } catch {
      event("Live Activity unavailable — \(error.localizedDescription)")
    }
  }

  // MARK: - Scene Transitions

#if os(iOS)
  /// The scene left the foreground. Control Centre, Notification Centre and the app
  /// switcher only make the scene inactive, which does not reach this path and never
  /// interrupts processing.
  func background() {
    TaskPriority.setWorkerForeground(false)
    guard running else { return }
    inBackground = true
    save()
    applyFrameGate()
    if continuation.isActive { return }
    if assertion == .invalid {
      assertion = UIApplication.shared.beginBackgroundTask(withName: "UpscaylWorker") {
        [weak self] in
        Task { @MainActor in self?.assertionExpired() }
      }
    }
  }

  func foreground() {
    TaskPriority.setWorkerForeground(true)
    inBackground = false
    if assertion != .invalid {
      UIApplication.shared.endBackgroundTask(assertion)
      assertion = .invalid
    }
    applyFrameGate()
    if running && !continuation.isActive {
      submitContinuation()
    }
  }

  private func assertionExpired() {
    if assertion != .invalid {
      UIApplication.shared.endBackgroundTask(assertion)
      assertion = .invalid
    }
    guard running, inBackground else { return }
    applyFrameGate()
    event("Background time ended; the current image continues when the app is in the foreground")
  }

  private func continuationEnded(_ end: ContinuedProcessing.End) {
    guard running else { return }
    switch end {
    case .cancelled:
      pausedReason = "Stopped from the system progress control"
      event("Background task cancelled")
      stop(.pause)
    case .expired:
      applyFrameGate()
      if inBackground {
        event("System ended the background task; holding the current image")
      } else {
        event("System ended the background task; continuing in the foreground")
        submitContinuation()
      }
    }
  }

  /// iOS revokes GPU access in the background. Hold frame work until the app is in the
  /// foreground again unless a continuous background task keeps GPU access alive.
  private func applyFrameGate() {
    if inBackground && !continuation.hasExecutionGrant {
      for slot in slots { slot.gate.close() }
    } else {
      for slot in slots { slot.gate.open() }
    }
    updateActivity(force: true)
  }

  private func submitContinuation() {
    guard running, ContinuedProcessing.supportsBackgroundGPU else { return }
    if let failure = continuation.begin(
      title: "Upscaling images",
      subtitle: continuationSubtitle,
      completedUnits: continuationUnitsCompleted,
      totalUnits: continuationUnitsTotal)
    {
      event("Continued background processing unavailable — \(failure)")
    }
  }

  private func reportContinuation() {
    guard continuation.isActive else { return }
    continuation.update(
      completedUnits: continuationUnitsCompleted,
      totalUnits: continuationUnitsTotal,
      title: "Upscaling images",
      subtitle: continuationSubtitle)
  }

  private var continuationSubtitle: String {
    if !metrics.currentFilename.isEmpty { return metrics.currentFilename }
    if metrics.blobNumber > 0 { return "Batch \(metrics.blobNumber) · \(metrics.blobCompleted)/\(metrics.blobFrameTotal)" }
    return job?.location.source ?? "Upscaling"
  }

  /// Progress is counted in thousandths of a frame so it advances inside a long frame.
  private var continuationUnitsTotal: Int64 {
    Int64(max(metrics.totalInScope, metrics.completed, 1)) * 1000
  }

  private var continuationUnitsCompleted: Int64 {
    let frames = Int64(max(0, metrics.completed)) * 1000
    let within = Int64(max(0, min(1, metrics.frameProgress)) * 1000)
    return min(frames + within, continuationUnitsTotal)
  }
#endif

  func pressure() {
    event("Memory warning received (\(bytes(memory)))")
    #if os(iOS)
    CoreMLInferenceBackend.memoryWarning()
    if running, pendingAction.isEmpty, os_proc_available_memory() < 128 << 20 {
      pausedReason = "Paused for low memory"
      stop(.pause)
    }
    #endif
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
