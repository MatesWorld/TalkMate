use super::playback::Playback;
use crate::audio_toolkit::audio::{ReleaseTail, BLUETOOTH_SETTLE_CAP, MAX_RELEASE_TAIL};
use crate::audio_toolkit::{
    list_input_devices,
    vad::{
        SmoothedVad, VAD_OFFLINE_HANGOVER_FRAMES, VAD_ONSET_FRAMES, VAD_PREFILL_FRAMES,
        VAD_THRESHOLD,
    },
    AudioRecorder, LiveRecording, SileroVad, VadPolicy,
};
use crate::helpers::clamshell;
use crate::settings::{get_settings, write_settings, AppSettings};
use crate::utils;
use log::{debug, error, info, trace, warn};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::Manager;

enum RecordingState {
    Idle,
    Recording {
        binding_id: String,
        live: Arc<LiveRecording>,
    },
    Stopping,
}

impl RecordingState {
    /// Change who may stop this recording without touching the recorder,
    /// the captured samples or the cancellation generation.
    fn transfer(&mut self, from: &str, to: &str) -> Option<Arc<LiveRecording>> {
        let Self::Recording { binding_id, live } = self else {
            return None;
        };
        if binding_id != from {
            return None;
        }
        *binding_id = to.to_owned();
        Some(Arc::clone(live))
    }
}

/// Result of resolving the persisted preference to a live cpal device.
/// A missing preferred device uses the system default temporarily.
struct MicrophoneResolution {
    device: Option<cpal::Device>,
    using_fallback: bool,
}

/* ──────────────────────────────────────────────────────────────── */

pub(crate) fn recording_vad(app: &tauri::AppHandle) -> anyhow::Result<SmoothedVad> {
    let path = app.path().resolve(
        "resources/models/silero-vad-v6.2-F32.gguf",
        tauri::path::BaseDirectory::Resource,
    )?;
    Ok(SmoothedVad::new(
        Box::new(SileroVad::new(path, VAD_THRESHOLD)?),
        VAD_PREFILL_FRAMES,
        VAD_OFFLINE_HANGOVER_FRAMES,
        VAD_ONSET_FRAMES,
    ))
}

fn create_audio_recorder(
    app_handle: &tauri::AppHandle,
    selected_channel: Option<u16>,
) -> Result<AudioRecorder, anyhow::Error> {
    // Recorder with a spectrum-level callback that forwards level updates to
    // the frontend.
    let mut recorder = AudioRecorder::new()
        .map_err(|e| anyhow::anyhow!("Failed to create AudioRecorder: {}", e))?
        .with_selected_channel(selected_channel)
        .with_level_callback({
            let app_handle = app_handle.clone();
            move |levels| {
                utils::emit_levels(&app_handle, &levels);
            }
        });

    // VAD is an efficiency, not a prerequisite for dictation. If its model is
    // missing or cannot load on this platform, capture every frame instead.
    match recording_vad(app_handle) {
        Ok(vad) => recorder = recorder.with_vad(Box::new(vad), VAD_OFFLINE_HANGOVER_FRAMES),
        Err(error) => warn!("VAD unavailable; recording will fail open: {error}"),
    }

    Ok(recorder)
}

/* ──────────────────────────────────────────────────────────────── */

/// One recording session's first-sample notification. Waiting on this never
/// blocks the shortcut coordinator: callers hand it to a dedicated worker.
pub struct RecordingReadiness {
    receiver: mpsc::Receiver<()>,
    generation: u64,
    deadline: Instant,
    live: Arc<LiveRecording>,
    /// Set for a Bluetooth microphone: how long after the start it may wait
    /// for real sound (see [`RecordingReadiness::wait_for_sound`]).
    bluetooth_settle: Option<(Instant, Duration)>,
}

const FIRST_AUDIO_TIMEOUT: Duration = Duration::from_secs(5);
/// How often a wait on captured audio looks at it again.
const AUDIO_POLL: Duration = Duration::from_millis(10);
/// How long past its cap a release tail waits for the stream to deliver it.
const TAIL_DELIVERY_GRACE: Duration = Duration::from_millis(100);

impl RecordingReadiness {
    pub fn wait(self) -> Result<(), String> {
        self.receiver
            .recv_timeout(self.deadline.saturating_duration_since(Instant::now()))
            .map_err(|error| match error {
                mpsc::RecvTimeoutError::Timeout => {
                    "Microphone did not deliver audio within 5 seconds".to_string()
                }
                mpsc::RecvTimeoutError::Disconnected => {
                    "Microphone stopped before delivering audio".to_string()
                }
            })?;
        self.wait_for_sound();
        Ok(())
    }

