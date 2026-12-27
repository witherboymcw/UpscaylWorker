#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

Scripts/models.sh
if [ -f "Engine/Package.swift" ]; then
  python3 - <<'PY'
from pathlib import Path
base = Path("project.yml").read_text()
if "UpscaylEngine" not in base:
    base = base.replace(
        "targets:\n",
        "packages:\n  UpscaylEngine:\n    path: Engine\ntargets:\n",
        1,
    )
    base = base.replace(
        "      - target: SMBTransport\n        embed: true\n",
        "      - target: SMBTransport\n        embed: true\n      - package: UpscaylEngine\n",
        1,
    )
    Path(".build/project.generated.yml").parent.mkdir(parents=True, exist_ok=True)
    Path(".build/project.generated.yml").write_text(base)
PY
  xcodegen generate --spec .build/project.generated.yml --project . --project-root .
else
  xcodegen generate --spec project.yml --project . --project-root .
fi
