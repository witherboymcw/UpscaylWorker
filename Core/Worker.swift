import Foundation

final class Worker: @unchecked Sendable {
  static let splitLockName = ".aus-split"
  static let workPrefix = ".aus-work-"
  static let minLocalFreeBytes: Int64 = 64 * 1024 * 1024

  let storage: Storage
  let inputFolder: String
  let outputFolder: String
  let options: Options
  let control: Control
  let journalFolder: URL
  let backend: InferenceBackend
  let frameGate: FrameGate?
  let adoptionWorkName: String?
  let syncRetryLimit: Int?
  let report: @Sendable (String) -> Void
  let onClaimChange: @Sendable (String?) -> Void

  private var journal: Journal
  private let journalLock = NSLock()
  private let tempRoot: URL

  init(
    storage: Storage,
    inputFolder: String,
    outputFolder: String? = nil,
    options: Options,
    control: Control,
    journalFolder: URL,
    backend: InferenceBackend,
    frameGate: FrameGate? = nil,
    adoptionWorkName: String? = nil,
    tempRoot: URL? = nil,
    syncRetryLimit: Int? = nil,
    report: @escaping @Sendable (String) -> Void = { _ in },
    onClaimChange: @escaping @Sendable (String?) -> Void = { _ in }
  ) throws {
    self.storage = storage
    self.inputFolder = try checked(inputFolder, smb: storage is Network)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let defaultOut = self.inputFolder.isEmpty ? "upscayl" : self.inputFolder + " upscayl"
    self.outputFolder = try checked(outputFolder ?? defaultOut, smb: storage is Network)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    self.options = options
    self.control = control
    self.journalFolder = journalFolder
    self.backend = backend
    self.frameGate = frameGate
    self.adoptionWorkName = adoptionWorkName
    self.syncRetryLimit = syncRetryLimit
    self.tempRoot = (tempRoot ?? FileManager.default.temporaryDirectory)
      .appendingPathComponent("aus-worker-\(UUID().uuidString)", isDirectory: true)
    self.report = report
    self.onClaimChange = onClaimChange
    self.journal = try Journal.load(from: journalFolder)
    control.activeBackend = backend
  }

  private var donePath: String { join(inputFolder, "done") }
  private var splitPath: String { join(inputFolder, Self.splitLockName) }

  static func isWorkDirectory(_ name: String) -> Bool {
    name.hasPrefix(workPrefix)
  }

  static func isBlobDirectory(_ entry: Entry) -> Bool {
    entry.kind == .directory && entry.name.hasPrefix("blob")
  }

  static func numberedBlob(_ name: String) -> Int? {
    guard let idx = name.lastIndex(of: "_") else { return nil }
    let prefix = String(name[..<idx])
    let suffix = String(name[name.index(after: idx)...])
    guard prefix.hasPrefix("blob"), !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else {
      return nil
    }
    return Int(suffix)
  }

  static func validInputName(_ name: String) -> Bool {
    guard !name.hasPrefix(".") else { return false }
    let ext = "." + (name as NSString).pathExtension.lowercased()
    return Entry.supportedExtensions.contains(ext)
  }