    /// A Bluetooth headset switching into its call profile delivers
    /// near-digital silence for up to ~1.5 s. Its start tone waits for the
    /// first audio above that silence, so the user does not speak into it,
    /// or until the cap in a room that quiet, or until the recording ends.
    fn wait_for_sound(&self) {
        if self.live.resumed_from_standby() {
            return;
        }
        let Some((started, cap)) = self.bluetooth_settle else {
            return;
        };
        let mut read = 0;
        while started.elapsed() < cap {
            let heard = self.live.sample_count();
            match self.live.carries_sound_since(read) {
                Some(false) => {}
                Some(true) | None => return,
            }
            read = heard;
            std::thread::sleep(AUDIO_POLL);
        }
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    /// The audio this recording has captured so far.
    pub fn live_recording(&self) -> Arc<LiveRecording> {
        Arc::clone(&self.live)
    }
}

#[derive(Clone)]
pub struct AudioRecordingManager {
    /// Never assign through this directly — route every write through
    /// `set_state()`, which keeps `recording_active` in sync.
    state: Arc<Mutex<RecordingState>>,
    app_handle: tauri::AppHandle,

    recorder: Arc<Mutex<Option<AudioRecorder>>>,
    is_open: Arc<Mutex<bool>>,
    /// Accessed while holding `is_open`. Recheck the preference before reusing
    /// a paused fallback stream so a reconnected microphone takes over.
    using_fallback: Arc<Mutex<bool>>,
    is_recording: Arc<Mutex<bool>>,
    playback: Arc<Mutex<Playback>>,
    #[cfg(target_os = "macos")]
    exiting: Arc<AtomicBool>,
    #[cfg(target_os = "macos")]
    microphone_watch: Arc<std::sync::OnceLock<std::thread::Thread>>,
    close_generation: Arc<AtomicU64>,
    cancel_generation: Arc<AtomicU64>,
    /// Lock-free mirror of "is the state in {Recording, Stopping}",
    /// maintained by `set_state()`. The hot-path `is_recording()` reads THIS
    /// instead of the std `state` mutex, so a UI poll can no longer deadlock
    /// the main/webview thread when a worker holds `state` across a slow
    /// CoreAudio open/close.
    recording_active: Arc<AtomicBool>,
    /// Invalidates asynchronous first-sample UI/chime work when a recording is
    /// stopped or cancelled. This prevents a slow device from producing a late
    /// "ready" indication for a session the user already ended.
    capture_generation: Arc<AtomicU64>,
    /// Resolution of a *named* microphone (selected or clamshell) to its cpal
    /// device, cached so on-demand recording starts skip the full device
    /// enumeration (~40-110ms). Keyed by the resolved name, so a settings
    /// change misses naturally; cleared when an open fails (device unplugged)
    /// so the retry re-enumerates. The system-default case is never cached —
    /// the recorder resolves the current default itself, cheaply.
    cached_device: Arc<Mutex<Option<(String, cpal::Device)>>>,
}

impl AudioRecordingManager {
    /* ---------- construction ------------------------------------------------ */

    pub fn new(app: &tauri::AppHandle) -> Result<Self, anyhow::Error> {
        let manager = Self {
            state: Arc::new(Mutex::new(RecordingState::Idle)),
            app_handle: app.clone(),

            recorder: Arc::new(Mutex::new(None)),
            is_open: Arc::new(Mutex::new(false)),
            using_fallback: Arc::new(Mutex::new(false)),
            is_recording: Arc::new(Mutex::new(false)),
            playback: Arc::default(),
            #[cfg(target_os = "macos")]
            exiting: Arc::default(),
            #[cfg(target_os = "macos")]
            microphone_watch: Arc::default(),
            close_generation: Arc::new(AtomicU64::new(0)),
            cancel_generation: Arc::new(AtomicU64::new(0)),
            recording_active: Arc::new(AtomicBool::new(false)),
            capture_generation: Arc::new(AtomicU64::new(0)),
            cached_device: Arc::new(Mutex::new(None)),
        };

        Ok(manager)
    }

    /* ---------- helper methods --------------------------------------------- */

