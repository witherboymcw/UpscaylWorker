#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
Scripts/generate.sh
xcodebuild -project UpscaylWorker.xcodeproj -scheme UpscaylWorker -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/Xcode -configuration Debug CODE_SIGNING_ALLOWED=NO build
runtime=$(xcrun simctl list runtimes -j | python3 -c 'import sys,json;print(next((r["identifier"] for r in reversed(json.load(sys.stdin)["runtimes"]) if r["isAvailable"] and ".iOS-" in r["identifier"]),""))')
[[ -n "$runtime" ]] || { echo "Install an iOS Simulator runtime in Xcode first"; exit 1; }
for kind in iPad-mini-6th-generation iPhone-16-Pro; do
  device=$(xcrun simctl create UpscaylWorkerCheck "com.apple.CoreSimulator.SimDeviceType.$kind" "$runtime")
  trap 'xcrun simctl shutdown "$device" || true; xcrun simctl delete "$device"' EXIT
  xcrun simctl bootstatus "$device" -b
  xcrun simctl install "$device" .build/Xcode/Build/Products/Debug-iphonesimulator/UpscaylWorker.app
  xcrun simctl launch "$device" org.upscaylworker.mobile --verify-worker
  data=$(xcrun simctl get_app_container "$device" org.upscaylworker.mobile data)
  for i in {1..60}; do grep -Eq "^(PASS|FAIL)" "$data/Documents/DeviceCheck.txt" 2>/dev/null && break; sleep 1; done
  cat "$data/Documents/DeviceCheck.txt"
  grep -q '^PASS' "$data/Documents/DeviceCheck.txt"
  xcrun simctl io "$device" screenshot ".build/$kind.png"
  xcrun simctl shutdown "$device"
  xcrun simctl delete "$device"
  trap - EXIT
done
