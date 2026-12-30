//! Screen text on Windows: a picture of one window, read with Windows' own
//! text recognition. The picture is the window's own drawing, never what
//! covers it or the desktop around it, and it lives in memory only while it
//! is read.

use windows::Graphics::Imaging::{BitmapPixelFormat, SoftwareBitmap};
use windows::Media::Ocr::OcrEngine;
use windows::Storage::Streams::DataWriter;
use windows::Win32::Foundation::{HWND, RECT};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC, GetDIBits,
    ReleaseDC, SelectObject, SetStretchBltMode, StretchBlt, BITMAPINFO, BITMAPINFOHEADER, BI_RGB,
    DIB_RGB_COLORS, HALFTONE, HBITMAP, HDC, HGDIOBJ, SRCCOPY,
};
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::UI::WindowsAndMessaging::{GetWindowRect, IsIconic};

use super::super::super::window_text::{encode_window_png, Picture, MODEL_IMAGE_MAX_SIDE};
use super::in_front;

/// Asks the window to draw all of itself, as DirectX and browser windows
/// draw too (`PW_RENDERFULLCONTENT`).
const FULL_CONTENT: PRINT_WINDOW_FLAGS = PRINT_WINDOW_FLAGS(2);
/// The largest side of a window taken whole.
const SIDE_LIMIT: i32 = 16_384;

/// The lines of text `window` shows, top to bottom, and an optional in-memory
/// PNG data URI when the caller asked for visual context. None when the window
/// is no longer in front, or when its picture cannot be read in time.
pub(super) fn read(
    window: HWND,
    picture: &Picture,
    same_focus: impl Fn() -> bool,
) -> Option<(Vec<String>, Option<String>)> {
    let engine = if picture.wants_ocr() {
        OcrEngine::TryCreateFromUserProfileLanguages().ok()
    } else {
        None
    };
    if picture.wants_ocr() && engine.is_none() && !picture.wants_image() {
        return None;
    }
    let largest = if engine.is_some() {
        OcrEngine::MaxImageDimension().ok()?.max(1) as i32
    } else {
        MODEL_IMAGE_MAX_SIDE as i32
    };
    let (pixels, width, height) = unsafe {
        take(window, largest, || {
            picture.wanted() && in_front(window) && same_focus()
        })?
    };
    // The window, field and page must not have changed while it was drawn.
    if !picture.wanted() || !in_front(window) || !same_focus() {
        return None;
    }
    let image = if picture.wants_image() {
        let mut rgb = Vec::with_capacity(width as usize * height as usize * 3);
        for bgra in pixels.chunks_exact(4) {
            rgb.push(bgra[2]);
            rgb.push(bgra[1]);
            rgb.push(bgra[0]);
        }
        encode_window_png(rgb, width as u32, height as u32)
    } else {
        None
    };
    let lines = match engine {
        Some(engine) => recognize(engine, pixels, width, height).unwrap_or_default(),
        None => Vec::new(),
    };
    if lines.is_empty() && image.is_none() {
        return None;
    }
    Some((lines, image))
}

fn recognize(engine: OcrEngine, pixels: Vec<u8>, width: i32, height: i32) -> Option<Vec<String>> {
    let writer = DataWriter::new().ok()?;
    writer.WriteBytes(&pixels).ok()?;
    drop(pixels);
    let bitmap = SoftwareBitmap::CreateCopyFromBuffer(
        &writer.DetachBuffer().ok()?,
        BitmapPixelFormat::Bgra8,
        width,
        height,
    )
    .ok()?;
    let result = engine.RecognizeAsync(&bitmap).ok()?.join().ok()?;
    let lines = result.Lines().ok()?;
    Some(
        lines
            .into_iter()
            .filter_map(|line| line.Text().ok())
            .map(|line| line.to_string())
            .collect(),
    )
}

/// The window's pixels, blue-green-red-alpha, top row first, no side longer
/// than `largest`.
unsafe fn take(
    window: HWND,
    largest: i32,
    can_capture: impl Fn() -> bool,
) -> Option<(Vec<u8>, i32, i32)> {
    // Some classic controls draw a black image with FULL_CONTENT. Check
    // the field again before asking for the normal drawing as a fallback.
    if !can_capture() {
        return None;
    }
    draw(window, largest, FULL_CONTENT)
        .filter(|(pixels, _, _)| pixels.chunks_exact(4).any(|pixel| pixel[..3] != [0; 3]))
        .or_else(|| {
            if !can_capture() {
                return None;
            }
            draw(window, largest, PRINT_WINDOW_FLAGS(0))
        })
}

