use std::sync::mpsc::{self, Sender};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use log::{debug, error, info, warn};
use tauri::{AppHandle, Manager};

use crate::actions::ACTION_MAP;
use crate::dictation_session::{
    DictationSessionStore, RecoverableDictation, RecoverableDictationStore,
};
use crate::managers::audio::AudioRecordingManager;
use crate::settings::{TranscribeHotkeyKind, ON_DEMAND_SEND, PUSH_TO_TALK_SLOTS, WRITE_ID};
use crate::shortcut::gesture::{
    GestureAction, GestureInput, GestureMachine, HotkeyShape, PracticeTap, TriggerMode,
    DOUBLE_TAP_INTERVAL,
};
use crate::shortcut::{SendShortcut, WriteSwitch};
use crate::stop_phrase::StopPhraseWatch;

// X11 can emit a release immediately followed by a repeat press while a key is
// still held. Other platforms stop recording as soon as the real release arrives.
#[cfg(target_os = "linux")]
const RELEASE_GRACE: Duration = Duration::from_millis(50);
#[cfg(not(target_os = "linux"))]
const RELEASE_GRACE: Duration = Duration::ZERO;

struct ActiveGesture {
    binding_id: String,
    hotkey: String,
    shape: HotkeyShape,
    mode: TriggerMode,
    machine: GestureMachine,
    write_hold: Option<WriteHold>,
    /// The dictation shortcut that drives this request after an editor
    /// dictation or a hands-free switch to Write for me.
    dictated_by: Option<String>,
}

/// A tap leaves the toggle running. A hold finishes on release of the
/// Push to talk key even when W was released earlier.
struct WriteHold {
    release_id: String,
    /// None for an existing spoken hold, which always finishes on release.
    started: Option<Instant>,
}

impl WriteHold {
    fn new(active: Option<&ActiveGesture>, hotkey: &str, started: Instant) -> Self {
        let hold = active.filter(|g| {
            PUSH_TO_TALK_SLOTS.contains(&g.binding_id.as_str())
                && hotkey.strip_suffix("+w") == Some(g.hotkey.as_str())
        });
        Self {
            release_id: hold.map_or_else(|| WRITE_ID.to_owned(), |g| g.binding_id.clone()),
            started: Some(started),
        }
    }
}

impl ActiveGesture {
    // An editor hold records as a Write toggle. It still owns the
    // original modifier until it is released or used for the bar.
    fn holding_editor_prefix(&self) -> bool {
        self.dictated_by.is_some()
            && self.machine.is_pressed()
            && self.machine.is_dictating()
            && self
                .hotkey
                .parse::<handy_keys::Hotkey>()
                .is_ok_and(|key| key.key.is_none())
    }

    fn released_write_hold(&mut self, id: &str, at: Instant) -> bool {
        if !self.write_hold.as_ref().is_some_and(|h| h.release_id == id) {
            return false;
        }
        let hold = self.write_hold.take().unwrap();
        hold.started
            .is_none_or(|start| at.saturating_duration_since(start) >= DOUBLE_TAP_INTERVAL)
            && self.machine.is_dictating()
    }
}

struct PendingRelease {
    binding_id: String,
    at: Instant,
    deadline: Instant,
}

fn deliver_release(
    active: &mut Option<ActiveGesture>,
    pending: &mut Option<PendingRelease>,
    now: Instant,
    apply: impl FnOnce(&mut ActiveGesture, Vec<GestureAction>),
) {
    if let Some(release) = pending.take_if(|p| now >= p.deadline) {
        if let Some(gesture) = active
            .as_mut()
            .filter(|g| g.binding_id == release.binding_id)
        {
            let actions = gesture
                .machine
                .handle(GestureInput::BindingReleased, release.at);
            apply(gesture, actions);
        }
    }
}

fn other_key_down(
    active: &mut Option<ActiveGesture>,
    pending: &mut Option<PendingRelease>,
    at: Instant,
    mut apply: impl FnMut(&mut ActiveGesture, Vec<GestureAction>),
) {
    deliver_release(active, pending, at, &mut apply);
    if let Some(gesture) = active.as_mut() {
        let actions = gesture.machine.handle(GestureInput::OtherKeyDown, at);
        apply(gesture, actions);
    }
}

type RetryClaim = Result<Option<(RecoverableDictation, u64)>, String>;

enum Command {
    Input {
        at: Instant,
        binding_id: String,
        hotkey: String,
        input: GestureInput,
        push_to_talk: bool,
        kind: TranscribeHotkeyKind,
    },
    CancelRequested,
    DictationHeard(u64),
    SwitchToWrite(u64),
    /// Write for me's request card was clicked while listening as this
    /// run: type the request instead.
    WriteTypeInstead {
        run: u64,
        heard: String,
    },
    CancelPractice,
    Cancel(u64),
    Finish(Option<u64>),
    FinishAndSend,
    StopPhrase(u64, Arc<StopPhraseWatch>),
    OtherKeyDown(Instant),
    ToggleBar(Instant),
    ProcessingFinished(u64),
    RecordingFailed(u64),
    ClaimRetry(u64, tokio::sync::oneshot::Sender<RetryClaim>),
    Pause(Sender<bool>),
}

pub struct TranscriptionCoordinator {
    tx: Sender<Command>,
}

/// Bindings that record: the Push to talk and Hands-free slots,
/// "transcribe", the toggle sent by SIGUSR2 and the CLI, and Write for me,
/// which records a request instead of a dictation.
pub fn is_transcribe_binding(id: &str) -> bool {
    id == "transcribe"
        || id == WRITE_ID
        || crate::settings::PUSH_TO_TALK_SLOTS.contains(&id)
        || crate::settings::HANDS_FREE_SLOTS.contains(&id)
}

