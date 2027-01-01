pub mod correction;
pub(crate) mod draft;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
pub mod service;
pub mod window_text;
#[cfg(target_os = "windows")]
mod windows;

#[cfg(target_os = "macos")]
pub use macos::has_accessibility_permission;
#[cfg(target_os = "macos")]
pub(crate) use macos::image_paste_enabled;
pub use service::FocusedInsertionService;
pub use talkmate_core::formatter::TextInsertionFormatter;
pub use talkmate_core::FocusedTextContext;

use serde::{Deserialize, Serialize};

#[cfg(any(windows, target_os = "macos", test))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ForegroundWindow {
    pub process: u32,
    pub window: usize,
}

/// Pin the window at the shortcut, before queuing the field lookup.
#[cfg(any(windows, target_os = "macos"))]
pub(crate) fn foreground() -> Option<ForegroundWindow> {
    #[cfg(windows)]
    {
        use ::windows::Win32::UI::WindowsAndMessaging::{
            GetForegroundWindow, GetWindowThreadProcessId,
        };
        let mut process = 0;
        let window = unsafe { GetForegroundWindow() };
        unsafe { GetWindowThreadProcessId(window, Some(&mut process)) };
        (!window.is_invalid() && process != 0).then_some(ForegroundWindow {
            process,
            window: window.0 as usize,
        })
    }
    #[cfg(target_os = "macos")]
    {
        macos::foreground_window()
    }
}

#[cfg(any(windows, target_os = "macos"))]
pub(crate) fn stop_field() -> Option<FocusedTextTargetIdentifier> {
    #[cfg(windows)]
    return windows::stop_field();
    #[cfg(target_os = "macos")]
    return macos::stop_field();
}

/// Accessibility can block while reading a selection or document. Only
/// return the result if the same field still has focus after those reads.
#[cfg(any(windows, target_os = "macos", test))]
fn while_focused<T>(
    read: impl FnOnce() -> anyhow::Result<T>,
    still_focused: impl FnOnce() -> anyhow::Result<bool>,
) -> anyhow::Result<T> {
    let snapshot = read()?;
    anyhow::ensure!(still_focused()?, "Focus changed while reading the field");
    Ok(snapshot)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FocusedTextTargetIdentifier {
    pub process_identifier: u32,
    /// Opaque platform accessibility identifier. On Windows this is the
    /// element's UI Automation RuntimeId, whose only supported operation is
    /// equality comparison. macOS stores its stable AX element hash here.
    pub element_identifier: Vec<i32>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct FocusedTextSelection {
    pub location: usize,
    pub length: usize,
}

/// Only explicit field traits qualify. A text box containing digits is still text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum NumericField {
    Digits,
    Decimal(String),
}

/// The focused text target at capture time. Only the target identity is
/// required; `selection` and `context` are captured when the platform
/// accessibility stack exposes them and stay `None` otherwise. `destination`
/// is the app and website, read only when asked for, at dictation start
/// for Automatic styling or Context Awareness, and never for a secure field.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FocusedInsertionSnapshot {
    pub target_identifier: FocusedTextTargetIdentifier,
    pub selection: Option<FocusedTextSelection>,
    pub context: Option<FocusedTextContext>,
    pub secure: bool,
    #[serde(default)]
    pub numeric: Option<NumericField>,
    pub destination: Option<talkmate_core::styling::Destination>,
    /// The app can route a paste even when the focused element is not a
    /// confirmed text field. A paste there counts only once the target
    /// reads the clipboard; otherwise the Copy Fallback Modal shows.
    #[serde(default)]
    pub unverified: bool,
}

impl FocusedInsertionSnapshot {
    /// Runs once on the finished dictation, after any local or cloud cleanup.
    /// A numeric field must never receive prose, even on failure.
    pub(crate) fn prepare_dictation(&self, spoken: &str, text: &str) -> Option<String> {
        use talkmate_core::spoken_formatting::numeric_field;
        match &self.numeric {
            Some(NumericField::Digits) => numeric_field(spoken, text, None),
            Some(NumericField::Decimal(separator)) => numeric_field(spoken, text, Some(separator)),
            None => Some(TextInsertionFormatter::prepare(text, self.context.as_ref())),
        }
    }
}

/// Text the user selected where nothing can be typed, such as a web page or a
/// received message. Only Write for me reads it, and only copies what it
/// writes from it: dictation never pastes there. `text` is never read in a
/// password field (`secure`), nor where `destination` is a banking, payment
/// or password app or a place TalkMate cannot name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadOnlySelection {
    pub process_identifier: u32,
    pub secure: bool,
    pub destination: Option<talkmate_core::styling::Destination>,
    pub text: Option<String>,
}

/// The most of a selection outside a field that is read: one more than
/// Write for me changes, so a longer one is refused as too long.
#[cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]
const READ_ONLY_SELECTION_LIMIT: usize = talkmate_core::write::LONGEST_TARGET + 1;

/// The app with the keyboard, unless it is TalkMate, on macOS.
#[cfg(target_os = "macos")]
pub(crate) fn frontmost_process() -> Option<i32> {
    macos::frontmost_process_identifier().filter(|pid| *pid != std::process::id() as i32)
}

/// The program file (`WINWORD.EXE`) of `process`, on Windows.
#[cfg(target_os = "windows")]
pub(crate) fn program_file(process: u32) -> Option<String> {
    windows::program_file(process)
}

/// The host name of a page's address, when it is a web page (`http` or
/// `https`). The rest of the address goes no further than this function.
#[cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]
pub(crate) fn web_host(address: &str) -> Option<String> {
    let url = reqwest::Url::parse(address.trim()).ok()?;
    if !matches!(url.scheme(), "http" | "https") {
        return None;
    }
    url.host_str().map(str::to_string)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CorrectionObservationValue {
    pub value: String,
    pub selection_location: usize,
    pub selection_length: usize,
}

#[cfg(test)]
mod tests {
    use super::web_host;

    #[test]
    fn focus_moving_during_a_slow_field_read_cannot_authorize_enter() {
        let focus = std::cell::Cell::new(1);
        for next in [1, 2] {
            let start = focus.get();
            let snapshot = super::while_focused(
                || {
                    focus.set(next);
                    Ok(start)
                },
                || Ok(focus.get() == start),
            );
            assert_eq!(snapshot.ok(), (next == start).then_some(start));
        }
        assert!(super::while_focused(|| Ok(1), || anyhow::bail!("focus unavailable")).is_err());
    }

    #[test]
    fn only_a_web_pages_host_name_is_kept() {
        assert_eq!(
            web_host("https://mail.google.com/mail/u/0/#inbox/secret?q=x").as_deref(),
            Some("mail.google.com")
        );
        assert_eq!(
            web_host("http://user:pass@yourcompany.slack.com:8080/client").as_deref(),
            Some("yourcompany.slack.com")
        );
        // A search, a title or a local page names no website.
        for address in [
            "mail.google.com",
            "Gmail - Inbox",
            "file:///C:/mail.html",
            "about:blank",
            "chrome://settings",
        ] {
            assert_eq!(web_host(address), None, "{address}");
        }
    }
}
