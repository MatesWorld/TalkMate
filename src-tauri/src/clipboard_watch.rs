//! Fills the TalkMate Bar's Clipboard list (`stores/clipboard.rs`): records
//! every text the user copies while the bar is on, and nothing while it is
//! off (macOS and Windows; Linux has no Clipboard list).
//!
//! It polls the clipboard's change count (the pasteboard `changeCount` on
//! macOS, the clipboard sequence number on Windows) and reads a copy only
//! when the count moves. It leaves out:
//! - copies made while the bar was off, also once it is turned on again;
//! - copies marked secret: the nspasteboard.org types on macOS (the set the
//!   iOS keyboard checks), `ExcludeClipboardContentFromMonitorProcessing` or
//!   `CanIncludeInClipboardHistory` = 0 on Windows. TalkMate's own reliable
//!   paste marks its transcript this way too;
//! - everything TalkMate itself writes while it pastes (the transcript, the
//!   restore of what was there before, the copy the "Copy to clipboard"
//!   setting leaves). Only the writes run inside [`own_write`], so a user
//!   copy made while the app waits for a paste receipt still counts.
//!
//! Explicit copies, including Copy in the fallback modal, are recorded like
//! any other user copy.

#![cfg_attr(target_os = "linux", allow(dead_code))]

use std::sync::atomic::{AtomicI64, AtomicUsize, Ordering};

#[cfg(any(windows, target_os = "macos"))]
pub(crate) use platform::change_count;

/// How many of TalkMate's own clipboard writes are running.
static OWN_WRITES: AtomicUsize = AtomicUsize::new(0);
/// The change count right after TalkMate's latest own write.
static OWN_COUNT: AtomicI64 = AtomicI64::new(i64::MIN);

/// Marks a clipboard write of TalkMate's own, which the Clipboard list must
/// not record, until the returned guard drops:
///
///   let _own = clipboard_watch::own_write();
///   clipboard.write_text(text)?;
#[must_use]
pub(crate) fn own_write() -> OwnWrite {
    OWN_WRITES.fetch_add(1, Ordering::SeqCst);
    OwnWrite {
        before: platform::change_count(),
        after: None,
    }
}

pub(crate) struct OwnWrite {
    before: i64,
    after: Option<i64>,
}

impl OwnWrite {
    /// Use the exact change this writer owns, even if a newer copy arrived.
    #[cfg(any(windows, target_os = "macos"))]
    pub(crate) fn finish_at(mut self, count: Option<i64>) {
        self.after = Some(count.unwrap_or(self.before));
    }
}

impl Drop for OwnWrite {
    fn drop(&mut self) {
        let after = self.after.unwrap_or_else(platform::change_count);
        if self.before != after {
            OWN_COUNT.store(after, Ordering::SeqCst);
        }
        OWN_WRITES.fetch_sub(1, Ordering::SeqCst);
    }
}

/// Decides which clipboard changes to read. Pure, so the rules are tested
/// without a clipboard.
#[derive(Debug, Default)]
struct Watch {
    /// The change count already dealt with.
    seen: Option<i64>,
    /// Whether the bar was on at the last look.
    was_on: bool,
}

impl Watch {
    /// Whether to read the copy behind `count`. `own_busy` is whether one of
    /// TalkMate's own writes is running, `own_count` the count after its
    /// latest one.
    fn should_read(&mut self, count: i64, bar_on: bool, own_busy: bool, own_count: i64) -> bool {
        let was_on = std::mem::replace(&mut self.was_on, bar_on);
        if !bar_on || !was_on {
            // Off, or just turned on: whatever is on the clipboard now was
            // copied while the bar was off.
            self.seen = Some(count);
            return false;
        }
        if self.seen == Some(count) || own_busy {
            // Nothing new, or TalkMate is writing: look again once it is done.
            return false;
        }
        self.seen = Some(count);
        count != own_count
    }

    /// Looks at the current count again next time: the clipboard was busy.
    fn retry(&mut self) {
        self.seen = None;
    }
}

/// What a copy holds, for the Clipboard list.
enum Copied {
    /// The clipboard is held open (Windows), or no longer holds the copy the
    /// watcher approved: try again.
    Busy,
    /// No text, or a secret one.
    Nothing,
    Text(String),
}

