//! Screen text on macOS: a picture of one window, taken with ScreenCaptureKit
//! and read with Vision. The picture is that window alone, never what covers
//! it or the desktop around it, and it lives in memory only while it is read.
//! Without Screen Recording permission, no picture is taken, and macOS is
//! never asked for it here.

use std::ptr::NonNull;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2::AnyThread;
use objc2_application_services::AXUIElement;
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::CGImage;
use objc2_foundation::{NSArray, NSDictionary, NSError};
use objc2_screen_capture_kit::{
    SCContentFilter, SCScreenshotManager, SCShareableContent, SCStreamConfiguration, SCWindow,
};
use objc2_vision::{
    VNImageRequestHandler, VNRecognizeTextRequest, VNRequest, VNRequestTextRecognitionLevel,
};

use super::super::super::window_text::Picture;
use super::in_front;

/// The longest side of the picture, in pixels: enough for text, and quick
/// to read.
const PIXEL_LIMIT: f64 = 3_000.0;
/// How far apart two lines' tops may be and still count as one row, as a
/// share of the picture's height.
const ROW: f64 = 0.01;

#[link(name = "ApplicationServices", kind = "framework")]
extern "C" {
    /// The window server's number for a window's accessibility element.
    fn _AXUIElementGetWindow(element: &AXUIElement, window: *mut u32) -> i32;
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    /// Whether TalkMate may record the screen. It never asks.
    fn CGPreflightScreenCaptureAccess() -> bool;
}

/// Hands a value from a completion handler to the thread that waits for it.
struct Sent<T>(T);
// SAFETY: the value is only moved to the waiting thread, never shared.
unsafe impl Send for Sent<Retained<SCShareableContent>> {}
unsafe impl Send for Sent<CFRetained<CGImage>> {}

/// The lines of text `window` of app `pid` shows, top to bottom. None when
/// the app is no longer in front, or when the picture or its text cannot be
/// read in time.
pub(super) fn read(
    pid: i32,
    window: &AXUIElement,
    picture: &Picture,
    same_focus: impl Fn() -> bool,
) -> Option<Vec<String>> {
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
    let image = take(&window, picture.left())?;
    // The app, window, field and page must not have changed while it was taken.
    if !picture.wanted() || !in_front(pid) || !same_focus() {
        return None;
    }
    recognize(&image)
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
fn take(window: &SCWindow, wait: Duration) -> Option<CFRetained<CGImage>> {
    let filter = unsafe {
        SCContentFilter::initWithDesktopIndependentWindow(SCContentFilter::alloc(), window)
    };
    let frame = unsafe { window.frame() };
    let scale = f64::from(unsafe { filter.pointPixelScale() }).max(1.0);
    let longest = frame.size.width.max(frame.size.height) * scale;
    if frame.size.width.min(frame.size.height) * scale < 8.0 {
        return None;
    }
    let fit = (PIXEL_LIMIT / longest).min(1.0) * scale;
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
