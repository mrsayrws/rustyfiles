//! Screen capture through the Windows Magnification API: the fallback that keeps the glass windows visible to screenshots, recordings and
//! screen sharing where a Windows.Graphics.Capture session with a window exclusion list is not available (Windows 10, Windows 11 before
//! 24H2, or a session the system refused) and the user turned [`super::set_keep_capture_visible`] on.
//!
//! WHY IT EXISTS. Desktop Duplication (`capture.rs`) can leave our windows out of the glass's own picture only by marking them
//! `WDA_EXCLUDEFROMCAPTURE`, and that mark hides them from EVERY capture: Discord, OBS, Zoom and screenshots show a hole where
//! Rustyfiles is (issue 2124). A capture session (`wgc.rs`) has a window exclusion list of its own, but only Windows 11 24H2 offers one.
//! The Magnification API draws the desktop into a magnifier control of ours and has its own filter list (`MagSetWindowFilterList`):
//! the listed windows are left out of that one picture only, the real windows are never marked and stay in everybody else's capture.
//! This is the route the issue mentions for Windows 10 (the one WebRTC's `ScreenCapturerWinMagnifier` uses).
//!
//! HOW. A hidden layered host window owns a `"Magnifier"` child window the size of the monitor. `MagSetWindowSource` takes the whole
//! monitor and invokes the image scaling callback synchronously on this thread (the engine thread) with the desktop as BGRA, the
//! windows of [`Exclusion`] left out. The pixels begin `offset` bytes into the callback's buffer and the buffer holds `cbSize` bytes
//! (the image size, `stride * height`); the bytes inside that range are copied into a buffer of ours, compared with the picture last
//! uploaded and uploaded into the monitor's mirror texture (`UpdateSubresource`), which is what the glass reads. No message pump is
//! needed for the hidden windows: frames come from the `MagSetWindowSource` call itself.
//!
//! COST AND LIMITS. It is a deprecated CPU path: a full 1920x1080 frame measured about 30 to 45 ms on the test machine (Windows 10 22H2,
//! four cores; 20 captures averaged 39 ms), where Desktop Duplication takes a few milliseconds. The engine therefore caps it at 30
//! frames a second in front and 20 behind, and it is off unless the user turns the setting on. WebRTC notes the API "crashes sometimes"
//! with more than one monitor: it is only used when the system reports a single monitor (`SM_CMONITORS == 1`), and the engine switches
//! back to Desktop Duplication when another monitor appears.