    /// The persisted microphone preference currently in effect. Only runs the
    /// clamshell probe (an `ioreg` subprocess, ~10-20ms) when a clamshell
    /// microphone is actually configured.
    fn desired_microphone<'a>(&self, settings: &'a AppSettings) -> Option<&'a str> {
        if Self::uses_clamshell_microphone(settings) {
            return settings.clamshell_microphone.as_deref();
        }
        settings.selected_microphone.as_deref()
    }

    pub fn uses_clamshell_microphone(settings: &AppSettings) -> bool {
        settings.clamshell_microphone.is_some() && clamshell::is_clamshell().unwrap_or(false)
    }

    pub fn invalidate_device_cache(&self) {
        *self.cached_device.lock().unwrap() = None;
    }

    /// Setup checks the same effective microphone as the next dictation.
    pub fn microphone_for_check(&self, settings: &AppSettings) -> Option<cpal::Device> {
        self.invalidate_device_cache();
        self.resolve_microphone_device(settings).device
    }

    fn resolve_microphone_device(&self, settings: &AppSettings) -> MicrophoneResolution {
        let Some(device_name) = self.desired_microphone(settings) else {
            debug!("device resolve: no mic configured -> system default");
            return MicrophoneResolution {
                device: None,
                using_fallback: false,
            };
        };

        // Cache hit: skip the full enumeration. A stale device (unplugged)
        // fails at open, where the caller invalidates and retries fresh.
        if let Some((cached_name, device)) = self.cached_device.lock().unwrap().as_ref() {
            if *cached_name == device_name {
                debug!("device resolve: cache hit for '{}'", device_name);
                return MicrophoneResolution {
                    device: Some(device.clone()),
                    using_fallback: false,
                };
            }
        }

        // Keep the saved preference even when the device is missing or device
        // enumeration fails. Only cache a match, so fallback is retried later.
        let enumerate_started = Instant::now();
        let device = match list_input_devices() {
            Ok(devices) => devices
                .into_iter()
                .find(|d| d.name == device_name)
                .map(|d| d.device),
            Err(e) => {
                debug!("Failed to list devices, using default: {}", e);
                None
            }
        };
        debug!(
            "device resolve: enumerate={:?} (found={})",
            enumerate_started.elapsed(),
            device.is_some()
        );
        if let Some(d) = &device {
            *self.cached_device.lock().unwrap() = Some((device_name.to_string(), d.clone()));
        }

        MicrophoneResolution {
            using_fallback: device.is_none(),
            device,
        }
    }

    /* ---------- microphone life-cycle -------------------------------------- */

    pub fn adjust_playback(&self, generation: u64) {
        let sound = get_settings(&self.app_handle).dictation_sound;
        let mut playback = self.playback.lock().unwrap();
        // Stop and cancel invalidate the generation before taking this lock.
        // A delayed start chime can never lower audio after restoration.
        if self.is_recording_readiness_current(generation) {
            playback.start(sound);
        }
    }

    pub fn shutdown_playback(&self) {
        self.capture_generation.fetch_add(1, Ordering::AcqRel);
        self.playback.lock().unwrap().shutdown();
        #[cfg(target_os = "macos")]
        {
            self.exiting.store(true, Ordering::Release);
            self.close_microphone_stream();
        }
    }

    pub fn preload_vad(&self) -> Result<(), anyhow::Error> {
        let mut recorder_opt = self.recorder.lock().unwrap();
        if recorder_opt.is_none() {
            let settings = get_settings(&self.app_handle);
            *recorder_opt = Some(create_audio_recorder(
                &self.app_handle,
                settings.selected_channel,
            )?);
        }
        Ok(())
    }

    pub fn start_microphone_stream(&self) -> Result<(), anyhow::Error> {
        self.prepare_microphone_stream(false)
    }

    /// Follow the default microphone between dictations. All changes run
    /// under the same idle lock as a manual microphone change. Never release
    /// the headset under an active capture, including its final samples.
    #[cfg(target_os = "macos")]
    pub fn watch_microphone(manager: &Arc<Self>) {
        let weak = Arc::downgrade(manager);
        let worker = std::thread::spawn(move || {
            // Only re-prepare on unlock if we actually released a headset.
            // The watcher starts before onboarding and must not open a mic.
            let mut resume = false;
            let mut delay = Duration::from_millis(100);
            loop {
                std::thread::park_timeout(delay);
                let Some(manager) = weak.upgrade() else {
                    break;
                };
                if manager.exiting.load(Ordering::Acquire) {
                    break;
                }
                delay = Duration::from_secs(2);
                if crate::pause::is_paused() || manager.is_recording() {
                    resume = false;
                    continue;
                }
                if !resume && !*manager.is_open.lock().unwrap() {
                    continue;
                }
                let awake = crate::audio_toolkit::audio::airpods::mac_active();
                let Ok(state) = manager.state.try_lock() else {
                    delay = Duration::from_millis(100);
                    continue;
                };
                if !matches!(*state, RecordingState::Idle) {
                    continue;
                }
                if !awake {
                    let held = manager
                        .recorder
                        .lock()
                        .unwrap()
                        .as_mut()
                        .is_some_and(|r| r.stereo_session().is_some());
                    if held {
                        manager.close_microphone_stream();
                        resume = true;
                    }
                    continue;
                }
                let mut prepare = std::mem::take(&mut resume);
                let mut release = false;
                if let Some(rec) = manager.recorder.lock().unwrap().as_mut() {
                    prepare |= rec.needs_reopen();
                    if let Some(session) = rec.stereo_session().filter(|_| !prepare) {
                        let now = Instant::now();
                        if session.settle(now) {
                            delay = Duration::from_millis(100);
                        }
                        release = session.idle(now);
                    }
                }
                if prepare {
                    if let Err(error) = manager.start_microphone_stream() {
                        debug!("Microphone preparation skipped: {error:#}");
                    }
                } else if release {
                    manager.close_microphone_stream();
                }
            }
        });
        let _ = manager.microphone_watch.set(worker.thread().clone());
    }

    // Check for the driver's cached volume during the short window after a
    // switch, even when the user chooses a new microphone between polls.
    #[cfg(target_os = "macos")]
    fn wake_microphone_watch(&self) {
        if let Some(worker) = self.microphone_watch.get() {
            worker.unpark();
        }
    }

    /// Closes the stream kept ready between dictations, so the system shows
    /// the microphone free (TalkMate paused). A recording keeps its stream.
    /// The next preparation opens a new one.
    pub fn release_microphone_stream(&self) {
        let state = self.state.lock().unwrap();
        if matches!(*state, RecordingState::Idle) {
            self.close_microphone_stream();
        }
    }

    /// The caller holds `state` while idle, so no capture starts meanwhile.
    fn close_microphone_stream(&self) {
        let mut open = self.is_open.lock().unwrap();
        if !*open {
            return;
        }
        self.finish_playback_before_device_change();
        if let Some(rec) = self.recorder.lock().unwrap().as_mut() {
            if let Err(error) = rec.close() {
                warn!("Could not close the prepared microphone stream: {error}");
            }
        }
        *self.is_recording.lock().unwrap() = false;
        *open = false;
        info!("Prepared microphone stream closed");
    }

    fn finish_playback_before_device_change(&self) {
        // Finish restoring the user's volume before a headset can snapshot it
        // or carry a temporary lower/mute setting into the music profile.
        #[cfg(target_os = "macos")]
        self.playback.lock().unwrap().shutdown();
        #[cfg(not(target_os = "macos"))]
        self.playback.lock().unwrap().stop();
    }

    /// Only recording start may restore a preference on a healthy paused
    /// stream. Its caller holds `state` while idle, preventing capture races.
    fn prepare_microphone_stream(&self, restore_preferred: bool) -> Result<(), anyhow::Error> {
        let mut open_flag = self.is_open.lock().unwrap();
        #[cfg(target_os = "macos")]
        if self.exiting.load(Ordering::Acquire) {
            anyhow::bail!("TalkMate is exiting");
        }
        // A launch or resume worker can reach this lock after Pause closed the stream.
        if crate::pause::is_paused() {
            return Ok(());
        }
        if *open_flag {
            // `is_open` only records that we opened a stream at some point, not
            // that one is still running. If capture has since failed (mic
            // unplugged mid-session, USB dropout), rebuild it before the next
            // recording instead of handing the caller a stalled recorder.
            let needs_reopen =
                self.recorder.lock().unwrap().as_ref().is_some_and(|rec| {
                    rec.needs_reopen() || (restore_preferred && rec.retry_stereo())
                });

            if !needs_reopen {
                // Never interrupt capture to restore a preferred microphone.
                // A healthy preferred/default stream needs no device discovery.
                if !restore_preferred
                    || !*self.using_fallback.lock().unwrap()
                    || self
                        .resolve_microphone_device(&get_settings(&self.app_handle))
                        .device
                        .is_none()
                {
                    trace!("Microphone stream already prepared");
                    return Ok(());
                }
                info!("Preferred microphone is available again; rebuilding paused stream");
            } else {
                warn!("Microphone stream needs reopening (device disconnected or default changed)");
            }

            // Close under `is_open` so another preparation cannot reuse this stream.
            self.finish_playback_before_device_change();
            if let Some(rec) = self.recorder.lock().unwrap().as_mut() {
                let _ = rec.close();
            }
            *self.is_recording.lock().unwrap() = false;
            *open_flag = false;
            if needs_reopen {
                self.invalidate_device_cache();
            }
            // Fall through to the same fresh resolution and fallback path used
            // when an on-demand stream opens after its device was unplugged.
        }

        let start_time = Instant::now();

        // Get the selected device from settings, considering clamshell mode.
        // No pre-flight enumeration here: when nothing is configured the
        // recorder resolves the system default itself, and a machine with no
        // input devices at all fails inside open() with the same
        // "No input device found" error this used to check for.
        let settings = get_settings(&self.app_handle);
        let resolve_started = Instant::now();
        let mut resolution = self.resolve_microphone_device(&settings);
        #[cfg(target_os = "macos")]
        if !restore_preferred
            && crate::audio_toolkit::audio::airpods::defer_preparation(resolution.device.as_ref())
        {
            return Ok(());
        }
        let resolve_elapsed = resolve_started.elapsed();

        // Ensure VAD is loaded if it wasn't for whatever reason
        let vad_started = Instant::now();
        self.preload_vad()?;
        let vad_elapsed = vad_started.elapsed();

        let open_started = Instant::now();
        let mut recorder_opt = self.recorder.lock().unwrap();
        if let Some(rec) = recorder_opt.as_mut() {
            let first_open = rec.open_prepared(resolution.device.clone());
            if let Err(first_err) = first_open {
                // A cached device or config may have gone stale (unplugged,
                // rate/format changed). Re-resolve from a fresh enumeration and
                // retry once before surfacing the error.
                warn!("Recorder open failed ({first_err}); re-resolving device and retrying once");
                self.invalidate_device_cache();
                resolution = self.resolve_microphone_device(&settings);
                rec.open_prepared(resolution.device.clone())
                    .map_err(|e| anyhow::anyhow!("Failed to open recorder: {}", e))?;
            }
        }
        debug!(
            "mic stream breakdown: device_resolve={:?} vad_ensure={:?} open={:?}",
            resolve_elapsed,
            vad_elapsed,
            open_started.elapsed()
        );
        drop(recorder_opt);

        *open_flag = true;
        #[cfg(target_os = "macos")]
        self.wake_microphone_watch();
        *self.using_fallback.lock().unwrap() = resolution.using_fallback;
        info!(
            "Microphone resolved: preferred={:?}, system_default_fallback={}",
            self.desired_microphone(&settings),
            resolution.using_fallback
        );
        // The stream is fully built but paused until recording starts.
        info!("Microphone stream prepared in {:?}", start_time.elapsed());
        Ok(())
    }

    /* ---------- recording --------------------------------------------------- */

    /// The one place `state` is written. Derives `recording_active` (the
    /// lock-free mirror read by `is_recording()`) from the new value itself,
    /// so the two can never drift: a new `RecordingState` variant only needs
    /// its active-set membership decided here, once.
    fn set_state(&self, guard: &mut RecordingState, new_state: RecordingState) {
        *guard = new_state;
        #[cfg(target_os = "macos")]
        if matches!(*guard, RecordingState::Idle) {
            if let Some(rec) = self.recorder.lock().unwrap().as_mut() {
                if let Some(session) = rec.stereo_session() {
                    session.used(Instant::now());
                }
            }
        }
        self.recording_active.store(
            matches!(
                *guard,
                RecordingState::Recording { .. } | RecordingState::Stopping
            ),
            Ordering::SeqCst,
        );
    }

    pub fn try_start_recording(
        &self,
        binding_id: &str,
        vad_policy: VadPolicy,
    ) -> Result<RecordingReadiness, String> {
        let mut state = self.state.lock().unwrap();

        if let RecordingState::Idle = *state {
            // Invalidate any stale lifecycle work before capture begins.
            self.close_generation.fetch_add(1, Ordering::SeqCst);
            // Prepare capture and restore a reconnected preference while idle.
            if let Err(e) = self.prepare_microphone_stream(true) {
                let msg = format!("{e}");
                error!("Failed to open microphone stream: {msg}");
                return Err(msg);
            }

            if let Some(rec) = self.recorder.lock().unwrap().as_ref() {
                match rec.start(vad_policy) {
                    Ok((receiver, live)) => {
                        let bluetooth_settle = rec
                            .waits_for_bluetooth_sound()
                            .then(|| (Instant::now(), BLUETOOTH_SETTLE_CAP));
                        let generation = self.capture_generation.fetch_add(1, Ordering::AcqRel) + 1;
                        *self.is_recording.lock().unwrap() = true;
                        self.set_state(
                            &mut state,
                            RecordingState::Recording {
                                binding_id: binding_id.to_string(),
                                live: Arc::clone(&live),
                            },
                        );
                        debug!("Recording requested for binding {binding_id}");
                        return Ok(RecordingReadiness {
                            receiver,
                            generation,
                            deadline: Instant::now() + FIRST_AUDIO_TIMEOUT,
                            live,
                            bluetooth_settle,
                        });
                    }
                    Err(error) => return Err(format!("Failed to start recorder: {error}")),
                }
            }
            Err("Recorder not available".to_string())
        } else {
            Err("Already recording".to_string())
        }
    }

    pub fn update_selected_device(
        &self,
        device_name: Option<String>,
        clamshell: bool,
    ) -> Result<(), anyhow::Error> {
        self.update_input_settings(move |settings| {
            if clamshell {
                settings.clamshell_microphone = device_name;
            } else {
                settings.selected_microphone = device_name;
            }
        })
    }

    pub fn update_selected_channel(
        &self,
        selected_channel: Option<u16>,
    ) -> Result<(), anyhow::Error> {
        self.update_input_settings(|settings| settings.selected_channel = selected_channel)
    }

    /// Keep the working stream and saved preferences until the replacement opens.
    /// All input changes share the recording lock, so they cannot interrupt capture.
    fn update_input_settings(
        &self,
        update: impl FnOnce(&mut AppSettings),
    ) -> Result<(), anyhow::Error> {
        let state = self.state.lock().unwrap();
        if !matches!(*state, RecordingState::Idle) {
            anyhow::bail!("Cannot change microphone settings while recording");
        }
        let previous = get_settings(&self.app_handle);
        let mut next = previous.clone();
        update(&mut next);
        let device_changed = self.desired_microphone(&previous) != self.desired_microphone(&next);
        if device_changed || previous.selected_channel != next.selected_channel {
            self.close_generation.fetch_add(1, Ordering::SeqCst);
            self.invalidate_device_cache();
            let resolution = self.resolve_microphone_device(&next);
            if device_changed && resolution.using_fallback {
                anyhow::bail!("Requested microphone is unavailable; keeping previous input");
            }
            let mut open = self.is_open.lock().unwrap();
            self.finish_playback_before_device_change();
            self.preload_vad()?;
            let mut recorder = self.recorder.lock().unwrap();
            let mut candidate = recorder
                .as_ref()
                .expect("recorder prepared")
                .replacement()
                .map_err(|error| anyhow::anyhow!("{error}"))?;
            candidate.set_selected_channel(next.selected_channel);
            if let Err(error) = candidate.open_prepared(resolution.device) {
                let message = error.to_string();
                let _ = candidate.close();
                anyhow::bail!(
                    "Could not open requested microphone; keeping previous input: {message}"
                );
            }
            if candidate.needs_reopen() {
                let _ = candidate.close();
                anyhow::bail!(
                    "Requested microphone failed during preparation; keeping previous input"
                );
            }
            #[cfg(target_os = "macos")]
            if let Some(previous) = recorder.as_mut() {
                candidate.inherit_stereo(previous);
            }
            if let Some(mut previous) = recorder.replace(candidate) {
                if let Err(error) = previous.close() {
                    warn!("Could not close previous microphone stream: {error}");
                }
            }
            *open = true;
            #[cfg(target_os = "macos")]
            self.wake_microphone_watch();
            *self.using_fallback.lock().unwrap() = resolution.using_fallback;
        }
        // Preserve unrelated settings that may have changed during device opening.
        let mut current = get_settings(&self.app_handle);
        current.selected_microphone = next.selected_microphone;
        current.clamshell_microphone = next.clamshell_microphone;
        current.selected_channel = next.selected_channel;
        write_settings(&self.app_handle, current);
        // Opening the new microphone checked it; paused, it stays closed.
        if crate::pause::is_paused() {
            self.close_microphone_stream();
        }
        drop(state);
        Ok(())
    }

    /// Invalidate pending first-sample UI and audio-feedback work immediately.
    /// Called at the beginning of stop, before the slower capture drain starts.
    pub fn invalidate_recording_readiness(&self) {
        self.capture_generation.fetch_add(1, Ordering::AcqRel);
        self.playback.lock().unwrap().stop();
    }

    pub fn is_recording_readiness_current(&self, generation: u64) -> bool {
        self.capture_generation.load(Ordering::Acquire) == generation
    }

    /// A failed first-sample wait must rebuild this capture stream next time.
    /// The generation check keeps a late failure from changing a newer session.
    pub fn mark_recording_for_reopen(&self, generation: u64) -> bool {
        let state = self.state.lock().unwrap();
        if !matches!(*state, RecordingState::Recording { .. })
            || !self.is_recording_readiness_current(generation)
        {
            return false;
        }
        if let Some(recorder) = self.recorder.lock().unwrap().as_ref() {
            recorder.mark_needs_reopen();
        }
        true
    }

    pub fn cancel_generation(&self) -> u64 {
        self.cancel_generation.load(Ordering::Acquire)
    }

    pub fn was_cancelled_since(&self, generation: u64) -> bool {
        self.cancel_generation.load(Ordering::Acquire) != generation
    }

    /// Supersede pending processing without stopping microphone capture.
    pub fn invalidate_processing(&self) -> u64 {
        self.cancel_generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn transfer_recording(&self, from: &str, to: &str) -> Option<Arc<LiveRecording>> {
        self.state.lock().unwrap().transfer(from, to)
    }

    pub fn stop_recording(
        &self,
        binding_id: &str,
        cancel_generation: u64,
    ) -> Option<crate::audio_toolkit::audio::CapturedRecording> {
        let mut state = self.state.lock().unwrap();
        if self.was_cancelled_since(cancel_generation) {
            return None;
        }

        match *state {
            RecordingState::Recording {
                binding_id: ref active,
                ref live,
            } if active == binding_id => {
                let live = Arc::clone(live);
                self.invalidate_recording_readiness();
                self.set_state(&mut state, RecordingState::Stopping);
                drop(state);

                // AudioRecorder::stop drains the final microphone callback and
                // resampler. A word still being said at the stop also keeps
                // its tail; a user already quiet stops at once.
                wait_for_release_tail(&live, || self.was_cancelled_since(cancel_generation));
                drop(live);
                let buffer =
                    Duration::from_millis(get_settings(&self.app_handle).extra_recording_buffer_ms);
                if !buffer.is_zero() {
                    debug!("Debug recording buffer: capturing {buffer:?} before stopping");
                    let started = Instant::now();
                    while started.elapsed() < buffer {
                        if self.was_cancelled_since(cancel_generation) {
                            debug!("Recording stop cancelled during extra buffer");
                            break;
                        }
                        let remaining = buffer.saturating_sub(started.elapsed());
                        std::thread::sleep(remaining.min(Duration::from_millis(25)));
                    }
                }

                // Cancellation drains capture itself. An old stop worker must
                // not drain a newer session, even if that session is also stopping.
                let mut state = self.state.lock().unwrap();
                if self.was_cancelled_since(cancel_generation)
                    || !matches!(*state, RecordingState::Stopping)
                {
                    return None;
                }
                let samples = if let Some(rec) = self.recorder.lock().unwrap().as_ref() {
                    match rec.finish_dictation() {
                        Ok(buf) => buf,
                        Err(e) => {
                            error!("stop() failed: {e}");
                            crate::audio_toolkit::audio::CapturedRecording::default()
                        }
                    }
                } else {
                    error!("Recorder not available");
                    crate::audio_toolkit::audio::CapturedRecording::default()
                };

                *self.is_recording.lock().unwrap() = false;
                self.set_state(&mut state, RecordingState::Idle);
                drop(state);

                // Prepared streams stop forwarding audio between dictations.

                if self.was_cancelled_since(cancel_generation) {
                    debug!("Recording stop cancelled; discarding captured samples");
                    return None;
                }

                Some(samples)
            }
            _ => None,
        }
    }
    pub fn is_recording(&self) -> bool {
        // Lock-free: mirrors the `state` {Recording, Stopping} membership via
        // an atomic maintained by `set_state()`. Polled from the webview/main
        // thread, so it MUST NOT take the `state` mutex (a worker can hold it
        // across a slow CoreAudio open/close → main-thread deadlock / UI
        // freeze).
        self.recording_active.load(Ordering::SeqCst)
    }

    /// Cancel any ongoing recording without returning audio samples
    pub fn cancel_recording(&self) {
        self.invalidate_recording_readiness();
        self.invalidate_processing();
        let mut state = self.state.lock().unwrap();

        match *state {
            RecordingState::Recording { .. } | RecordingState::Stopping => {
                // Finish even an in-progress debug recording buffer before the coordinator
                // accepts another start. Otherwise it can mistake the old stopping
                // capture for the new recording and strand the gesture as busy.
                if let Some(rec) = self.recorder.lock().unwrap().as_ref() {
                    let _ = rec.stop(); // Discard the result
                }

                *self.is_recording.lock().unwrap() = false;
                self.set_state(&mut state, RecordingState::Idle);

                // `rec.stop()` pauses prepared on-demand streams after draining.
            }
            RecordingState::Idle => {}
        }
    }
}

