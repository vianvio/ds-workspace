#!/usr/bin/env bash
set -euo pipefail

# Pure CLI Android APK builder for `glasses-spatial` (Zero Unity / Zero Gradle).
# Produces an aligned, signed ARM64 OpenXR SixDof + GLES3 APK (`build/ds-spatial.apk`).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
OBJ_DIR="$BUILD_DIR/obj"
CLASSES_DIR="$BUILD_DIR/classes"
APK_STAGING="$BUILD_DIR/apk"
OUT_APK="$BUILD_DIR/ds-spatial.apk"

# 1. Resolve JAVA_HOME dynamically (handles Homebrew openjdk upgrades cleanly)
if [[ -z "${JAVA_HOME:-}" || ! -x "${JAVA_HOME}/bin/javac" ]]; then
    JAVA_BIN="$(readlink -f "$(command -v java)")"
    export JAVA_HOME="$(dirname "$(dirname "$JAVA_BIN")")"
fi
export PATH="$JAVA_HOME/bin:$PATH"

# 2. Locate Android SDK, Build-Tools 34, Platform 34, and NDK 27
ANDROID_SDK="${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}"
BUILD_TOOLS="$ANDROID_SDK/build-tools/34.0.0"
ANDROID_JAR="$ANDROID_SDK/platforms/android-34/android.jar"
NDK_DIR="${ANDROID_NDK_HOME:-$ANDROID_SDK/ndk/27.2.12479018}"

# Pick host NDK prebuilt dir (Apple Silicon NDK uses darwin-x86_64 via Rosetta or arm64)
NDK_LLVM="$(find "$NDK_DIR/toolchains/llvm/prebuilt" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
CLANGXX="$NDK_LLVM/bin/aarch64-linux-android34-clang++"

for req in "$ANDROID_JAR" "$BUILD_TOOLS/aapt2" "$BUILD_TOOLS/d8" "$BUILD_TOOLS/zipalign" "$BUILD_TOOLS/apksigner" "$CLANGXX"; do
    if [[ ! -e "$req" ]]; then
        echo "ERROR: Missing required Android toolchain file: $req" >&2
        exit 1
    fi
done

# 3. Locate Khronos OpenXR Android Loader (1.1.43) — auto-download if absent
OPENXR_CACHE="$HOME/.cache/ds-workspace/openxr"
OPENXR_EXTRACTED="$OPENXR_CACHE/extracted"
OPENXR_INC="$OPENXR_EXTRACTED/prefab/modules/headers/include"
OPENXR_LIB_DIR="$OPENXR_EXTRACTED/prefab/modules/openxr_loader/libs/android.arm64-v8a"

if [[ ! -f "$OPENXR_LIB_DIR/libopenxr_loader.so" || ! -f "$OPENXR_INC/openxr/openxr.h" ]]; then
    echo "==> Downloading Khronos openxr_loader_for_android 1.1.43..."
    mkdir -p "$OPENXR_EXTRACTED"
    curl -fsSL "https://repo1.maven.org/maven2/org/khronos/openxr/openxr_loader_for_android/1.1.43/openxr_loader_for_android-1.1.43.aar" \
        -o "$OPENXR_CACHE/openxr_loader.aar"
    unzip -qo "$OPENXR_CACHE/openxr_loader.aar" -d "$OPENXR_EXTRACTED"
fi

# 4. Prepare clean build directories
rm -rf "$OBJ_DIR" "$CLASSES_DIR" "$APK_STAGING"
mkdir -p "$OBJ_DIR" "$CLASSES_DIR" "$APK_STAGING/lib/arm64-v8a"

echo "==> [1/5] Compiling native OpenXR + GLES3 ARM64 library (libdsw_spatial.so)..."
"$CLANGXX" \
    -std=c++20 -O2 -Wall -Wextra -Wno-unused-parameter -Wno-missing-field-initializers -fPIC -shared \
    -static-libstdc++ \
    -I"$OPENXR_INC" \
    -I"$ROOT_DIR/src/cpp" \
    "$ROOT_DIR/src/cpp/gl_renderer.cpp" \
    "$ROOT_DIR/src/cpp/openxr_engine.cpp" \
    -L"$OPENXR_LIB_DIR" -lopenxr_loader \
    -lEGL -lGLESv3 -landroid -llog \
    -Wl,-rpath,'$ORIGIN' \
    -o "$APK_STAGING/lib/arm64-v8a/libdsw_spatial.so"

cp "$OPENXR_LIB_DIR/libopenxr_loader.so" "$APK_STAGING/lib/arm64-v8a/libopenxr_loader.so"

echo "==> [2/5] Compiling SpatialActivity.java -> classes.dex..."
javac \
    --release 11 \
    -classpath "$ANDROID_JAR" \
    -d "$CLASSES_DIR" \
    "$ROOT_DIR/src/java/dev/dsworkspace/spatial/SpatialActivity.java"

R8_JAR="$HOME/.cache/ds-workspace/r8-8.7.18.jar"
if [[ -f "$R8_JAR" ]]; then
    java -cp "$R8_JAR" com.android.tools.r8.D8 \
        --min-api 34 \
        --lib "$ANDROID_JAR" \
        --output "$APK_STAGING" \
        $(find "$CLASSES_DIR" -name "*.class")
else
    "$BUILD_TOOLS/d8" \
        --min-api 34 \
        --lib "$ANDROID_JAR" \
        --output "$APK_STAGING" \
        $(find "$CLASSES_DIR" -name "*.class")
fi

echo "==> [3/5] Linking AndroidManifest.xml with aapt2..."
"$BUILD_TOOLS/aapt2" link \
    -I "$ANDROID_JAR" \
    --manifest "$ROOT_DIR/AndroidManifest.xml" \
    --min-sdk-version 34 \
    --target-sdk-version 34 \
    -o "$BUILD_DIR/base.apk"

echo "==> [4/5] Packaging DEX & uncompressed ARM64 native libraries..."
cp "$BUILD_DIR/base.apk" "$BUILD_DIR/unaligned.apk"
(
    cd "$APK_STAGING"
    zip -q -u "$BUILD_DIR/unaligned.apk" classes.dex
    # Android 14 requires native .so libraries to be stored uncompressed + 4KB page aligned
    zip -q -0 -u "$BUILD_DIR/unaligned.apk" lib/arm64-v8a/libopenxr_loader.so lib/arm64-v8a/libdsw_spatial.so
)

echo "==> [5/5] Aligning (4KB) & signing APK..."
"$BUILD_TOOLS/zipalign" -f -p 4 "$BUILD_DIR/unaligned.apk" "$BUILD_DIR/aligned.apk"

KEYSTORE="$HOME/.cache/ds-workspace/debug.keystore"
if [[ ! -f "$KEYSTORE" ]]; then
    mkdir -p "$(dirname "$KEYSTORE")"
    keytool -genkeypair -v \
        -keystore "$KEYSTORE" \
        -storepass android -keypass android \
        -alias dswdebug \
        -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=DS Workspace Dev,O=DSWorkspace,C=US" >/dev/null 2>&1
fi

"$BUILD_TOOLS/apksigner" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias dswdebug \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$OUT_APK" \
    "$BUILD_DIR/aligned.apk"

"$BUILD_TOOLS/apksigner" verify "$OUT_APK"
echo "==> Built & signed: $OUT_APK ($(du -h "$OUT_APK" | awk '{print $1}'))"
