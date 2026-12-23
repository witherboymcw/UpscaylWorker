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
  let adoptionWorkName: String?
  let report: @Sendable (String) -> Void
  let onClaimChange: @Sendable (String?) -> Void

  private var journal: Journal
  private let tempRoot: URL

  init(
    storage: Storage,
    inputFolder: String,
    outputFolder: String? = nil,
    options: Options,
    control: Control,
    journalFolder: URL,
    backend: InferenceBackend,
    adoptionWorkName: String? = nil,
    tempRoot: URL? = nil,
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
    self.adoptionWorkName = adoptionWorkName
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
    if let activeClaim = journal.claim, activeClaim.state == .claimed {
      try await processClaimedWork(
        blobName: activeClaim.blobName,
        workName: activeClaim.workName,
        blobNumber: 1,
        blobTotal: 1,
        pictureTotal: 0,
        completedBefore: journal.completedCount)
      if control.request != .none { return }
    }

    try recoverProcessed()
    let blobs = try await pendingBlobs()
    if blobs.isEmpty {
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

    try checkNames(blobs: blobs)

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
      blobTotal = blobs.count
    }

    try storage.ensure(outputFolder)
    try storage.ensure(donePath)

    control.updateMetrics {
      $0.totalInScope = pictureTotal
      $0.remaining = pictureTotal
      $0.blobTotal = blobTotal
      $0.status = "Running"
    }

    var sessionCompleted = 0
    for (index, blob) in blobs.enumerated() {
      if control.request != .none { break }

      let blobNumber = blobNumbers[index] ?? (index + 1)
      let uuidHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      let workName = "\(Self.workPrefix)\(uuidHex)-\(blob.name)"
      let blobPath = join(inputFolder, blob.name)
      let workPath = join(inputFolder, workName)

      // Persist intent BEFORE atomic rename.
      journal.claim = ActiveClaimRecord(
        blobName: blob.name,
        workName: workName,
        state: .claiming,
        stagingDir: nil,
        updatedAt: Date())
      try journal.save(to: journalFolder)

      do {
        try storage.move(blobPath, workPath, replace: false)
      } catch let err as IOFailure where err.code == ENOENT {
        // Another worker claimed this blob first.
        journal.claim = nil
        journal.skippedCount += blobFiles[index].count
        try journal.save(to: journalFolder)
        control.updateMetrics {
          $0.skipped = journal.skippedCount
          $0.remaining = max(0, $0.remaining - blobFiles[index].count)
        }
        if options.verbose { report("Skipped \(blob.name) (claimed by another worker)") }
        continue
      }

      journal.claim?.state = .claimed
      journal.claim?.updatedAt = Date()
      try journal.save(to: journalFolder)
      onClaimChange(workName)
      if options.verbose { report("Claimed \(blob.name) as \(workName)") }

      do {
        let processedInBlob = try await processClaimedWork(
          blobName: blob.name,
          workName: workName,
          blobNumber: blobNumber,
          blobTotal: blobTotal,
          pictureTotal: pictureTotal,
          completedBefore: sessionCompleted)
        sessionCompleted += processedInBlob
      } catch {
        // If stopped/cancelled, release unclaimed remaining frames back to blob_XXX when safe.
        if error is CancellationError || control.request == .stop {
          try? releaseClaimIfSafe(blobName: blob.name, workName: workName)
        }
        throw error
      }

      if control.request == .finishBlob || control.request == .finishFrame || control.request == .stop {
        break
      }
      if control.request == .pause {
        break
      }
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

  // MARK: - Claimed Blob Processing

  @discardableResult
  private func processClaimedWork(
    blobName: String,
    workName: String,
    blobNumber: Int,
    blobTotal: Int,
    pictureTotal: Int,
    completedBefore: Int
  ) async throws -> Int {
    let workPath = join(inputFolder, workName)
    let entries = try storage.list(workPath)
    let files = Entry.sortedImages(entries)

    if files.isEmpty {
      try finalizeEmptyWorkFolder(workPath: workPath, blobName: blobName)
      return 0
    }

    try storage.ensure(outputFolder)
    try storage.ensure(donePath)

    // Check for outputs that already exist in out/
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

    let blobTotalCount = files.count
    control.updateMetrics {
      $0.blobNumber = blobNumber
      $0.blobTotal = max(blobTotal, blobNumber)
      $0.currentBlobName = blobName
      $0.blobCompleted = recoveredCount
      $0.blobFrameTotal = blobTotalCount
      $0.status = "Upscaling"
    }

    if !remainingFiles.isEmpty {
      let stageDirName = ".aus-\(UUID().uuidString.prefix(8).lowercased())"
      let stageDirPath = join(outputFolder, stageDirName)
      try storage.mkdir(stageDirPath)
      journal.claim?.stagingDir = stageDirName
      try journal.save(to: journalFolder)
      defer {
        try? storage.remove(stageDirPath, directory: true)
      }

      var prefetchTask: Task<URL, Error>?
      defer { prefetchTask?.cancel() }

      for (idx, image) in remainingFiles.enumerated() {
        if control.request == .pause || control.request == .stop {
          prefetchTask?.cancel()
          throw CancellationError()
        }

        let outName = image.stem + ".png"
        let remoteSrcPath = join(workPath, image.name)
        let remoteStagePath = join(stageDirPath, outName)
        let remoteOutPath = join(outputFolder, outName)
        let remoteDonePath = join(donePath, image.name)

        control.updateMetrics {
          $0.currentFilename = image.name
          $0.frameProgress = 0
        }

        let localInput: URL
        if let pendingPrefetch = prefetchTask {
          prefetchTask = nil
          localInput = try await pendingPrefetch.value
        } else {
          let dlURL = tempRoot.appendingPathComponent("in-\(UUID().uuidString)-\(image.name)")
          journal.frame = InFlightFrameRecord(
            sourceName: image.name,
            outputName: outName,
            stagedRemotePath: remoteStagePath,
            stage: .downloading,
            outputSize: nil,
            updatedAt: Date())
          try journal.save(to: journalFolder)
          try storage.readToFile(remoteSrcPath, size: image.size, destination: dlURL)
          localInput = dlURL
        }
        defer { try? FileManager.default.removeItem(at: localInput) }
        try ImageValidator.validateLocalFile(localInput, requirePNG: image.isPNG)

        // Optionally prefetch the next compressed frame while inference runs
        if options.prefetchOneFrame, idx + 1 < remainingFiles.count, control.request == .none {
          let nextImage = remainingFiles[idx + 1]
          let nextRemote = join(workPath, nextImage.name)
          let nextLocal = tempRoot.appendingPathComponent("in-\(UUID().uuidString)-\(nextImage.name)")
          let store = self.storage
          prefetchTask = Task.detached(priority: .utility) {
            try store.readToFile(nextRemote, size: nextImage.size, destination: nextLocal)
            return nextLocal
          }
        }

        let localOutput = tempRoot.appendingPathComponent("out-\(UUID().uuidString)-\(outName)")
        defer { try? FileManager.default.removeItem(at: localOutput) }

        journal.frame = InFlightFrameRecord(
          sourceName: image.name,
          outputName: outName,
          stagedRemotePath: remoteStagePath,
          stage: .upscaling,
          outputSize: nil,
          updatedAt: Date())
        try journal.save(to: journalFolder)

        let frameStart = Date()
        let result = try await backend.upscale(input: localInput, output: localOutput) {
          [control] p in
          control.updateMetrics { $0.frameProgress = max(0, min(1, p)) }
        }
        try ImageValidator.validateLocalFile(localOutput, requirePNG: true)

        let outAttrs = try FileManager.default.attributesOfItem(atPath: localOutput.path)
        let outSize = (outAttrs[.size] as? NSNumber)?.intValue ?? 0

        journal.frame?.stage = .uploading
        journal.frame?.outputSize = outSize
        journal.frame?.updatedAt = Date()
        try journal.save(to: journalFolder)

        try storage.writeFromFile(remoteStagePath, source: localOutput)
        journal.frame?.stage = .uploaded
        journal.frame?.updatedAt = Date()
        try journal.save(to: journalFolder)

        // Atomically publish without overwriting another worker's output
        do {
          try storage.move(remoteStagePath, remoteOutPath, replace: false)
        } catch let err as IOFailure where err.code == EEXIST {
          try? storage.remove(remoteStagePath, directory: false)
          if let existing = try storage.info(remoteOutPath), existing.kind == .file {
            try ImageValidator.validateRemotePNG(storage, path: remoteOutPath, entry: existing)
            report("Output already existed for \(outName); preserved existing file.")
          } else {
            throw err
          }
        }

        guard let published = try storage.info(remoteOutPath), published.kind == .file,
          published.size > 0
        else {
          throw Failure("Published output missing or empty: \(outName)")
        }
        if options.verifyTransfers {
          try ImageValidator.validateRemotePNG(storage, path: remoteOutPath, entry: published)
        }

        journal.frame?.stage = .published
        journal.frame?.updatedAt = Date()
        try journal.save(to: journalFolder)

        if try storage.info(remoteDonePath) != nil {
          throw Failure("Refusing to overwrite source image: \(remoteDonePath)")
        }
        try storage.move(remoteSrcPath, remoteDonePath, replace: false)

        let frameElapsed = Date().timeIntervalSince(frameStart)
        journal.frame = nil
        journal.completedCount += 1
        journal.totalElapsedSeconds += frameElapsed
        try journal.save(to: journalFolder)
        appendResult(
          FrameResultRecord(
            sourceName: image.name,
            outputName: outName,
            inputSize: image.size,
            outputSize: published.size,
            elapsedSeconds: result.elapsedSeconds > 0 ? result.elapsedSeconds : frameElapsed,
            completedAt: Date()))

        control.updateMetrics {
          $0.frameProgress = 1.0
          $0.completed = journal.completedCount
          $0.blobCompleted += 1
          $0.remaining = max(0, $0.remaining - 1)
        }

        if control.request == .finishFrame {
          prefetchTask?.cancel()
          try releaseClaimIfSafe(blobName: blobName, workName: workName)
          return recoveredCount + idx + 1
        }
      }
    }

    try finalizeEmptyWorkFolder(workPath: workPath, blobName: blobName)
    journal.claim = nil
    journal.frame = nil
    try journal.save(to: journalFolder)
    onClaimChange(nil)
    report("Completed \(blobName) (\(files.count) images)")
    return files.count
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
