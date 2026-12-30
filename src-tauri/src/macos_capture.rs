//! Wait for ScreenCaptureKit callbacks. Callers own permissions, filters and deadlines.

use std::ptr::NonNull;
use std::sync::mpsc;
use std::time::Duration;

use block2::RcBlock;
use objc2::rc::Retained;
use objc2_core_foundation::CFRetained;
use objc2_core_graphics::CGImage;
use objc2_foundation::NSError;
use objc2_screen_capture_kit::{
    SCContentFilter, SCScreenshotManager, SCShareableContent, SCStreamConfiguration,
};

/// Hands a value from a completion handler to the thread that waits for it.
struct Sent<T>(T);
// SAFETY: the value is only moved to the waiting thread, never shared.
unsafe impl Send for Sent<Retained<SCShareableContent>> {}
unsafe impl Send for Sent<CFRetained<CGImage>> {}

pub(crate) fn shareable_content(wait: Duration) -> Option<Retained<SCShareableContent>> {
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

pub(crate) fn capture_image(
    filter: &SCContentFilter,
    configuration: &SCStreamConfiguration,
    wait: Duration,
) -> Option<CFRetained<CGImage>> {
    let (sender, receiver) = mpsc::sync_channel(1);
    let handler = RcBlock::new(move |image: *mut CGImage, _error: *mut NSError| {
        let image = NonNull::new(image).map(|image| unsafe { CFRetained::retain(image) });
        let _ = sender.try_send(image.map(Sent));
    });
    unsafe {
        SCScreenshotManager::captureImageWithFilter_configuration_completionHandler(
            filter,
            configuration,
            Some(&handler),
        );
    }
    receiver
        .recv_timeout(wait)
        .ok()
        .flatten()
        .map(|sent| sent.0)
}
