#!/bin/bash
set -euo pipefail

ENGINE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_DIR="$(cd "$ENGINE_DIR/.." && pwd)"
UPSCAYL_DIR="$ENGINE_DIR/ThirdParty/upscayl-ncnn"
NCNN_DIR="$UPSCAYL_DIR/src/ncnn"
WEBP_DIR="$UPSCAYL_DIR/src/libwebp"
MOLTENVK_DIR="$ENGINE_DIR/ThirdParty/MoltenVK"
GLSLANG_DIR="$NCNN_DIR/glslang"
BUILD_DIR="$ENGINE_DIR/Build"
OUTPUT_DIR="$BUILD_DIR/Products"
JOBS="${JOBS:-$(sysctl -n hw.logicalcpu)}"

fetch_revision() {
    local repository="$1"
    local revision="$2"
    local destination="$3"

    if git -C "$destination" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local current
        current="$(git -C "$destination" rev-parse HEAD)"
        if [[ "$current" != "$revision" ]]; then
            git -C "$destination" fetch --depth 1 origin "$revision"
            git -C "$destination" checkout --detach "$revision"
        fi
    else
        mkdir -p "$(dirname "$destination")"
        git clone --filter=blob:none --no-checkout "$repository" "$destination"
        git -C "$destination" fetch --depth 1 origin "$revision"
        git -C "$destination" checkout --detach "$revision"
    fi
}

for tool in cmake xcodebuild make git; do
    command -v "$tool" >/dev/null 2>&1 || {
        printf 'Missing required build tool: %s\n' "$tool" >&2
        exit 1
    }
done

fetch_revision https://github.com/upscayl/upscayl-ncnn.git \
    0beb39028a0ddd83250e845b4c3333c0675e3b97 "$UPSCAYL_DIR"
fetch_revision https://github.com/Tencent/ncnn.git \
    6125c9f47cd14b589de0521350668cf9d3d37e3c "$NCNN_DIR"
fetch_revision https://github.com/webmproject/libwebp.git \
    8ea81561d2fdd382da60f57958741a7c23a18eb6 "$WEBP_DIR"
fetch_revision https://github.com/KhronosGroup/glslang.git \
    4afd69177258d0636f78d2c4efb823ab6382a187 "$GLSLANG_DIR"
fetch_revision https://github.com/KhronosGroup/MoltenVK.git \
    5189f8de86ec365860f63bf1da736815cfaea5cd "$MOLTENVK_DIR"

cmake -S "$GLSLANG_DIR" -B "$BUILD_DIR/glslang-host" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DENABLE_GLSLANG_BINARIES=ON \
    -DENABLE_OPT=OFF \
    -DENABLE_HLSL=OFF \
    -DENABLE_PCH=OFF \
    -DENABLE_CTEST=OFF
cmake --build "$BUILD_DIR/glslang-host" --target glslangValidator --parallel "$JOBS"
GLSLANG_VALIDATOR="$BUILD_DIR/glslang-host/StandAlone/glslangValidator"
if [[ ! -x "$GLSLANG_VALIDATOR" ]]; then
    printf 'glslangValidator was not built at %s\n' "$GLSLANG_VALIDATOR" >&2
    exit 1
fi

(
    cd "$MOLTENVK_DIR"
    ./fetchDependencies --macos --ios --iossim --keep-cache
)
make -C "$MOLTENVK_DIR" macos ios iossim

MOLTENVK_XCFRAMEWORK="$MOLTENVK_DIR/Package/Latest/MoltenVK/static/MoltenVK.xcframework"
if [[ ! -d "$MOLTENVK_XCFRAMEWORK" ]]; then
    printf 'MoltenVK static XCFramework not found at %s\n' "$MOLTENVK_XCFRAMEWORK" >&2
    find "$MOLTENVK_DIR/Package/Latest" -maxdepth 6 -name 'libMoltenVK.a' -print >&2
    exit 1
fi

