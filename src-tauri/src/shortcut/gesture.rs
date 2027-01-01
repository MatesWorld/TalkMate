//! Dictation hotkey gesture state machine.
//!
//! Pure, clock-injected port of the TalkMate-macOS gesture handling: the
//! double-tap / hold recognition from `HotkeyService.swift` and the trigger
//! semantics from `DictationCoordinator.swift`
//! (`handleHotkeyPressed/Released/DoubleTapped/Interrupted`), merged into one
//! machine. No timers, no threads: every input carries a monotonic timestamp,
//! and the caller drives deadlines by calling [`GestureMachine::tick`] at (or
//! after) [`GestureMachine::next_deadline`].
//!
//! The machine consumes binding-level events (the adapter has already matched
//! the configured hotkey) and emits [`GestureAction`]s the dictation pipeline
//! executes verbatim.

use std::time::{Duration, Instant};

/// Second tap must land within this window; a quick tap's pending cancel also
/// fires at press-start + this interval. (`AppConstants.hotkeyDoubleTapInterval`)
pub const DOUBLE_TAP_INTERVAL: Duration = Duration::from_millis(350);

/// A first tap in the hands-free lesson is only a cue. Keep it separate
/// from the active gesture so it owns neither the recorder nor a shortcut
/// in another window. A second press must follow a real release.
pub struct PracticeTap {
    binding: String,
    deadline: Instant,
    released: Option<Instant>,
}

impl PracticeTap {
    pub fn new(binding: String, now: Instant) -> Self {
        Self {
            binding,
            deadline: now + DOUBLE_TAP_INTERVAL,
            released: None,
        }
    }

    pub fn release(&mut self, binding: &str, now: Instant) {
        if binding == self.binding {
            self.released.get_or_insert(now);
        }
    }

    pub fn completes(&self, binding: &str, now: Instant, grace: Duration) -> bool {
        self.binding == binding
            && now <= self.deadline
            && self.released.is_some_and(|release| now >= release + grace)
    }
}

/// A hold-mode key-combo press shorter than this is an accidental tap: it
/// cancels silently instead of stopping into an empty "no speech" result.
pub const COMBO_TAP_CANCEL: Duration = Duration::from_millis(150);

/// Shape of the registered hotkey, mirroring the Swift `Hotkey` enum.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HotkeyShape {
    /// Hold one or more modifiers (default Option / fn variant).
    HoldModifiers,
    /// A bare middle or side button. Push to talk also supports double-tap,
    /// but typing during a mouse hold should never cancel the recording.
    MouseButton,
    /// Double-tap a single modifier. Always toggles regardless of trigger mode.
    DoubleTapModifier,
    /// A regular key + modifiers combo (default Cmd+Shift+Space). Plain
    /// press/release: no double-tap recognition and no deferred quick-tap
    /// cancel, so a short press stops (hold) or toggles (toggle) at once.
    /// Only a hold shorter than [`COMBO_TAP_CANCEL`] cancels.
    KeyCombo,
}

/// User-selected trigger mode (Settings → Dictation → Trigger).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TriggerMode {
    Hold,
    Toggle,
}

/// Binding-level events fed by the shortcut dispatch layer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GestureInput {
    /// The hotkey became active (modifiers superset reached / combo key down).
    BindingPressed,
    /// This modifier can also be the first part of a longer shortcut.
    ChordPrefixPressed,
    /// The hotkey became inactive.
    BindingReleased,
    /// Any key-down that is not part of the hotkey.
    OtherKeyDown,
    /// Pipeline entered (`true`) or left (`false`) its finishing/processing
    /// stages. Fed by the coordinator so double-taps can be ignored while a
    /// finished recording is still being processed.
    PipelineBusy(bool),
}

/// Commands for the dictation pipeline, applied in order.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GestureAction {
    StartDictation,
    /// Stop recording and run the pipeline.
    StopDictation,
    /// Discard the current dictation (or abandon an in-flight processing
    /// session). No-op for the caller when nothing is active.
    CancelDictation,
}

/// See module docs. Feed inputs via [`handle`](Self::handle), poll deadlines
/// via [`next_deadline`](Self::next_deadline) + [`tick`](Self::tick).
#[derive(Debug)]
pub struct GestureMachine {
    shape: HotkeyShape,
    /// Effective trigger mode: `DoubleTapModifier` always toggles
    /// (`effectiveTriggerMode` in the Swift coordinator).
    mode: TriggerMode,

    // --- Service layer (HotkeyService.swift) ---
    /// The binding is currently active (held down).
    binding_active: bool,
    /// A hands-free toggle waits for the modifier's release. A second
    /// key consumes it without stopping or starting a recording.
    pending_prefix: Option<Instant>,
    /// Double-tap window: a second activation at or before this instant is a
    /// double-tap (`pendingTapDeadline`). Passive — needs no wakeup.
    pending_tap_deadline: Option<Instant>,
    /// When the current activation began (`activePressStartedAt`).
    press_started_at: Option<Instant>,

