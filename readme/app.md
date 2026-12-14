# The EFI Libre app (web and Android)

Written 2026-12-14 for developers. How the Flutter app in `app/` is built, tested and released. Every command runs from the root of the EFI Libre checkout. The clean-room and device safety rules in `AGENTS.md` apply to the app exactly as they do to the CLI.

## What it is

One Flutter codebase, two targets:

- 🟢 **Web:** a single-page app on GitHub Pages (<https://rj-xy.github.io/efi-libre/>) that reaches the AutoCal through WebUSB. Chromium browsers only (Chrome, Edge, Brave, Opera).
- 🟢 **Android:** an arm64 APK that uses the Android USB host API through a USB-OTG cable.

It does what the CLI does: identify the device, list folders and download files. It is read-only in the same way.

## Layers

| Path | What it does |
| --- | --- |
| `app/lib/src/core/` | Pure Dart port of the CLI core (`protocol`, `session`, `client`, `errors`, frame log, FTDI transport). No Flutter, no `dart:io`, no browser APIs, so it runs on every target and in plain unit tests. `buildRequest()` in `protocol.dart` is the read-only gate |
| `app/lib/src/core/usb_link.dart` | `UsbLink`: the raw USB interface every platform implements (open, vendor control transfer, bulk OUT, bulk IN) |
| `app/lib/src/usb/` | `UsbPlatform`: finds the AutoCal and saves files. `usb_platform_web.dart` + `webusb_bindings.dart` (WebUSB through `dart:js_interop`; `package:web` has no WebUSB) and `usb_platform_android.dart` (a method channel to `UsbBridge.kt`). The right one is picked by a conditional import |
| `app/android/app/src/main/kotlin/.../UsbBridge.kt` | Android USB host access: permission prompt, claim interface 0, control and bulk transfers on one background thread, saving into `Downloads/EFILibre`. It only moves bytes |
| `app/lib/src/ui/` | `DeviceController` (state, one device operation at a time) and the single screen |

USB details that differ from the CLI:

- 🪵 **WebUSB reads cannot time out or be cancelled.** `WebUsbLink.bulkIn` keeps a transfer that outlives its timeout and hands its data to the next read, so no byte is lost. FTDI chips send a status packet every latency period (2 ms), so a read normally returns quickly anyway.
- 🪵 **Android reports a timeout and an error the same way** (`bulkTransfer` returns -1). Both read as "no data", and the session's own deadline decides.
- 🪵 **Android transfers are capped at 16,384 bytes**, the most older Android versions accept in one bulk transfer.

## Run and test

Needs Flutter 3.47.9 (the version CI pins) and, for Android, JDK 21 and the Android SDK.

```bash
cd app && flutter pub get
cd app && flutter test                  # unit, integration and widget tests, no hardware
cd app && flutter analyze
cd app && flutter run -d chrome         # web app on localhost (WebUSB works on localhost)
cd app && flutter run -d <android-device>
```

Tests:

- `app/test/core/`: unit tests ported from the CLI's tests, including the safety gate over all 65,536 command codes.
- `app/test/integration/`: the whole stack (`AutoCalClient` → `FrameSession` → `FtdiTransport`) against a fake FT245R link and a fake AutoCal.
- `app/test/ui/`: widget tests that drive the screen (disclaimer, connect, list, open a folder, download) against the same fake device.

## Builds and releases

- 🟢 `.github/workflows/ci.yml` analyses and tests the app, builds the web app and an arm64 release APK on every push (except to `main`) and every pull request.
- 🟢 `.github/workflows/release.yml`, on every push to `main`: works out the version, runs CI with it, attaches `efilibre-<version>-arm64.apk` to the GitHub Release next to the CLI files, then deploys the web build to GitHub Pages.
- 🟢 The Android `versionCode` is `X*1000000 + Y*10000 + Z` for version `X.Y.Z` (`.github/scripts/android-version-code.bash`), so every release can update the previous one.
- 🟢 The app shows its version (`--dart-define=APP_VERSION`) in the footer and the About dialog.

### APK signing

Android only updates an app with an APK signed by the same key. The release build reads its key from four GitHub Actions secrets:

| Secret | What it is |
| --- | --- |
| `EFILIBRE_KEYSTORE_BASE64` | The keystore file (`.jks`), base64-encoded |
| `EFILIBRE_KEYSTORE_PASSWORD` | Keystore password |
| `EFILIBRE_KEY_ALIAS` | Key alias |
| `EFILIBRE_KEY_PASSWORD` | Key password |

`app/android/signing/signing-key.bash` sets them up. The first time, it makes the key, saves it SOPS-encrypted (age, the maintainer's key in `.sops.yaml`) to `app/android/signing/release-keystore.sops.yaml`, and sets the four secrets. After that, it sets the secrets again from that backup. The key only ever exists unencrypted in `/tmp` (RAM) while the script runs.

```bash
bash app/android/signing/signing-key.bash
```

🟠 Without the secrets, CI signs with a throwaway debug key: the APK installs, but each release has a different key, so updating means uninstalling first. A lost key means no more updates for existing installs, so keep the age key that decrypts the backup safe.

### GitHub Pages

Pages is set to deploy from GitHub Actions, and the `github-pages` environment allows the `main` and `staging` branches. The web build uses `--base-href /efi-libre/`.
