# Phonto Native Maintenance Guide

Start with the [README](README.md) for the project overview and [AGENTS.md](AGENTS.md) for the repository's operating rules. The public repository currently distributes source only. A local build, a source update and a binary release are separate operations.

## Where to look

| Work | Owning reference |
| --- | --- |
| Build from a fresh checkout or install a verified app | [Build guide](docs/BUILDING.md) |
| Import, edit and manage wallpapers | [User guide](docs/USAGE.md) |
| Find modules, state owners, and concurrency boundaries | [Architecture and Code Map](docs/ARCHITECTURE.md) |
| Change backend commands, identifiers, catalog writes, or recovery | [Protocol and Persistence](docs/PROTOCOL-AND-PERSISTENCE.md) and shared protocol fixtures |
| Change preview, trimming, or processing | [Native playback](docs/ARCHITECTURE.md#4-native-playback-and-trimming) and [media processing](docs/ARCHITECTURE.md#5-media-time-encoding-and-ffi) |
| Change automation, location, or helper lifecycle | [Automation architecture](docs/ARCHITECTURE.md#7-automatic-switching-candidate), [persistence](docs/PROTOCOL-AND-PERSISTENCE.md#automation-persistence), and [acceptance](docs/DEVELOPMENT.md#automation-deployment-and-acceptance) |
| Test a change, check signing, roll back or archive source | [Development and Operations](docs/DEVELOPMENT.md) |
| Review a source update or prepare a separately authorized future binary release | [Publication policy](docs/RELEASING.md) |
| Finish version changes or retire artifacts | [Version-update closeout](docs/DEVELOPMENT.md#9-version-update-closeout) |
| Understand a previous change or compatibility boundary | [Changelog](docs/CHANGELOG.md) |
| Review upstream provenance | [Original upstream materials](docs/upstream/ORIGIN.md) |

## Ownership and evidence

`Phonto.app` is the user entry point. SwiftUI manages the shell and forms, AppKit handles the wallpaper collection and dragging, and AVKit handles window previews. The bundled Rust backend controls catalog and selection transactions. Apple plays the wallpaper. The automation agent schedules selections independently when enabled.

`macos/PhontoApp/Info.plist` owns app version metadata. Document the current distribution policy in both READMEs. Keep candidate results, tool versions, installed identity and unperformed checks in the local `dist/validation-summary.json`. Use the signed bundle's manifest and the latest installation receipt for artifact verification and rollback.

Source/fixture checks, registration, process readiness, committed selection and observed playback are different evidence. Follow the development guide's acceptance layers and record only what was tested. The wallpaper integration depends on observed macOS formats, so an OS update may require new validation.

Documentation maintenance can follow an installed build without rebuilding it. Preserve that build's immutable source archive and manifests. Later checkout changes do not retroactively become its build source. Retain or retire older artifacts through the reviewed cleanup inventory, preserving required rollback material and unique history.
