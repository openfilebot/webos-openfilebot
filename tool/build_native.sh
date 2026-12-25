#!/usr/bin/env bash
# Builds libhaven_native.so for the TV. Run on Ubuntu, with the webOS NDK environment sourced
# (it provides CROSS_COMPILE and SDKTARGETSYSROOT) and rustup installed.
#
#   tool/build_native.sh arm      # most LG TVs: 32-bit ARM, soft-float calling convention
#   tool/build_native.sh arm64
set -euo pipefail

arch="${1:-arm}"
case "$arch" in
  arm)   target="armv7-unknown-linux-gnueabi" ;;
  arm64) target="aarch64-unknown-linux-gnu" ;;
  *) echo "usage: $0 [arm|arm64]" >&2; exit 64 ;;
esac

: "${CROSS_COMPILE:?source the webOS NDK environment first}"
: "${SDKTARGETSYSROOT:?source the webOS NDK environment first}"

root="$(cd "$(dirname "$0")/.." && pwd)"
crate="$root/packages/haven_native/rust"
out="$root/packages/haven_native/webos/lib/$arch"
key="$(echo "$target" | tr 'a-z-' 'A-Z_')"

export "CARGO_TARGET_${key}_LINKER=${CROSS_COMPILE}gcc"
export "CARGO_TARGET_${key}_RUSTFLAGS=-C link-arg=--sysroot=${SDKTARGETSYSROOT}"

rustup target add "$target"
cargo build --release --manifest-path "$crate/Cargo.toml" --target "$target"
mkdir -p "$out"
cp "$crate/target/$target/release/libhaven_native.so" "$out/"
echo "Wrote $out/libhaven_native.so"
