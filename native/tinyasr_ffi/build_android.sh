#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
target=aarch64-linux-android

# Ưu tiên NDK được chỉ định, sau đó tìm bản mới nhất có clang trong SDK.
ndk_candidates() {
  if [[ -n "${ANDROID_NDK_HOME:-}" ]]; then
    printf '%s\n' "$ANDROID_NDK_HOME"
  fi
  for sdk in "${ANDROID_HOME:-}" "$HOME/Android/Sdk"; do
    [[ -d "$sdk/ndk" && -n "$sdk" ]] || continue
    printf '%s\n' "$sdk"/ndk/* | sort -Vr
  done
}

linker=
while IFS= read -r ndk; do
  for clang in "$ndk"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android24-clang; do
    if [[ -x "$clang" ]]; then
      linker="$clang"
      break 2
    fi
  done
done < <(ndk_candidates)
if [[ -z "$linker" ]]; then
  echo "Không tìm thấy aarch64-linux-android24-clang. Kiểm tra ANDROID_NDK_HOME hoặc ANDROID_HOME." >&2
  exit 1
fi

if ! rustup target list --installed | grep -Fxq "$target"; then
  rustup target add "$target"
fi
echo "Android linker: $linker"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$linker"
cargo build --release --target "$target" --target-dir target
install -Dm755 "target/$target/release/libtinyasr_ffi.so" \
  ../../android/app/src/main/jniLibs/arm64-v8a/libtinyasr_ffi.so