use std::cell::Cell;
use std::ffi::c_void;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use crossbeam_channel::Receiver;
use windows::Win32::Foundation::{GetLastError, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{GetMonitorInfoW, HBRUSH, HMONITOR, MONITORINFO};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Magnification::{
    MAGIMAGEHEADER, MW_FILTERMODE_EXCLUDE, MagInitialize, MagSetImageScalingCallback, MagSetWindowFilterList, MagSetWindowSource, WC_MAGNIFIER,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetSystemMetrics, HCURSOR, HICON, RegisterClassExW, SM_CMONITORS, SW_HIDE, SWP_NOACTIVATE,
    SWP_NOZORDER, SetWindowPos, ShowWindow, WINDOW_EX_STYLE, WINDOW_STYLE, WNDCLASSEXW, WNDCLASS_STYLES, WS_CHILD, WS_EX_LAYERED, WS_VISIBLE,
};
use windows::core::{BOOL, GUID, PCWSTR, w};

use super::capture::{Dirty, MonError, Pumped, gap_left, input_desktop_is_ours};
use super::crossproc::{Refused, send_list};
use super::gpu::{Gpu, Source};
use super::rest::Pace;
use super::wgc::Exclusion;
use super::Cmd;

/// The least time between the starts of two captures with the Magnification API: at most 30 a second. A capture of a full 1920x1080
/// desktop takes longer than this on the test machine (see the module docs); the gap keeps a faster machine from spending a whole core
/// on back to back captures while the glass is in front.
const MIN_GAP: Duration = Duration::from_millis(33);
const BROKEN_FIRST: Duration = Duration::from_millis(100);
const BROKEN_MAX: Duration = Duration::from_secs(1);
/// How long the capture may stay broken (and the input desktop be the user's own) before its monitor's windows fall back.
const BROKEN_LIMIT: Duration = Duration::from_secs(10);

/// The pixel formats the scaling callback delivers. All are 32 bits per pixel with the bytes of a pixel in B, G, R order, which is the
/// layout the mirror texture (BGRA8) reads; the fourth byte (alpha or padding) is not used by the glass. The API does not promise one
/// format for ever: on the test machine it delivered `GUID_WICPixelFormat32bppRGBA` on 2026-12-18 (a red window read 00 00 FF FF) and
/// `GUID_WICPixelFormat32bppBGR` after Explorer restarted on 2026-12-20 (the magnifier then reported
/// 6FDDC324-4E03-4BFE-B185-3D77768DC90E and the capture fell back to Desktop Duplication with the exclusion flag, hiding the glass
/// windows from screen sharing again). `GUID_WICPixelFormat32bppBGRA` is accepted as well: it is the same bytes with alpha.
const FORMAT_RGBA: GUID = GUID::from_values(0xF5C7AD2D, 0x6A8D, 0x43DD, [0xA7, 0xA8, 0xA2, 0x99, 0x35, 0x26, 0x1A, 0xE9]);
const FORMAT_BGR: GUID = GUID::from_values(0x6FDDC324, 0x4E03, 0x4BFE, [0xB1, 0x85, 0x3D, 0x77, 0x76, 0x8D, 0xC9, 0x0E]);
const FORMAT_BGRA: GUID = GUID::from_values(0x6FDDC324, 0x4E03, 0x4BFE, [0xB1, 0x85, 0x3D, 0x77, 0x76, 0x8D, 0xC9, 0x0F]);

/// Whether `format` is one of the 32 bpp B, G, R formats the callback delivers (see the FORMAT_* constants).
fn pixel_format_ok(format: GUID) -> bool {
    format == FORMAT_RGBA || format == FORMAT_BGR || format == FORMAT_BGRA
}

/// Whether the system has a single monitor, which the Magnification capture is limited to.
fn single_monitor() -> bool {
    unsafe { GetSystemMetrics(SM_CMONITORS) == 1 }
}

/// Initializes the Magnification API once per process. The API's class and the reference to it stay for the life of the process (the
/// setting can be turned on and off any number of times).
fn init() -> Result<(), String> {
    static INIT: OnceLock<Result<(), String>> = OnceLock::new();
    INIT.get_or_init(|| {
        if unsafe { MagInitialize() }.as_bool() {
            Ok(())
        } else {
            Err(format!("MagInitialize failed (error {})", unsafe { GetLastError().0 }))
        }
    })
    .clone()
}

/// Whether the glass can be captured without hiding its windows from other captures: a single monitor and the Magnification API
/// initializes. (On Windows 11 24H2 a capture session does this without the API; see [`super::capture_mode`].)
pub(super) fn supported() -> bool {
    single_monitor() && init().is_ok()
}

/// The monitor's rectangle in desktop coordinates.
unsafe fn monitor_rect(hmon: isize) -> Option<RECT> {
    let mut mi = MONITORINFO { cbSize: size_of::<MONITORINFO>() as u32, ..Default::default() };
    GetMonitorInfoW(HMONITOR(hmon as *mut c_void), &mut mi).as_bool().then_some(mi.rcMonitor)
}

unsafe extern "system" fn host_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

/// What the scaling callback fills during one `MagSetWindowSource` call. The callback is a plain function pointer without user data;
/// it runs synchronously on this same thread, so a thread local pointer to the sink of the capture under way reaches it.
struct Sink {
    buf: Vec<u8>,
    w: u32,
    h: u32,
    got: bool,
    bad: Option<String>,
}

thread_local! {
    static SINK: Cell<*mut Sink> = const { Cell::new(std::ptr::null_mut()) };
}

impl Sink {
    unsafe fn take(&mut self, data: *mut c_void, hdr: &MAGIMAGEHEADER) -> Result<(), String> {
        if data.is_null() {
            return Err("the magnifier delivered no data".into());
        }
        if !pixel_format_ok(hdr.format) {
            return Err(format!("the magnifier delivered an unexpected pixel format ({:?})", hdr.format));
        }
        if hdr.width != self.w || hdr.height != self.h || hdr.stride != self.w * 4 {
            return Err(format!(
                "the magnifier delivered {}x{} (stride {}) instead of {}x{}",
                hdr.width, hdr.height, hdr.stride, self.w, self.h
            ));
        }
        // The callback's buffer `data` holds `cbSize` bytes and the pixels start `offset` bytes into it (32 on the test machine). The
        // buffer is not always mapped past `cbSize` (reading past it crashed the glass host when the allocation ended on a page
        // boundary), so nothing past it is ever read. `cbSize` is the image size (`stride * height`), so with an offset the last
        // `offset` bytes of the frame fall outside it; those pixels (8 of a 1920 wide last row) repeat the last pixel read instead.
        let bytes = self.w as usize * self.h as usize * 4;
        let off = hdr.offset as usize;
        let cb = hdr.cbSize;
        if off >= cb || (cb - off) > (1 << 30) {
            return Err(format!("the magnifier delivered an odd data window (offset {off}, size {cb})"));
        }
        let have = (cb - off).min(bytes);
        self.buf.resize(bytes, 0);
        let dst = self.buf.as_mut_ptr();
        std::ptr::copy_nonoverlapping((data as *const u8).add(off), dst, have);
        if have < bytes {
            let pixels = have / 4;
            let last = if pixels > 0 {
                let at = (pixels - 1) * 4;
                [*dst.add(at), *dst.add(at + 1), *dst.add(at + 2), *dst.add(at + 3)]
            } else {
                [0, 0, 0, 0]
            };
            let mut i = have;
            while i % 4 != 0 && i < bytes {
                *dst.add(i) = 0;
                i += 1;
            }
            while i + 4 <= bytes {
                std::ptr::copy_nonoverlapping(last.as_ptr(), dst.add(i), 4);
                i += 4;
            }
            while i < bytes {
                *dst.add(i) = 0;
                i += 1;
            }
        }
        self.got = true;
        Ok(())
    }
}

unsafe extern "system" fn scaling(
    _hwnd: HWND,
    srcdata: *mut c_void,
    srcheader: MAGIMAGEHEADER,
    _dstdata: *mut c_void,
    _dstheader: MAGIMAGEHEADER,
    _unclipped: RECT,
    _clipped: RECT,
    _dirty: windows::Win32::Graphics::Gdi::HRGN,
) -> BOOL {
    let ptr = SINK.with(|s| s.get());
    if ptr.is_null() {
        return BOOL(0);
    }
    let sink = &mut *ptr;
    match sink.take(srcdata, &srcheader) {
        Ok(()) => BOOL(1),
        Err(why) => {
            sink.bad = Some(why);
            BOOL(0)
        }
    }
}

/// The Magnification capture of one monitor (single monitor systems only).
pub(super) struct MagMonitor {
    /// The monitor in desktop coordinates.
    pub rect: RECT,
    pub mirror: Option<Source>,
    /// The mirror holds a picture of the desktop.
    pub has_image: bool,
    hmon: isize,
    /// The hidden host window and its `"Magnifier"` child.
    host: HWND,
    mag: HWND,
    w: u32,
    h: u32,
    /// The newest frame the callback filled (BGRA, `w * h * 4` bytes), and the frame last uploaded to the mirror. They trade places on
    /// every upload, so the two allocations are reused and a frame identical to the last one is not uploaded or drawn again.
    frame: Vec<u8>,
    last: Vec<u8>,
    gap: Duration,
    last_taken: Option<Instant>,
    retry_at: Instant,
    backoff: Duration,
    broken_since: Option<Instant>,
    last_error: String,
    /// The exclusion version last sent to the magnifier window.
    sent: Option<u64>,
    /// Windows of other processes the magnifier refused to leave out (see [`send_list`]).
    foreign_refused: Refused,
}

/// Drops the magnifier windows. `MagUninitialize` is not called: the API was initialized once for the process and the setting may be
/// turned on again.
impl Drop for MagMonitor {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.host);
        }
    }
}

