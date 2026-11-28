# FluxDown

[中文](README.md)

FluxDown is a multi-protocol downloader for desktop and mobile. The current source version is [1.0.28-alpha.1](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.28-alpha.1), a mobile-only alpha release; the stable desktop release remains [1.0.27](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.27). Features below describe the current source; historical verification is labeled separately.

Development update (2026-11-28): the Kotlin rewrite is now the independent [KDown](https://github.com/lonnnnnng/KDown) project. This repository maintains Rust, the desktop GUI, CLI, and Flutter mobile app. Shared fixes for HTTP 416, HLS caching and memory usage, Torrent progress, and queue races have been backported to the mainline source; no new release has been published. See the [backport scope and verification](docs/rust-backport-20261128.md) (Chinese).

### 1.0.28-alpha.1 Mobile Alpha (2026-09-28)

Development verification (2026-11-28, unreleased): Flutter now passes SFTP host verification to Rust, retains legacy Torrent/Magnet tasks during migration, and completes HLS remuxing and final SHA-256 validation before reporting success. Targeted macOS GUI and Redmi Note 8 Pro regressions passed; see the [verification report](docs/flutter-mainline-verification-20261128.md) (Chinese). Android libtorrent has been rebuilt with 16 KB alignment. Debug/Release APK and AAB native-library checks passed, the Redmi startup warning is gone, and native Torrent/Magnet selection and pause/resume tests passed. Runtime verification on a 16 KB kernel remains pending; see the [alignment report](docs/android-16kb-verification-20261128.md) (Chinese).

Moves Torrent/Magnet metadata retrieval and file selection on Android/iOS to Rust FFI. Rust failures now surface directly instead of falling back to Dart metadata parsing. This release publishes only the Android arm64-v8a mobile package; desktop artifacts are not republished. See the [release notes](docs/releases/1.0.28-alpha.1.md) (Chinese).

### 1.0.27 Update (2026-09-27)

Adds mobile input validation, fixes the startup recovery race, adds iOS Simulator UI smoke coverage, and corrects Torrent/Magnet detail metrics. P2-06 formal signing and compliant distribution remains environment-gated and unfinished. See the [release notes](docs/releases/1.0.27.md) (Chinese).

### 1.0.26 Update (2026-09-26)

Strengthened Android Release protocol evidence with isolated Torrent/Magnet outputs and SHA-256 checks, and synchronized the current macOS GUI regression report and cross-platform verification docs. See the [release notes](docs/releases/1.0.26.md) (Chinese).

## Current Status

- Desktop supports Windows, macOS, and Linux, with the `fluxdown` CLI and a Tauri + React GUI.
- Mobile supports Android and iPhone through a Flutter app.
- The desktop GUI is focused on two pages, download queue and settings, with a compact state rail, transfer metrics, and task table. The mobile home screen keeps the queue and settings entry.
- Desktop task rows start or pause on click; right-click, long press, or the overflow button opens actions for copy, open, share, properties, redownload, and delete.
- New tasks support link input, automatic protocol detection and naming, save-as names, and output locations. Desktop, CLI, and mobile support optional SHA-256 file verification. Mobile also offers QR scanning and clipboard input.
- Settings cover download location, concurrent downloads, download thread count, auto retry count, and max download speed.
- Desktop supports a system tray, close-to-tray behavior, single-instance protection, completion/failure notifications, and optional clipboard monitoring, plus update checks, installer downloads, and window-size restoration.
- Desktop tasks show ETA and support per-task limits that override the global download speed limit. Mobile currently uses global download settings.
- Supported protocols include HTTP/HTTPS, WebDAV/WebDAVS, FTP/FTPS, m3u8/HLS, SFTP, SMB, `.torrent`, Magnet, and ed2k handoff.
- Torrent/Magnet tasks use real names after metadata is available. Mobile supports file selection and folder details; desktop CLI/Tauri commands accept file indices. Desktop details show files, trackers, peers, and session rates. Current source adds runtime per-file progress; static metadata does not imply downloaded bytes.
- HLS supports master variant selection, cached-segment resume, and optional TS output across desktop, CLI, and the mobile new-task form. Remuxing to `.mp4` is attempted when supported; failures safely fall back to `.ts`.
- Mobile speed limiting, cancellation-aware pause, chunk cancellation for FTP/SFTP/SMB/HLS, and Torrent speed settings are wired through the download controller. Successful ed2k handoff uses `handedOff` and is not reported as an internal FluxDown download completion.
- CLI and desktop redact usernames and passwords in URLs, and support system credential references so new credentials do not enter the queue. Save-as names are sanitized to a single file name. Android/iOS now store and select credential references through Keystore/Keychain-backed secure storage; password credentials are passed transiently to Rust FFI or Dart for the active request, while private keys remain in the Dart SFTP handshake, and task JSON never contains the secret material.
- Mobile protocol detection and Torrent/Magnet metadata preview use Rust through FFI; metadata failures surface directly instead of falling back to Dart parsing. When the native library is available, HTTP/HTTPS/WebDAV(S)/HLS and Torrent/Magnet tasks with confirmed file selections prefer the Rust queue; SFTP private keys and ed2k handoff remain in Dart/native adapters.
- Normal commits and tag pushes do not trigger GitHub Actions. CI is run manually only for explicit packaging or release work.

### 1.0.20 Update (2026-09-12)

Fixed the missing `libtorrent_flutter` simulator static library and Swift async callback lifetime annotation that blocked iOS simulator builds. The build now restores and validates the simulator slice before CocoaPods/Xcode runs, and uses a UTF-8 CocoaPods environment. See the [release notes](docs/releases/1.0.20.md) (Chinese).

### 1.0.21 Update (2026-09-12)

Fixed CI preparation when Flutter has not generated `ios/.symlinks` yet. The build now falls back to the locked `libtorrent_flutter` package in Pub cache before restoring and validating the simulator slice. See the [release notes](docs/releases/1.0.21.md) (Chinese).

### 1.0.22 Update (2026-09-12)

Fixed iOS Release builds where only the simulator slice was restored and the `ios-arm64` device slice was missing. The preparation step now restores and validates both device and simulator static libraries. See the [release notes](docs/releases/1.0.22.md) (Chinese).

### 1.0.19 Update (2026-09-12)

Added mobile current-version checks, Release Notes display, and a direct Android APK download entry. The update dialog now scrolls long notes and keeps the three actions aligned to the right. Desktop and mobile Torrent/Magnet metadata, multi-file selection, folder details, and pause/resume/cancel validation are synchronized; mobile upgrades `libtorrent_flutter` to `2.0.0`. Earlier cross-platform download, recovery, default settings, and release-asset improvements remain included. See the [release notes](docs/releases/1.0.19.md) (Chinese).

### 1.0.17 Update (2026-09-08)

Fixed the Windows desktop binary being linked as a Console subsystem application. Launching the app no longer opens an accompanying command window, and closing an unrelated console no longer terminates the app. Optional backend probes no longer flash console windows on Windows. Release validation now checks the PE subsystem of the actual desktop and CLI binaries. See the [release notes](docs/releases/1.0.17.md) and [verification record](docs/download-verification.md) (Chinese).

### 1.0.16 Update (2026-09-08)

Fixed iOS FFI linkage, mobile JSON decoding/memory ownership, desktop Torrent per-file progress, and cross-process queue writes. Public assets contain 11 uploaded files, or 13 entries including source archives. Conservative binary trimming, separate Dart symbols, and package compression retain all protocols and three Android ABIs. See the [release notes](docs/releases/1.0.16.md), [size optimization record](docs/release-size-optimization.md), and [fix verification report](docs/bugfix-verification-20260908.md) (Chinese).

## Screenshots

The following `v1.0.17` captures show the queue, new-task dialog, and settings on Windows, macOS, and Android.

### Windows Desktop

| Queue | New Task | Settings |
| --- | --- | --- |
| <img src="img/v1.0.17/windows/download-list.png" alt="Windows queue" width="320"> | <img src="img/v1.0.17/windows/new-task.png" alt="Windows new task" width="320"> | <img src="img/v1.0.17/windows/settings.png" alt="Windows settings" width="320"> |

### macOS Desktop

| Queue | New Task | Settings |
| --- | --- | --- |
| <img src="img/v1.0.17/macos/download-list.png" alt="macOS queue" width="320"> | <img src="img/v1.0.17/macos/new-task.png" alt="macOS new task" width="320"> | <img src="img/v1.0.17/macos/settings.png" alt="macOS settings" width="320"> |

### Android

| Queue | New Task | Settings |
| --- | --- | --- |
| <img src="img/v1.0.17/android/download-list.png" alt="Android queue" width="220"> | <img src="img/v1.0.17/android/new-task.png" alt="Android new task" width="220"> | <img src="img/v1.0.17/android/settings.png" alt="Android settings" width="220"> |

## Verification Boundary

| Platform | Verified | Still Needed |
| --- | --- | --- |
| macOS Desktop/CLI | Release CLI covers HTTP/HLS/FTP/FTPS/SFTP/SMB/Torrent/Magnet plus queue controls. Foreground desktop GUI has completed real validation for 12 protocol cases. Tauri commands cover HTTP/HLS/WebDAV/FTP/FTPS/SFTP/SMB/Torrent/Magnet. | ed2k is handed off to an external client by product definition; WebDAV/WebDAVS transport mapping is verified, while full directory traversal still needs a separate pass. |
| Windows Desktop/CLI | CI artifacts have been published. A Windows development machine completed CLI real-download validation for 12 protocol cases and native Tauri GUI foreground validation for 12 protocol cases. ed2k completed the product-defined system handoff flow. In `1.0.11`, CLI and native GUI were re-verified against real public internet resources (Cloudflare, curl.se, Apple BipBop, Rebex, Debian) covering HTTP/HTTPS, FTP, SFTP, HLS, queue controls, and speed limiting; see the [Windows real-resource verification report](docs/windows-real-resource-verification.md). | ed2k is not completed by FluxDown's own internal downloader. GUI verification used a dedicated E2E window and isolated queue. FTPS servers that enforce TLS session reuse (vsftpd default config, Rebex) are not supported for data transfer yet; this is an upstream suppaftp engine limitation ([suppaftp#93](https://github.com/veeso/suppaftp/issues/93)). |
| Linux Desktop/CLI | CI builds Linux CLI, GUI executable, `.deb`, and `.rpm` artifacts and checks that they are non-empty. | Installing the Linux GUI in a desktop environment and completing a real download is still pending. |
| Android App | The previous `1.0.26 (27)` Release installs and launches; the Rust FFI device smoke covers HTTP, HLS TS, master variant/fMP4, and all four tasks finish. This release keeps the mobile input validation and startup recovery fixes. Flutter tests and host Rust FFI regression pass. | ed2k remains an external-handler boundary; QR, directory permissions, long-running background behavior, and signed distribution still need environment-specific verification. |
| iOS App | Historical simulator smoke covers HTTP and fMP4/BYTERANGE/TS HLS. Local simulator and unsigned device builds pass on 2026-09-08, with all 8 FFI exports checked in the linked binaries. Build outputs remain in Actions Artifacts. | No new in-app download pass. Signed IPA and physical iPhone QR, file picking, and share/open checks remain pending. There is no end-user iOS installation package in Release. |

Historical download results do not replace regression testing on current source. See [Download verification status](docs/download-verification.md) for evidence.

## Quick Start

### CLI

```sh
cargo run -p fluxdown-cli -- doctor
cargo run -p fluxdown-cli -- detect "https://example.com/file.zip"
cargo run -p fluxdown-cli -- download "https://example.com/file.zip" --output ./downloads
cargo run -p fluxdown-cli -- add "https://example.com/file.zip" --output ./downloads
cargo run -p fluxdown-cli -- run --concurrency 2
# Select the second master-playlist variant and keep the TS output
cargo run -p fluxdown-cli -- download "https://example.com/master.m3u8" --output ./downloads --hls-variant-index 1 --hls-keep-ts
```

`download` runs immediately and prints a JSON summary. `add` writes a task into the queue. `run` executes queued tasks with the requested concurrency. `--sha256 <64-char-hex>` verifies the final file. HLS commands accept `--hls-variant-index <index>` (zero-based) and `--hls-keep-ts`; `download`/`add` save these task options, while `start`/`run` can temporarily select a variant or enable TS output.

### Desktop

```sh
npm ci
npm run desktop:build
```

On macOS, the app bundle is generated at `target/release/bundle/macos/FluxDown.app`; run `npm run desktop:dmg` to create a standard drag-to-install image. Open the DMG, drag `FluxDown.app` to `Applications`, and then launch `/Applications/FluxDown.app` from the system instead of opening the DMG each time. Run `npm run desktop:dev` for native development, or `npm run desktop:web` for a frontend-only preview.

### Android

```sh
cd apps/mobile
flutter analyze
flutter test
flutter build apk --debug
flutter build apk --release --split-per-abi --target-platform android-arm64
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk build/app/outputs/flutter-apk/app-release.apk
flutter build appbundle --release
```

These Flutter commands do not compile Android Rust libraries. Follow [mobile FFI builds](docs/build-release.md#移动端-rust-ffi) to populate `jniLibs` first. Without the library, protocol detection falls back to Dart; a working app alone does not prove FFI works.

### iOS

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
cd apps/mobile
flutter build ios --simulator
LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 flutter build ios --no-codesign
```

Runner automatically builds and statically links Rust FFI, targeting iOS 15.0 or later. A signed IPA additionally requires an Apple certificate, provisioning profile, Team ID, and keychain password. See [Build and release](docs/build-release.md).

## Release Assets

Releases `v1.0.16` and `v1.0.17` contain 11 uploaded files. Starting with `v1.0.18`, a standard release contains 10 uploaded files, plus GitHub's two automatic source archives, for 12 entries:

| Purpose | Downloads |
| --- | --- |
| Mobile installation | Android release APK |
| Desktop installation | Windows x64 Setup EXE, macOS ARM64 DMG, Linux x64 DEB/RPM |
| Command line | Windows x64 CLI ZIP; macOS ARM64 / Linux x64 CLI TAR.GZ |
| License notices | LICENSE, third-party license notices |

Debug APK, AAB, iOS validation bundles, MSI, raw desktop binaries, and the macOS App directory remain in the corresponding Actions Artifacts, outside the end-user download list. See the [mobile alpha release notes](docs/releases/1.0.28-alpha.1.md) and the [stable desktop release notes](docs/releases/1.0.27.md) for signing and verification limits. The manifest remains an internal CI check and is not shown as a checksum table on the release page.

Extract the CLI archive and run `fluxdown` / `fluxdown.exe`; Unix executable permissions are retained. Future Android Release APK/AAB artifacts provide `arm64-v8a` only, avoiding three copies of the Rust native library; historical releases keep the ABI range documented in their release notes. Release uses R8; Dart symbols and R8 mapping are retained separately in Actions Artifacts.

Release pages: [Mobile Alpha 1.0.28-alpha.1](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.28-alpha.1) · [Stable desktop 1.0.27](https://github.com/lonnnnnng/fluxdown/releases/tag/v1.0.27).

## Documentation

- [Documentation index](docs/README.md)
- [Requirements](docs/requirements.md)
- [Technical architecture](docs/architecture.md)
- [Protocol support matrix](docs/protocols.md)
- [Download verification status](docs/download-verification.md)
- [2026-09-08 fix verification and documentation audit](docs/bugfix-verification-20260908.md)
- [Build and release](docs/build-release.md)
- [Third-party licenses](docs/third-party-licenses.md)
- [Operations and security](docs/operations-security.md)
- [Roadmap](docs/roadmap.md)

## License

FluxDown's own code is released under the MIT License; see [LICENSE](LICENSE). Mobile torrent/magnet support uses `libtorrent_flutter`, which includes GPL-licensed native components. Store distribution needs a license-obligation review; see [Third-party licenses](docs/third-party-licenses.md).
