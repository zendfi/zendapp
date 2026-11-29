#!/usr/bin/env bash
# Fetches Ziro's third-party model and runtime files, pinned by SHA-256, so they are never
# committed and never loaded from a CDN at run time (the web CSP only allows 'self').
#
#   tool/fetch_ziro_assets.sh          # both
#   tool/fetch_ziro_assets.sh web      # web/ziro/vendor/ (MediaPipe tasks-vision + model)
#   tool/fetch_ziro_assets.sh native   # packages/ziro_vision/assets/models/hand_landmarker.task
#
# Run before `flutter build` (web.yml and the Android/iOS release workflows do).
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

TV_VERSION="1.2.3"
TV_URL="https://registry.npmjs.org/@mediapipe/tasks-vision/-/tasks-vision-${TV_VERSION}.tgz"
TV_SHA="469602650dab70256df387983ea44e85fa66020335bae85a54fa8fda062ca0a0"
MODEL_URL="https://storage.googleapis.com/mediapipe-models/hand_landmarker/hand_landmarker/float16/1/hand_landmarker.task"
MODEL_SHA="fbc2a30080c3c557093b5ddfc334698132eb341044ccee322ccf8bcf3607cde1"

what="${1:-all}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fetch() { # url sha out
  if [[ -f "$3" ]] && echo "$2  $3" | sha256sum -c --status; then
    return 0
  fi
  curl -fsSL --retry 3 -o "$tmp/dl" "$1"
  echo "$2  $tmp/dl" | sha256sum -c --status || { echo "checksum mismatch for $1" >&2; exit 1; }
  mkdir -p "$(dirname "$3")"
  mv "$tmp/dl" "$3"
}

model="$tmp/hand_landmarker.task"
fetch "$MODEL_URL" "$MODEL_SHA" "$model"

if [[ "$what" == "all" || "$what" == "native" ]]; then
  cp "$model" packages/ziro_vision/assets/models/hand_landmarker.task
  echo "native: packages/ziro_vision/assets/models/hand_landmarker.task"
fi

if [[ "$what" == "all" || "$what" == "web" ]]; then
  out=web/ziro/vendor
  mkdir -p "$out/wasm"
  fetch "$TV_URL" "$TV_SHA" "$tmp/tv.tgz"
  tar xzf "$tmp/tv.tgz" -C "$tmp"
  cp "$tmp/package/vision_bundle.mjs" "$out/vision_bundle.mjs"
  cp "$tmp/package/wasm/vision_wasm_internal.js" "$tmp/package/wasm/vision_wasm_internal.wasm" "$out/wasm/"
  cp "$tmp/package/LICENSE" "$out/LICENSE" 2>/dev/null || true
  cp "$model" "$out/hand_landmarker.task"
  echo "web: $out (tasks-vision $TV_VERSION)"
fi
