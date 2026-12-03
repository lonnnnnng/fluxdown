# FluxDown

[中文](README.md) · [Download](https://github.com/lonnnnnng/fluxdown/releases/latest) · [Documentation](docs/README.md) · [Release notes](https://github.com/lonnnnnng/fluxdown/releases) · [Roadmap](docs/roadmap.md)

FluxDown is an open-source multi-protocol downloader with Windows, macOS, Linux, Android, and command-line clients. Its task and settings screens cover queues, pause/resume, Torrent file selection, and HLS video downloads.

The shared core is written in Rust, with Tauri + React on desktop and Flutter on mobile. iOS source and build workflows are included, but no end-user iOS installation package is currently available. The Kotlin Android client is maintained separately as [KDown](https://github.com/lonnnnnng/KDown).

## Download and Install

Choose an artifact from [GitHub Releases](https://github.com/lonnnnnng/fluxdown/releases/latest):

| Platform | File | Installation |
| --- | --- | --- |
| Android ARM64 | `FluxDown-<version>-android-release.apk` | Install the APK; `arm64-v8a` only |
| Windows x64 | `FluxDown-<version>-windows-x86_64-setup.exe` | Run the installer |
| macOS Apple Silicon | `FluxDown-<version>-macos-aarch64.dmg` | Drag FluxDown into Applications, then launch the installed app |
| Linux x64 | `.deb` / `.rpm` | Install with your distribution's package manager |
| CLI | `fluxdown-<version>-<platform>.zip` / `.tar.gz` | Extract and run `fluxdown` or `fluxdown.exe` |

A standard release has 10 uploaded files: 5 app installers, 3 CLI archives, and 2 license notices. GitHub adds 2 source archives. CLI archives are separate applications, not duplicates of desktop installers. AABs, debug builds, symbols, and iOS validation outputs stay in Actions Artifacts.

Production signing and store distribution are not yet complete across all platforms. Android signing depends on release configuration; see the corresponding [release notes](docs/releases/) for Android, Windows Authenticode, macOS notarization, and iOS signing status.

## Screenshots

These are actual mainline development-build screenshots captured on November 28, 2026. Visible versions may predate the release. Download examples come from real verification runs; screenshots do not establish full protocol coverage.

### Desktop

<img src="docs/artifacts/flclash-ui-20261128/macos-native-queue.png" alt="macOS task queue" width="1000">

| New Task | Settings |
| --- | --- |
| <img src="docs/artifacts/flclash-ui-20261128/macos-native-new.png" alt="macOS new download" width="480"> | <img src="docs/artifacts/flclash-ui-20261128/macos-native-settings.png" alt="macOS settings" width="480"> |

Windows, macOS, and Linux share the desktop UI; these captures show the native macOS app.

### Android

| Tasks | New Task | Light Settings | Dark Settings |
| --- | --- | --- | --- |
| <img src="docs/artifacts/flclash-ui-20261128/android-queue-light.png" alt="Android tasks" width="220"> | <img src="docs/artifacts/flclash-ui-20261128/android-new-light.png" alt="Android new download" width="220"> | <img src="img/current/android-settings-light.png" alt="Android light settings" width="220"> | <img src="img/current/android-settings-dark.png" alt="Android dark settings" width="220"> |

## Features

- **Queue management:** status filters, real progress, transferred size, speed, and timestamps. Completed tasks show completion time. Click to start/pause; use long press or the task menu for copy, properties, open, share, redownload, and delete.
- **Task creation:** automatic protocol detection and naming, editable names and output folders, optional SHA-256 verification, and mobile clipboard/QR input.
- **Torrent / Magnet:** retrieve metadata, select files, then create the task. Multi-file downloads are organized as folders with resource details.
- **HLS:** VOD, master variants, AES-128, fMP4, BYTERANGE, and cached-segment recovery. Keep TS or attempt MP4 remuxing when supported by the platform.
- **Download controls:** concurrency, threads, retries, and global speed limits; desktop also offers per-task limits and ETA.
- **Appearance and integration:** light, dark, and system themes; mobile floating navigation and a fixed settings heading; desktop tray, close-to-tray, single instance, notifications, window restoration, and optional clipboard monitoring.
- **Persistence and credentials:** saved queues/settings, legacy task recovery, system secure credential references, and configurable SFTP host verification.

Batch import accepts multiple links or TXT files with a deduplication preview and individual confirmation. Multi-selection supports pause, resume, retry and record removal; waiting tasks have priorities and queue ordering. A shared bandwidth budget caps the combined transfer rate while retaining per-task caps.

FluxDown supports task editing and one-time scheduling while the app is running. It also includes persistent desktop/Android import inboxes, transactional mixed-queue restore, and `fluxdown watch --interval-ms 1000` NDJSON events. Closing an imported draft keeps it for later; only successful creation or explicit discard acknowledges it. Legacy relative-path tasks require `fluxdown bind-paths <id> --base-dir <original-working-directory>` before running. See the [implementation and validation report](docs/improvements-20261202.md).

Ordinary HLS downloads require a finished playlist. Use `fluxdown download <m3u8-url> --hls-current-window` for an explicit snapshot of the visible segments, not continuous recording. See the [validation notes](docs/reliability-20261203.md).

External HLS audio supports language selection and MP4 merging with FFmpeg on desktop/CLI and Android media APIs. iOS external-audio merging is not implemented. Backups include queue/settings and original URLs/paths, but no downloaded files or credential vault. Diagnostics omit URLs, paths and raw errors. Storage cleanup previews owned files and rejects changes between preview and deletion. Android supports share input and notification controls; desktop supports torrent drops and system associations.

| Setting | Default | Range |
| --- | --- | --- |
| Concurrent downloads | 5 | 1-30; excess tasks wait |
| Download threads | 16 | 1-32; actual parallelism depends on protocol/server |
| Automatic retries | 3 | 0-10; 0 disables retries |
| Maximum download speed | Unlimited | `MB/s`, measured in bytes |
| Mobile theme | System | Dark / Light / System; persisted |

## Protocols

| Type | Support and limits |
| --- | --- |
| HTTP / HTTPS | File transfer, conditional resume, response-range validation, and multiple connections when supported |
| WebDAV / WebDAVS | HTTP(S) file downloads; no directory synchronization or uploads |
| FTP / FTPS | File downloads; some FTPS servers requiring TLS data-session reuse remain unsupported by the backend |
| SFTP | File transfer, passwords, and host fingerprints; mobile private keys use the platform-side adapter |
| SMB | File downloads; no recursive directory-download guarantee |
| Torrent / Magnet | Metadata, file selection, transfer, and recovery; availability depends on peers, trackers, and network |
| m3u8 / HLS | On-demand segments and remuxing; no DRM, live recording, or multiple `EXT-X-MAP` transitions |
| ed2k | Handoff to an installed external client; no built-in eD2k network engine |

HTTP resources without a strong ETag use a single connection and may restart from the beginning to avoid combining different file versions; Last-Modified alone is not trusted for resuming. Unlimited mode does not guarantee full bandwidth for every source. See the [protocol matrix](docs/protocols.md).

## Usage

1. Set the output folder, concurrency, and optional speed limit.
2. Create a task and paste its URL, or scan a QR code on mobile.
3. Review the file name and options. For Torrent/Magnet, wait for metadata and select files.
4. Follow progress in the queue, pause/resume as needed, then open or share the result.

Replace the placeholder URLs below with real resources:

```sh
fluxdown doctor
fluxdown detect "https://example.com/file.zip"
fluxdown download "https://example.com/file.zip" --output ./downloads
fluxdown add "https://example.com/file.zip" --output ./downloads
fluxdown run --concurrency 5
fluxdown list
```

`download` runs immediately; `add` saves to the queue; `run` executes queued tasks. For HLS, `--hls-variant-index 1` selects the second variant and `--hls-keep-ts` retains TS. Use `--sha256 <64-character-hex>` for final single-file verification. Run `fluxdown --help` for more options.

## Build from Source

Use Rust **1.99.0** (pinned by `rust-toolchain.toml`) and Node.js 22/npm. Mobile requires Flutter **3.41.9 / Dart 3.11.5**. Android needs JDK 17, the Android SDK, and NDK **28.2.13676358**; Apple targets need macOS, Xcode, and CocoaPods.

```sh
git clone https://github.com/lonnnnnng/fluxdown.git
cd fluxdown
cargo build --release -p fluxdown-cli
npm ci
npm run desktop:dev
# Build desktop installers:
npm run desktop:build
```

Build the matching Rust FFI libraries before building mobile. See [build and release](docs/build-release.md) for Android arm64 packaging, 16 KB validation, and iOS instructions. Torrent plugin sources and native dependencies are vendored; builds no longer depend on the unavailable upstream Git repository.

Ordinary commits and tag pushes do not trigger builds. Packaging and release workflows are started manually.

## Verification and Documentation

Targeted Android Redmi Note 8 Pro and macOS checks cover real downloads, pause/resume, queue migration, and P2P file selection. Current Windows/Linux/iPhone runtime checks remain incomplete. Android static 16 KB alignment checks pass; runtime testing on a 16 KB kernel is still pending. Build success does not imply full protocol/device acceptance.

- [Documentation](docs/README.md) · [Architecture](docs/architecture.md) · [Task schema and FFI](docs/task-schema.md)
- [Download verification](docs/download-verification.md) · [Android/macOS runtime report](docs/android-macos-runtime-review-20261128.md)
- [Cross-platform test cases](docs/protocol-e2e-test-cases.md) · [Reusable resources](docs/protocol-test-resources.md)
- [Roadmap](docs/roadmap.md) · [Release notes](docs/releases/) · [GitHub Releases](https://github.com/lonnnnnng/fluxdown/releases)

The README describes the current product and usage. Version-by-version changes belong in `docs/releases/` and GitHub Releases.

## License

FluxDown's own code is licensed under [MIT](LICENSE). Third-party components retain their licenses, including GPL components used by mobile Torrent support. Distribution must satisfy those obligations; see [third-party notices](docs/third-party-licenses.md).
