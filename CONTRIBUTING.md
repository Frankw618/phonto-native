# Contributing to Phonto Native

Phonto Native is an independently maintained macOS wallpaper manager. This repository distributes source only. Start with the [build guide](docs/BUILDING.md) and [user guide](docs/USAGE.md). Before changing the code, read [AGENTS.md](AGENTS.md) and the [maintenance guide](MAINTENANCE.md).

## Report a problem

Open an issue with the app version, source commit if known, Mac chip, macOS version, steps to reproduce, expected behavior and sanitized error details. For build failures, include the command and the selected Xcode, SDK, Swift, Rust and Cargo versions. Remove personal paths, signing details and location data. Keep original media, system wallpaper manifests, backups and full logs private. A minimal redistributable synthetic clip is useful for media issues.

## Workflow

1. Inspect the working-tree diff and current source first. Preserve other ongoing changes and identify the files you own for this task.
2. Scope changes to a concrete problem and preserve the accepted native interaction. Test catalog logic with isolated fixtures. Never point tests at personal videos or the real wallpaper library. Cover actual GUI state transitions and avoid tests that duplicate simple layout implementation.
3. Update Rust, Swift, shared protocol fixtures, and the [protocol documentation](docs/PROTOCOL-AND-PERSISTENCE.md) together when changing the protocol. Keep the build and development guides synchronized with entry points and scripts.
4. Follow the [validation guide](docs/DEVELOPMENT.md#4-test-and-acceptance-layers). Application features and formal releases require `./script/check.sh --full`. Documentation-only or cleanup-tool changes need focused validation. Explain what changed, why, what passed and which behaviors remain unverified. Complete documentation synchronization and artifact cleanup after a version update.
5. Submit verified changes on your own branch in a pull request targeting `main`. Leave built apps, disk images, release assets and tags out of source submissions. Automated agents need current authorization for commits, remotes and publication. Never merge or publish automatically. See the [publication policy](docs/RELEASING.md).

Explain the purpose and obtain authorization before adding dependencies, upgrading toolchains, or installing system tools. Scripts must not download tools, fall back to online dependency resolution, or kill import processes. Do not commit source videos, the system wallpaper library, personal path inventories, credentials, backups, or runtime logs.

Write repository-owned documentation, code comments, CLI help, and technical diagnostics in English. Maintain both top-level READMEs and both UI languages together. Preserve Unicode fixture data that tests non-English filenames or titles.

## Upstream and licensing

The project derives from [museslabs/phonto](https://github.com/museslabs/phonto) and preserves the original authors' copyrights and [GPL-3.0-or-later license](LICENSE). Public commits start with Phonto Native's initial version, without inherited development history or AI coauthor attribution. Retain [NOTICE](NOTICE), the [third-party notices](THIRD_PARTY_NOTICES.md) and [upstream provenance](docs/upstream/ORIGIN.md). The [README](docs/upstream/README.md), [contribution guide](docs/upstream/CONTRIBUTING.md) and demonstration image from upstream `18d583b` are preserved verbatim and describe that historical project.

Before adopting upstream changes, inspect the diff and assess useful modules and dependency impacts, then validate on a separate branch and selectively incorporate changes. Do not automatically pull, merge, rebase or reset local work. Upstream tags and release procedures do not authorize publishing Phonto Native.
