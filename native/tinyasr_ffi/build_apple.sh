#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
if [[ "$(uname -s)" != Darwin ]]; then
  echo "Cần macOS và Xcode để build TinyASR cho iOS và macOS." >&2
  exit 1
fi

for target in aarch64-apple-ios aarch64-apple-darwin; do
  rustup target add "$target"
  cargo build --release --target "$target" --target-dir target
  archive="target/$target/release/libtinyasr_ffi.a"
  test -s "$archive"
  echo "$PWD/$archive"
done
