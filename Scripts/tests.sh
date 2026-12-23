#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
export MACOSX_DEPLOYMENT_TARGET=14.0
clang -DHAVE_CONFIG_H -D_U_= -ISMB/include -ISMB/include/smb2 -ISMB/include/apple -ISMB/lib -dynamiclib SMB/lib/*.c -o .build/libsmb.dylib
Scripts/check.sh Tests/Runner.swift .build/libsmb.dylib -o .build/tests
.build/tests
Scripts/loopback.sh .build/tests smb