build_slice() {
    local name="$1"
    local platform="$2"
    local sdk="$3"
    local deployment_target="$4"
    local molten_identifier="$5"
    local build_dir="$BUILD_DIR/$name"
    local molten_library="$MOLTENVK_XCFRAMEWORK/$molten_identifier/libMoltenVK.a"

    if [[ ! -f "$molten_library" ]]; then
        printf 'Missing MoltenVK slice: %s\n' "$molten_library" >&2
        exit 1
    fi

    cmake -S "$ENGINE_DIR" -B "$build_dir" -G Xcode \
        -DCMAKE_SYSTEM_NAME="$platform" \
        -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$deployment_target" \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
        -DCMAKE_ARCHIVE_OUTPUT_DIRECTORY="$build_dir/lib" \
        -DVulkan_INCLUDE_DIR="$MOLTENVK_DIR/External/Vulkan-Headers/include" \
        -DVulkan_LIBRARY="$molten_library" \
        -DGLSLANGVALIDATOR_EXECUTABLE="$GLSLANG_VALIDATOR"
    cmake --build "$build_dir" --target UpscaylNative --config Release --parallel "$JOBS"

    local ncnn_library
    local webp_library
    local native_library
    ncnn_library="$(find "$build_dir" -name libncnn.a -print -quit)"
    webp_library="$(find "$build_dir" -name libwebp.a -print -quit)"
    native_library="$(find "$build_dir" -name libUpscaylNative.a -print -quit)"
    if [[ -z "$ncnn_library" || -z "$webp_library" || -z "$native_library" ]]; then
        printf 'A required static library was not produced for %s\n' "$name" >&2
        exit 1
    fi

    local glslang_libraries=()
    local library_name
    local library_path
    for library_name in \
        libglslang.a \
        libSPIRV.a \
        libMachineIndependent.a \
        libOGLCompiler.a \
        libOSDependent.a \
        libGenericCodeGen.a
    do
        library_path="$(find "$build_dir" -name "$library_name" -print -quit)"
        if [[ -z "$library_path" ]]; then
            printf 'Missing NCNN shader dependency: %s (%s)\n' "$library_name" "$name" >&2
            exit 1
        fi
        glslang_libraries+=("$library_path")
    done

    mkdir -p "$OUTPUT_DIR"
    local thin_molten_library="$OUTPUT_DIR/libMoltenVK-$name-arm64.a"
    local molten_architectures
    molten_architectures="$(xcrun lipo -archs "$molten_library")"
    case " $molten_architectures " in
        *" arm64 "*) ;;
        *)
            printf 'MoltenVK slice %s does not contain arm64 (%s)\n' \
                "$name" "$molten_architectures" >&2
            exit 1
            ;;
    esac
    if [[ "$molten_architectures" == "arm64" ]]; then
        cp "$molten_library" "$thin_molten_library"
    else
        xcrun lipo -thin arm64 "$molten_library" -output "$thin_molten_library"
    fi
    xcrun libtool -static -o "$OUTPUT_DIR/libUpscaylNative-$name.a" \
        "$native_library" "$ncnn_library" "${glslang_libraries[@]}" \
        "$webp_library" "$thin_molten_library"
}

build_slice macos Darwin macosx 13.0 macos-arm64_x86_64
build_slice iphoneos iOS iphoneos 16.0 ios-arm64
build_slice iphonesimulator iOS iphonesimulator 16.0 ios-arm64_x86_64-simulator

FRAMEWORK_OUTPUT="$OUTPUT_DIR/UpscaylNative.xcframework"
rm -rf "$FRAMEWORK_OUTPUT"
xcodebuild -create-xcframework \
    -library "$OUTPUT_DIR/libUpscaylNative-macos.a" \
    -headers "$ENGINE_DIR/Sources/UpscaylNative/include" \
    -library "$OUTPUT_DIR/libUpscaylNative-iphoneos.a" \
    -headers "$ENGINE_DIR/Sources/UpscaylNative/include" \
    -library "$OUTPUT_DIR/libUpscaylNative-iphonesimulator.a" \
    -headers "$ENGINE_DIR/Sources/UpscaylNative/include" \
    -output "$FRAMEWORK_OUTPUT"

mkdir -p "$ENGINE_DIR/Frameworks"
rm -rf "$ENGINE_DIR/Frameworks/UpscaylNative.xcframework"
mv "$FRAMEWORK_OUTPUT" "$ENGINE_DIR/Frameworks/UpscaylNative.xcframework"
printf 'Built UpscaylNative.xcframework at %s\n' "$ENGINE_DIR/Frameworks/UpscaylNative.xcframework"