impl MagMonitor {
    /// Makes the magnifier window for a monitor, `hmon`, and its mirror texture on the glass device. `Err` is the reason it cannot be had.
    pub(super) unsafe fn open(g: &Gpu, hmon: isize) -> Result<MagMonitor, String> {
        if !single_monitor() {
            return Err("the Magnification capture only works with a single monitor".into());
        }
        init()?;
        let rect = monitor_rect(hmon).ok_or("the monitor is gone")?;
        let (w, h) = ((rect.right - rect.left).max(0) as u32, (rect.bottom - rect.top).max(0) as u32);
        if w == 0 || h == 0 {
            return Err("the monitor has no size".into());
        }
        let mirror = Source::new(g, w, h, None).map_err(|e| format!("the mirror texture of {w}x{h} px could not be made: {e}"))?;
        let inst = GetModuleHandleW(None).map_err(|e| format!("the module handle: {e}"))?;
        let wc = WNDCLASSEXW {
            cbSize: size_of::<WNDCLASSEXW>() as u32,
            style: WNDCLASS_STYLES(0),
            lpfnWndProc: Some(host_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: HINSTANCE(inst.0),
            hIcon: HICON::default(),
            hCursor: HCURSOR::default(),
            hbrBackground: HBRUSH::default(),
            lpszMenuName: PCWSTR::null(),
            lpszClassName: w!("RustyFilesGlassMagnifierHost"),
            hIconSm: HICON::default(),
        };
        // (0: the class is already registered when the setting is turned off and on again)
        RegisterClassExW(&wc);
        let host = CreateWindowExW(
            WS_EX_LAYERED,
            w!("RustyFilesGlassMagnifierHost"),
            w!("RustyFilesGlassMagnifierHost"),
            WINDOW_STYLE(0),
            0,
            0,
            0,
            0,
            None,
            None,
            Some(HINSTANCE(inst.0)),
            None,
        )
        .map_err(|e| format!("the magnifier host window could not be made: {e}"))?;
        let mag = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            WC_MAGNIFIER,
            w!("RustyFilesGlassMagnifier"),
            WS_CHILD | WS_VISIBLE,
            0,
            0,
            0,
            0,
            Some(host),
            None,
            Some(HINSTANCE(inst.0)),
            None,
        )
        .map_err(|e| {
            let _ = DestroyWindow(host);
            format!("the magnifier window could not be made: {e}")
        })?;
        let _ = ShowWindow(host, SW_HIDE);
        if !MagSetImageScalingCallback(mag, Some(scaling)).as_bool() {
            let err = GetLastError().0;
            let _ = DestroyWindow(host);
            return Err(format!("MagSetImageScalingCallback was refused (error {err})"));
        }
        let m = MagMonitor {
            rect,
            mirror: Some(mirror),
            has_image: false,
            hmon,
            host,
            mag,
            w,
            h,
            frame: Vec::new(),
            last: Vec::new(),
            gap: MIN_GAP,
            last_taken: None,
            retry_at: Instant::now(),
            backoff: BROKEN_FIRST,
            broken_since: None,
            last_error: String::new(),
            sent: None,
            foreign_refused: Refused::default(),
        };
        if let Err(why) = m.place() {
            return Err(why);
        }
        Ok(m)
    }

