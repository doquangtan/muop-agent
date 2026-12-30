#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
target=x86_64-unknown-linux-gnu
cargo build --release --target "$target" --target-dir target
install -Dm755 "target/$target/release/libtinyasr_ffi.so" ../../linux/libs/libtinyasr_ffi.so