/// Keeps capturing while the last word runs past the stop
/// ([`ReleaseTail`]), bounded by its cap plus a grace for the stream to
/// deliver it, or until `cancelled`.
fn wait_for_release_tail(live: &LiveRecording, cancelled: impl Fn() -> bool) {
    let release = live.sample_count();
    let deadline = Instant::now() + MAX_RELEASE_TAIL + TAIL_DELIVERY_GRACE;
    let mut kept = false;
    while live.release_tail(release) == ReleaseTail::Waiting {
        if cancelled() || Instant::now() >= deadline {
            break;
        }
        kept = true;
        std::thread::sleep(AUDIO_POLL);
    }
    if kept {
        debug!(
            "Speech ran past the stop; kept {} ms of tail",
            live.sample_count().saturating_sub(release) / 16
        );
    }
}

#[cfg(test)]
mod readiness_tests {
    use super::*;

    #[test]
    fn switching_to_write_keeps_audio_on_both_sides_of_the_shortcut() {
        let microphone = Arc::new(LiveRecording::default());
        let mut state = RecordingState::Recording {
            binding_id: "push_to_talk".into(),
            live: Arc::clone(&microphone),
        };
        microphone.push_for_test(&[0.1; 4_800], true);
        let request = state.transfer("push_to_talk", "write_for_me").unwrap();
        assert!(Arc::ptr_eq(&microphone, &request));
        assert!(state.transfer("push_to_talk", "write_for_me").is_none());
        microphone.push_for_test(&[0.2; 3_200], true);
        let all = request.copy(0..request.sample_count()).unwrap();
        assert_eq!(&all[..4_800], &[0.1; 4_800]);
        assert_eq!(&all[4_800..], &[0.2; 3_200]);
        assert!(
            matches!(state, RecordingState::Recording { binding_id, .. } if binding_id == "write_for_me")
        );
        assert!(RecordingState::Stopping
            .transfer("push_to_talk", "write_for_me")
            .is_none());
    }

