//! Draw's picture of a display on macOS, taken with ScreenCaptureKit with
//! every TalkMate window left out.

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use image::RgbaImage;
use objc2::rc::{autoreleasepool, Retained};
use objc2::AnyThread;
use objc2_core_foundation::{CFRetained, CFString, CGPoint, CGRect, CGSize};
use objc2_core_graphics::CGImage;
use objc2_foundation::{NSArray, NSError};
use objc2_screen_capture_kit::{
    SCContentFilter, SCDisplay, SCRunningApplication, SCScreenshotManager, SCShareableContent,
    SCStreamConfiguration,
};

use super::Display;

/// How long to wait for the list of displays and apps.
const CONTENT_WAIT: Duration = Duration::from_secs(3);
/// How long to wait for the picture.
const PICTURE_WAIT: Duration = Duration::from_secs(5);
/// How far, in points, a display's frame may be from Tauri's rounded
/// measures and still be the same display.
const SAME_DISPLAY: f64 = 4.0;

/// `kCGImageAlphaNoneSkipLast`: red, green, blue, then an unused byte.
const RED_GREEN_BLUE_SKIP: u32 = 5;
/// `kCGBlendModeCopy`.
const COPY: i32 = 17;
/// `kCGInterpolationNone`.
const NO_SMOOTHING: i32 = 1;

#[link(name = "CoreGraphics", kind = "framework")]
#[allow(non_upper_case_globals)]
extern "C" {
    /// Whether TalkMate may record the screen. It never asks.
    fn CGPreflightScreenCaptureAccess() -> bool;
    /// Asks for Screen Recording the first time, and says whether TalkMate
    /// has it now.
    fn CGRequestScreenCaptureAccess() -> bool;

    static kCGColorSpaceSRGB: &'static CFString;
    fn CGColorSpaceCreateWithName(name: &CFString) -> *mut c_void;
    fn CGColorSpaceRelease(space: *mut c_void);
    fn CGBitmapContextCreate(
        data: *mut c_void,
        width: usize,
        height: usize,
        bits_per_component: usize,
        bytes_per_row: usize,
        space: *mut c_void,
        bitmap_info: u32,
    ) -> *mut c_void;
    fn CGContextSetBlendMode(context: *mut c_void, mode: i32);
    fn CGContextSetInterpolationQuality(context: *mut c_void, quality: i32);
    fn CGContextDrawImage(context: *mut c_void, rect: CGRect, image: &CGImage);
    fn CGContextRelease(context: *mut c_void);
}

/// Hands a value from a completion handler to the thread that waits for it.
struct Sent<T>(T);
// SAFETY: the value is only moved to the waiting thread, never shared.
unsafe impl Send for Sent<Retained<SCShareableContent>> {}
unsafe impl Send for Sent<CFRetained<CGImage>> {}

pub(super) fn permission() -> bool {
    unsafe { CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() }
}

pub(super) fn capture(display: &Display) -> Result<RgbaImage, String> {
    // Never asks here: `permission` does, when Draw is turned on.
    if !unsafe { CGPreflightScreenCaptureAccess() } {
        return Err("TalkMate is not allowed to record the screen".into());
    }
    autoreleasepool(|_| {
        let content = shareable_content()?;
        let screen = find_display(&content, display)?;
        let picture = take(&content, &screen, display.scale)?;
        pixels(&picture)
    })
}

fn shareable_content() -> Result<Retained<SCShareableContent>, String> {
    let (sender, receiver) = mpsc::sync_channel(1);
    let handler = RcBlock::new(
        move |content: *mut SCShareableContent, _error: *mut NSError| {
            let content = unsafe { Retained::retain(content) };
            let _ = sender.try_send(content.map(Sent));
        },
    );
    unsafe {
        SCShareableContent::getShareableContentExcludingDesktopWindows_onScreenWindowsOnly_completionHandler(
            true, true, &handler,
        );
    }
    receiver
        .recv_timeout(CONTENT_WAIT)
        .ok()
        .flatten()
        .map(|sent| sent.0)
        .ok_or_else(|| "macOS did not list the displays".to_string())
}

