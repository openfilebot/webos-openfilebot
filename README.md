# Haven for LG TV

**OpenFileBot's app for LG TVs.** Play and view what your membership opens, on the biggest
screen in the house — for LG TVs with webOS 26 or later.

## What it does

- **Five rooms, one for each kind of media** — video, audio, pictures, documents, other files —
  each browsed the way it deserves. The main screen is the house from above; every room is in view.
- **Sign in by scanning a code.** No passwords on the TV — your phone approves the session.
- **Honest about access.** Not a member, not open yet, and could-not-check are three different
  answers — the app tells you which.
- **Built for the remote.** Arrows, OK and Back, equally at home with the Magic Remote's pointer.
  Every target is sized for three metres, and the app respects the TV's reduced-motion setting.
- **Private by design.** No accounts, no adverts, no analytics. What you play never leaves the TV.
- **Streamed, not stored.** Files come straight from Filecoin storage providers through the native foc engine, several at once — never through a CDN, and files are never kept as a stored copy. While you watch, already-fetched sealed blocks may spill to a temporary cache sized from the TV's free storage (a quarter of it, at most 4 GB), so a slow connection — or a long pause — builds a playback lead instead of stalling; it is evicted as space is needed and never holds decrypted files.

## Before the first build

Five things have to come from you. The app says so plainly when one of the first two is missing.

| What | Why | Where |
|---|---|---|
| A WalletConnect project id | Nobody can sign in without one | `config.local.json`, copied from `config.example.json` |
| The native library | Decryption and storage. **The app will not start without it.** | `tool/build_native.sh arm` and `… arm64` |
| LG's `video_player` package for webOS | Video and audio | `pubspec.yaml`. Look in LG's plugin repository, `lg-flutter-webos/plugins`. |
| PDFium for the TV (optional) | PDF pages. Without it, PDFs are listed but not shown. | `packages/haven_native/webos/lib/<arm or arm64>/libpdfium.so` |
| Icon and splash images | LG requires 80×80, 130×130, 400×400 and 1920×1080 PNGs | Export from `store/art/`, then see below |

PDFium has to be built for the TV's calling convention. For 32-bit ARM that means
`arm_float_abi="softfp"`.

For the images, export `icon.svg` to `webos/meta/icon.png` (80×80) and `largeIcon.png` (130×130),
and `splash.svg` to `splash.png` (1920×1080). Then set `"largeIcon": "largeIcon.png"` and
`"splashBackground": "splash.png"` in `webos/meta/appinfo.json`, and `"noSplashOnLaunch": false`.
The icon there now is LG's template icon, which LG's store will not accept.

## Build

`WSLC.md` documents the full toolchain setup — the LG `flutter-webos` SDK, the webOS NDK, and
the container they were verified in. The short version on Ubuntu:

```bash
cp config.example.json config.local.json     # then fill it in
bash tool/build_native.sh arm
bash tool/build_native.sh arm64
flutter-webos pub get
flutter-webos build webos --release --dart-define-from-file=config.local.json
```

Only `arm` is supported: there are no `webos-arm64` engine artifacts and the NDK has no aarch64
sysroot. The GitHub `Build webOS` workflow produces the `arm` IPK on every push.

`config.local.json` is ignored by git. Nothing in it is secret on a TV: anyone can unpack an app.
Use a WalletConnect id limited to this app, and an RPC provider key that is restricted the same way.

## Test

```bash
cd packages/haven_native/rust && cargo test && cargo build --release && cd -
LD_LIBRARY_PATH="$PWD/packages/haven_native/rust/target/release" flutter test
```

Without the native library, the decryption tests are skipped and the rest still run.

**First run on a TV — try these first.** They decide whether the approach holds:

1. Does the TV's player open an address on the TV itself (`http://127.0.0.1:…`)?
2. Does Back work on the main screen and elsewhere?
3. Does a wallet accept the QR code, and a signature after it?

## Finding your way around

| Folder | Holds |
|---|---|
| `lib/app` | Start-up, settings from the build, the shared services |
| `lib/screens` | The plan, the rooms, the door, the viewers, sign-in, search, settings |
| `lib/ui` | Colours, lettering, symbols, buttons, and every word the app says (`copy.dart`) |
| `lib/remote` | Keys, Back, pointer, wheel, held arrows |
| `lib/state` | Library, membership, wallet, opening, settings |
| `lib/content` | Streaming (natively, from several storage providers at once), decrypting and serving files, in their own isolate |
| `lib/arkiv`, `access`, `ic`, `wallet` | The public index, membership, the key service, WalletConnect |
| `packages/haven_native` | Rust for keys and ciphers, and the optional PDF binding |
