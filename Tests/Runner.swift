import Foundation

// Fault-injecting Storage wrapper for testing interrupted transfers, network disconnects, and low disk.
final class FaultyStorage: Storage, @unchecked Sendable {
  let inner: Storage
  var isDisposableTest: Bool { inner.isDisposableTest }
  var distributed: Bool { inner.distributed }
  var retryTransient: Bool { inner.retryTransient }

  var failWriteFromFileAfter: Int?
  var failMoveToPathPrefix: String?
  var failMoveWithErrno: Int32 = EIO
  var simulatedAvailableBytes: Int64?
  private let lock = NSLock()
  private var writeCount = 0

  init(_ inner: Storage) {
    self.inner = inner
  }

  func list(_ path: String) throws -> [Entry] { try inner.list(path) }
  func info(_ path: String) throws -> Entry? { try inner.info(path) }
  func mkdir(_ path: String) throws { try inner.mkdir(path) }
  func remove(_ path: String, directory: Bool) throws { try inner.remove(path, directory: directory) }
  func read(_ path: String, size: Int) throws -> Data { try inner.read(path, size: size) }
  func write(_ path: String, data: Data) throws { try inner.write(path, data: data) }
  func readToFile(_ path: String, size: Int, destination: URL) throws {
    try inner.readToFile(path, size: size, destination: destination)
  }