impl TranscriptionCoordinator {
    pub fn new(app: AppHandle) -> Self {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let mut active: Option<ActiveGesture> = None;
                let mut pending_release: Option<PendingRelease> = None;
                let mut practice_tap: Option<PracticeTap> = None;
                let mut send_shortcut = None;
                let mut write_switch: Option<WriteSwitch> = None;
                let mut heard = None;

                loop {
                    let now = Instant::now();
                    // A quick release may be the gap in a double tap. Keep
                    // the evidence of speech, but not the held chord. If the
                    // same recording latches, it now takes bare W.
                    if !keep_write_key(active.as_ref()) || pending_release.is_some() {
                        if let Some(key) = write_switch.take() {
                            heard = Some(key.generation);
                        }
                    } else if let Some(generation) =
                        heard.take().filter(|_| can_switch(active.as_ref()))
                    {
                        let audio = app.state::<Arc<AudioRecordingManager>>();
                        if audio.is_recording_readiness_current(generation) {
                            let held = active
                                .as_ref()
                                .filter(|g| !is_hands_free(g))
                                .map(|g| g.binding_id.as_str());
                            write_switch = WriteSwitch::arm(&app, held, generation);
                        }
                    }
                    // Own this registration on the same thread as starts and
                    // stops. All exits mirror the machine, including cancellation.
                    let mut arm_at = None;
                    // A Write for me request is never sent, so Enter stays
                    // the app's own key while it records.
                    match active
                        .as_ref()
                        .filter(|gesture| ON_DEMAND_SEND && gesture.binding_id != WRITE_ID)
                        .and_then(|gesture| {
                            gesture
                                .machine
                                .send_available_at(now)
                                .map(|at| (gesture, at))
                        }) {
                        Some((gesture, at)) if at <= now => {
                            send_shortcut.get_or_insert_with(|| {
                                let held =
                                    (!is_hands_free(gesture)).then_some(gesture.hotkey.as_str());
                                SendShortcut::arm(&app, held)
                            });
                        }
                        Some((_, at)) => arm_at = Some(at),
                        None => send_shortcut = None,
                    }
                    let deadline = [
                        arm_at,
                        pending_release.as_ref().map(|pending| pending.deadline),
                        active
                            .as_ref()
                            .and_then(|gesture| gesture.machine.next_deadline()),
                    ]
                    .into_iter()
                    .flatten()
                    .min();
                    let command = match deadline {
                        Some(deadline) => {
                            match rx.recv_timeout(deadline.saturating_duration_since(now)) {
                                Ok(command) => Some(command),
                                Err(mpsc::RecvTimeoutError::Timeout) => None,
                                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                            }
                        }
                        None => match rx.recv() {
                            Ok(command) => Some(command),
                            Err(_) => break,
                        },
                    };

                    if command.is_none() {
                        let now = Instant::now();
                        deliver_release(&mut active, &mut pending_release, now, |g, actions| {
                            apply_actions(&app, g, actions)
                        });
                        if let Some(gesture) = active.as_mut() {
                            let actions = gesture.machine.tick(now);
                            apply_actions(&app, gesture, actions);
                        }
                        publish_latched(&app, &active);
                        continue;
                    }

                    match command.expect("checked") {
                        Command::DictationHeard(generation) => {
                            if write_switch.is_none()
                                && app
                                    .state::<Arc<AudioRecordingManager>>()
                                    .is_recording_readiness_current(generation)
                            {
                                heard = Some(generation);
                            }
                        }
                        Command::SwitchToWrite(generation) => {
                            if !write_switch
                                .as_ref()
                                .is_some_and(|w| w.generation == generation)
                                || !app
                                    .state::<Arc<AudioRecordingManager>>()
                                    .is_recording_readiness_current(generation)
                                || !can_switch(active.as_ref())
                            {
                                continue;
                            }
                            let gesture = active.as_mut().expect("a spoken dictation");
                            if crate::actions::promote_to_write(&app, &gesture.binding_id) {
                                *gesture = switched_request(gesture, now);
                            }
                        }
                        Command::Input {
                            at,
                            binding_id,
                            hotkey,
                            input,
                            push_to_talk,
                            kind,
                        } => {
                            let pressed = input != GestureInput::BindingReleased;
                            // Paused, or just resumed with a key still held.
                            if !crate::pause::accepts_input() {
                                continue;
                            }
                            // Opening the microphone can leave both taps queued.
                            // Only an X11 repeat inside the physical gap may erase a release.
                            deliver_release(&mut active, &mut pending_release, at, |g, actions| {
                                apply_actions(&app, g, actions)
                            });
                            // A dictation shortcut pressed while the editor is
                            // open dictates into it: the request it drives
                            // takes its presses and releases from then on.
                            let (mut binding_id, mut push_to_talk) = (binding_id, push_to_talk);
                            let mut dictated_by = None;
                            if drives_request(active.as_ref(), &binding_id) {
                                binding_id = WRITE_ID.to_owned();
                                push_to_talk = false;
                            } else if may_dictate_into_editor(active.as_ref(), &binding_id, pressed)
                                && crate::write::dictate_into_editor(&app)
                            {
                                debug!(
                                    "A dictation shortcut dictates into the Write for me editor"
                                );
                                dictated_by = Some(binding_id);
                                binding_id = WRITE_ID.to_owned();
                            }
                            if pressed
                                && pending_release
                                    .as_ref()
                                    .is_some_and(|pending| pending.binding_id == binding_id)
                            {
                                // Global-hook auto-repeat produces release/press pairs.
                                // Keeping the release behind a short grace period makes
                                // those pairs one physical hold.
                                pending_release = None;
                                continue;
                            }

                            if !pressed {
                                if let Some(gesture) = active.as_mut() {
                                    if gesture.released_write_hold(&binding_id, at) {
                                        pending_release = None;
                                        finish(&app, gesture);
                                        publish_latched(&app, &active);
                                        continue;
                                    }
                                }
                            }
                            let write = binding_id == WRITE_ID;
                            // Record the physical source before taking over.
                            // Measure the actual input edges, not the time spent
                            // opening the microphone or reading the selection.
                            // Push to talk finishes the request it drives when
                            // let go after a hold, as the W chord does.
                            // Hands-free waits for its next press.
                            let write_hold =
                                (write && pressed && (dictated_by.is_none() || push_to_talk))
                                    .then(|| WriteHold::new(active.as_ref(), &hotkey, at));
                            if dictated_by.is_some() {
                                push_to_talk = false;
                            }
                            if write && pressed {
                                match write_takeover(active.as_ref()) {
                                    WriteTakeover::Keep => {}
                                    WriteTakeover::Promote => {
                                        let ptt = active.take().expect("a held dictation");
                                        // Refused, the dictation records on as it
                                        // was, and this press is ignored.
                                        if !crate::actions::promote_to_write(&app, &ptt.binding_id)
                                        {
                                            active = Some(ptt);
                                            continue;
                                        }
                                        debug!("Push to talk became a Write for me request");
                                        active = Some(promoted(&ptt, &hotkey, at));
                                        pending_release = None;
                                        publish_latched(&app, &active);
                                        continue;
                                    }
                                    WriteTakeover::Drop => {
                                        active = None;
                                        pending_release = None;
                                    }
                                }
                            }

                            // Mouse buttons don't auto-repeat. Keep both clicks even
                            // if the release and second press are already queued.
                            // Write for me toggles whatever its keys.
                            let shape = if write {
                                HotkeyShape::KeyCombo
                            } else {
                                hotkey_shape(&hotkey, kind)
                            };
                            let is_mouse = shape == HotkeyShape::MouseButton;

                            // Require the gesture only on entry to the email lesson.
                            // A recording started elsewhere must still finish normally
                            // when setup gains focus.
                            let mut first_tap = None;
                            if !pressed {
                                if let Some(tap) = practice_tap.as_mut() {
                                    tap.release(&binding_id, at);
                                    continue;
                                }
                            } else if !active.as_ref().is_some_and(|g| g.machine.has_session()) {
                                let previous = practice_tap.take();
                                if let Some(required) = crate::actions::practice_double_tap(&app) {
                                    active = None;
                                    pending_release = None;
                                    if required != binding_id {
                                        crate::actions::Practice::Interrupted.emit(&app);
                                        continue;
                                    }
                                    let grace = if is_mouse {
                                        Duration::ZERO
                                    } else {
                                        RELEASE_GRACE
                                    };
                                    first_tap = previous
                                        .filter(|tap| tap.completes(&binding_id, at, grace));
                                    if first_tap.is_none() {
                                        practice_tap = Some(PracticeTap::new(binding_id, at));
                                        crate::actions::Practice::FirstTap.emit(&app);
                                        continue;
                                    }
                                }
                            }

                            let mode = if push_to_talk {
                                TriggerMode::Hold
                            } else {
                                TriggerMode::Toggle
                            };
                            let incoming = ActiveGesture {
                                write_hold,
                                dictated_by: dictated_by.clone(),
                                binding_id,
                                hotkey,
                                shape,
                                mode,
                                machine: match first_tap {
                                    Some(tap) => {
                                        GestureMachine::after_practice_tap(shape, mode, tap)
                                    }
                                    None => GestureMachine::new(shape, mode),
                                },
                            };
                            let Some(gesture) = route_input(
                                &mut active,
                                &mut pending_release,
                                incoming,
                                pressed,
                                at,
                            ) else {
                                continue;
                            };

                            let was_latched = gesture.machine.is_latched();
                            let actions = gesture.machine.handle(input, at);
                            apply_actions(&app, gesture, actions);
                            // A request that did not start leaves the editor
                            // as it was.
                            if dictated_by.is_some() {
                                crate::write::not_dictating_into_editor(&app);
                            }
                            // A second tap can turn the ongoing hold into a hands-free
                            // recording without starting a second session.
                            if !was_latched
                                && gesture.machine.is_latched()
                                && recording_practice(&app)
                            {
                                crate::actions::Practice::Latched.emit(&app);
                            }
                        }
                        Command::WriteTypeInstead { run, heard } => {
                            // Only the request that was clicked, while it
                            // still listens. Anything started since goes on.
                            if active
                                .as_ref()
                                .is_some_and(|gesture| gesture.binding_id != WRITE_ID)
                            {
                                continue;
                            }
                            let Some(edit) = crate::write::take_listening(&app, run, heard) else {
                                continue;
                            };
                            practice_tap = None;
                            cancel(&app);
                            pending_release = None;
                            active = None;
                            crate::write::open_editor_with(&app, edit);
                        }
                        request @ (Command::CancelPractice | Command::CancelRequested) => {
                            practice_tap = None;
                            if matches!(request, Command::CancelPractice)
                                && !recording_practice(&app)
                            {
                                continue;
                            }
                            // User input follows queue order: an Escape queued
                            // after a start must cancel that newly started capture.
                            cancel(&app);
                            pending_release = None;
                            active = None;
                        }
                        Command::Pause(reply) => {
                            // Never while a dictation records or is
                            // transcribed, so none is lost.
                            let busy = crate::tray::is_busy(&app)
                                || app.state::<Arc<AudioRecordingManager>>().is_recording();
                            if !busy {
                                crate::pause::mark_paused();
                                practice_tap = None;
                                // A tap waiting for its second press starts nothing.
                                pending_release = None;
                                active = None;
                            }
                            let _ = reply.send(!busy);
                        }
                        Command::ClaimRetry(generation, reply) => {
                            let audio = app.state::<Arc<AudioRecordingManager>>();
                            let claim =
                                if audio.was_cancelled_since(generation) || audio.is_recording() {
                                    Ok(None)
                                } else {
                                    app.state::<Arc<RecoverableDictationStore>>()
                                        .take()
                                        .map(|failed| {
                                            let generation = audio.invalidate_processing();
                                            // Arm before replying, so a fast retry cannot
                                            // finish before its Escape registration is queued.
                                            crate::shortcut::register_cancel_shortcut(&app);
                                            Some((failed, generation))
                                        })
                                        .ok_or_else(|| {
                                            "No failed dictation is available to retry".to_string()
                                        })
                                };
                            if let Err(Ok(Some((_, generation)))) = reply.send(claim) {
                                app.state::<TranscriptionCoordinator>()
                                    .notify_processing_finished(generation);
                            }
                        }
                        Command::Cancel(generation) => {
                            clear_finished_gesture(
                                &mut active,
                                &mut pending_release,
                                generation,
                                app.state::<Arc<AudioRecordingManager>>()
                                    .cancel_generation(),
                            );
                        }
                        Command::RecordingFailed(generation) => {
                            let audio = app.state::<Arc<AudioRecordingManager>>();
                            if audio.mark_recording_for_reopen(generation) {
                                // Serialized with shortcut starts: a delayed failure
                                // cannot cancel a newer recording using the same binding.
                                cancel(&app);
                                pending_release = None;
                                active = None;
                            }
                        }
                        Command::Finish(expected) => {
                            // The overlay's accept (✓) button commits the current
                            // dictation the same way a toggle-off / hold-release
                            // does: run the stop pipeline and mark the machine busy
                            // until ProcessingFinished clears it. Only meaningful
                            // while a recording is actually live.
                            let recording = app
                                .try_state::<Arc<AudioRecordingManager>>()
                                .is_some_and(|audio| {
                                    audio.is_recording()
                                        && expected.is_none_or(|generation| {
                                            !audio.was_cancelled_since(generation)
                                        })
                                });
                            if recording {
                                pending_release = None;
                                if let Some(gesture) = active.as_mut() {
                                    finish(&app, gesture);
                                }
                            }
                        }
                        Command::FinishAndSend => {
                            // Release the shortcut before injecting the paste and
                            // Enter, even when the shortcut itself is Enter.
                            if ON_DEMAND_SEND && send_shortcut.take().is_none() {
                                continue;
                            }
                            let recording = app
                                .try_state::<Arc<AudioRecordingManager>>()
                                .is_some_and(|audio| audio.is_recording());
                            if let Some(gesture) = active.as_mut().filter(|_| recording) {
                                let marked = app
                                    .state::<Arc<DictationSessionStore>>()
                                    .send_after_paste(&gesture.binding_id);
                                if marked {
                                    pending_release = None;
                                    finish(&app, gesture);
                                }
                            }
                        }
                        Command::StopPhrase(generation, stop_phrase) => {
                            // Ends the dictation `generation` as its finishing
                            // press would, only while it records hands-free.
                            // A held press, or a dictation already ended or
                            // replaced, records on or stays as it is.
                            let recording = app
                                .try_state::<Arc<AudioRecordingManager>>()
                                .is_some_and(|audio| {
                                    audio.is_recording() && !audio.was_cancelled_since(generation)
                                });
                            if let Some(gesture) = active
                                .as_mut()
                                .filter(|gesture| recording && ends_with_stop_phrase(gesture))
                            {
                                info!("The Stop Phrase ended a hands-free dictation");
                                stop_phrase.mark_ended();
                                finish(&app, gesture);
                            }
                        }
                        key @ (Command::OtherKeyDown(at) | Command::ToggleBar(at)) => {
                            if matches!(key, Command::ToggleBar(_)) {
                                if !crate::pause::accepts_input() {
                                    continue;
                                }
                                crate::shortcut::toggle_talkmate_bar(&app);
                                // A spoken hold keeps recording. Otherwise B
                                // interrupts its Option/Alt prefix just like
                                // an ordinary keyboard shortcut.
                                let editor = active
                                    .as_ref()
                                    .is_some_and(ActiveGesture::holding_editor_prefix);
                                let held = active
                                    .as_ref()
                                    .is_some_and(|g| !is_hands_free(g) && g.machine.is_held());
                                if (editor || held)
                                    && app
                                        .state::<Arc<AudioRecordingManager>>()
                                        .current_recording()
                                        .is_some_and(|live| crate::write::has_spoken(&live))
                                {
                                    continue;
                                }
                                if editor {
                                    // Cancellation restores the typed request.
                                    cancel(&app);
                                    pending_release = None;
                                    active = None;
                                }
                            }
                            practice_tap = None;
                            other_key_down(&mut active, &mut pending_release, at, |g, actions| {
                                apply_actions(&app, g, actions)
                            });
                        }
                        Command::ProcessingFinished(generation) => {
                            if let Some(actions) = processing_finished(
                                &mut active,
                                &mut pending_release,
                                generation,
                                app.state::<Arc<AudioRecordingManager>>()
                                    .cancel_generation(),
                                Instant::now(),
                            ) {
                                if let Some(gesture) = active.as_mut() {
                                    apply_actions(&app, gesture, actions);
                                }
                                // A replayed recording owns Escape now.
                                if !active.as_ref().is_some_and(|g| g.machine.is_dictating()) {
                                    crate::shortcut::unregister_cancel_shortcut(&app);
                                }
                            }
                        }
                    }
                    publish_latched(&app, &active);
                }
            }));
            if let Err(panic) = result {
                error!("Transcription coordinator panicked: {panic:?}");
            }
        });
        Self { tx }
    }

    /// CLI, signals and menu actions have no physical key-up.
    pub fn toggle(&self, binding_id: &str, source: &str) {
        for input in [GestureInput::BindingPressed, GestureInput::BindingReleased] {
            self.send_input(
                binding_id,
                source,
                input,
                false,
                TranscribeHotkeyKind::Standard,
            );
        }
    }

    pub fn send_input(
        &self,
        binding_id: &str,
        hotkey: &str,
        input: GestureInput,
        push_to_talk: bool,
        kind: TranscribeHotkeyKind,
    ) {
        if self
            .tx
            .send(Command::Input {
                at: Instant::now(),
                binding_id: binding_id.into(),
                hotkey: hotkey.into(),
                input,
                push_to_talk,
                kind,
            })
            .is_err()
        {
            warn!("Transcription coordinator channel closed");
        }
    }

    /// Pauses TalkMate on the thread that starts every dictation, unless one
    /// runs. Returns whether it paused. Blocks until the thread answers.
    pub fn pause(&self) -> bool {
        let (reply, answer) = mpsc::channel();
        if self.tx.send(Command::Pause(reply)).is_err() {
            warn!("Transcription coordinator channel closed");
            return false;
        }
        answer.recv().unwrap_or(false)
    }

    pub fn cancel_practice(&self) {
        let _ = self.tx.send(Command::CancelPractice);
    }

    pub fn request_cancel(&self) {
        let _ = self.tx.send(Command::CancelRequested);
    }

    /// Write for me's request card was clicked while listening as `run`:
    /// its recording stops unheard and the editor opens, if that request
    /// still listens once earlier input is handled.
    pub fn write_type_instead(&self, run: u64, heard: String) {
        let _ = self.tx.send(Command::WriteTypeInstead { run, heard });
    }

    /// Claim ownership on the same thread as starts and cancellation, before
    /// the retry prepares models asynchronously.
    pub async fn claim_retry(&self, generation: u64) -> RetryClaim {
        let (reply, result) = tokio::sync::oneshot::channel();
        self.tx
            .send(Command::ClaimRetry(generation, reply))
            .map_err(|_| "Dictation coordinator is unavailable".to_string())?;
        result
            .await
            .map_err(|_| "Dictation coordinator stopped before retry".to_string())?
    }

    pub fn notify_cancel(&self, generation: u64) {
        let _ = self.tx.send(Command::Cancel(generation));
    }

    /// Commit the active dictation from the UI (overlay accept button), as if the
    /// user had toggled the hotkey off / released a hold.
    pub fn notify_finish(&self) {
        let _ = self.tx.send(Command::Finish(None));
    }

    /// A live session must end before the service closes its connection.
    /// A late timer must never finish the next dictation.
    pub fn finish_after(&self, generation: u64, delay: std::time::Duration) {
        let tx = self.tx.clone();
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(delay).await;
            let _ = tx.send(Command::Finish(Some(generation)));
        });
    }

    /// The Paste and send shortcut was pressed.
    pub fn notify_finish_and_send(&self) {
        let _ = self.tx.send(Command::FinishAndSend);
    }

    /// The Stop Phrase was heard in the dictation `generation`.
    pub fn notify_stop_phrase(&self, generation: u64, stop_phrase: Arc<StopPhraseWatch>) {
        let _ = self.tx.send(Command::StopPhrase(generation, stop_phrase));
    }

    pub fn notify_other_key_down(&self) {
        let _ = self.tx.send(Command::OtherKeyDown(Instant::now()));
    }

    pub fn toggle_bar(&self) {
        let _ = self.tx.send(Command::ToggleBar(Instant::now()));
    }

    pub fn dictation_heard(&self, generation: u64) {
        let _ = self.tx.send(Command::DictationHeard(generation));
    }

    pub fn switch_to_write(&self, generation: u64) {
        let _ = self.tx.send(Command::SwitchToWrite(generation));
    }

    pub fn notify_processing_finished(&self, generation: u64) {
        let _ = self.tx.send(Command::ProcessingFinished(generation));
    }

    pub fn notify_recording_failed(&self, generation: u64) {
        let _ = self.tx.send(Command::RecordingFailed(generation));
    }
}

