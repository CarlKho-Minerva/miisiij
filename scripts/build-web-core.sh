#!/bin/bash
# Builds the Rust engine for the browser into clients/web/src/core/pkg.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target-core}"
OUT=clients/web/src/core/pkg
rustup target add wasm32-unknown-unknown >/dev/null
# getrandom 0.3+ (pulled in by OpenMLS) needs to be told to use the browser.
RUSTFLAGS='--cfg getrandom_backend="wasm_js"' cargo build -p miisiij-wasm --release --target wasm32-unknown-unknown
WB_VERSION=$(grep -A1 '^name = "wasm-bindgen"$' Cargo.lock | grep version | head -1 | sed -E 's/.*"(.*)"/\1/')
if ! command -v wasm-bindgen >/dev/null || [ "$(wasm-bindgen --version | awk '{print $2}')" != "$WB_VERSION" ]; then
  cargo install wasm-bindgen-cli --version "$WB_VERSION" --locked --root "$CARGO_TARGET_DIR/tools"
  export PATH="$PWD/$CARGO_TARGET_DIR/tools/bin:$PATH"
fi
mkdir -p "$OUT"
wasm-bindgen --target web --out-dir "$OUT" "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/miisiij_wasm.wasm"
if command -v wasm-opt >/dev/null; then wasm-opt -Oz -o "$OUT/miisiij_wasm_bg.wasm" "$OUT/miisiij_wasm_bg.wasm"; fi
ls -la "$OUT"
