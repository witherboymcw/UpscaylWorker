# UpscaylWorker

A native distributed AI image upscaling worker for Apple Silicon Macs running macOS 13 or later and iPhones and iPads running iOS/iPadOS 16 or later, designed to participate in the same SMB workload as macOS and Windows `animeupscayl.zsh` workers.

## Architecture

- **App/** — SwiftUI interface (`Dashboard`, `Locations`, `Queue`, `Settings`, `Logs`), Keychain credential vault, and `Model` lifecycle coordinator.
- **Core/** — SMB2 transport (`Network.swift`, `SMB.h`), `Storage` abstraction (`Disk`, `Network`), persistent ownership `Journal`, `InferenceBackend` abstraction (`RealInferenceBackend`, disposable-test-only `MockInferenceBackend`), and distributed `Worker` protocol.
- **SMB/** — Vendored `libsmb2` C sources (LGPL-2.1-or-later) built as the embedded `SMBTransport` framework, preserving 100 ns timestamps, reparse-point safety, and `ReplaceIfExists` control via `oxi_move`.
- **Engine/** *(owned separately)* — Local Swift package `UpscaylEngine` providing NCNN + Vulkan + MoltenVK inference.

## Distributed Protocol (`animeupscayl.zsh` compatible)

- **Input & Output**: Given an input directory `<name>`, outputs are published to the sibling directory `<name> upscayl` and processed sources are archived into `<name>/done`.
- **Blob Splitting**: Loose images (`.png`, `.jpg`, `.jpeg`, `.webp`) are serialized via `.aus-split` and staged into `blob_001`, `blob_002`, ... before atomic publication.
- **Atomic Claims**: Blobs are claimed via server-side SMB rename (`ReplaceIfExists = false`) from `blob_XXX` to `.aus-work-<UUID_WITHOUT_HYPHENS>-blob_XXX`.
- **Per-Frame Streaming**: Frames are downloaded one at a time into a temporary directory (with optional 1-frame compressed prefetch), upscaled, validated (PNG header + `IEND`), uploaded to a staging directory inside `<name> upscayl`, atomically published without overwriting existing outputs, and archived to `done/`.
- **Crash Recovery**: `Application Support/UpscaylWorker/<jobID>/state.json` records claim intent before renames and tracks per-frame upload/publication/archival stages.

## Run on Mac

Open `UpscaylWorker.xcodeproj`, select **UpscaylWorker → My Mac** and run. Choose **Sign to Run Locally** for local development. Leave Device on **Automatic** to use the Apple GPU through NCNN, Vulkan and MoltenVK. The bundled engine has no CPU inference backend. Keep the window open or minimized during jobs for status and power checks.

## Build and Test

```sh
chmod +x Scripts/*.sh
Scripts/generate.sh
Scripts/build.sh macosx
Scripts/build.sh iphoneos
Scripts/build.sh iphonesimulator
Scripts/tests.sh
Scripts/simulator.sh
```
