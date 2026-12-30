//! The Draw shortcut on macOS and Windows.
//!
//! While a dictation records, hold the Draw shortcut (Shift by default) and
//! move the pointer to draw. Releasing it ends one stroke. Drawing
//! observes keys. The same listener handles a copied Draw paste.

use std::collections::HashMap;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::{Duration, Instant};

use handy_keys::{Hotkey, Key, KeyEvent, Modifiers};
use tauri::Manager;

/// How long a key-down without a key-up still counts as a held key. macOS
/// sends no repeats for a held key, and a key-up can be lost behind the lock
/// screen, so a stale entry must not block the shortcut forever.
const HELD_KEY_MEMORY: Duration = Duration::from_secs(10);

/// Wait between attempts to start the keyboard listener.
const RETRY_INTERVAL: Duration = Duration::from_secs(2);

/// A stationary shortcut press should not interrupt a pending screenshot.
const POINTER_IDLE: Duration = Duration::from_millis(400);

/// Every modifier group, as its left and right flags together.
const GROUPS: [Modifiers; 4] = [
    Modifiers::CMD,
    Modifiers::SHIFT,
    Modifiers::CTRL,
    Modifiers::OPT,
];

pub(super) fn install(app: &tauri::AppHandle, running: Arc<AtomicBool>) {
    let app = app.clone();
    let spawned = std::thread::Builder::new()
        .name("draw-keys".into())
        .spawn(move || listen(&app, running));
    if let Err(error) = spawned {
        log::error!("Draw keys did not start: {error}");
    }
}

fn listen(app: &tauri::AppHandle, running: Arc<AtomicBool>) {
    let mut waiting = false;
    while running.load(Ordering::Acquire) {
        let (queue, pastes) = std::sync::mpsc::sync_channel(1);
        let listener = {
            let enabled = running.clone();
            let audio = Arc::clone(&app.state::<Arc<super::AudioRecordingManager>>());
            handy_keys::KeyboardListener::new_with_conditional_hotkey(
                Hotkey::new(
                    if cfg!(windows) {
                        Modifiers::CTRL
                    } else {
                        Modifiers::CMD
                    },
                    Key::V,
                )
                .unwrap(),
                move || {
                    enabled.load(Ordering::Acquire)
                        && !audio.is_recording()
                        && super::copied::claim(&queue)
                },
            )
        };

        match listener {
            Ok(listener) => {
                waiting = false;
                log::info!("Draw keys are listening");
                let mut gesture = Gesture::default();
                let mut cursor = Cursor::default();
                loop {
                    // Non-activating panels cannot rely on hover events, and
                    // a held mouse button belongs to the app under it.
                    let event =
                        listener.recv_timeout(cursor.timeout(gesture.pen_down, Instant::now()));
                    let now = Instant::now();
                    if cursor.deadline.is_some_and(|at| now >= at) {
                        cursor.commit(app, now);
                    }
                    if !running.load(Ordering::Acquire) {
                        break;
                    }
                    let event = match event {
                        Ok(event) => event,
                        Err(handy_keys::Error::Timeout) => {
                            if gesture.pen_down || cursor.deadline.is_some() {
                                cursor.sample(app, gesture.pen_down, now);
                            }
                            continue;
                        }
                        Err(_) => break,
                    };
                    if event.is_key_down {
                        if let Ok(paste) = pastes.try_recv() {
                            paste.insert(app);
                        }
                    }
                    let context = super::context(app);
                    if context.is_some_and(|c| Some(c.generation) != gesture.generation) {
                        cursor = Cursor::default();
                    }
                    match gesture.on_event(&event, now, context) {
                        Some(Pen::Down) => {
                            let point = crate::input::get_cursor_position(app);
                            if cursor.press(point, now) {
                                super::begin_stroke(app, point, now);
                            }
                        }
                        Some(pen) => {
                            if cursor.deferred.take().is_none() {
                                cursor.deadline = super::lift(app, pen, now);
                            } else if pen == Pen::Cancel {
                                cursor.commit(app, now);
                            }
                        }
                        None if gesture.commits_picture(&event) => cursor.commit(app, now),
                        None => {}
                    }
                }
                if gesture.pen_down {
                    super::lift(app, Pen::Cancel, Instant::now());
                }
                cursor.commit(app, Instant::now());
                if !running.load(Ordering::Acquire) {
                    return;
                }
                log::warn!("Draw keys stopped listening and will restart");
            }
            // macOS refuses until Accessibility is granted, which can happen
            // long after setup.
            Err(error) if !waiting => {
                waiting = true;
                log::info!("Draw keys are waiting for the keyboard: {error}");
            }
            Err(_) => {}
        }
        std::thread::sleep(RETRY_INTERVAL);
    }
}

