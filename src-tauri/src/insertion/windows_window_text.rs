//! The text the window in front shows on Windows, for Context Awareness:
//! what is written in the focused editor, then what the window's visible
//! elements say, the conversation before the interface's labels. It runs on
//! a thread of its own, so a slow window never holds up the focused field's
//! worker. When asked, it then reads a picture of that one window.

use std::time::Instant;

use windows::core::{Interface, HRESULT};
use windows::Win32::Foundation::{ERROR_TIMEOUT, HWND};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    CUIAutomation8, IUIAutomation, IUIAutomation2, IUIAutomationElement, IUIAutomationTextPattern,
    TreeScope_Subtree, UIA_ComboBoxControlTypeId, UIA_ControlTypePropertyId,
    UIA_DataItemControlTypeId, UIA_DocumentControlTypeId, UIA_EditControlTypeId,
    UIA_HyperlinkControlTypeId, UIA_IsOffscreenPropertyId, UIA_IsPasswordPropertyId,
    UIA_ListItemControlTypeId, UIA_NamePropertyId, UIA_TextControlTypeId, UIA_TextPatternId,
    UIA_TreeItemControlTypeId, UIA_CONTROLTYPE_ID, UIA_E_TIMEOUT,
};
use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};

use super::super::window_text::{context_allowed, Job, Shown};

#[path = "windows_window_picture.rs"]
mod picture;

/// As much of the focused editor's text as is read, in characters. The rest
/// of the room is for the window's names.
const WRITTEN_LIMIT: i32 = 10_000;

/// The window that was in front when the dictation started. Every read is
/// of this window, even when another comes to the front.
pub(in crate::insertion) struct Foreground {
    window: isize,
    process: u32,
}

/// The window in front, unless it is TalkMate's.
pub(in crate::insertion) fn foreground() -> Option<Foreground> {
    unsafe {
        let window = GetForegroundWindow();
        let mut process = 0;
        GetWindowThreadProcessId(window, Some(&mut process));
        (!window.is_invalid() && process != 0 && process != std::process::id()).then_some(
            Foreground {
                window: window.0 as isize,
                process,
            },
        )
    }
}

/// Adds the window's text to the job. No question to the window takes
/// longer than the time left until the job's patience runs out.
pub(in crate::insertion) fn read(foreground: Foreground, mut job: Job) {
    unsafe {
        if CoInitializeEx(None, COINIT_MULTITHREADED).is_ok() {
            read_window(&foreground, &mut job);
            CoUninitialize();
        }
    }
}

unsafe fn read_window(foreground: &Foreground, job: &mut Job) -> Option<()> {
    let window = HWND(foreground.window as *mut _);
    let automation: IUIAutomation =
        CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER).ok()?;
    let until = job.until;
    // The time left when a question is asked is all it may take.
    let limit_questions = |budget: std::time::Duration| {
        if let Ok(client) = automation.cast::<IUIAutomation2>() {
            let left = budget.as_millis() as u32;
            let _ = client.SetConnectionTimeout(left.max(1));
            let _ = client.SetTransactionTimeout(left.max(1));
        }
    };
    limit_questions(until.saturating_duration_since(Instant::now()));
    let root = automation.ElementFromHandle(window).ok()?;
    // The focused element counts only while it is still in that window's app.
    let focused = automation.GetFocusedElement().ok()?;
    let target = super::target_identifier(&focused).ok()?;
    if !in_front(window)
        || target.process_identifier != foreground.process
        || focused.CurrentIsPassword().ok()?.as_bool()
    {
        return None;
    }
    let destination = super::destination::read(&automation, &focused, foreground.process);
    if !context_allowed(destination.as_ref()) {
        return None;
    }
    job.shown.bind(target.clone());
    limit_questions(until.saturating_duration_since(Instant::now()));
    if Instant::now() < until {
        add_written(&focused, &job.shown);
    }
    limit_questions(until.saturating_duration_since(Instant::now()));
    let (password_shown, scan_complete) = add_visible(&automation, &root, &job.shown, until)?;

    let picture = job.text_read(password_shown, scan_complete)?;
    limit_questions(picture.left().min(std::time::Duration::from_millis(100)));
    let same_focus = || {
        let Ok(current) = automation.GetFocusedElement() else {
            return false;
        };
        current
            .CurrentIsPassword()
            .is_ok_and(|secure| !secure.as_bool())
            && super::target_identifier(&current).ok().as_ref() == Some(&target)
            && super::destination::read(&automation, &current, foreground.process) == destination
    };
    let (lines, image) = picture::read(window, &picture, same_focus)?;
    picture.deliver(lines.iter().map(String::as_str), image);
    Some(())
}

