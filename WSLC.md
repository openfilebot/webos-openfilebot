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
| webOS NDK | **11.4.0** at `/usr/local/starfish-sdk-x86_64-11.4.0` (x86_64, qemu-wrapped). 12.0.0 also installed at `/usr/local/starfish-sdk-x86_64` but produces apps that exit before creating a window on webOS 11.2.0 TVs — use 11.4 |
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
export WEBOS_FLUTTER_NDK_ENV="/usr/local/starfish-sdk-x86_64-11.4.0/environment-setup-ca9v1-webosmllib32-linux-gnueabi"
. "$WEBOS_FLUTTER_NDK_ENV"

cp config.example.json config.local.json   # fill in WalletConnect project id etc.
bash tool/build_native.sh arm               # 32-bit ARM only; arm64 unsupported
flutter-webos pub get
flutter-webos build webos --debug --target-arch arm
# or: flutter-webos build webos --release --target-arch arm --dart-define-from-file=config.local.json
```

Verified working: `flutter-webos build webos --debug --target-arch arm` produces
`build/webos/arm/debug/ipk/app.openfilebot.havenlgtv_1.0.0_arm.ipk`, and the app
runs on the LG TV at 192.168.68.59 (webOS 11.2.0).

> **NDK must match the TV's webOS release.** With NDK 12.0.0 the app installs and
> launches but exits before creating a window (Dart VM service starts, then the
> process dies; no `NL_VSC` surface event) — same symptom as upstream issue
> lg-flutter-webos/flutter-webos#8. NDK 11.4.0 (installed 2026-12-27) works on
> webOS 11.2.0. flutter-webos only has engine artifacts for NDK 11.4/12.0/12.1;
> 11.2.0 is not usable. NDK 11.4.0 was installed the same way as 12.0.0: patched
> installer (`INST_ARCH=x86_64`) + qemu-wrap all x86_64 executables (355 files,
> wrappers call `/usr/bin/qemu-x86_64` with the `.x86real` path). Its
> post-relocate step fails on aarch64 (x86_64 python) but the toolchain works
> anyway — cmake setup may be incomplete if the build complains.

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

LG's NDK installer refuses aarch64 hosts, so it was patched (`INST_ARCH=x86_64`)
and installed anyway. All 355 x86_64 ELF executables under each SDK dir were
wrapped (12.0.0: `exec /usr/bin/qemu-x86_64 -0 "$(basename "$0")" "<path>.x86real" "$@"`;
11.4.0: `exec /usr/bin/qemu-x86_64 "<path>.x86real" "$@"` — the absolute qemu
path avoids recursing into the SDK's own wrapped `qemu-x86_64`).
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

## Deploying to the TV (ares 3.x)

`ares-install` has no `--passphrase` flag in CLI 3.x — devices are SSH targets:

```bash
# one-time: register + fetch key (prompts for the Dev Mode passphrase)
ares-setup-device -a tv -i "username=prisoner" -i "host=192.168.68.59" -i "port=9922" \
  -i "default=true"
echo "<passphrase>" | ares-novacom --getkey -d tv   # writes /root/.ssh/tv_webos (encrypted PEM)
ares-setup-device -m tv -i "passphrase=<passphrase>"

# every deploy
ares-install -d tv build/webos/arm/debug/ipk/app.openfilebot.havenlgtv_1.0.0_arm.ipk
ares-launch  -d tv app.openfilebot.havenlgtv
```

The downloaded key is an encrypted RSA PEM; the Dev Mode passphrase decrypts it
(`openssl rsa -in ~/.ssh/tv_webos -passin pass:<pp>` verifies). Debugging:
`ares-novacom -d tv -r '<shell command>'` runs commands on the TV;
`/var/log/messages` has SAM/LSM launch events; app stdout is in
`/media/developer/apps/usr/palm/applications/<id>/appdata/log/<id>`.
