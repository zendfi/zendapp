#!/usr/bin/env bash
# Fetches Ziro's third-party model and runtime files, pinned by SHA-256, so they are never
# committed and never loaded from a CDN at run time (the web CSP only allows 'self').
#
#   tool/fetch_ziro_assets.sh          # both
#   tool/fetch_ziro_assets.sh web      # web/ziro/vendor/ (MediaPipe tasks-vision + model, onnxruntime-web)
#
# Web files go in folders named by version (and the hand model by its hash), so browsers may
# cache them for a year (vercel.json): a new version is a new path. web/ziro/ziro_vision_web.mjs
# names the same paths; this script stops if they differ.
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
# Runs the palm model in the browser (web/ziro/models/palm_embedding.onnx).
ORT_VERSION="1.22.0"
ORT_URL="https://registry.npmjs.org/onnxruntime-web/-/onnxruntime-web-${ORT_VERSION}.tgz"
ORT_SHA="e293551f9d36d003e293d0f2937fee7b3dfdcef76d71d1449b55e2d4157c7aea"
# Our palm model (ziro/ml, exported by scripts/export_job.sh) is committed; these pins catch a
# truncated or swapped file before it ships. Update with the model.
PALM_TFLITE_SHA="30dedcd14980b5ad1c5aad5f76a61bbb45e89df4f70312c9e3cfdd0b55ead0a3"
PALM_ONNX_SHA="5d67ac06dae337b974d3dce5a7f974650236a50e177cbba6cddd93821e8cff61"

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

check() { # sha file
  echo "$1  $2" | sha256sum -c --status || { echo "$2 doesn't match its pinned sha256" >&2; exit 1; }
}

if [[ "$what" == "all" || "$what" == "native" ]]; then
  check "$PALM_TFLITE_SHA" packages/ziro_vision/assets/models/palm_embedding.tflite
  cp "$model" packages/ziro_vision/assets/models/hand_landmarker.task
  echo "native: packages/ziro_vision/assets/models/hand_landmarker.task"
fi

if [[ "$what" == "all" || "$what" == "web" ]]; then
  out=web/ziro/vendor
  tv="tasks-vision-$TV_VERSION"
  hand="hand_landmarker-${MODEL_SHA:0:12}.task"
  ortdir="ort-$ORT_VERSION"
  for p in "vendor/$tv/vision_bundle.mjs" "vendor/$tv/wasm" "vendor/$hand" "vendor/$ortdir/"; do
    grep -qF "$p" web/ziro/ziro_vision_web.mjs || { echo "web/ziro/ziro_vision_web.mjs doesn't load $p; update it with the version" >&2; exit 1; }
  done
  rm -rf "$out"
  mkdir -p "$out/$tv/wasm"
  fetch "$TV_URL" "$TV_SHA" "$tmp/tv.tgz"
  tar xzf "$tmp/tv.tgz" -C "$tmp"
  cp "$tmp/package/vision_bundle.mjs" "$out/$tv/vision_bundle.mjs"
  cp "$tmp/package/wasm/vision_wasm_internal.js" "$tmp/package/wasm/vision_wasm_internal.wasm" "$out/$tv/wasm/"
  cp "$tmp/package/LICENSE" "$out/$tv/LICENSE" 2>/dev/null || true
  cp "$model" "$out/$hand"
  check "$PALM_ONNX_SHA" web/ziro/models/palm_embedding.onnx
  fetch "$ORT_URL" "$ORT_SHA" "$tmp/ort.tgz"
  mkdir -p "$tmp/ort" "$out/$ortdir"
  tar xzf "$tmp/ort.tgz" -C "$tmp/ort"
  for f in ort.wasm.min.mjs ort-wasm-simd-threaded.mjs ort-wasm-simd-threaded.wasm; do
    cp "$tmp/ort/package/dist/$f" "$out/$ortdir/$f"
  done
  cp "$tmp/ort/package/LICENSE" "$out/$ortdir/LICENSE" 2>/dev/null || true
  # web/ziro/prefetch.json is what browsers download ahead of time (zend_sw_register.js): it must
  # name the hand finder's files, and every file it names must exist.
  for p in "/ziro/vendor/$tv/vision_bundle.mjs" "/ziro/vendor/$tv/wasm/vision_wasm_internal.js" \
           "/ziro/vendor/$tv/wasm/vision_wasm_internal.wasm" "/ziro/vendor/$hand"; do
    grep -qF "\"$p\"" web/ziro/prefetch.json || { echo "web/ziro/prefetch.json doesn't list $p; update it with the version" >&2; exit 1; }
  done
  while IFS= read -r u; do
    [[ -f "web$u" ]] || { echo "web/ziro/prefetch.json lists $u, which doesn't exist" >&2; exit 1; }
  done < <(grep -o '"/ziro/[^"]*"' web/ziro/prefetch.json | tr -d '"')
  echo "web: $out (tasks-vision $TV_VERSION)"
fi