/// Also called when pasting from history, so a quick Copy followed by the
/// shortcut doesn't paste the entry from before the last polling interval.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub fn refresh(app: &tauri::AppHandle) {
    use std::sync::{Arc, LazyLock, Mutex};
    use tauri::Manager;

    static WATCH: LazyLock<Mutex<Watch>> = LazyLock::new(Mutex::default);
    let mut watch = WATCH.lock().unwrap_or_else(|e| e.into_inner());
    let bar_on = crate::overlay::bar_enabled(&crate::settings::get_settings(app))
        && (!tauri::is_dev() || !crate::pause::is_paused());
    let count = platform::change_count();
    // Read after the count, so a write that ends in between has set OWN_COUNT already.
    let own_busy = OWN_WRITES.load(Ordering::SeqCst) > 0;
    if !own_busy {
        crate::draw::copied::expire(app);
    }
    let own_count = OWN_COUNT.load(Ordering::SeqCst);
    if !watch.should_read(count, bar_on, own_busy, own_count) {
        return;
    }
    match platform::copied_text(count) {
        Copied::Busy => watch.retry(),
        Copied::Nothing => {}
        Copied::Text(text) => {
            let stores = app.state::<Arc<crate::stores::TalkMateStores>>();
            if let Err(error) = stores.add_clipboard_text(&text) {
                log::warn!("Could not save the Clipboard list: {error:#}");
            } else {
                changed(app);
            }
        }
    }
}

/// Refresh open lists without broadcasting the copied text.
pub fn changed(app: &tauri::AppHandle) {
    use tauri::Emitter;
    let _ = app.emit("clipboard-changed", ());
}

/// Starts watching the clipboard for the Clipboard list (macOS, Windows).
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub fn start(app: &tauri::AppHandle) {
    use std::time::Duration;

    const POLL: Duration = Duration::from_millis(250);

    let app = app.clone();
    let spawned = std::thread::Builder::new()
        .name("clipboard-watch".into())
        .spawn(move || loop {
            std::thread::sleep(POLL);
            refresh(&app);
        });
    if let Err(error) = spawned {
        log::error!("Could not start the clipboard watcher: {error}");
    }
}

#[cfg(target_os = "linux")]
pub fn start(_app: &tauri::AppHandle) {}

#[cfg(target_os = "windows")]
mod platform {
    use super::Copied;
    use crate::stores::clipboard::MAX_LENGTH;
    use windows::core::w;
    use windows::Win32::Foundation::HGLOBAL;
    use windows::Win32::System::DataExchange::{
        CloseClipboard, GetClipboardData, GetClipboardSequenceNumber, IsClipboardFormatAvailable,
        OpenClipboard, RegisterClipboardFormatW,
    };
    use windows::Win32::System::Memory::{GlobalLock, GlobalSize, GlobalUnlock};
    use windows::Win32::System::Ole::CF_UNICODETEXT;

    pub fn change_count() -> i64 {
        i64::from(unsafe { GetClipboardSequenceNumber() })
    }

    /// The copy with change count `count`, or `Busy` if a newer one (maybe
    /// TalkMate's own paste) replaced it.
    pub(super) fn copied_text(count: i64) -> Copied {
        unsafe {
            if OpenClipboard(None).is_err() {
                return Copied::Busy;
            }
            if change_count() != count {
                let _ = CloseClipboard();
                return Copied::Busy;
            }
            let copied = if is_secret() {
                Copied::Nothing
            } else {
                read_text()
            };
            let _ = CloseClipboard();
            copied
        }
    }

    /// Whether the copy asks clipboard tools to leave it alone, as password
    /// managers and private browser windows do. The clipboard is open.
    unsafe fn is_secret() -> bool {
        let exclude = RegisterClipboardFormatW(w!("ExcludeClipboardContentFromMonitorProcessing"));
        if exclude != 0 && IsClipboardFormatAvailable(exclude).is_ok() {
            return true;
        }
        let history = RegisterClipboardFormatW(w!("CanIncludeInClipboardHistory"));
        if history == 0 || IsClipboardFormatAvailable(history).is_err() {
            return false;
        }
        let Ok(handle) = GetClipboardData(history) else {
            return false;
        };
        let memory = HGLOBAL(handle.0);
        if GlobalSize(memory) < std::mem::size_of::<u32>() {
            return false;
        }
        let value = GlobalLock(memory) as *const u32;
        if value.is_null() {
            return false;
        }
        let allowed = value.read_unaligned() != 0;
        let _ = GlobalUnlock(memory);
        !allowed
    }

