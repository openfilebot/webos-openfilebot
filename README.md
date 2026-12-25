# Haven for LG TV

Play and view what your membership opens, on the largest screen in the house. For LG TVs with
webOS 26 or later.

> **Nobody has built or run this yet.** It was written and reviewed by reading alone, in a folder
> where running anything was off limits. Expect to fix things in the first build.

## What it does

- **Five rooms, one for each kind of media**: video, audio, pictures, documents, other files. Each
  is browsed in a way that suits it.
- **Sign in by scanning a code.** Your private key stays on your phone.
- **Tells you the truth about access.** Not a member, not open yet and could not check are three
  different answers.
- **Works with only the arrows, OK and Back**, and equally well with the Magic Remote's pointer.
- **Keeps to itself.** No accounts, adverts or measuring. What you play never leaves the TV.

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

On Ubuntu, with LG's Flutter toolkit and webOS NDK set up as `flutter-webos-main/doc` describes:

```bash
cp config.example.json config.local.json     # then fill it in
bash tool/build_native.sh arm
bash tool/build_native.sh arm64
flutter-webos pub get
flutter-webos build webos --release --dart-define-from-file=config.local.json
```

`config.local.json` is ignored by git. Nothing in it is secret on a TV: anyone can unpack an app.
Use a WalletConnect id limited to this app, and an RPC provider key that is restricted the same way.

## Test

```bash
cd packages/haven_native/rust && cargo test && cargo build --release && cd -
LD_LIBRARY_PATH="$PWD/packages/haven_native/rust/target/release" flutter test
```

Without the native library, the decryption tests are skipped and the rest still run.

**On a real TV, try these first.** They decide whether the approach holds:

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
| `lib/content` | Finding, fetching, decrypting and serving files, in their own isolate |
| `lib/arkiv`, `access`, `ic`, `wallet` | The public index, membership, the key service, WalletConnect |
| `packages/haven_native` | Rust for keys and ciphers, and the optional PDF binding |