    // --- Coordinator layer (DictationCoordinator.swift, hold mode) ---
    /// Hands-free latch set by a double-tap (`isDoubleTapLatched`).
    latched: bool,
    /// The hold trigger is considered down (`isHoldTriggerDown`).
    hold_down: bool,
    /// Hold-mode press start (`holdPressStartedAt`). Kept separate from the
    /// service-layer field: the coordinator clears it on latch while the
    /// service keeps tracking activations.
    hold_press_started_at: Option<Instant>,
    /// A quick tap schedules a cancel at press-start + DOUBLE_TAP_INTERVAL,
    /// pre-empted by a double-tap latch (`pendingQuickTapCancellation`).
    /// The only deadline that needs a wakeup.
    pending_cancel_at: Option<Instant>,

    // --- Pipeline model ---
    /// Dictation is recording (set on Start emission, cleared on Stop/Cancel
    /// or when the pipeline reports busy).
    dictating: bool,
    /// Pipeline is finishing/processing a completed recording.
    busy: bool,
    /// A hotkey press that arrived while the pipeline was busy, remembered so
    /// toggle parity survives fast presses: the press starts a recording when
    /// the pipeline drains, unless a second press (or, in hold mode, the
    /// release) cancelled it first. At most one is ever remembered.
    pending_busy_press: bool,
}

impl GestureMachine {
    /// Hand the completed first tap to the usual second-press handling.
    /// A Push to talk shortcut will latch, a dedicated double-tap key will toggle.
    pub fn after_practice_tap(shape: HotkeyShape, mode: TriggerMode, tap: PracticeTap) -> Self {
        let mut machine = Self::new(shape, mode);
        machine.pending_tap_deadline = Some(tap.deadline);
        machine
    }

    pub fn new(shape: HotkeyShape, mode: TriggerMode) -> Self {
        // A double-tap hotkey has no meaningful hold, so it always toggles
        // (Swift: `settings.hotkey.alwaysToggles`).
        let mode = match shape {
            HotkeyShape::DoubleTapModifier => TriggerMode::Toggle,
            _ => mode,
        };
        Self {
            shape,
            mode,
            binding_active: false,
            pending_prefix: None,
            pending_tap_deadline: None,
            press_started_at: None,
            latched: false,
            hold_down: false,
            hold_press_started_at: None,
            pending_cancel_at: None,
            dictating: false,
            busy: false,
            pending_busy_press: false,
        }
    }

    /// True while a double-tap latched (hands-free) dictation gesture is in
    /// effect. The capsule shows explicit stop/cancel controls in this state.
    pub fn is_latched(&self) -> bool {
        self.latched
    }

    /// A Push to talk hold whose key is still down.
    pub fn is_held(&self) -> bool {
        self.hold_down
    }

    /// A toggle can be recording after the physical key has come up.
    pub fn is_pressed(&self) -> bool {
        self.binding_active
    }

    /// When a Push to talk hold that is still down began.
    pub fn held_since(&self) -> Option<Instant> {
        self.hold_press_started_at.filter(|_| self.hold_down)
    }

    pub fn is_dictating(&self) -> bool {
        self.dictating
    }

    /// The coordinator can still hold an idle machine after a failed start.
    pub fn has_session(&self) -> bool {
        self.dictating || self.busy
    }

    /// A quick Alt shortcut or the gap between two taps isn't a dictation
    /// to send. Wait until a hold would actually paste on release.
    pub fn send_available_at(&self, now: Instant) -> Option<Instant> {
        if !self.dictating {
            return None;
        }
        if self.mode == TriggerMode::Toggle || self.latched {
            return Some(now);
        }
        let threshold = if self.shape == HotkeyShape::KeyCombo {
            COMBO_TAP_CANCEL
        } else {
            DOUBLE_TAP_INTERVAL
        };
        Some(self.hold_press_started_at? + threshold)
    }

    /// The single instant at which the caller must call [`tick`](Self::tick).
    /// `None` means no wakeup is needed.
    pub fn next_deadline(&self) -> Option<Instant> {
        self.pending_cancel_at
    }

    /// Process any deadline that is due at `now` (fires at most once).
    pub fn tick(&mut self, now: Instant) -> Vec<GestureAction> {
        self.expire(now)
    }