  func writeFromFile(_ path: String, source: URL) throws {
    let n = lock.withLock { () -> Int in
      writeCount += 1
      return writeCount
    }
    if let limit = failWriteFromFileAfter, n >= limit {
      // Simulate partial write by writing only 8 bytes before failing
      try? inner.write(path, data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
      throw IOFailure(code: ECONNRESET, path: path)
    }
    try inner.writeFromFile(path, source: source)
  }

  func move(_ from: String, _ to: String, replace: Bool) throws {
    if let prefix = failMoveToPathPrefix, to.contains(prefix) {
      throw IOFailure(code: failMoveWithErrno, path: to)
    }
    try inner.move(from, to, replace: replace)
  }

  func availableBytes(_ path: String) -> Int64? {
    simulatedAvailableBytes ?? inner.availableBytes(path)
  }
}

let validSmallPNG = Data(
  base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAADklEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
)!

func check(_ condition: Bool, _ message: String) throws {
  if !condition { throw Failure("Assertion failed: \(message)") }
}

func makeTempDir(_ name: String) throws -> URL {
  let url = FileManager.default.temporaryDirectory
    .appendingPathComponent("aus-test-\(name)-\(UUID().uuidString)", isDirectory: true)
  try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

func testMockGuardrail() async throws {
  let tmp = try makeTempDir("guardrail")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let prodDisk = Disk(tmp, distributed: true, isDisposableTest: false)
  try prodDisk.mkdir("input")
  let worker = try Worker(
    storage: prodDisk,
    inputFolder: "input",
    options: Options(),
    control: Control(),
    journalFolder: tmp.appendingPathComponent("journal"),
    backend: MockInferenceBackend())
  var failed = false
  do {
    try await worker.run()
  } catch {
    failed = true
  }
  try check(failed, "MockInferenceBackend must refuse to run on non-disposable storage")
}

func testLooseImageWorkflow() async throws {
  let tmp = try makeTempDir("workflow")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let store = Disk(tmp, distributed: true, isDisposableTest: true)
  try store.mkdir("ep01")
  try store.mkdir("ep01/blob_001")
  try store.write("ep01/blob_001/ignored.png", data: validSmallPNG)
  try store.write("ep01/blob_001/frame_001.png", data: validSmallPNG)
  for i in 1...5 {
    try store.write("ep01/frame_\(String(format: "%03d", i)).png", data: validSmallPNG)
  }
  var opts = Options()
  opts.blobSize = 2
  opts.scale = 2
  let control = Control()
  let worker = try Worker(
    storage: store,
    inputFolder: "ep01",
    options: opts,
    control: control,
    journalFolder: tmp.appendingPathComponent("journal"),
    backend: MockInferenceBackend(processingDuration: 0.005))
  try await worker.run()

  let outs = try store.list("ep01 upscayl").filter(\.isPNG)
  let done = try store.list("ep01/done").filter(\.isPNG)
  try check(outs.count == 5, "Expected 5 upscaled PNGs, got \(outs.count)")
  try check(done.count == 5, "Expected 5 archived sources in done/, got \(done.count)")
  try check(try store.list("ep01/blob_001").count == 2, "Old input directories must stay untouched")
  try check(control.snapshot.completed == 5, "Expected completed count 5")
  try store.write("ep01 upscayl/.aus-tmp-hidden.png", data: validSmallPNG)
  let existing = try Worker(
    storage: store, inputFolder: "ep01", options: opts, control: Control(),
    journalFolder: tmp.appendingPathComponent("another-journal"),
    backend: MockInferenceBackend(processingDuration: 0.005))
  try await existing.run()
  let progress = existing.control.snapshot
  try check(progress.completed == 0 && progress.publishedPNGs == 5 && progress.sourceTotal == 5,
    "Count existing outputs and archived originals, excluding temporary uploads")
}

func testIndependentBatchSizes(_ store: Storage) async throws {
  let tmp = try makeTempDir("bounded")
  defer { try? FileManager.default.removeItem(at: tmp) }
  try store.mkdir("bounded")
  for i in 0..<9 { try store.write("bounded/f\(i).png", data: validSmallPNG) }
  let gate = FrameGate()
  gate.close()
  defer { gate.open() }
  func makeWorker(_ size: Int) throws -> Worker {
    var opts = Options()
    opts.worker = "Worker \(size)"
    opts.blobSize = size
    let c = Control()
    return try Worker(storage: store, inputFolder: "bounded", options: opts, control: c,
      journalFolder: tmp.appendingPathComponent("worker-\(size)"),
      backend: MockInferenceBackend(processingDuration: 0.02),
      frameGate: gate)
  }
  let small = try makeWorker(2), large = try makeWorker(4)
  async let first: Void = small.run()
  async let second: Void = large.run()
  // Stop both at their first GPU call and inspect the share before either finishes.
  for _ in 0..<250 {
    if !small.control.snapshot.currentFilename.isEmpty && !large.control.snapshot.currentFilename.isEmpty { break }
    try await Task.sleep(nanoseconds: 40_000_000)
  }
  let during = try? store.list("bounded")
  small.control.request = .finishBlob
  large.control.request = .finishBlob
  gate.open()
  _ = try await (first, second)
  let entries = during ?? []
  try check(Set(entries.compactMap { Worker.claimDetails($0.name)?.worker }) == ["Worker 2", "Worker 4"], "Named claims")
  try check(Entry.sortedImages(entries).count == 3 && entries.filter { Worker.isWorkDirectory($0.name) }.count == 2
    && !entries.contains { $0.name.hasPrefix("blob") }, "Only the two active batches may be reserved")
  try check(small.control.snapshot.completed == 2 && large.control.snapshot.completed == 4,
    "Each worker must take exactly one batch of its own size")
  try check(small.control.snapshot.sourceTotal == 9 && large.control.snapshot.sourceTotal == 9,
    "Progress must include loose files")
  let left = try store.list("bounded")
  try check(Entry.sortedImages(left).count == 3, "Unclaimed images must remain loose")
  try check(left.allSatisfy { $0.isSupportedImage || $0.name == "done" }, "Unexpected second reservation")
  try check(try store.list("bounded upscayl").filter(\.isPNG).count == 6, "Finish must publish before stopping")
  try check(try store.list("bounded/done").filter(\.isPNG).count == 6, "Finish must archive each input once")
  let old = "aus_20261227104743367 Original Mac"
  try check(Worker.claimDetails(old)?.time == "2026-12-27 10:47:43.367", "Claim milliseconds")
  try check(Worker.claimLabel(old) == "Original Mac\nLast claimed 2026-12-27 10:47:43.367",
    "Takeover label")
  try store.mkdir("bounded/" + old)
  let file = Entry.sortedImages(left)[0].name
  try store.move("bounded/" + file, "bounded/" + old + "/" + file, replace: false)
  var opts = Options()
  opts.worker = "Replacement Mac"
  let tail = try Worker(storage: store, inputFolder: "bounded", options: opts, control: Control(),
    journalFolder: tmp.appendingPathComponent("takeover"), backend: MockInferenceBackend(),
    adoptionWorkName: old, onClaimChange: { name in
      if let name { precondition(Worker.claimDetails(name)?.worker == "Replacement Mac") }
    })
  try await tail.run()
  try check(tail.control.snapshot.completed == 3, "Last batch should take only the remainder")
  try check(try store.list("bounded upscayl").filter(\.isPNG).count == 9, "Missing output")
}

func testTwoWorkersCompeting() async throws {
  let tmp = try makeTempDir("race")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let store = Disk(tmp, distributed: true, isDisposableTest: true)
  try store.mkdir("show")
  // Simulate a stale child name after another worker renamed the parent.
  do {
    _ = try store.info("show/blob_missing/frame.png")
    throw Failure("Expected a rescan signal for a vanished batch")
  } catch let error as IOFailure where error.code == ENOENT {}
  for b in 1...4 {
    for f in 1...3 {
      try store.write("show/img_\(b)_\(f).png", data: validSmallPNG)
    }
  }

  let opts = Options()
  let c1 = Control()
  let c2 = Control()
  let w1 = try Worker(
    storage: store,
    inputFolder: "show",
    options: opts,
    control: c1,
    journalFolder: tmp.appendingPathComponent("j1"),
    backend: MockInferenceBackend(processingDuration: 0.01))
  let w2 = try Worker(
    storage: store,
    inputFolder: "show",
    options: opts,
    control: c2,
    journalFolder: tmp.appendingPathComponent("j2"),
    backend: MockInferenceBackend(processingDuration: 0.01))

  try await withThrowingTaskGroup(of: Void.self) { group in
    group.addTask { try await w1.run() }
    group.addTask { try await w2.run() }
    try await group.waitForAll()
  }
  try check(c1.snapshot.sourceTotal == 12 && c2.snapshot.sourceTotal == 12,
    "Both workers should retain the full source total")

  let outs = try store.list("show upscayl").filter(\.isPNG)
  let done = try store.list("show/done").filter(\.isPNG)
  try check(outs.count == 12, "Expected 12 outputs total, got \(outs.count)")
  try check(done.count == 12, "Expected 12 done sources total, got \(done.count)")
  try check(
    c1.snapshot.completed + c2.snapshot.completed == 12,
    "Expected combined completed == 12, got \(c1.snapshot.completed) + \(c2.snapshot.completed)")
}

func testDuplicateAndExistingAndPartialPNGs() async throws {
  let tmp = try makeTempDir("dups")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let store = Disk(tmp, distributed: true, isDisposableTest: true)

  // 1. Duplicate case-insensitive filename in loose inputs
  try store.mkdir("dup")
  try store.write("dup/Frame.png", data: validSmallPNG)
  try store.write("dup/frame.JPG", data: validSmallPNG)
  let wDup = try Worker(
    storage: store,
    inputFolder: "dup",
    options: Options(),
    control: Control(),
    journalFolder: tmp.appendingPathComponent("jdup"),
    backend: MockInferenceBackend())
  var caughtDup = false
  do { try await wDup.run() } catch { caughtDup = true }
  try check(caughtDup, "Expected duplicate case-insensitive filename error")

  // 2. Partial/corrupt PNG detection
  let badFile = tmp.appendingPathComponent("bad.png")
  try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00]).write(to: badFile)
  var caughtCorrupt = false
  do { try ImageValidator.validateLocalFile(badFile, requirePNG: true) } catch { caughtCorrupt = true }
  try check(caughtCorrupt, "Expected truncated PNG to be rejected")

