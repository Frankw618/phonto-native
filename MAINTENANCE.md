# Phonto Native Maintenance Guide

Start with the [README](README.md) for user workflows and [AGENTS.md](AGENTS.md) for the repository's mandatory operating boundaries. This guide routes maintenance work to its owning documentation rather than repeating those rules.

## Where to look

| Work | Owning reference |
| --- | --- |
| Find modules, state owners, and concurrency boundaries | [Architecture and Code Map](docs/ARCHITECTURE.md) |
| Change backend commands, identifiers, catalog writes, or recovery | [Protocol and Persistence](docs/PROTOCOL-AND-PERSISTENCE.md) and shared protocol fixtures |
| Change preview, trimming, or processing | [Native playback](docs/ARCHITECTURE.md#4-native-playback-and-trimming) and [media processing](docs/ARCHITECTURE.md#5-media-time-encoding-and-ffi) |
| Change automation, location, or helper lifecycle | [Automation architecture](docs/ARCHITECTURE.md#7-automatic-switching-candidate), [persistence](docs/PROTOCOL-AND-PERSISTENCE.md#automation-persistence), and [acceptance](docs/DEVELOPMENT.md#automation-deployment-and-acceptance) |
| Build, test, install, roll back, or archive source | [Development and Operations](docs/DEVELOPMENT.md) |
| Package an authorized public release | [Release Guide](docs/RELEASING.md) |
| Finish version changes or retire artifacts | [Version-update closeout](docs/DEVELOPMENT.md#9-version-update-closeout) |
| Understand a previous change or compatibility boundary | [Changelog](docs/CHANGELOG.md) |
| Review upstream provenance | [Original upstream materials](docs/upstream/ORIGIN.md) |

## Ownership and evidence

`Phonto.app` is the user entry point. SwiftUI owns the shell and forms, AppKit owns the wallpaper collection and dragging, and AVKit owns window previews; the bundled Rust backend owns catalog/selection transactions; Apple plays the wallpaper. The automation agent schedules selections independently when enabled. Detailed ownership and safety rules live in the references above.

`macos/PhontoApp/Info.plist` owns app version metadata. The public/local release distinction belongs in the README; candidate results, tool versions, installed identity and unperformed checks belong in `dist/validation-summary.json`. Use the signed bundle's manifest and the latest installation receipt for artifact verification and rollback, not an old changelog path or test count.

Source/fixture checks, registration, process readiness, committed selection and observed playback are different evidence. Follow the development guide's acceptance layers and record only what was tested. The wallpaper integration depends on observed macOS formats, so an OS update may require new validation.

Documentation maintenance can follow an installed build without rebuilding it. Preserve that build's immutable source archive and manifests; later checkout changes do not retroactively become its build source. Retain or retire older artifacts through the reviewed cleanup inventory, preserving required rollback material and unique history.
