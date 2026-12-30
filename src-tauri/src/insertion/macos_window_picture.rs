//! Screen text on macOS: a picture of one window, taken with ScreenCaptureKit
//! and read with Vision. The picture is that window alone, never what covers
//! it or the desktop around it, and it lives in memory only while it is read.
//! Without Screen Recording permission, no picture is taken, and macOS is
//! never asked for it here.

use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::AnyThread;
use objc2_application_services::AXUIElement;
use objc2_core_foundation::{CFRetained, CFString, CGPoint, CGRect, CGSize};
use objc2_core_graphics::CGImage;
use objc2_foundation::{NSArray, NSDictionary, NSError};
use objc2_screen_capture_kit::{
    SCContentFilter, SCScreenshotManager, SCShareableContent, SCStreamConfiguration, SCWindow,
};
use objc2_vision::{
    VNImageRequestHandler, VNRecognizeTextRequest, VNRequest, VNRequestTextRecognitionLevel,
};

use super::super::super::window_text::{encode_window_png, Picture, MODEL_IMAGE_MAX_SIDE};
use super::in_front;

/// The longest side of the picture for OCR, in pixels: enough for text, and
/// quick to read.
const PIXEL_LIMIT: f64 = 3_000.0;
/// How far apart two lines' tops may be and still count as one row, as a
/// share of the picture's height.
const ROW: f64 = 0.01;
/// `kCGImageAlphaNoneSkipLast`: red, green, blue, then an unused byte.
const RED_GREEN_BLUE_SKIP: u32 = 5;
/// `kCGBlendModeCopy`.
const COPY: i32 = 17;
/// `kCGInterpolationHigh`.
const HIGH_SMOOTHING: i32 = 3;

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    /// The window server's number for a window's accessibility element.
    fn _AXUIElementGetWindow(element: &AXUIElement, window: *mut u32) -> i32;
}