    #[test]
    fn first_audio_wait_expires_when_the_stream_stays_silent() {
        let (_sender, receiver) = mpsc::channel();
        let readiness = RecordingReadiness {
            receiver,
            generation: 1,
            deadline: Instant::now() + Duration::from_millis(10),
            live: Arc::default(),
            bluetooth_settle: None,
        };
        assert!(readiness.wait().unwrap_err().contains("within 5 seconds"));
    }

    #[test]
    fn closing_the_first_audio_channel_ends_the_wait() {
        let (sender, receiver) = mpsc::channel();
        let readiness = RecordingReadiness {
            receiver,
            generation: 1,
            deadline: Instant::now() + FIRST_AUDIO_TIMEOUT,
            live: Arc::default(),
            bluetooth_settle: None,
        };
        drop(sender);
        let started = Instant::now();
        assert!(readiness.wait().unwrap_err().contains("stopped"));
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    fn bluetooth_readiness(
        live: Arc<LiveRecording>,
        cap: Duration,
    ) -> (mpsc::Sender<()>, RecordingReadiness) {
        let (sender, receiver) = mpsc::channel();
        let readiness = RecordingReadiness {
            receiver,
            generation: 1,
            deadline: Instant::now() + FIRST_AUDIO_TIMEOUT,
            live,
            bluetooth_settle: Some((Instant::now(), cap)),
        };
        (sender, readiness)
    }

    /// A Bluetooth headset's first audio is the silence of its profile
    /// switch; the start tone waits it out, up to the cap.
    #[test]
    fn a_bluetooth_microphone_waits_through_its_switching_silence() {
        let live = Arc::new(LiveRecording::default());
        live.push_for_test(&[0.00005; 1_600], false);
        let (sender, readiness) =
            bluetooth_readiness(Arc::clone(&live), Duration::from_millis(300));
        sender.send(()).unwrap();
        let started = Instant::now();
        assert!(readiness.wait().is_ok());
        assert!(started.elapsed() >= Duration::from_millis(250));
    }

    #[test]
    fn a_bluetooth_microphone_is_ready_once_it_carries_sound() {
        let live = Arc::new(LiveRecording::default());
        live.push_for_test(&[0.00005; 1_600], false);
        let (sender, readiness) = bluetooth_readiness(Arc::clone(&live), Duration::from_secs(10));
        sender.send(()).unwrap();
        let pusher = {
            let live = Arc::clone(&live);
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(100));
                live.push_for_test(&[0.003; 1_600], false);
            })
        };
        let started = Instant::now();
        assert!(readiness.wait().is_ok());
        assert!(started.elapsed() < Duration::from_secs(2));
        pusher.join().unwrap();
    }

    /// The user lets go while still saying the last word: capture runs on
    /// until the word is over.
    #[test]
    fn a_stop_mid_word_keeps_the_rest_of_the_word() {
        let live = Arc::new(LiveRecording::default());
        // 500 ms of speech running into the stop.
        live.push_for_test(&[0.1; 8_000], true);
        let release = live.sample_count();
        let pusher = {
            let live = Arc::clone(&live);
            std::thread::spawn(move || {
                // The word runs 200 ms (3,200 samples) past the stop, then the
                // room is quiet for 400 ms. Audio arrives at the clock's pace,
                // as from a microphone, however late this thread wakes.
                let started = Instant::now();
                let mut pushed = 0;
                while pushed < 9_600 {
                    let due = (started.elapsed().as_millis() as usize * 16).min(9_600);
                    let word = due.clamp(pushed, 3_200.max(pushed));
                    if word > pushed {
                        live.push_for_test(&vec![0.1; word - pushed], true);
                    }
                    if due > word {
                        live.push_for_test(&vec![0.1; due - word], false);
                    }
                    pushed = due;
                    std::thread::sleep(Duration::from_millis(20));
                }
            })
        };
        wait_for_release_tail(&live, || false);
        let kept = live.sample_count() - release;
        pusher.join().unwrap();
        // The 200 ms (3,200 samples) of the word after the stop are kept.
        assert!(kept >= 3_200, "kept only {kept} samples after the stop");
    }

    #[test]
    fn a_stop_after_the_user_went_quiet_does_not_wait() {
        let live = Arc::new(LiveRecording::default());
        live.push_for_test(&[0.1; 8_000], true);
        live.push_for_test(&[0.0; 4_800], false);
        let started = Instant::now();
        wait_for_release_tail(&live, || false);
        assert!(started.elapsed() < Duration::from_millis(50));
    }

    #[test]
    fn first_audio_received_before_the_deadline_is_ready() {
        let (sender, receiver) = mpsc::channel();
        let readiness = RecordingReadiness {
            receiver,
            generation: 7,
            deadline: Instant::now() + FIRST_AUDIO_TIMEOUT,
            live: Arc::default(),
            bluetooth_settle: None,
        };
        sender.send(()).unwrap();
        assert_eq!(readiness.generation(), 7);
        assert!(readiness.wait().is_ok());
    }
}
