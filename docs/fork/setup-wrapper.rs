//! rustyfiles-fork-Setup.exe: a small self-extracting wrapper around Velopack's rustyfiles-win-Setup.exe.
//!
//! A stock Velopack Setup wipes a non-empty install folder (it renames it away and deletes it on success), which would
//! destroy the fork's pre-fork backup and the app's data that lives in the install folder. The wrapper carries three
//! files appended after its own binary: the inner Setup.exe, fork-setup.ps1 and uninstall-fork.ps1. At run time it
//! unpacks them to a temporary folder, runs fork-setup.ps1 (which moves the old install folder aside, keeps the
//! pre-fork baseline outside the install folder, runs the inner Setup and moves the app's data back) and deletes the
//! temporary folder again.
//!
//! Built with rustc only (no Cargo): docs/fork/build-fork-setup.ps1 does the compile, the concatenation and the footer.

#![windows_subsystem = "windows"]

use std::convert::TryInto;
use std::env;
use std::ffi::c_void;
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::windows::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitCode};
use std::thread;
use std::time::Duration;

/// Footer layout: setup_len u64 LE, script_len u64 LE, uninstaller_len u64 LE, magic 8 bytes.
const MAGIC: &[u8; 8] = b"RFSETUP1";
const FOOTER_LEN: u64 = 32;
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

fn main() -> ExitCode {
    match run() {
        Ok(code) => ExitCode::from(code as u8),
        Err(message) => {
            show_error(&message);
            ExitCode::from(1)
        }
    }
}

fn run() -> Result<i32, String> {
    let me = env::current_exe().map_err(|e| format!("Could not find this program: {e}"))?;
    let mut file = File::open(&me).map_err(|e| format!("Could not open this program: {e}"))?;
    let total = file.metadata().map_err(|e| e.to_string())?.len();
    if total < FOOTER_LEN {
        return Err(not_complete());
    }
    file.seek(SeekFrom::End(-(FOOTER_LEN as i64))).map_err(|e| e.to_string())?;
    let mut footer = [0u8; 32];
    file.read_exact(&mut footer).map_err(|e| e.to_string())?;
    if &footer[24..32] != MAGIC {
        return Err(not_complete());
    }
    let setup_len = u64::from_le_bytes(footer[0..8].try_into().unwrap());
    let script_len = u64::from_le_bytes(footer[8..16].try_into().unwrap());
    let uninstaller_len = u64::from_le_bytes(footer[16..24].try_into().unwrap());
    let payload_len = setup_len
        .checked_add(script_len)
        .and_then(|v| v.checked_add(uninstaller_len))
        .ok_or_else(not_complete)?;
    if payload_len + FOOTER_LEN > total {
        return Err(not_complete());
    }
    let setup_off = total - FOOTER_LEN - payload_len;
    let script_off = setup_off + setup_len;
    let uninstaller_off = script_off + script_len;

    let dir = env::temp_dir().join(format!("rustyfiles-fork-setup-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).map_err(|e| format!("Could not create {}: {e}", dir.display()))?;
    let setup_path = dir.join("rustyfiles-win-Setup.exe");
    let script_path = dir.join("fork-setup.ps1");
    let uninstaller_path = dir.join("uninstall-fork.ps1");
    let extracted = (|| -> io::Result<()> {
        extract(&mut file, setup_off, setup_len, &setup_path)?;
        extract(&mut file, script_off, script_len, &script_path)?;
        extract(&mut file, uninstaller_off, uninstaller_len, &uninstaller_path)?;
        Ok(())
    })();
    drop(file);
    if let Err(e) = extracted {
        let _ = fs::remove_dir_all(&dir);
        return Err(format!("Could not unpack the installer to {}: {e}", dir.display()));
    }

    let mut cmd = Command::new("powershell.exe");
    cmd.arg("-NoProfile")
        .arg("-ExecutionPolicy")
        .arg("Bypass")
        .arg("-WindowStyle")
        .arg("Hidden")
        .arg("-File")
        .arg(&script_path)
        .arg("-InnerSetup")
        .arg(&setup_path)
        .arg("-UninstallerPath")
        .arg(&uninstaller_path);
    for arg in translate_args(env::args().skip(1)) {
        cmd.arg(arg);
    }
    cmd.current_dir(&dir);
    cmd.creation_flags(CREATE_NO_WINDOW);

    let status = cmd.status();
    // the inner Setup and PowerShell have exited; give the files a moment to be released
    for _ in 0..15 {
        if fs::remove_dir_all(&dir).is_ok() || !dir.exists() {
            break;
        }
        thread::sleep(Duration::from_millis(200));
    }
    match status {
        Ok(s) => Ok(s.code().unwrap_or(1)),
        Err(e) => Err(format!("Could not start PowerShell: {e}")),
    }
}

fn not_complete() -> String {
    "This file is not a complete rustyfiles fork installer (the embedded Setup is missing).\n\nDownload rustyfiles-fork-Setup.exe again from the release page.".to_string()
}

fn extract(file: &mut File, offset: u64, len: u64, dest: &Path) -> io::Result<()> {
    file.seek(SeekFrom::Start(offset))?;
    let mut out = io::BufWriter::new(File::create(dest)?);
    let copied = io::copy(&mut file.take(len), &mut out)?;
    out.flush()?;
    if copied != len {
        return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "the embedded payload is shorter than recorded"));
    }
    Ok(())
}

/// Arguments for the wrapper itself: the fork-setup.ps1 options are passed through, the Velopack Setup spellings
/// (--silent, --installto DIR, --no-start) are translated, anything else (--log FILE, ...) is ignored.
fn translate_args<I: Iterator<Item = String>>(args: I) -> Vec<String> {
    let raw: Vec<String> = args.collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < raw.len() {
        let arg = &raw[i];
        let lower = arg.to_ascii_lowercase();
        match lower.as_str() {
            "--silent" | "-s" => out.push("-NoUi".to_string()),
            "--no-start" | "--skipstart" => out.push("-NoStart".to_string()),
            "-nostart" | "-noui" | "-noprocessstop" | "-skiphelper" => out.push(arg.clone()),
            "--installto" | "--installroot" => {
                if i + 1 < raw.len() {
                    i += 1;
                    out.push("-InstallRoot".to_string());
                    out.push(raw[i].clone());
                }
            }
            "-installroot" | "-version" | "-helperpath" | "-appid" | "-uninstallerpath" => {
                out.push(arg.clone());
                if i + 1 < raw.len() {
                    i += 1;
                    out.push(raw[i].clone());
                }
            }
            _ => {}
        }
        i += 1;
    }
    out
}

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(hwnd: *mut c_void, text: *const u16, caption: *const u16, utype: u32) -> i32;
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(std::iter::once(0)).collect()
}

fn show_error(message: &str) {
    let text = wide(message);
    let caption = wide("rustyfiles fork Setup");
    // MB_OK | MB_ICONERROR, default desktop
    unsafe {
        MessageBoxW(std::ptr::null_mut(), text.as_ptr(), caption.as_ptr(), 0x0000_0010);
    }
}