fn recording_practice(app: &AppHandle) -> bool {
    app.state::<Arc<DictationSessionStore>>()
        .recording_practice()
}

fn cancel(app: &AppHandle) {
    if crate::actions::ONBOARDING_PRACTICE
        .lock()
        .unwrap()
        .is_some()
    {
        crate::actions::Practice::Cancelled.emit(app);
    }
    crate::utils::cancel_current_operation_now(app);
}

/// What a Write for me press does to the gesture before it.
#[derive(Debug, PartialEq, Eq)]
enum WriteTakeover {
    /// Nothing: no gesture, or one Write for me waits for as usual.
    Keep,
    /// A failed start or an interrupted hold left an idle gesture.
    Drop,
    /// A Push to talk hold that records: its dictation becomes the request,
    /// with the words already said ([`promoted`]).
    Promote,
}

/// A direct Write shortcut can take over an existing hold. The temporary
/// W command has its own route for both held and hands-free recordings.
fn write_takeover(active: Option<&ActiveGesture>) -> WriteTakeover {
    let Some(gesture) = active.filter(|gesture| {
        PUSH_TO_TALK_SLOTS.contains(&gesture.binding_id.as_str())
            && gesture.mode == TriggerMode::Hold
    }) else {
        return WriteTakeover::Keep;
    };
    if gesture.machine.is_held() && gesture.machine.is_dictating() {
        WriteTakeover::Promote
    } else if !gesture.machine.has_session() {
        WriteTakeover::Drop
    } else {
        WriteTakeover::Keep
    }
}

