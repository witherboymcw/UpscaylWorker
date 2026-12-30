import Foundation

struct Server: Identifiable, Codable, Equatable {
  var id = UUID()
  var name = "", host = "", port = 445, share = "", path = ""
  var guest = false, sign = true, encrypt = false
  var serverGUID: Data?

  // Older saved connections have no GUID. Remember their first successful login
  // so an address change can still be recognized after the old address goes offline.
  var identityKey: String { "SMB.identity.\(id).\(host).\(port)" }
  var knownGUID: Data? { serverGUID ?? UserDefaults.standard.data(forKey: identityKey) }

  func probeGUID() -> Data? {
    guard !host.isEmpty, (1...65535).contains(port) else { return nil }
    let name = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    var bytes = [UInt8](repeating: 0, count: 16)
    guard worker_server_guid("\(name):\(port)", &bytes) != 0,
      bytes.contains(where: { $0 != 0 }), bytes.contains(where: { $0 != 255 })
    else { return nil }
    return Data(bytes)
  }

  enum Change { case keep, share, machine, unknown }

  func change(from old: Server, previousID: Data?) -> Change {
    if let previousID, let serverGUID {
      if previousID != serverGUID { return .machine }
    } else if host.caseInsensitiveCompare(old.host) != .orderedSame || port != old.port {
      return .unknown
    }
    return share.caseInsensitiveCompare(old.share) == .orderedSame ? .keep : .share
  }
}

struct Credentials: Codable {
  var user = "", password = "", domain = ""
}

// A context is leased exclusively for a whole operation, including close.
final class Network: Storage, @unchecked Sendable {
  let distributed = true
  let retryTransient = true
  let isDisposableTest: Bool
  private let config: Server, auth: Credentials
  private let timeoutSeconds: Int32
  private let maxRetryAttempts: Int
  private let lock = NSLock()
  private var idle = [OpaquePointer]()
  var report: @Sendable (String) -> Void = { _ in }
  var onBytesTransferred: @Sendable (_ down: Int, _ up: Int) -> Void = { _, _ in }

  init(
    _ config: Server,
    _ auth: Credentials,
    timeoutSeconds: Int32 = 30,
    maxRetryAttempts: Int = 3,
    isDisposableTest: Bool = false
  ) {
    self.config = config
    self.auth = auth
    self.timeoutSeconds = max(5, timeoutSeconds)
    self.maxRetryAttempts = max(0, maxRetryAttempts)
    self.isDisposableTest = isDisposableTest
  }

  deinit { idle.forEach { smb2_destroy_context($0) } }

  private func connect() throws -> OpaquePointer {
    guard !config.host.isEmpty, (1...65535).contains(config.port), !config.share.isEmpty,
      !config.share.contains("/"), !config.share.contains("\\"),
      let ctx = smb2_init_context()
    else { throw Failure("Check server, port and share") }
    smb2_set_timeout(ctx, timeoutSeconds)
    smb2_set_security_mode(ctx, 1)
    smb2_set_sign(ctx, config.sign && !config.guest ? 1 : 0)
    smb2_set_seal(ctx, config.encrypt ? 1 : 0)
    smb2_set_password(ctx, config.guest ? "" : auth.password)
    smb2_set_domain(ctx, config.guest ? "" : auth.domain)
    let host =
      config.host.contains(":") && !config.host.hasPrefix("[") ? "[\(config.host)]" : config.host
    let result = smb2_connect_share(
      ctx, host + ":\(config.port)", config.share, config.guest ? "Guest" : auth.user)
    if result != 0 {
      let status = UInt32(bitPattern: smb2_get_nterror(ctx))
      smb2_destroy_context(ctx)
      let endpoint = "\(host):\(config.port)"
      if status == 0xC000006D {  // STATUS_LOGON_FAILURE maps to ECONNREFUSED in libsmb2.
        throw Failure("SMB login rejected by \(endpoint). Check the username, password and domain, or confirm guest access is enabled on the server.")
      }
      if result == -ECONNREFUSED && status == 0 {
        throw IOFailure(code: ECONNREFUSED, path: "Network connection to \(endpoint)")
      }
      throw IOFailure(code: result == -1 ? EIO : -result, path: "Connecting to \(config.name)")
    }
    if let raw = smb2_get_server_guid(ctx) {
      let actual = Data(bytes: raw, count: 16)
      if let expected = config.knownGUID, actual != expected {
        smb2_destroy_context(ctx)
        throw Failure("The SMB server identity changed. Review the saved connection before continuing.")
      }
      if config.knownGUID == nil, actual.contains(where: { $0 != 0 }), actual.contains(where: { $0 != 255 }) {
        UserDefaults.standard.set(actual, forKey: config.identityKey)
      }
    }
    return ctx
  }