/// What is written in the focused editor, which gives it as text, not as a
/// name.
unsafe fn add_written(focused: &IUIAutomationElement, shown: &Shown) {
    let written = focused
        .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
        .ok()
        .and_then(|pattern| pattern.GetVisibleRanges().ok())
        .and_then(|ranges| ranges.GetElement(0).ok())
        .and_then(|range| range.GetText(WRITTEN_LIMIT).ok());
    if let Some(written) = written {
        shown.add(&written.to_string());
    }
}

/// Adds what the window's visible elements say, in one question however
/// large the window. Returns `(password_shown, scan_complete)`.
unsafe fn add_visible(
    automation: &IUIAutomation,
    root: &IUIAutomationElement,
    shown: &Shown,
    until: Instant,
) -> Option<(bool, bool)> {
    if Instant::now() >= until {
        return Some((false, false));
    }
    let request = automation.CreateCacheRequest().ok()?;
    request.AddProperty(UIA_NamePropertyId).ok()?;
    request.AddProperty(UIA_IsPasswordPropertyId).ok()?;
    request.AddProperty(UIA_ControlTypePropertyId).ok()?;
    let visible = automation
        .CreatePropertyCondition(UIA_IsOffscreenPropertyId, &VARIANT::from(false))
        .ok()?;
    let elements = match root.FindAllBuildCache(TreeScope_Subtree, &visible, &request) {
        Ok(elements) => elements,
        // A large subtree can exceed the UIA transaction budget. The
        // foreground window, focused field and destination were verified,
        // but the password-field scan is incomplete (so raw pixels stay off).
        Err(error) if timed_out(error.code()) => return Some((false, false)),
        Err(_) => return None,
    };
    let mut password_shown = false;
    let (mut content_full, mut labels_full) = (false, false);
    for index in 0..elements.Length().ok()? {
        let Ok(element) = elements.GetElement(index) else {
            password_shown = true;
            continue;
        };
        if element
            .CachedIsPassword()
            .map_or(true, |password| password.as_bool())
        {
            password_shown = true;
            continue;
        }
        // The cache is already local. Check every cached password flag
        // even after the budget for collecting text runs out.
        if (content_full && labels_full) || Instant::now() >= until {
            continue;
        }
        let kind = element.CachedControlType().unwrap_or_default();
        let Some(content) = kind_of(kind) else {
            continue;
        };
        let Ok(name) = element.CachedName().map(|name| name.to_string()) else {
            continue;
        };
        if content && !content_full {
            content_full = !shown.add(&name);
        } else if !content && !labels_full {
            labels_full = !shown.add_label(&name);
        }
    }
    Some((password_shown, true))
}

fn timed_out(code: HRESULT) -> bool {
    code.0 as u32 == UIA_E_TIMEOUT || code == HRESULT::from_win32(ERROR_TIMEOUT.0)
}

/// Whether an element of this kind says what the window shows (true), or
/// labels its interface (false). None for a field, whose name is a label or
/// a placeholder, and whose text is read only when it is focused.
fn kind_of(kind: UIA_CONTROLTYPE_ID) -> Option<bool> {
    const CONTENT: [UIA_CONTROLTYPE_ID; 5] = [
        UIA_TextControlTypeId,
        UIA_ListItemControlTypeId,
        UIA_DataItemControlTypeId,
        UIA_TreeItemControlTypeId,
        UIA_HyperlinkControlTypeId,
    ];
    const FIELDS: [UIA_CONTROLTYPE_ID; 3] = [
        UIA_EditControlTypeId,
        UIA_ComboBoxControlTypeId,
        UIA_DocumentControlTypeId,
    ];
    if FIELDS.contains(&kind) {
        None
    } else {
        Some(CONTENT.contains(&kind))
    }
}

/// Whether `window` is still the window in front.
pub(super) fn in_front(window: HWND) -> bool {
    unsafe { GetForegroundWindow() == window }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_timeouts_allow_an_incomplete_cache_read() {
        assert!(timed_out(HRESULT(UIA_E_TIMEOUT as i32)));
        assert!(timed_out(HRESULT::from_win32(ERROR_TIMEOUT.0)));
        assert!(!timed_out(windows::Win32::Foundation::E_ACCESSDENIED));
    }
}
