#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
server_bin=".build/server/bin/smbserver.py"
if [ ! -x "$server_bin" ] && [ -x "../OxiWorker/.build/server/bin/smbserver.py" ]; then
  server_bin="../OxiWorker/.build/server/bin/smbserver.py"
fi
if [ ! -x "$server_bin" ]; then
  echo "Impacket smbserver.py not found; skipping SMB loopback."
  exit 0
fi
dir=$(mktemp -d)
"${server_bin%/*}/python" "$server_bin" -ip 127.0.0.1 -port 15445 -smb2support frames "$dir" >.build/loopback.log 2>&1 &
pid=$!
cleanup() {
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir"
}
trap cleanup EXIT
sleep 2
kill -0 "$pid"
export TEST_SHARE="$dir"
"$@"