/// The Write for me request a held Push to talk dictation became when
/// `hotkey` went down at `at`. It already records, so nothing starts. As a
/// request started from its chord, it finishes when Push to talk is let go,
/// unless both were only tapped: then it records hands-free. The hold counts
/// from the Push to talk press, so W pressed late in a dictation finishes on
/// release.
fn promoted(ptt: &ActiveGesture, hotkey: &str, at: Instant) -> ActiveGesture {
    let mut hold = WriteHold::new(Some(ptt), hotkey, at);
    if hold.release_id == ptt.binding_id {
        hold.started = Some(ptt.machine.held_since().unwrap_or(at));
    }
    let (shape, mode) = (HotkeyShape::KeyCombo, TriggerMode::Toggle);
    let mut machine = GestureMachine::new(shape, mode);
    // The press that would start the request: its recording is the
    // dictation's.
    let _ = machine.handle(GestureInput::BindingPressed, at);
    ActiveGesture {
        binding_id: WRITE_ID.to_owned(),
        hotkey: hotkey.to_owned(),
        shape,
        mode,
        machine,
        write_hold: Some(hold),
        dictated_by: None,
    }
}

// Keep the registered chord through W-up and any repeats. Otherwise Windows
// may infer a release of a swallowed Alt, or a second Ctrl+W may close a tab.
fn keep_write_key(active: Option<&ActiveGesture>) -> bool {
    active.is_some_and(|g| g.machine.is_dictating() && (g.machine.is_held() || is_hands_free(g)))
}

// Only the first W can change the destination of this recording.
fn can_switch(active: Option<&ActiveGesture>) -> bool {
    keep_write_key(active) && active.is_some_and(|g| g.binding_id != WRITE_ID)
}

/// W changes the destination of the current recording, never its stop key.
fn switched_request(gesture: &ActiveGesture, at: Instant) -> ActiveGesture {
    let mut request = promoted(gesture, "w", at);
    // The switch handles W-up separately. Leave the toggle ready for
    // the next press of the original dictation shortcut.
    request.machine.handle(GestureInput::BindingReleased, at);
    if is_hands_free(gesture) {
        request.write_hold = None;
        request.dictated_by = Some(gesture.binding_id.clone());
    } else {
        request.write_hold = Some(WriteHold {
            release_id: gesture.binding_id.clone(),
            started: None,
        });
    }
    request
}

/// Whether `binding_id` is the dictation shortcut driving the request.
fn drives_request(active: Option<&ActiveGesture>, binding_id: &str) -> bool {
    active.and_then(|gesture| gesture.dictated_by.as_deref()) == Some(binding_id)
}

/// Whether pressing `binding_id` may dictate into the Write for me editor:
/// a dictation shortcut, with nothing recording or being processed.
fn may_dictate_into_editor(
    active: Option<&ActiveGesture>,
    binding_id: &str,
    pressed: bool,
) -> bool {
    pressed
        && binding_id != WRITE_ID
        && is_transcribe_binding(binding_id)
        && !active.is_some_and(|gesture| gesture.machine.has_session())
}

/// The Stop Phrase ends a hands-free dictation. A request never ends with
/// it, also one that was a dictation until W was pressed.
fn ends_with_stop_phrase(gesture: &ActiveGesture) -> bool {
    gesture.binding_id != WRITE_ID && is_hands_free(gesture)
}

/// Returns the gesture that handles this input now, if any. Only a press can
/// become the active gesture: a key released after its recording has finished
/// would leave an idle gesture that blocks every other binding.
fn route_input<'a>(
    active: &'a mut Option<ActiveGesture>,
    pending_release: &mut Option<PendingRelease>,
    incoming: ActiveGesture,
    pressed: bool,
    now: Instant,
) -> Option<&'a mut ActiveGesture> {
    // A failed Write start has no finish guard. The next attempt must
    // pick up its own dictation shortcut and release time, even though
    // both attempts are routed to the same Write action.
    if pressed
        && active.as_ref().is_some_and(|gesture| {
            (gesture.binding_id != incoming.binding_id || gesture.binding_id == WRITE_ID)
                && !gesture.machine.has_session()
        })
    {
        *active = None;
        *pending_release = None;
    }
    if active
        .as_ref()
        .is_some_and(|gesture| gesture.binding_id != incoming.binding_id)
    {
        debug!(
            "Ignoring '{}' while another dictation binding is active",
            incoming.binding_id
        );
        return None;
    }

    // Deferred even without an active gesture, so a key still held after its
    // recording ended cannot start another one by auto-repeating.
    let deferred = !RELEASE_GRACE.is_zero()
        && !pressed
        && incoming.mode == TriggerMode::Hold
        && incoming.shape != HotkeyShape::MouseButton;
    if deferred {
        *pending_release = Some(PendingRelease {
            binding_id: incoming.binding_id.clone(),
            at: now,
            deadline: now + RELEASE_GRACE,
        });
    }

    if let Some(gesture) = active.as_mut() {
        if gesture.shape != incoming.shape || gesture.mode != incoming.mode {
            gesture.shape = incoming.shape;
            gesture.mode = incoming.mode;
            gesture.machine = incoming.machine;
        }
        gesture.hotkey = incoming.hotkey;
    } else if pressed {
        *active = Some(incoming);
    }
    active.as_mut().filter(|_| !deferred)
}

/// Only a matching completion may release Escape or start queued input.
/// Write requests own editor and selection state that ends with the request.
fn processing_finished(
    active: &mut Option<ActiveGesture>,
    pending_release: &mut Option<PendingRelease>,
    generation: u64,
    current: u64,
    at: Instant,
) -> Option<Vec<GestureAction>> {
    if generation != current {
        return None;
    }
    let released = pending_release.take();
    if let Some(gesture) = active.as_mut().filter(|g| g.binding_id != WRITE_ID) {
        if let Some(release) = released.filter(|p| p.binding_id == gesture.binding_id) {
            gesture
                .machine
                .handle(GestureInput::BindingReleased, release.at);
        }
        let actions = gesture
            .machine
            .handle(GestureInput::PipelineBusy(false), at);
        if !actions.is_empty() {
            return Some(actions);
        }
    }
    *active = None;
    Some(Vec::new())
}

fn clear_finished_gesture(
    active: &mut Option<ActiveGesture>,
    pending_release: &mut Option<PendingRelease>,
    finished_generation: u64,
    current_generation: u64,
) -> bool {
    if finished_generation != current_generation {
        return false;
    }
    *pending_release = None;
    *active = None;
    true
}