  // 3. Existing output is preserved without overwriting
  try store.mkdir("existing")
  try store.mkdir("existing upscayl")
  try store.write("existing/a.png", data: validSmallPNG)
  try store.write("existing upscayl/a.png", data: validSmallPNG)
  let wExist = try Worker(
    storage: store,
    inputFolder: "existing",
    options: Options(),
    control: Control(),
    journalFolder: tmp.appendingPathComponent("jexist"),
    backend: MockInferenceBackend())
  try await wExist.run()
  let existingOut = try store.read("existing upscayl/a.png", size: validSmallPNG.count)
  try check(existingOut == validSmallPNG, "Existing output must be preserved untouched")
  try check(try store.info("existing/done/a.png") != nil, "Source should be archived to done/")
}

func testInterruptedTransferAndRestartRecovery() async throws {
  let tmp = try makeTempDir("recovery")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let disk = Disk(tmp, distributed: true, isDisposableTest: true)
  try disk.mkdir("rec")
  try disk.write("rec/f1.png", data: validSmallPNG)
  try disk.write("rec/f2.png", data: validSmallPNG)

  let faulty = FaultyStorage(disk)
  faulty.failWriteFromFileAfter = 2 // Fail on 2nd frame upload with ECONNRESET

  let journalDir = tmp.appendingPathComponent("jrec")
  let w1 = try Worker(
    storage: faulty,
    inputFolder: "rec",
    options: Options(),
    control: Control(),
    journalFolder: journalDir,
    backend: MockInferenceBackend(processingDuration: 0.005),
    syncRetryLimit: 1)

  var failed = false
  do { try await w1.run() } catch { failed = true }
  try check(failed, "Expected simulated upload disconnect on frame 2")

  // Verify journal kept active claim and 1 completed frame
  let j = try Journal.load(from: journalDir)
  try check(j.claim != nil, "Journal must retain active claim after disconnect")
  try check(j.completedCount == 1, "Journal must record 1 completed frame before disconnect")

  // Restart with healthy storage; should reconcile and finish f2 without reprocessing f1
  let w2 = try Worker(
    storage: disk,
    inputFolder: "rec",
    options: Options(),
    control: Control(),
    journalFolder: journalDir,
    backend: MockInferenceBackend(processingDuration: 0.005))
  try await w2.run()
  let progress = w2.control.snapshot
  try check(progress.sourceTotal == 2 && progress.publishedPNGs == 2, "Folder progress after resume")

  let outs = try disk.list("rec upscayl").filter(\.isPNG)
  let done = try disk.list("rec/done").filter(\.isPNG)
  try check(outs.count == 2 && done.count == 2, "Recovery should finish remaining frame")
}

