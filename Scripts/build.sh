#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
Scripts/generate.sh
sdk=${1:-iphoneos}
shift || :
dest=iOS
if [[ $sdk == macosx ]]; then dest=macOS; fi
if [[ $sdk == iphonesimulator ]]; then dest="iOS Simulator"; fi
xcodebuild -project UpscaylWorker.xcodeproj -scheme UpscaylWorker -destination "generic/platform=$dest" -derivedDataPath .build/Xcode -configuration Release CODE_SIGNING_ALLOWED=NO "$@" build
