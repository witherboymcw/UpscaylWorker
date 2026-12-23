#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
swiftc -swift-version 5 -parse-as-library -I SMB/include -import-objc-header Core/SMB.h Core/*.swift "$@"