func testTemporaryDisconnectAndPrefetchRecovery() async throws {
  final class TemporaryDisconnectStorage: Storage, @unchecked Sendable {
    let inner: Storage
    var isDisposableTest: Bool { inner.isDisposableTest }
    var distributed: Bool { inner.distributed }
    var retryTransient: Bool { inner.retryTransient }
    private let lock = NSLock()
    var disconnected = false

    init(_ inner: Storage) { self.inner = inner }
    private func checkConnected(_ path: String) throws {
      if lock.withLock({ disconnected }) {
        throw IOFailure(code: ECONNRESET, path: path)
      }
    }
    func setDisconnected(_ value: Bool) { lock.withLock { disconnected = value } }
    func list(_ path: String) throws -> [Entry] { try checkConnected(path); return try inner.list(path) }
    func info(_ path: String) throws -> Entry? { try checkConnected(path); return try inner.info(path) }
    func mkdir(_ path: String) throws { try checkConnected(path); try inner.mkdir(path) }
    func move(_ from: String, _ to: String, replace: Bool) throws {
      try checkConnected(to); try inner.move(from, to, replace: replace)
    }
    func remove(_ path: String, directory: Bool) throws {
      try checkConnected(path); try inner.remove(path, directory: directory)
    }
    func read(_ path: String, size: Int) throws -> Data {
      try checkConnected(path); return try inner.read(path, size: size)
    }
    func write(_ path: String, data: Data) throws {
      try checkConnected(path); try inner.write(path, data: data)
    }
    func readToFile(_ path: String, size: Int, destination: URL) throws {
      try checkConnected(path); try inner.readToFile(path, size: size, destination: destination)
    }
    func writeFromFile(_ path: String, source: URL) throws {
      try checkConnected(path); try inner.writeFromFile(path, source: source)
    }
  }

  let tmp = try makeTempDir("tempdisconnect")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let disk = Disk(tmp, distributed: true, isDisposableTest: true)
  try disk.mkdir("show")
  for b in 1...2 {
    for f in 1...2 {
      try disk.write("show/f_\(b)_\(f).png", data: validSmallPNG)
    }
  }

  let flaky = TemporaryDisconnectStorage(disk)
  let worker = try Worker(
    storage: flaky,
    inputFolder: "show",
    options: Options(),
    control: Control(),
    journalFolder: tmp.appendingPathComponent("jtemp"),
    backend: MockInferenceBackend(processingDuration: 0.05))

  let disconnectTask = Task {
    for _ in 0..<500 {
      if !worker.control.snapshot.currentFilename.isEmpty { break }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    flaky.setDisconnected(true)
    try await Task.sleep(nanoseconds: 1_500_000_000)
    flaky.setDisconnected(false)
  }

  try await worker.run()
  _ = try await disconnectTask.value

  let outs = try disk.list("show upscayl").filter(\.isPNG)
  let done = try disk.list("show/done").filter(\.isPNG)
  try check(outs.count == 4, "Expected 4 outputs after temporary disconnect, got \(outs.count)")
  try check(done.count == 4, "Expected 4 archived sources after temporary disconnect, got \(done.count)")
}

func testSplitWaitAndCopyOnlyGuard() async throws {
  let tmp = try makeTempDir("splitWait")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let disk = Disk(tmp, distributed: true, isDisposableTest: true)
  try disk.mkdir("frames")
  try disk.write("frames/a.png", data: validSmallPNG)
  let c = Control()
  func make(_ store: Disk) throws -> Worker {
    try Worker(storage: store, inputFolder: "frames", options: Options(), control: c,
      journalFolder: tmp.appendingPathComponent("state"),
      backend: MockInferenceBackend(processingDuration: 0.01))
  }
  do {
    try await make(Disk(tmp, isDisposableTest: true)).run()
    throw Failure("Copy-only job was accepted")
  } catch let error as Failure {
    try check(error.localizedDescription.contains("cannot safely move"), "Wrong preflight failure")
  }
  try check(try disk.info("frames/.aus-split") == nil, "Copy-only job created a lock")
  try disk.mkdir("frames/.aus-split")
  let worker = try make(disk)
  let task = Task { try await worker.run() }
  for _ in 0..<50 {
    if c.snapshot.status.contains(".aus-split") { break }
    try await Task.sleep(nanoseconds: 20_000_000)
  }
  let waiting = c.snapshot.status
  c.request = .stop
  _ = try? await task.value
  try check(waiting.contains(".aus-split"), "Missing lock status")
  try check(try disk.info("frames/.aus-split") != nil, "Removed another worker's lock")
}

func testSafeCancellationReleasesBatch() async throws {
  let tmp = try makeTempDir("cancel")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let store = Disk(tmp, distributed: true, isDisposableTest: true)
  try store.mkdir("can")
  for i in 1...4 {
    try store.write("can/f\(i).png", data: validSmallPNG)
  }

  let control = Control()
  let backend = MockInferenceBackend(processingDuration: 0.2)
  let worker = try Worker(
    storage: store,
    inputFolder: "can",
    options: Options(),
    control: control,
    journalFolder: tmp.appendingPathComponent("jcan"),
    backend: backend)

  let task = Task { try await worker.run() }
  for _ in 0..<300 {
    if !control.snapshot.currentFilename.isEmpty { break }
    try await Task.sleep(nanoseconds: 10_000_000)
  }
  try check(!control.snapshot.currentFilename.isEmpty, "Expected an active claim")
  control.request = .stop
  _ = try? await task.value

  let loose = Entry.sortedImages(try store.list("can"))
  let workDirs = try store.list("can").filter { Worker.isWorkDirectory($0.name) }
  try check(loose.count == 4 && workDirs.isEmpty, "Stop must return loose inputs")
}

func testSMB2Loopback() async throws {
  var server = Server()
  server.name = "Loopback"
  server.host = "127.0.0.1"
  server.port = 15445
  server.share = "frames"
  server.guest = true
  server.sign = false

  let net = Network(server, Credentials(), timeoutSeconds: 10, maxRetryAttempts: 1, isDisposableTest: true)
  net.report = { print("NET:", $0) }
  let shares = try net.shares()
  try check(shares.contains { $0.caseInsensitiveCompare("frames") == .orderedSame }, "Expected 'frames' share from loopback server, got \(shares)")

  try await testIndependentBatchSizes(net)
  try net.mkdir("smb_job")
  try net.write("smb_job/空 01.png", data: validSmallPNG)
  try net.write("smb_job/frame 02.png", data: validSmallPNG)

  let worker = try Worker(
    storage: net,
    inputFolder: "smb_job",
    options: Options(),
    control: Control(),
    journalFolder: try makeTempDir("jsmb"),
    backend: MockInferenceBackend(processingDuration: 0.005))
  try await worker.run()

  let outs = try net.list("smb_job upscayl").filter(\.isPNG)
  let done = try net.list("smb_job/done").filter(\.isPNG)
  try check(outs.count == 2, "SMB loopback expected 2 outputs, got \(outs.count)")
  try check(done.count == 2, "SMB loopback expected 2 done files, got \(done.count)")
}

/// Wraps the mock backend and simulates iOS revoking GPU access mid-frame, the way it does
/// when the app moves to the background.
final class FrameRevokingBackend: InferenceBackend, @unchecked Sendable {
  let isMock = true
  let gate: FrameGate
  private let inner = MockInferenceBackend(processingDuration: 0.01)
  private let lock = NSLock()
  private var attempts = 0
  private var prepares = 0

  init(gate: FrameGate) {
    self.gate = gate
  }

  var prepareCount: Int { lock.withLock { prepares } }

  func prepare(configuration: InferenceConfiguration) async throws -> InferenceEngineInfo {
    lock.withLock { prepares += 1 }
    return try await inner.prepare(configuration: configuration)
  }

  func upscale(
    input: URL,
    output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult {
    let attempt = lock.withLock { () -> Int in
      attempts += 1
      return attempts
    }
    if gate.isClosed {
      throw Failure("GPU access is revoked while the app is in the background")
    }
    if attempt == 2 {
      gate.close()
      throw Failure("GPU access was revoked while the app was in the background")
    }
    return try await inner.upscale(input: input, output: output, progress: progress)
  }

  nonisolated func cancel() {
    inner.cancel()
  }

  func shutdown() async {
    await inner.shutdown()
  }
}

func testFrameGateHoldsAndReleases() async throws {
  let gate = FrameGate()
  try check(!gate.isClosed, "Gate must start open")
  gate.close()
  let closed = gate.closureGeneration
  gate.close()
  try check(gate.closureGeneration == closed, "Closing twice must count once")

  let waiting = Task { () -> Bool in
    await gate.waitUntilOpen()
    return true
  }
  try await Task.sleep(nanoseconds: 20_000_000)
  try check(!waiting.isCancelled, "Waiting work must stay suspended while the gate is closed")
  gate.open()
  let resumed = await waiting.value
  try check(resumed, "Waiting work must resume when the gate opens")
  try check(!gate.isClosed, "Gate must be open after release")

  gate.close()
  try check(gate.closureGeneration == closed + 1, "A later closure must count again")
  gate.open()
}

func testFrameRetriesAfterBackgroundGPURevocation() async throws {
  let tmp = try makeTempDir("gpurevoked")
  defer { try? FileManager.default.removeItem(at: tmp) }
  let store = Disk(tmp, distributed: true, isDisposableTest: true)
  try store.mkdir("gpu")
  for i in 1...3 {
    try store.write("gpu/f\(i).png", data: validSmallPNG)
  }

  let gate = FrameGate()
  let backend = FrameRevokingBackend(gate: gate)
  let control = Control()
  let worker = try Worker(
    storage: store,
    inputFolder: "gpu",
    options: Options(),
    control: control,
    journalFolder: tmp.appendingPathComponent("jgpu"),
    backend: backend,
    frameGate: gate)

  let run = Task { try await worker.run() }
  var waited = 0
  while !gate.isClosed && waited < 300 {
    try await Task.sleep(nanoseconds: 10_000_000)
    waited += 1
  }
  try check(gate.isClosed, "Expected the backend to revoke GPU access mid-frame")

  let completedWhileClosed = control.snapshot.completed
  try await Task.sleep(nanoseconds: 150_000_000)
  try check(
    control.snapshot.completed == completedWhileClosed,
    "The worker must hold frame work while GPU access is revoked")
  gate.open()
  try await run.value

  try check(control.snapshot.completed == 3, "Expected 3 completed frames, got \(control.snapshot.completed)")
  let outs = try store.list("gpu upscayl").filter(\.isPNG)
  try check(outs.count == 3, "Expected 3 published outputs after the retry, got \(outs.count)")
  let done = try store.list("gpu/done").filter(\.isPNG)
  try check(done.count == 3, "Expected 3 archived sources after the retry, got \(done.count)")
  try check(backend.prepareCount >= 2, "The revoked backend must be rebuilt before the retry")
}

func testResizeAndRates() throws {
  var o = Options()
  try check(o.outputPreset == .double, "Legacy scale")
  try check(OutputPreset.allCases == [.double, .native, .width, .height, .both], "Output choices")
  let box = OutputSize(width: 3840, height: 2160)
  o.outputPreset = .width
  o.target?.width = 1500
  try check(try o.target!.resolve(1000,2000) == (1500,3000), "Width ignores height")
  o.outputPreset = .height
  o.target?.height = 1001
  try check(try o.target!.resolve(2000,1000) == (2002,1001), "Height ignores width")
  let restored = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(o))
  try check(restored.outputPreset == .height, "Single-axis settings lost")
  o.outputPreset = .both
  try check(try o.target!.resolve(1000,1000) == (1500,1001), "Exact custom dimensions")
  try check(try box.resolve(2560,1440) == (3840,2160), "1440p to 4K")
  try check(try box.resolve(1440,2560) == (3840,2160), "Exact custom size on portrait input")
  o.outputPreset = .both
  o.target = OutputSize(width: 1051,height:723)
  let saved = try JSONDecoder().decode(Options.self,from:JSONEncoder().encode(o))
  try check(saved.outputPreset == .both && saved.target == o.target, "Custom dimensions not retained")
  try check(try saved.target!.resolve(600,400) == (1051,723), "Exact dimensions")
  var rejected = false
  do { _ = try box.resolve(320,200) } catch { rejected = true }
  try check(rejected, "Exceeded native resolution")
  o.outputPreset = .native
  try check(o.target == nil && o.scale == 4, "4x must reset custom size")
  for width in [641, 3840, 5120, 7219, 10240] {
    var coverage = [Float](repeating: 0, count: width)
    for start in [0,480,960,1440,1920,2048] {
      let axis = LanczosAxis(input:10240,output:width,start:start*4,length:2048)
      for s in axis.samples {
        try check(s.first >= 0 && s.first+s.weights.count <= 2048, "Filter exceeds tile")
        try check(abs(s.weights.reduce(0,+)-1) < 0.00001, "Filter changed brightness")
        coverage[s.index] += s.blend
      }
    }
    try check(coverage.allSatisfy { $0 > 0 }, "Gap at tile boundary")
  }
  let result = InferenceResult(width: 3840,height:2160,elapsedSeconds:1)
  var metrics = Metrics()
  metrics.finishFrame(elapsed: 5,result: result)
  metrics.frameProgress = 0.9
  try check(metrics.secondsPerFrame == 5 && metrics.framesPerHour == 720, "Partial frame affected rate")
  metrics.finishFrame(elapsed: 12,result: result)
  try check(metrics.secondsPerFrame == 6 && metrics.framesPerHour == 600, "Frame did not update rate")
}

@main struct Runner {
  static func main() async {
    let args = CommandLine.arguments
    do {
      if args.contains("smb") {
        try await testSMB2Loopback()
        print("PASS SMB2 loopback tests")
      } else {
        if #available(macOS 15, iOS 18, *) {
          var options = Options()
          let oldQueue = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(options))
          try check(oldQueue.newJobMode == "Both" && oldQueue.usesCoreMLGPU
            && oldQueue.npuModel == "anime_6B", "Unexpected defaults for missing worker settings")
          options.workerMode = "GPU"
          options.gpuCoreML = false
          options.aneModel = "animevideo"
          let saved = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(options))
          try check(saved.newJobMode == "GPU" && !saved.usesCoreMLGPU
            && saved.npuModel == "animevideo", "Explicit worker settings were lost")
          var split = oldQueue
          split.npuModel = "general"
          try check(split.gpuModel == .coreML("anime_6B"), "Changing NPU changed legacy GPU")
          split.gpuModel = .coreML("x4plus")
          split.tileSize = 128
          split.aneBatchSize = 7
          let restored = try JSONDecoder().decode(Options.self, from: JSONEncoder().encode(split))
          let gpu = restored.configuredForWorker(ane: false)
          let npu = restored.configuredForWorker(ane: true)
          try check(gpu.modelName == "x4plus" && gpu.device == .gpu && gpu.tileSize == 512,
            "Core ML GPU routing")
          try check(npu.modelName == "general" && npu.device == .neuralEngine && npu.blobSize == 7,
            "NPU routing")
          split.gpuModel = .moltenVK("remacri-4x")
          let vk = split.configuredForWorker(ane: false)
          try check(!vk.usesCoreMLGPU && vk.device == .gpu && vk.modelName == "remacri-4x"
            && vk.tileSize == 128 && split.configuredForWorker(ane: true).modelName == "general",
            "MoltenVK routing changed NPU settings")
          print("PASS independent GPU and NPU models, legacy settings and persistence")

        }
        try testResizeAndRates()
        try await testSplitWaitAndCopyOnlyGuard()
        try await testMockGuardrail()
        try await testLooseImageWorkflow()
        let batchRoot = try makeTempDir("batchRoot")
        defer { try? FileManager.default.removeItem(at: batchRoot) }
        try await testIndependentBatchSizes(Disk(batchRoot, distributed: true, isDisposableTest: true))
        try await testTwoWorkersCompeting()
        try await testDuplicateAndExistingAndPartialPNGs()
        try await testInterruptedTransferAndRestartRecovery()
        try await testTemporaryDisconnectAndPrefetchRecovery()
        try await testSafeCancellationReleasesBatch()
        try await testFrameGateHoldsAndReleases()
        try await testFrameRetriesAfterBackgroundGPURevocation()
        print("PASS all core protocol, race, recovery, and cancellation tests")
      }
    } catch {
      fputs("FAIL: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}
