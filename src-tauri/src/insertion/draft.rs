//! One recording owns one range. Only native editors that can read back the
//! entire field and edit a selection directly participate. A failed check is
//! permanent: after an attempted write even a timeout could mean it went in.
use super::{FocusedInsertionSnapshot, FocusedTextSelection, TextInsertionFormatter};
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::Instant;
use talkmate_core::draft::{edits, Draft};
use talkmate_core::FocusedTextContext;

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Buffer {
    pub value: Vec<u16>,
    pub selection: FocusedTextSelection,
}

pub(super) trait Editor: Send {
    /// Each operation targets only the original, still focused native field.
    fn native_text(&self, text: String) -> Option<String> {
        Some(text)
    }
    fn read(&self) -> Option<Buffer>;
    /// Call `permit` after all native reads, immediately before each write.
    fn select(&self, range: FocusedTextSelection, permit: &dyn Fn() -> bool) -> bool;
    fn replace(&self, expected: &Buffer, text: &str, permit: &dyn Fn() -> bool) -> bool;
}

struct Range {
    editor: Box<dyn Editor>,
    expected: Buffer,
    original: FocusedTextSelection,
    context: FocusedTextContext,
    shown: Option<String>,
}

impl Range {
    fn capture(editor: Box<dyn Editor>, snapshot: &FocusedInsertionSnapshot) -> Option<Self> {
        let context = snapshot.context.as_ref()?;
        let original = snapshot.selection?;
        let expected = editor.read()?;
        let start = original.location;
        let end = start.checked_add(original.length)?;
        if expected.selection != original
            || !expected
                .value
                .get(start..end)?
                .iter()
                .copied()
                .eq(context.selected_text.encode_utf16())
            || !expected.value[..start].ends_with(
                &context
                    .text_before_cursor
                    .encode_utf16()
                    .collect::<Vec<_>>(),
            )
            || !expected.value[end..]
                .starts_with(&context.text_after_cursor.encode_utf16().collect::<Vec<_>>())
        {
            return None;
        }
        Some(Self {
            editor,
            expected,
            original,
            context: context.clone(),
            shown: None,
        })
    }

    fn intact(&self) -> bool {
        self.editor.read().as_ref() == Some(&self.expected)
    }

    fn select(&mut self, selection: FocusedTextSelection, permit: &dyn Fn() -> bool) -> bool {
        if self.expected.selection == selection {
            return self.intact();
        }
        if !self.intact() {
            return false;
        }
        if !self.editor.select(selection, permit) {
            return false;
        }
        self.expected.selection = selection;
        self.intact()
    }

    fn change(&mut self, next: &str, restoring: bool, permit: impl Fn() -> bool) -> bool {
        let start = self.original.location;
        let old = self.shown.as_deref().unwrap_or(&self.context.selected_text);
        let changes = edits(old, next);
        for edit in changes {
            let location = start + edit.offset;
            let selection = FocusedTextSelection {
                location,
                length: edit.length,
            };
            if !self.select(selection, &permit)
                || !self.editor.replace(&self.expected, &edit.text, &permit)
            {
                return false;
            }
            self.expected
                .value
                .splice(location..location + edit.length, edit.text.encode_utf16());
            let length = edit.text.encode_utf16().count();
            // Some AX hosts keep the inserted text selected, others collapse it.
            let Some(after) = self.editor.read() else {
                return false;
            };
            if after.value != self.expected.value
                || !(after.selection == (FocusedTextSelection { location, length })
                    || after.selection
                        == (FocusedTextSelection {
                            location: location + length,
                            length: 0,
                        }))
            {
                return false;
            }
            self.expected.selection = after.selection;
        }
        let caret = FocusedTextSelection {
            location: start + next.encode_utf16().count(),
            length: 0,
        };
        if !self.select(if restoring { self.original } else { caret }, &permit) {
            return false;
        }
        self.shown = Some(next.to_owned());
        true
    }

    fn restore(&mut self) -> bool {
        if self.shown.is_none() {
            return self.intact();
        }
        self.change(&self.context.selected_text.clone(), true, || true)
    }
}

