# Phonto Native

**English** · [简体中文](README.zh-CN.md)

Turn a clip from your own video into a macOS lock-screen wallpaper. Trim it, find a loop and compare encoded samples before adding it to **System Settings → Wallpaper → Phonto**. Apple's aerial player handles playback once you choose the wallpaper in System Settings. You can quit Phonto after importing.

**[0.23.3 (build 73)](docs/CHANGELOG.md) is available as source only.** [Build and install](docs/BUILDING.md) · [User guide](docs/USAGE.md) · [Engineering highlights](docs/ARCHITECTURE.md#engineering-highlights)

![Phonto library showing six landscape clips and the processing settings for each](docs/images/library.png)

*App views with synthetic media and sample data.* [About the screenshots](docs/USAGE.md#about-the-screenshots)

## Make a wallpaper

1. Open `Phonto.app` and drag in a local video. Set the range with **Trim Video** or **Exact Times**, then choose a speed from 0.25× to 2×. **Find Loops** suggests cuts you can preview before accepting.
2. Use **Compare Output** to inspect a short render beside the original or a previous render. Choose 60, 120 or 240 fps interpolation and optional 4K upscaling on supported inputs. The highest of four HEVC quality settings requires 4K at 240 fps.
3. Choose **Add to Import Queue**. Once the import finishes, select the wallpaper in System Settings. Your original stays untouched. The imported copy works even if you move the source.

[Automatic Switching](docs/USAGE.md#set-up-automatic-switching) can follow Light and Dark Mode, a daily schedule or the Sun's altitude. Enable it in the installed app to run the helper after the manager quits. Each rule selects one imported wallpaper.

| [Video editor](docs/USAGE.md#import-a-video) | [Output comparison](docs/USAGE.md#compare-output) | [Automatic switching](docs/USAGE.md#set-up-automatic-switching) |
| --- | --- | --- |
| ![Trim and interpolation settings](docs/images/editor.png) | ![Split preview of the source and encoded sample](docs/images/compare.png) | ![Daylight and clock rules for one preset](docs/images/switching.png) |

## Build from source

You need an Apple Silicon Mac, the full Xcode installation and Rust with Cargo. Follow the [setup instructions](docs/BUILDING.md#before-you-start), then run this command from the repository root.

```sh
./script/build_and_run.sh --release --build-only
```

This builds and verifies `dist/Phonto.app` without launching or installing it. Keep `dist/Phonto.app.manifest.json` alongside it for [installation](docs/BUILDING.md). A fresh checkout uses ad hoc signing by default. The dependencies are included for offline builds. Some video enhancements require a separate Apple model at runtime.

The deployment target is macOS 26. Runtime compatibility with macOS 26 and Intel Macs is unverified. The system wallpaper catalog can change after macOS updates. Review [compatibility and recovery](docs/USAGE.md#check-catalog-compatibility) if Phonto reports an unfamiliar format.

## Changes from upstream

[Frankw618](https://github.com/Frankw618) maintains Phonto Native independently. The [original Phonto implementation](docs/upstream/README.md#live-lockscreen-wallpapers-macos) established the macOS aerial catalog integration, HEVC conversion and thumbnail generation.

| Area | [museslabs/phonto at `18d583b`](https://github.com/museslabs/phonto/tree/18d583b4d634e470f62948d156ade624ee39f743) | Phonto Native |
| --- | --- | --- |
| Scope | Rust CLI for macOS and Wayland, including continuous desktop playback | Native macOS app for importing and managing local videos |
| Video | Convert a file for the lock screen | Edit clips in AVKit, compare encodes and save processing presets |
| Library | Register, name and remove an entry | Organize versions, reorder items, undo deletion and restore missing files from protected copies |
| Selection | Choose an imported item in System Settings | Keep manual selection or opt into appearance, time and daylight rules |

## How it works

```mermaid
flowchart TD
    A["SwiftUI editor and AVKit preview"] -->|Confirmed import| B["Rust and VideoToolbox"]
    B --> C["Validate video and thumbnail"]
    C --> D["Commit files and catalog entry"]
    D --> E["Phonto in System Settings"]
    E -->|User selection| F["Apple aerial player"]
    G["Optional scheduling helper"] -->|Rust selects a managed wallpaper| F
```

The app sends requests to its bundled Rust backend through a [versioned JSON protocol](docs/PROTOCOL-AND-PERSISTENCE.md). A [bounded queue](src/macos_live_lockscreen/writer.rs) slows the encoder when disk writes fall behind. If an import is interrupted, [recovery](src/macos_live_lockscreen/transaction/recovery.rs) checks for later changes before restoring files.

## Tests and documentation

`./script/check.sh --tests-only` runs source checks with synthetic media and isolated catalogs. [Test coverage](docs/DEVELOPMENT.md#4-test-and-acceptance-layers) includes mounted AVKit views and conflicting writes. Lock-screen motion, the still frame after unlocking, repeated locking, sleep/wake and restart require direct observation.

[Architecture](docs/ARCHITECTURE.md) · [Development](docs/DEVELOPMENT.md) · [Changelog](docs/CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Issues](https://github.com/Frankw618/phonto-native/issues)

## License and credits

[GPL-3.0-or-later](LICENSE). See [NOTICE](NOTICE) for the original authors and modifications, [upstream materials](docs/upstream/ORIGIN.md) for the project history and [third-party notices](THIRD_PARTY_NOTICES.md) for dependency licenses. The app also includes **Open Source Licenses and Acknowledgments**. Independent maintenance does not imply endorsement by Apple or the upstream project.
