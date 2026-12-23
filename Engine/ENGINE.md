# UpscaylEngine

`Engine/Package.swift` provides the `UpscaylEngine` Swift package and the
`UpscaylEngine` library product. The package's public API is implemented in
`Sources/UpscaylEngine/UpscaylEngine.swift`; it is designed for iOS 16 and
later.

## Backend and image behavior

The native adapter calls the upstream Upscayl `RealESRGAN`/NCNN implementation
directly. It does not launch the desktop executable. On iOS, NCNN Vulkan calls
are routed through MoltenVK to public Metal APIs. Each engine loads and retains
one model instance, and accepts only one active image operation at a time.

The desktop command's `-s 2` is an output-size choice, not a 2x model: the
`digital-art-4x` model always infers at 4x, and the CLI then downsamples that
image to 2x with `stbir_resize_uint8_srgb`. Omitting `-s` leaves the native 4x
output unchanged. The engine mirrors that behavior and uses the upstream STB
PNG encoder at compression level 9. PNG, JPEG, and WebP input decoding follow
the upstream CLI paths; alpha is carried through NCNN's bicubic alpha resize.

`-j 4:4:4` controls four concurrent load, inference, and save workers in the
CLI. The app engine intentionally processes one image synchronously per actor
to avoid keeping multiple decoded or output images resident. Its automatic
tile choice is 64 pixels; explicit supported values are 64, 128, 256, and 512.
Temporary Vulkan blob and staging allocators are cleared at the end of each
image instead of retaining the largest image's scratch buffers. The persistent
model and its pipelines remain loaded. Encoded and decoded inputs are each
capped at 64 MiB, and the full 4x output is limited to 256 MiB to avoid unsafe
allocations on older devices.

Cancellation is checked between inference tiles. The Swift actor also observes
Swift task cancellation. The native PNG encoder must report success, and the
Swift layer checks the PNG signature and terminal IEND chunk before staging the
data beside the destination. It publishes by an atomic no-overwrite hard link;
failed work removes its staging file. The input file is never written, and
validation does not decode a second full-size image into memory.

The current native build provides Vulkan GPU inference only. Explicit `.gpu`
requests fail if Vulkan/MoltenVK cannot find a GPU, and explicit `.cpu` requests
fail with an explanation; the engine never silently substitutes CPU inference.

## Model files and distribution status

The installed desktop Upscayl bundle contains
`digital-art-4x.param` and `digital-art-4x.bin` (about 8.5 MiB and 30 KiB).
Neither the installed bundle nor the model's upstream metadata found during
this implementation provides an independent license or redistribution grant
for those weights. The upstream Upscayl CLI source is AGPL-3.0, but that does
not establish the weights' license. Accordingly, the model files have not been
copied into this package. `prepare(configuration:)` reports this missing
resource explicitly until redistribution terms for the exact model pair are
verified and the files can be placed in
`Sources/UpscaylEngine/Resources/Models/`.

This is a distribution blocker, not a substitute model or inference fallback.
Do not ship weights copied from `/Applications/Upscayl.app` without confirming
the rights holder's terms. The desktop app's use of the files by itself is not
proof that the files may be redistributed in another app.

## Build

On macOS with Xcode, CMake, Git, and `make`, run:

```sh
Engine/Scripts/build-engine.sh
```

The script fetches pinned source revisions, builds the host `glslangValidator`,
fetches MoltenVK's revision-pinned external dependencies, builds MoltenVK for
macOS, iOS, and iOS Simulator, builds NCNN and the Upscayl adapter for arm64,
then creates `Engine/Frameworks/UpscaylNative.xcframework`. The macOS slice is
for host-side tests and is not used in the iOS app. The generated XCFramework is
a build product and is not required as source code.

Build pins:

| Dependency | Revision | License |
|---|---|---|
| Upscayl NCNN adapter | `0beb39028a0ddd83250e845b4c3333c0675e3b97` | AGPL-3.0 |
| NCNN | `6125c9f47cd14b589de0521350668cf9d3d37e3c` | BSD-3-Clause |
| libwebp | `8ea81561d2fdd382da60f57958741a7c23a18eb6` | BSD-3-Clause |
| glslang | `4afd69177258d0636f78d2c4efb823ab6382a187` | BSD-3-Clause |
| MoltenVK | `5189f8de86ec365860f63bf1da736815cfaea5cd` | Apache-2.0 |

MoltenVK's auxiliary repositories are pinned by the revision files shipped in
its source tree. No MoltenVK private Metal API option is enabled. NCNN shader
SPIR-V is generated for the target during the build and embedded in the native
library.

The adapter changes to upstream `realesrgan.h/.cpp` add safe model-load error
returns, tile-boundary cancellation/progress callbacks, and clearing of each
per-image Vulkan allocator before it is returned to NCNN's allocator pool.
`ThirdPartyNotices.txt` and the vendored source trees contain the upstream
licenses and notices.

## Package integration

Add the local package at `Engine/` to the app's Xcode project and use:

```swift
import UpscaylEngine

let engine = UpscaleEngine()
let info = try await engine.prepare(configuration: .init(scale: 2, tileSize: 64))
let result = try await engine.upscale(input: localInput, output: localOutput) { value in
    // Forward progress to the app's state or UI actor.
}
```

The caller supplies ordinary local file URLs. The app remains responsible for
SMB transfer, task scheduling, and dispatching UI updates. Use `cancel()` for
an active operation and `shutdown()` when the worker is stopped.

## Tests and device validation

The standalone test package is under `EngineTests/`. Its tests cover model
initialization, 2x/4x dimensions, PNG validity, alpha, cancellation, invalid
input, destination protection, repeated frames, and shutdown/reinitialization.
On macOS, the suite also compares decoded output pixels with the installed
Upscayl CLI when its executable and model pair are present. SwiftPM builds
succeeded for macOS arm64, iOS arm64, and iOS Simulator arm64. Tests require the
model resources and an available Vulkan device. On the Apple Silicon host, all
11 tests passed, including explicit CPU rejection, repeated GPU processing,
cancellation, lifecycle reinitialization, and the desktop pixel comparison.
For that run, the installed model pair was staged locally in the package
resources and removed afterward; it is not included in the package. A simulator
build is not evidence of physical Metal GPU behavior. A paired iPad mini 6 is
available, but no inference has been run on it yet. iPhone 8 performance,
thermal behavior, and device memory pressure remain untested.
