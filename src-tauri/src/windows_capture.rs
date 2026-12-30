//! GDI resources shared by display capture and window text recognition.

use windows::Win32::Graphics::Gdi::{
    CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDIBits, ReleaseDC,
    SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBITMAP, HDC, HGDIOBJ,
};

/// Read top-down opaque BGRA pixels from a finished drawing.
pub(crate) unsafe fn read_pixels(
    canvas: &Canvas,
    screen: HDC,
    out_width: i32,
    out_height: i32,
) -> Option<Vec<u8>> {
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
    // Windows leaves alpha empty: every pixel is opaque.
    for alpha in pixels.iter_mut().skip(3).step_by(4) {
        *alpha = u8::MAX;
    }
    Some(pixels)
}

/// The screen's drawing context, given back when dropped.
pub(crate) struct Dc(pub(crate) HDC);

impl Drop for Dc {
    fn drop(&mut self) {
        unsafe { ReleaseDC(None, self.0) };
    }
}

/// A picture in memory to draw into, deleted when dropped.
pub(crate) struct Canvas {
    pub(crate) dc: HDC,
    bitmap: HBITMAP,
    previous: HGDIOBJ,
}

impl Canvas {
    pub(crate) unsafe fn new(screen: HDC, width: i32, height: i32) -> Option<Self> {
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
