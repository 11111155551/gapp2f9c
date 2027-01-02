#!/bin/sh
# 编译 Concord Rust 静态库（third_party/concord）为 iOS 真机/模拟器静态库，
# 打成 xcframework 供 Runner 链接。
#
# 前置（CI macOS runner）：
#   - Rust 工具链 1.100.0（与 third_party/concord/rust-toolchain.toml 一致）
#   - rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios-sim
#   - cmake、Xcode clang（BoringSSL/vendor 编译需要）
#
# 产物：ios/Concord/Concord.xcframework（含 libconcord_ios.a + 手写头 concord_ios.h）
#
# ⚠️ 本机 Linux 无 Rust/iOS 工具链，以下交叉编译参数需在 macOS CI 首次构建后按日志修正。
set -eu

APP_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CONCORD_DIR="$APP_DIR/third_party/concord"
OUT_DIR="$APP_DIR/ios/Concord"
HEADERS_DIR="$OUT_DIR/Headers"
SCHEME="release"

mkdir -p "$HEADERS_DIR"
cp "$APP_DIR/ios/Runner/concord_ios.h" "$HEADERS_DIR/concord_ios.h"

# triple:arch:sdk
build_slice() {
  triple="$1"
  arch="$2"
  sdk="$3"
  sdk_path=$(xcrun --sdk "$sdk" --show-sdk-path)
  compiler=$(xcrun --sdk "$sdk" --find clang)
  target="${triple%-ios}-ios15.5"
  [ "$sdk" = "iphonesimulator" ] && target="${triple%-ios}-ios15.5-simulator"

  # cargo 按 target 前缀找 CC_<triple>（连字符转下划线）。
  cc_var="CC_$(echo "$triple" | tr -c 'A-Za-z0-9' '_')"
  cxx_var="CXX_$(echo "$triple" | tr -c 'A-Za-z0-9' '_')"
  export "$cc_var=$compiler"
  export "$cxx_var=$compiler"
  export CFLAGS="-isysroot $sdk_path -target $target"
  export CXXFLAGS="-isysroot $sdk_path -target $target"

  echo "==> cargo build $triple ($arch, $sdk)"
  (cd "$CONCORD_DIR" && cargo build --release --locked -p concord-ios --target "$triple")
  mkdir -p "$OUT_DIR/$sdk-$arch"
  cp "$CONCORD_DIR/target/$triple/$SCHEME/libconcord_ios.a" "$OUT_DIR/$sdk-$arch/"
}

build_slice aarch64-apple-ios arm64 iphoneos

# 模拟器切片（CI 按需；无模拟器需求可只编真机）。
if [ "${BUILD_SIMULATOR:-1}" = "1" ]; then
  build_slice aarch64-apple-ios-sim arm64 iphonesimulator
  build_slice x86_64-apple-ios-sim x86_64 iphonesimulator

  mkdir -p "$OUT_DIR/simulator-universal"
  xcrun lipo -create \
    "$OUT_DIR/iphonesimulator-arm64/libconcord_ios.a" \
    "$OUT_DIR/iphonesimulator-x86_64/libconcord_ios.a" \
    -output "$OUT_DIR/simulator-universal/libconcord_ios.a"
fi

rm -rf "$OUT_DIR/Concord.xcframework"
args="xcodebuild -create-xcframework -output $OUT_DIR/Concord.xcframework"
args="$args -library $OUT_DIR/iphoneos-arm64/libconcord_ios.a -headers $HEADERS_DIR"
if [ "${BUILD_SIMULATOR:-1}" = "1" ]; then
  args="$args -library $OUT_DIR/simulator-universal/libconcord_ios.a -headers $HEADERS_DIR"
fi
$args

echo "==> 产出 $OUT_DIR/Concord.xcframework"