    /// Sizes and places the magnifier child over the monitor's rectangle.
    unsafe fn place(&self) -> Result<(), String> {
        SetWindowPos(self.mag, None, self.rect.left, self.rect.top, self.w as i32, self.h as i32, SWP_NOZORDER | SWP_NOACTIVATE)
            .map_err(|e| format!("the magnifier window could not be placed: {e}"))
    }

    pub(super) fn set_pace(&mut self, pace: Pace) -> bool {
        let gap = match pace {
            Pace::Full => MIN_GAP,
            Pace::Slow => super::rest::gap_for(super::rest::behind_fps()).max(MIN_GAP),
        };
        let changed = gap != self.gap;
        self.gap = gap;
        changed
    }

    /// For Desktop Duplication and the Magnification capture: how long the next picture is left alone (the gap between two takes, or the
    /// retry of a failed one), so a loop that has nothing else to do waits exactly that.
    pub(super) fn throttled_for(&self, now: Instant) -> Option<Duration> {
        let retry = (now < self.retry_at).then(|| self.retry_at - now);
        match (retry, gap_left(self.last_taken, self.gap, now)) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        }
    }

    /// The monitor is used again after a pause: the next capture is taken and drawn from even if the desktop did not change meanwhile.
    pub(super) fn resume(&mut self) {
        self.has_image = false;
        self.last_taken = None;
        self.retry_at = Instant::now();
        self.backoff = BROKEN_FIRST;
        self.broken_since = None;
    }

    /// Sends the exclusion list when it is not the one the magnifier has. The windows of other processes are tried with the same
    /// fallbacks a capture session uses (`crossproc::send_list`); a monitor that cannot be told the list fails rather than bend its
    /// own windows.
    unsafe fn sync_exclusion(&mut self, ex: &Exclusion) -> Result<(), MonError> {
        if self.sent == Some(ex.version()) {
            return Ok(());
        }
        let mag = self.mag;
        let sent = send_list(&mut self.foreign_refused, ex.has_foreign(), ex.has_menus(), |with| {
            let mut list: Vec<HWND> = ex
                .list_for(with)
                .into_iter()
                .filter(|&h| h != 0)
                .map(|h| HWND(h as *mut c_void))
                .filter(|&w| is_window_handle(w))
                .collect();
            let count = list.len();
            let ptr = if list.is_empty() { std::ptr::null_mut() } else { list.as_mut_ptr() };
            if MagSetWindowFilterList(mag, MW_FILTERMODE_EXCLUDE, count as i32, ptr).as_bool() {
                Ok(count)
            } else {
                Err(format!("MagSetWindowFilterList failed (error {})", GetLastError().0))
            }
        });
        match sent {
            Ok(n) => {
                log::debug!("glass: magnifier exclusion list of {n} windows sent");
                if self.sent.is_some() {
                    // (a picture made with the old list may hold a window that is left out now: wait for one made with this list, as a
                    // session does)
                    self.has_image = false;
                }
                self.sent = Some(ex.version());
                Ok(())
            }
            Err(why) => Err(MonError::Backend(format!("the magnifier refused its window exclusion list: {why}"))),
        }
    }

    /// A capture failed: keep the picture, arrange the retry, give up after [`BROKEN_LIMIT`] unless the input desktop is not the user's
    /// (the lock screen or a UAC prompt in front: a pause, not a failure).
    fn broken(&mut self, why: String) -> Result<Pumped, MonError> {
        let now = Instant::now();
        self.last_error = why;
        self.last_taken = None;
        if !input_desktop_is_ours() {
            self.broken_since = None;
            self.retry_at = now + BROKEN_MAX;
            return Ok(Pumped::NoWait);
        }
        if self.broken_since.is_none() {
            log::warn!("glass: the Magnification capture failed ({}); trying again", self.last_error);
            self.broken_since = Some(now);
        }
        let since = self.broken_since.unwrap_or(now);
        if now.duration_since(since) > BROKEN_LIMIT {
            return Err(MonError::Backend(format!(
                "the Magnification capture stayed unavailable for {} s: {}",
                BROKEN_LIMIT.as_secs(),
                self.last_error
            )));
        }
        self.retry_at = now + self.backoff;
        self.backoff = (self.backoff * 2).min(BROKEN_MAX);
        Ok(Pumped::NoWait)
    }

    /// Takes one picture of the monitor through the magnifier (waiting nothing: `MagSetWindowSource` is synchronous and takes the
    /// picture right away, which is what the engine's frame wait pays for) and refreshes the mirror when it changed.
    ///
    /// `cmds` is the engine's command queue: a command waiting in it ends this turn without a capture, so the engine reads it and
    /// sends the next exclusion list or window before a picture is taken. The wait is never shared (`wake` is `None`).
    pub(super) unsafe fn pump(
        &mut self,
        g: &Gpu,
        _timeout_ms: u32,
        ex: &Exclusion,
        cmds: Option<&Receiver<Cmd>>,
        _also: &[Receiver<()>],
    ) -> Result<Pumped, MonError> {
        if cmds.is_some_and(|c| !c.is_empty()) {
            return Ok(Pumped::NoWait);
        }
        if !single_monitor() {
            return Err(MonError::Backend("a second monitor is attached: the Magnification capture stops".into()));
        }
        // the monitor may have moved or changed resolution: refresh its rectangle and keep the magnifier and mirror the same size
        if let Some(r) = monitor_rect(self.hmon) {
            let (w, h) = (r.right - r.left, r.bottom - r.top);
            if w > 0 && h > 0 && (r != self.rect || w as u32 != self.w || h as u32 != self.h) {
                if w as u32 != self.w || h as u32 != self.h {
                    match Source::new(g, w as u32, h as u32, None) {
                        Ok(s) => {
                            self.mirror = Some(s);
                            self.w = w as u32;
                            self.h = h as u32;
                            self.has_image = false;
                            self.last = Vec::new();
                            self.frame = Vec::new();
                        }
                        Err(e) => return Err(MonError::Backend(format!("the mirror texture of {w}x{h} px could not be made: {e}"))),
                    }
                }
                self.rect = r;
                if let Err(why) = self.place() {
                    return Err(MonError::Backend(why));
                }
                // (the list is sent again after a size change: whether the magnifier keeps it through a resize is not documented)
                self.sent = None;
            }
        }
        self.sync_exclusion(ex)?;
        let now = Instant::now();
        if self.throttled_for(now).is_some() {
            return Ok(Pumped::NoWait);
        }
        let t0 = Instant::now();
        self.last_taken = Some(t0);
        let (w, h) = (self.w, self.h);
        let rect = self.rect;
        let mut sink = Sink { buf: std::mem::take(&mut self.frame), w, h, got: false, bad: None };
        SINK.with(|s| s.set(&mut sink as *mut Sink));
        let ok = MagSetWindowSource(self.mag, rect).as_bool();
        let err = if ok { 0 } else { GetLastError().0 };
        SINK.with(|s| s.set(std::ptr::null_mut()));
        self.frame = std::mem::take(&mut sink.buf);
        let failed = sink
            .bad
            .take()
            .or_else(|| (!ok).then(|| format!("MagSetWindowSource failed (error {err})")))
            .or_else(|| (!sink.got).then(|| "the magnifier callback delivered no frame".to_string()));
        if let Some(why) = failed {
            return self.broken(why);
        }
        self.broken_since = None;
        self.backoff = BROKEN_FIRST;
        let len = w as usize * h as usize * 4;
        if self.frame.len() < len {
            return self.broken(format!("the magnifier delivered {} bytes instead of {len}", self.frame.len()));
        }
        let changed = !self.has_image || self.frame[..len] != self.last[..len];
        if changed {
            let Some(m) = self.mirror.as_ref() else { return self.broken("the mirror texture is gone".into()) };
            g.ctx.UpdateSubresource(&m.tex, 0, None, self.frame.as_ptr() as *const c_void, w * 4, 0);
            std::mem::swap(&mut self.frame, &mut self.last);
            self.has_image = true;
        }
        Ok(Pumped::Waited { frame: true, image: changed, dirty: if changed { Dirty::All } else { Dirty::none() } })
    }
}

