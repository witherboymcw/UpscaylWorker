import Foundation
import Darwin
#if os(iOS)
import os
#endif
import UpscaylNative

public enum UpscaleDevice: String, Sendable, Codable {
    case automatic
    case gpu
    case cpu
}

public struct UpscaleConfiguration: Sendable {
    public let modelName: String
    public let scale: Int
    public let tileSize: Int
    public let device: UpscaleDevice

    public init(
        scale: Int = 2,
        tileSize: Int = 0,
        device: UpscaleDevice = .automatic,
        modelName: String = "digital-art-4x"
    ) {
        self.modelName = modelName
        self.scale = scale
        self.tileSize = tileSize
        self.device = device
    }
}

public struct UpscaleEngineInfo: Sendable {
    public let deviceName: String
    public let backend: String
    public let modelName: String
    public let supportsGPU: Bool
    public let supportsCPU: Bool
}

public struct UpscaleResult: Sendable {
    public let width: Int
    public let height: Int
    public let elapsedSeconds: Double
}

public enum UpscaleEngineError: LocalizedError, Sendable {
    case invalidConfiguration(String)
    case notPrepared
    case operationInProgress
    case invalidInput(String)
    case outputExists(URL)
    case backend(String)
    case native(String)
    case output(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let reason):
            return "Invalid upscaling configuration: \(reason)"
        case .notPrepared:
            return "The upscaling engine has not been prepared."
        case .operationInProgress:
            return "This engine is already processing an image."
        case .invalidInput(let reason):
            return "The input image could not be processed: \(reason)"
        case .outputExists(let url):
            return "The output file already exists: \(url.path)"
        case .backend(let reason):
            return "The requested inference backend is unavailable: \(reason)"
        case .native(let reason):
            return "NCNN inference failed: \(reason)"
        case .output(let reason):
            return "The PNG output could not be committed: \(reason)"
        }
    }
}