    /// Feed one input observed at monotonic time `now`.
    pub fn handle(&mut self, input: GestureInput, now: Instant) -> Vec<GestureAction> {
        match input {
            // A modifier routed into the Write editor uses a KeyCombo
            // toggle even for Push to talk. Capture its first press now,
            // while the editor can still hand over the request and caret.
            GestureInput::ChordPrefixPressed
                if self.latched
                    || (self.mode == TriggerMode::Toggle
                        && (self.dictating || self.shape != HotkeyShape::KeyCombo)) =>
            {
                if !self.binding_active {
                    self.pending_prefix.get_or_insert(now);
                }
                vec![]
            }
            // A fresh Push to talk hold must capture speech immediately.
            GestureInput::BindingPressed | GestureInput::ChordPrefixPressed => {
                self.on_binding_pressed(now)
            }
            GestureInput::BindingReleased => self.on_binding_released(now),
            GestureInput::OtherKeyDown => self.on_other_key_down(now),
            GestureInput::PipelineBusy(busy) => {
                self.busy = busy;
                if busy {
                    // Entering finishing/processing means recording has ended,
                    // whoever ended it. Every Swift path into those stages
                    // (stopDictation / cancelCurrentDictation / accept) calls
                    // resetHoldGestureState, so mirror that here; the
                    // service-layer tap window is untouched, as in Swift.
                    self.dictating = false;
                    self.reset_hold_gesture();
                    vec![]
                } else if self.pending_busy_press {
                    // A press remembered while busy starts now that the
                    // pipeline drained. Toggle presses are complete events on
                    // their own; a hold press only counts while still held
                    // (a tap's release already cancelled it above).
                    self.pending_busy_press = false;
                    if self.mode == TriggerMode::Toggle || self.binding_active {
                        self.press_started_at = Some(now);
                        self.on_pressed(now)
                    } else {
                        vec![]
                    }
                } else {
                    vec![]
                }
            }
        }
    }

    // --- Service layer: activation edges (HotkeyService.setActive) ---

    fn on_binding_pressed(&mut self, now: Instant) -> Vec<GestureAction> {
        if self.binding_active {
            return vec![]; // setActive guards `active != isActive`.
        }
        self.binding_active = true;

        if self.busy && self.shape != HotkeyShape::DoubleTapModifier {
            // A press while the pipeline is still processing would previously
            // be dropped, desyncing toggle parity: the next press then starts
            // a recording nobody stops. Remember at most one press instead; a
            // second press flips it back off (the user changed their mind).
            self.pending_busy_press = !self.pending_busy_press;
            return vec![];
        }

        if self.shape == HotkeyShape::DoubleTapModifier {
            if self
                .pending_tap_deadline
                .is_some_and(|deadline| now <= deadline)
            {
                self.pending_tap_deadline = None;
                if self.busy {
                    self.pending_busy_press = !self.pending_busy_press;
                    return vec![];
                }
                return self.toggle();
            }
            self.pending_tap_deadline = Some(now + DOUBLE_TAP_INTERVAL);
            return vec![];
        }

        // A second activation at or before the deadline is a double-tap
        // (`time <= deadline` in setActive).
        let is_double_tap = self.pending_tap_deadline.is_some_and(|d| now <= d);
        if is_double_tap {
            self.pending_tap_deadline = None;
            self.press_started_at = None;
            self.on_double_tapped()
        } else {
            // An overdue quick-tap cancel logically fired before this press.
            let mut out = self.expire(now);
            self.pending_tap_deadline = None;
            self.press_started_at = Some(now);
            out.extend(self.on_pressed(now));
            out
        }
    }

    fn on_binding_released(&mut self, now: Instant) -> Vec<GestureAction> {
        let mut out = match self.pending_prefix.take() {
            Some(at) => self.on_binding_pressed(at),
            None => vec![],
        };
        out.extend(self.expire(now));
        if !self.binding_active {
            return out;
        }
        self.binding_active = false;

        if self.busy && self.pending_busy_press {
            // Hold mode: press + release inside the busy window is a complete
            // tap that undoes itself, so cancel the remembered press. Toggle
            // mode ignores releases, so the remembered press survives until
            // the pipeline drains (or a second press cancels it).
            if self.mode == TriggerMode::Hold {
                self.pending_busy_press = false;
            }
            return out;
        }

        if self.shape == HotkeyShape::DoubleTapModifier {
            return out;
        }

        out.extend(self.on_released(now));
        // A quick press (< interval) arms the double-tap window at
        // press-start + interval; a press that completed a double-tap
        // doesn't re-arm (HotkeyService.setActive(false)). A mouse button
        // assigned directly to Hands-free toggles on every press.
        let can_double_tap = self.shape == HotkeyShape::HoldModifiers
            || (self.shape == HotkeyShape::MouseButton && self.mode == TriggerMode::Hold);
        match self.press_started_at {
            Some(start) if can_double_tap && now.duration_since(start) < DOUBLE_TAP_INTERVAL => {
                self.pending_tap_deadline = Some(start + DOUBLE_TAP_INTERVAL);
            }
            _ => self.pending_tap_deadline = None,
        }
        self.press_started_at = None;
        out
    }

