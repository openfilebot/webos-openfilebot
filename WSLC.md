# Developing in the `webos-dev` WSLC container

This project must be built on **Ubuntu** (webOS/Flutter-for-webOS only supports Ubuntu).
We use **WSLC** (`wslc.exe`, the WSL container CLI — Docker-like), **not** a WSL distro.
Do not run `wsl --install` or create distros; everything lives in the container below.

> **This machine is ARM64 (aarch64).** LG's webOS NDK is x86_64-only and WSLC has no
> `--platform`/binfmt/qemu support, so the NDK toolchain runs under **qemu-user
> emulation** via wrapper scripts (see "qemu wrappers" below). Builds work but native
> compiles are noticeably slower. `arm64` target is NOT supported (no arm64 NDK
> sysroot, no `webos-arm64` engine artifacts) — build `--target-arch arm` only.

## The environment

| Thing | Value |
|---|---|
| Container | `webos-dev` (created from `ubuntu:24.04` arm64, `sleep infinity`) |
| Project mount | `C:\path\to\lgtv-openfilebot` → `/workspace` |
| Shell user | `root` (`HOME=/root` inside the container) |
| Node | v20.20.2 arm64 at `/usr/local` (ares-cli 3.2.6 requires Node >= 20) |
| ares CLI | `@webos-tools/cli` 3.2.6 (`ares-package`, `ares-install`, `ares-device`, …) |
| Flutter | LG `flutter-webos` at `/opt/flutter-webos` (Flutter 3.47.9, engine `c197ca5199`) |
| webOS NDK | 12.0.0 at `/usr/local/starfish-sdk-x86_64` (x86_64, qemu-wrapped) |
| Rust | stable via rustup at `/root/.cargo` |

## Golden rule: always exec into the container

Never build on Windows or in Git Bash directly:

```bash
wslc exec webos-dev bash -lc 'export HOME=/root; <command>'
```

Two Windows/Git-Bash gotchas make the `export HOME=/root;` prefix mandatory:

1. **HOME leaks from Git Bash** (`HOME=/c/Users/<you>`), which breaks `ares-*` and
   `flutter-webos` (`Cannot find module 'null/fis-conf.js'`).
2. **Path mangling**: prefix commands containing container paths with
   `MSYS_NO_PATHCONV=1`, e.g. `MSYS_NO_PATHCONV=1 wslc exec webos-dev bash -lc '...'`.

## Common commands

```bash
# Interactive shell (recommended)
MSYS_NO_PATHCONV=1 wslc exec -it webos-dev bash -l

# One-off
wslc exec webos-dev bash -lc 'export HOME=/root; flutter-webos doctor -v'
wslc exec webos-dev bash -lc 'export HOME=/root; ares-package -n'

# Lifecycle (needed after Windows/WSL restart — containers do not auto-start)
wslc ps -a
wslc start webos-dev
wslc stop webos-dev
wslc rm -f webos-dev   # destroy; project files are safe (bind mount)
```

## Build

```bash
export HOME=/root
export PATH="/opt/flutter-webos/bin:/usr/bin:$PATH"
export WEBOS_FLUTTER_NDK_ENV="/usr/local/starfish-sdk-x86_64/environment-setup-ca9v1-webosmllib32-linux-gnueabi"
. "$WEBOS_FLUTTER_NDK_ENV"

cp config.example.json config.local.json   # fill in WalletConnect project id etc.
bash tool/build_native.sh arm               # 32-bit ARM only; arm64 unsupported
flutter-webos pub get
flutter-webos build webos --debug --target-arch arm
# or: flutter-webos build webos --release --target-arch arm --dart-define-from-file=config.local.json
```

Verified working: `flutter-webos build webos --debug --target-arch arm` produces
`build/webos/arm/debug/ipk/app.openfilebot.havenlgtv_1.0.0_arm.ipk`.

### Native lib build (Rust) — important env detail

`tool/build_native.sh` needs the NDK env for `CROSS_COMPILE`/`SDKTARGETSYSROOT`,
but the OE env script also leaks x86_64 host `cc`/flags that break Rust's **host**
build scripts/proc-macros. The working invocation (also in shell history) is:

```bash
export HOME=/root PATH=/root/.cargo/bin:/usr/bin:$PATH
. "$WEBOS_FLUTTER_NDK_ENV"
export PATH=/usr/bin:/root/.cargo/bin:$PATH   # keep arm64 gcc/cc first for host builds
unset CC CXX CFLAGS CXXFLAGS CPPFLAGS LDFLAGS HOST_CC HOST_CXX
bash tool/build_native.sh arm
```

## How the x86_64 NDK runs on arm64 (qemu wrappers)

LG's NDK installer refuses aarch64 hosts, so it was patched (`INST_ARCH=x86_64`
in `/opt/NDK/installer-patched.sh`) and installed anyway. All 355 x86_64 ELF
executables under `/usr/local/starfish-sdk-x86_64` were wrapped:

- real binary renamed to `<name>.x86real`
- `<name>` is now a shell script: `exec /usr/bin/qemu-x86_64 -0 "$(basename "$0")" "<path>.x86real" "$@"`
- amd64 shared libs installed via `[arch=amd64]` apt source (`libc6:amd64` etc.)

The `-0` flag preserves argv[0] — required because LLVM tools (`llvm-ar`/`llvm-ranlib`
share one binary) change behavior based on the invoked name.

If the NDK is ever reinstalled, re-run the wrap step (see shell history).

## Local patch to flutter-webos

`/opt/flutter-webos/lib/commands/build.dart` was patched to allow `arm64` host →
`arm` target (upstream check `hostArch != targetArch && hostArch == 'arm64'` blocks
it). The tool snapshot was rebuilt by deleting `bin/cache/flutter-webos.{snapshot,stamp}`.
A `git pull` of flutter-webos will conflict/overwrite — re-apply if needed.

## Gotchas

- `flutter-webos doctor -v` must show `[✓]` for Flutter, webOS toolchain, Linux toolchain.
  Android toolchain / Chrome failures are irrelevant for webOS.
- Node must be **>= 20** for `@webos-tools/cli` 3.2.6 (the older doc's "Node 14–16"
  range is outdated). Do not `apt install nodejs` (Ubuntu 24.04 ships Node 18).
- Only `--target-arch arm` works: no `webos-arm64` engine artifacts exist and the
  NDK has no aarch64 sysroot.
- `/root/.bashrc` already exports the flutter-webos PATH and `WEBOS_FLUTTER_NDK_ENV`,
  but you must still `. "$WEBOS_FLUTTER_NDK_ENV"` per session before building.
- `config.local.json` is git-ignored; create it from `config.example.json`.