#[link(name = "CoreGraphics", kind = "framework")]
#[allow(non_upper_case_globals)]
extern "C" {
    /// Whether TalkMate may record the screen. It never asks.
    fn CGPreflightScreenCaptureAccess() -> bool;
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

/// The lines of text `window` of app `pid` shows, top to bottom, and an
/// optional in-memory PNG data URI when visual context was requested. None
/// when the app is no longer in front, or when the picture cannot be read in
/// time.
pub(super) fn read(
    pid: i32,
    window: &AXUIElement,
    picture: &Picture,
    same_focus: impl Fn() -> bool,
) -> Option<(Vec<String>, Option<String>)> {
    if !unsafe { CGPreflightScreenCaptureAccess() } || !picture.wanted() || !in_front(pid) {
        return None;
    }
    let mut number = 0u32;
    if unsafe { _AXUIElementGetWindow(window, &mut number) } != 0 || number == 0 {
        return None;
    }
    let content = shareable_content(picture.left())?;
    let windows = unsafe { content.windows() };
    let window = windows.iter().find(|candidate| unsafe {
        candidate.windowID() == number
            && candidate
                .owningApplication()
                .is_some_and(|owner| owner.processID() == pid)
    })?;
    if !picture.wanted() || !in_front(pid) || !same_focus() {
        return None;
    }
    let limit = if picture.wants_ocr() {
        PIXEL_LIMIT
    } else {
        f64::from(MODEL_IMAGE_MAX_SIDE)
    };
    let image = take(&window, limit, picture.left())?;
    // The app, window, field and page must not have changed while it was taken.
    if !picture.wanted() || !in_front(pid) || !same_focus() {
        return None;
    }
    let encoded = if picture.wants_image() {
        encode_cgimage(&image)
    } else {
        None
    };
    let lines = if picture.wants_ocr() {
        recognize(&image).unwrap_or_default()
    } else {
        Vec::new()
    };
    if lines.is_empty() && encoded.is_none() {
        return None;
    }
    Some((lines, encoded))
}

fn shareable_content(wait: Duration) -> Option<Retained<SCShareableContent>> {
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
        .recv_timeout(wait)
        .ok()
        .flatten()
        .map(|sent| sent.0)
}

/// A picture of `window` alone.
fn take(window: &SCWindow, pixel_limit: f64, wait: Duration) -> Option<CFRetained<CGImage>> {
    let filter = unsafe {
        SCContentFilter::initWithDesktopIndependentWindow(SCContentFilter::alloc(), window)
    };
    let frame = unsafe { window.frame() };
    let scale = f64::from(unsafe { filter.pointPixelScale() }).max(1.0);
    let longest = frame.size.width.max(frame.size.height) * scale;
    if frame.size.width.min(frame.size.height) * scale < 8.0 {
        return None;
    }
    let fit = (pixel_limit / longest).min(1.0) * scale;
    let configuration = unsafe { SCStreamConfiguration::new() };
    unsafe {
        configuration.setWidth((frame.size.width * fit).round().max(1.0) as usize);
        configuration.setHeight((frame.size.height * fit).round().max(1.0) as usize);
        configuration.setShowsCursor(false);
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
        .recv_timeout(wait)
        .ok()
        .flatten()
        .map(|sent| sent.0)
}

/// Rasterizes `picture` to sRGB pixels (fitting within `MODEL_IMAGE_MAX_SIDE`)
/// and encodes it in memory as a PNG data URI.
fn encode_cgimage(picture: &CGImage) -> Option<String> {
    let raw_w = CGImage::width(Some(picture));
    let raw_h = CGImage::height(Some(picture));
    if raw_w < 8 || raw_h < 8 {
        return None;
    }
    let longest = raw_w.max(raw_h) as f64;
    let scale = (f64::from(MODEL_IMAGE_MAX_SIDE) / longest).min(1.0);
    let width = ((raw_w as f64 * scale).round() as usize).max(1);
    let height = ((raw_h as f64 * scale).round() as usize).max(1);
    let (Ok(wide), Ok(high)) = (u32::try_from(width), u32::try_from(height)) else {
        return None;
    };
    let mut bytes = vec![0u8; width * height * 4];
    unsafe {
        let space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if space.is_null() {
            return None;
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
            return None;
        }
        CGContextSetBlendMode(context, COPY);
        CGContextSetInterpolationQuality(context, HIGH_SMOOTHING);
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
    let mut rgb = Vec::with_capacity(width * height * 3);
    for rgba in bytes.chunks_exact(4) {
        rgb.extend_from_slice(&rgba[..3]);
    }
    encode_window_png(rgb, wide, high)
}

/// The lines of text in `image`, top to bottom, left to right.
fn recognize(image: &CGImage) -> Option<Vec<String>> {
    let request = VNRecognizeTextRequest::new();
    request.setRecognitionLevel(VNRequestTextRecognitionLevel::Accurate);
    request.setUsesLanguageCorrection(true);
    let handler = unsafe {
        VNImageRequestHandler::initWithCGImage_options(
            VNImageRequestHandler::alloc(),
            image,
            &NSDictionary::new(),
        )
    };
    let as_request: &VNRequest = &request;
    handler
        .performRequests_error(&NSArray::from_slice(&[as_request]))
        .ok()?;
    let mut lines: Vec<(i64, f64, String)> = request
        .results()?
        .iter()
        .filter_map(|observation| {
            let text = observation
                .topCandidates(1)
                .firstObject()?
                .string()
                .to_string();
            // Vision measures from the bottom left, from 0 to 1.
            let frame = unsafe { observation.boundingBox() };
            let top = 1.0 - (frame.origin.y + frame.size.height);
            Some(((top / ROW).round() as i64, frame.origin.x, text))
        })
        .collect();
    lines.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.total_cmp(&b.1)));
    Some(lines.into_iter().map(|(_, _, text)| text).collect())
}
