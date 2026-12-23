import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import UpscaylEngine

final class UpscaylEngineTests: XCTestCase, @unchecked Sendable {
    func testInvalidConfigurationIsRejectedBeforeLoading() async throws {
        let engine = UpscaleEngine()
        do {
            _ = try await engine.prepare(configuration: .init(scale: 3))
            XCTFail("Expected invalid scale failure")
        } catch let error as UpscaleEngineError {
            guard case .invalidConfiguration = error else {
                return XCTFail("Unexpected error: \(error.localizedDescription)")
            }
        }
        await engine.shutdown()
    }

    func testModelInitializationAndGPUIdentification() async throws {
        let engine = UpscaleEngine()
        let info = try await engine.prepare(configuration: .init())
        XCTAssertEqual(info.modelName, "digital-art-4x")
        XCTAssertFalse(info.deviceName.isEmpty)
        XCTAssertFalse(info.backend.isEmpty)
        XCTAssertTrue(info.supportsGPU)
        XCTAssertFalse(info.supportsCPU)
        await engine.shutdown()
    }

    func testExplicitCPURequestDoesNotFallBackToGPU() async throws {
        let engine = UpscaleEngine()
        do {
            _ = try await engine.prepare(configuration: .init(device: .cpu))
            XCTFail("Expected explicit CPU request to fail")
        } catch let error as UpscaleEngineError {
            guard case .backend(let reason) = error else {
                return XCTFail("Unexpected error: \(error.localizedDescription)")
            }
            XCTAssertTrue(reason.contains("CPU backend"))
        }
        await engine.shutdown()
    }

    func testTwoAndFourTimesOutputDimensionsAndPNGValidity() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "pattern.png", alpha: 255)
        let engine = UpscaleEngine()

        for scale in [2, 4] {
            _ = try await engine.prepare(configuration: .init(scale: scale, tileSize: 64))
            let output = directory.url.appendingPathComponent("output-\(scale).png")
            let result = try await engine.upscale(input: input, output: output) { _ in }
            XCTAssertEqual(result.width, 16 * scale)
            XCTAssertEqual(result.height, 12 * scale)
            let size = try imageSize(at: output)
            XCTAssertEqual(size.0, 16 * scale)
            XCTAssertEqual(size.1, 12 * scale)
            XCTAssertTrue(try Data(contentsOf: output).starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        }

        await engine.shutdown()
    }

    func testAlphaChannelIsPreserved() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "alpha.png", alpha: 96)
        let output = directory.url.appendingPathComponent("alpha-output.png")
        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(scale: 4, tileSize: 64))

        _ = try await engine.upscale(input: input, output: output) { _ in }

        let source = try imageSource(at: output)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertTrue([.premultipliedLast, .last].contains(image.alphaInfo))
        let pixels = try rgbaPixels(at: output)
        XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] < 255 })
        await engine.shutdown()
    }

    func testProgressReportsCompletion() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "progress.png", alpha: 255)
        let output = directory.url.appendingPathComponent("progress-output.png")
        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(tileSize: 64))
        let recorder = ProgressRecorder()

        _ = try await engine.upscale(input: input, output: output) {
            recorder.append($0)
        }

        let values = recorder.values
        XCTAssertFalse(values.isEmpty)
        XCTAssertEqual(values.last, 1)
        XCTAssertTrue(values.allSatisfy { (0...1).contains($0) })
        XCTAssertEqual(values, values.sorted())
        await engine.shutdown()
    }

    func testCancellationRemovesPartialOutput() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(
            name: "cancel.png",
            width: 512,
            height: 512,
            alpha: 255
        )
        let output = directory.url.appendingPathComponent("cancelled.png")
        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(scale: 4, tileSize: 64))

        let operation = Task {
            try await engine.upscale(input: input, output: output) { progress in
                if progress > 0 {
                    engine.cancel()
                }
            }
        }

        do {
            _ = try await operation.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        await engine.shutdown()
    }

    func testSwiftTaskCancellationInterruptsInference() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(
            name: "task-cancel.png",
            width: 512,
            height: 512,
            alpha: 255
        )
        let output = directory.url.appendingPathComponent("task-cancelled.png")
        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(scale: 4, tileSize: 64))
        let progressSignal = ProgressSignal()
        let operation = Task {
            try await engine.upscale(input: input, output: output) { progress in
                if progress > 0 {
                    Task { await progressSignal.signal() }
                }
            }
        }

        await progressSignal.wait()
        operation.cancel()
        do {
            _ = try await operation.value
            XCTFail("Expected Swift task cancellation")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        await engine.shutdown()
    }

    func testInvalidInputAndExistingDestinationProtection() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "input.png", alpha: 255)
        let absentInput = directory.url.appendingPathComponent("missing.png")
        let corruptInput = directory.url.appendingPathComponent("corrupt.png")
        try Data("not an image".utf8).write(to: corruptInput)
        let output = directory.url.appendingPathComponent("existing.png")
        let original = Data("preserve existing file".utf8)
        try original.write(to: output)

        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(tileSize: 64))

        do {
            _ = try await engine.upscale(
                input: absentInput,
                output: directory.url.appendingPathComponent("missing-output.png")
            ) { _ in }
            XCTFail("Expected invalid-input failure")
        } catch let error as UpscaleEngineError {
            guard case .invalidInput = error else {
                return XCTFail("Unexpected error: \(error.localizedDescription)")
            }
        }

        do {
            _ = try await engine.upscale(
                input: corruptInput,
                output: directory.url.appendingPathComponent("corrupt-output.png")
            ) { _ in }
            XCTFail("Expected corrupt-input failure")
        } catch let error as UpscaleEngineError {
            guard case .native = error else {
                return XCTFail("Unexpected error: \(error.localizedDescription)")
            }
        }

        do {
            _ = try await engine.upscale(input: input, output: output) { _ in }
            XCTFail("Expected existing-output failure")
        } catch let error as UpscaleEngineError {
            guard case .outputExists = error else {
                return XCTFail("Unexpected error: \(error.localizedDescription)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: output), original)
        await engine.shutdown()
    }

    func testRepeatedProcessingAndShutdownReinitialization() async throws {
        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "repeat.png", alpha: 255)
        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(tileSize: 64))

        for index in 0..<8 {
            let output = directory.url.appendingPathComponent("repeat-\(index).png")
            _ = try await engine.upscale(input: input, output: output) { _ in }
            let size = try imageSize(at: output)
            XCTAssertEqual(size.0, 32)
            XCTAssertEqual(size.1, 24)
        }

        await engine.shutdown()
        let info = try await engine.prepare(configuration: .init(scale: 4, tileSize: 64))
        XCTAssertEqual(info.modelName, "digital-art-4x")
        let restartedOutput = directory.url.appendingPathComponent("restarted.png")
        _ = try await engine.upscale(input: input, output: restartedOutput) { _ in }
        let restartedSize = try imageSize(at: restartedOutput)
        XCTAssertEqual(restartedSize.0, 64)
        XCTAssertEqual(restartedSize.1, 48)
        await engine.shutdown()
    }