public actor UpscaleEngine {
    public static let availableModels: [String] = [
        "digital-art-4x", "high-fidelity-4x", "remacri-4x", "ultramix-balanced-4x",
        "ultrasharp-4x", "upscayl-lite-4x", "upscayl-standard-4x"
    ].filter { name in
        ["bin", "param"].allSatisfy { Bundle.module.url(forResource: name, withExtension: $0) != nil }
    }
    private var configuration: UpscaleConfiguration?
    private var session: NativeSession?
    private var activeTask: Task<NativeOutput, Error>?
    private nonisolated let cancellation = CancellationControl()

    public init() {}

    public func prepare(
        configuration: UpscaleConfiguration
    ) async throws -> UpscaleEngineInfo {
        guard configuration.scale == 2 || configuration.scale == 4 else {
            throw UpscaleEngineError.invalidConfiguration("scale must be 2 or 4")
        }
        guard [0, 64, 128, 256, 512].contains(configuration.tileSize) else {
            throw UpscaleEngineError.invalidConfiguration(
                "tileSize must be 0, 64, 128, 256, or 512"
            )
        }
        guard activeTask == nil else {
            throw UpscaleEngineError.operationInProgress
        }

        guard Self.availableModels.contains(configuration.modelName) else {
            throw UpscaleEngineError.backend("Model unavailable: \(configuration.modelName)")
        }
        if self.configuration?.device == configuration.device,
           self.configuration?.modelName == configuration.modelName,
           self.configuration?.tileSize == configuration.tileSize, let session {
            self.configuration = configuration
            return try session.info(modelName: configuration.modelName)
        }

        releaseSession()
        try Task.checkCancellation()

        guard let paramURL = Bundle.module.url(
            forResource: configuration.modelName,
            withExtension: "param"
        ), let modelURL = Bundle.module.url(
            forResource: configuration.modelName,
            withExtension: "bin"
        ) else {
            throw UpscaleEngineError.backend(
                "The \(configuration.modelName) NCNN model files are missing from the package resources."
            )
        }

        let newSession = try NativeSession(
            paramURL: paramURL,
            modelURL: modelURL,
            device: configuration.device,
            tileSize: configuration.tileSize
        )
        do {
            try Task.checkCancellation()
        } catch {
            newSession.destroy()
            throw error
        }
        self.session = newSession
        self.configuration = configuration
        cancellation.setSession(newSession)
        return try newSession.info(modelName: configuration.modelName)
    }

    public func upscale(
        input: URL,
        output: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> UpscaleResult {
        guard activeTask == nil else {
            throw UpscaleEngineError.operationInProgress
        }
        guard let session, let configuration else {
            throw UpscaleEngineError.notPrepared
        }
        guard input.isFileURL, output.isFileURL else {
            throw UpscaleEngineError.invalidInput("input and output must be local file URLs")
        }
        guard input.standardizedFileURL != output.standardizedFileURL else {
            throw UpscaleEngineError.invalidInput("input and output must be different files")
        }
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw UpscaleEngineError.invalidInput("the input file does not exist")
        }
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw UpscaleEngineError.outputExists(output)
        }
        try Task.checkCancellation()

        session.clearCancellation()
        #if os(macOS)
        let priority = TaskPriority.medium
        #else
        let priority = Task.currentPriority
        #endif
        #if os(iOS)
        // Re-evaluate Auto for each frame. Zero uses the native 64-pixel default.
        let tileSize: Int
        if configuration.tileSize == 0, configuration.device != .cpu {
            let available = os_proc_available_memory()
            tileSize = available >= (3 << 30) ? 256 : (available >= (1 << 30) ? 128 : 64)
        } else {
            tileSize = configuration.tileSize
        }
        #else
        let tileSize = configuration.tileSize
        #endif
        let task = Task.detached(priority: priority) {
            try session.process(
                input: input,
                scale: configuration.scale,
                tileSize: tileSize,
                progress: progress
            )
        }
        activeTask = task

        do {
            let nativeOutput = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                self.cancellation.cancel()
            }
            try Task.checkCancellation()
            let result = try commit(nativeOutput, to: output)
            activeTask = nil
            return result
        } catch {
            activeTask = nil
            if Task.isCancelled || error is CancellationError {
                throw CancellationError()
            }
            throw error
        }
    }

    public nonisolated func cancel() {
        cancellation.cancel()
    }

    public func shutdown() async {
        if let activeTask {
            cancellation.cancel()
            _ = try? await activeTask.value
            self.activeTask = nil
        }
        releaseSession()
    }

    private func releaseSession() {
        cancellation.setSession(nil)
        session?.destroy()
        session = nil
        configuration = nil
    }

    private func commit(_ output: NativeOutput, to destination: URL) throws -> UpscaleResult {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw UpscaleEngineError.output("could not create the destination directory: \(error.localizedDescription)")
        }

        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".upscayl-\(UUID().uuidString).png")
        defer { try? manager.removeItem(at: temporary) }

        do {
            try output.png.write(to: temporary, options: [.atomic])
        } catch {
            throw UpscaleEngineError.output("could not write the staged PNG: \(error.localizedDescription)")
        }

        guard Self.isCompletePNG(output.png) else {
            throw UpscaleEngineError.output("the native backend returned an invalid PNG")
        }

        let result = link(temporary.path, destination.path)
        guard result == 0 else {
            if errno == EEXIST {
                throw UpscaleEngineError.outputExists(destination)
            }
            throw UpscaleEngineError.output(
                "atomic no-overwrite publication failed: \(String(cString: strerror(errno)))"
            )
        }

        return UpscaleResult(
            width: output.width,
            height: output.height,
            elapsedSeconds: output.elapsedSeconds
        )
    }

    private static func isCompletePNG(_ data: Data) -> Bool {
        let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
        let endChunk: [UInt8] = [0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]
        return data.count >= signature.count + endChunk.count &&
            data.prefix(signature.count).elementsEqual(signature) &&
            data.suffix(endChunk.count).elementsEqual(endChunk)
    }
}

private struct NativeOutput: Sendable {
    let png: Data
    let width: Int
    let height: Int
    let elapsedSeconds: Double
}

private final class CancellationControl: @unchecked Sendable {
    private let lock = NSLock()
    private var session: NativeSession?

    func setSession(_ session: NativeSession?) {
        lock.lock()
        self.session = session
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        session?.cancel()
        lock.unlock()
    }
}