/// `IsWindow` for a handle from the exclusion list (a dead handle is left out: there is nothing to leave out of a picture).
unsafe fn is_window_handle(h: HWND) -> bool {
    windows::Win32::UI::WindowsAndMessaging::IsWindow(Some(h)).as_bool()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_the_32bpp_bgr_formats_the_magnifier_delivers() {
        assert!(pixel_format_ok(FORMAT_RGBA), "GUID_WICPixelFormat32bppRGBA (seen 2026-12-18)");
        assert!(pixel_format_ok(FORMAT_BGR), "GUID_WICPixelFormat32bppBGR (seen after an Explorer restart on 2026-12-20)");
        assert!(pixel_format_ok(FORMAT_BGRA), "GUID_WICPixelFormat32bppBGRA");
        // 24 bpp BGR (no fourth byte) and 32 bpp RGB (R, G, B order) are not the layout the mirror reads.
        assert!(!pixel_format_ok(GUID::from_values(0x6FDDC324, 0x4E03, 0x4BFE, [0xB1, 0x85, 0x3D, 0x77, 0x76, 0x8D, 0xC9, 0x0C])), "GUID_WICPixelFormat24bppBGR");
        assert!(!pixel_format_ok(GUID::from_values(0xD98C6B95, 0x3EFE, 0x47D6, [0xBB, 0x25, 0xEB, 0x17, 0x48, 0xAB, 0x0C, 0xF1])), "GUID_WICPixelFormat32bppRGB");
        assert!(!pixel_format_ok(GUID::zeroed()), "GUID_NULL");
    }
}