struct Session {
    generation: u64,
    started: Instant,
    first_shown: Option<Instant>,
    words: Draft,
    range: Option<Range>,
}

#[derive(Default)]
pub(crate) struct Drafts {
    active: Mutex<Option<Session>>,
    // Recording generations increase on every start. Stop must not wait
    // on a live preview that is blocked in an accessibility call.
    stopped_through: AtomicU64,
}

impl Drafts {
    pub(super) fn begin(
        &self,
        generation: u64,
        snapshot: &FocusedInsertionSnapshot,
        editor: Box<dyn Editor>,
    ) -> bool {
        let Some(range) = Range::capture(editor, snapshot) else {
            return false;
        };
        *self.active.lock().unwrap() = Some(Session {
            generation,
            started: Instant::now(),
            first_shown: None,
            words: Draft::default(),
            range: Some(range),
        });
        true
    }

    pub fn watch(&self, generation: u64) -> bool {
        let mut active = self.active.lock().unwrap();
        let Some(session) = active.as_mut().filter(|s| s.generation == generation) else {
            return false;
        };
        let Some(range) = &session.range else {
            return false;
        };
        if !range.intact() {
            Self::lose_target(&mut active);
            return false;
        }
        true
    }

    pub fn stop(&self, generation: u64) {
        self.stopped_through
            .fetch_max(generation, Ordering::Release);
    }

    /// Stop in another field permanently ends the draft, even if focus
    /// returns between two watches. Only an untouched draft can give way
    /// to an ordinary paste at the new destination.
    pub fn invalidate_target(&self, generation: u64) {
        let mut active = self.active.lock().unwrap();
        if active.as_ref().is_some_and(|s| s.generation == generation) {
            Self::lose_target(&mut active);
        }
    }

    fn lose_target(active: &mut Option<Session>) {
        if let Some(session) = active.as_mut() {
            // A failed write already cleared the range and must stay blocked.
            if session.range.is_some() && session.first_shown.is_none() {
                *active = None;
            } else {
                session.range = None;
            }
        }
    }

    pub fn preview(&self, generation: u64, text: &str, before_cleanup: bool) {
        let current = || {
            let stopped = self.stopped_through.load(Ordering::Acquire);
            if before_cleanup {
                generation == stopped
            } else {
                generation > stopped
            }
        };
        let mut active = self.active.lock().unwrap();
        let Some(session) = active
            .as_mut()
            .filter(|s| s.generation == generation && current())
        else {
            return;
        };
        let Some(range) = &mut session.range else {
            return;
        };
        let stable;
        let text = if before_cleanup {
            text
        } else {
            stable = session
                .words
                .hear(text, session.started.elapsed().as_millis() as u64);
            let Some(text) = stable.as_deref() else {
                return;
            };
            text
        };
        let next = TextInsertionFormatter::prepare(text.trim(), Some(&range.context));
        let Some(next) = range.editor.native_text(next) else {
            return;
        };
        if next.is_empty() || range.shown.as_deref() == Some(&next) {
            return;
        }
        let first = range.shown.is_none();
        if !current() {
            return;
        }
        let attempted = Cell::new(false);
        let changed = range.change(&next, false, || {
            if !current() {
                return false;
            }
            attempted.set(true);
            true
        });
        if !changed {
            // Stop can interrupt the field read. If no native write was
            // attempted, keep the last known range for final delivery.
            if !attempted.get() && !current() {
                return;
            }
            session.range = None;
        } else if first {
            session.first_shown = Some(Instant::now());
            log::info!(
                "First in-field draft confirmed at {:?}",
                session.started.elapsed()
            );
        }
    }

