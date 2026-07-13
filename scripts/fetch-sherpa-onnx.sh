#!/usr/bin/env bash
# Fetch the pinned arm64 static sherpa-onnx C API used by Parakeet local STT.
# The runtime is deliberately gitignored: source stays reviewable while CI and
# release builds fetch an exact, checksum-verified bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=1.13.4
ARCHIVE="sherpa-onnx-v${VERSION}-osx-arm64-static-no-tts-lib.tar.bz2"
SHA256=ca356bdd4fefc1245a2c30f2a5da5db5523430be941e72692b86df3e62424fb5
BASE="https://github.com/k2-fsa/sherpa-onnx/releases/download/v${VERSION}"
ROOT=vendor/sherpa-onnx
TMP="${TMPDIR:-/tmp}/${ARCHIVE}"

if [[ -f "$ROOT/include/sherpa-onnx/c-api/c-api.h" && -f "$ROOT/lib/libsherpa-onnx-c-api.a" ]]; then
  echo "sherpa-onnx ${VERSION} already present"
  exit 0
fi

mkdir -p "$ROOT/include/sherpa-onnx/c-api" "$ROOT/lib"
curl --fail --location --retry 3 --output "$TMP" "$BASE/$ARCHIVE"
echo "$SHA256  $TMP" | shasum -a 256 -c -

EXTRACT="${TMPDIR:-/tmp}/sherpa-onnx-${VERSION}-extract"
rm -rf "$EXTRACT"
mkdir -p "$EXTRACT"
tar -xjf "$TMP" -C "$EXTRACT"
cp "$EXTRACT"/*/lib/*.a "$ROOT/lib/"
curl --fail --location --retry 3 --output "$ROOT/include/sherpa-onnx/c-api/c-api.h" \
  "https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v${VERSION}/sherpa-onnx/c-api/c-api.h"
rm -rf "$EXTRACT"
echo "Fetched sherpa-onnx ${VERSION} for macOS arm64"