#if os(macOS)
    func testOutputMatchesInstalledDesktopCLIWhenAvailable() async throws {
        let applicationResources = URL(
            fileURLWithPath: "/Applications/Upscayl.app/Contents/Resources"
        )
        let executable = applicationResources.appendingPathComponent("bin/upscayl-bin")
        let modelDirectory = applicationResources.appendingPathComponent("models")
        guard FileManager.default.isExecutableFile(atPath: executable.path),
              FileManager.default.fileExists(
                atPath: modelDirectory.appendingPathComponent("digital-art-4x.bin").path
              ) else {
            throw XCTSkip("No installed Upscayl desktop CLI/model pair is available")
        }

        let directory = try TestDirectory()
        let input = try directory.writePattern(name: "desktop-compare.png", alpha: 255)
        let reference = directory.url.appendingPathComponent("desktop.png")
        let native = directory.url.appendingPathComponent("native.png")
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "-i", input.path,
            "-o", reference.path,
            "-s", "2",
            "-m", modelDirectory.path,
            "-n", "digital-art-4x",
            "-t", "64",
            "-j", "1:1:1",
            "-f", "png"
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        let engine = UpscaleEngine()
        _ = try await engine.prepare(configuration: .init(scale: 2, tileSize: 64))
        _ = try await engine.upscale(input: input, output: native) { _ in }
        let referencePixels = try rgbaPixels(at: reference)
        let nativePixels = try rgbaPixels(at: native)
        XCTAssertEqual(nativePixels.count, referencePixels.count)
        let totalDifference = zip(nativePixels, referencePixels).reduce(UInt64(0)) {
            $0 + UInt64(abs(Int($1.0) - Int($1.1)))
        }
        let meanDifference = Double(totalDifference) / Double(referencePixels.count)
        XCTAssertLessThanOrEqual(meanDifference, 1.0)
        await engine.shutdown()
    }
#endif

    private func imageSource(at url: URL) throws -> CGImageSource {
        try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
    }

    private func imageSize(at url: URL) throws -> (Int, Int) {
        let source = try imageSource(at: url)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height)
    }

    private func rgbaPixels(at url: URL) throws -> [UInt8] {
        let source = try imageSource(at: url)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let rendered = pixels.withUnsafeMutableBufferPointer { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(
                    rawValue: CGBitmapInfo.byteOrder32Big.rawValue |
                        CGImageAlphaInfo.premultipliedLast.rawValue
                ).rawValue
            ) else {
                return false
            }
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: image.width, height: image.height)
            )
            return true
        }
        XCTAssertTrue(rendered)
        return pixels
    }
}

private final class TestDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("upscayl-engine-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func writePattern(
        name: String,
        width: Int = 16,
        height: Int = 12,
        alpha: UInt8
    ) throws -> URL {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for pixel in 0..<(width * height) {
            let offset = pixel * 4
            pixels[offset] = UInt8(160 * Int(alpha) / 255)
            pixels[offset + 1] = UInt8(80 * Int(alpha) / 255)
            pixels[offset + 2] = UInt8(220 * Int(alpha) / 255)
            pixels[offset + 3] = alpha
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue |
                CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let destination = url.appendingPathComponent(name)
        guard let writer = CGImageDestinationCreateWithURL(
            destination as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else {
            throw TestFailure.couldNotCreatePNG
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else {
            throw TestFailure.couldNotWritePNG
        }
        return destination
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedValues: [Double] = []

    var values: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return recordedValues
    }

    func append(_ value: Double) {
        lock.lock()
        recordedValues.append(value)
        lock.unlock()
    }
}

private actor ProgressSignal {
    private var didSignal = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !didSignal else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func signal() {
        didSignal = true
        let pendingWaiters = waiters
        waiters.removeAll()
        pendingWaiters.forEach { $0.resume() }
    }
}

private enum TestFailure: Error {
    case couldNotCreatePNG
    case couldNotWritePNG
}