    /// None means no preview was shown. Err means
    /// stop all writes, including the ordinary paste and send.
    pub fn finish(
        &self,
        generation: u64,
        text: &str,
        current: impl Fn() -> bool,
        after: impl FnOnce(&str, &dyn Fn() -> bool, Instant) -> Result<(), String>,
    ) -> Option<Result<String, String>> {
        let mut session = self
            .active
            .lock()
            .unwrap()
            .take_if(|s| s.generation == generation)?;
        let Some(range) = &mut session.range else {
            return Some(Err("Draft changed".into()));
        };
        let first = session.first_shown?;
        let next = TextInsertionFormatter::prepare(text.trim(), Some(&range.context));
        let Some(native) = range
            .editor
            .native_text(next.clone())
            .filter(|s| !s.is_empty())
        else {
            range.restore();
            return Some(Err("Final wording cannot be inserted in this field".into()));
        };
        if !range.change(&native, false, current) {
            return Some(Err("Could not confirm draft replacement".into()));
        }
        log::info!(
            "Final in-field insertion confirmed at {:?}",
            session.started.elapsed()
        );
        if let Err(error) = after(&next, &|| range.intact(), first) {
            log::warn!("After final insertion: {error}");
        }
        Some(Ok(next))
    }

    pub fn cancel(&self, generation: u64) -> bool {
        self.restore(generation).is_ok()
    }