/// Tell the capsule whether the dictation is hands-free (started by a toggle
/// shortcut, or a hold that was double-tap latched): only then does it show
/// its cancel and accept controls.
fn publish_latched(app: &AppHandle, active: &Option<ActiveGesture>) {
    let latched = active.as_ref().is_some_and(is_hands_free);
    crate::overlay::set_overlay_latched(app, latched);
}

/// Whether the dictation records hands-free: started by a toggle shortcut,
/// or a hold that was double-tap latched.
fn is_hands_free(gesture: &ActiveGesture) -> bool {
    gesture.mode == TriggerMode::Toggle || gesture.machine.is_latched()
}

/// Ends the recording dictation the way a toggle-off or hold-release does:
/// runs the stop pipeline and marks the machine busy until
/// ProcessingFinished clears it.
fn finish(app: &AppHandle, gesture: &mut ActiveGesture) {
    if !gesture.machine.is_dictating() {
        return;
    }
    gesture.write_hold = None;
    if let Some(handler) = ACTION_MAP.get("transcribe") {
        handler.stop(app, &gesture.binding_id, &gesture.hotkey);
        gesture
            .machine
            .handle(GestureInput::PipelineBusy(true), Instant::now());
    }
}

fn apply_actions(app: &AppHandle, gesture: &mut ActiveGesture, actions: Vec<GestureAction>) {
    for action in actions {
        match action {
            GestureAction::StartDictation => {
                let Some(handler) = ACTION_MAP.get("transcribe") else {
                    warn!("No action for '{}'", gesture.binding_id);
                    continue;
                };
                handler.start(app, &gesture.binding_id, &gesture.hotkey);
                if !app
                    .try_state::<Arc<AudioRecordingManager>>()
                    .is_some_and(|audio| audio.is_recording())
                {
                    gesture.machine = GestureMachine::new(gesture.shape, gesture.mode);
                    gesture.dictated_by = None;
                    gesture.write_hold = None;
                }
            }
            GestureAction::StopDictation => {
                if let Some(handler) = ACTION_MAP.get("transcribe") {
                    handler.stop(app, &gesture.binding_id, &gesture.hotkey);
                    gesture
                        .machine
                        .handle(GestureInput::PipelineBusy(true), Instant::now());
                }
            }
            GestureAction::CancelDictation => {
                // A short tap or an interrupted hold is different from Escape.
                let practice = recording_practice(app);
                crate::utils::cancel_current_operation_now(app);
                if practice {
                    crate::actions::Practice::Interrupted.emit(app);
                }
            }
        }
    }
}

