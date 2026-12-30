//! The text the window in front shows on macOS, for Context Awareness: what
//! is written in the focused field, then what the focused window's elements
//! say, read through Accessibility nearest the window first, the
//! conversation before the interface's labels. When asked, it then reads a
//! picture of that one window.

use std::collections::VecDeque;
use std::ptr::NonNull;
use std::time::Instant;

use objc2_application_services::{AXUIElement, AXValue, AXValueType};
use objc2_core_foundation::{CFRetained, CGPoint, CGRect, CGSize};

use super::super::window_text::{context_allowed, Job, Shown};
use super::{
    application_element, attribute, checked_element_attributes, element_attribute,
    frontmost_process_identifier, is_secure, read_destination, string_attribute,
};

#[path = "macos_window_picture.rs"]
mod picture;

/// How long each question to the app may take.
const QUESTION_SECONDS: f32 = 0.05;
/// As many elements as are read: a large page has more than can be asked in
/// time.
const ELEMENT_LIMIT: usize = 2_000;

/// The app that was in front when the dictation started. Every read is of
/// its focused window, and the picture only while it is still in front.
pub(in crate::insertion) struct Foreground {
    pid: i32,
}

/// The app in front, unless it is TalkMate.
pub(in crate::insertion) fn foreground() -> Option<Foreground> {
    let pid = frontmost_process_identifier()?;
    (pid != std::process::id() as i32).then_some(Foreground { pid })
}

/// Whether the app `pid` is still in front.
pub(super) fn in_front(pid: i32) -> bool {
    frontmost_process_identifier() == Some(pid)
}

/// Adds the window's text to the job, until the job's patience runs out.
pub(in crate::insertion) fn read(foreground: Foreground, mut job: Job) {
    let pid = foreground.pid;
    let application = application_element(pid);
    unsafe { application.set_messaging_timeout(QUESTION_SECONDS) };
    let Some(window) = element_attribute(&application, "AXFocusedWindow") else {
        return;
    };
    let Some(focused) = super::focused_text_input(pid) else {
        return;
    };
    if secure_field(&focused) || !in_front(pid) {
        return;
    }
    let destination = read_destination(&focused, pid);
    if !context_allowed(destination.as_ref()) {
        return;
    }
    let Ok(target) = super::target_identifier(&focused) else {
        return;
    };
    if element_attribute(&application, "AXFocusedWindow").as_ref() != Some(&window) {
        return;
    }
    job.shown.bind(target.clone());
    let (password_shown, scan_complete) = add_visible(window.clone(), job.until, &job.shown);

    let Some(picture) = job.text_read(password_shown, scan_complete) else {
        return;
    };
    // Preparing ScreenCaptureKit can take time. Check the field and page
    // again immediately before taking the picture.
    let same_focus = || {
        super::focused_text_input(pid).is_some_and(|current| {
            !secure_field(&current)
                && super::target_identifier(&current).ok().as_ref() == Some(&target)
                && read_destination(&current, pid) == destination
                && element_attribute(&application, "AXFocusedWindow").as_ref() == Some(&window)
        })
    };
    if let Some((lines, image)) = picture::read(pid, &window, &picture, same_focus) {
        picture.deliver(lines.iter().map(String::as_str), image);
    }
}

fn secure_field(element: &AXUIElement) -> bool {
    is_secure(element)
        || string_attribute(element, "AXRole").is_none_or(|role| role == "AXSecureTextField")
}

fn frame(element: &AXUIElement) -> Option<CGRect> {
    let position = attribute(element, "AXPosition")?
        .downcast::<AXValue>()
        .ok()?;
    let size = attribute(element, "AXSize")?.downcast::<AXValue>().ok()?;
    let mut origin = CGPoint::ZERO;
    let mut extent = CGSize::ZERO;
    // AXValueGetValue checks the requested type before writing its value.
    unsafe {
        if !position.value(AXValueType::CGPoint, NonNull::from(&mut origin).cast())
            || !size.value(AXValueType::CGSize, NonNull::from(&mut extent).cast())
        {
            return None;
        }
    }
    Some(CGRect::new(origin, extent))
}

/// A container with no reported area can still have visible children.
fn outside(window: CGRect, element: CGRect) -> bool {
    !window.is_empty()
        && !element.is_empty()
        && (element.max().x <= window.origin.x
            || element.origin.x >= window.max().x
            || element.max().y <= window.origin.y
            || element.origin.y >= window.max().y)
}