  private func session<T>(retry: Bool = true, _ op: (OpaquePointer) throws -> T) throws -> T {
    var attempt = 0
    while true {
      var leased = lock.withLock { idle.popLast() }
      do {
        if leased == nil { leased = try connect() }
        let ctx = leased!
        let value = try op(ctx)
        if smb2_get_fd(ctx) >= 0 {
          lock.withLock { idle.append(ctx) }
        } else {
          smb2_destroy_context(ctx)
        }
        return value
      } catch {
        if let ctx = leased { smb2_destroy_context(ctx) }
        guard retry || leased == nil, let failure = error as? IOFailure, failure.transient,
          attempt < maxRetryAttempts
        else { throw error }
        report("Reconnecting — \(failure.localizedDescription)")
        Thread.sleep(forTimeInterval: min(16.0, Double(1 << attempt)))
        attempt += 1
      }
    }
  }

  private func path(_ s: String) throws -> String {
    try checked(join(config.path, s), smb: true).trimmingCharacters(
      in: CharacterSet(charactersIn: "/"))
  }

  private func check(_ result: Int32, _ p: String) throws {
    if result < 0 { throw IOFailure(code: -result, path: p) }
  }

  private func last(_ ctx: OpaquePointer, _ p: String) -> IOFailure {
    let n = smb2_get_nterror(ctx)
    return IOFailure(code: n == 0 ? EIO : nterror_to_errno(UInt32(bitPattern: n)), path: p)
  }

  private func entry(_ name: String, _ s: smb2_stat_64) -> Entry {
    let kind: Entry.Kind =
      s.smb2_attributes & 0x400 != 0
      ? .other
      : s.smb2_type == SMB2_TYPE_FILE
        ? .file : s.smb2_type == SMB2_TYPE_DIRECTORY ? .directory : .other
    return Entry(
      name: name, kind: kind,
      ns: Int64(bitPattern: s.smb2_mtime &* 1_000_000_000 &+ s.smb2_mtime_nsec),
      size: Int(clamping: s.smb2_size))
  }

  func shares() throws -> [String] {
    var c = config
    c.share = "IPC$"
    return try Network(c, auth, timeoutSeconds: timeoutSeconds, maxRetryAttempts: 1).session { ctx in
      guard let reply = smb2_share_enum_sync(ctx, SMB2_SHARE_INFO_1) else {
        throw last(ctx, "Listing shares")
      }
      defer { smb2_free_data(ctx, reply) }
      return (0..<Int(reply.pointee.entries_read)).compactMap { i in
        let share = reply.pointee.share_info.info_1[i]
        return share.type & 3 == 0 ? String(cString: share.netname) : nil
      }
    }
  }

  func list(_ p: String) throws -> [Entry] {
    try session { ctx in
      guard let d = smb2_opendir(ctx, try path(p)) else {
        throw last(ctx, p.isEmpty ? "Opening share" : p)
      }
      defer { smb2_closedir(ctx, d) }
      var entries = [Entry]()
      while let next = smb2_readdir(ctx, d)?.pointee {
        guard let name = String(validatingUTF8: next.name), name != ".", name != "..",
          !name.contains("/"), !name.contains("\\")
        else { continue }
        entries.append(entry(name, next.st))
      }
      return entries
    }
  }

  func info(_ p: String) throws -> Entry? {
    try session { ctx in
      var s = smb2_stat_64()
      let r = smb2_stat(ctx, try path(p), &s)
      if r == -ENOENT { return nil }
      try check(r, p)
      return entry(String(p.split(separator: "/").last ?? ""), s)
    }
  }

  func mkdir(_ p: String) throws {
    try session(retry: false) { try check(smb2_mkdir($0, try path(p)), p) }
  }

  func remove(_ p: String, directory: Bool) throws {
    let file = try path(p)
    try session(retry: false) {
      try check(directory ? smb2_rmdir($0, file) : smb2_unlink($0, file), p)
    }
  }

  func move(_ from: String, _ to: String, replace: Bool) throws {
    // Never blindly replay a rename after a lost reply.
    try session(retry: false) {
      try check(oxi_move($0, try path(from), try path(to), replace ? 1 : 0), from + " → " + to)
    }
  }

