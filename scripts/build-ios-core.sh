#!/bin/bash
# Builds the Rust engine for iPhone and the iOS simulator, generates the
# Swift binding, and packs both into clients/ios/MiisiijCore.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/opt/rustup/bin:$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-target-core}"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
PKG=clients/ios/MiisiijCore
OUT="$CARGO_TARGET_DIR"

rustup target add aarch64-apple-ios aarch64-apple-ios-sim >/dev/null
cargo build -p miisiij-ffi --release --lib --target aarch64-apple-ios
cargo build -p miisiij-ffi --release --lib --target aarch64-apple-ios-sim

GEN="$OUT/uniffi-swift"
rm -rf "$GEN" && mkdir -p "$GEN"
cargo run -q -p miisiij-ffi --bin uniffi-bindgen -- generate \
  --library "$OUT/aarch64-apple-ios/release/libmiisiij_ffi.a" --language swift --out-dir "$GEN"

HDR="$OUT/uniffi-headers"
rm -rf "$HDR" && mkdir -p "$HDR"
cp "$GEN/miisiij_ffiFFI.h" "$HDR/"
cp "$GEN/miisiij_ffiFFI.modulemap" "$HDR/module.modulemap"

mkdir -p "$PKG/Sources/MiisiijCore"
rm -rf "$PKG/MiisiijFFI.xcframework"
xcodebuild -create-xcframework \
  -library "$OUT/aarch64-apple-ios/release/libmiisiij_ffi.a" -headers "$HDR" \
  -library "$OUT/aarch64-apple-ios-sim/release/libmiisiij_ffi.a" -headers "$HDR" \
  -output "$PKG/MiisiijFFI.xcframework" >/dev/null
cp "$GEN/miisiij_ffi.swift" "$PKG/Sources/MiisiijCore/miisiij_ffi.swift"
echo "built $PKG"