unsafe fn draw(
    window: HWND,
    largest: i32,
    flags: PRINT_WINDOW_FLAGS,
) -> Option<(Vec<u8>, i32, i32)> {
    if IsIconic(window).as_bool() {
        return None;
    }
    let mut frame = RECT::default();
    GetWindowRect(window, &mut frame).ok()?;
    let (width, height) = (frame.right - frame.left, frame.bottom - frame.top);
    if !(8..=SIDE_LIMIT).contains(&width) || !(8..=SIDE_LIMIT).contains(&height) {
        return None;
    }
    let scale = (largest as f64 / width.max(height) as f64).min(1.0);
    let (out_width, out_height) = (
        ((width as f64 * scale) as i32).max(1),
        ((height as f64 * scale) as i32).max(1),
    );

    let screen = Dc(GetDC(None));
    let drawn = Canvas::new(screen.0, width, height)?;
    if !PrintWindow(window, drawn.dc, flags).as_bool() {
        return None;
    }
    let scaled;
    let canvas = if scale < 1.0 {
        scaled = Canvas::new(screen.0, out_width, out_height)?;
        SetStretchBltMode(scaled.dc, HALFTONE);
        StretchBlt(
            scaled.dc,
            0,
            0,
            out_width,
            out_height,
            Some(drawn.dc),
            0,
            0,
            width,
            height,
            SRCCOPY,
        )
        .ok()
        .ok()?;
        &scaled
    } else {
        &drawn
    };
    read_pixels(canvas, screen.0, out_width, out_height)
}

unsafe fn read_pixels(
    canvas: &Canvas,
    screen: HDC,
    out_width: i32,
    out_height: i32,
) -> Option<(Vec<u8>, i32, i32)> {
    let mut info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: out_width,
            // Negative: the top row first.
            biHeight: -out_height,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut pixels = vec![0u8; out_width as usize * out_height as usize * 4];
    // A bitmap is read only once no drawing context holds it.
    SelectObject(canvas.dc, canvas.previous);
    let rows = GetDIBits(
        screen,
        canvas.bitmap,
        0,
        out_height as u32,
        Some(pixels.as_mut_ptr().cast()),
        &mut info,
        DIB_RGB_COLORS,
    );
    if rows != out_height {
        return None;
    }
    // A window's drawing leaves alpha empty: every pixel is opaque.
    for alpha in pixels.iter_mut().skip(3).step_by(4) {
        *alpha = u8::MAX;
    }
    Some((pixels, out_width, out_height))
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

/// Draw a synthetic chat in our own offscreen window and read it through
/// PrintWindow and Windows OCR. No user windows or files are involved.
#[test]
#[ignore = "requires an installed English Windows OCR language pack"]
fn reads_synthetic_chat_in_memory() {
    use windows::Win32::Foundation::{LPARAM, WPARAM};
    use windows::Win32::Graphics::Gdi::CreateFontW;
    use windows::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DestroyWindow, SendMessageW, WM_SETFONT, WS_EX_NOACTIVATE,
        WS_EX_TOOLWINDOW, WS_POPUP, WS_VISIBLE,
    };
    let (width, height) = (620, 96);
    let (pixels, w, h) = unsafe {
        let window = CreateWindowExW(
            WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
            windows::core::w!("BUTTON"),
            windows::core::w!("Hi Priyanka Sharma"),
            WS_POPUP | WS_VISIBLE,
            -30000,
            -30000,
            width,
            height,
            None,
            None,
            None,
            None,
        )
        .unwrap();
        let font = CreateFontW(
            -42,
            0,
            0,
            0,
            400,
            0,
            0,
            0,
            Default::default(),
            Default::default(),
            Default::default(),
            Default::default(),
            0,
            windows::core::w!("Segoe UI"),
        );
        assert!(!font.is_invalid());
        SendMessageW(
            window,
            WM_SETFONT,
            Some(WPARAM(font.0 as usize)),
            Some(LPARAM(1)),
        );
        let result = take(window, 1024, || true);
        DestroyWindow(window).unwrap();
        let _ = DeleteObject(font.into());
        result.unwrap()
    };
    let engine = OcrEngine::TryCreateFromUserProfileLanguages().unwrap();
    let lines = recognize(engine, pixels, w, h).unwrap();
    let terms = talkmate_core::vocabulary::screen::context_terms("", &lines.join("\n"), &[]);
    assert!(
        terms.iter().any(|term| term.text == "Priyanka"),
        "{lines:?}"
    );
}
