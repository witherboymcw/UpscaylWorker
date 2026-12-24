# APP.md — Application Integration Notes for UpscaylEngine

This document describes how the SwiftUI application integrates with the `UpscaylEngine` Swift package at `Engine/Package.swift`.

## Expected Package & API

- **Path**: `Engine/Package.swift`
- **Package / Product / Module**: `UpscaylEngine`
- **Agreed Types & Actor**:
  - `UpscaleDevice` (`.automatic`, `.gpu`, `.cpu`)
  - `UpscaleConfiguration(scale: Int, tileSize: Int, device: UpscaleDevice, modelName: String)`
    - `scale`: `2` or `4`
    - `tileSize`: `0` (Auto), `64`, `128`, `256`, or `512`
  - `UpscaleEngineInfo(deviceName: String, backend: String, modelName: String, supportsGPU: Bool, supportsCPU: Bool)`
  - `UpscaleResult(width: Int, height: Int, elapsedSeconds: Double)`
  - `actor UpscaleEngine` with `init()`, `prepare(configuration:)`, `upscale(input:output:progress:)`, `nonisolated cancel()`, `shutdown()`

## Automatic Project Linking

`Core/Inference.swift` wraps `UpscaylEngine` inside `RealInferenceBackend` using `#if canImport(UpscaylEngine)`.

- When `Engine/Package.swift` is absent, the app compiles and all UI/SMB/protocol tests run using `MockInferenceBackend` (restricted strictly to `isDisposableTest == true` storage). Production jobs refuse to run without `UpscaylEngine`.
- When `Engine/Package.swift` is present, running `Scripts/generate.sh` (or `Scripts/build.sh`) automatically adds the local `Engine` package dependency to `UpscaylWorker` in the generated Xcode project.

## Runtime Expectations

1. **Local URLs**: The app passes local filesystem `URL`s in `FileManager.default.temporaryDirectory` for `input` and `output`. `output` does not exist prior to `upscale(...)`.
2. **Thread & Memory Safety**: `Worker` runs one `upscale(...)` call at a time off the main actor. On iPhone 8 (2 GB RAM) and iPad mini 6 (4 GB RAM), prompt buffer release between frames is important.
3. **Cancellation**: Calling `engine.cancel()` when the user pauses or stops must cause the active `upscale(...)` call to throw `CancellationError` promptly.
4. **Device Capabilities**: `UpscaleEngineInfo.supportsGPU` and `supportsCPU` are surfaced in `Settings` so unsupported device options are disabled honestly.
5. **Model**: The default model is `digital-art-4x`. Settings → AI Upscaling → Model lists the bundled pairs in `UpscaleEngine.availableModels`. The worker reads the saved selection when a job starts or resumes.
