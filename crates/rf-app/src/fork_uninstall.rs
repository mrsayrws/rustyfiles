//! Removing the fork from inside the app (Settings -> About). The work is done by `uninstall-fork.ps1`, which either
//! restores the exact pre-fork rustyfiles (binaries, launcher, administrator helper, settings and the uninstall entry)
//! from the backup the fork setup took, or removes the app when there is no pre-fork backup. The script waits for this
//! process to end before it touches any file, so the button starts it and quits the app right after.

use std::path::PathBuf;

/// `uninstall-fork.ps1`: in the install root next to `current\`, or inside `current\` itself (where the Setup package
/// puts it). `None` in a development build or a portable copy: there is nothing to uninstall there.
pub fn script_path() -> Option<PathBuf> {
    if rf_win::portable::data_dir().is_some() {
        return None;
    }
    let exe = std::env::current_exe().ok()?;
    let current = exe.parent()?;
    let root = current.parent()?;
    [root.join("uninstall-fork.ps1"), current.join("uninstall-fork.ps1")].into_iter().find(|p| p.is_file())
}

/// Whether the About page offers the uninstall card: an installed fork copy with its uninstaller script.
pub fn available() -> bool {
    script_path().is_some()
}

/// Starts `uninstall-fork.ps1` in the background (hidden console). The script waits for rustyfiles to exit before it
/// restores anything, so the caller quits the app right after.
pub fn launch() -> Result<(), String> {
    let script = script_path().ok_or_else(|| "uninstall-fork.ps1 was not found next to the rustyfiles install".to_string())?;
    let mut cmd = std::process::Command::new("powershell.exe");
    cmd.arg("-NoProfile")
        .arg("-ExecutionPolicy")
        .arg("Bypass")
        .arg("-WindowStyle")
        .arg("Hidden")
        .arg("-File")
        .arg(&script)
        .current_dir(std::env::temp_dir());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt as _;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.spawn().map(|_| ()).map_err(|e| format!("{}: {e}", script.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_without_a_script_is_an_error_not_a_panic() {
        // A development/test binary has no uninstall-fork.ps1 in target\release or target, so the card stays hidden.
        if script_path().is_none() {
            let err = launch().unwrap_err();
            assert!(err.contains("uninstall-fork.ps1"), "{err}");
        }
    }
}