    fn on_other_key_down(&mut self, now: Instant) -> Vec<GestureAction> {
        self.pending_prefix = None;
        let mut out = self.expire(now);
        if self.shape == HotkeyShape::DoubleTapModifier {
            self.pending_tap_deadline = None;
            return out;
        }
        // Only a modifier hold can be the start of a keyboard shortcut.
        if self.shape != HotkeyShape::HoldModifiers {
            return out;
        }
        if self.binding_active {
            // A non-modifier key while the hotkey is held means the user is
            // typing a keyboard shortcut (Option+arrow, fn+delete, ...), not
            // dictating: interrupt.
            self.pending_tap_deadline = None;
            self.press_started_at = None;
            // handleHotkeyInterrupted: hold mode + trigger down → reset and
            // cancel. Toggle mode ignores the interrupt.
            if self.mode == TriggerMode::Hold {
                self.pending_busy_press = false;
            }
            if self.mode == TriggerMode::Hold && self.hold_down {
                self.reset_hold_gesture();
                out.extend(self.emit_cancel());
            }
        } else {
            // Typing between taps defuses double-tap recognition; the pending
            // quick-tap cancel still fires at its deadline.
            self.pending_tap_deadline = None;
        }
        out
    }

    // --- Coordinator layer (DictationCoordinator.handleHotkey*) ---

    /// handleHotkeyPressed.
    fn on_pressed(&mut self, now: Instant) -> Vec<GestureAction> {
        match self.mode {
            TriggerMode::Hold => {
                if self.latched {
                    // A single tap stops a latched (hands-free) recording.
                    self.reset_hold_gesture();
                    return self.emit_stop();
                }
                self.pending_cancel_at = None;
                self.hold_down = true;
                self.hold_press_started_at = Some(now);
                self.emit_start()
            }
            TriggerMode::Toggle => self.toggle(),
        }
    }

    /// handleHotkeyReleased.
    fn on_released(&mut self, now: Instant) -> Vec<GestureAction> {
        // Toggle mode ignores releases; so does a release with no tracked hold.
        if self.mode != TriggerMode::Hold || !self.hold_down {
            return vec![];
        }
        self.hold_down = false;
        if self.latched {
            // Latched: the physical release means nothing; keep recording.
            self.hold_press_started_at = None;
            return vec![];
        }
        let held = self
            .hold_press_started_at
            .map(|start| now.duration_since(start))
            .unwrap_or(DOUBLE_TAP_INTERVAL);
        let start = self.hold_press_started_at.take();
        if self.shape == HotkeyShape::KeyCombo {
            // Combos have no double-tap to wait for: decide on release.
            if held < COMBO_TAP_CANCEL {
                return self.emit_cancel();
            }
            return self.emit_stop();
        }
        if held >= DOUBLE_TAP_INTERVAL {
            // A real hold: releasing finishes the dictation.
            return self.emit_stop();
        }
        // A quick tap might be the first half of a double-tap: defer the
        // cancel to press-start + interval so a latch can pre-empt it.
        let deadline = start.map_or(now, |s| s + DOUBLE_TAP_INTERVAL);
        self.pending_cancel_at = Some(deadline);
        vec![]
    }

    /// handleHotkeyDoubleTapped.
    fn on_double_tapped(&mut self) -> Vec<GestureAction> {
        // Only meaningful for hold mode; toggle mode swallows the double-tap.
        if self.mode != TriggerMode::Hold {
            return vec![];
        }
        // The latch pre-empts the quick-tap cancel: recording goes hands-free.
        self.pending_cancel_at = None;
        self.latched = true;
        self.hold_down = true;
        self.hold_press_started_at = None;
        // Start only when idle; when already recording, the latch simply keeps
        // the existing recording alive.
        self.emit_start()
    }

    /// toggleDictation: press stops a live recording, otherwise starts one.
    fn toggle(&mut self) -> Vec<GestureAction> {
        if self.dictating {
            self.emit_stop()
        } else {
            // While finishing/processing, a start attempt is ignored (Swift's
            // startDictation guards on state == .idle).
            self.emit_start()
        }
    }

    // --- Deadline processing ---

    /// Fire the quick-tap cancel if its deadline has passed (once).
    fn expire(&mut self, now: Instant) -> Vec<GestureAction> {
        match self.pending_cancel_at {
            Some(deadline) if now >= deadline => {
                self.pending_cancel_at = None;
                self.emit_cancel()
            }
            _ => vec![],
        }
    }

    // --- Emission helpers (model the pipeline's own guards) ---

    fn emit_start(&mut self) -> Vec<GestureAction> {
        // startDictation is ignored unless the pipeline is idle.
        if self.dictating || self.busy {
            return vec![];
        }
        self.dictating = true;
        vec![GestureAction::StartDictation]
    }

    fn emit_stop(&mut self) -> Vec<GestureAction> {
        // stopDictation only acts on a starting/recording session.
        if !self.dictating {
            return vec![];
        }
        self.dictating = false;
        vec![GestureAction::StopDictation]
    }

