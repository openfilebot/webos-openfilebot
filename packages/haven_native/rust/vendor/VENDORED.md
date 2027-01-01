# Vendored foc-local-first-rs crates

Upstream: https://github.com/openfilebot/foc-local-first-rs/commit/a40727d2e30fa3b7e275de9ac060e48a39736267

This snapshot uses foc-cache 0.4.0, foc-core 0.1.0 and foc-ffi 0.1.0.
Run `bash tool/sync_foc_vendor.sh /path/to/foc-local-first-rs` from the app
root with upstream checked out at the revision above. Update this record
and the native Cargo.lock when advancing the pin.

The upstream revision includes 32-bit statvfs arithmetic and enters the
cache runtime for prefetch on Dart FFI threads. No local patches are needed.
Do not edit the vendored sources directly.