    /// A screenshot paste restores the original selection first, but its
    /// first visible draft still belongs to this dictation.
    pub fn restore(&self, generation: u64) -> Result<Option<Instant>, ()> {
        let Some(mut session) = self
            .active
            .lock()
            .unwrap()
            .take_if(|s| s.generation == generation)
        else {
            return Ok(None);
        };
        if !session.range.as_mut().is_some_and(Range::restore) {
            return Err(());
        }
        Ok(session.first_shown)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::insertion::FocusedTextTargetIdentifier;
    use std::sync::Arc;

    struct Host {
        buffer: Buffer,
        focused: bool,
        ignores_writes: bool,
        clamps: bool,
        writes: Vec<String>,
        stop_on_read: Option<std::sync::Weak<Drafts>>,
        stop_before_replace: Option<std::sync::Weak<Drafts>>,
    }

    impl Editor for Arc<Mutex<Host>> {
        fn read(&self) -> Option<Buffer> {
            let mut host = self.lock().unwrap();
            if let Some(drafts) = host.stop_on_read.take() {
                drafts.upgrade().unwrap().stop(8);
            }
            host.focused.then(|| host.buffer.clone())
        }
        fn select(&self, range: FocusedTextSelection, permit: &dyn Fn() -> bool) -> bool {
            let mut host = self.lock().unwrap();
            if !permit() {
                return false;
            }
            if !host.clamps {
                host.buffer.selection = range;
            }
            true
        }
        fn replace(&self, expected: &Buffer, text: &str, permit: &dyn Fn() -> bool) -> bool {
            let mut host = self.lock().unwrap();
            if &host.buffer != expected || !host.focused {
                return false;
            }
            if let Some(drafts) = host.stop_before_replace.take() {
                drafts.upgrade().unwrap().stop(8);
            }
            if !permit() {
                return false;
            }
            host.writes.push(text.into());
            if !host.ignores_writes {
                let selection = host.buffer.selection;
                let start = selection.location;
                host.buffer
                    .value
                    .splice(start..start + selection.length, text.encode_utf16());
                host.buffer.selection = FocusedTextSelection {
                    location: start + text.encode_utf16().count(),
                    length: 0,
                };
            }
            true
        }
    }

    fn setup(selected: &str) -> (Drafts, Arc<Mutex<Host>>) {
        let before = "Before 👋🏽 ";
        let selection = FocusedTextSelection {
            location: before.encode_utf16().count(),
            length: selected.encode_utf16().count(),
        };
        let host = Arc::new(Mutex::new(Host {
            buffer: Buffer {
                value: format!("{before}{selected} after").encode_utf16().collect(),
                selection,
            },
            focused: true,
            ignores_writes: false,
            clamps: false,
            writes: Vec::new(),
            stop_on_read: None,
            stop_before_replace: None,
        }));
        let snapshot = FocusedInsertionSnapshot {
            target_identifier: FocusedTextTargetIdentifier {
                process_identifier: 1,
                element_identifier: vec![2],
            },
            secure: false,
            numeric: None,
            unverified: false,
            destination: None,
            selection: Some(selection),
            context: Some(FocusedTextContext {
                text_before_cursor: before.into(),
                text_after_cursor: " after".into(),
                selected_text: selected.into(),
            }),
        };
        let drafts = Drafts::default();
        drafts.begin(8, &snapshot, Box::new(host.clone()));
        (drafts, host)
    }

    #[test]
    fn live_words_remain_at_stop_and_only_changed_words_are_replaced() {
        let (drafts, host) = setup("old");
        drafts.preview(8, "Try Open Whisper today", false);
        drafts.active.lock().unwrap().as_mut().unwrap().started -=
            std::time::Duration::from_millis(300);
        drafts.preview(8, "Try Open Whisper today", false);
        let stop = Instant::now();
        drafts.stop(8);
        drafts.preview(8, "stale partial", false);
        assert_eq!(host.lock().unwrap().writes, ["Try Open Whisper"]);
        drafts.preview(8, "Try Open Whisper today", true);
        let result = drafts.finish(
            8,
            "Try OpenWhispr today",
            || true,
            |text, confirmed, first| {
                assert!(first <= stop);
                assert!(confirmed());
                assert_eq!(text, "Try OpenWhispr today");
                Ok(())
            },
        );
        assert!(result.unwrap().is_ok());
        assert!(drafts
            .finish(8, "another", || true, |_, _, _| panic!())
            .is_none());
        let host = host.lock().unwrap();
        assert_eq!(host.writes, ["Try Open Whisper", " today", "OpenWhispr"]);
        assert_eq!(
            String::from_utf16(&host.buffer.value).unwrap(),
            "Before 👋🏽 Try OpenWhispr today after"
        );
        assert_eq!(
            host.buffer.selection.location,
            "Before 👋🏽 Try OpenWhispr today".encode_utf16().count()
        );
    }

    #[test]
    fn empty_formatted_result_restores_the_original_selection() {
        let (drafts, host) = setup("old");
        let start = host.read().unwrap();
        drafts.stop(8);
        drafts.preview(8, "draft", true);
        assert!(drafts
            .finish(8, " ", || true, |_, _, _| panic!())
            .unwrap()
            .is_err());
        assert_eq!(host.read(), Some(start));
    }

    #[test]
    fn cancel_restores_the_selected_text_and_stale_operations_do_nothing() {
        let (drafts, host) = setup("選択");
        let start = host.read().unwrap();
        drafts.stop(8);
        drafts.preview(8, "💡", true);
        drafts.cancel(7);
        assert!(drafts
            .finish(7, "late", || true, |_, _, _| panic!())
            .is_none());
        assert_ne!(host.read().unwrap(), start);
        assert!(drafts.restore(8).unwrap().is_some());
        assert_eq!(host.read().unwrap(), start);
        drafts.preview(8, "late", true);
        assert_eq!(host.read().unwrap(), start);
    }

    #[test]
    fn stop_inside_a_preview_read_never_writes_or_blocks_the_first_paste() {
        for at_replace in [false, true] {
            let (drafts, host) = setup("");
            let drafts = Arc::new(drafts);
            drafts.preview(8, "Draft words here", false);
            drafts.active.lock().unwrap().as_mut().unwrap().started -=
                std::time::Duration::from_millis(300);
            if at_replace {
                host.lock().unwrap().stop_before_replace = Some(Arc::downgrade(&drafts));
            } else {
                host.lock().unwrap().stop_on_read = Some(Arc::downgrade(&drafts));
            }
            drafts.preview(8, "Draft words here", false);
            assert_eq!(drafts.stopped_through.load(Ordering::Acquire), 8);
            assert!(host.lock().unwrap().writes.is_empty());
            assert!(drafts
                .finish(8, "final", || true, |_, _, _| panic!())
                .is_none());
        }
    }

    #[test]
    fn stop_blocks_queued_live_words_without_waiting_for_the_editor() {
        let (drafts, host) = setup("");
        drafts.preview(8, "Draft words here", false);
        let drafts = Arc::new(drafts);
        let mut editing = drafts.active.lock().unwrap();
        editing.as_mut().unwrap().started -= std::time::Duration::from_millis(300);
        let (ready, stopped) = std::sync::mpsc::channel();
        let worker = drafts.clone();
        let stopping = std::thread::spawn(move || {
            worker.stop(8);
            ready.send(()).unwrap();
        });
        let result = stopped.recv_timeout(std::time::Duration::from_secs(2));
        drop(editing);
        stopping.join().unwrap();
        result.unwrap();
        drafts.stop(7);
        drafts.preview(8, "Draft words here", false);
        assert!(host.lock().unwrap().writes.is_empty());
    }

    #[test]
    fn stopping_elsewhere_blocks_preview_finalization_and_send_even_if_focus_returns() {
        for edited in [true, false] {
            let (drafts, host) = setup("");
            if edited {
                drafts.preview(8, "Draft words here", false);
                drafts.active.lock().unwrap().as_mut().unwrap().started -=
                    std::time::Duration::from_millis(300);
                drafts.preview(8, "Draft words here", false);
            }
            let before = host.read();
            assert_eq!(host.lock().unwrap().writes.is_empty(), !edited);
            drafts.stop(8);
            drafts.invalidate_target(8);
            drafts.preview(8, "raw", true);
            let result = drafts.finish(8, "final", || true, |_, _, _| panic!("sent"));
            assert_eq!(result.map(|r| r.is_err()), edited.then_some(true));
            assert_eq!(host.read(), before);
        }
    }

    #[test]
    fn moving_before_any_preview_leaves_the_final_paste_available() {
        for watched in [false, true] {
            let (drafts, host) = setup("");
            host.lock().unwrap().focused = false;
            if watched {
                assert!(!drafts.watch(8));
            }
            drafts.stop(8);
            assert!(drafts
                .finish(8, "final", || true, |_, _, _| panic!())
                .is_none());
            assert!(host.lock().unwrap().writes.is_empty());
        }
    }

    #[test]
    fn lost_focus_edits_undo_and_cursor_changes_never_send_or_rewrite() {
        for change in 0..5 {
            let (drafts, host) = setup("");
            drafts.stop(8);
            drafts.preview(8, "raw", true);
            {
                let mut host = host.lock().unwrap();
                match change {
                    0 => host.focused = false,
                    1 => host.buffer.selection.location -= 1,
                    2 => host.buffer.value[0] = 88,
                    3 => host.buffer.value.clear(),
                    _ => host.clamps = true,
                }
            }
            if change == 0 {
                assert!(!drafts.watch(8));
                host.lock().unwrap().focused = true;
            }
            let before = host.read();
            assert!(drafts
                .finish(8, "clean", || true, |_, _, _| panic!())
                .unwrap()
                .is_err());
            assert_eq!(host.read(), before);
            assert_eq!(host.lock().unwrap().writes, ["raw"]);
        }
    }

    #[test]
    fn an_edit_while_waiting_to_send_blocks_return() {
        let (drafts, host) = setup("");
        drafts.stop(8);
        drafts.preview(8, "raw", true);
        let result = drafts.finish(
            8,
            "clean",
            || true,
            |_, confirmed, _| {
                assert!(confirmed());
                host.lock().unwrap().buffer.value.push(33);
                assert!(!confirmed());
                Ok(())
            },
        );
        assert!(result.unwrap().is_ok());
    }

    #[test]
    fn ignored_writes_cannot_be_retried_and_raw_fallback_needs_no_second_write() {
        for ignored in [true, false] {
            let (drafts, host) = setup("");
            host.lock().unwrap().ignores_writes = ignored;
            drafts.stop(8);
            drafts.preview(8, "raw", true);
            assert_eq!(drafts.watch(8), !ignored);
            let result = drafts.finish(
                8,
                "raw",
                || true,
                |_, _, _| {
                    assert!(!ignored);
                    Ok(())
                },
            );
            assert_eq!(result.unwrap().is_err(), ignored);
            assert_eq!(host.lock().unwrap().writes, ["raw"]);
        }
    }
}
