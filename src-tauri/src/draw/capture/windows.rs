//! Draw's picture of a display on Windows: a copy of the desktop as Windows
//! shows it. Windows leaves out any window marked "exclude from capture",
//! as Draw's own windows are. TalkMate's other windows, the bar among them,
//! get that mark for the moment the picture is taken.
//!
//! TalkMate measures in physical pixels on every display (per-monitor DPI
//! aware), so Tauri's measures and Windows' are the same here.

use std::ffi::c_void;
use std::sync::Mutex;

use image::RgbaImage;
use windows::core::{BOOL, HRESULT};
use windows::Win32::Foundation::{HWND, LPARAM, RECT};
use windows::Win32::Graphics::Gdi::{
    BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC, GetDIBits,
    ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS,
    HBITMAP, HDC, HGDIOBJ, SRCCOPY,
};
use windows::Win32::UI::WindowsAndMessaging::{
    EnumWindows, GetWindowDisplayAffinity, GetWindowRect, GetWindowThreadProcessId, IsIconic,
    IsWindowVisible, SetWindowDisplayAffinity, WDA_EXCLUDEFROMCAPTURE, WINDOW_DISPLAY_AFFINITY,
};

use super::Display;

// The window manager's own calls, which the `windows` features in use do
// not cover.
windows::core::link!("dwmapi.dll" "system" fn DwmFlush() -> HRESULT);
windows::core::link!("dwmapi.dll" "system" fn DwmGetWindowAttribute(window: HWND, attribute: u32, value: *mut c_void, size: u32) -> HRESULT);

/// `DWMWA_EXTENDED_FRAME_BOUNDS`: the frame a window shows, without the
/// unseen border it is resized by.
const SHOWN_FRAME: u32 = 9;
/// The largest side of a display taken whole.
const SIDE_LIMIT: u32 = 32_767;

/// One picture at a time: two at once would undo each other's marks on
/// TalkMate's windows.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

pub(super) fn permission() -> bool {
    true
}

pub(super) fn capture(display: &Display) -> Result<RgbaImage, String> {
    if display.width > SIDE_LIMIT || display.height > SIDE_LIMIT {
        return Err("The display is too large".into());
    }
    let (width, height) = (display.width as i32, display.height as i32);
    let bounds = RECT {
        left: display.x,
        top: display.y,
        right: display.x + width,
        bottom: display.y + height,
    };
    let _one = ONE_AT_A_TIME
        .lock()
        .unwrap_or_else(|held| held.into_inner());
    let mut scan = Scan {
        process: std::process::id(),
        display: bounds,
        ours: Vec::new(),
    };
    unsafe {
        let _ = EnumWindows(Some(visit), LPARAM(&mut scan as *mut Scan as isize));
    }
    unsafe {
        let _hidden = Hidden::new(&scan.ours);
        grab(bounds, width, height)
    }
}

struct Scan {
    process: u32,
    display: RECT,
    ours: Vec<HWND>,
}

unsafe extern "system" fn visit(window: HWND, scan: LPARAM) -> BOOL {
    let scan = &mut *(scan.0 as *mut Scan);
    scan.see(window);
    // Every window is seen: stopping early would read as a failure.
    BOOL(1)
}

impl Scan {
    unsafe fn see(&mut self, window: HWND) {
        if !IsWindowVisible(window).as_bool() || IsIconic(window).as_bool() {
            return;
        }
        let mut process = 0u32;
        GetWindowThreadProcessId(window, Some(&mut process));
        if process == self.process
            && shown_frame(window).is_some_and(|frame| overlap(&frame, &self.display))
        {
            self.ours.push(window);
        }
    }
}

/// The frame `window` shows, in physical pixels. None when it has no size.
unsafe fn shown_frame(window: HWND) -> Option<RECT> {
    let mut frame = RECT::default();
    let shown = DwmGetWindowAttribute(
        window,
        SHOWN_FRAME,
        (&mut frame as *mut RECT).cast(),
        size_of::<RECT>() as u32,
    );
    if shown.is_err() {
        GetWindowRect(window, &mut frame).ok()?;
    }
    (frame.right > frame.left && frame.bottom > frame.top).then_some(frame)
}

