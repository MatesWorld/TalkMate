//! The text the window in front shows on macOS, for Context Awareness: what
//! is written in the focused field, then what the focused window's elements
//! say, read through Accessibility nearest the window first, the
//! conversation before the interface's labels. When asked, it then reads a
//! picture of that one window.

use std::collections::VecDeque;
use std::time::Instant;

use objc2_application_services::AXUIElement;
use objc2_core_foundation::CFRetained;

use super::super::window_text::{context_allowed, Job, Shown};
use super::{
    application_element, element_attribute, element_attributes, frontmost_process_identifier,
    is_secure, read_destination, string_attribute,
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
    if is_secure(&focused) || !in_front(pid) {
        return;
    }
    let destination = read_destination(&focused, pid);
    if !context_allowed(destination.as_ref()) {
        return;
    }
    let Ok(target) = super::target_identifier(&focused) else {
        return;
    };
    job.shown.bind(target.clone());
    let password_shown = add_visible(window.clone(), job.until, &job.shown);

    let Some(picture) = job.text_read() else {
        return;
    };
    if password_shown
        || !picture.wanted()
        || super::focused_text_input(pid)
            .and_then(|element| super::target_identifier(&element).ok())
            != Some(target)
    {
        return;
    }
    if let Some(lines) = picture::read(pid, &window, &picture) {
        picture.deliver(lines.iter().map(String::as_str));
    }
}

/// An incomplete walk cannot rule out a visible password field. Keep
/// whatever text was safe to read but decline the picture.
fn add_visible(window: CFRetained<AXUIElement>, until: Instant, shown: &Shown) -> bool {
    let mut elements = VecDeque::from([window]);
    let mut read = 0;
    let mut password_shown = false;
    let (mut content_full, mut labels_full) = (false, false);
    while let Some(element) = elements.pop_front() {
        if read == ELEMENT_LIMIT || Instant::now() >= until || (content_full && labels_full) {
            return true;
        }
        read += 1;
        unsafe { element.set_messaging_timeout(QUESTION_SECONDS) };
        // A password field is never asked for what is written in it.
        if is_secure(&element) {
            password_shown = true;
            continue;
        }
        let Some(role) = string_attribute(&element, "AXRole") else {
            password_shown = true;
            continue;
        };
        // The toolbar holds the address bar; the menus only labels.
        if matches!(role.as_str(), "AXToolbar" | "AXMenuBar" | "AXMenu") {
            continue;
        }
        match kind_of(&role) {
            Kind::Content => {
                let value = string_attribute(&element, "AXValue").unwrap_or_default();
                let title = string_attribute(&element, "AXTitle").unwrap_or_default();
                if !content_full {
                    content_full = !shown.add(&title) || !shown.add(&value);
                }
            }
            Kind::Label => {
                let title = string_attribute(&element, "AXTitle").unwrap_or_default();
                if !labels_full {
                    labels_full = !shown.add_label(&title);
                }
            }
            // A field's value is read only when it is focused, and its
            // placeholder never.
            Kind::Field => {}
        }
        // What the user sees first: a list's visible rows before the rest.
        let visible = element_attributes(&element, "AXVisibleChildren");
        elements.extend(if visible.is_empty() {
            element_attributes(&element, "AXChildren")
        } else {
            visible
        });
    }
    password_shown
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
    fn fields_are_not_read_and_labels_come_last() {
        assert_eq!(kind_of("AXStaticText"), Kind::Content);
        assert_eq!(kind_of("AXTextArea"), Kind::Content);
        assert_eq!(kind_of("AXTextField"), Kind::Field);
        assert_eq!(kind_of("AXSearchField"), Kind::Field);
        assert_eq!(kind_of("AXButton"), Kind::Label);
        assert_eq!(kind_of("AXWindow"), Kind::Label);
    }
}
