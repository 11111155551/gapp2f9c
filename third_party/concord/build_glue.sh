#!/bin/sh
# Builds libguo_concord_jni.so (this app's JNI glue) against an existing
# libconcord.so in the app's jniLibs. Building libconcord.so itself is a
# cargo/NDK build of the concord checkout; see README.md in this directory.
set -eu

APP_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
JNI_LIBS="$APP_DIR/android/app/src/main/jniLibs/arm64-v8a"
GLUE_SRC="$APP_DIR/android/app/src/main/cpp/guo_concord_jni.c"
API="${ANDROID_API:-24}"
NDK="${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}"

if [ -z "$NDK" ]; then
    echo "set ANDROID_NDK_HOME to the NDK directory" >&2
    exit 1
fi
if [ ! -f "$JNI_LIBS/libconcord.so" ]; then
    echo "missing $JNI_LIBS/libconcord.so (build the Concord core first)" >&2
    exit 1
fi

BIN=$(echo "$NDK"/toolchains/llvm/prebuilt/*/bin)
CLANG="$BIN/aarch64-linux-android${API}-clang"

"$CLANG" -O2 -fPIC -shared -Wall -Wextra \
    -Wl,-soname,libguo_concord_jni.so \
    -o "$JNI_LIBS/libguo_concord_jni.so" \
    "$GLUE_SRC" \
    -L"$JNI_LIBS" -lconcord -llog

echo "built $JNI_LIBS/libguo_concord_jni.so"
"$BIN/llvm-nm" -D "$JNI_LIBS/libconcord.so" | grep -E ' concord_(start|open_callback|send|close)$' || true
ls -l "$JNI_LIBS"
sha256sum "$JNI_LIBS/libconcord.so" "$JNI_LIBS/libguo_concord_jni.so" 2>/dev/null || \
    shasum -a 256 "$JNI_LIBS/libconcord.so" "$JNI_LIBS/libguo_concord_jni.so"
