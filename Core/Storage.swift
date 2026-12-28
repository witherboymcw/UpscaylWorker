import Darwin
import Foundation

struct Failure: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct IOFailure: LocalizedError {
  let code: Int32
  let path: String
  var transient: Bool {
    [
      EIO, ETIMEDOUT, ENOTCONN, ECONNRESET, ECONNREFUSED, EPIPE, ENETDOWN, ENETUNREACH,
      EHOSTUNREACH, EHOSTDOWN, ENETRESET, ESHUTDOWN, ENXIO, ECONNABORTED, EAGAIN, EBUSY,
    ].contains(code)
  }
  var errorDescription: String? { "\(path) — \(String(cString: strerror(code))) (\(code))" }
}

struct Entry: Codable, Equatable, Identifiable {
  enum Kind: String, Codable { case file, directory, other }
  let name: String
  let kind: Kind
  let ns: Int64
  let size: Int
  var id: Data { Data(name.utf8) }

  static let supportedExtensions: Set<String> = [".png", ".jpg", ".jpeg", ".webp"]

  var isSupportedImage: Bool {
    guard kind == .file, !name.hasPrefix(".") else { return false }
    let ext = "." + (name as NSString).pathExtension.lowercased()
    return Self.supportedExtensions.contains(ext)
  }

  var isPNG: Bool {
    kind == .file && !name.hasPrefix(".") && name.lowercased().hasSuffix(".png")
  }

  var stem: String {
    (name as NSString).deletingPathExtension
  }

  /// NFC-normalized, casefolded stem matching `animeupscayl.zsh`'s `image_key()`.
  var imageKey: String {
    stem.precomposedStringWithCanonicalMapping.lowercased()
  }

  static func == (a: Self, b: Self) -> Bool {
    a.ns == b.ns && a.size == b.size && a.kind == b.kind && a.name.utf8.elementsEqual(b.name.utf8)
  }

  static func sortedImages(_ entries: [Self]) -> [Self] {
    entries.filter(\.isSupportedImage).sorted {
      $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
    }
  }
}

func checked(_ path: String, smb: Bool = false) throws -> String {
  guard !path.contains("\0"), !path.hasPrefix("/"),
    !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
    !smb || (!path.contains("\\") && !path.contains(":"))
  else { throw Failure("Unsafe relative path \(path)") }
  return path
}

func join(_ base: String, _ name: String) -> String {
  base.isEmpty ? name : base + "/" + name
}

func parentPath(_ path: String) -> (parent: String, name: String)? {
  let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
  guard !trimmed.isEmpty else { return nil }
  let parts = trimmed.split(separator: "/").map(String.init)
  guard let last = parts.last else { return nil }
  let parent = parts.dropLast().joined(separator: "/")
  return (parent, last)
}

protocol Storage: AnyObject, Sendable {
  var distributed: Bool { get }
  var isDisposableTest: Bool { get }
  var retryTransient: Bool { get }
  func list(_ path: String) throws -> [Entry]
  func info(_ path: String) throws -> Entry?
  func mkdir(_ path: String) throws
  func move(_ from: String, _ to: String, replace: Bool) throws
  func remove(_ path: String, directory: Bool) throws
  func read(_ path: String, size: Int) throws -> Data
  func write(_ path: String, data: Data) throws
  func readToFile(_ path: String, size: Int, destination: URL) throws
  func writeFromFile(_ path: String, source: URL) throws
  func availableBytes(_ path: String) -> Int64?
}

extension Storage {
  var isDisposableTest: Bool { false }
  var retryTransient: Bool { false }

  func ensure(_ path: String) throws {
    do { try mkdir(path) } catch {
      guard try info(path)?.kind == .directory else { throw error }
    }
  }

  func readToFile(_ path: String, size: Int, destination: URL) throws {
    let data = try read(path, size: size)
    try data.write(to: destination, options: .atomic)
  }

  func writeFromFile(_ path: String, source: URL) throws {
    let data = try Data(contentsOf: source, options: .mappedIfSafe)
    try write(path, data: data)
  }

  func availableBytes(_ path: String) -> Int64? { nil }
}

final class Disk: Storage, @unchecked Sendable {
  let root: URL
  let distributed: Bool
  let isDisposableTest: Bool
  private let scope: URL?

  init(_ root: URL, distributed: Bool = false, isDisposableTest: Bool = false, scope: URL? = nil) {
    self.root = root
    self.distributed = distributed
    self.isDisposableTest = isDisposableTest
    self.scope = scope
  }

  deinit { scope?.stopAccessingSecurityScopedResource() }

  func url(_ path: String) throws -> URL {
    let path = try checked(path)
    var u = root
    for part in path.split(separator: "/").dropLast() {
      u.appendPathComponent(String(part))
      var st = stat()
      // A peer can rename a batch between listing it and inspecting its children.
      guard lstat(u.path, &st) == 0 else {
        throw IOFailure(code: errno, path: path)
      }
      guard st.st_mode & S_IFMT == S_IFDIR else {
        throw Failure("Unavailable or unsafe directory \(part)")
      }
    }
    return path.isEmpty ? root : root.appendingPathComponent(path)
  }

