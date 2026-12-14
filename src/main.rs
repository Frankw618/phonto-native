//! Internal backend for Phonto Native. Launch Phonto.app for the GUI.
#[cfg(not(target_os = "macos"))]
compile_error!("Phonto's native wallpaper helper requires macOS");

#[cfg(target_os = "macos")]
mod macos_live_lockscreen;
#[cfg(target_os = "macos")]
use clap::{CommandFactory, Parser, Subcommand};
#[cfg(target_os = "macos")]
use std::path::PathBuf;

#[cfg(target_os = "macos")]
#[derive(Parser, Debug)]
#[command(
    version,
    about = "Internal backend for Phonto Native. Launch Phonto.app for the GUI.",
    long_about = None
)]
struct Args {
    /// Emit version 1 NDJSON instead of human-readable output.
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Option<Command>,
}

#[cfg(target_os = "macos")]
#[derive(Subcommand, Debug)]
enum Command {
    /// Transcode a video and register a Phonto entry in the macOS wallpaper catalog.
    /// Encoding compatibility does not verify lock-screen playback.
    #[cfg(target_os = "macos")]
    InstallLiveLockscreen {
        /// Path to the video file (MP4/MOV).
        video: PathBuf,

        /// Display name for the picker (defaults to the file stem).
        #[arg(long, allow_hyphen_values = true)]
        name: Option<String>,

        /// Remove the previously-installed entry for this video and quit.
        #[arg(long)]
        remove: bool,

        /// Preview the operation without writing, transcoding or restarting anything.
        #[arg(long, conflicts_with = "verify")]
        dry_run: bool,

        /// Read-only checks of the installed entry and media; not a lock-screen test.
        #[arg(long, conflicts_with_all = ["remove", "name", "dry_run"])]
        verify: bool,

        #[command(flatten)]
        edit: macos_live_lockscreen::edit::EditInput,

        /// Skip a valid existing variant or replace it (legacy default).
        #[arg(long, value_enum, default_value_t = macos_live_lockscreen::api::IfExists::Replace)]
        if_exists: macos_live_lockscreen::api::IfExists,

        /// Require the UUID returned by the confirmation probe before skip or write.
        #[arg(long, conflicts_with_all = ["remove", "verify"])]
        expected_variant: Option<String>,
        /// Require the exact source identity inspected by the GUI.
        #[arg(long, conflicts_with_all = ["remove", "verify"])]
        source_token: Option<String>,
    },

    /// List every installed Phonto wallpaper, including legacy helper imports.
    #[cfg(target_os = "macos")]
    ListLockscreenWallpapers,