fn hotkey_shape(hotkey: &str, kind: TranscribeHotkeyKind) -> HotkeyShape {
    use handy_keys::{Hotkey, Key};

    if kind == TranscribeHotkeyKind::DoubleTapModifier {
        return HotkeyShape::DoubleTapModifier;
    }

    let Ok(binding) = hotkey.parse::<Hotkey>() else {
        return HotkeyShape::KeyCombo;
    };
    match binding.key {
        None => HotkeyShape::HoldModifiers,
        Some(Key::MouseMiddle | Key::MouseX1 | Key::MouseX2) if binding.modifiers.is_empty() => {
            HotkeyShape::MouseButton
        }
        _ => HotkeyShape::KeyCombo,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use GestureAction::StartDictation;

    fn gesture(binding_id: &str, hotkey: &str, mode: TriggerMode) -> ActiveGesture {
        let shape = hotkey_shape(hotkey, TranscribeHotkeyKind::Standard);
        ActiveGesture {
            write_hold: None,
            dictated_by: None,
            binding_id: binding_id.into(),
            hotkey: hotkey.into(),
            shape,
            mode,
            machine: GestureMachine::new(shape, mode),
        }
    }

    /// Routes one key edge and returns what it makes the recorder do.
    fn edge(
        active: &mut Option<ActiveGesture>,
        pending_release: &mut Option<PendingRelease>,
        incoming: ActiveGesture,
        pressed: bool,
        now: Instant,
    ) -> Vec<GestureAction> {
        let input = if pressed {
            GestureInput::BindingPressed
        } else {
            GestureInput::BindingReleased
        };
        route_input(active, pending_release, incoming, pressed, now)
            .map(|gesture| gesture.machine.handle(input, now))
            .unwrap_or_default()
    }

    #[test]
    fn two_external_toggles_start_then_stop() {
        for (binding, source) in [
            ("transcribe", "CLI"),
            ("transcribe", "SIGUSR2"),
            (WRITE_ID, "Tray menu"),
        ] {
            let (tx, rx) = mpsc::channel();
            let coordinator = TranscriptionCoordinator { tx };
            let (mut active, mut pending) = (None, None);
            coordinator.toggle(binding, source);
            coordinator.toggle(binding, source);
            let mut actions = Vec::new();
            for command in rx.try_iter() {
                let Command::Input {
                    binding_id,
                    hotkey,
                    at,
                    input,
                    push_to_talk,
                    ..
                } = command
                else {
                    panic!("expected input")
                };
                assert!(!push_to_talk);
                actions.extend(edge(
                    &mut active,
                    &mut pending,
                    gesture(&binding_id, &hotkey, TriggerMode::Toggle),
                    input == GestureInput::BindingPressed,
                    at,
                ));
            }
            assert_eq!(
                actions,
                [StartDictation, GestureAction::StopDictation],
                "{source}"
            );
        }
    }

    #[test]
    fn a_queued_second_press_latches_even_if_startup_took_longer_than_both_taps() {
        let start = Instant::now() - Duration::from_secs(1);
        let second = start + DOUBLE_TAP_INTERVAL;
        let mut active = None;
        let mut pending = None;
        let key = || gesture("push_to_talk", "alt_left", TriggerMode::Hold);
        assert_eq!(
            edge(&mut active, &mut pending, key(), true, start),
            [StartDictation]
        );
        assert!(edge(
            &mut active,
            &mut pending,
            key(),
            false,
            start + Duration::from_millis(100)
        )
        .is_empty());
        deliver_release(&mut active, &mut pending, second, |_, actions| {
            assert!(actions.is_empty())
        });
        assert!(pending.is_none());
        assert!(edge(&mut active, &mut pending, key(), true, second).is_empty());
        assert!(active.unwrap().machine.is_latched());
    }

    #[test]
    fn repeat_grace_never_extends_the_physical_hold() {
        let start = Instant::now();
        let release = start + Duration::from_millis(149);
        let mut active = Some(gesture("push_to_talk", "ctrl+space", TriggerMode::Hold));
        active
            .as_mut()
            .unwrap()
            .machine
            .handle(GestureInput::BindingPressed, start);
        let deadline = release + Duration::from_millis(50);
        let mut pending = Some(PendingRelease {
            binding_id: "push_to_talk".into(),
            at: release,
            deadline,
        });
        deliver_release(
            &mut active,
            &mut pending,
            deadline - Duration::from_millis(1),
            |_, _| panic!("inside grace"),
        );
        let mut out = Vec::new();
        deliver_release(&mut active, &mut pending, deadline, |_, actions| {
            out = actions
        });
        assert_eq!(out, [GestureAction::CancelDictation]);
    }

    #[test]
    fn the_bar_chord_interrupts_push_to_talk_without_pasting_or_latching() {
        let start = Instant::now();
        let mut active = None;
        let mut pending = None;
        let hold = || gesture("push_to_talk", "alt_left", TriggerMode::Hold);
        for delay in [0, 120] {
            let at = start + Duration::from_millis(delay);
            assert_eq!(
                edge(&mut active, &mut pending, hold(), true, at),
                [StartDictation]
            );
            let mut actions = Vec::new();
            other_key_down(&mut active, &mut pending, at, |_, out| actions.extend(out));
            assert_eq!(actions, [GestureAction::CancelDictation]);
            assert!(edge(&mut active, &mut pending, hold(), false, at).is_empty());
            deliver_release(&mut active, &mut pending, at + RELEASE_GRACE, |_, out| {
                assert!(out.is_empty());
            });
            assert!(!active.as_ref().unwrap().machine.has_session());
        }
    }

    #[test]
    fn queued_typing_after_repeat_grace_cannot_cancel_a_finished_hold() {
        let start = Instant::now();
        let mut active = None;
        let mut pending = None;
        let hold = || gesture("push_to_talk", "alt_left", TriggerMode::Hold);
        assert_eq!(
            edge(&mut active, &mut pending, hold(), true, start),
            [StartDictation]
        );
        let at = start + Duration::from_millis(500);
        let deadline = at + Duration::from_millis(50);
        pending = Some(PendingRelease {
            binding_id: "push_to_talk".into(),
            at,
            deadline,
        });
        let mut out = Vec::new();
        other_key_down(&mut active, &mut pending, deadline, |_, actions| {
            out.extend(actions)
        });
        assert_eq!(out, [GestureAction::StopDictation]);
        assert!(pending.is_none());
    }

    #[test]
    fn completion_replays_only_outstanding_presses_of_the_current_recording() {
        use TriggerMode::{Hold, Toggle};
        for (binding, mode, edges, expected) in [
            ("push_to_talk", Hold, &[true][..], Some(StartDictation)),
            ("push_to_talk", Hold, &[true, false], None),
            ("hands_free", Toggle, &[true, false], Some(StartDictation)),
            ("hands_free", Toggle, &[true, false, true, false], None),
            (WRITE_ID, Toggle, &[true, false], None),
        ] {
            let now = Instant::now();
            let key = || gesture(binding, "ctrl+space", mode);
            let mut active = Some(key());
            let mut pending = None;
            let machine = &mut active.as_mut().unwrap().machine;
            machine.handle(GestureInput::BindingPressed, now);
            machine.handle(GestureInput::PipelineBusy(true), now);
            machine.handle(GestureInput::BindingReleased, now);
            for &pressed in edges {
                assert!(edge(&mut active, &mut pending, key(), pressed, now).is_empty());
            }
            assert!(processing_finished(&mut active, &mut pending, 1, 2, now).is_none());
            let out = processing_finished(&mut active, &mut pending, 2, 2, now).unwrap();
            assert_eq!(out, expected.into_iter().collect::<Vec<_>>());
            assert_eq!(active.is_some(), expected.is_some());
            assert!(pending.is_none());
            if let Some(gesture) = active.as_mut() {
                assert_eq!(gesture.machine.is_held(), mode == Hold);
                assert_eq!(is_hands_free(gesture), mode == Toggle);
                let stop = if mode == Hold {
                    GestureInput::BindingReleased
                } else {
                    GestureInput::BindingPressed
                };
                assert_eq!(
                    gesture.machine.handle(stop, now + Duration::from_secs(1)),
                    [GestureAction::StopDictation]
                );
            }
        }
    }

    #[test]
    fn key_released_after_its_recording_finished_does_not_block_other_bindings() {
        use TriggerMode::{Hold, Toggle};
        let now = Instant::now();
        for (finished, finished_mode) in [("hands_free", Toggle), ("push_to_talk", Hold)] {
            for (next, hotkey, mode) in [
                ("hands_free_2", "ctrl+shift+d", Toggle),
                ("push_to_talk", "option", Hold),
            ] {
                let (mut active, mut pending) = (None, None);
                let key = || gesture(finished, "ctrl+space", finished_mode);
                assert_eq!(edge(&mut active, &mut pending, key(), true, now).len(), 1);
                if finished_mode == Toggle {
                    assert!(edge(&mut active, &mut pending, key(), false, now).is_empty());
                    assert_eq!(
                        edge(&mut active, &mut pending, key(), true, now),
                        [GestureAction::StopDictation]
                    );
                }
                // The silent recording ends while the key is still down.
                assert!(clear_finished_gesture(&mut active, &mut pending, 1, 1));

                assert!(edge(&mut active, &mut pending, key(), false, now).is_empty());
                assert!(active.is_none(), "{finished}");
                assert_eq!(
                    edge(
                        &mut active,
                        &mut pending,
                        gesture(next, hotkey, mode),
                        true,
                        now
                    ),
                    [StartDictation],
                    "{finished} then {next}"
                );
                let current = active.as_ref().unwrap();
                assert_eq!(current.machine.is_held(), mode == Hold);
                assert_eq!(is_hands_free(current), mode == Toggle);
            }
        }
    }

    /// Write for me as the handler sends it: hands-free, its chord a combo.
    fn write(hotkey: &str) -> ActiveGesture {
        ActiveGesture {
            write_hold: None,
            dictated_by: None,
            binding_id: WRITE_ID.into(),
            hotkey: hotkey.into(),
            shape: HotkeyShape::KeyCombo,
            mode: TriggerMode::Toggle,
            machine: GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Toggle),
        }
    }

    #[test]
    fn w_keeps_the_original_stop_key_and_never_needs_its_own_release() {
        let now = Instant::now();
        assert!(!can_switch(None));
        for key in ["mousex1", "alt_left", "ctrl_left", "ctrl+space"] {
            let mut hold = gesture("push_to_talk", key, TriggerMode::Hold);
            assert!(!can_switch(Some(&hold)));
            hold.machine.handle(GestureInput::BindingPressed, now);
            assert!(can_switch(Some(&hold)));
            let mut request = switched_request(&hold, now);
            assert!(keep_write_key(Some(&request)));
            assert!(!can_switch(Some(&request)));
            assert!(!request.released_write_hold(WRITE_ID, now));
            assert!(request.released_write_hold("push_to_talk", now));
            request
                .machine
                .handle(GestureInput::PipelineBusy(true), now);
            assert!(!keep_write_key(Some(&request)));
        }

        let mut free = gesture("hands_free_2", "ctrl+space", TriggerMode::Toggle);
        free.machine.handle(GestureInput::BindingPressed, now);
        free.machine.handle(GestureInput::BindingReleased, now);
        assert!(can_switch(Some(&free)));
        let mut request = switched_request(&free, now);
        assert!(drives_request(Some(&request), "hands_free_2"));
        assert!(keep_write_key(Some(&request)));
        assert!(!can_switch(Some(&request)));
        assert_eq!(
            request.machine.handle(GestureInput::BindingPressed, now),
            [GestureAction::StopDictation]
        );
        assert!(!keep_write_key(Some(&request)));
        free.machine.handle(GestureInput::BindingPressed, now);
        assert!(!can_switch(Some(&free)));
    }

    #[test]
    fn w_works_in_a_latched_recording_but_not_between_taps() {
        let now = Instant::now();
        let mut hold = gesture("push_to_talk", "mousex1", TriggerMode::Hold);
        hold.machine.handle(GestureInput::BindingPressed, now);
        hold.machine.handle(GestureInput::BindingReleased, now);
        assert!(!can_switch(Some(&hold)));
        hold.machine.handle(GestureInput::BindingPressed, now);
        hold.machine.handle(GestureInput::BindingReleased, now);
        assert!(hold.machine.is_latched());
        assert!(can_switch(Some(&hold)));
        let mut request = switched_request(&hold, now);
        assert!(drives_request(Some(&request), "push_to_talk"));
        assert!(!request.released_write_hold("push_to_talk", now));
        assert_eq!(
            request.machine.handle(GestureInput::BindingPressed, now),
            [GestureAction::StopDictation]
        );
    }

    #[test]
    fn a_write_tap_keeps_listening_until_the_next_press() {
        let now = Instant::now();
        let (mut active, mut pending) = (None, None);
        assert_eq!(
            edge(&mut active, &mut pending, write("ctrl+alt+w"), true, now),
            [StartDictation]
        );
        let later = now + Duration::from_millis(90);
        let request = active.as_mut().unwrap();
        request.write_hold = Some(WriteHold::new(None, "ctrl+alt+w", now));
        assert!(!request.released_write_hold(WRITE_ID, later));
        assert!(edge(&mut active, &mut pending, write("ctrl+alt+w"), false, later).is_empty());
        assert!(pending.is_none());
        assert!(is_hands_free(active.as_ref().unwrap()));
        assert_eq!(
            edge(&mut active, &mut pending, write("ctrl+alt+w"), true, later),
            [GestureAction::StopDictation]
        );
    }

    /// Push to talk held since `start`, recording, as W goes down at `w`:
    /// the request it becomes.
    fn promote_at(ptt: &str, start: Instant, w: Instant) -> Option<ActiveGesture> {
        let (mut active, mut pending) = (None, None);
        let hold = gesture("push_to_talk", ptt, TriggerMode::Hold);
        assert_eq!(
            edge(&mut active, &mut pending, hold, true, start),
            [StartDictation]
        );
        assert_eq!(
            write_takeover(active.as_ref()),
            WriteTakeover::Promote,
            "{ptt}"
        );
        Some(promoted(active.as_ref().unwrap(), &format!("{ptt}+w"), w))
    }

    #[test]
    fn a_tapped_chord_turns_push_to_talk_into_a_hands_free_request() {
        use TriggerMode::Hold;
        let now = Instant::now();
        for ptt in ["ctrl+space", "mousex1", "option"] {
            let mut pending = None;
            let hold = || gesture("push_to_talk", ptt, Hold);
            let chord = format!("{ptt}+w");
            // The dictation's recording is the request's: nothing starts.
            let mut active = promote_at(ptt, now, now);
            let request = active.as_mut().unwrap();
            assert_eq!(request.binding_id, WRITE_ID);
            assert!(request.machine.is_dictating(), "{ptt}");
            assert!(!request.released_write_hold(WRITE_ID, now));
            // Both let go at once: hands-free.
            let tapped = now + Duration::from_millis(90);
            assert!(
                !request.released_write_hold("push_to_talk", tapped),
                "{ptt}"
            );
            assert!(is_hands_free(request));
            // Letting go of W and of Push to talk changes nothing, and Push
            // to talk cannot start a dictation over the request.
            assert!(edge(&mut active, &mut pending, write(&chord), false, now).is_empty());
            assert!(edge(&mut active, &mut pending, hold(), false, now).is_empty());
            assert!(pending.is_none(), "{ptt}");
            assert!(edge(&mut active, &mut pending, hold(), true, now).is_empty());
            assert!(edge(&mut active, &mut pending, hold(), false, now).is_empty());
            assert_eq!(active.as_ref().unwrap().binding_id, WRITE_ID);
            // The next press of the chord finishes the request.
            assert_eq!(
                edge(&mut active, &mut pending, write(&chord), true, now),
                [GestureAction::StopDictation]
            );
        }
    }

    #[test]
    fn a_dictation_that_becomes_a_request_finishes_when_push_to_talk_is_let_go() {
        let start = Instant::now();
        let w = start + Duration::from_secs(2);
        for ptt in ["ctrl+space", "mousex1", "option"] {
            let mut request = promote_at(ptt, start, w).unwrap();
            // W comes up first: the request still records.
            assert!(!request.released_write_hold(WRITE_ID, w));
            assert!(request
                .machine
                .handle(GestureInput::BindingReleased, w)
                .is_empty());
            // Let go at once after two seconds of dictation: it is a hold,
            // counted from the Push to talk press, and finishes once.
            let release = w + Duration::from_millis(20);
            assert!(
                request.released_write_hold("push_to_talk", release),
                "{ptt}"
            );
            assert!(!request.released_write_hold("push_to_talk", release));
        }
    }

    #[test]
    fn only_a_recording_hold_becomes_a_request() {
        // A hold whose start was refused was reset, and records nothing.
        let refused = gesture("push_to_talk", "ctrl+space", TriggerMode::Hold);
        // Drop only the idle gesture so it cannot block the new request.
        assert_eq!(write_takeover(Some(&refused)), WriteTakeover::Drop);
        // A custom Write for me shortcut, not the Push to talk chord, holds
        // on its own keys.
        let start = Instant::now();
        let mut hold = gesture("push_to_talk", "ctrl+space", TriggerMode::Hold);
        hold.machine.handle(GestureInput::BindingPressed, start);
        let w = start + Duration::from_secs(2);
        let mut request = promoted(&hold, "f13", w);
        assert!(!request.released_write_hold("push_to_talk", w));
        assert!(!request.released_write_hold(WRITE_ID, w + Duration::from_millis(20)));
    }

    /// The request a dictation shortcut started from the editor, as the
    /// coordinator makes it.
    fn dictated(by: &str, hotkey: &str, ptt: bool, at: Instant) -> ActiveGesture {
        let mut request = write(hotkey);
        request.dictated_by = Some(by.into());
        request.write_hold = ptt.then(|| WriteHold::new(None, hotkey, at));
        request
    }

    #[test]
    fn an_editor_hold_starts_on_the_shared_modifier_and_finishes_on_release() {
        let now = Instant::now();
        for key in ["alt_left", "option"] {
            let mut request = dictated("push_to_talk", key, true, now);
            assert_eq!(
                request
                    .machine
                    .handle(GestureInput::ChordPrefixPressed, now),
                [StartDictation]
            );
            assert!(request.holding_editor_prefix());
            assert!(request.released_write_hold(WRITE_ID, now + Duration::from_secs(1)));
            request.machine.handle(
                GestureInput::PipelineBusy(true),
                now + Duration::from_secs(1),
            );
            assert!(!request.holding_editor_prefix());
        }
    }

    #[test]
    fn the_bar_chord_does_not_discard_a_hands_free_editor_request() {
        use GestureInput::{BindingReleased, ChordPrefixPressed, OtherKeyDown};
        let now = Instant::now();
        let mut request = dictated("hands_free", "option", false, now);
        assert_eq!(
            request.machine.handle(ChordPrefixPressed, now),
            [StartDictation]
        );
        assert!(request.holding_editor_prefix());
        assert!(request.machine.handle(BindingReleased, now).is_empty());
        assert!(!request.holding_editor_prefix());
        assert!(request.machine.handle(ChordPrefixPressed, now).is_empty());
        assert!(!request.holding_editor_prefix());
        assert!(request.machine.handle(OtherKeyDown, now).is_empty());
        assert!(request.machine.handle(BindingReleased, now).is_empty());
        assert!(request.machine.is_dictating());
    }

    #[test]
    fn a_retried_editor_dictation_tracks_the_new_hold_and_release() {
        let start = Instant::now();
        let mut active = Some(write("ctrl+alt+w"));
        let mut pending = None;
        let next = dictated("push_to_talk", "mousex1", true, start);
        assert_eq!(
            edge(&mut active, &mut pending, next, true, start),
            [StartDictation]
        );
        assert!(drives_request(active.as_ref(), "push_to_talk"));
        let request = active.as_mut().unwrap();
        assert!(request.released_write_hold(WRITE_ID, start + Duration::from_secs(1)));
        assert!(!request.released_write_hold(WRITE_ID, start + Duration::from_secs(1)));
    }

    #[test]
    fn a_dictation_shortcut_drives_the_request_it_started_from_the_editor() {
        let now = Instant::now();
        let end = now + Duration::from_secs(2);
        // Only a dictation shortcut, with nothing recording, dictates into
        // the editor.
        assert!(may_dictate_into_editor(None, "push_to_talk", true));
        assert!(may_dictate_into_editor(None, "hands_free", true));
        assert!(!may_dictate_into_editor(None, "push_to_talk", false));
        assert!(!may_dictate_into_editor(None, WRITE_ID, true));
        let mut busy = gesture("hands_free", "ctrl+shift+d", TriggerMode::Toggle);
        busy.machine.handle(GestureInput::BindingPressed, now);
        assert!(!may_dictate_into_editor(Some(&busy), "push_to_talk", true));

        // Push to talk held, then let go: the request finishes, once.
        let mut request = dictated("push_to_talk", "ctrl+space", true, now);
        assert!(drives_request(Some(&request), "push_to_talk"));
        assert!(!drives_request(Some(&request), "hands_free"));
        assert_eq!(
            request.machine.handle(GestureInput::BindingPressed, now),
            [StartDictation]
        );
        assert!(request.released_write_hold(WRITE_ID, end));
        assert!(!request.released_write_hold(WRITE_ID, end));

        // Push to talk tapped: hands-free, until its next press.
        let mut active = None;
        let mut pending = None;
        let tap = now + Duration::from_millis(80);
        assert_eq!(
            edge(
                &mut active,
                &mut pending,
                dictated("push_to_talk", "ctrl+space", true, now),
                true,
                now
            ),
            [StartDictation]
        );
        assert!(!active.as_mut().unwrap().released_write_hold(WRITE_ID, tap));
        assert!(edge(&mut active, &mut pending, write("ctrl+space"), false, tap).is_empty());
        assert!(is_hands_free(active.as_ref().unwrap()));
        assert_eq!(
            edge(&mut active, &mut pending, write("ctrl+space"), true, end),
            [GestureAction::StopDictation]
        );

        // Hands-free: letting go changes nothing; the W chord, like its
        // next press, finishes it.
        let mut active = None;
        let mut pending = None;
        assert_eq!(
            edge(
                &mut active,
                &mut pending,
                dictated("hands_free", "ctrl+shift+d", false, now),
                true,
                now
            ),
            [StartDictation]
        );
        assert!(!active.as_mut().unwrap().released_write_hold(WRITE_ID, end));
        assert!(edge(&mut active, &mut pending, write("ctrl+shift+d"), false, end).is_empty());
        assert_eq!(
            edge(&mut active, &mut pending, write("ctrl+space+w"), true, end),
            [GestureAction::StopDictation]
        );
        // A Write for me request, so the send shortcut is never armed.
        assert_eq!(active.as_ref().unwrap().binding_id, WRITE_ID);
    }

    #[test]
    fn the_stop_phrase_never_ends_a_request() {
        let now = Instant::now();
        let mut free = gesture("hands_free", "ctrl+shift+d", TriggerMode::Toggle);
        free.machine.handle(GestureInput::BindingPressed, now);
        assert!(ends_with_stop_phrase(&free));
        let request = promote_at("ctrl+space", now, now).unwrap();
        assert!(is_hands_free(&request));
        assert!(!ends_with_stop_phrase(&request));
    }

    #[test]
    fn releasing_the_held_key_finishes_a_write_request_once_even_if_w_came_up_first() {
        let start = Instant::now();
        let end = start + Duration::from_secs(2);
        for ptt in ["mousex1", "alt_left", "ctrl+space"] {
            let hold = gesture("push_to_talk", ptt, TriggerMode::Hold);
            let chord = format!("{ptt}+w");
            let mut request = write(&chord);
            request.write_hold = Some(WriteHold::new(Some(&hold), &chord, start));
            request.machine.handle(GestureInput::BindingPressed, start);
            assert!(!request.released_write_hold(WRITE_ID, start + Duration::from_millis(50)));
            request.machine.handle(
                GestureInput::BindingReleased,
                start + Duration::from_millis(50),
            );
            assert!(request.released_write_hold("push_to_talk", end));
            assert!(!request.released_write_hold("push_to_talk", end));
        }
    }

    #[test]
    fn holding_a_custom_write_shortcut_ends_on_its_own_release() {
        let now = Instant::now();
        let mut request = write("f13");
        request.write_hold = Some(WriteHold::new(None, "f13", now));
        request.machine.handle(GestureInput::BindingPressed, now);
        assert!(request.released_write_hold(WRITE_ID, now + DOUBLE_TAP_INTERVAL));
    }

    #[test]
    fn only_a_held_push_to_talk_gives_way_to_write_for_me() {
        use GestureInput::{BindingPressed, BindingReleased, OtherKeyDown};
        let now = Instant::now();
        assert_eq!(write_takeover(None), WriteTakeover::Keep);
        // A modifier hold already stopped itself when W went down.
        let mut modifier = gesture("push_to_talk", "option", TriggerMode::Hold);
        modifier.machine.handle(BindingPressed, now);
        modifier.machine.handle(OtherKeyDown, now);
        assert_eq!(write_takeover(Some(&modifier)), WriteTakeover::Drop);
        // A released dictation being processed is left to finish.
        let mut released = gesture("push_to_talk", "ctrl+space", TriggerMode::Hold);
        released.machine.handle(BindingPressed, now);
        released
            .machine
            .handle(BindingReleased, now + Duration::from_secs(2));
        released.machine.handle(
            GestureInput::PipelineBusy(true),
            now + Duration::from_secs(2),
        );
        assert_eq!(write_takeover(Some(&released)), WriteTakeover::Keep);
        // Hands-free dictation and Write for me itself are not Push to talk.
        let mut free = gesture("hands_free", "ctrl+shift+d", TriggerMode::Toggle);
        free.machine.handle(BindingPressed, now);
        assert_eq!(write_takeover(Some(&free)), WriteTakeover::Keep);
        let mut request = write("ctrl+alt+w");
        request.machine.handle(BindingPressed, now);
        assert_eq!(write_takeover(Some(&request)), WriteTakeover::Keep);
    }

    #[test]
    fn only_platforms_with_repeat_grace_defer_a_late_hold_release() {
        let now = Instant::now();
        let (mut active, mut pending) = (None, None);
        let key = gesture("push_to_talk", "ctrl+space", TriggerMode::Hold);
        assert!(edge(&mut active, &mut pending, key, false, now).is_empty());
        if RELEASE_GRACE.is_zero() {
            assert!(pending.is_none());
        } else {
            let pending = pending.expect("deferred release");
            assert_eq!(pending.binding_id, "push_to_talk");
            assert_eq!(pending.deadline, now + RELEASE_GRACE);
        }
    }

    #[test]
    fn a_failed_write_start_does_not_block_the_next_push_to_talk() {
        let now = Instant::now();
        let mut active = Some(write("mousex1+w"));
        let mut pending = None;
        let hold = || gesture("push_to_talk", "mousex1", TriggerMode::Hold);
        assert_eq!(
            edge(&mut active, &mut pending, hold(), true, now),
            [StartDictation]
        );
        assert_eq!(
            edge(
                &mut active,
                &mut pending,
                hold(),
                false,
                now + Duration::from_secs(2)
            ),
            [GestureAction::StopDictation]
        );
    }

    #[test]
    fn recording_or_processing_gesture_keeps_other_bindings_out() {
        let now = Instant::now();
        let (mut active, mut pending) = (None, None);
        let key = || gesture("hands_free", "ctrl+space", TriggerMode::Toggle);
        let other = || gesture("hands_free_2", "ctrl+shift+d", TriggerMode::Toggle);
        assert_eq!(
            edge(&mut active, &mut pending, key(), true, now),
            [StartDictation]
        );
        assert!(edge(&mut active, &mut pending, other(), true, now).is_empty());
        // Its own release is handled, so the next press stops the recording.
        assert!(edge(&mut active, &mut pending, key(), false, now).is_empty());
        assert_eq!(
            edge(&mut active, &mut pending, key(), true, now),
            [GestureAction::StopDictation]
        );
        let owner = active.as_mut().expect("active gesture");
        owner.machine.handle(GestureInput::PipelineBusy(true), now);
        assert!(edge(&mut active, &mut pending, other(), true, now).is_empty());
        assert!(edge(&mut active, &mut pending, other(), false, now).is_empty());
        assert!(pending.is_none());
        assert_eq!(active.expect("active gesture").binding_id, "hands_free");
    }

    #[test]
    fn cancelled_attempt_completion_keeps_new_recording_and_pending_release() {
        let mut active = Some(ActiveGesture {
            write_hold: None,
            dictated_by: None,
            binding_id: "transcribe".into(),
            hotkey: "alt+space".into(),
            shape: HotkeyShape::KeyCombo,
            mode: TriggerMode::Hold,
            machine: GestureMachine::new(HotkeyShape::KeyCombo, TriggerMode::Hold),
        });
        let mut pending_release = Some(PendingRelease {
            binding_id: "transcribe".into(),
            at: Instant::now(),
            deadline: Instant::now(),
        });

        assert!(!clear_finished_gesture(
            &mut active,
            &mut pending_release,
            1,
            3
        ));
        assert!(active.is_some());
        assert!(pending_release.is_some());
        assert!(clear_finished_gesture(
            &mut active,
            &mut pending_release,
            3,
            3
        ));
        assert!(active.is_none());
        assert!(pending_release.is_none());
    }

    #[test]
    fn modifier_only_bindings_are_hold_shapes() {
        assert_eq!(
            hotkey_shape("option", TranscribeHotkeyKind::Standard),
            HotkeyShape::HoldModifiers
        );
        assert_eq!(
            hotkey_shape("ctrl+shift", TranscribeHotkeyKind::Standard),
            HotkeyShape::HoldModifiers
        );
        // Windows' default holds only the left Alt, and still double-taps.
        for sided in ["alt_left", "shift_right", "ctrl_left+option_right"] {
            assert_eq!(
                hotkey_shape(sided, TranscribeHotkeyKind::Standard),
                HotkeyShape::HoldModifiers,
                "{sided}"
            );
        }
    }

    #[test]
    fn mouse_push_to_talk_double_tap_keeps_recording_until_the_next_press() {
        use GestureInput::{BindingPressed, BindingReleased};
        for button in ["mousex1", "mousex2", "mousemiddle"] {
            let shape = hotkey_shape(button, TranscribeHotkeyKind::Standard);
            let mut machine = GestureMachine::new(shape, TriggerMode::Hold);
            let start = Instant::now();
            let at = |ms| start + Duration::from_millis(ms);
            assert_eq!(machine.handle(BindingPressed, start), vec![StartDictation]);
            assert_eq!(machine.held_since(), Some(start));
            assert!(!machine.is_latched());
            assert!(machine.handle(BindingReleased, at(60)).is_empty());
            assert!(machine.handle(BindingPressed, at(180)).is_empty());
            assert!(machine.handle(BindingReleased, at(230)).is_empty());
            assert!(machine.tick(at(400)).is_empty());
            assert!(machine.is_latched(), "{button}");
            assert_eq!(
                machine.handle(BindingPressed, at(900)),
                vec![GestureAction::StopDictation]
            );
        }
    }

    #[test]
    fn bindings_with_a_key_are_key_combos() {
        for binding in ["option+space", "ctrl+mousex1", "f13"] {
            assert_eq!(
                hotkey_shape(binding, TranscribeHotkeyKind::Standard),
                HotkeyShape::KeyCombo
            );
        }
    }

    #[test]
    fn explicit_double_tap_kind_wins_over_binding_shape() {
        assert_eq!(
            hotkey_shape("option", TranscribeHotkeyKind::DoubleTapModifier),
            HotkeyShape::DoubleTapModifier
        );
    }
}