private final class NativeSession: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: OpaquePointer?

    init(
        paramURL: URL,
        modelURL: URL,
        device: UpscaleDevice,
        tileSize: Int
    ) throws {
        var errorBuffer = [CChar](repeating: 0, count: 2048)
        let nativeDevice: Int32
        switch device {
        case .automatic:
            nativeDevice = Int32(UP_NATIVE_DEVICE_AUTOMATIC)
        case .gpu:
            nativeDevice = Int32(UP_NATIVE_DEVICE_GPU)
        case .cpu:
            nativeDevice = Int32(UP_NATIVE_DEVICE_CPU)
        }

        let created = paramURL.path.withCString { paramPath in
            modelURL.path.withCString { modelPath in
                up_native_create(
                    paramPath,
                    modelPath,
                    nativeDevice,
                    Int32(tileSize),
                    &errorBuffer,
                    errorBuffer.count
                )
            }
        }
        guard let created else {
            throw UpscaleEngineError.backend(Self.message(from: errorBuffer))
        }
        handle = created
    }

    func info(modelName: String) throws -> UpscaleEngineInfo {
        guard let handle else {
            throw UpscaleEngineError.notPrepared
        }

        var deviceName = [CChar](repeating: 0, count: 256)
        var backendName = [CChar](repeating: 0, count: 128)
        var supportsGPU: Int32 = 0
        var supportsCPU: Int32 = 0
        var errorBuffer = [CChar](repeating: 0, count: 2048)
        let status = up_native_get_info(
            handle,
            &deviceName,
            deviceName.count,
            &backendName,
            backendName.count,
            &supportsGPU,
            &supportsCPU,
            &errorBuffer,
            errorBuffer.count
        )
        guard status == 0 else {
            throw UpscaleEngineError.native(Self.message(from: errorBuffer))
        }

        return UpscaleEngineInfo(
            deviceName: Self.message(from: deviceName),
            backend: Self.message(from: backendName),
            modelName: modelName,
            supportsGPU: supportsGPU != 0,
            supportsCPU: supportsCPU != 0
        )
    }

    func process(
        input: URL,
        scale: Int,
        tileSize: Int,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> NativeOutput {
        guard let handle else {
            throw UpscaleEngineError.notPrepared
        }

        var pngBytes: UnsafeMutablePointer<UInt8>?
        var pngLength = 0
        var width: Int32 = 0
        var height: Int32 = 0
        var errorBuffer = [CChar](repeating: 0, count: 2048)
        let progressBox = ProgressBox(handler: progress)
        let progressContext = Unmanaged.passUnretained(progressBox).toOpaque()
        let started = ProcessInfo.processInfo.systemUptime
        let status = input.path.withCString { path in
            up_native_process_png(
                handle,
                path,
                Int32(scale),
                Int32(tileSize),
                nativeProgress,
                progressContext,
                &pngBytes,
                &pngLength,
                &width,
                &height,
                &errorBuffer,
                errorBuffer.count
            )
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        guard status == 0 else {
            if status == Int32(UP_NATIVE_CANCELLED) {
                throw CancellationError()
            }
            throw UpscaleEngineError.native(Self.message(from: errorBuffer))
        }
        guard let pngBytes, pngLength > 0 else {
            throw UpscaleEngineError.native("the inference backend returned an empty PNG")
        }
        let png = Data(
            bytesNoCopy: UnsafeMutableRawPointer(pngBytes),
            count: pngLength,
            deallocator: .custom { pointer, _ in
                up_native_free_buffer(pointer)
            }
        )

        return NativeOutput(
            png: png,
            width: Int(width),
            height: Int(height),
            elapsedSeconds: elapsed
        )
    }

    func clearCancellation() {
        guard let handle else { return }
        up_native_clear_cancel(handle)
    }

    func cancel() {
        lock.lock()
        if let handle {
            up_native_cancel(handle)
        }
        lock.unlock()
    }

    func destroy() {
        lock.lock()
        if let handle {
            up_native_destroy(handle)
            self.handle = nil
        }
        lock.unlock()
    }

    private static func message(from buffer: [CChar]) -> String {
        let message = buffer.withUnsafeBufferPointer {
            String(cString: $0.baseAddress!)
        }
        return message.isEmpty ? "The native engine returned no error details." : message
    }
}

private final class ProgressBox: @unchecked Sendable {
    let handler: @Sendable (Double) -> Void

    init(handler: @escaping @Sendable (Double) -> Void) {
        self.handler = handler
    }
}

private let nativeProgress: UPNativeProgressCallback = { value, context in
    guard let context else { return }
    let box = Unmanaged<ProgressBox>.fromOpaque(context).takeUnretainedValue()
    box.handler(min(max(value, 0), 1))
}