  func read(_ p: String, size: Int) throws -> Data {
    try session { ctx in
      guard let file = smb2_open(ctx, try path(p), O_RDONLY) else { throw last(ctx, p) }
      var data = Data(count: size)
      do {
        try data.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
          var n = 0
          while n < size {
            let count = min(Int(smb2_get_max_read_size(ctx)), size - n, 1 << 20)
            let r = smb2_pread(
              ctx, file, buf.baseAddress!.advanced(by: n).assumingMemoryBound(to: UInt8.self),
              UInt32(count), UInt64(n))
            try check(r, p)
            guard r > 0 else { throw Failure("Short read — \(p)") }
            n += Int(r)
            onBytesTransferred(Int(r), 0)
          }
        }
      } catch {
        _ = smb2_close(ctx, file)
        throw error
      }
      try check(smb2_close(ctx, file), p)
      return data
    }
  }

  func write(_ p: String, data: Data) throws {
    try session(retry: false) { ctx in
      guard let file = smb2_open(ctx, try path(p), O_WRONLY | O_CREAT | O_EXCL) else {
        throw last(ctx, p)
      }
      do {
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
          var n = 0
          while n < data.count {
            let count = min(Int(smb2_get_max_write_size(ctx)), data.count - n, 1 << 20)
            let r = smb2_pwrite(
              ctx, file, buf.baseAddress!.advanced(by: n).assumingMemoryBound(to: UInt8.self),
              UInt32(count), UInt64(n))
            try check(r, p)
            guard r > 0 else { throw Failure("Short write — \(p)") }
            n += Int(r)
            onBytesTransferred(0, Int(r))
          }
        }
        try check(smb2_fsync(ctx, file), p)
      } catch {
        _ = smb2_close(ctx, file)
        throw error
      }
      try check(smb2_close(ctx, file), p)
    }
  }

  func readToFile(_ p: String, size: Int, destination: URL) throws {
    try session { ctx in
      guard let file = smb2_open(ctx, try path(p), O_RDONLY) else { throw last(ctx, p) }
      _ = unlink(destination.path)
      let outFD = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
      guard outFD >= 0 else {
        _ = smb2_close(ctx, file)
        throw IOFailure(code: errno, path: destination.path)
      }
      let outHandle = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
      do {
        let chunkLimit = min(Int(smb2_get_max_read_size(ctx)), 1 << 20)
        var buffer = [UInt8](repeating: 0, count: max(1, chunkLimit))
        var n = 0
        while n < size {
          let count = min(chunkLimit, size - n)
          let r = buffer.withUnsafeMutableBufferPointer { ptr in
            smb2_pread(ctx, file, ptr.baseAddress!, UInt32(count), UInt64(n))
          }
          try check(r, p)
          guard r > 0 else { throw Failure("Short read — \(p)") }
          try outHandle.write(contentsOf: buffer[0..<Int(r)])
          n += Int(r)
          onBytesTransferred(Int(r), 0)
        }
        try outHandle.synchronize()
        try outHandle.close()
      } catch {
        try? outHandle.close()
        _ = unlink(destination.path)
        _ = smb2_close(ctx, file)
        throw error
      }
      try check(smb2_close(ctx, file), p)
    }
  }

  func writeFromFile(_ p: String, source: URL) throws {
    let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
    let totalSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
    let inFD = open(source.path, O_RDONLY | O_NOFOLLOW)
    guard inFD >= 0 else { throw IOFailure(code: errno, path: source.path) }
    let inHandle = FileHandle(fileDescriptor: inFD, closeOnDealloc: true)
    defer { try? inHandle.close() }

    try session(retry: false) { ctx in
      guard let file = smb2_open(ctx, try path(p), O_WRONLY | O_CREAT | O_EXCL) else {
        throw last(ctx, p)
      }
      do {
        let chunkLimit = min(Int(smb2_get_max_write_size(ctx)), 1 << 20)
        var offset = 0
        while offset < totalSize {
          guard let chunk = try inHandle.read(upToCount: chunkLimit), !chunk.isEmpty else {
            throw Failure("Unexpected EOF reading \(source.lastPathComponent)")
          }
          var written = 0
          try chunk.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            while written < chunk.count {
              let r = smb2_pwrite(
                ctx, file,
                buf.baseAddress!.advanced(by: written).assumingMemoryBound(to: UInt8.self),
                UInt32(chunk.count - written), UInt64(offset + written))
              try check(r, p)
              guard r > 0 else { throw Failure("Short write — \(p)") }
              written += Int(r)
              onBytesTransferred(0, Int(r))
            }
          }
          offset += written
        }
        try check(smb2_fsync(ctx, file), p)
      } catch {
        _ = smb2_close(ctx, file)
        throw error
      }
      try check(smb2_close(ctx, file), p)
    }
  }
}
