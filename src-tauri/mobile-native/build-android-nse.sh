#!/usr/bin/env bash
set -euo pipefail

# Build crates/pebble-nse (libpebble_nse.so) into src-tauri/gen/android/app/src/main/jniLibs/
# Usage: ./src-tauri/mobile-native/build-android-nse.sh [release|debug]

PROFILE="${1:-release}"
REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NDK_DIR="${NDK_HOME:-$(ls -d "${ANDROID_HOME:-$HOME/Library/Android/sdk}"/ndk/* 2>/dev/null | sort -V | tail -n 1)}"

if [ -z "${NDK_DIR}" ] || [ ! -d "${NDK_DIR}" ]; then
  echo "Error: Android NDK not found. Set NDK_HOME or ANDROID_HOME." >&2
  exit 1
fi

HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
TOOLCHAIN="${NDK_DIR}/toolchains/llvm/prebuilt/${HOST_TAG}/bin"
CARGO_FLAG=""
OUT_PROFILE="debug"
if [ "${PROFILE}" = "release" ]; then
  CARGO_FLAG="--release"
  OUT_PROFILE="release"
fi

build_abi() {
  local RUST_TARGET="$1"
  local ANDROID_ABI="$2"
  local CLANG_PREFIX="$3"

  echo "Building pebble-nse for ${RUST_TARGET} (${ANDROID_ABI}, ${PROFILE})..."
  local TARGET_UPPER
  TARGET_UPPER="$(echo "${RUST_TARGET}" | tr '[:lower:]-' '[:upper:]_')"
  local TARGET_UNDER
  TARGET_UNDER="$(echo "${RUST_TARGET}" | tr '-' '_')"

  env \
    "CC_${TARGET_UNDER}=${TOOLCHAIN}/${CLANG_PREFIX}26-clang" \
    "CXX_${TARGET_UNDER}=${TOOLCHAIN}/${CLANG_PREFIX}26-clang++" \
    "AR_${TARGET_UNDER}=${TOOLCHAIN}/llvm-ar" \
    "CARGO_TARGET_${TARGET_UPPER}_LINKER=${TOOLCHAIN}/${CLANG_PREFIX}26-clang" \
    cargo build --manifest-path "${REPO_ROOT}/Cargo.toml" -p pebble-nse --lib --target "${RUST_TARGET}" ${CARGO_FLAG}

  local DEST="${REPO_ROOT}/src-tauri/gen/android/app/src/main/jniLibs/${ANDROID_ABI}"
  mkdir -p "${DEST}"
  cp "${REPO_ROOT}/target/${RUST_TARGET}/${OUT_PROFILE}/libpebble_nse.so" "${DEST}/libpebble_nse.so"
  echo "Installed ${DEST}/libpebble_nse.so"
}

build_abi "aarch64-linux-android" "arm64-v8a" "aarch64-linux-android"
build_abi "armv7-linux-androideabi" "armeabi-v7a" "armv7a-linux-androideabi"
