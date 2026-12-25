//! Capture one full display in memory, excluding TalkMate's own windows.
//!
//! macOS and Windows only, as the `image` crate is. `capture` waits for the
//! system, so call it from a blocking worker, never from the main thread.

use image::RgbaImage;

#[cfg(target_os = "macos")]
#[path = "capture/macos.rs"]
mod native;
#[cfg(windows)]
#[path = "capture/windows.rs"]
mod native;

/// A display as Tauri measures it: where it is and how large, in physical
/// pixels, and on macOS how many of them make one point.
struct Display {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    #[cfg(target_os = "macos")]
    scale: f64,
}

/// Whether TalkMate may take pictures of the screen. On macOS this asks for
/// Screen Recording the first time, and is true only once the person has
/// allowed it, which can need TalkMate to open again. Always true on Windows.
pub(super) fn permission() -> bool {
    native::permission()
}

pub(super) fn capture(monitor: &tauri::Monitor) -> Result<RgbaImage, String> {
    let display = Display {
        x: monitor.position().x,
        y: monitor.position().y,
        width: monitor.size().width,
        height: monitor.size().height,
        #[cfg(target_os = "macos")]
        scale: monitor.scale_factor(),
    };
    if display.width == 0 || display.height == 0 {
        return Err("The display has no size".into());
    }
    native::capture(&display)
}
