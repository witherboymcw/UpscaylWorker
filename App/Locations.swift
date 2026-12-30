import Foundation
import Security

enum Vault {
  static func query(_ id: UUID) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.upscaylworker.mobile") + ".smb",
      kSecAttrAccount as String: id.uuidString,
    ]
  }

  static func save(_ credentials: Credentials, _ id: UUID) throws {
    let key = query(id)
    let fields: [String: Any] = [
      kSecValueData as String: try JSONEncoder().encode(credentials),
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    var result = SecItemUpdate(key as CFDictionary, fields as CFDictionary)
    if result == errSecItemNotFound {
      result = SecItemAdd(key.merging(fields) { $1 } as CFDictionary, nil)
    }
    guard result == errSecSuccess else {
      throw Failure("Could not save Keychain entry (\(result))")
    }
  }

  static func read(_ id: UUID) throws -> Credentials {
    var key = query(id)
    key[kSecReturnData as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(key as CFDictionary, &item) == errSecSuccess, let data = item as? Data
    else { throw Failure("Credentials unavailable. Unlock this device or update the connection.") }
    return try JSONDecoder().decode(Credentials.self, from: data)
  }

  @discardableResult
  static func remove(_ id: UUID) -> Bool {
    let result = SecItemDelete(query(id) as CFDictionary)
    return result == errSecSuccess || result == errSecItemNotFound
  }
}

struct Location: Identifiable, Codable, Equatable {
  var id = UUID()
  var label: String
  var server: Server?
  var bookmark: Data?
  var path = ""

  var source: String { server.map { join($0.share, path) } ?? join(label, path) }
  var title: String { server?.name ?? "Files" }
  var hasParentForSiblingOutput: Bool {
    !path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
  }

  static func picked(_ url: URL) throws -> Self {
    let ok = url.startAccessingSecurityScopedResource()
    defer { if ok { url.stopAccessingSecurityScopedResource() } }
    #if os(macOS)
      // Keep the input relative to its parent so output can be written alongside it.
      let parent = url.deletingLastPathComponent()
      if FileManager.default.isWritableFile(atPath: parent.path),
        (try url.resourceValues(forKeys: [.isVolumeKey])).isVolume != true,
        let bookmark = try? parent.bookmarkData(options: .minimalBookmark)
      {
        return Location(label: parent.lastPathComponent, bookmark: bookmark, path: url.lastPathComponent)
      }
    #endif
    return Location(
      label: url.lastPathComponent,
      bookmark: try url.bookmarkData(
        options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil))
  }

  /// Opens storage rooted at the parent/share root so both `inputFolder` and sibling `<inputFolder> upscayl` are accessible.
  func open(timeoutSeconds: Int32 = 30, maxRetries: Int = 3) throws -> (storage: Storage, inputFolder: String) {
    let cleanPath = try checked(path, smb: server != nil)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if var server {
      server.path = ""
      let creds = server.guest ? Credentials() : try Vault.read(server.id)
      let net = Network(
        server, creds, timeoutSeconds: timeoutSeconds, maxRetryAttempts: maxRetries)
      return (net, cleanPath)
    }
    guard let bookmark else { throw Failure("Choose the folder again in Files.") }
    var stale = false
    let root = try URL(
      resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil,
      bookmarkDataIsStale: &stale)
    guard !stale else { throw Failure("Folder access expired. Choose this folder again in Files.") }
    let access = root.startAccessingSecurityScopedResource()
    #if os(macOS)
    // Disk uses renamex_np(RENAME_EXCL) and never falls back to copy-and-delete.
    let disk = Disk(root, distributed: true, scope: access ? root : nil)
    #else
    let disk = Disk(root, distributed: false, scope: access ? root : nil)
    #endif
    if !cleanPath.isEmpty {
      guard try disk.info(cleanPath)?.kind == .directory else { throw Failure("Folder unavailable") }
    }
    return (disk, cleanPath)
  }
}

struct Job: Identifiable, Codable {
  enum State: String, Codable { case pending, active, paused, stopped, failed, completed }
  var id = UUID()
  var location: Location
  var state = State.pending
  var cleared: Bool?
  var ane: Bool?
  var adoption: String?
  var issue: String?
  var seconds = 0
  var count = 0
  var folder: URL { Library.root.appendingPathComponent(id.uuidString) }
}

struct RememberedClaim: Codable {
  var location: Location
  var workName: String
  var jobID: UUID?
  var updated = Date()
}

struct Library: Codable {
  static let root = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("UpscaylWorker")
  static let file = root.appendingPathComponent("queue.json")

  var options = Options()
  var servers = [Server]()
  var recent = [Location]()
  var jobs = [Job]()
  var continueDismissed: Bool?
  var lastClaim: RememberedClaim?
  var events = [String]()

  var queued: [Job] { jobs.filter { $0.cleared != true } }
  var clearedTasks: [Job] { jobs.filter { $0.cleared == true } }

  mutating func clearTasks(_ id: UUID? = nil) {
    for i in jobs.indices where jobs[i].state != .active && (id == nil || jobs[i].id == id) {
      jobs[i].cleared = true
    }
  }

  mutating func restoreTask(_ id: UUID) {
    if let i = jobs.firstIndex(where: { $0.id == id }) { jobs[i].cleared = nil }
  }

  mutating func removeJob(_ id: UUID) {
    jobs.removeAll { $0.id == id && $0.state != .active }
  }

  mutating func movePendingJobs(from source: IndexSet, to destination: Int) {
    var pendingIndices = [Int]()
    for i in jobs.indices where jobs[i].cleared != true && jobs[i].state == .pending {
      pendingIndices.append(i)
    }
    var pendingJobs = pendingIndices.map { jobs[$0] }
    pendingJobs.move(fromOffsets: source, toOffset: destination)
    for (offset, idx) in pendingIndices.enumerated() {
      jobs[idx] = pendingJobs[offset]
    }
  }

  // Keep paths relative to the share, even if the default starting directory changes.
  mutating func updateConnection(_ server: Server, replacing oldID: UUID) throws -> [Job] {
    let reset = server.id != oldID
    if let index = servers.firstIndex(where: { $0.id == oldID }) {
      let old = servers[index]
      if reset || old.host != server.host || old.port != server.port || old.share != server.share {
        guard !jobs.contains(where: { $0.location.server?.id == oldID && $0.state == .active })
        else { throw Failure("Pause jobs using this connection before changing its destination.") }
      }
      servers[index] = server
    } else {
      servers.append(server)
    }
    if reset {
      let removed = jobs.filter { $0.location.server?.id == oldID }
      jobs.removeAll { $0.location.server?.id == oldID }
      recent.removeAll { $0.server?.id == oldID }
      if lastClaim?.location.server?.id == oldID || removed.contains(where: { $0.id == lastClaim?.jobID }) {
        lastClaim = nil
        continueDismissed = nil
      }
      return removed
    }
    for i in recent.indices where recent[i].server?.id == oldID {
      recent[i].server = server
    }
    for i in jobs.indices where jobs[i].location.server?.id == oldID {
      jobs[i].location.server = server
    }
    if lastClaim?.location.server?.id == oldID { lastClaim?.location.server = server }
    return []
  }

  func save() throws {
    try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
    try JSONEncoder().encode(self).write(to: Self.file, options: .atomic)
  }
}