#[derive(Default)]
struct Cursor {
    point: Option<(i32, i32)>,
    moved: Option<Instant>,
    /// Start from this point on the first movement after an idle press.
    deferred: Option<(i32, i32)>,
    deadline: Option<Instant>,
}

impl Cursor {
    fn timeout(&self, held: bool, now: Instant) -> Duration {
        // Track at 120 Hz while drawing. Between strokes we only need to
        // distinguish a moving pointer from an idle one.
        let interval = Duration::from_millis(if held {
            8
        } else if self.deadline.is_some() {
            32
        } else {
            500
        });
        self.deadline.map_or(interval, |at| {
            interval.min(at.saturating_duration_since(now))
        })
    }

    /// Whether this press starts a stroke right away. When the pointer has
    /// been idle, leave the existing deadline alone until it moves.
    fn press(&mut self, point: Option<(i32, i32)>, now: Instant) -> bool {
        if self.deadline.is_some()
            && point == self.point
            && self
                .moved
                .is_none_or(|at| now.duration_since(at) >= POINTER_IDLE)
            && point.is_some()
        {
            self.deferred = point;
            return false;
        }
        self.deadline = None;
        self.point = point;
        true
    }

    fn sample(&mut self, app: &tauri::AppHandle, held: bool, now: Instant) {
        let Some(point) = crate::input::get_cursor_position(app) else {
            return;
        };
        if self.point.replace(point) == Some(point) {
            return;
        }
        self.moved = Some(now);
        if held {
            if let Some(start) = self.deferred.take() {
                self.deadline = None;
                super::begin_stroke(app, Some(start), now);
            }
            super::windows::pointer(app, point);
        }
    }