  func info(_ path: String) throws -> Entry? {
    let u = try url(path)
    var st = stat()
    if lstat(u.path, &st) != 0 {
      if errno == ENOENT { return nil }
      throw IOFailure(code: errno, path: path)
    }
    let mode = st.st_mode & S_IFMT
    return Entry(
      name: u.lastPathComponent,
      kind: mode == S_IFREG ? .file : mode == S_IFDIR ? .directory : .other,
      ns: Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec),
      size: Int(st.st_size))
  }

  func list(_ path: String) throws -> [Entry] {
    guard let entry = try info(path) else { throw IOFailure(code: ENOENT, path: path) }
    guard entry.kind == .directory else {
      throw Failure("Folder unavailable. Reconnect or choose it again.")
    }
    let names: [String]
    do {
      names = try FileManager.default.contentsOfDirectory(atPath: url(path).path)
    } catch CocoaError.fileReadNoSuchFile {
      // A competing worker can rename a batch between the stat and the listing.
      throw IOFailure(code: ENOENT, path: path)
    }
    return try names.compactMap {
      try info(join(path, $0))
    }
  }

  func mkdir(_ path: String) throws {
    if Darwin.mkdir(try url(path).path, 0o755) != 0 { throw IOFailure(code: errno, path: path) }
  }

  func move(_ from: String, _ to: String, replace: Bool) throws {
    guard distributed else { throw Failure("This provider does not guarantee atomic moves") }
    if renamex_np(try url(from).path, try url(to).path, replace ? 0 : UInt32(RENAME_EXCL)) != 0 {
      throw IOFailure(code: errno, path: from)
    }
  }

  func remove(_ path: String, directory: Bool) throws {
    guard distributed else { throw Failure("Copy-only location") }
    let p = try url(path).path
    if (directory ? rmdir(p) : unlink(p)) != 0 { throw IOFailure(code: errno, path: path) }
  }

  func read(_ path: String, size: Int) throws -> Data {
    let u = try url(path)
    func load(_ file: URL) throws -> Data {
      let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
      guard fd >= 0 else { throw IOFailure(code: errno, path: path) }
      let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? h.close() }
      guard let d = try h.read(upToCount: size + 1), d.count == size else {
        throw Failure("Changed during read — \(path)")
      }
      return d
    }
    if distributed { return try load(u) }
    var result: Result<Data, Error>?
    var error: NSError?
    NSFileCoordinator().coordinate(readingItemAt: u, options: [], error: &error) { scoped in
      result = Result { try load(scoped) }
    }
    if let error { throw error }
    guard let result else { throw Failure("Could not read \(path)") }
    return try result.get()
  }

  func write(_ path: String, data: Data) throws {
    let u = try url(path)
    func store(_ file: URL) throws {
      let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
      guard fd >= 0 else { throw IOFailure(code: errno, path: path) }
      let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try h.write(contentsOf: data)
      try h.synchronize()
      try h.close()
    }
    if distributed { return try store(u) }
    var result: Result<Void, Error>?
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: u, options: [], error: &error) { scoped in
      result = Result { try store(scoped) }
    }
    if let error { throw error }
    guard let result else { throw Failure("Could not write \(path)") }
    try result.get()
  }

  func readToFile(_ path: String, size: Int, destination: URL) throws {
    let u = try url(path)
    func copyStream(_ file: URL) throws {
      let inFD = open(file.path, O_RDONLY | O_NOFOLLOW)
      guard inFD >= 0 else { throw IOFailure(code: errno, path: path) }
      let inHandle = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)
      defer { try? inHandle.close() }

      _ = unlink(destination.path)
      let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
      guard outFD >= 0 else { throw IOFailure(code: errno, path: destination.path) }
      let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
      defer { try? outHandle.close() }

      var total = 0
      while let chunk = try inHandle.read(upToCount: 1 << 20), !chunk.isEmpty {
        try outHandle.write(contentsOf: chunk)
        total += chunk.count
        if total > size { throw Failure("Changed during read — \(path)") }
      }
      if total != size { throw Failure("Changed during read — \(path)") }
      try outHandle.synchronize()
    }
    if distributed { return try copyStream(u) }
    var result: Result<Void, Error>?
    var error: NSError?
    NSFileCoordinator().coordinate(readingItemAt: u, options: [], error: &error) { scoped in
      result = Result { try copyStream(scoped) }
    }
    if let error { throw error }
    guard let result else { throw Failure("Could not read \(path)") }
    try result.get()
  }

  func writeFromFile(_ path: String, source: URL) throws {
    let u = try url(path)
    func copyStream(_ dest: URL) throws {
      let inFD = open(source.path, O_RDONLY | O_NOFOLLOW)
      guard inFD >= 0 else { throw IOFailure(code: errno, path: source.path) }
      let inHandle = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)
      defer { try? inHandle.close() }

      let outFD = open(dest.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
      guard outFD >= 0 else { throw IOFailure(code: errno, path: path) }
      let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
      do {
        while let chunk = try inHandle.read(upToCount: 1 << 20), !chunk.isEmpty {
          try outHandle.write(contentsOf: chunk)
        }
        try outHandle.synchronize()
        try outHandle.close()
      } catch {
        try? outHandle.close()
        _ = unlink(dest.path)
        throw error
      }
    }
    if distributed { return try copyStream(u) }
    var result: Result<Void, Error>?
    var error: NSError?
    NSFileCoordinator().coordinate(writingItemAt: u, options: [], error: &error) { scoped in
      result = Result { try copyStream(scoped) }
    }
    if let error { throw error }
    guard let result else { throw Failure("Could not write \(path)") }
    try result.get()
  }

  func availableBytes(_ path: String) -> Int64? {
    let target = (try? url(path)) ?? root
    let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
      return important
    }
    if let cap = values?.volumeAvailableCapacity {
      return Int64(cap)
    }
    return nil
  }
}