/// Report `(password_shown, scan_complete)`. Even when text buffers fill up,
/// continue checking visible controls for password fields up to the element
/// and time budgets so raw pixels are authorized only after a complete scan.
fn add_visible(window: CFRetained<AXUIElement>, until: Instant, shown: &Shown) -> (bool, bool) {
    unsafe { window.set_messaging_timeout(QUESTION_SECONDS) };
    let bounds = frame(&window);
    let mut elements = VecDeque::from([window]);
    let mut read = 0;
    let mut password_shown = false;
    let mut timed_out = false;
    let mut scan_incomplete = false;
    let (mut content_full, mut labels_full) = (false, false);
    while let Some(element) = elements.pop_front() {
        if read == ELEMENT_LIMIT || Instant::now() >= until {
            timed_out = true;
            break;
        }
        read += 1;
        unsafe { element.set_messaging_timeout(QUESTION_SECONDS) };
        // A password field is never asked for what is written in it.
        if is_secure(&element) {
            password_shown = true;
            continue;
        }
        let Some(role) = string_attribute(&element, "AXRole") else {
            // A missing role before the deadline leaves this control unverified.
            if Instant::now() >= until {
                timed_out = true;
                break;
            }
            password_shown = true;
            continue;
        };
        if role == "AXSecureTextField" {
            password_shown = true;
            continue;
        }
        // The toolbar holds the address bar; the menus only labels.
        if matches!(role.as_str(), "AXToolbar" | "AXMenuBar" | "AXMenu") {
            continue;
        }
        if read > 1
            && bounds.is_some_and(|area| frame(&element).is_some_and(|rect| outside(area, rect)))
        {
            continue;
        }
        match kind_of(&role) {
            Kind::Content if !content_full => {
                let value = string_attribute(&element, "AXValue").unwrap_or_default();
                let title = string_attribute(&element, "AXTitle").unwrap_or_default();
                content_full = !shown.add(&title) || !shown.add(&value);
            }
            Kind::Label if !labels_full => {
                let title = string_attribute(&element, "AXTitle").unwrap_or_default();
                labels_full = !shown.add_label(&title);
            }
            // A field's value is read only when it is focused, and its
            // placeholder never.
            _ => {}
        }
        // What the user sees first: a list's visible rows before the rest.
        // Any failed accessibility read marks the scan incomplete so raw window
        // pixels are never sent without verifying every child subtree.
        match checked_element_attributes(&element, "AXVisibleChildren") {
            Ok(visible) if !visible.is_empty() => elements.extend(visible),
            Ok(_) => match checked_element_attributes(&element, "AXChildren") {
                Ok(children) => elements.extend(children),
                Err(_) => scan_incomplete = true,
            },
            Err(_) => {
                scan_incomplete = true;
                if let Ok(children) = checked_element_attributes(&element, "AXChildren") {
                    elements.extend(children);
                }
            }
        }
    }
    (
        password_shown,
        !timed_out && !scan_incomplete && elements.is_empty(),
    )
}

#[derive(Debug, PartialEq)]
enum Kind {
    /// What the window says: a message, a heading, a row of a list.
    Content,
    /// A label of the interface: a button, a tab, a menu, a window title.
    Label,
    /// A field the user writes in.
    Field,
}

fn kind_of(role: &str) -> Kind {
    match role {
        "AXStaticText" | "AXTextArea" | "AXHeading" | "AXLink" | "AXCell" | "AXRow"
        | "AXWebArea" | "AXGroup" | "AXList" | "AXOutline" | "AXTable" | "AXScrollArea"
        | "AXLayoutArea" | "AXLayoutItem" | "AXDocument" => Kind::Content,
        "AXTextField" | "AXSearchField" | "AXComboBox" | "AXSecureTextField" => Kind::Field,
        _ => Kind::Label,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_entirely_offscreen_elements_are_skipped() {
        let rect = |x, y| CGRect::new(CGPoint::new(x, y), CGSize::new(150.0, 100.0));
        let window = rect(-200.0, 40.0);
        assert!(outside(window, rect(-200.0, -60.0)));
        assert!(outside(window, rect(-50.0, 50.0)));
        assert!(!outside(window, rect(-51.0, 139.0)));
        assert!(!outside(window, window));
        assert!(!outside(window, CGRect::ZERO));
        assert!(!outside(CGRect::ZERO, window));
    }

    #[test]
    fn fields_are_not_read_and_labels_come_last() {
        assert_eq!(kind_of("AXStaticText"), Kind::Content);
        assert_eq!(kind_of("AXTextArea"), Kind::Content);
        assert_eq!(kind_of("AXTextField"), Kind::Field);
        assert_eq!(kind_of("AXSearchField"), Kind::Field);
        assert_eq!(kind_of("AXButton"), Kind::Label);
        assert_eq!(kind_of("AXWindow"), Kind::Label);
    }
}
