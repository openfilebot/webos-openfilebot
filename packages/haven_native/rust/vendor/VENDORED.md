# Vendored foc-local-first-rs crates

Copied from `foc-local-first-rs` (see `tool/sync_foc_vendor.sh` in the
webos-openfilebot repo root). Do not edit here; edit the upstream crates and
re-run the sync script. Pinned at foc-local-first-rs working tree 2026-12-28 (streaming, no-CDN smart_tv).

Verified 2026-12-28: `dart analyze` (Dart 3.10.7, package:ffi resolved)
reports no issues for `lib/foc_native.dart` + `lib/haven_native.dart`, and a
runtime smoke against the host-built `libhaven_native.so` passed end to end:
tryOpen -> createCache -> publishPiece -> HTTP 206 Range read of the exact
plaintext slice -> cache.get returns the full verified piece.