    fn emit_cancel(&mut self) -> Vec<GestureAction> {
        // cancelCurrentDictation acts on starting/recording and also abandons
        // a finishing/processing session; it is a no-op when idle.
        if !self.dictating && !self.busy {
            return vec![];
        }
        self.dictating = false;
        vec![GestureAction::CancelDictation]
    }

    /// resetHoldGestureState.
    fn reset_hold_gesture(&mut self) {
        self.pending_prefix = None;
        self.pending_cancel_at = None;
        self.hold_down = false;
        self.hold_press_started_at = None;
        self.latched = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use GestureAction::*;
    use GestureInput::*;

    /// One scripted step: an input or a tick, at `base + ms`.
    enum Step {
        In(u64, GestureInput),
        Tick(u64),
    }
    use Step::{In, Tick};

    /// Run a script, returning every emitted action as (ms, action).
    fn run(machine: &mut GestureMachine, steps: &[Step]) -> Vec<(u64, GestureAction)> {
        run_at(Instant::now(), machine, steps)
    }

    fn run_at(
        base: Instant,
        machine: &mut GestureMachine,
        steps: &[Step],
    ) -> Vec<(u64, GestureAction)> {
        let mut out = Vec::new();
        for step in steps {
            let (ms, actions) = match step {
                In(ms, input) => (
                    *ms,
                    machine.handle(*input, base + Duration::from_millis(*ms)),
                ),
                Tick(ms) => (*ms, machine.tick(base + Duration::from_millis(*ms))),
            };
            if actions.contains(&StartDictation) {
                let held = machine.mode == TriggerMode::Hold && !machine.is_latched();
                assert_eq!(machine.held_since().is_some(), held, "start at {ms}ms");
                assert!(machine.is_dictating());
            }
            out.extend(actions.into_iter().map(|a| (ms, a)));
        }
        out
    }

    fn hold_machine() -> GestureMachine {
        GestureMachine::new(HotkeyShape::HoldModifiers, TriggerMode::Hold)
    }

    #[test]
    fn send_waits_for_an_intentional_hold_and_release_cannot_finish_twice() {
        let start = Instant::now();
        for (shape, threshold) in [
            (HotkeyShape::HoldModifiers, DOUBLE_TAP_INTERVAL),
            (HotkeyShape::MouseButton, DOUBLE_TAP_INTERVAL),
            (HotkeyShape::KeyCombo, COMBO_TAP_CANCEL),
        ] {
            let mut m = GestureMachine::new(shape, TriggerMode::Hold);
            assert_eq!(m.send_available_at(start), None);
            assert_eq!(m.handle(BindingPressed, start), [StartDictation]);
            assert_eq!(m.held_since(), Some(start));
            assert!(!m.is_latched());
            let ready = start + threshold;
            assert_eq!(m.send_available_at(start), Some(ready));
            m.handle(PipelineBusy(true), ready);
            assert_eq!(m.send_available_at(ready), None);
            assert!(m.handle(BindingReleased, ready).is_empty());
        }
    }

    #[test]
    fn send_is_available_hands_free_but_not_between_taps() {
        let now = Instant::now();
        let mut m = hold_machine();
        m.handle(BindingPressed, now);
        m.handle(BindingReleased, now);
        assert_eq!(m.send_available_at(now), None);
        m.handle(BindingPressed, now);
        m.handle(BindingReleased, now);
        assert_eq!(m.send_available_at(now), Some(now));

        let mut toggle = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        toggle.handle(BindingPressed, now);
        assert_eq!(toggle.send_available_at(now), Some(now));
        toggle.handle(BindingReleased, now);
        assert_eq!(toggle.handle(BindingPressed, now), [StopDictation]);
        assert_eq!(toggle.send_available_at(now), None);
    }

    #[test]
    fn practice_needs_two_distinct_presses_of_the_same_shortcut_in_time() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let mut tap = PracticeTap::new("push_to_talk".into(), start);
        let matches = |tap: &PracticeTap, ms| tap.completes("push_to_talk", at(ms), Duration::ZERO);
        assert!(!matches(&tap, 120), "holding or repeating is not a tap");
        tap.release("hands_free", at(130));
        assert!(!matches(&tap, 160), "another shortcut cannot release it");
        tap.release("push_to_talk", at(170));
        assert!(!tap.completes("push_to_talk", at(171), Duration::from_millis(50)));
        assert!(!tap.completes("hands_free", at(200), Duration::ZERO));
        assert!(matches(&tap, 350));
        assert!(!matches(&tap, 351));
    }

    #[test]
    fn practice_second_press_starts_hands_free_then_a_single_press_stops() {
        let start = Instant::now();
        let mut tap = PracticeTap::new("push_to_talk".into(), start);
        tap.release("push_to_talk", start + Duration::from_millis(60));
        let second = start + Duration::from_millis(200);
        assert!(tap.completes("push_to_talk", second, Duration::ZERO));
        let mut m =
            GestureMachine::after_practice_tap(HotkeyShape::HoldModifiers, TriggerMode::Hold, tap);
        assert!(!m.has_session());
        assert_eq!(m.handle(BindingPressed, second), vec![StartDictation]);
        assert!(m.has_session() && m.is_latched());
        assert!(m
            .handle(BindingReleased, second + Duration::from_millis(60))
            .is_empty());
        assert_eq!(
            m.handle(BindingPressed, second + Duration::from_secs(1)),
            vec![StopDictation]
        );
    }