    fn commit(&mut self, app: &tauri::AppHandle, now: Instant) {
        if let Some(at) = self.deadline.take() {
            super::commit(app, at, now);
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Pen {
    Down,
    /// The shortcut came up: keep this stroke.
    Up,
    /// Typing or another shortcut joined: drop the stroke.
    Cancel,
}

/// What a recording lets Draw do, read for every event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Context {
    /// The recording. A new one starts with its own dictation key.
    pub generation: u64,
    /// The Draw shortcuts that are set, up to three. Any of them draws.
    pub triggers: Triggers,
    /// The shortcut that started the dictation. Its keys can still be down
    /// for Push to talk, and do not count as typing.
    pub dictation: Option<Hotkey>,
    /// False once the recording stopped. A stroke still in progress is kept.
    pub recording: bool,
}

pub(super) type Triggers = [Option<Hotkey>; 3];

/// Turns raw key events into pen actions. It holds no clock and no app
/// state, so tests drive it directly.
struct Gesture {
    pen_down: bool,
    /// The Draw shortcut that put the pen down.
    active: Option<Hotkey>,
    generation: Option<u64>,
    /// The dictation shortcut's modifiers that are still down. Each one
    /// leaves the mask when it comes up, so Hands-free keeps nothing.
    mask: Modifiers,
    /// Ignore repeats of the key that started recording until its first release.
    starting_key: Option<Key>,
    /// Mouse buttons that are down, for a side-button Draw shortcut.
    buttons: Vec<Key>,
    /// Other keyboard keys that are down, with the time of their last key-down.
    held: HashMap<Key, Instant>,
}

impl Default for Gesture {
    fn default() -> Self {
        Self {
            pen_down: false,
            active: None,
            generation: None,
            mask: Modifiers::empty(),
            starting_key: None,
            buttons: Vec::new(),
            held: HashMap::new(),
        }
    }
}

impl Gesture {
    /// A click or typing can change the page. Ignore repeats of a held
    /// Push to talk key between strokes. Escape cancels the dictation.
    fn commits_picture(&self, event: &KeyEvent) -> bool {
        event.is_key_down
            && !self.pen_down
            && event.key != self.starting_key
            && event.key.is_some_and(|key| key != Key::Escape)
    }

    fn on_event(
        &mut self,
        event: &KeyEvent,
        now: Instant,
        context: Option<Context>,
    ) -> Option<Pen> {
        if let Some(context) = context.filter(|c| self.generation != Some(c.generation)) {
            self.pen_down = false;
            self.active = None;
            self.generation = Some(context.generation);
            self.mask = context
                .dictation
                .map_or(Modifiers::empty(), |d| d.modifiers);
            // The shortcut press can reach this listener before the microphone
            // starts. It wasn't typing, even though we had no context then.
            self.starting_key = context.dictation.and_then(|d| d.key).filter(|key| {
                self.held.remove(key).is_some() || (event.is_key_down && event.key == Some(*key))
            });
        }
        // A missed key-up of the dictation's modifier must not hide it forever.
        self.mask &= event.modifiers;
        if context.is_none() || (!event.is_key_down && event.key == self.starting_key) {
            self.starting_key = None;
        }

        let mut joined = false;
        match event.key {
            Some(key) if is_mouse_button(key) => {
                if event.is_key_down {
                    // Shift-click belongs to the underlying app, including
                    // when the pointer moved before extending a selection.
                    joined = context
                        .is_some_and(|c| !c.triggers.iter().flatten().any(|t| t.key == Some(key)));
                    if !self.buttons.contains(&key) {
                        self.buttons.push(key);
                    }
                } else {
                    self.buttons.retain(|b| *b != key);
                }
            }
            Some(key) if Some(key) == self.starting_key => {}
            Some(key) if event.is_key_down => {
                joined = self.held.insert(key, now).is_none();
            }
            Some(key) => {
                self.held.remove(&key);
            }
            None => {}
        }

        let Some(context) = context else {
            // Draw is off: finish a stroke as if its key came up.
            return self.lift(Pen::Up);
        };
        let modifiers = event.modifiers - self.mask;
        if self.pen_down {
            let Some(trigger) = self
                .active
                .or_else(|| context.triggers.iter().flatten().next().copied())
            else {
                return self.lift(Pen::Up);
            };
            if joined {
                return self.lift(Pen::Cancel);
            }
            if holds(&trigger, modifiers, &self.buttons) {
                return None;
            }
            // Another modifier joined the shortcut.
            let extra = GROUPS
                .iter()
                .any(|group| modifiers.intersects(*group) && !trigger.modifiers.intersects(*group))
                || (modifiers.contains(Modifiers::FN)
                    && !trigger.modifiers.contains(Modifiers::FN));
            return self.lift(if extra { Pen::Cancel } else { Pen::Up });
        }

        // Only the shortcut's own key-down puts the pen down, never another
        // key or modifier coming up while it is held.
        let mask = self.mask;
        let pressed = |trigger: &Hotkey| {
            event.is_key_down
                && match (event.key, event.changed_modifier) {
                    (Some(key), _) => trigger.key == Some(key),
                    (None, Some(changed)) => {
                        trigger.key.is_none()
                            && trigger.modifiers.intersects(changed)
                            && !mask.intersects(changed)
                    }
                    (None, None) => false,
                }
        };
        let start = context
            .triggers
            .iter()
            .flatten()
            .copied()
            .find(|trigger| pressed(trigger) && holds(trigger, modifiers, &self.buttons));
        self.held
            .retain(|_, down_at| now.duration_since(*down_at) <= HELD_KEY_MEMORY);
        if let Some(trigger) = start.filter(|_| self.held.is_empty() && context.recording) {
            self.pen_down = true;
            self.active = Some(trigger);
            return Some(Pen::Down);
        }
        None
    }

    fn lift(&mut self, pen: Pen) -> Option<Pen> {
        self.active = None;
        std::mem::take(&mut self.pen_down).then_some(pen)
    }
}

/// Whether the Draw shortcut `trigger` is held: its modifiers, and its mouse
/// button if it has one.
fn holds(trigger: &Hotkey, modifiers: Modifiers, buttons: &[Key]) -> bool {
    trigger.key.is_none_or(|key| buttons.contains(&key)) && trigger.modifiers.matches(modifiers)
}

fn is_mouse_button(key: Key) -> bool {
    matches!(
        key,
        Key::MouseLeft | Key::MouseRight | Key::MouseMiddle | Key::MouseX1 | Key::MouseX2
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHIFT: Modifiers = Modifiers::SHIFT_LEFT;
    const NONE: Modifiers = Modifiers::empty();

    fn hotkey(text: &str) -> Hotkey {
        text.parse().unwrap()
    }

    fn modifier(changed: Modifiers, down: bool, modifiers: Modifiers) -> KeyEvent {
        KeyEvent {
            modifiers,
            key: None,
            is_key_down: down,
            changed_modifier: Some(changed),
        }
    }

    fn shift_down(modifiers: Modifiers) -> KeyEvent {
        modifier(SHIFT, true, modifiers | SHIFT)
    }

    fn shift_up(modifiers: Modifiers) -> KeyEvent {
        modifier(SHIFT, false, modifiers - SHIFT)
    }

    fn key(key: Key, down: bool, modifiers: Modifiers) -> KeyEvent {
        KeyEvent {
            modifiers,
            key: Some(key),
            is_key_down: down,
            changed_modifier: None,
        }
    }

    /// Feeds events at millisecond offsets and collects every pen action.
    struct Run {
        gesture: Gesture,
        start: Instant,
        context: Option<Context>,
        pens: Vec<Pen>,
    }

    impl Run {
        /// A recording started by `dictation`, with Draw on Shift.
        fn new(dictation: Option<&str>) -> Self {
            Self {
                gesture: Gesture::default(),
                start: Instant::now(),
                context: Some(Context {
                    generation: 1,
                    triggers: [Some(hotkey("shift")), None, None],
                    dictation: dictation.map(hotkey),
                    recording: true,
                }),
                pens: Vec::new(),
            }
        }

        fn trigger(mut self, text: &str) -> Self {
            self.context.as_mut().unwrap().triggers = [Some(hotkey(text)), None, None];
            self
        }

        fn at(&mut self, ms: u64, event: KeyEvent) -> &mut Self {
            let now = self.start + Duration::from_millis(ms);
            self.pens
                .extend(self.gesture.on_event(&event, now, self.context));
            self
        }

        fn stroke(&mut self, ms: u64, held: Modifiers) -> &mut Self {
            self.at(ms, shift_down(held))
                .at(ms + 400, shift_up(held | SHIFT))
        }
    }

    const STROKE: [Pen; 2] = [Pen::Down, Pen::Up];

    #[test]
    fn only_a_moving_pen_interrupts_the_pending_picture_after_idle() {
        let now = Instant::now();
        let deadline = now + Duration::from_millis(800);
        let cursor = || Cursor {
            point: Some((10, 20)),
            moved: Some(now),
            deadline: Some(deadline),
            ..Cursor::default()
        };
        let mut moving = cursor();
        assert!(moving.press(Some((10, 20)), now + Duration::from_millis(399)));
        assert_eq!(moving.deadline, None);

        let mut idle = cursor();
        assert!(!idle.press(Some((10, 20)), now + Duration::from_millis(400)));
        assert_eq!(idle.deadline, Some(deadline));
        assert_eq!(idle.deferred, Some((10, 20)));
        let tick = Duration::from_millis(1);
        assert_eq!(idle.timeout(true, deadline - tick), tick);
        assert_eq!(idle.timeout(false, deadline - tick), tick);
        assert_eq!(idle.timeout(true, deadline), Duration::ZERO);

        let mut moved = cursor();
        assert!(moved.press(Some((40, 20)), deadline - tick));
        assert_eq!(moved.deadline, None);
    }

    #[test]
    fn holding_shift_draws_and_its_release_ends_the_stroke() {
        let mut run = Run::new(Some("ctrl+space"));
        run.at(0, shift_down(NONE));
        assert_eq!(run.pens, [Pen::Down]);
        run.at(3000, shift_up(SHIFT));
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn several_strokes_in_one_recording() {
        let mut run = Run::new(None);
        run.stroke(0, NONE).stroke(1000, NONE).stroke(2000, NONE);
        assert_eq!(run.pens, [STROKE, STROKE, STROKE].concat());
    }

    #[test]
    fn either_shift_draws_and_a_sided_shortcut_takes_only_its_side() {
        let right = Modifiers::SHIFT_RIGHT;
        let mut run = Run::new(None);
        run.at(0, modifier(right, true, right))
            .at(100, modifier(right, false, NONE));
        assert_eq!(run.pens, STROKE);

        let mut run = Run::new(None).trigger("shift_left");
        run.at(0, modifier(right, true, right))
            .at(100, modifier(right, false, NONE));
        assert!(run.pens.is_empty());
        run.stroke(200, NONE);
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn nothing_happens_without_a_recording() {
        let mut run = Run::new(None);
        run.context = None;
        run.stroke(0, NONE);
        assert!(run.pens.is_empty());

        let mut run = Run::new(None);
        run.context.as_mut().unwrap().recording = false;
        run.stroke(0, NONE);
        assert!(run.pens.is_empty());
    }

    #[test]
    fn a_stroke_held_past_the_end_of_the_recording_still_finishes() {
        let mut run = Run::new(Some("option"));
        let option = Modifiers::OPT_LEFT;
        run.at(0, modifier(option, true, option))
            .at(100, shift_down(option))
            .at(200, modifier(option, false, SHIFT));
        run.context.as_mut().unwrap().recording = false;
        run.at(600, shift_up(SHIFT));
        assert_eq!(run.pens, STROKE);

        // Draw turned off mid-stroke keeps what was drawn.
        let mut run = Run::new(None);
        run.at(0, shift_down(NONE));
        run.context = None;
        run.at(100, key(Key::A, false, SHIFT));
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn capital_letters_and_shortcuts_never_take_a_screenshot() {
        let mut run = Run::new(None);
        run.at(0, shift_down(NONE))
            .at(40, key(Key::A, true, SHIFT))
            .at(90, key(Key::A, false, SHIFT))
            .at(120, shift_up(SHIFT));
        assert_eq!(run.pens, [Pen::Down, Pen::Cancel]);

        // Shift pressed while a letter is down is typing too.
        let mut run = Run::new(None);
        run.at(0, key(Key::W, true, NONE)).stroke(50, NONE);
        assert!(run.pens.is_empty());

        // So is Shift added to another modifier, or one added to Shift.
        let cmd = Modifiers::CMD_LEFT;
        let mut run = Run::new(None);
        run.at(0, modifier(cmd, true, cmd))
            .at(30, shift_down(cmd))
            .at(90, shift_up(cmd | SHIFT))
            .at(100, modifier(cmd, false, NONE));
        assert!(run.pens.is_empty());
        run.at(200, shift_down(NONE))
            .at(230, modifier(cmd, true, cmd | SHIFT))
            .at(260, modifier(cmd, false, SHIFT))
            .at(300, shift_up(SHIFT));
        assert_eq!(run.pens, [Pen::Down, Pen::Cancel]);
    }

    #[test]
    fn a_released_key_no_longer_blocks_and_a_lost_release_is_forgotten() {
        let mut run = Run::new(None);
        run.at(0, key(Key::W, true, NONE))
            .at(40, key(Key::W, false, NONE))
            .stroke(50, NONE);
        assert_eq!(run.pens, STROKE);

        let mut run = Run::new(None);
        run.at(0, key(Key::L, true, NONE)).stroke(11_000, NONE);
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn a_missed_shift_release_finishes_the_stroke_on_the_next_event() {
        let mut run = Run::new(None);
        run.at(0, shift_down(NONE))
            .at(5000, key(Key::A, false, NONE));
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn shift_click_extends_the_selection_without_a_screenshot() {
        let mut run = Run::new(None);
        run.at(0, shift_down(NONE))
            .at(50, key(Key::MouseLeft, true, SHIFT))
            .at(300, key(Key::MouseLeft, false, SHIFT));
        run.at(350, shift_up(SHIFT));
        assert_eq!(run.pens, [Pen::Down, Pen::Cancel]);
    }

    #[test]
    fn push_to_talk_repeats_leave_the_picture_open_between_strokes() {
        let ctrl = Modifiers::CTRL_LEFT;
        let mut run = Run::new(Some("ctrl+space"));
        run.at(0, key(Key::Space, true, ctrl)).stroke(100, ctrl);
        let repeat = key(Key::Space, true, ctrl);
        run.at(533, repeat);
        assert!(!run.gesture.commits_picture(&repeat));
        assert!(run.gesture.commits_picture(&key(Key::A, true, ctrl)));
        assert!(run
            .gesture
            .commits_picture(&key(Key::MouseLeft, true, ctrl)));
        assert!(!run.gesture.commits_picture(&key(Key::Escape, true, ctrl)));

        run.stroke(600, ctrl)
            .at(1010, key(Key::Space, false, ctrl))
            .at(1020, modifier(ctrl, false, NONE));
        assert_eq!(run.pens, [STROKE, STROKE].concat());
        let space = key(Key::Space, true, NONE);
        run.at(1030, space);
        assert!(run.gesture.commits_picture(&space));
    }

    #[test]
    fn the_held_push_to_talk_key_does_not_count_as_typing() {
        // Shift must draw both while Option is held and after release.
        let option = Modifiers::OPT_LEFT;
        let mut run = Run::new(Some("option"));
        run.at(0, modifier(option, true, option))
            .stroke(100, option)
            .at(600, modifier(option, false, NONE))
            .stroke(700, NONE);
        assert_eq!(run.pens, [STROKE, STROKE].concat());

        // Push to talk on Ctrl+Space: the held Space is not typing.
        let ctrl = Modifiers::CTRL_LEFT;
        let mut run = Run::new(Some("ctrl+space"));
        run.at(0, key(Key::Space, true, ctrl)).stroke(100, ctrl);
        assert_eq!(run.pens, STROKE);

        // Push to talk on a side mouse button.
        let mut run = Run::new(Some("mousex1"));
        run.at(0, key(Key::MouseX1, true, NONE)).stroke(100, NONE);
        assert_eq!(run.pens, STROKE);

        // Fn on a Mac.
        let mut run = Run::new(Some("fn"));
        run.at(0, modifier(Modifiers::FN, true, Modifiers::FN))
            .stroke(100, Modifiers::FN);
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn the_start_key_can_arrive_before_the_recording_context() {
        let ctrl = Modifiers::CTRL_LEFT;
        let mut run = Run::new(Some("ctrl+space"));
        let context = run.context.take();
        run.at(0, key(Key::Space, true, ctrl));
        run.context = context;
        run.stroke(100, ctrl)
            .at(550, key(Key::Space, false, ctrl))
            .at(560, modifier(ctrl, false, NONE))
            .stroke(600, NONE);
        assert_eq!(run.pens, [STROKE, STROKE].concat());

        // Pressing Space again during hands-free is ordinary typing.
        run.at(1200, shift_down(NONE))
            .at(1250, key(Key::Space, true, SHIFT));
        assert_eq!(&run.pens[4..], &[Pen::Down, Pen::Cancel]);
    }

    #[test]
    fn a_dictation_shortcut_that_holds_shift_does_not_draw_until_it_is_released() {
        let ctrl = Modifiers::CTRL_LEFT;
        let both = ctrl | SHIFT;
        let mut run = Run::new(Some("ctrl+shift"));
        let context = run.context.take();
        // The recording starts once both keys are down.
        run.at(0, modifier(ctrl, true, ctrl))
            .at(30, shift_down(ctrl));
        run.context = context;
        run.at(100, key(Key::MouseLeft, true, both))
            .at(200, key(Key::MouseLeft, false, both))
            .at(900, shift_up(both))
            .at(950, modifier(ctrl, false, NONE));
        assert!(run.pens.is_empty());
        // Hands-free: the keys came up, so the next Shift draws.
        run.stroke(1000, NONE);
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn the_dictation_key_of_a_new_recording_replaces_the_last() {
        let option = Modifiers::OPT_LEFT;
        let mut run = Run::new(Some("ctrl+space"));
        run.stroke(0, NONE);
        run.context = Some(Context {
            generation: 2,
            ..run.context.unwrap()
        });
        run.context.as_mut().unwrap().dictation = Some(hotkey("option"));
        run.at(1000, modifier(option, true, option))
            .stroke(1100, option);
        assert_eq!(run.pens, [STROKE, STROKE].concat());
    }

    #[test]
    fn a_side_button_shortcut_draws_while_it_is_down() {
        let mut run = Run::new(None).trigger("mousex2");
        run.at(0, key(Key::MouseX2, true, NONE));
        assert_eq!(run.pens, [Pen::Down]);
        run.at(500, key(Key::MouseX2, false, NONE));
        assert_eq!(run.pens, STROKE);
        // Shift alone does nothing then.
        run.stroke(1000, NONE);
        assert_eq!(run.pens, STROKE);
    }

    #[test]
    fn any_of_the_draw_shortcuts_draws() {
        let mut run = Run::new(None);
        run.context.as_mut().unwrap().triggers =
            [Some(hotkey("ctrl+shift")), None, Some(hotkey("mousex2"))];
        run.at(0, key(Key::MouseX2, true, NONE));
        assert_eq!(run.pens, [Pen::Down]);
        run.at(500, key(Key::MouseX2, false, NONE));
        assert_eq!(run.pens, STROKE);
        let ctrl = Modifiers::CTRL_LEFT;
        run.at(1000, modifier(ctrl, true, ctrl))
            .at(1050, shift_down(ctrl))
            .at(1400, modifier(ctrl, false, SHIFT));
        assert_eq!(run.pens, [STROKE, STROKE].concat());
    }

    #[test]
    fn a_two_modifier_shortcut_needs_both_and_ends_with_either() {
        let ctrl = Modifiers::CTRL_LEFT;
        let mut run = Run::new(None).trigger("ctrl+shift");
        run.stroke(0, NONE);
        assert!(run.pens.is_empty());
        run.at(1000, modifier(ctrl, true, ctrl))
            .at(1050, shift_down(ctrl))
            .at(1400, modifier(ctrl, false, SHIFT));
        assert_eq!(run.pens, STROKE);
    }
}
