#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Models .build
while read -r model digest; do
  base="RealESRGAN_${model}_522_fp16"
  archive=".build/$base.zip"
  if ! echo "$digest  $archive" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl --retry 3 -fsSL "https://github.com/hanxiao/real-esrgan-coreml/releases/download/v1.0.0/$base.zip" -o "$archive"
    echo "$digest  $archive" | shasum -a 256 -c -
  fi
  unzip -oq "$archive" -d Models
done <<'MODELS'
general 41368af9dcbcc300c0fe0442202acbf98d30dc07c28d49bf656883f7fef3656a
animevideo 0e83446f03b4c0a60c970da02d70d10af14949c169714f9ad8e8ea3e479b145b
anime_6B c39981c19726b783e7acaac11ce9fceec389ea735c0086f82541ace792b7af8e
x4plus cddb9299ab19efea67e5f4e74f167de5130721e25c19988ec86306637de4af80
MODELS