    /// Upgrade a supported older catalog after a reviewed preview, preserving
    /// all wallpaper entries and selection. Does not verify visible playback.
    UpgradeLockscreenCatalog {
        #[arg(long, conflicts_with = "plan_token")]
        dry_run: bool,
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Protect encoded copies in Phonto's durable library and restore only
    /// missing deployed resources. This is an explicit maintenance operation.
    MaintainLockscreenResources {
        /// Owned wallpaper IDs; omit to inspect the complete library.
        ids: Vec<String>,
        #[arg(long)]
        dry_run: bool,
        /// Token returned by the immediately preceding read-only preview.
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Activate one imported Phonto wallpaper for Desktop and Screen Saver
    /// across every supported display and Space. Does not verify visual playback.
    ActivateLockscreenWallpaper {
        id: String,
        /// Inspect the complete selection change without writing or refreshing.
        #[arg(long)]
        dry_run: bool,
    },

    /// Read video metadata and normalize a clip/speed without writing files.
    #[cfg(target_os = "macos")]
    ProbeLockscreenVideo {
        video: PathBuf,
        #[command(flatten)]
        edit: macos_live_lockscreen::edit::EditInput,
    },

    /// Remove an owned Phonto wallpaper by ID without requiring the source file.
    #[cfg(target_os = "macos")]
    RemoveLockscreenWallpaper {
        id: String,
        /// Keep one guarded undo record until another library write or explicit cleanup.
        #[arg(long, conflicts_with = "dry_run")]
        keep_undo: bool,
        #[arg(long)]
        dry_run: bool,
    },

    /// Rename an installed wallpaper without the original source or re-encoding.
    #[cfg(target_os = "macos")]
    RenameLockscreenWallpaper {
        id: String,
        #[arg(long, allow_hyphen_values = true)]
        name: String,
        #[arg(long)]
        dry_run: bool,
    },

    /// Save the complete order of owned wallpapers without changing media.
    #[cfg(target_os = "macos")]
    ReorderLockscreenWallpapers {
        #[arg(required = true, num_args = 1..)]
        ids: Vec<String>,
        #[arg(long)]
        dry_run: bool,
    },

    /// Restore only the latest backup, refusing changes made since that transaction.
    #[cfg(target_os = "macos")]
    RestoreLockscreenBackup {
        /// Backup directory ID printed by a previous operation (txn-...).
        id: String,
        /// Check whether restoration is safe, without making any changes.
        #[arg(long)]
        dry_run: bool,
    },

    /// Confirm that an owned wallpaper's current managed files are Phonto's,
    /// re-recording their identity after a restore, migration or file change.
    #[cfg(target_os = "macos")]
    AdoptLockscreenOwnership {
        id: String,
        #[arg(long)]
        dry_run: bool,
        /// Token returned by the immediately preceding read-only preview.
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Inspect or clean completed Phonto transaction and legacy setup backups.
    CleanupLockscreenBackups {
        #[arg(long)]
        dry_run: bool,
        /// Token returned by the immediately preceding read-only preview.
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Remove all owned wallpapers for the app's complete uninstall workflow.
    UninstallLockscreenWallpapers {
        #[arg(long)]
        dry_run: bool,
        /// Restore an interrupted uninstall before its commit; never after cleanup.
        #[arg(long)]
        recover: bool,
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Finalize a completed uninstall after the manager has exited.
    FinalizeUninstallState {
        #[arg(long)]
        dry_run: bool,
        #[arg(long, required_unless_present = "dry_run")]
        plan_token: Option<String>,
    },

    /// Read-only report on frame timing, repeated frames and HEVC temporal
    /// layers of any readable video (source or installed wallpaper).
    #[cfg(target_os = "macos")]
    DiagnoseLockscreenVideo { video: PathBuf },

    /// Find candidate loop ranges without modifying videos or the wallpaper library.
    #[cfg(target_os = "macos")]
    AnalyzeLockscreenLoop {
        video: PathBuf,
        #[command(flatten)]
        edit: macos_live_lockscreen::edit::EditInput,
        #[arg(long, default_value_t = 2.0)]
        min_seconds: f64,
        #[arg(long, default_value_t = 180.0)]
        max_seconds: f64,
    },

    /// Trial import into scratch space: encodes, verifies and removes the
    /// result without touching the wallpaper library.
    #[cfg(target_os = "macos")]
    CheckLockscreenVideo {
        video: PathBuf,
        /// Hand off a private, verified comparison clip (up to five output seconds).
        #[arg(long, requires = "source_token")]
        preview_id: Option<uuid::Uuid>,
        /// Require the exact original previously reviewed by the editor.
        #[arg(long, requires = "preview_id")]
        source_token: Option<String>,
        #[command(flatten)]
        edit: macos_live_lockscreen::edit::EditInput,
    },
}

#[cfg(target_os = "macos")]
fn main() -> anyhow::Result<()> {
    env_logger::init();
    let args = match Args::try_parse() {
        Ok(args) => args,
        Err(error) => {
            if std::env::args_os().any(|a| a == "--json")
                && !matches!(
                    error.kind(),
                    clap::error::ErrorKind::DisplayHelp | clap::error::ErrorKind::DisplayVersion
                )
            {
                let failure = macos_live_lockscreen::protocol::failure(
                    crate::macos_live_lockscreen::protocol::ErrorCode::InvalidInput,
                    error.to_string(),
                );
                macos_live_lockscreen::protocol::Reporter::new(true).error(&failure, None);
                std::process::exit(2);
            }
            error.exit()
        }
    };
    let analyzing = matches!(
        &args.command,
        Some(Command::AnalyzeLockscreenLoop { .. } | Command::DiagnoseLockscreenVideo { .. })
    );
    let source_only =
        analyzing || matches!(&args.command, Some(Command::CheckLockscreenVideo { .. }));
    if source_only
        || matches!(
            &args.command,
            Some(Command::InstallLiveLockscreen {
                remove: false,
                verify: false,
                dry_run: false,
                expected_variant: Some(_),
                source_token: Some(_),
                ..
            })
        )
    {
        macos_live_lockscreen::analysis_control::listen(analyzing)?;
    }
    let json = args.json;
    let result = run(args);
    if json && let Err(ref error) = result {
        if source_only {
            // Analysis errors must not consult real catalog recovery state.
            macos_live_lockscreen::protocol::Reporter::new(true).error(error, None);
        } else {
            macos_live_lockscreen::api::emit_error(true, error);
        }
    }
    result
}

#[cfg(target_os = "macos")]
fn run(args: Args) -> anyhow::Result<()> {
    use macos_live_lockscreen::api;
    let Some(command) = args.command else {
        if args.json {
            return Err(macos_live_lockscreen::protocol::failure(
                crate::macos_live_lockscreen::protocol::ErrorCode::InvalidInput,
                "--json requires a native wallpaper subcommand",
            ));
        }
        Args::command().print_help()?;
        println!();
        return Ok(());
    };
    match command {
        Command::InstallLiveLockscreen {
            video,
            name,
            remove,
            dry_run,
            verify,
            edit,
            if_exists,
            expected_variant,
            source_token,
        } => api::import(api::ImportOptions {
            video,
            name,
            remove,
            dry_run,
            verify,
            edit,
            if_exists,
            expected_variant,
            source_token,
            json: args.json,
        }),
        Command::ListLockscreenWallpapers => api::list(args.json),
        Command::UpgradeLockscreenCatalog {
            dry_run,
            plan_token,
        } => api::upgrade_catalog(dry_run, plan_token.as_deref(), args.json),
        Command::MaintainLockscreenResources {
            ids,
            dry_run,
            plan_token,
        } => api::maintain_resources(ids, dry_run, plan_token.as_deref(), args.json),
        Command::ActivateLockscreenWallpaper { id, dry_run } => {
            api::activate(id, dry_run, args.json)
        }
        Command::ProbeLockscreenVideo { video, edit } => api::probe(video, edit, args.json),
        Command::RemoveLockscreenWallpaper {
            id,
            dry_run,
            keep_undo,
        } => api::remove(id, dry_run, keep_undo, args.json),
        Command::RenameLockscreenWallpaper { id, name, dry_run } => {
            api::rename(id, name, dry_run, args.json)
        }
        Command::ReorderLockscreenWallpapers { ids, dry_run } => {
            api::reorder(ids, dry_run, args.json)
        }
        Command::RestoreLockscreenBackup { id, dry_run } => api::restore(id, dry_run, args.json),
        Command::AdoptLockscreenOwnership {
            id,
            dry_run,
            plan_token,
        } => api::adopt_ownership(id, dry_run, plan_token.as_deref(), args.json),
        Command::CleanupLockscreenBackups {
            dry_run,
            plan_token,
        } => api::cleanup_backups(dry_run, plan_token.as_deref(), args.json),
        Command::UninstallLockscreenWallpapers {
            dry_run,
            recover,
            plan_token,
        } => api::uninstall_wallpapers(dry_run, recover, plan_token.as_deref(), args.json),
        Command::FinalizeUninstallState {
            dry_run,
            plan_token,
        } => api::finalize_uninstall(dry_run, plan_token.as_deref(), args.json),
        Command::DiagnoseLockscreenVideo { video } => api::diagnose(video, args.json),
        Command::CheckLockscreenVideo {
            video,
            edit,
            preview_id,
            source_token,
        } => api::check(video, edit, preview_id.zip(source_token), args.json),
        Command::AnalyzeLockscreenLoop {
            video,
            edit,
            min_seconds,
            max_seconds,
        } => api::analyze_loop(video, edit, min_seconds, max_seconds, args.json),
    }
}

#[cfg(test)]
mod maintenance_cli_tests {
    use super::*;

    #[test]
    fn maintenance_execution_requires_preview_confirmation_token() {
        for command in [
            "cleanup-lockscreen-backups",
            "uninstall-lockscreen-wallpapers",
            "finalize-uninstall-state",
        ] {
            assert!(Args::try_parse_from(["phonto", command, "--json"]).is_err());
            assert!(Args::try_parse_from(["phonto", command, "--dry-run", "--json"]).is_ok());
            assert!(
                Args::try_parse_from([
                    "phonto",
                    command,
                    "--plan-token",
                    "fixture-token",
                    "--json"
                ])
                .is_ok()
            );
        }
        assert!(
            Args::try_parse_from([
                "phonto",
                "uninstall-lockscreen-wallpapers",
                "--recover",
                "--json"
            ])
            .is_err()
        );
        assert!(
            Args::try_parse_from([
                "phonto",
                "uninstall-lockscreen-wallpapers",
                "--recover",
                "--dry-run",
                "--json"
            ])
            .is_ok()
        );
        let adopt = "adopt-lockscreen-ownership";
        let id = "EA714DFC-D75A-588E-AAC4-F79086C50A4E";
        assert!(Args::try_parse_from(["phonto", adopt, id, "--json"]).is_err());
        assert!(Args::try_parse_from(["phonto", adopt, id, "--dry-run", "--json"]).is_ok());
        assert!(
            Args::try_parse_from([
                "phonto",
                adopt,
                id,
                "--plan-token",
                "fixture-token",
                "--json"
            ])
            .is_ok()
        );
    }
}
