# UpscaylWorker

A native distributed AI image upscaling worker for Apple Silicon Macs running macOS 13 or later and iPhones and iPads running iOS/iPadOS 16 or later, designed to participate in the same SMB workload as macOS and Windows `animeupscayl.zsh` workers.

## Independent GPU and Neural Engine workers

In Settings → Workers choose GPU, ANE or Both (default on macOS 15 and iOS 18 or later) before adding folders.
Both creates two queue entries with independent claims, controls and journals.
Start the queue to run both, or use the context menu on a pending job to start just that worker.
Batch size controls how much work each reserves. Use smaller batches for short folders.
On devices with 5 GB of RAM or less, only one GPU/ANE worker can be active or queued at a time, and the other worker assignment is disabled. When starting a Core ML GPU task while the NPU is available, choose whether to move it to NPU or keep it on GPU; devices with more than 5 GB of RAM can also start both.
Only loose images are queued. Move any unprocessed images from old blob folders into the input folder after stopping old workers. A folder with only one batch may keep just one worker busy.
Scale is shared. **Use Core ML on GPU** is enabled by default on supported systems. Both workers use `anime_6B` by default. Turn it off for the original Upscayl GPU backend. Different models can cause visible changes between frames of a video.

Core ML requires macOS 15 or iOS 18 for the bundled programs. The ANE worker
checks predicted operation placement and rejects incomplete coverage. Actual runtime
placement can vary. Run `Scripts/generate.sh` before opening a fresh checkout.
It verifies pinned v1.0.0 model archives and Xcode compiles the four packages.
For a local benchmark clone https://github.com/hanxiao/real-esrgan-coreml into
`real-esrgan-coreml`, run the macOS build and tests, then `Scripts/dual.sh`. Add `--ncnn` to compare the original GPU backend.

## Architecture

- **App/** — SwiftUI interface (`Dashboard`, `Locations`, `Queue`, `Settings`, `Logs`), Keychain credential vault, and `Model` lifecycle coordinator.
- **Core/** — SMB2 transport (`Network.swift`, `SMB.h`), `Storage` abstraction (`Disk`, `Network`), persistent ownership `Journal`, `InferenceBackend` abstraction (`RealInferenceBackend`, disposable-test-only `MockInferenceBackend`), and distributed `Worker` protocol.
- **SMB/** — Vendored `libsmb2` C sources (LGPL-2.1-or-later) built as the embedded `SMBTransport` framework, preserving 100 ns timestamps, reparse-point safety, and `ReplaceIfExists` control via `oxi_move`.
- **Engine/** *(owned separately)* — Local Swift package `UpscaylEngine` providing NCNN + Vulkan + MoltenVK inference.

## Distributed Protocol (`animeupscayl.zsh` compatible)

- **Input & Output**: Given an input directory `<name>`, outputs are published to the sibling directory `<name> upscayl` and processed sources are archived into `<name>/done`.
- **Batch size** controls how many loose images this worker claims per round. For example, workers set to 10 and 25 can claim 35 images between them while the remaining files stay loose. Each worker finishes publishing and archiving its batch before scanning again. Settings apply on start or resume.
- **Claims** use a short-lived `.aus-split` lock during selection and moves. Loose files move directly into a unique `aus_yyyyMMddHHmmssSSS <worker>` directory without replacing existing files. A resumed job finishes its existing claim first. Stopping returns unfinished images individually to the input folder.
- **Processing** downloads and validates the claimed batch, upscales images individually, stages PNGs in the output folder and publishes without overwriting. **Finish current batch** waits for publication and archival before stopping.
- **Crash Recovery**: `Application Support/UpscaylWorker/<jobID>/state.json` records claim intent before renames and tracks per-frame upload/publication/archival stages.

## Run on Mac

Open `UpscaylWorker.xcodeproj`, select **UpscaylWorker → My Mac** and run. Choose **Sign to Run Locally** for local development. To use the original backend, disable **Use Core ML on GPU** and leave Device on **Automatic** to run on the Apple GPU through NCNN, Vulkan and MoltenVK. The bundled engine has no CPU inference backend. Keep the window open or minimized during jobs for status and power checks.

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

## Output sizing and timing

Settings → Output Size offers 2× (default), 4×, Custom Width, Custom Height
and Custom. A single dimension preserves the aspect ratio. Both dimensions
set an exact output size. Each axis must be between ¼× and 4×,
with at most 80 megapixels total. Use a fresh folder for different output settings
because recovery keeps previously published PNGs.

Core ML reduces 4× tiles with a separable Lanczos 3 filter on the CPU.
The sampling grid spans the image and blending excludes unsupported tile edges.
CPU filtering overlaps inference. With prefetch enabled on devices with at least
4 GB of RAM, one tile of the next frame can run during filtering and PNG encoding.
NCNN uses a temporary native PNG and vImage scaling for reduced outputs.
Average time and hourly throughput sample elapsed job time only at frame completion.
