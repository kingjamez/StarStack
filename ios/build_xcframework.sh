#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IOS_DIR="$ROOT_DIR/ios/StarStack"
OUT_XCFRAMEWORK="$IOS_DIR/Frameworks/StarStackCore.xcframework"
HEADERS_DIR="$ROOT_DIR/crates/starstack-ffi/include"

export PATH="/opt/homebrew/opt/rustup/bin:/usr/bin:/bin:$PATH"

cd "$ROOT_DIR"

echo "==> Building starstack-ffi for aarch64-apple-ios (iPhone device)..."
cargo build --release --offline -p starstack-ffi --target aarch64-apple-ios

echo "==> Building starstack-ffi for aarch64-apple-ios-sim (Apple Silicon Simulator)..."
cargo build --release --offline -p starstack-ffi --target aarch64-apple-ios-sim

echo "==> Packaging StarStackCore.xcframework..."
rm -rf "$OUT_XCFRAMEWORK"
mkdir -p "$IOS_DIR/Frameworks"

xcodebuild -create-xcframework \
  -library "$ROOT_DIR/target/aarch64-apple-ios/release/libstarstack_ffi.a" \
  -headers "$HEADERS_DIR" \
  -library "$ROOT_DIR/target/aarch64-apple-ios-sim/release/libstarstack_ffi.a" \
  -headers "$HEADERS_DIR" \
  -output "$OUT_XCFRAMEWORK"

echo "==> Done! XCFramework ready at: $OUT_XCFRAMEWORK"