    #[test]
    fn dedicated_double_tap_still_needs_two_presses_to_stop() {
        let start = Instant::now();
        let mut tap = PracticeTap::new("hands_free".into(), start);
        tap.release("hands_free", start + Duration::from_millis(40));
        let mut m = GestureMachine::after_practice_tap(
            HotkeyShape::DoubleTapModifier,
            TriggerMode::Toggle,
            tap,
        );
        let mut edge = |ms, input| m.handle(input, start + Duration::from_millis(ms));
        assert_eq!(edge(120, BindingPressed), vec![StartDictation]);
        assert!(edge(170, BindingReleased).is_empty());
        assert!(edge(1000, BindingPressed).is_empty());
        assert!(edge(1080, BindingReleased).is_empty());
        assert_eq!(edge(1200, BindingPressed), vec![StopDictation]);
    }

    #[test]
    fn quick_tap_starts_then_cancels_at_deadline() {
        let base = Instant::now();
        let mut m = hold_machine();
        let out = run_at(
            base,
            &mut m,
            &[In(0, BindingPressed), In(100, BindingReleased)],
        );
        assert_eq!(out, vec![(0, StartDictation)]);
        // Cancel is scheduled at press start + interval, not release + interval.
        assert_eq!(m.next_deadline(), Some(base + DOUBLE_TAP_INTERVAL));
        let out = run_at(base, &mut m, &[Tick(349), Tick(350), Tick(400)]);
        assert_eq!(out, vec![(350, CancelDictation)], "fires once, at deadline");
        assert_eq!(m.next_deadline(), None);
    }

