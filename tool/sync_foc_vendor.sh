#!/usr/bin/env bash
# Vendors the foc-local-first-rs crates into haven_native so libhaven_native.so
# builds self-contained on the TV build machine (no sibling checkout needed).
# Re-run after every foc-local-first-rs change; commit the vendor/ tree.
#
#   tool/sync_foc_vendor.sh [path-to-foc-local-first-rs]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
src="${1:-${FOC_RS:-$root/../foc-local-first-rs}}"
dst="$root/packages/haven_native/rust/vendor"
for crate in foc-core foc-cache foc-ffi; do
  test -f "$src/crates/$crate/Cargo.toml" || { echo "missing $src/crates/$crate" >&2; exit 1; }
  rm -rf "$dst/$crate"
  mkdir -p "$dst/$crate"
  cp -r "$src/crates/$crate/src" "$dst/$crate/"
  cp "$src/crates/$crate/Cargo.toml" "$dst/$crate/"
  test -d "$src/crates/$crate/tests" && cp -r "$src/crates/$crate/tests" "$dst/$crate/" || true
done
echo "Vendored foc crates from $src into $dst"
