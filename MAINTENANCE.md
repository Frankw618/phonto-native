# Phonto Native Maintenance Guide

The maintained local product covers native macOS wallpaper import and GUI management. SwiftUI / AVKit own management and window previews; the bundled Rust core owns all catalog writes, and Apple plays the final wallpaper. Upstream Linux and continuous desktop playback features are outside this product.

Users launch `Phonto.app`. Its bundled `Contents/Helpers/phonto` is the internal backend for Phonto Native; command tables and diagnostic examples are developer interfaces. Keep helper names, compatibility operations, parsing defaults, and version 1 JSON stable when revising help or packaging.

## Reading order

1. Read the [README](README.md) for the user workflow and [AGENTS.md](AGENTS.md) for operational boundaries.
2. Read [Architecture and Code Map](docs/ARCHITECTURE.md) to locate state, concurrency, and media-time ownership.
3. For parameter or catalog changes, read [Protocol and Persistence](docs/PROTOCOL-AND-PERSISTENCE.md), then the relevant source and shared protocol fixtures.
4. Follow [Development and Operations](docs/DEVELOPMENT.md) for offline checks, candidate builds, installation, and rollback. Historical results belong in the [Changelog](docs/CHANGELOG.md); they are not current acceptance evidence.
5. Use current source, protocol documentation, and the [Changelog](docs/CHANGELOG.md) when taking over ongoing work. Each version records what was verified and what still requires observation. Build-environment pitfalls and authorization conventions are in development guide sections 1 and 8.
6. Complete [version-update closeout](docs/DEVELOPMENT.md#9-version-update-closeout) after each version update, recording size changes and retained rollback material before delivery.

## Behavior that must remain intact

- Touch only Phonto-owned entries. Preserve Apple, Backdrop, Wallper, other content, unknown fields, and wallpaper selection. Recovery must reject later unrelated changes.
- Read originals only. Routine management after import uses independent copies. Renaming changes only the two name fields and preserves identifiers and media; saving an unchanged name writes nothing.
- Keep titles separate from processing parameters. Card annotations depend only on optional managed-catalog records; do not modify historical titles automatically.
- Full-length 1× clips retain their historical UUID. Other edited identifiers derive from normalized selection and speed. GUI duplicate imports use `skip`, with existing resources checked again at final import.
- Commands use argument arrays and version 1 NDJSON. GUI cancellation, window closure, and stdout disconnection must not interrupt a started transaction; preserve the terminal result after the subprocess exits naturally.
- AVKit owns native trimming boundaries. Cancellation restores the previous range, speed, and playback intent. Ordinary preview respects pause; old seek callbacks cannot restart playback.
- Internal player-bridge flags do not participate in Observation; repeated updates are idempotent. Player-free layout tests cannot replace actual host refresh-stability coverage.
- Refresh the library after each import before starting the next. A refresh failure preserves successful tasks and pauses later work; recovery must not reimport completed items.
- Clean a transaction only after its terminal journal is durable. Cleanup failure is separate from operation failure; never roll back an already committed operation because cleanup failed. Startup, list, dry-run, skip, and unchanged operations remain zero-write.
- Full uninstall belongs to the Rust ownership/transaction boundary. The temporary uninstall helper waits for the manager and all started subprocesses, removes only the inspected installation and owned app data, and finalizes state last. Preserve originals, other providers, and shared system databases.
- Persist managed-resource ownership before discarding its last transaction proof. Retry records retain original file identities (inode, length, and timestamps, never the boot-dependent device number) across process restarts and reboots; a fresh preview never authorizes a later replacement. An uninstall continuation cannot remove app data without a durable commit handoff.
- Terminal resource journals capture the identities written by that transaction or restore. A leftover `latest` pointer cannot authorize later receipt drift. Orphan cleanup persists snapshot-derived receipts before deletion and verifies each resource at its removal step.
- Report ownership drift instead of guessing around it: `list` marks the entry, deletion and replacement refuse with a localized detail, uninstall previews carry a blocker naming the asset, and only the token-bound adopt command re-records identities for an entry the catalog still exclusively attributes to Phonto. Use the GUI's Confirm Ownership preview and confirmation first; it does not clear an in-use selection or repair uncertain evidence. Remove orphaned media only with a matching receipt or byte-equal terminal snapshot, never from unfinished journals or UUID-shaped names, and dispose of journal-less staging remnants only in their exact killed-import layout. See [troubleshooting](docs/DEVELOPMENT.md#6-wallpaper-inspection-recovery-and-troubleshooting); never edit the catalog manually.
- Choose UI language from the first preferred language at launch: Simplified Chinese for Simplified Chinese, U.S. English otherwise. Keep framework controls and app text aligned without a persistent preference or an application settings screen.

## Boundaries and current state

`macos/PhontoApp/Info.plist` is the single source for the app version and minimum OS version. The historical Cargo version is not the GUI version. Source documentation describes the maintained implementation; inspect the actual app bundle for an installed version.

System wallpaper integration depends on observed macOS directories and manifest formats, not a stable public import API. Passing encoding compatibility checks does not verify lock-screen playback. Frank must observe actual locking, repeated locking, sleep/wake, and restart behavior. Encoding preserves resolution, display orientation, and frame timing but is lossy; HDR fidelity and arbitrary input compatibility are not guaranteed.

Local installation uses a directly launchable local build without adding quarantine attributes or repeating download-first-launch tests. Temporary-directory installer tests and Gatekeeper download checks are separate activities.

The public repository starts from the stable 0.10.2 baseline. Consumer releases use a UDZO DMG with only `Phonto.app` and an `/Applications` shortcut for drag installation. Corresponding source, both detached manifests, and checksums remain separate release assets; existing app-internal resources and legal material stay intact. Follow the [Release Guide](docs/RELEASING.md) for strict external-manifest validation and operation-scoped disk ejection. A failed DMG check aborts packaging without a ZIP fallback. Stable releases use the normal GitHub Release channel. Ad-hoc signing and lack of notarization remain explicit installation limitations; earlier tags and releases are not part of the rebuilt public repository.

Durable maintenance information belongs in version-controlled source and documentation. `dist` retains a limited set of build and recovery artifacts. For recovery, inspect an existing release manifest or the latest installation receipt rather than relying on old temporary directories. Historical source snapshots may contain unique intermediate work: review them and explicitly retain or discard them instead of assuming all can be rebuilt. See the development guide for corresponding-source archives and retention policy.
