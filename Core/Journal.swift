import Foundation

struct FrameResultRecord: Codable, Identifiable, Equatable {
  var id: String { sourceName }
  let sourceName: String
  let outputName: String
  let inputSize: Int
  let outputSize: Int
  let elapsedSeconds: Double
  let completedAt: Date
}

struct ActiveClaimRecord: Codable, Equatable {
  enum State: String, Codable {
    case claiming   // Persisted BEFORE remote rename
    case claimed    // Confirmed owned on remote
    case releasing  // Persisted BEFORE returning remaining inputs individually
  }
  let blobName: String
  let workName: String
  var state: State
  var stagingDir: String?
  var updatedAt: Date
}

struct InFlightFrameRecord: Codable, Equatable {
  enum Stage: String, Codable {
    case downloading
    case upscaling
    case uploading
    case uploaded   // Staged on remote, not yet published
    case published  // Published to out/<name>.png, source not yet archived
    case archived   // Source moved to done/<name>
  }
  let sourceName: String
  let outputName: String
  var stagedRemotePath: String?
  var stage: Stage
  var outputSize: Int?
  var updatedAt: Date
}

struct Journal: Codable {
  var claim: ActiveClaimRecord?
  var frame: InFlightFrameRecord?
  var sourceTotal: Int?
  var completedCount = 0
  var skippedCount = 0
  var failedCount = 0
  var totalElapsedSeconds: Double = 0

  static func load(from folder: URL) throws -> Journal {
    let url = folder.appendingPathComponent("state.json")
    guard FileManager.default.fileExists(atPath: url.path) else { return Journal() }
    return try JSONDecoder().decode(Journal.self, from: Data(contentsOf: url))
  }

  func save(to folder: URL) throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("state.json")
    try JSONEncoder().encode(self).write(to: url, options: .atomic)
  }
}

enum ImageValidator {
  static let pngHeader: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
  static let pngIEND: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]

  static func validateLocalFile(_ url: URL, requirePNG: Bool = false) throws {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw IOFailure(code: errno, path: url.lastPathComponent) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }

    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    guard size > 0 else { throw Failure("Empty file: \(url.lastPathComponent)") }

    let isPNG = requirePNG || url.pathExtension.lowercased() == "png"
    if isPNG {
      guard size >= 20 else { throw Failure("PNG is incomplete or corrupted: \(url.lastPathComponent)") }
      guard let header = try handle.read(upToCount: 8), Array(header) == pngHeader else {
        throw Failure("Invalid PNG header: \(url.lastPathComponent)")
      }
      try handle.seek(toOffset: UInt64(size - 12))
      guard let trailer = try handle.read(upToCount: 12), Array(trailer) == pngIEND else {
        throw Failure("PNG is incomplete or corrupted: \(url.lastPathComponent)")
      }
    }
  }

  static func validateRemotePNG(_ storage: Storage, path: String, entry: Entry) throws {
    guard entry.size >= 20 else {
      throw Failure("Remote PNG is incomplete or corrupted: \(path)")
    }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aus-val-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: tmp) }
    try storage.readToFile(path, size: entry.size, destination: tmp)
    try validateLocalFile(tmp, requirePNG: true)
  }
}
