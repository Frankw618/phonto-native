# Contributing to Phonto Native

Phonto Native is an independently maintained native macOS wallpaper manager. Report problems through Issues and submit focused improvements through Pull Requests. Before making changes, read [AGENTS.md](AGENTS.md) and the [Maintenance Guide](MAINTENANCE.md), then follow the [Development and Operations Guide](docs/DEVELOPMENT.md) for validation.

## Workflow

1. Inspect the working-tree diff and current source first. Preserve other ongoing changes and identify the files you own for this task.
2. Scope changes to a concrete problem and preserve the accepted native interaction. Test catalog logic with isolated fixtures. Cover actual GUI state boundaries; do not write tests that duplicate simple layout implementation.
3. Update Rust, Swift, shared protocol fixtures, and the [protocol documentation](docs/PROTOCOL-AND-PERSISTENCE.md) together when changing the protocol. Keep the development guide synchronized with entry-point and script changes.
4. Run checks appropriate to the change. Application features and formal releases require full checks; documentation-only or cleanup-tool changes need focused validation. Explain what changed, why, and what was verified, explicitly identifying behavior not observed firsthand. Complete documentation synchronization and artifact cleanup after a version update.
5. Commit verified changes on your own branch and submit a Pull Request to main. The maintainer manages release tags and public Releases. Automated agents must follow current-task authorization and must not merge or publish automatically.

Explain the purpose and obtain authorization before adding dependencies, upgrading toolchains, or installing system tools. Scripts must not download tools, fall back to online dependency resolution, or kill import processes. Do not commit source videos, the system wallpaper library, personal path inventories, credentials, backups, or runtime logs.

Write repository-owned documentation, code comments, CLI help, and technical diagnostics in English. Maintain both top-level READMEs and both UI languages together. Preserve Unicode fixture data that tests non-English filenames or titles.

## Upstream and licensing

The project derives from [museslabs/phonto](https://github.com/museslabs/phonto) and preserves the original authors' copyrights and [GPL-3.0-or-later license](LICENSE). Public commits start with Phonto Native's initial version, without inherited development history or AI coauthor attribution. The [README](docs/upstream/README.md) and [contribution guide](docs/upstream/CONTRIBUTING.md) from upstream `18d583b` are preserved verbatim and describe that historical upstream project.

Before adopting upstream changes, inspect the diff and assess useful modules and dependency impacts, then validate on a separate branch and selectively incorporate changes. Do not automatically pull and merge, rebase, or reset local work. Upstream tags and release procedures do not authorize publishing this independent GUI.

When reporting an issue, include the app version, Mac chip, macOS version, reproduction steps, and sanitized error details. Do not upload original media, system wallpaper manifests, backups, or complete logs containing personal paths. Prefer a minimal redistributable synthetic clip.
