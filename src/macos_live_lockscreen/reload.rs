/// A reload request is separate from the durable selection commit. Failures
/// must never turn a committed activation into a failed transaction.
pub(super) fn catalog() -> Option<String> {
    request(
        "Wallpaper catalog change was committed",
        &["WallpaperAerialsExtension", "WallpaperAgent"],
    )
}

pub(super) fn playback(outcome: &str) -> Option<String> {
    request(
        outcome,
        &[
            "WallpaperAerialsExtension",
            "WallpaperVideoExtension",
            "WallpaperAgent",
        ],
    )
}

fn request(outcome: &str, processes: &[&str]) -> Option<String> {
    let mut failures = Vec::new();
    for process in processes {
        match std::process::Command::new("/usr/bin/killall")
            .arg(process)
            .output()
        {
            Ok(output) if output.status.success() => {}
            Ok(output)
                if output.status.code() == Some(1)
                    && String::from_utf8_lossy(&output.stderr)
                        .contains("No matching processes") => {}
            Ok(output) => failures.push(format!(
                "{process}: reload request exited {}",
                output.status
            )),
            Err(error) => failures.push(format!("{process}: {error}")),
        }
    }
    (!failures.is_empty()).then(|| {
        format!(
            "{outcome}, but system reload needs attention: {}",
            failures.join("; ")
        )
    })
}