/// The ScreenCaptureKit display that is Tauri's `display`. Tauri gives
/// pixels, which are the display's points times its own scale.
fn find_display(
    content: &SCShareableContent,
    display: &Display,
) -> Result<Retained<SCDisplay>, String> {
    let scale = if display.scale.is_finite() && display.scale > 0.0 {
        display.scale
    } else {
        1.0
    };
    let wanted = [
        f64::from(display.x) / scale,
        f64::from(display.y) / scale,
        f64::from(display.width) / scale,
        f64::from(display.height) / scale,
    ];
    unsafe { content.displays() }
        .iter()
        .map(|screen| {
            let frame = unsafe { screen.frame() };
            let found = [
                frame.origin.x,
                frame.origin.y,
                frame.size.width,
                frame.size.height,
            ];
            let apart = wanted
                .iter()
                .zip(found)
                .map(|(wanted, found)| (wanted - found).abs())
                .fold(0.0, f64::max);
            (apart, screen)
        })
        .min_by(|a, b| a.0.total_cmp(&b.0))
        .filter(|(apart, _)| *apart <= SAME_DISPLAY)
        .map(|(_, screen)| screen)
        .ok_or_else(|| "macOS no longer has that display".to_string())
}

/// A picture of `screen` at its full pixel size, without the pointer and
/// without any TalkMate window.
fn take(
    content: &SCShareableContent,
    screen: &SCDisplay,
    tauri_scale: f64,
) -> Result<CFRetained<CGImage>, String> {
    let own = std::process::id() as i32;
    let ours: Vec<Retained<SCRunningApplication>> = unsafe { content.applications() }
        .iter()
        .filter(|app| unsafe { app.processID() } == own)
        .collect();
    let filter = unsafe {
        SCContentFilter::initWithDisplay_excludingApplications_exceptingWindows(
            SCContentFilter::alloc(),
            screen,
            &NSArray::from_retained_slice(&ours),
            &NSArray::new(),
        )
    };
    let frame = unsafe { screen.frame() };
    let mut scale = f64::from(unsafe { filter.pointPixelScale() });
    if !scale.is_finite() || scale < 1.0 {
        scale = if tauri_scale.is_finite() {
            tauri_scale.max(1.0)
        } else {
            1.0
        };
    }
    let configuration = unsafe { SCStreamConfiguration::new() };
    unsafe {
        configuration.setWidth((frame.size.width * scale).round().max(1.0) as usize);
        configuration.setHeight((frame.size.height * scale).round().max(1.0) as usize);
        configuration.setShowsCursor(false);
        // Colors as a PNG without a profile shows them.
        configuration.setColorSpaceName(kCGColorSpaceSRGB);
    }
    let (sender, receiver) = mpsc::sync_channel(1);
    let handler = RcBlock::new(move |image: *mut CGImage, _error: *mut NSError| {
        let image = NonNull::new(image).map(|image| unsafe { CFRetained::retain(image) });
        let _ = sender.try_send(image.map(Sent));
    });
    unsafe {
        SCScreenshotManager::captureImageWithFilter_configuration_completionHandler(
            &filter,
            &configuration,
            Some(&handler),
        );
    }
    receiver
        .recv_timeout(PICTURE_WAIT)
        .ok()
        .flatten()
        .map(|sent| sent.0)
        .ok_or_else(|| "macOS did not take the picture".to_string())
}

/// The picture's pixels as red, green, blue and alpha in sRGB, top row
/// first. Drawing it gives those whatever layout the system used.
fn pixels(picture: &CGImage) -> Result<RgbaImage, String> {
    let width = CGImage::width(Some(picture));
    let height = CGImage::height(Some(picture));
    let (Ok(wide), Ok(high)) = (u32::try_from(width), u32::try_from(height)) else {
        return Err("The picture is too large".into());
    };
    if wide == 0 || high == 0 {
        return Err("The picture is empty".into());
    }
    let mut bytes = vec![0u8; width * height * 4];
    unsafe {
        let space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if space.is_null() {
            return Err("The picture could not be read".into());
        }
        let context = CGBitmapContextCreate(
            bytes.as_mut_ptr().cast(),
            width,
            height,
            8,
            width * 4,
            space,
            RED_GREEN_BLUE_SKIP,
        );
        CGColorSpaceRelease(space);
        if context.is_null() {
            return Err("The picture could not be read".into());
        }
        CGContextSetBlendMode(context, COPY);
        CGContextSetInterpolationQuality(context, NO_SMOOTHING);
        let whole = CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize {
                width: width as f64,
                height: height as f64,
            },
        };
        CGContextDrawImage(context, whole, picture);
        CGContextRelease(context);
    }
    // A display's picture has no see-through parts.
    for alpha in bytes.iter_mut().skip(3).step_by(4) {
        *alpha = u8::MAX;
    }
    RgbaImage::from_raw(wide, high, bytes).ok_or_else(|| "The picture could not be read".into())
}
