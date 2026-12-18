# rustyfiles fork — Arabic UI, RTL, and HyperGlass visible in screen sharing

This is the **mrsayrws fork** of [gelenmedya/rustyfiles](https://github.com/gelenmedya/rustyfiles), based on
upstream `main` at commit `1fea885b` (after the `v1.3.0` release). It adds two things on top of upstream:

1. **Arabic localization (`ar`) with RTL layout** — available in the language list as **العربية**.
2. **A visibility setting for HyperGlass in screen sharing** (`hg_capture_visible`, issue
   [#2124](https://github.com/gelenmedya/rustyfiles/issues/2124)) — fixes the Dock and glass windows being
   invisible in Discord screen shares, OBS, Zoom and screenshots on Windows 10. It is a switch in
   **Settings → Appearance → HyperGlass settings** and can be turned on and off live.

The earlier **Welpeper Live desktop fix** ([PR #3349](https://github.com/gelenmedya/rustyfiles/pull/3349),
issue [#3348](https://github.com/gelenmedya/rustyfiles/issues/3348)) was merged upstream and is part of the
upstream base of this fork; no fork-only patch for it is needed any more.

Fork release: [v1.3.0-fork.1](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.0-fork.1)  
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
- `MagSetWindowSource` takes the picture; `MagSetWindowFilterList(MW_FILTERMODE_EXCLUDE)` excludes rustyfiles'
  own windows **from the glass's own picture only**. The real glass windows keep `WDA_NONE`, so other apps'
  captures — Discord, OBS, Zoom, browser screen shares, Snipping Tool — see them normally.
- The setting `hg_capture_visible` (in `settings.toml`, off by default in the code for an upstream-safe
  default) enables the route. The fork installer turns it on unless `-NoCaptureVisible` is passed.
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

## 3. Verification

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

> The in-app visibility names/descriptions are translated into Turkish, English and Arabic in the locale
> catalogs; the UI picks them by the `i18n_en.rs` table. The fork installer never edits `language` — choose
> العربية from Settings.

> **Known limits (as shipped):** single monitor only (a second monitor attached mid-run falls back to
> Desktop Duplication with the exclusion flag and hides the glass windows again); the Magnification
> path costs roughly 30–45 ms per full 1920×1080 capture (about 39 ms averaged over 20 captures on the
> test PC) versus a few milliseconds for Desktop Duplication, which is why the switch is optional and
> the code default is off; this fork's installer turns it on. The 1.3.0-fork.1 archive was built and
> verified on Windows 10 22H2 only.

## 4. Build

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

## 5. Install

### Release archive (recommended for users)

Download `rustyfiles-1.3.0-fork.1-windows-x64.zip` from the
[fork release](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.0-fork.1), extract it, then in
PowerShell from the extracted folder run:

```powershell
powershell -ExecutionPolicy Bypass -File .\install-fork.ps1
```

The archive contains `install-fork.ps1`, `payload\` with the built binaries, and this `FORK.md`. The script
finds `payload\` automatically when `target\release` is not next to it.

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

## 6. Upstream report and credits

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
شيئين فوق النسخة الأصلية:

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
3. **إصلاح Welpeper Live** الذي كان في الفورك السابق دُمج في المشروع الأصلي عبر
   [PR #3349](https://github.com/gelenmedya/rustyfiles/pull/3349) وأصبح جزءًا من الأساس الجديد.

**التحميل والتثبيت:** من صفحة الإصدار
[v1.3.0-fork.1](https://github.com/mrsayrws/rustyfiles/releases/tag/v1.3.0-fork.1) نزّل الملف المضغوط،
فك الضغط، ثم شغّل من PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\install-fork.ps1
```

أو من نسخة محلية بعد البناء:

```powershell
powershell -ExecutionPolicy Bypass -File docs\fork\install-fork.ps1
```

**التقرير للمطور:** تم نشر تحديث التقرير في المشكلة
[#2124](https://github.com/gelenmedya/rustyfiles/issues/2124) مع الإشارة إلى
[#2312](https://github.com/gelenmedya/rustyfiles/issues/2312)،
[#2481](https://github.com/gelenmedya/rustyfiles/issues/2481)،
[#3383](https://github.com/gelenmedya/rustyfiles/pull/3383)، وحساب الديسكورد **`sayrw`**.

</div>
