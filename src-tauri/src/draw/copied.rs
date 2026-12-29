//! Ctrl+V or Command+V for an explicit Draw copy. The clipboard still holds ordinary
//! text, HTML and a picture for menu pastes and when TalkMate isn't running.
use crate::clipboard_watch::change_count as sequence;
use crate::managers::history::Screenshot;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc::SyncSender,
    Arc, Mutex,
};

static COPIED: Mutex<Option<ClipboardCopy>> = Mutex::new(None);

struct ClipboardCopy {
    sequence: i64,
    dictation: Arc<Dictation>,
}

struct Dictation {
    text: String,
    shots: Vec<Screenshot>,
    pasting: AtomicBool,
}

pub(crate) struct Paste(Arc<Dictation>, Option<isize>);

// A native paste into a canvas or file manager has no text-field
// identifier. Pin the foreground window (the frontmost app on macOS).
fn foreground() -> Option<isize> {
    #[cfg(windows)]
    {
        let window = unsafe { windows::Win32::UI::WindowsAndMessaging::GetForegroundWindow() };
        (!window.is_invalid()).then_some(window.0 as isize)
    }
    #[cfg(target_os = "macos")]
    {
        Some(
            objc2_app_kit::NSWorkspace::sharedWorkspace()
                .frontmostApplication()?
                .processIdentifier() as isize,
        )
    }
}

impl Drop for Paste {
    fn drop(&mut self) {
        self.0.pasting.store(false, Ordering::Release);
    }
}

impl ClipboardCopy {
    fn new(sequence: i64, text: String, shots: Vec<Screenshot>) -> Self {
        Self {
            sequence,
            dictation: Arc::new(Dictation {
                text,
                shots,
                pasting: AtomicBool::new(false),
            }),
        }
    }

    fn matches(&self, count: i64) -> bool {
        count > 0 && count == self.sequence
    }

    fn replaced(&mut self, previous: i64, next: i64) {
        if self.matches(previous) {
            self.sequence = next;
        }
    }

    fn claim(&self, count: i64, queue: &SyncSender<Paste>) -> bool {
        if !self.matches(count) {
            return false;
        }
        // A second press during a paste must not pick up a temporary
        // clipboard item or interleave two sequences of screenshots.
        self.dictation.pasting.swap(true, Ordering::AcqRel)
            || queue.try_send(Paste(self.dictation.clone(), None)).is_ok()
    }
}

/// Associate the exact clipboard change with the items
/// copied, including an older History entry.
pub(crate) fn remember(count: i64, text: String, shots: Vec<Screenshot>) {
    *COPIED.lock().unwrap() = Some(ClipboardCopy::new(count, text, shots));
}

/// A full-screen paste can spend several frames restoring the clipboard.
/// Keep the watcher and the next step from checking a half-updated sequence.
pub(crate) fn track_write<T: Into<i64>>(previous: T) -> impl FnOnce(T) {
    let mut slot = COPIED.lock().unwrap();
    move |next| {
        if let Some(copy) = slot.as_mut() {
            copy.replaced(previous.into(), next.into());
        }
    }
}

/// A successful fixed-delay paste kept only its text. Invalidate the
/// temporary association and let the watcher release the hook as usual.
pub(crate) fn kept_text(sequence: i64) {
    track_write(sequence)(0);
}

pub(super) fn active() -> bool {
    COPIED.lock().unwrap().is_some()
}

#[cfg(target_os = "macos")]
pub(crate) fn matches(count: i64) -> bool {
    COPIED
        .lock()
        .unwrap()
        .as_ref()
        .is_some_and(|copy| copy.matches(count))
}

/// Release the saved text and paths once the clipboard watcher sees a
/// newer copy. The keyboard hook checks the sequence immediately as well.
pub(crate) fn expire(app: &tauri::AppHandle) {
    let mut slot = COPIED.lock().unwrap();
    if slot.as_ref().is_some_and(|copy| !copy.matches(sequence())) {
        *slot = None;
        drop(slot);
        use tauri::Manager;
        if !super::has_trigger(&app.state::<super::Draw>()) {
            super::listen(app, false);
        }
    }
}

/// Only called for the paste shortcut, on the keyboard hook thread.
pub(crate) fn claim(queue: &SyncSender<Paste>) -> bool {
    !crate::pause::is_paused()
        && COPIED.try_lock().is_ok_and(|slot| {
            slot.as_ref()
                .is_some_and(|copy| copy.claim(sequence(), queue))
        })
}

impl Paste {
    pub(crate) fn current(&self) -> bool {
        !crate::pause::is_paused()
            && COPIED.lock().unwrap().as_ref().is_some_and(|copy| {
                Arc::ptr_eq(&copy.dictation, &self.0) && copy.matches(sequence())
            })
    }

    pub(crate) fn same_foreground(&self) -> bool {
        self.1.is_some() && self.1 == foreground()
    }

    pub(super) fn insert(mut self, app: &tauri::AppHandle) {
        self.1 = foreground();
        if self.current() {
            crate::actions::insert_screenshots_at_focus(
                app,
                self.0.text.clone(),
                self.0.shots.clone(),
                Some(self),
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_watcher_cannot_expire_a_copy_during_a_tracked_write() {
        let finish = track_write(4i64);
        assert!(matches!(
            COPIED.try_lock(),
            Err(std::sync::TryLockError::WouldBlock)
        ));
        finish(5);
        assert!(COPIED.try_lock().is_ok());
    }

    #[test]
    fn paste_reuses_only_the_copied_shots_and_stops_on_another_copy() {
        let shots = [2, 3].map(|number| Screenshot {
            id: format!("s{number}"),
            path: format!("{number}.png"),
            number,
        });
        let mut copy = ClipboardCopy::new(10, "An older dictation".into(), shots.to_vec());
        let (queue, pastes) = std::sync::mpsc::sync_channel(1);
        assert!(!copy.claim(0, &queue));
        assert!(copy.claim(10, &queue));
        let first = pastes.try_recv().unwrap();
        assert_eq!(first.0.shots, shots);
        assert_eq!(first.0.text, "An older dictation");
        for count in 10..16 {
            copy.replaced(count, count + 1);
            assert!(copy.claim(count + 1, &queue));
            assert!(pastes.try_recv().is_err());
        }
        drop(first);
        assert!(copy.claim(16, &queue));
        drop(pastes.try_recv().unwrap());
        assert!(!copy.claim(17, &queue));
        // A later TalkMate paste restoring the user's new copy can't revive this one.
        copy.replaced(17, 18);
        assert!(!copy.claim(18, &queue));
        assert!(pastes.try_recv().is_err());
    }
}