    /// The copy's text, unless it is too long. The clipboard is open.
    unsafe fn read_text() -> Copied {
        let Ok(handle) = GetClipboardData(u32::from(CF_UNICODETEXT.0)) else {
            return Copied::Nothing;
        };
        let memory = HGLOBAL(handle.0);
        let capacity = GlobalSize(memory) / 2;
        let units = GlobalLock(memory) as *const u16;
        if units.is_null() {
            return Copied::Nothing;
        }
        let units = std::slice::from_raw_parts(units, capacity);
        let length = units.iter().position(|&unit| unit == 0).unwrap_or(capacity);
        let copied = if length <= MAX_LENGTH {
            Copied::Text(String::from_utf16_lossy(&units[..length]))
        } else {
            Copied::Nothing
        };
        let _ = GlobalUnlock(memory);
        copied
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use super::Copied;
    use objc2_app_kit::{NSPasteboard, NSPasteboardTypeString};

    /// The types password managers add to a copy that should not be kept,
    /// as the iOS keyboard checks (KeyboardViewController.swift).
    const SECRET_TYPES: [&str; 3] = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "com.agilebits.onepassword",
    ];

    pub fn change_count() -> i64 {
        NSPasteboard::generalPasteboard().changeCount() as i64
    }

    /// The copy with change count `count`, or `Busy` if a newer one (maybe
    /// TalkMate's own paste, or a secret) replaced it before or during the read.
    pub(super) fn copied_text(count: i64) -> Copied {
        let pasteboard = NSPasteboard::generalPasteboard();
        if pasteboard.changeCount() as i64 != count {
            return Copied::Busy;
        }
        // Reading the types never asks the copying app for its data, so a
        // secret copy, or TalkMate's own pending paste, is never read.
        let secret = pasteboard.types().is_some_and(|types| {
            types
                .iter()
                .any(|kind| SECRET_TYPES.contains(&kind.to_string().as_str()))
        });
        if secret {
            return Copied::Nothing;
        }
        // SAFETY: NSPasteboardTypeString is a read-only framework static.
        let text = pasteboard.stringForType(unsafe { NSPasteboardTypeString });
        if pasteboard.changeCount() as i64 != count {
            return Copied::Busy;
        }
        match text {
            Some(text) => Copied::Text(text.to_string()),
            None => Copied::Nothing,
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    pub fn change_count() -> i64 {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NO_OWN: i64 = i64::MIN;

    /// A watch that has looked once with the bar on, at count 1.
    fn watching() -> Watch {
        let mut watch = Watch::default();
        assert!(!watch.should_read(1, true, false, NO_OWN));
        watch
    }

    #[test]
    fn skips_the_clipboard_at_launch_then_reads_each_copy_once_while_the_bar_is_on() {
        let mut watch = watching();
        assert!(!watch.should_read(1, true, false, NO_OWN));
        assert!(watch.should_read(2, true, false, NO_OWN));
        assert!(!watch.should_read(2, true, false, NO_OWN));
    }

    #[test]
    fn a_copy_made_while_the_bar_was_off_is_never_read() {
        let mut watch = watching();
        assert!(!watch.should_read(2, false, false, NO_OWN));
        assert!(!watch.should_read(2, true, false, NO_OWN));
        // Copied while off, and the bar turned on before the next look.
        assert!(!watch.should_read(3, false, false, NO_OWN));
        assert!(!watch.should_read(4, true, false, NO_OWN));
        assert!(watch.should_read(5, true, false, NO_OWN));
    }

    #[test]
    fn talkmates_own_writes_are_not_read() {
        let mut watch = watching();
        // While TalkMate writes, nothing is read, then its last write is skipped.
        assert!(!watch.should_read(2, true, true, NO_OWN));
        assert!(!watch.should_read(3, true, false, 3));
        // The user's next copy is read.
        assert!(watch.should_read(4, true, false, 3));
    }

    #[test]
    fn copies_between_writes_and_after_a_lost_write_reach_history() {
        let mut watch = watching();
        assert!(!watch.should_read(2, true, false, 2));
        assert!(watch.should_read(3, true, false, 2));
        assert!(!watch.should_read(4, true, true, 2));
        assert!(watch.should_read(4, true, false, 2));
    }

    #[test]
    fn a_busy_clipboard_is_read_again() {
        let mut watch = watching();
        assert!(watch.should_read(2, true, false, NO_OWN));
        watch.retry();
        assert!(watch.should_read(2, true, false, NO_OWN));
    }
}
