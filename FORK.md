# rustyfiles fork — Arabic UI, RTL, and HyperGlass visible in screen sharing

This is the **mrsayrws fork** of [gelenmedya/rustyfiles](https://github.com/gelenmedya/rustyfiles), based on
upstream `main` at commit `1fea885b` (after the `v1.3.0` release). It adds these things on top of upstream:

1. **Arabic localization (`ar`) with RTL layout** — available in the language list as **العربية**.
2. **A visibility setting for HyperGlass in screen sharing** (`hg_capture_visible`, issue
   [#2124](https://github.com/gelenmedya/rustyfiles/issues/2124)) — fixes the Dock and glass windows being
   invisible in Discord screen shares, OBS, Zoom and screenshots on Windows 10. It is a switch in
   **Settings → Appearance → HyperGlass settings** and can be turned on and off live. Since
   `v1.3.1-fork.2` the Magnification capture also accepts `GUID_WICPixelFormat32bppBGR`, the format Windows
   started delivering after an Explorer restart (which had made the glass fall back to Desktop Duplication
   and disappear from screen shares — together with the Settings window — again).
3. **A real installer and an in-app uninstaller** (`v1.3.1-fork.2`) — `rustyfiles-fork-Setup.exe`
   installs or upgrades the fork with Velopack's own Setup, keeps the exact pre-fork state as a baseline
   outside the install folder, keeps the app's data in the install folder (`index`, caches, dialog copy,
   logs), and adds **Settings → About → Uninstall the fork** to put the machine back exactly as
   it was before the fork.

The earlier **Welpeper Live desktop fix** ([PR #3349](https://github.com/gelenmedya/rustyfiles/pull/3349),
issue [#3348](https://github.com/gelenmedya/rustyfiles/issues/3348)) was merged upstream and is part of the
upstream base of this fork; no fork-only patch for it is needed any more.

Fork releases: [v1.3.1-fork.2](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.1-fork.2) (latest, with the installer) ·
[v1.3.0-fork.1](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.0-fork.1)  
Fork repository: [mrsayrws/rustyfiles](https://github.com/mrsayrws/rustyfiles)  
Upstream report / update: comment on issue [#2124](https://github.com/gelenmedya/rustyfiles/issues/2124);
Discord: **`sayrw`**

---

## 1. Arabic localization and RTL layout

The upstream app had an old Arabic locale file, but it was not usable:

- Arabic is a right-to-left language and was filtered out of the language picker, so it could not be selected.
- Windows users with an Arabic system locale were silently switched to English.
- There was no RTL layout for the interface (menus, sidebar, folder view, Settings, command palette…);
  the old locale also lacked most current strings.

This fork adapts the community work from [PR #3383](https://github.com/gelenmedya/rustyfiles/pull/3383)
(by [mohandshukri](https://github.com/mohandshukri)) to current upstream `main`, resolves the conflicts with
newer upstream changes, and regenerates the locale catalog:

- `ar` is offered in the language list and persists in `settings.toml` (`language = "ar"`).
- RTL layout support was added/updated in 14 files (`i18n.rs`, `rtl.rs`, `fluent_menu.rs`, `folder_view.rs`,
  `prompt.rs`, `select_box.rs`, `sidebar_tree.rs`, `theme.rs`, `workspace.rs`, `settings.rs`,
  `settings_view.rs`, `i18n_en.rs` and the locale catalogs).
- Locale integrity check against current upstream `i18n_en.rs`: **3499 strings** in
  `crates/rf-app/locales/_source.json` and `ar.json`; **0 missing, 0 extra, 0 duplicate IDs, 0 placeholder
  mismatches**; 3481 values use Arabic script, the remaining labels are technical/fallback terms (16 equal
  to English, 2 neutral labels).
- Includes Arabic translations for the 21 strings added by upstream between the previous base and
  `1fea885b`, and for the three new HyperGlass visibility strings.

To use it: **Settings → General → Language → العربية**, then restart rustyfiles if asked.

## 2. HyperGlass visible in screenshots, recordings and screen sharing

### The problem (issue #2124)

On Windows 10, Windows 11 before 24H2, or when the border-free screen-capture permission is off, the glass
engine cannot use a Windows.Graphics.Capture session with a window exclusion list. It falls back to Desktop
Duplication and calls `SetWindowDisplayAffinity(WDA_EXCLUDEFROMCAPTURE)` on every glass window so the glass
does not capture its own reflection. That flag hides the windows from **every** capture, so Discord, OBS,
Zoom and screenshots show holes where the Dock and HyperGlass windows are.

### The fix

Add a new backend, `CaptureMode::Magnifier`, built on the Windows Magnification API (`rf-glass/src/mag.rs`):

- A hidden layered host window (`RustyFilesGlassMagnifierHost`) owns a hidden `"Magnifier"` child window.
- `MagSetImageScalingCallback` receives the desktop frame (BGRA, `GUID_WICPixelFormat32bppRGBA` =
  `F5C7AD2D-6A8D-43DD-A7A8-A29935261AE9`). The pixels start `offset` bytes (32) into the callback buffer and the
  buffer holds `cbSize` bytes (`stride * height`); `mag.rs` copies only the bytes inside that window into a
  reusable buffer, compares it with the previous frame and uploads changed frames to the monitor mirror texture.
  (Copying a full `w * h * 4` from `data + offset` over-read the callback buffer and crashed the glass host;
  the fix copies at most `cbSize - offset` bytes and repeats the last pixel for the tail.)
  The API does not promise one pixel format: after an Explorer restart on 2026-12-20 the callback delivered
  `GUID_WICPixelFormat32bppBGR` (`6FDDC324-4E03-4BFE-B185-3D77768DC90E`, the same B, G, R byte order). The
  first build rejected it, retried, and fell back to Desktop Duplication with the exclusion flag, so
  HyperGlass and the Windows Settings window disappeared from screen shares again. `mag.rs` now accepts
  `32bppRGBA`, `32bppBGR` and `32bppBGRA` (`pixel_format_ok`) and has a unit test for them; the 2026-12-22
  build logs the Magnification API route again on the same machine.
- `MagSetWindowSource` takes the picture; `MagSetWindowFilterList(MW_FILTERMODE_EXCLUDE)` excludes rustyfiles'
  own windows **from the glass's own picture only**. The real glass windows keep `WDA_NONE`, so other apps'
  captures — Discord, OBS, Zoom, browser screen shares, Snipping Tool — see them normally.
- The setting `hg_capture_visible` (in `settings.toml`, off by default in the code for an upstream-safe
  default) enables the route. The fork installers turn it on unless `-NoCaptureVisible` is passed.
- It is exposed in **Settings → Appearance → HyperGlass settings** as *"Keep the glass visible in
  screenshots and screen sharing"* (Arabic: *«أبقِ زجاج النوافذ ظاهرًا في لقطات الشاشة ومشاركة الشاشة»*)
  with an explanation and a warning line when the PC cannot use the magnifier route. It is included in
  the Appearance reset group.
- Switching the setting live sends `Cmd::KeepVisibleChanged`: the engine moves from Desktop Duplication
  (with the exclusion flag) to the Magnification capture, or back, clearing/setting the window flags on
  all glass windows and extras. A Windows.Graphics.Capture session keeps the windows visible anyway and is
  left untouched.

### Limits and fallbacks

- **Single monitor only** (`SM_CMONITORS == 1`). A second monitor attached mid-run stops the magnifier
  capture and switches the engine back to Desktop Duplication with the exclusion flag, so windows are
  hidden again rather than risking the known multi-monitor Magnification API crashes.
- If `MagInitialize` or the magnifier window cannot be created, the engine logs a warning and falls back to
  Desktop Duplication with `WDA_EXCLUDEFROMCAPTURE`. The Settings warning is shown when
  `capture_visible_supported()` is false and no capture session is active.
- It is a CPU path: a full 1920×1080 frame measured about 30–45 ms on the test machine (Windows 10 22H2,
  four cores; 20 captures averaged 39 ms), where Desktop Duplication takes a few milliseconds. The engine
  caps it at 30 fps while in front / 20 fps behind (`MIN_GAP = 33 ms`, retry backoff 100 ms → 1 s, give-up
  limit 10 s) and skips unchanged frames. Desktop Duplication remains the faster path when the setting is off.
- Lock screen / UAC desktop: the existing `input_desktop_is_ours()` guard pauses capture while a secure
  desktop is in front.

### Files changed by this feature

| File | Change |
| --- | --- |
| `Cargo.toml` | adds the `Win32_UI_Magnification` windows crate feature |
| `crates/rf-glass/src/mag.rs` | new Magnification capture monitor (`MagMonitor`), host/magnifier windows, filter list, throttling, fallback/retry logic |
| `crates/rf-glass/src/capture.rs` | `Monitor::Mag` variant and plumbing; exposes `input_desktop_is_ours` |
| `crates/rf-glass/src/check.rs` | handles `Monitor::Mag` in checks |
| `crates/rf-glass/src/engine.rs` | backend choice/fallback, `switch_to_magnifier`, `switch_to_affinity`, live `KeepVisibleChanged`, opening/closing monitors |
| `crates/rf-glass/src/lib.rs` | `CaptureMode::Magnifier`, `set_keep_capture_visible` / `keep_capture_visible`, `capture_visible_supported`, `clear_affinity`, extras handling |
| `crates/rf-app/src/settings.rs` | `hg_capture_visible` setting, default `false`, side effect call, persistence test |
| `crates/rf-app/src/settings_reset.rs` | field name and Appearance reset group |
| `crates/rf-app/src/settings_view.rs` | HyperGlass settings switch, description, and unsupported-PC note |
| `crates/rf-app/src/i18n_en.rs` | English strings for the title and description |
| `crates/rf-app/locales/_source.json`, `ar.json` | catalog entries for the new strings, plus Arabic |

Arabic/RTL files are unchanged in purpose from the previous fork base; see `git diff 1fea885b..HEAD` for
the full list.

## 3. Installer, in-app uninstall and the pre-fork baseline (v1.3.1-fork.2)

### `rustyfiles-fork-Setup.exe`

The fork release ships `rustyfiles-fork-Setup.exe`, a small self-extracting wrapper around Velopack's own
`rustyfiles-win-Setup.exe` (sources: `docs/fork/setup-wrapper.rs`, `docs/fork/build-fork-setup.ps1`,
`docs/fork/fork-setup.ps1`, `docs/fork/uninstall-fork.ps1`). A stock Velopack Setup wipes a non-empty install
folder, which would destroy the fork's pre-fork backup and the app's data that lives in the install folder
(`index\`, `thumbcache\`, `wallcache\`, `dialog\`, logs, `folder_history.json`, ...). The wrapper's
`fork-setup.ps1` avoids that:

1. Stops rustyfiles and **renames the existing install folder aside** (`rustyfiles.fork-old-<stamp>` on the
   same drive).
2. Works out the exact **pre-fork state** before Setup runs:
   - `fork-install.json` from an earlier fork Setup: its baseline is kept (installing the fork again never
     replaces the original pre-fork backup);
   - a stock upstream install: `current\`, the root launcher, `Update.exe`, `packages\`, the Windows
     *Apps & features* entry, the administrator helper and `settings.toml` **as they are now**;
   - an old fork install without `fork-install.json` (the `install-fork.ps1` builds): the pre-fork backup is
     migrated — the newest `current-backup-*` without `hg_capture_visible`, the newest
     `settings.toml.bak-*` without `hg_capture_visible`, the official Velopack launcher stub of that version
     (from the local cache, else `rustyfiles-win-Portable.zip` of the official release), the helper from that
     backup, plus `Update.exe`, `packages\` and the uninstall registry entry from the old folder;
   - nothing installed: no pre-fork backup (uninstalling later removes the app with Velopack's uninstaller).
3. Copies the baseline to `%LOCALAPPDATA%\rustyfiles-fork-baseline\<stamp>-<id>\` — **outside** the
   install folder — as `current\`, `rustyfiles.exe`, `rustyfiles-elevated.exe`, `settings.toml`,
   `Update.exe`, `packages\` and `uninstall-key.reg` (an export of
   `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\rustyfiles`).
4. Runs the inner Velopack Setup silently into the now empty install folder.
5. Moves the app's data (everything except the program files, old `current-backup-*` copies, the old
   uninstaller and the old marker) back into the new install folder and deletes the moved-aside folder. If
   Setup fails, the partial new folder is removed and the old folder is moved back untouched.
6. Writes `<install folder>\fork-install.json` (schema 1: fork version, baseline paths, cleanup list),
   writes `current\uninstall-fork.ps1`, sets the fork defaults for a fresh install (`auto_update = false`,
   `hg_capture_visible = true`, `desktop_live_wallpaper = true`, `live_wallpaper_offered = true`) and for a
   stock install adds only `hg_capture_visible = true` when it is missing; a migrated fork keeps its current
   `settings.toml`. The administrator helper is updated when its bytes differ and the folder is writable.
7. Starts the app unless `-NoStart` is passed.

Options: `-NoStart`, `-NoUi`, `-NoProcessStop`, `-SkipHelper`, `-InstallRoot <dir>`, `-Version <v>`,
`-HelperPath <exe>`, `-AppId <id>`; Velopack spellings `--silent`/`-s`, `--installto <dir>` and `--no-start`
are translated. The wrapper unpacks to `%TEMP%\rustyfiles-fork-setup-<pid>`, runs the script hidden and
removes the folder again. It carries an icon and a version resource and logs to
`%TEMP%\rustyfiles-fork-setup.log`.

### Uninstall the fork (Settings → About, or `uninstall-fork.ps1`)

`crates/rf-app/src/fork_uninstall.rs` shows an **Uninstall the fork and restore the previous version** card
on the About page of an installed fork (English, Turkish and Arabic strings) and starts
`current\uninstall-fork.ps1` after a confirmation dialog; the app quits and the script waits for it.
`docs/fork/uninstall-fork.ps1` reads `fork-install.json`:

- **With a pre-fork baseline** it restores the machine to the pre-fork state: `current\` (old files removed),
  the root launcher, `settings.toml` byte for byte, the administrator helper in Program Files (elevating
  through UAC when needed), and — when the marker records them — `Update.exe`, `packages\` and the
  `Uninstall\rustyfiles` registry key (deleted and re-imported from the export). It then removes the fork's
  artifacts (`fork-install.json`, `fork-backup`, `current-backup-*`, `current-fork-removed-*`, the uninstaller
  copies), the installer's `settings.toml.bak-*` backups and the external baseline folder; user data in the
  install folder (`index\`, `thumbcache\`, `wallcache\`, `dialog\`, logs, ...) stays.
- **Without a baseline** (a fresh fork Setup install) it runs `Update.exe uninstall --silent --rootDir <root>`,
  which removes the app, the registry entry and the shortcuts, and removes a `settings.toml` the fork created.
- **Old fork installs migrated by the Setup** use the same baseline path; if a legacy install had no usable
  backup the script falls back to removing the app.
- The script is ASCII-only and standalone; it copies itself to `%TEMP%` when started from inside the install
  folder, relaunches the restored app unless `-NoRestart`, and logs to `%TEMP%\rustyfiles-uninstall-fork.log`.

## 4. Verification

Tested on **Windows 10 Pro 22H2 (build 19045.5968)**, single **1920×1080** monitor, NVIDIA GeForce
GT 730, Rust `1.100.1` / cargo `1.100.1` release profile (`lto = "thin"`), using the installed release
build (`rustyfiles.exe` 96,203,776 bytes, SHA-256
`9F9533E4B176D26BD7AABFC97B6C77C8A871BF52A4B8F67124DB8A5A3B99351B`). The engine debug log was read
with `warn,rf_glass=debug` in `%APPDATA%\rustyfiles\log-filter.txt` (removed after testing).

- **Build and locale check:** `cargo build --release --locked -p rf-app -p rf-dialog -p rf-shellguard -p rf-elevate -p rf-launcher`
  finishes with no errors (only the existing unused-patch warning and one existing `rf-app` warning).
  The locale check passes: **3499/3499** entries in `_source.json` and `ar.json`, 0 missing, 0 extra,
  0 duplicate IDs, 0 placeholder mismatches, 16 values equal to English, 3481 in Arabic script.
- **Live capture bug found and fixed during testing:** the first live run crashed the glass host
  because the Magnification callback buffer was read past its end (`w * h * 4` bytes copied from
  `data + offset`, where the buffer is only `cbSize = stride * height` bytes and `offset` is 32). The
  callback delivered `GUID_WICPixelFormat32bppRGBA` =
  `F5C7AD2D-6A8D-43DD-A7A8-A29935261AE9` (an earlier `FORMAT` typo, `...351A1AE9`, had caused the
  callback to be rejected), so `FORMAT` in `mag.rs` was fixed too. The copy is now clamped to
  `cbSize - offset` (`mag.rs`), the crash dump was re-checked (AV at RVA `0x428ff91` inside
  `Sink::take`), and the release build was rebuilt after the fix.
- **Fresh start with the setting on and Arabic UI (`language = "ar"`, `hg_capture_visible = true`):**
  the engine logs `glass: screen capture through the Magnification API; rustyfiles windows stay
  visible to screenshots, recordings and screen sharing` and `magnifier exclusion list of 3 windows
  sent`; `GetWindowDisplayAffinity` reports `0x0` for every glass window (dock bars, dock corner
  windows, Settings); the hidden `RustyFilesGlassMagnifierHost` window and its `Magnifier` child
  exist; a GDI screen capture (the path screen-share apps use) shows the Settings window and the dock
  in place; the log has no magnifier fallback warnings.
- **Toggle off live through the Settings switch (English UI):** at `language = "en"`, clicking the
  switch in **Settings → Appearance → Theme and colours → HyperGlass settings** wrote
  `hg_capture_visible = false` to the root table of `settings.toml`, logged the switch back to
  Desktop Duplication with the exclusion flag, set `GetWindowDisplayAffinity` to `0x11` on the dock and
  Settings windows, and a GDI screen grab taken right after showed only the desktop wallpaper — the
  Settings window and dock widgets were invisible, reproducing issue #2124.
- **Toggle on live through the same switch (no restart):** clicking the switch again (same app
  process, now with the Settings window restored to 1289×782) wrote `hg_capture_visible = true`,
  logged the Magnification API mode and the exclusion list again, returned every glass window to
  `0x0`, and a GDI screen grab showed the Settings window (with the switch blue and "On") and the dock
  again. The OFF and ON switches happened in one running session and the app stayed responsive.
- **Arabic UI (`language = "ar"`):** the language persists in `settings.toml` (`language = "ar"`) and
  the Arabic RTL interface renders in the release build: the app sidebar moves to the right with
  Arabic labels, the settings page is right-aligned (categories, cards, sliders and values mirrored;
  the tabs bar reads `إعدادات`), the visibility row appears in Arabic —
  **«أبقِ زجاج النوافذ ظاهرًا في لقطات الشاشة ومشاركة الشاشة»** with its Arabic description, «المزيد»
  / «تشغيل» labels and the switch reading **تشغيل** (On) — and a folder window (Documents) renders
  right-to-left with Arabic column headers (`الاسم`, `الحجم`, `النوع`, `تاريخ التعديل`) and Arabic
  file-type labels.
- **Settings persistence:** `hg_capture_visible` and `language` are written in the **root table** of
  `%APPDATA%\rustyfiles\settings.toml` (the installer's `Set-TomlRootBool` inserts before the first
  `[section]` and removes stray copies from tables).
- **Installer:** `docs/fork/install-fork.ps1` installs the built binaries over `%LOCALAPPDATA%\rustyfiles\current`
  (installed `rustyfiles.exe` hash matched the build), updates the root launcher, writes `sq.version`
  = `1.3.0`, updates the elevated helper when run as administrator, backs up the previous install
  (`current-backup-20261218-051845`) and settings (`settings.toml.bak-20261218-051845`), and sets the
  root settings keys. `-NoLiveWallpaper`, `-NoCaptureVisible` and `-SkipHelper` opt out of individual
  steps.
- **v1.3.1-fork.2 build and live Setup install (2026-12-22):** the release build is `rustyfiles.exe`
  96,165,376 bytes, SHA-256 `FE8601AEA6EE71A27A566A6C55F673AA38D0D377F26B2261B0DC59D6ED63F05F`
  (`directlook.exe` `FF4A4869…`, `rustyfiles_dialog.dll` `9B7F008D…`). `vpk pack` produced
  `rustyfiles-win-Setup.exe`, `rustyfiles-win-Portable.zip` (root `rustyfiles.exe` = our launcher,
  `834DE4D2…`) and `rustyfiles-1.3.1-fork.2-full.nupkg` (launcher in place of Velopack's stub,
  `sq.version` = `1.3.1-fork.2`); `rustyfiles-fork-Setup.exe` was wrapped around that Setup.
- **Live install with `rustyfiles-fork-Setup.exe` (69 s, exit 0):** the old folder was moved aside, the
  legacy baseline was migrated to
  `%LOCALAPPDATA%\rustyfiles-fork-baseline\20261222-145112-c5847d` (official `current\` 1.3.0-beta.1, the
  official launcher stub 695,808 bytes, helper `0232C18B…`, pre-fork `settings.toml`, old `Update.exe`,
  `packages\`, `uninstall-key.reg`), `sq.version` is `1.3.1-fork.2`, 8 data items were moved back (`index`,
  `thumbcache`, `wallcache`, `dialog`, `dialog.log`, `foldersizes.bin`, `folder_history.json`,
  `gpu-device-ms`), `settings.toml` stayed byte for byte identical, the helper already matched the build,
  and `fork-install.json` records the external baseline and the Windows uninstall entry. The old
  `current-backup-*` folders are kept in the external baseline only.
- **Running 1.3.1-fork.2 build (`warn,rf_glass=debug` for the check, then `--log=off`):** the engine logged
  `glass: window 0x… attached (hidden from capture: false)`, `glass: screen capture through the
  Magnification API; rustyfiles windows stay visible to screenshots, recordings and screen sharing` and
  `glass: magnifier exclusion list of 3 windows sent` (then 4); no `unexpected pixel format` and no
  fallback to Desktop Duplication — the `GUID_WICPixelFormat32bppBGR` case seen after the 2026-12-20
  Explorer restart is accepted now. `cargo test -p rf-glass mag::tests` passes (1 test).
- **Installer / uninstaller tests** (scratch folders, isolated `APPDATA`/`LOCALAPPDATA`/`TEMP`, test
  package id `rustyfiles-test`, dummy inner Setup): fresh install → `Update.exe uninstall` removes the
  root, the registry key, the shortcuts and the `settings.toml` the fork created; a failed Setup (exit 3)
  rolls back with the old folder byte-identical and no baseline left; legacy migration + second Setup (keeps
  the original baseline, replaces the external folder) + uninstall restores `current\`, launcher stub,
  helper, `settings.toml`, `Update.exe`, `packages\`, uninstall entry and keeps user data; stock install
  → uninstall restores the stock files and had added only `hg_capture_visible`. The self-extracting
  wrapper was also run end to end with a dummy inner Setup.

> The in-app visibility names/descriptions are translated into Turkish, English and Arabic in the locale
> catalogs; the UI picks them by the `i18n_en.rs` table. The fork installer never edits `language` — choose
> العربية from Settings.

> **Known limits (as shipped):** single monitor only (a second monitor attached mid-run falls back to
> Desktop Duplication with the exclusion flag and hides the glass windows again); the Magnification
> path costs roughly 30–45 ms per full 1920×1080 capture (about 39 ms averaged over 20 captures on the
> test PC) versus a few milliseconds for Desktop Duplication, which is why the switch is optional and
> the code default is off; this fork's installers turn it on. The 1.3.0-fork.1 archive and the
> 1.3.1-fork.2 installer were built and verified on Windows 10 22H2 only.

## 5. Build

Follow upstream's [CONTRIBUTING.md](CONTRIBUTING.md) for the toolchain (Rust + Visual Studio Build Tools).
From the repository root:

```powershell
cargo build --release --locked -p rf-app -p rf-dialog -p rf-shellguard -p rf-elevate -p rf-launcher
```

Outputs in `target/release`:

- `rustyfiles.exe` — the app
- `directlook.exe` — Quick Look companion
- `rustyfiles-shellguard.exe` — dock watchdog
- `rustyfiles-elevated.exe` — administrator helper
- `rustyfiles_dialog.dll` — Open/Save dialog COM server
- `rustyfiles-launcher.exe` — small launcher placed at the install root as `rustyfiles.exe`

## 6. Install

### Installer (recommended for users)

Download **`rustyfiles-fork-Setup.exe`** from the
[fork release](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.1-fork.2) and run it. It installs
rustyfiles 1.3.1-fork.2 for the current user, replaces an older fork install in place (the pre-fork baseline
is kept outside the install folder, the app's data stays in the install folder), updates the administrator
helper, creates the desktop and Start Menu shortcuts and starts the app. On a PC without rustyfiles it is a
fresh install (no pre-fork baseline).

- Silent: `rustyfiles-fork-Setup.exe --silent --no-start` (Velopack spellings) or `-NoUi -NoStart`.
- The Velopack Setup alone is also in the release as `rustyfiles-win-Setup.exe`, and the portable zip as
  `rustyfiles-win-Portable.zip`; both contain the same fork build. The fork features (HyperGlass fix, the
  uninstaller) work there too, but only `rustyfiles-fork-Setup.exe` preserves the pre-fork baseline and the
  install-folder data and sets `hg_capture_visible = true`.
- **To go back to the official build:** Settings → About → *Uninstall the fork and restore the
  previous version* (see section 3). It restores the pre-fork binaries, launcher, helper, `settings.toml`,
  `Update.exe`, `packages\` and the Windows uninstall entry.

### Script install (`install-fork.ps1`, the v1.3.0-fork.1 way)

```powershell
powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
```

The script copies the built binaries over the existing Velopack install, writes a marker
(`fork-install.json`) that records the pre-fork backup, and is still usable from a local build. The next run
of `rustyfiles-fork-Setup.exe` migrates that backup into the external baseline.

### From a local build

```powershell
powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
```

It stops the running rustyfiles processes, backs up `current\` and `settings.toml`, replaces the binaries
and root launcher, writes `sq.version` from the workspace version, updates
`C:\Program Files\rustyfiles-helper\` when present, and sets `auto_update = false`,
`desktop_live_wallpaper = true`, `live_wallpaper_offered = true` and `hg_capture_visible = true` in the root
table of `%APPDATA%\rustyfiles\settings.toml`. Pass `-NoLiveWallpaper`, `-NoCaptureVisible` or
`-SkipHelper` to leave a piece alone.

> **Note:** `install-fork.ps1` overwrites the existing Velopack install and disables auto-update so the
> fork build is not replaced by upstream's updater. Keep the backup folder it creates if you want to return
> to the official build.

<details>
<summary>Installing by hand</summary>

1. Quit rustyfiles (`rustyfiles.exe`, `directlook.exe`, `rustyfiles-shellguard.exe`,
   `rustyfiles-elevated.exe`).
2. Copy `rustyfiles.exe`, `directlook.exe`, `rustyfiles-shellguard.exe`, `rustyfiles-elevated.exe` and
   `rustyfiles_dialog.dll` into `%LOCALAPPDATA%\rustyfiles\current\`.
3. Copy `rustyfiles-launcher.exe` over `%LOCALAPPDATA%\rustyfiles\rustyfiles.exe`.
4. Write a `sq.version` with this build's version into `current\`.
5. In `%APPDATA%\rustyfiles\settings.toml`, before the first `[section]`, set `auto_update = false` and
   `hg_capture_visible = true` (the visibility switch is in Settings if you prefer the UI).
6. Optionally copy `rustyfiles-elevated.exe` to `C:\Program Files\rustyfiles-helper\`.

</details>

## 7. Upstream report and credits

- Report/update for the developer: posted on [issue #2124](https://github.com/gelenmedya/rustyfiles/issues/2124)
  and references the Arabic localization requests ([#2312](https://github.com/gelenmedya/rustyfiles/issues/2312),
  [#2481](https://github.com/gelenmedya/rustyfiles/issues/2481), [PR #3383](https://github.com/gelenmedya/rustyfiles/pull/3383)).
  Discord contact mentioned in the report: **`sayrw`**.
- Welpeper Live recognition: [PR #3349](https://github.com/gelenmedya/rustyfiles/pull/3349) by mrsayrws, merged
  upstream (issue [#3348](https://github.com/gelenmedya/rustyfiles/issues/3348)).
- Arabic localization: based on [PR #3383](https://github.com/gelenmedya/rustyfiles/pull/3383) by
  [mohandshukri](https://github.com/mohandshukri).
- Magnification API route for issue #2124: proposed in the issue thread by
  [denfry](https://github.com/denfry) and discussed with the maintainer.
- All credit for rustyfiles goes to [Özer Güzel](https://github.com/gelenmedya) and the upstream
  contributors. This fork is not affiliated with the upstream project.

---

<div dir="rtl">

## ملخص بالعربية

هذا **فورك `mrsayrws/rustyfiles`** مبني على آخر `main` لدى المشروع الأصلي (بعد الإصدار `v1.3.0`)، ويضيف
عدة أشياء فوق النسخة الأصلية:

1. **دعم اللغة العربية (`ar`) مع تخطيط من اليمين إلى اليسار (RTL)** — تظهر اللغة في قائمة اللغات باسم
   **العربية**، وتُحفظ في `settings.toml` (`language = "ar"`). تم تحديث ملفات التخطيط العربي وترجمة
   النصوص الجديدة؛ الكتالوج يحتوي **3499 نصًا** مع **0 نقص، 0 تكرار، 0 خطأ في المتغيرات** (3481 قيمة
   بالعربية، والباقي مصطلحات تقنية/إنجليزية). الأساس فيها جهد [PR #3383](https://github.com/gelenmedya/rustyfiles/pull/3383)
   لصاحبه [mohandshukri](https://github.com/mohandshukri) مع حل التعارضات على آخر نسخة.
2. **إظهار نوافذ HyperGlass في مشاركة الشاشة واللقطات** (المشكلة
   [#2124](https://github.com/gelenmedya/rustyfiles/issues/2124)) — على Windows 10 كان التطبيق يخفي
   النوافذ بعلامة `WDA_EXCLUDEFROMCAPTURE` فلا تظهر في Discord وOBS وZoom واللقطات. أضفنا مسارًا جديدًا
   لواجهة **Magnification API** (`CaptureMode::Magnifier`) يستثني نوافذ rustyfiles من صورة الزجاج نفسها
   فقط عبر `MagSetWindowFilterList`، فلا تُوضع أي علامة إخفاء على النوافذ، فتراها كل برامج المشاركة
   واللقطات. الميزة **مفتاح في الإعدادات → المظهر → إعدادات HyperGlass** باسم
   «Keep the glass visible in screenshots and screen sharing» (بالعربية: «أبقِ زجاج النوافذ ظاهرًا
   في لقطات الشاشة ومشاركة الشاشة»)، ويمكن تشغيلها وإيقافها أثناء العمل. تعمل على **شاشة واحدة** فقط، وإن تعذّر المسار يرجع
   التطبيق تلقائيًا للمسار القديم مع إشعار في السجل، ولا يتأثر وضع جلسة Windows.Graphics.Capture.
   سكربت التثبيت في هذا الفورك يفعّل الخيار افتراضيًا (ويمكن تعطيله بـ `-NoCaptureVisible`).
   **التحقق:** جُرّبت النسخة المثبّتة على Windows 10 22H2 (شاشة واحدة 1920×1080): النقر على المفتاح
   أوقف الميزة أثناء العمل (عادت نوافذ الزجاج للاختفاء من لقطات GDI وصارت علامة النوافذ
   `GetWindowDisplayAffinity = 0x11`)، ثم النقر عليه مجددًا أعاد تشغيلها من نفس الجلسة دون إعادة
   تشغيل التطبيق (صارت العلامة `0x0` وظهرت النوافذ والإعدادات والدوك في اللقطة). كما جُرّبت الواجهة العربية
   RTL في الإعدادات (المظهر ← السمة والألوان) وفي نافذة المجلدات (المستندات): العناوين والأعمدة
   والبطاقات ووصف المفتاح وقيمته «تشغيل» تظهر بالعربية ومن اليمين إلى اليسار. وأُصلح أثناء الاختبار
   خطأ قراءة تتجاوز نهاية مخزن استدعاء التكبير في `mag.rs` (وتحقّق أن الوسيط `cbSize` حدّ المخزن)
   ثم أُعيد بناء الإصدار.
3. **مثبّت حقيقي `rustyfiles-fork-Setup.exe` وزر إزالة الفورك من داخل التطبيق (الإصدار `v1.3.1-fork.2`):**
   المثبّت الجديد يثبّت الفورك أو يحدّثه فوق النسخة الحالية دون أن يفقد النسخة الأصلية قبل الفورك: يحفظها
   كاملة (ملفات `current`، المشغّل، المساعد الإداري، `settings.toml`، `Update.exe`، `packages`، ومدخل إزالة
   التطبيق في إعدادات Windows) في `%LOCALAPPDATA%\rustyfiles-fork-baseline` خارج مجلد التثبيت، ويبقي
   بيانات التطبيق (الفهرس، الكاشات، نسخة مربع الحوار، السجلات) في مكانها. للرجوع للنسخة الرسمية:
   **الإعدادات ← حول (About) ← «إزالة الفورك واستعادة النسخة السابقة»**، فيعيد كل شيء إلى ما كان عليه
   قبل الفورك بالضبط. وفي حالة تثبيت جديد (بدون نسخة سابقة) يزيل التطبيق بالكامل باستخدام أداة Velopack.
4. **إصلاح اختفاء HyperGlass ونافذة إعدادات Windows أثناء مشاركة الشاشة:** بعد إعادة تشغيل Explorer صارت
   واجهة Magnification ترسل الإطار بصيغة `GUID_WICPixelFormat32bppBGR`، فكانت النسخة السابقة ترفضها
   وتعود إلى Desktop Duplication مع علامة الإخفاء، فتختفي نوافذ الزجاج ونافذة الإعدادات من المشاركة.
   أصبح `mag.rs` يقبل الصيغ `32bppRGBA` و`32bppBGR` و`32bppBGRA`، وتم التحقق من عودة مسار Magnification API
   في النسخة المثبّتة.
5. **إصلاح Welpeper Live** الذي كان في الفورك السابق دُمج في المشروع الأصلي عبر
   [PR #3349](https://github.com/gelenmedya/rustyfiles/pull/3349) وأصبح جزءًا من الأساس الجديد.

**التحميل والتثبيت:** من صفحة الإصدار
[v1.3.1-fork.2](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.1-fork.2) نزّل **`rustyfiles-fork-Setup.exe`**
وشغّله، وسيقوم بتثبيت النسخة الجديدة والاحتفاظ بالنسخة الأصلية للرجوع إليها من الإعدادات ← حول. للتثبيت الصامت:

```powershell
.\rustyfiles-fork-Setup.exe --silent --no-start
```

ويبقى المثبّت القديم متاحًا:

```powershell
powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
```

**التقرير للمطور:** تم نشر تحديث التقرير في المشكلة
[#2124](https://github.com/gelenmedya/rustyfiles/issues/2124) مع الإشارة إلى
[#2312](https://github.com/gelenmedya/rustyfiles/issues/2312)،
[#2481](https://github.com/gelenmedya/rustyfiles/issues/2481)،
[#3383](https://github.com/gelenmedya/rustyfiles/pull/3383)، وحساب الديسكورد **`sayrw`**.

</div>