fn overlap(a: &RECT, b: &RECT) -> bool {
    a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom
}

/// TalkMate's windows that are left out of pictures only while this lives.
/// A window that was left out already stays so.
struct Hidden(Vec<(HWND, WINDOW_DISPLAY_AFFINITY)>);

impl Hidden {
    unsafe fn new(windows: &[HWND]) -> Self {
        let mut changed = Vec::new();
        for &window in windows {
            let mut before = 0u32;
            if GetWindowDisplayAffinity(window, &mut before).is_err()
                || before == WDA_EXCLUDEFROMCAPTURE.0
            {
                continue;
            }
            if SetWindowDisplayAffinity(window, WDA_EXCLUDEFROMCAPTURE).is_ok() {
                changed.push((window, WINDOW_DISPLAY_AFFINITY(before)));
            }
        }
        if !changed.is_empty() {
            // Windows applies the mark when it next draws the desktop. Two
            // draws: the first may have begun before the mark was set.
            let _ = DwmFlush();
            let _ = DwmFlush();
        }
        Self(changed)
    }
}

impl Drop for Hidden {
    fn drop(&mut self) {
        for &(window, before) in &self.0 {
            unsafe {
                let _ = SetWindowDisplayAffinity(window, before);
            }
        }
    }
}

/// The desktop inside `bounds`, as red, green, blue and alpha, top row first.
unsafe fn grab(bounds: RECT, width: i32, height: i32) -> Result<RgbaImage, String> {
    let failed = || "Windows did not take the picture".to_string();
    let screen = Dc(GetDC(None));
    if screen.0.is_invalid() {
        return Err(failed());
    }
    let canvas = Canvas::new(screen.0, width, height).ok_or_else(failed)?;
    BitBlt(
        canvas.dc,
        0,
        0,
        width,
        height,
        Some(screen.0),
        bounds.left,
        bounds.top,
        SRCCOPY | CAPTUREBLT,
    )
    .map_err(|_| failed())?;

    let mut info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            // Negative: the top row first.
            biHeight: -height,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut pixels = vec![0u8; width as usize * height as usize * 4];
    // A bitmap is read only once no drawing context holds it.
    SelectObject(canvas.dc, canvas.previous);
    let rows = GetDIBits(
        screen.0,
        canvas.bitmap,
        0,
        height as u32,
        Some(pixels.as_mut_ptr().cast()),
        &mut info,
        DIB_RGB_COLORS,
    );
    if rows != height {
        return Err(failed());
    }
    // Windows gives blue first and leaves alpha empty.
    for pixel in pixels.as_chunks_mut::<4>().0 {
        pixel.swap(0, 2);
        pixel[3] = u8::MAX;
    }
    RgbaImage::from_raw(width as u32, height as u32, pixels).ok_or_else(failed)
}

/// The screen's drawing context, given back when dropped.
struct Dc(HDC);

impl Drop for Dc {
    fn drop(&mut self) {
        unsafe { ReleaseDC(None, self.0) };
    }
}

/// A picture in memory to draw into, deleted when dropped.
struct Canvas {
    dc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
}

impl Canvas {
    unsafe fn new(screen: HDC, width: i32, height: i32) -> Option<Self> {
        let dc = CreateCompatibleDC(Some(screen));
        if dc.is_invalid() {
            return None;
        }
        let bitmap = CreateCompatibleBitmap(screen, width, height);
        if bitmap.is_invalid() {
            let _ = DeleteDC(dc);
            return None;
        }
        let previous = SelectObject(dc, bitmap.into());
        Some(Self {
            dc,
            bitmap,
            previous,
        })
    }
}

impl Drop for Canvas {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.dc, self.previous);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.dc);
        }
    }
}