  func run() async throws {
    if backend.isMock && !storage.isDisposableTest {
      throw Failure("Mock inference backend cannot run on non-disposable production workloads.")
    }

    try validatePaths()
    try ensureLocalFreeSpace()
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: tempRoot)
    }

    control.updateMetrics {
      $0.status = "Preparing engine"
      $0.scale = options.scale
      $0.tileSize = options.tileSize
      $0.modelName = options.modelName
      $0.completed = journal.completedCount
      $0.skipped = journal.skippedCount
      $0.failed = journal.failedCount
    }

    let engineInfo = try await backend.prepare(configuration: options.inferenceConfiguration)
    control.updateMetrics {
      $0.backendName = engineInfo.backend
      $0.deviceName = engineInfo.deviceName
      $0.modelName = engineInfo.modelName
      $0.supportsGPU = engineInfo.supportsGPU
      $0.supportsCPU = engineInfo.supportsCPU
      $0.status = "Checking recovery"
    }

    defer {
      Task { await backend.shutdown() }
    }

    try await reconcileActiveClaim()

    if control.request == .pause || control.request == .stop {
      return
    }

    // If a claim was resumed via journal or explicit adoption, finish it first.
    var resumedClaim: (blobName: String, workName: String)?
    if let activeClaim = journal.claim, activeClaim.state == .claimed {
      resumedClaim = (activeClaim.blobName, activeClaim.workName)
    }

    try recoverProcessed()
    let blobs = try await pendingBlobs()
    try initializeFolderProgress()
    defer { refreshPublishedCount() }
    if blobs.isEmpty && resumedClaim == nil {
      let rootEntries = try storage.list(inputFolder)
      let hasDoneOrWork = rootEntries.contains {
        ($0.kind == .directory && $0.name == "done") || ($0.kind == .directory && Self.isWorkDirectory($0.name))
      }
      if hasDoneOrWork {
        report("No blobs left to process.")
        control.updateMetrics { $0.status = "Completed" }
        return
      }
      throw Failure("No images or blobs found in \(inputFolder)")
    }

    if !blobs.isEmpty {
      try checkNames(blobs: blobs)
    }

    var blobFiles = [[Entry]]()
    for blob in blobs {
      do {
        let entries = try storage.list(join(inputFolder, blob.name))
        blobFiles.append(Entry.sortedImages(entries))
      } catch let err as IOFailure where err.code == ENOENT {
        blobFiles.append([])
      }
    }

    let pictureTotal = blobFiles.reduce(0) { $0 + $1.count }
    let blobNumbers = blobs.map { Self.numberedBlob($0.name) }
    let blobTotal: Int
    if !blobs.isEmpty && blobNumbers.allSatisfy({ $0 != nil }) {
      blobTotal = blobNumbers.compactMap { $0 }.max() ?? blobs.count
    } else {
      blobTotal = max(blobs.count, resumedClaim == nil ? 0 : 1)
    }

    try storage.ensure(outputFolder)
    try storage.ensure(donePath)

    control.updateMetrics {
      $0.totalInScope = pictureTotal
      $0.remaining = pictureTotal
      $0.blobTotal = blobTotal
      $0.status = "Running"
    }

    let queuedBlobs = blobs.enumerated().map { (index, blob) in
      (blobName: blob.name, blobNumber: blobNumbers[index] ?? (index + 1), expectedCount: blobFiles[index].count)
    }

    let sync = SyncCoordinator(
      worker: self,
      resumedClaim: resumedClaim,
      pendingBlobs: queuedBlobs,
      syncRetryLimit: syncRetryLimit)
    sync.start()

    var currentJob: PreparedBlob?
    var sessionCompleted = 0
    do {
      while control.request == .none {
        guard let job = try await sync.takeNextJob() else { break }
        currentJob = job

        journalLock.withLock {
          journal.claim = ActiveClaimRecord(
            blobName: job.blobName,
            workName: job.workName,
            state: .claimed,
            stagingDir: nil,
            updatedAt: Date())
          try? journal.save(to: journalFolder)
        }
        onClaimChange(job.workName)

        let processedInBlob = try await processPreparedBlob(
          job,
          sync: sync,
          blobTotal: blobTotal,
          pictureTotal: pictureTotal,
          completedBefore: sessionCompleted)
        sessionCompleted += processedInBlob
        currentJob = nil

        if control.request == .finishBlob || control.request == .finishFrame
          || control.request == .stop || control.request == .pause
        {
          break
        }
      }

      if control.request == .none {
        try await sync.waitUntilSynced()
      }
    } catch {
      sync.stop()
      await sync.waitForExit()
      if let job = currentJob {
        if let dir = job.localInputDir { try? FileManager.default.removeItem(at: dir) }
        if error is CancellationError || control.request == .stop {
          try? releaseClaimIfSafe(blobName: job.blobName, workName: job.workName)
        }
      }
      sync.cleanupUnstarted()
      throw error
    }

    sync.stop()
    await sync.waitForExit()

    if control.request == .stop {
      sync.cleanupUnstarted()
    }

    if control.request == .none {
      control.updateMetrics { $0.status = "Completed" }
      report("Finished processing all available blobs.")
    }
  }

  // MARK: - Path & Space Validation

  private func validatePaths() throws {
    if let doneInfo = try storage.info(donePath), doneInfo.kind == .other {
      throw Failure("The done directory must not be a symlink: \(donePath)")
    }
    let normIn = inputFolder.lowercased()
    let normOut = outputFolder.lowercased()
    if normOut == normIn || normOut.hasPrefix(normIn + "/") {
      let rel = String(normOut.dropFirst(normIn.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let first = rel.split(separator: "/").first.map(String.init) ?? ""
      if first.isEmpty || first == "done" || first.hasPrefix("blob") || first.hasPrefix(".aus-") {
        throw Failure("The destination overlaps the source or a reserved directory.")
      }
    }
  }

  private func ensureLocalFreeSpace() throws {
    let values = try tempRoot.deletingLastPathComponent().resourceValues(
      forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    let free = values.volumeAvailableCapacityForImportantUsage
      ?? values.volumeAvailableCapacity.map(Int64.init)
    if let free, free > 0, free < Self.minLocalFreeBytes {
      throw Failure("Insufficient local temporary storage (\(free / (1024 * 1024)) MiB free).")
    }
  }

  // MARK: - Recovery & Reconciliation

  private func reconcileActiveClaim() async throws {
    if let adoptionWorkName, journal.claim == nil {
      // Explicit operator-initiated adoption of an .aus-work-* directory
      let inferredBlob = Self.inferBlobName(fromWorkName: adoptionWorkName) ?? "blob_adopted"
      journal.claim = ActiveClaimRecord(
        blobName: inferredBlob,
        workName: adoptionWorkName,
        state: .claimed,
        stagingDir: nil,
        updatedAt: Date())
      try journal.save(to: journalFolder)
      report("Adopting claimed folder \(adoptionWorkName)")
    }

    guard let claim = journal.claim else { return }
    let workPath = join(inputFolder, claim.workName)
    let blobPath = join(inputFolder, claim.blobName)

    switch claim.state {
    case .claiming:
      if try storage.info(workPath)?.kind == .directory {
        journal.claim?.state = .claimed
        journal.claim?.updatedAt = Date()
        try journal.save(to: journalFolder)
        onClaimChange(claim.workName)
        report("Recovered claim ownership for \(claim.workName)")
      } else {
        journal.claim = nil
        journal.frame = nil
        try journal.save(to: journalFolder)
        onClaimChange(nil)
      }

    case .releasing:
      if try storage.info(workPath) == nil {
        journal.claim = nil
        journal.frame = nil
        try journal.save(to: journalFolder)
        onClaimChange(nil)
      } else if try storage.info(blobPath) == nil {
        try storage.move(workPath, blobPath, replace: false)
        journal.claim = nil
        journal.frame = nil
        try journal.save(to: journalFolder)
        onClaimChange(nil)
        report("Completed interrupted release of \(claim.blobName)")
      }

    case .claimed:
      if try storage.info(workPath) == nil {
        // Claimed folder is already gone; clear stale journal entry.
        journal.claim = nil
        journal.frame = nil
        try journal.save(to: journalFolder)
        onClaimChange(nil)
        return
      }
      onClaimChange(claim.workName)

      if let frame = journal.frame {
        let srcInWork = join(workPath, frame.sourceName)
        let outFile = join(outputFolder, frame.outputName)
        switch frame.stage {
        case .published:
          if try storage.info(srcInWork) != nil {
            try storage.ensure(donePath)
            let dest = join(donePath, frame.sourceName)
            if try storage.info(dest) == nil {
              try storage.move(srcInWork, dest, replace: false)
            }
          }
          journal.frame = nil
          try journal.save(to: journalFolder)
          report("Reconciled archival for \(frame.sourceName)")

        case .uploaded:
          if let staged = frame.stagedRemotePath,
            let stagedEntry = try storage.info(staged),
            stagedEntry.kind == .file
          {
            if try storage.info(outFile) == nil {
              try storage.move(staged, outFile, replace: false)
              try storage.ensure(donePath)
              if try storage.info(srcInWork) != nil {
                try storage.move(srcInWork, join(donePath, frame.sourceName), replace: false)
              }
              journal.completedCount += 1
              report("Reconciled publication for \(frame.outputName)")
            } else {
              try? storage.remove(staged, directory: false)
            }
          }
          journal.frame = nil
          try journal.save(to: journalFolder)

        case .downloading, .upscaling, .uploading:
          if let staged = frame.stagedRemotePath, try storage.info(staged) != nil {
            try? storage.remove(staged, directory: false)
          }
          journal.frame = nil
          try journal.save(to: journalFolder)

        case .archived:
          journal.frame = nil
          try journal.save(to: journalFolder)
        }
      }
    }
  }

  private static func inferBlobName(fromWorkName name: String) -> String? {
    guard name.hasPrefix(workPrefix) else { return nil }
    let rest = name.dropFirst(workPrefix.count)
    guard let dash = rest.firstIndex(of: "-") else { return nil }
    let blob = String(rest[rest.index(after: dash)...])
    return blob.isEmpty ? nil : blob
  }

  private func releaseClaimIfSafe(blobName: String, workName: String) throws {
    let workPath = join(inputFolder, workName)
    let blobPath = join(inputFolder, blobName)
    guard try storage.info(workPath)?.kind == .directory else {
      journal.claim = nil
      try journal.save(to: journalFolder)
      onClaimChange(nil)
      return
    }
    guard try storage.info(blobPath) == nil else {
      report("Check remaining images in \(workName); \(blobName) already exists.")
      return
    }
    journal.claim?.state = .releasing
    journal.claim?.updatedAt = Date()
    try journal.save(to: journalFolder)
    try storage.move(workPath, blobPath, replace: false)
    journal.claim = nil
    journal.frame = nil
    try journal.save(to: journalFolder)
    onClaimChange(nil)
    report("Released \(blobName) back to queue")
  }

  // MARK: - Recover Already Processed & Pending Blob Discovery

  // A source moves from a blob to a claim and then to done. Freeze its scope
  // once per job, including originals archived before this worker started.
  private func initializeFolderProgress() throws {
    if journal.sourceTotal == nil {
      var keys = Set<Data>()
      // Rescan renamed claims, reading done last so newly archived originals
      // aren't lost. Filename bytes de-duplicate moves between directories.
      for _ in 0..<3 {
        let root = try storage.list(inputFolder)
        var folders = root.filter {
          Self.isBlobDirectory($0) || ($0.kind == .directory && Self.isWorkDirectory($0.name))
        }.map(\.name)
        if root.contains(where: { $0.name == "done" && $0.kind == .directory }) {
          folders.append("done")
        }
        var moved = false
        for folder in folders {
          do {
            for entry in try storage.list(join(inputFolder, folder)) where entry.isSupportedImage {
              keys.insert(entry.id)
            }
          } catch let error as IOFailure where error.code == ENOENT {
            moved = true
          }
        }
        if !moved { break }
      }
      if !keys.isEmpty {
        journal.sourceTotal = keys.count
        try journal.save(to: journalFolder)
      }
    }
    control.updateMetrics { $0.sourceTotal = journal.sourceTotal ?? 0 }
    refreshPublishedCount()
  }

  private func refreshPublishedCount() {
    guard let entries = try? storage.list(outputFolder) else { return }
    let count = entries.filter(\.isPNG).count
    control.updateMetrics { $0.publishedPNGs = count }
  }

  private func recoverProcessed() throws {
    guard let outInfo = try storage.info(outputFolder), outInfo.kind == .directory else { return }
    let outEntries = try storage.list(outputFolder)
    let processedKeys = Set(outEntries.filter(\.isPNG).map(\.imageKey))
    guard !processedKeys.isEmpty else { return }

    let (loose, blobs) = try snapshot(inputFolder)
    for image in loose where processedKeys.contains(image.imageKey) {
      try storage.ensure(donePath)
      let dest = join(donePath, image.name)
      if try storage.info(dest) != nil {
        throw Failure("Refusing to overwrite source image: \(dest)")
      }
      try storage.move(join(inputFolder, image.name), dest, replace: false)
    }

    for blob in blobs {
      let blobPath = join(inputFolder, blob.name)
      let files: [Entry]
      do {
        (files, _) = try snapshot(blobPath)
      } catch let err as IOFailure where err.code == ENOENT {
        continue
      }
      for image in files where processedKeys.contains(image.imageKey) {
        try storage.ensure(donePath)
        let dest = join(donePath, image.name)
        if try storage.info(dest) != nil {
          throw Failure("Refusing to overwrite source image: \(dest)")
        }
        try storage.move(join(blobPath, image.name), dest, replace: false)
      }
    }
  }

  private func snapshot(_ folder: String) throws -> (images: [Entry], blobs: [Entry]) {
    let entries = try storage.list(folder)
    let images = Entry.sortedImages(entries)
    let blobs = entries.filter { Self.isBlobDirectory($0) }.sorted {
      $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
    }
    return (images, blobs)
  }

  private func pendingBlobs() async throws -> [Entry] {
    let deadline = Date().addingTimeInterval(300)
    var waiting = false
    while true {
      if control.request == .stop || control.request == .pause { throw CancellationError() }
      while try storage.info(splitPath) != nil {
        if !waiting {
          report("Waiting for another worker to split images...")
          waiting = true
        }
        if Date() >= deadline {
          throw Failure("Timed out waiting for image splitting: \(splitPath)")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        if control.request == .stop || control.request == .pause { throw CancellationError() }
      }

      let (loose, blobs) = try snapshot(inputFolder)
      if try storage.info(splitPath) != nil { continue }
      if loose.isEmpty { return blobs }

      do {
        try storage.mkdir(splitPath)
      } catch let err as IOFailure where err.code == EEXIST {
        continue
      }

      do {
        let currentEntries = try storage.list(inputFolder)
        let currentLoose = Entry.sortedImages(currentEntries)
        let currentBlobs = currentEntries.filter { Self.isBlobDirectory($0) }
        let hasWork = currentEntries.contains {
          $0.kind == .directory && Self.isWorkDirectory($0.name)
        }
        if !currentLoose.isEmpty && (!currentBlobs.isEmpty || hasWork) {
          throw Failure(
            "Both blobs and loose images are present. Check the loose images before continuing.")
        }
        if !currentLoose.isEmpty {
          try await splitImages(currentLoose)
        }
        try? storage.remove(splitPath, directory: true)
      } catch {
        try? storage.remove(splitPath, directory: true)
        throw error
      }
      return try snapshot(inputFolder).blobs
    }
  }

  private func splitImages(_ loose: [Entry]) async throws {
    let batchSize = max(1, options.blobSize)
    for image in loose {
      try validateRemoteInput(join(inputFolder, image.name), entry: image)
    }
    try await Task.sleep(nanoseconds: 1_000_000_000)
    let (recheckLoose, recheckBlobs) = try snapshot(inputFolder)
    guard recheckLoose == loose, recheckBlobs.isEmpty else {
      throw Failure("Directory is changing: \(inputFolder). Wait for copying to finish.")
    }

    var stagedNames = [String]()
    var movedImages = [(from: String, to: String)]()
    do {
      for (i, image) in loose.enumerated() {
        let blobIndex = i / batchSize + 1
        let blobName = String(format: "blob_%03d", blobIndex)
        let stagedBlobPath = join(splitPath, blobName)
        if i % batchSize == 0 {
          try storage.mkdir(stagedBlobPath)
          stagedNames.append(blobName)
        }
        let src = join(inputFolder, image.name)
        let dst = join(stagedBlobPath, image.name)
        try storage.move(src, dst, replace: false)
        movedImages.append((from: dst, to: src))
      }
      for blobName in stagedNames {
        try storage.move(join(splitPath, blobName), join(inputFolder, blobName), replace: false)
      }
      report("Split \(loose.count) images into \(stagedNames.count) blobs.")
    } catch {
      for item in movedImages.reversed() {
        if (try? storage.info(item.to)) == nil {
          try? storage.move(item.from, item.to, replace: false)
        }
      }
      for blobName in stagedNames {
        try? storage.remove(join(splitPath, blobName), directory: true)
      }
      throw error
    }
  }

  private func checkNames(blobs: [Entry]) throws {
    var archived = Set<String>()
    if let doneInfo = try storage.info(donePath), doneInfo.kind == .directory {
      for entry in try storage.list(donePath) where entry.isSupportedImage {
        archived.insert(entry.imageKey)
      }
    }
    var seen = Set<String>()
    for blob in blobs {
      let entries: [Entry]
      do {
        entries = try storage.list(join(inputFolder, blob.name))
      } catch let err as IOFailure where err.code == ENOENT {
        continue
      }
      for entry in entries where entry.isSupportedImage {
        let key = entry.imageKey
        if archived.contains(key) {
          throw Failure("Refusing to overwrite processed image: \(blob.name)/\(entry.name)")
        }
        if seen.contains(key) {
          throw Failure("Duplicate output filename: \(blob.name)/\(entry.name)")
        }
        seen.insert(key)
      }
    }
  }

  private func validateRemoteInput(_ remotePath: String, entry: Entry) throws {
    guard entry.size > 0 else { throw Failure("Empty file: \(entry.name)") }
    if entry.isPNG {
      let tmp = tempRoot.appendingPathComponent("check-\(UUID().uuidString).png")
      defer { try? FileManager.default.removeItem(at: tmp) }
      try storage.readToFile(remotePath, size: entry.size, destination: tmp)
      try ImageValidator.validateLocalFile(tmp, requirePNG: true)
    }
  }

  // MARK: - Local Prefetching & Background NAS Sync

  struct PreparedBlob {
    let blobName: String
    let workName: String
    let blobNumber: Int
    let totalFiles: Int
    let recoveredCount: Int
    let remainingFiles: [Entry]
    let localInputDir: URL?
  }

  final class SyncItem {
    let localOutput: URL
    let sourceName: String
    let outputName: String
    let workName: String
    let blobName: String
    let inputSize: Int
    let outputSize: Int
    let elapsedSeconds: Double
    var pushed = false
    var archived = false

    init(
      localOutput: URL,
      sourceName: String,
      outputName: String,
      workName: String,
      blobName: String,
      inputSize: Int,
      outputSize: Int,
      elapsedSeconds: Double
    ) {
      self.localOutput = localOutput
      self.sourceName = sourceName
      self.outputName = outputName
      self.workName = workName
      self.blobName = blobName
      self.inputSize = inputSize
      self.outputSize = outputSize
      self.elapsedSeconds = elapsedSeconds
    }
  }

  final class SyncCoordinator: @unchecked Sendable {
    private unowned let worker: Worker
    private let lock = NSLock()
    private let wakeSemaphore = DispatchSemaphore(value: 0)
    private var resumedClaim: (blobName: String, workName: String)?
    private var pendingBlobs: [(blobName: String, blobNumber: Int, expectedCount: Int)]
    private var pendingPushes = [SyncItem]()
    private var activeWorkCounts = [String: (blobName: String, remaining: Int)]()
    private var prefetchedJob: PreparedBlob?
    private var inProgressClaim: (blobName: String, workName: String, blobNumber: Int)?
    private var nasOnline = true
    private var consecutiveFailures = 0
    private let syncRetryLimit: Int?
    private var fatalError: Error?
    private var stopRequested = false
    private var exited = false
    private var thread: Thread?

    init(
      worker: Worker,
      resumedClaim: (blobName: String, workName: String)?,
      pendingBlobs: [(blobName: String, blobNumber: Int, expectedCount: Int)],
      syncRetryLimit: Int?
    ) {
      self.worker = worker
      self.resumedClaim = resumedClaim
      self.pendingBlobs = pendingBlobs
      self.syncRetryLimit = syncRetryLimit
    }

    func start() {
      let t = Thread { [weak self] in
        self?.runLoop()
      }
      t.name = "aus-nas-sync"
      t.qualityOfService = .utility
      self.thread = t
      t.start()
    }

    func enqueueOutput(_ item: SyncItem) {
      lock.withLock {
        pendingPushes.append(item)
      }
      wakeSemaphore.signal()
    }

    func takeNextJob() async throws -> PreparedBlob? {
      while true {
        if worker.control.request == .pause || worker.control.request == .stop {
          throw CancellationError()
        }
        let state: (job: PreparedBlob?, done: Bool, err: Error?) = lock.withLock {
          if let err = fatalError { return (nil, true, err) }
          if let job = prefetchedJob {
            prefetchedJob = nil
            return (job, false, nil)
          }
          let noMore = resumedClaim == nil && pendingBlobs.isEmpty && inProgressClaim == nil
          return (nil, noMore, nil)
        }
        if let err = state.err { throw err }
        if let job = state.job {
          wakeSemaphore.signal()
          return job
        }
        if state.done { return nil }
        try await Task.sleep(nanoseconds: 50_000_000)
      }
    }

    func waitUntilSynced() async throws {
      while true {
        if worker.control.request == .pause || worker.control.request == .stop {
          throw CancellationError()
        }
        let state: (synced: Bool, err: Error?) = lock.withLock {
          if let err = fatalError { return (true, err) }
          return (pendingPushes.isEmpty && activeWorkCounts.isEmpty, nil)
        }
        if let err = state.err { throw err }
        if state.synced { return }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
    }

    func stop() {
      lock.withLock { stopRequested = true }
      wakeSemaphore.signal()
    }

    func waitForExit() async {
      while !lock.withLock({ exited }) {
        try? await Task.sleep(nanoseconds: 25_000_000)
      }
    }

    func cleanupUnstarted() {
      let (job, claimed) = lock.withLock { () -> (PreparedBlob?, (String, String, Int)?) in
        let j = prefetchedJob
        prefetchedJob = nil
        let c = inProgressClaim
        inProgressClaim = nil
        return (j, c)
      }
      if let job {
        if let dir = job.localInputDir { try? FileManager.default.removeItem(at: dir) }
        try? worker.releaseClaimIfSafe(blobName: job.blobName, workName: job.workName)
      }
      if let claimed {
        try? worker.releaseClaimIfSafe(blobName: claimed.0, workName: claimed.1)
      }
    }

    private func setNASStatus(online: Bool, reason: Error? = nil) {
      if online && !nasOnline {
        nasOnline = true
        consecutiveFailures = 0
        worker.report("Source and target directories are back online.")
      } else if !online {
        consecutiveFailures += 1
        if nasOnline {
          nasOnline = false
          let detail = reason?.localizedDescription ?? "unknown error"
          worker.report("NAS unavailable (\(detail)); retrying every 1s.")
        }
      }
    }

    private func checkNAS() throws {
      guard try worker.storage.info(worker.inputFolder)?.kind == .directory else {
        throw IOFailure(code: ENOENT, path: worker.inputFolder)
      }
      try worker.storage.ensure(worker.outputFolder)
      try worker.storage.ensure(worker.donePath)
      setNASStatus(online: true)
    }

    private func pushAndArchive() throws {
      while true {
        let item: SyncItem? = lock.withLock {
          pendingPushes.first { !$0.archived }
        }
        guard let item else { break }

        let workPath = join(worker.inputFolder, item.workName)
        let remoteSrcPath = join(workPath, item.sourceName)
        let remoteOutPath = join(worker.outputFolder, item.outputName)
        let remoteDonePath = join(worker.donePath, item.sourceName)

        if !item.pushed {
          var alreadyPublished = false
          let tmpName = ".aus-tmp-\(UUID().uuidString.prefix(8).lowercased())-\(item.outputName)"
          let remoteStagePath = join(worker.outputFolder, tmpName)
          do {
            try worker.storage.writeFromFile(remoteStagePath, source: item.localOutput)
            do {
              try worker.storage.move(remoteStagePath, remoteOutPath, replace: false)
            } catch let err as IOFailure where err.code == EEXIST {
              try? worker.storage.remove(remoteStagePath, directory: false)
              if let existing = try worker.storage.info(remoteOutPath), existing.kind == .file {
                try ImageValidator.validateRemotePNG(worker.storage, path: remoteOutPath, entry: existing)
                alreadyPublished = true
                worker.report("Output already existed for \(item.outputName); preserved existing file.")
              } else {
                throw err
              }
            }
          } catch {
            try? worker.storage.remove(remoteStagePath, directory: false)
            throw error
          }

          guard let published = try worker.storage.info(remoteOutPath),
            published.kind == .file, published.size > 0
          else {
            throw Failure("Published output missing or empty: \(item.outputName)")
          }
          if worker.options.verifyTransfers {
            try ImageValidator.validateRemotePNG(worker.storage, path: remoteOutPath, entry: published)
          }
          item.pushed = true
          if alreadyPublished {
            worker.refreshPublishedCount()
          } else {
            worker.control.updateMetrics { $0.publishedPNGs += 1 }
          }
          try? FileManager.default.removeItem(at: item.localOutput)
        }

        if !item.archived {
          if try worker.storage.info(remoteSrcPath) != nil {
            if try worker.storage.info(remoteDonePath) != nil {
              throw Failure("Refusing to overwrite source image: \(remoteDonePath)")
            }
            try worker.storage.move(remoteSrcPath, remoteDonePath, replace: false)
          }
          item.archived = true
        }

        worker.journalLock.withLock {
          worker.journal.frame = nil
          worker.journal.completedCount += 1
          worker.journal.totalElapsedSeconds += item.elapsedSeconds
          try? worker.journal.save(to: worker.journalFolder)
        }
        worker.appendResult(
          FrameResultRecord(
            sourceName: item.sourceName,
            outputName: item.outputName,
            inputSize: item.inputSize,
            outputSize: item.outputSize,
            elapsedSeconds: item.elapsedSeconds,
            completedAt: Date()))

        lock.withLock {
          pendingPushes.removeAll { $0 === item }
          if var entry = activeWorkCounts[item.workName] {
            entry.remaining = max(0, entry.remaining - 1)
            activeWorkCounts[item.workName] = entry
          }
        }
      }
    }

    private func cleanupFinishedFolders() throws {
      while true {
        let finished: [(workName: String, blobName: String)] = lock.withLock {
          activeWorkCounts.compactMap { (workName, info) in
            guard info.remaining == 0,
              !pendingPushes.contains(where: { $0.workName == workName })
            else { return nil }
            return (workName, info.blobName)
          }
        }
        if finished.isEmpty { break }

        for (workName, blobName) in finished {
          let workPath = join(worker.inputFolder, workName)
          if try worker.storage.info(workPath) != nil {
            try worker.finalizeEmptyWorkFolder(workPath: workPath, blobName: blobName)
          }
          worker.journalLock.withLock {
            if worker.journal.claim?.workName == workName {
              worker.journal.claim = nil
              worker.journal.frame = nil
              try? worker.journal.save(to: worker.journalFolder)
              worker.onClaimChange(nil)
            }
          }
          worker.report("Completed \(blobName)")
          _ = lock.withLock {
            activeWorkCounts.removeValue(forKey: workName)
          }
        }
      }
    }

    private func prefetchNext() throws {
      enum Target {
        case resumed(blobName: String, workName: String)
        case claimed(blobName: String, workName: String, blobNumber: Int)
        case newBlob(blobName: String, blobNumber: Int, expectedCount: Int)
      }

      let target: Target? = lock.withLock {
        if stopRequested || prefetchedJob != nil { return nil }
        if let c = inProgressClaim {
          return .claimed(blobName: c.blobName, workName: c.workName, blobNumber: c.blobNumber)
        }
        if let r = resumedClaim {
          resumedClaim = nil
          return .resumed(blobName: r.blobName, workName: r.workName)
        }
        if !pendingBlobs.isEmpty {
          let next = pendingBlobs.removeFirst()
          return .newBlob(blobName: next.blobName, blobNumber: next.blobNumber, expectedCount: next.expectedCount)
        }
        return nil
      }

      guard let target else { return }

      let blobName: String
      let workName: String
      let blobNumber: Int

      switch target {
      case .resumed(let b, let w):
        blobName = b
        workName = w
        blobNumber = 1
        lock.withLock { inProgressClaim = (blobName, workName, blobNumber) }

      case .claimed(let b, let w, let n):
        blobName = b
        workName = w
        blobNumber = n

      case .newBlob(let b, let n, let expectedCount):
        blobName = b
        blobNumber = n
        let uuidHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        workName = "\(Worker.workPrefix)\(uuidHex)-\(blobName)"
        let blobPath = join(worker.inputFolder, blobName)
        let workPath = join(worker.inputFolder, workName)
        do {
          try worker.storage.move(blobPath, workPath, replace: false)
        } catch let err as IOFailure where err.code == ENOENT {
          worker.journalLock.withLock {
            worker.journal.skippedCount += expectedCount
            try? worker.journal.save(to: worker.journalFolder)
          }
          worker.control.updateMetrics {
            $0.skipped = worker.journalLock.withLock { worker.journal.skippedCount }
            $0.remaining = max(0, $0.remaining - expectedCount)
          }
          if worker.options.verbose { worker.report("Skipped \(blobName) (claimed by another worker)") }
          return
        }
        lock.withLock { inProgressClaim = (blobName, workName, blobNumber) }
        if worker.options.verbose { worker.report("Claimed \(blobName) as \(workName)") }
      }

      let job = try worker.prepareBlob(blobName: blobName, workName: workName, blobNumber: blobNumber)
      lock.withLock {
        inProgressClaim = nil
        prefetchedJob = job
        activeWorkCounts[workName] = (blobName: blobName, remaining: job.remainingFiles.count)
      }
    }

    private func runLoop() {
      var nextScan = Date().addingTimeInterval(5)
      defer {
        lock.withLock { exited = true }
      }
      while true {
        if lock.withLock({ stopRequested }) { return }

        do {
          try checkNAS()
          try pushAndArchive()
          if Date() >= nextScan {
            worker.refreshPublishedCount()
            nextScan = Date().addingTimeInterval(5)
          }
          try cleanupFinishedFolders()
          try prefetchNext()
        } catch let err as IOFailure where err.transient {
          setNASStatus(online: false, reason: err)
          if let limit = syncRetryLimit, consecutiveFailures >= limit {
            lock.withLock { fatalError = err }
            return
          }
        } catch {
          lock.withLock { fatalError = error }
          return
        }

        _ = wakeSemaphore.wait(timeout: .now() + 1.0)
      }
    }
  }

  private func prepareBlob(blobName: String, workName: String, blobNumber: Int) throws -> PreparedBlob {
    let workPath = join(inputFolder, workName)
    let entries = try storage.list(workPath)
    let files = Entry.sortedImages(entries)

    if files.isEmpty {
      try finalizeEmptyWorkFolder(workPath: workPath, blobName: blobName)
      return PreparedBlob(
        blobName: blobName,
        workName: workName,
        blobNumber: blobNumber,
        totalFiles: 0,
        recoveredCount: 0,
        remainingFiles: [],
        localInputDir: nil)
    }

    try storage.ensure(outputFolder)
    try storage.ensure(donePath)

    var remainingFiles = [Entry]()
    var recoveredCount = 0
    for image in files {
      let outName = image.stem + ".png"
      let outPath = join(outputFolder, outName)
      if let outEntry = try storage.info(outPath), outEntry.kind == .file {
        try ImageValidator.validateRemotePNG(storage, path: outPath, entry: outEntry)
        let srcPath = join(workPath, image.name)
        let archiveDest = join(donePath, image.name)
        if try storage.info(archiveDest) != nil {
          throw Failure("Refusing to overwrite source image: \(archiveDest)")
        }
        try storage.move(srcPath, archiveDest, replace: false)
        recoveredCount += 1
      } else {
        remainingFiles.append(image)
      }
    }

    if remainingFiles.isEmpty {
      return PreparedBlob(
        blobName: blobName,
        workName: workName,
        blobNumber: blobNumber,
        totalFiles: files.count,
        recoveredCount: recoveredCount,
        remainingFiles: [],
        localInputDir: nil)
    }

    let localInputDir = tempRoot.appendingPathComponent(
      "in-\(blobName)-\(UUID().uuidString.prefix(8).lowercased())", isDirectory: true)
    try FileManager.default.createDirectory(at: localInputDir, withIntermediateDirectories: true)
    do {
      for image in remainingFiles {
        let localFile = localInputDir.appendingPathComponent(image.name)
        try storage.readToFile(join(workPath, image.name), size: image.size, destination: localFile)
        try ImageValidator.validateLocalFile(localFile, requirePNG: image.isPNG)
      }
    } catch {
      try? FileManager.default.removeItem(at: localInputDir)
      throw error
    }

    return PreparedBlob(
      blobName: blobName,
      workName: workName,
      blobNumber: blobNumber,
      totalFiles: files.count,
      recoveredCount: recoveredCount,
      remainingFiles: remainingFiles,
      localInputDir: localInputDir)
  }

  private func processPreparedBlob(
    _ job: PreparedBlob,
    sync: SyncCoordinator,
    blobTotal: Int,
    pictureTotal: Int,
    completedBefore: Int
  ) async throws -> Int {
    defer {
      if let dir = job.localInputDir {
        try? FileManager.default.removeItem(at: dir)
      }
    }

    control.updateMetrics {
      $0.blobNumber = job.blobNumber
      $0.blobTotal = max(blobTotal, job.blobNumber)
      $0.currentBlobName = job.blobName
      $0.blobCompleted = job.recoveredCount
      $0.blobFrameTotal = job.totalFiles
      $0.status = "Upscaling"
    }

    guard let localInputDir = job.localInputDir, !job.remainingFiles.isEmpty else {
      return job.totalFiles
    }

    for (idx, image) in job.remainingFiles.enumerated() {
      if control.request == .pause || control.request == .stop {
        throw CancellationError()
      }

      let outName = image.stem + ".png"
      let localInput = localInputDir.appendingPathComponent(image.name)
      let localOutput = tempRoot.appendingPathComponent("out-\(UUID().uuidString)-\(outName)")

      control.updateMetrics {
        $0.currentFilename = image.name
        $0.frameProgress = 0
      }

      let frameStart = Date()
      let result = try await upscaleFrame(
        input: localInput,
        output: localOutput,
        progress: { [control] p in
          control.updateMetrics { $0.frameProgress = max(0, min(1, p)) }
        })
      try ImageValidator.validateLocalFile(localOutput, requirePNG: true)

      let outAttrs = try FileManager.default.attributesOfItem(atPath: localOutput.path)
      let outSize = (outAttrs[.size] as? NSNumber)?.intValue ?? 0
      let frameElapsed = Date().timeIntervalSince(frameStart)
      try? FileManager.default.removeItem(at: localInput)

      sync.enqueueOutput(
        SyncItem(
          localOutput: localOutput,
          sourceName: image.name,
          outputName: outName,
          workName: job.workName,
          blobName: job.blobName,
          inputSize: image.size,
          outputSize: outSize,
          elapsedSeconds: result.elapsedSeconds > 0 ? result.elapsedSeconds : frameElapsed))

      control.updateMetrics {
        $0.frameProgress = 1.0
        $0.completed += 1
        $0.blobCompleted += 1
        $0.remaining = max(0, $0.remaining - 1)
      }

      if control.request == .finishFrame {
        try releaseClaimIfSafe(blobName: job.blobName, workName: job.workName)
        return job.recoveredCount + idx + 1
      }
    }

    return job.totalFiles
  }

  /// Runs one frame, holding and retrying it while the app has no GPU access.
  ///
  /// iOS revokes GPU access when the app moves to the background and refuses Metal command
  /// buffers submitted afterwards, which loses the frame in flight. A closed gate keeps the
  /// worker from starting another frame, and a frame refused for that reason rebuilds the
  /// backend and retries once the app is in the foreground again instead of failing the job.
  private func upscaleFrame(
    input: URL,
    output: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> InferenceResult {
    var needsRebuild = false
    while true {
      await frameGate?.waitUntilOpen()
      if control.request == .pause || control.request == .stop {
        throw CancellationError()
      }
      if needsRebuild {
        await backend.shutdown()
        _ = try await backend.prepare(configuration: options.inferenceConfiguration)
        needsRebuild = false
      }
      let generation = frameGate?.closureGeneration ?? 0
      do {
        return try await backend.upscale(input: input, output: output, progress: progress)
      } catch {
        guard let gate = frameGate, !(error is CancellationError), !Task.isCancelled,
          control.request == .none,
          gate.isClosed || gate.closureGeneration != generation
        else { throw error }
        needsRebuild = true
        try? FileManager.default.removeItem(at: output)
        report("Frame \(input.lastPathComponent) lost GPU access; retrying when the app is active")
      }
    }
  }

  private func finalizeEmptyWorkFolder(workPath: String, blobName: String) throws {
    let remaining = try storage.list(workPath)
    if remaining.isEmpty {
      try storage.remove(workPath, directory: true)
    } else {
      try storage.ensure(donePath)
      let dest = join(donePath, blobName)
      if try storage.info(dest) == nil {
        try storage.move(workPath, dest, replace: false)
      }
    }
  }

  private func appendResult(_ record: FrameResultRecord) {
    let url = journalFolder.appendingPathComponent("results.json")
    var list = (try? JSONDecoder().decode([FrameResultRecord].self, from: Data(contentsOf: url))) ?? []
    list.append(record)
    if list.count > 2000 { list.removeFirst(list.count - 2000) }
    try? JSONEncoder().encode(list).write(to: url, options: .atomic)
  }
}