    #[test]
    fn double_tap_latches_and_single_tap_stops() {
        let base = Instant::now();
        let mut m = hold_machine();
        let out = run_at(
            base,
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(200, BindingPressed),  // second tap within window: latch
                In(300, BindingReleased), // latched: release does nothing
                Tick(400),                // quick-tap cancel was pre-empted
                Tick(700),
            ],
        );
        assert_eq!(
            out,
            vec![(0, StartDictation)],
            "recording continues hands-free"
        );
        assert!(m.is_latched());
        assert_eq!(m.next_deadline(), None);
        // A later single tap stops the latched recording.
        let out = run_at(base, &mut m, &[In(2000, BindingPressed)]);
        assert_eq!(out, vec![(2000, StopDictation)]);
        assert!(!m.is_latched());
        // The stopping tap's release is inert at the coordinator layer.
        assert!(run_at(base, &mut m, &[In(2100, BindingReleased)]).is_empty());
    }

    #[test]
    fn press_at_exact_deadline_counts_as_double_tap() {
        // Swift uses `time <= deadline`: the second tap wins the race against
        // the cancel scheduled for the same instant.
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(350, BindingPressed),
                Tick(600),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation)]);
        assert!(m.is_latched());
    }

    #[test]
    fn double_tap_from_idle_starts_hands_free() {
        // A tap landing while the pipeline is processing is remembered, then
        // cancelled by its own release (press + release = no-op), so it must
        // not arm the double-tap window: the double-tap below starts fresh
        // after the drain and latches hands-free.
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),       // remembered while busy
                In(110, BindingReleased),     // cancels the remembered press
                In(150, PipelineBusy(false)), // drain: nothing starts
                In(200, BindingPressed),      // plain hold start, arms tap window
                In(250, BindingReleased),
                In(300, BindingPressed), // double-tap: latch + hands-free
                Tick(600),
            ],
        );
        assert_eq!(out, vec![(200, StartDictation)]);
        assert!(m.is_latched());
    }

    #[test]
    fn other_key_during_hold_cancels() {
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, OtherKeyDown),
                In(200, BindingReleased),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (100, CancelDictation)]);
        assert_eq!(
            m.next_deadline(),
            None,
            "no quick-tap window after interrupt"
        );
    }

    #[test]
    fn other_key_when_idle_does_nothing() {
        let mut m = hold_machine();
        assert!(run(&mut m, &[In(0, OtherKeyDown), Tick(500)]).is_empty());
    }

    #[test]
    fn typing_between_taps_clears_tap_window_but_cancel_still_fires() {
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(150, OtherKeyDown), // defuses double-tap recognition only
                Tick(350),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (350, CancelDictation)]);
        assert!(!m.is_latched());
    }

    #[test]
    fn typing_between_taps_makes_second_press_a_plain_hold() {
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(150, OtherKeyDown),
                In(200, BindingPressed), // not a double-tap: plain hold press
                Tick(400),               // its press cleared the pending cancel
                In(600, BindingReleased), // held 400ms: normal stop
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (600, StopDictation)]);
        assert!(!m.is_latched());
    }

    #[test]
    fn overdue_cancel_fires_before_a_late_press() {
        // The caller missed the tick; the press itself settles the deadline
        // first, then starts a fresh dictation.
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(500, BindingPressed), // past the window: not a double-tap
            ],
        );
        assert_eq!(
            out,
            vec![
                (0, StartDictation),
                (500, CancelDictation),
                (500, StartDictation)
            ]
        );
    }

    #[test]
    fn busy_pipeline_ignores_double_tap_and_resets_gesture() {
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed), // start suppressed while busy
                In(110, BindingReleased),
                In(200, BindingPressed), // double-tap while busy: reset, ignore
                Tick(500),               // reset also cleared the pending cancel
            ],
        );
        assert!(out.is_empty());
        assert!(!m.is_latched());
        assert_eq!(m.next_deadline(), None);
    }

    #[test]
    fn hold_press_held_through_drain_starts_on_drain() {
        // Press while busy, still held when processing finishes: the
        // remembered press starts immediately on drain.
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),       // remembered while busy
                In(150, PipelineBusy(false)), // drain: still held, starts
                In(600, BindingReleased),     // held 450ms since drain: stop
            ],
        );
        assert_eq!(out, vec![(150, StartDictation), (600, StopDictation)]);
    }

    #[test]
    fn typing_during_a_queued_modifier_hold_cancels_the_queued_start() {
        assert!(run(
            &mut hold_machine(),
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),
                In(20, OtherKeyDown),
                In(100, PipelineBusy(false)),
            ]
        )
        .is_empty());
    }

    #[test]
    fn a_busy_double_tap_binding_requires_a_complete_pair() {
        for (presses, expected) in [(1, vec![]), (2, vec![(300, StartDictation)])] {
            let mut m = GestureMachine::new(HotkeyShape::DoubleTapModifier, TriggerMode::Toggle);
            let mut steps = vec![
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),
                In(40, BindingReleased),
            ];
            if presses == 2 {
                steps.extend([In(120, BindingPressed), In(150, BindingReleased)]);
            }
            steps.push(In(300, PipelineBusy(false)));
            assert_eq!(run(&mut m, &steps), expected);
        }
    }

    #[test]
    fn toggle_press_while_busy_starts_on_drain() {
        // Toggle presses are complete events: press, release, drain, and the
        // remembered press starts a recording with parity intact.
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),       // remembered while busy
                In(110, BindingReleased),     // toggle ignores releases: kept
                In(150, PipelineBusy(false)), // drain: starts
            ],
        );
        assert_eq!(out, vec![(150, StartDictation)]);
    }

    #[test]
    fn toggle_double_press_while_busy_cancels() {
        // Two toggle taps inside one busy window undo each other, so the
        // drain starts nothing and the next tap still starts fresh.
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, PipelineBusy(true)),
                In(10, BindingPressed),   // remembered
                In(110, BindingReleased), // toggle ignores releases: kept
                In(200, BindingPressed),  // second tap: cancels the first
                In(250, BindingReleased),
                In(300, PipelineBusy(false)), // drain: nothing starts
                In(400, BindingPressed),      // fresh tap after drain: starts
            ],
        );
        assert_eq!(out, vec![(400, StartDictation)]);
    }

    #[test]
    fn pipeline_busy_resets_latch() {
        let base = Instant::now();
        // External stop (capsule check mark, max duration) while latched: the
        // coordinator reports busy, which clears the latch like Swift's
        // resetHoldGestureState on every stop path.
        let mut m = hold_machine();
        run_at(
            base,
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(200, BindingPressed), // latch
            ],
        );
        assert!(m.is_latched());
        let out = run_at(
            base,
            &mut m,
            &[
                In(1000, PipelineBusy(true)),
                // The service still tracks the physical key independently of
                // the coordinator. Its release is inert after the coordinator
                // reset, but it must arrive before another press can be an edge.
                In(1100, BindingReleased),
                In(2000, PipelineBusy(false)),
                In(3000, BindingPressed), // fresh hold press, not a latched stop
            ],
        );
        assert_eq!(out, vec![(3000, StartDictation)]);
        assert!(!m.is_latched());
    }

    #[test]
    fn toggle_mode_press_press_starts_then_stops() {
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(500, BindingReleased), // releases are ignored in toggle mode
                Tick(1000),
                In(1500, BindingPressed),
                In(1600, BindingReleased),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (1500, StopDictation)]);
        assert_eq!(m.next_deadline(), None, "toggle mode never schedules work");
    }

    #[test]
    fn toggle_mode_swallows_quick_second_tap_as_double_tap() {
        // Literal Swift: the service recognizes the double-tap, and the
        // coordinator ignores double-taps outside hold mode, so a very fast
        // second tap does not toggle. The third (plain) press does.
        let mut m = GestureMachine::new(HotkeyShape::HoldModifiers, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(200, BindingPressed), // double-tap: ignored in toggle mode
                In(300, BindingReleased),
                In(1000, BindingPressed), // plain press: toggles off
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (1000, StopDictation)]);
    }

    #[test]
    fn toggle_mode_ignores_other_keys() {
        let mut m = GestureMachine::new(HotkeyShape::HoldModifiers, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, OtherKeyDown),
                In(200, BindingReleased),
            ],
        );
        assert_eq!(
            out,
            vec![(0, StartDictation)],
            "no interrupt outside hold mode"
        );
    }

    #[test]
    fn double_tap_modifier_edges_toggle() {
        let mut m = GestureMachine::new(HotkeyShape::DoubleTapModifier, TriggerMode::Hold);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(80, BindingReleased),
                In(180, BindingPressed),
                In(260, BindingReleased),
                In(1000, BindingPressed),
                In(1080, BindingReleased),
                In(1180, BindingPressed),
            ],
        );
        assert_eq!(out, vec![(180, StartDictation), (1180, StopDictation)]);
    }

    #[test]
    fn typing_between_modifier_taps_clears_the_pair() {
        let mut m = GestureMachine::new(HotkeyShape::DoubleTapModifier, TriggerMode::Hold);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(80, BindingReleased),
                In(100, OtherKeyDown),
                In(180, BindingPressed),
            ],
        );
        assert!(out.is_empty());
    }

    #[test]
    fn mouse_hold_survives_typing_and_a_lone_tap_cancels() {
        let mut m = GestureMachine::new(HotkeyShape::MouseButton, TriggerMode::Hold);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, OtherKeyDown),
                In(600, BindingReleased),
                In(1000, BindingPressed),
                In(1200, BindingReleased), // still a tap, just like Alt
                Tick(1349),
                Tick(1350),
            ],
        );
        assert_eq!(
            out,
            vec![
                (0, StartDictation),
                (600, StopDictation),
                (1000, StartDictation),
                (1350, CancelDictation)
            ]
        );
    }

    #[test]
    fn dedicated_mouse_toggle_still_responds_to_each_press() {
        let mut m = GestureMachine::new(HotkeyShape::MouseButton, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(50, BindingReleased),
                In(200, BindingPressed),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (200, StopDictation)]);
    }

    #[test]
    fn key_combo_ignores_other_key_down() {
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Hold);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, OtherKeyDown),
                In(600, BindingReleased),
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (600, StopDictation)]);
    }

    #[test]
    fn key_combo_short_hold_stops_and_tap_cancels() {
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Hold);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(200, BindingReleased), // short hold: stops at once
                In(300, BindingPressed),  // a fresh hold, not a double-tap latch
                In(349, BindingReleased), // accidental tap: cancels at once
                Tick(1000),
            ],
        );
        assert_eq!(
            out,
            vec![
                (0, StartDictation),
                (200, StopDictation),
                (300, StartDictation),
                (349, CancelDictation),
            ]
        );
        assert!(!m.is_latched());
        assert_eq!(m.next_deadline(), None);
    }

    #[test]
    fn key_combo_quick_second_press_toggles() {
        let mut m = GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle);
        let out = run(
            &mut m,
            &[
                In(0, BindingPressed),
                In(100, BindingReleased),
                In(200, BindingPressed), // not swallowed as a double-tap
            ],
        );
        assert_eq!(out, vec![(0, StartDictation), (200, StopDictation)]);
    }

    #[test]
    fn duplicate_edges_are_ignored() {
        let mut m = hold_machine();
        let out = run(
            &mut m,
            &[
                In(0, BindingReleased), // release with nothing pressed
                In(10, BindingPressed),
                In(20, BindingPressed), // duplicate press edge
                In(600, BindingReleased),
                In(700, BindingReleased),
            ],
        );
        assert_eq!(out, vec![(10, StartDictation), (600, StopDictation)]);
    }

    /// Table-driven: held duration decides stop vs deferred cancel.
    #[test]
    fn release_threshold_boundaries() {
        // (held_ms, expect_stop_on_release)
        let cases = [(349, false), (350, true), (351, true)];
        for (held_ms, stops) in cases {
            let mut m = hold_machine();
            let out = run(
                &mut m,
                &[In(0, BindingPressed), In(held_ms, BindingReleased)],
            );
            if stops {
                assert_eq!(
                    out,
                    vec![(0, StartDictation), (held_ms, StopDictation)],
                    "held {held_ms}ms"
                );
                assert_eq!(m.next_deadline(), None);
            } else {
                assert_eq!(out, vec![(0, StartDictation)], "held {held_ms}ms");
                assert!(m.next_deadline().is_some(), "held {held_ms}ms arms cancel");
            }
        }
    }
}
