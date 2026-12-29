use std::{
    cell::RefCell,
    io::Error,
    ops::Range,
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
        mpsc, Arc, Mutex,
    },
    time::{Duration, Instant},
};

use cpal::{
    traits::{DeviceTrait, StreamTrait},
    Device, Sample, SizedSample,
};

use crate::audio_toolkit::{
    audio::{AudioVisualiser, FrameResampler},
    constants,
    vad::{self, VadFrame},
    VoiceActivityDetector,
};

/// The recording in progress, readable while capture continues. Each
/// recording gets its own buffer, so a reader can never see a later session.
#[derive(Default)]
pub struct LiveRecording {
    captured: Mutex<CapturedRecording>,
    /// Set by the consumer before it acknowledges the first fresh sample.
    resumed: AtomicBool,
    handed_off: AtomicBool,
    transcribed: AtomicBool,
}

impl LiveRecording {
    pub(crate) fn resumed_from_standby(&self) -> bool {
        self.resumed.load(Ordering::Relaxed)
    }

    /// A live transcript is evidence of speech even if VAD missed a short
    /// word. Keep only the flag for this recording, never a copy of its text.
    pub(crate) fn mark_transcribed(&self) {
        self.transcribed.store(true, Ordering::Release);
    }

    pub(crate) fn has_transcript(&self) -> bool {
        self.transcribed.load(Ordering::Acquire)
    }

    fn captured(&self) -> std::sync::MutexGuard<'_, CapturedRecording> {
        self.captured.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// 16 kHz samples captured so far.
    pub fn sample_count(&self) -> usize {
        self.captured().samples.len()
    }

    /// A copy of `range`, or `None` once the recording has been handed off.
    pub fn copy(&self, range: Range<usize>) -> Option<Vec<f32>> {
        if self.handed_off.load(Ordering::Acquire) {
            return None;
        }
        self.captured().samples.get(range).map(<[f32]>::to_vec)
    }

    /// Whether `range` may hold speech, by the VAD verdicts so far.
    pub fn may_hold_speech(&self, range: &Range<usize>) -> bool {
        self.captured().speech.overlaps(range)
    }

    /// Whether `range` is worth decoding: the VAD heard speech in it, or a
    /// frame of it rises to speech level (see [`super::speech_level`]), which
    /// keeps a soft word the VAD missed.
    pub fn worth_decoding(&self, range: &Range<usize>) -> bool {
        let captured = self.captured();
        captured.speech.overlaps(range)
            || captured
                .samples
                .get(range.clone())
                .is_some_and(super::speech_level)
    }

    /// Whether the VAD judges this recording's speech. Without it, speech is
    /// told by level alone.
    pub fn vad_heard(&self) -> bool {
        self.captured().speech.0.is_some()
    }

    /// How much of the recording from `from` on is speech, in samples: by
    /// the VAD's verdicts, or with VAD off or unavailable, by the frames at
    /// speech level (see [`super::speech_level`]), of at most the last
    /// `window` samples. `None` once the recording was handed off.
    pub fn spoken_since(&self, from: usize, window: usize) -> Option<usize> {
        if self.handed_off.load(Ordering::Acquire) {
            return None;
        }
        let captured = self.captured();
        let end = captured.samples.len();
        Some(match &captured.speech.0 {
            Some(ranges) => ranges
                .iter()
                .map(|range| range.end.min(end).saturating_sub(range.start.max(from)))
                .sum(),
            None => captured
                .samples
                .get(from.max(end.saturating_sub(window))..)
                .map_or(0, super::speech_level::speech_level_samples),
        })
    }

    /// Whether the samples from `from` on carry sound above a switching
    /// Bluetooth headset's silence. `None` once the recording was handed off.
    pub fn carries_sound_since(&self, from: usize) -> Option<bool> {
        if self.handed_off.load(Ordering::Acquire) {
            return None;
        }
        let captured = self.captured();
        let new = captured.samples.get(from..).unwrap_or_default();
        Some(super::first_sound::carries_sound(new))
    }

    /// The tail of a recording stopped when it had `release` samples.
    pub fn release_tail(&self, release: usize) -> super::ReleaseTail {
        let captured = self.captured();
        super::release_tail::release_tail(
            captured.speech.0.as_deref(),
            release,
            captured.samples.len(),
        )
    }

    /// Appends `samples`, heard as speech when `speech`, as capture would.
    #[cfg(test)]
    pub(crate) fn push_for_test(&self, samples: &[f32], speech: bool) {
        let mut captured = self.captured();
        let start = captured.samples.len();
        captured.samples.extend_from_slice(samples);
        if speech {
            let end = captured.samples.len();
            captured.speech.add(start..end);
        }
    }
}

/// Captured audio is retained for playback even when VAD rejects the session.
#[derive(Default)]
pub struct CapturedRecording {
    pub samples: Vec<f32>,
    pub speech: SpeechRanges,
}

/// Where the VAD heard speech in a recording, as 16 kHz sample ranges: the
/// frames that held voice within its smoothed speech, without the silence
/// smoothing pads around them. Defaults to no speech heard.
#[derive(Clone, Debug, PartialEq)]
pub struct SpeechRanges(Option<Vec<Range<usize>>>);

impl SpeechRanges {
    /// VAD was off or unavailable, so any part may hold speech.
    pub const UNKNOWN: Self = Self(None);

    /// Rebuild the speech timeline of a saved recording for Draw.
    pub(crate) fn detect(samples: &[f32], detector: &mut dyn vad::VoiceActivityDetector) -> Self {
        let frame_size = constants::ASR_SAMPLE_RATE as usize
            * constants::ASR_FRAME_DURATION.as_millis() as usize
            / 1000;
        let mut speech = Self::default();
        for (i, frame) in samples.chunks_exact(frame_size).enumerate() {
            speech.observe(detector, frame, (i + 1) * frame_size);
        }
        if speech.any() {
            speech
        } else {
            Self::UNKNOWN
        }
    }

    fn observe(
        &mut self,
        detector: &mut dyn vad::VoiceActivityDetector,
        frame: &[f32],
        end: usize,
    ) {
        // A failed verdict fails open. Smoothing padding isn't speech.
        let heard = match detector.push_frame(frame) {
            Ok(VadFrame::Speech(_)) => detector.last_frame_voiced().unwrap_or(true),
            Ok(VadFrame::Noise) => false,
            Err(_) => true,
        };
        if heard {
            self.add(end - frame.len()..end);
        }
    }

    /// Marks `range`, which starts at or after the last one, as speech.
    fn add(&mut self, range: Range<usize>) {
        let Some(ranges) = &mut self.0 else {
            return;
        };
        match ranges.last_mut() {
            Some(last) if range.start <= last.end => last.end = last.end.max(range.end),
            _ => ranges.push(range),
        }
    }

    /// Position of a Draw mark on the speech timeline, excluding pauses.
    #[cfg(any(target_os = "macos", windows))]
    pub(crate) fn spoken_samples(&self, before: usize) -> usize {
        self.0.as_ref().map_or(before, |ranges| {
            ranges
                .iter()
                .map(|r| r.end.min(before).saturating_sub(r.start))
                .sum()
        })
    }

    /// Whether the recording may hold any speech.
    pub fn any(&self) -> bool {
        self.0.as_ref().is_none_or(|ranges| !ranges.is_empty())
    }

    /// Whether `range` of the recording may hold speech.
    pub fn overlaps(&self, range: &Range<usize>) -> bool {
        self.0.as_ref().is_none_or(|ranges| {
            ranges
                .iter()
                .any(|speech| speech.start < range.end && range.start < speech.end)
        })
    }
}

impl Default for SpeechRanges {
    fn default() -> Self {
        Self(Some(Vec::new()))
    }
}

enum Cmd {
    /// Begin capturing. Carries the send timestamp so the consumer can log how
    /// long the command sat in the channel, plus a one-shot acknowledgement
    /// sent only after the first microphone sample chunk is processed.
    Start(VadPolicy, Instant, mpsc::Sender<()>, Arc<LiveRecording>),
    Stop(mpsc::Sender<CapturedRecording>, Option<Standby>),
    Shutdown,
}

// The stream can stay running after the final callback, but the callback
// must discard all idle audio before converting, copying or queuing it.
const CAPTURE: u8 = 0;
const FINISH: u8 = 1;
const DISCARD: u8 = 2;

struct Standby {
    until: Instant,
    next_check: Instant,
    compatible: Box<dyn Fn() -> bool + Send>,
}

impl Standby {
    #[cfg(windows)]
    fn after_dictation(input: Device, follows_default: bool) -> Self {
        let now = Instant::now();
        Self {
            until: now + Duration::from_secs(7),
            next_check: now,
            compatible: Box::new(move || super::windows_standby::can_hold(&input, follows_default)),
        }
    }

    fn active(&mut self, now: Instant) -> bool {
        if now >= self.until {
            return false;
        }
        if now >= self.next_check {
            self.next_check = now + Duration::from_secs(1);
            return (self.compatible)();
        }
        true
    }
}

enum AudioChunk {
    Samples(Vec<f32>),
    EndOfStream,
    /// Interrupt the sample wait so pending commands run immediately.
    Wake,
}

/// How 16 kHz mono frames should be filtered for one recording session.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VadPolicy {
    /// Bypass VAD and forward every frame.
    Disabled,
    /// Keep every frame; VAD runs only as a gate deciding whether the session
    /// contained any speech at all. Offline models handle natural silence far
    /// better than the spliced audio that frame-dropping produces, which
    /// mangled words at speech boundaries.
    Offline,
}

/// A VAD engine and its post-speech smoothing tail.
#[derive(Clone)]
struct VadConfig {
    detector: Arc<Mutex<Box<dyn vad::VoiceActivityDetector>>>,
    hangover_frames: usize,
}

const DEFAULT_INPUT_CHANNEL: usize = 0;

/// How often a recording looks for its microphone after it drops out.
const RECONNECT_INTERVAL: Duration = Duration::from_millis(100);

fn effective_input_channel(channels: usize, selected_channel: Option<usize>) -> usize {
    debug_assert!(channels > 0);
    selected_channel
        .filter(|channel| *channel < channels)
        .unwrap_or(DEFAULT_INPUT_CHANNEL)
}

/// A missing ID on a candidate never overrides the original device's ID.
/// With no original ID, only an unambiguous name is usable.
fn reconnect_device<'a, Id: Eq, T>(
    original: Option<&Id>,
    name: &str,
    candidates: impl Iterator<Item = (Option<Id>, &'a str, T)>,
) -> Option<T> {
    let mut matches = candidates.filter(|(id, candidate, _)| match original {
        Some(original) => id.as_ref() == Some(original),
        None => !name.is_empty() && name == *candidate,
    });
    let (_, _, device) = matches.next()?;
    matches.next().is_none().then_some(device)
}

pub struct AudioRecorder {
    device: Option<Device>,
    /// The system default this stream opened on Windows or Mac. When the user
    /// picks a different default, the stream needs reopening on that mic.
    opened_default_id: Option<cpal::DeviceId>,
    cmd_tx: Option<mpsc::Sender<Cmd>>,
    wake_tx: Option<mpsc::Sender<AudioChunk>>,
    worker_handle: Option<std::thread::JoinHandle<()>>,
    vad: Option<VadConfig>,
    level_cb: Option<Arc<dyn Fn(Vec<f32>) + Send + Sync + 'static>>,
    /// Which input channel to use. None selects the first input channel.
    selected_channel: Option<usize>,
    monitor_levels: bool,
    /// Preferred stream config cached per device name. The two HAL property
    /// queries in `get_preferred_config` cost ~40-85ms per open (worse on
    /// USB/Bluetooth), which lands on the keypress->capture path in on-demand
    /// mode. Keyed by name so a system-default change misses naturally;
    /// cleared whenever an open fails so a stale rate/format self-heals on the
    /// caller's retry.
    config_cache: Arc<Mutex<Option<(String, cpal::SupportedStreamConfig)>>>,
    /// Set by cpal when the active input stream can no longer capture.
    stream_error: Arc<AtomicBool>,
    /// Set when the next recording must rebuild this stream even though it
    /// still runs: it never delivered audio, or it was reconnected mid-recording
    /// and the manager should choose the microphone again.
    reopen_requested: Arc<AtomicBool>,
    /// Whether the open stream's microphone is a Bluetooth one.
    bluetooth: bool,
    #[cfg(target_os = "macos")]
    stereo: Option<super::airpods::Stereo<super::airpods::MacHeadset>>,
    #[cfg(target_os = "macos")]
    stereo_retry: super::airpods::Retry,
}

impl AudioRecorder {
    pub fn new() -> Result<Self, Box<dyn std::error::Error>> {
        Ok(AudioRecorder {
            device: None,
            opened_default_id: None,
            cmd_tx: None,
            wake_tx: None,
            worker_handle: None,
            vad: None,
            level_cb: None,
            selected_channel: None,
            monitor_levels: false,
            config_cache: Arc::new(Mutex::new(None)),
            stream_error: Arc::new(AtomicBool::new(false)),
            reopen_requested: Arc::new(AtomicBool::new(false)),
            bluetooth: false,
            #[cfg(target_os = "macos")]
            stereo: None,
            #[cfg(target_os = "macos")]
            stereo_retry: Default::default(),
        })
    }

    /// A separate paused stream can be validated before replacing this one.
    pub fn replacement(&self) -> Result<Self, Box<dyn std::error::Error>> {
        let mut next = Self::new()?;
        next.vad = self.vad.clone();
        next.level_cb = self.level_cb.clone();
        next.selected_channel = self.selected_channel;
        next.monitor_levels = self.monitor_levels;
        Ok(next)
    }

    /// Attach the detector and the smoothing tail to reset at each recording.
    pub fn with_vad(
        mut self,
        detector: Box<dyn VoiceActivityDetector>,
        hangover_frames: usize,
    ) -> Self {
        self.vad = Some(VadConfig {
            detector: Arc::new(Mutex::new(detector)),
            hangover_frames,
        });
        self
    }

    pub fn with_level_callback<F>(mut self, cb: F) -> Self
    where
        F: Fn(Vec<f32>) + Send + Sync + 'static,
    {
        self.level_cb = Some(Arc::new(cb));
        self
    }

    /// Emit live levels while idle without retaining or transcribing audio.
    pub fn with_level_monitoring(mut self) -> Self {
        self.monitor_levels = true;
        self
    }

    pub fn with_selected_channel(mut self, channel: Option<u16>) -> Self {
        self.set_selected_channel(channel);
        self
    }

    pub fn set_selected_channel(&mut self, channel: Option<u16>) {
        let channel = channel.map(usize::from);
        if self.selected_channel != channel {
            *self.config_cache.lock().unwrap() = None;
            self.selected_channel = channel;
        }
    }

    pub fn open(&mut self, device: Option<Device>) -> Result<(), Box<dyn std::error::Error>> {
        self.open_with_activity(device, true)
    }

    /// Build and configure the microphone stream without starting callbacks.
    /// This moves device discovery and stream construction off the hotkey path
    /// while leaving the microphone inactive until `start`.
    pub fn open_prepared(
        &mut self,
        device: Option<Device>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        #[cfg(target_os = "macos")]
        if self.worker_handle.is_none() && !crate::pause::is_paused() {
            // Choose one concrete input for the profile switch and CPAL. A
            // default-device change between the two must not warm a different mic.
            let input = device
                .clone()
                .or_else(crate::audio_toolkit::default_input_device);
            if let Some(input) = input {
                if let Some(session) = super::airpods::prepare(&input, &mut self.stereo_retry) {
                    *self.config_cache.lock().unwrap() = None;
                    let default_id = if device.is_none() {
                        input.id().ok()
                    } else {
                        None
                    };
                    match self.open_with_activity(Some(input), false) {
                        Ok(()) if session.ready() => {
                            self.stereo_retry.succeeded();
                            self.opened_default_id = default_id;
                            self.stereo = Some(session);
                            log::info!("Prepared 48 kHz stereo Bluetooth input");
                            return Ok(());
                        }
                        _ => {
                            log::warn!("Stereo Bluetooth input unavailable; using normal capture");
                            let _ = self.close();
                        }
                    }
                    // Drop the hold and undo the switch before the regular open.
                    drop(session);
                    *self.config_cache.lock().unwrap() = None;
                }
            }
        }
        self.open_with_activity(device, false)
    }

    fn open_with_activity(
        &mut self,
        device: Option<Device>,
        keep_active_when_idle: bool,
    ) -> Result<(), Box<dyn std::error::Error>> {
        if self.worker_handle.is_some() {
            if !self.needs_reopen() {
                return Ok(()); // already open
            }
            log::warn!("Rebuilding microphone stream");
            let _ = self.close();
        }

        self.stream_error.store(false, Ordering::Relaxed);
        self.reopen_requested.store(false, Ordering::Relaxed);

        let (sample_tx, sample_rx) = mpsc::channel::<AudioChunk>();
        let wake_tx = sample_tx.clone();
        let (cmd_tx, cmd_rx) = mpsc::channel::<Cmd>();
        let (init_tx, init_rx) = mpsc::sync_channel::<Result<(), String>>(1);

        let follows_default = device.is_none();
        let device = match device {
            Some(dev) => dev,
            None => crate::audio_toolkit::default_input_device()
                .ok_or_else(|| Error::new(std::io::ErrorKind::NotFound, "No input device found"))?,
        };
        let device_id = device.id().ok();
        self.opened_default_id = if follows_default && cfg!(any(windows, target_os = "macos")) {
            device_id.clone()
        } else {
            None
        };

        let thread_device = device.clone();
        let vad = self.vad.clone();
        // Move the optional level callback into the worker thread
        let level_cb = self.level_cb.clone();
        let selected_channel = self.selected_channel;
        let monitor_levels = self.monitor_levels;
        let config_cache = Arc::clone(&self.config_cache);
        let stream_error = Arc::clone(&self.stream_error);
        let reopen_requested = Arc::clone(&self.reopen_requested);

        let worker = std::thread::spawn(move || {
            let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
            let stop_flag_for_stream = stop_flag.clone();
            let stop_flag_for_reconnect = stop_flag.clone();
            let reconnect_tx = sample_tx.clone();
            let device_name = super::device_name(&thread_device).unwrap_or_default();
            // If two unnamed-by-ID inputs already share a name, unplugging
            // one must not make the other look like a unique match.
            let can_reconnect = device_id.is_some()
                || super::list_input_devices().is_ok_and(|devices| {
                    !device_name.is_empty()
                        && devices.iter().filter(|d| d.name == device_name).count() == 1
                });
            let init_result = (|| -> Result<(cpal::Stream, u32), String> {
                let config_started = Instant::now();
                let cached_config = config_cache
                    .lock()
                    .unwrap()
                    .as_ref()
                    .filter(|(name, _)| !device_name.is_empty() && *name == device_name)
                    .map(|(_, cfg)| cfg.clone());
                let config_was_cached = cached_config.is_some();
                let config = match cached_config {
                    Some(cfg) => cfg,
                    None => AudioRecorder::get_preferred_config(&thread_device, selected_channel)
                        .map_err(|e| format!("Failed to fetch preferred config: {e}"))?,
                };
                let config_elapsed = config_started.elapsed();

                let sample_rate = config.sample_rate();
                let channels = config.channels() as usize;

                log::info!(
                    "Using device: {:?}\nSample rate: {}\nChannels: {}\nFormat: {:?}",
                    device_name,
                    sample_rate,
                    channels,
                    config.sample_format()
                );

                let input_channel = effective_input_channel(channels, selected_channel);
                match selected_channel {
                    Some(channel) if channel >= channels => log::warn!(
                        "Selected input channel {} is out of range for a {}-channel device; using input channel 1 instead",
                        channel + 1,
                        channels
                    ),
                    Some(_) => {
                        log::info!("Using selected input channel: {}", input_channel + 1)
                    }
                    None if channels > 1 => {
                        log::info!("Using input channel 1 from a {}-channel device", channels)
                    }
                    None => log::info!("Using mono microphone input"),
                }

                let build_started = Instant::now();
                let stream = AudioRecorder::build_capture_stream(
                    &thread_device,
                    &config,
                    sample_tx,
                    selected_channel,
                    stop_flag_for_stream,
                    Arc::clone(&stream_error),
                )?;
                let build_elapsed = build_started.elapsed();

                let play_elapsed = if keep_active_when_idle {
                    let play_started = Instant::now();
                    stream
                        .play()
                        .map_err(|e| format!("Failed to start microphone stream: {e}"))?;
                    Some(play_started.elapsed())
                } else {
                    // cpal's CoreAudio backend starts input streams during
                    // build, so "built but not played" still captures (and
                    // shows the macOS mic-in-use indicator). Pause explicitly
                    // so an on-demand stream is truly idle until Cmd::Start.
                    // Non-fatal like the consumer's idle pause: a backend that
                    // can't pause never auto-started the stream in the first
                    // place.
                    if let Err(error) = stream.pause() {
                        log::warn!("Failed to pause prepared microphone stream: {error}");
                    }
                    None
                };
                log::debug!(
                    "mic worker init: fetch_config={:?} (cached={}) build_stream={:?} play={:?}",
                    config_elapsed,
                    config_was_cached,
                    build_elapsed,
                    play_elapsed
                );

                // The device accepted this config; remember it so the next
                // open skips the HAL property queries entirely.
                if !config_was_cached && !device_name.is_empty() {
                    *config_cache.lock().unwrap() = Some((device_name.clone(), config));
                }

                Ok((stream, sample_rate))
            })();

            match init_result {
                Ok((stream, sample_rate)) => {
                    let _ = init_tx.send(Ok(()));
                    // Keep the stream alive while we process samples. A
                    // reconnect replaces it; a failed one leaves it empty.
                    let stream = RefCell::new(Some(stream));
                    run_consumer(
                        sample_rate,
                        vad,
                        sample_rx,
                        cmd_rx,
                        level_cb,
                        stop_flag,
                        Arc::clone(&stream_error),
                        keep_active_when_idle,
                        monitor_levels,
                        || match stream.borrow().as_ref() {
                            Some(stream) => stream.play().map_err(|error| {
                                format!("Failed to start microphone stream: {error}")
                            }),
                            None => Err("Microphone stream is not connected".to_string()),
                        },
                        || match stream.borrow().as_ref() {
                            Some(stream) => stream.pause().map_err(|error| {
                                format!("Failed to pause microphone stream: {error}")
                            }),
                            None => Ok(()),
                        },
                        || {
                            // Release the failed stream before looking for its device again.
                            drop(stream.borrow_mut().take());
                            if !can_reconnect {
                                return Err(
                                    "Cannot uniquely identify the original microphone".into()
                                );
                            }
                            let candidates = super::list_input_devices()
                                .map_err(|error| format!("Failed to list microphones: {error}"))?;
                            let device = reconnect_device(
                                device_id.as_ref(),
                                &device_name,
                                candidates.iter().map(|candidate| {
                                    (
                                        candidate.device.id().ok(),
                                        candidate.name.as_str(),
                                        &candidate.device,
                                    )
                                }),
                            )
                            .ok_or_else(|| format!("Cannot identify microphone {device_name:?}"))?;
                            let config =
                                AudioRecorder::get_preferred_config(device, selected_channel)
                                    .map_err(|e| {
                                        format!("Failed to fetch preferred config: {e}")
                                    })?;
                            // Errors from here on belong to the new stream.
                            stream_error.store(false, Ordering::Relaxed);
                            let reconnected = AudioRecorder::build_capture_stream(
                                device,
                                &config,
                                reconnect_tx.clone(),
                                selected_channel,
                                Arc::clone(&stop_flag_for_reconnect),
                                Arc::clone(&stream_error),
                            )
                            .and_then(|next| {
                                next.play().map(|()| next).map_err(|error| {
                                    format!("Failed to start microphone stream: {error}")
                                })
                            });
                            match reconnected {
                                Ok(next) => {
                                    let sample_rate = config.sample_rate();
                                    *config_cache.lock().unwrap() =
                                        Some((device_name.clone(), config));
                                    *stream.borrow_mut() = Some(next);
                                    // This stream only finishes the current
                                    // recording; the next one opens whichever
                                    // microphone the settings choose then.
                                    reopen_requested.store(true, Ordering::Relaxed);
                                    Ok(sample_rate)
                                }
                                Err(error) => {
                                    stream_error.store(true, Ordering::Relaxed);
                                    Err(error)
                                }
                            }
                        },
                    );
                    drop(stream);
                }
                Err(error_message) => {
                    // A failed open may mean the cached config went stale
                    // (device re-plugged, rate/format changed in the OS).
                    // Drop it so the next attempt re-queries the device.
                    *config_cache.lock().unwrap() = None;
                    log::error!("{error_message}");
                    let _ = init_tx.send(Err(error_message));
                }
            }
        });

        match init_rx.recv() {
            Ok(Ok(())) => {
                self.bluetooth = super::device::is_bluetooth(&device);
                self.device = Some(device);
                self.cmd_tx = Some(cmd_tx);
                self.wake_tx = Some(wake_tx);
                self.worker_handle = Some(worker);
                Ok(())
            }
            Ok(Err(error_message)) => {
                let _ = worker.join();
                let kind = if is_microphone_access_denied(&error_message) {
                    std::io::ErrorKind::PermissionDenied
                } else {
                    std::io::ErrorKind::Other
                };
                Err(Box::new(Error::new(kind, error_message)))
            }
            Err(recv_error) => {
                let _ = worker.join();
                Err(Box::new(Error::other(format!(
                    "Failed to initialize microphone worker: {recv_error}"
                ))))
            }
        }
    }

    /// Queue a recording start and return a one-shot receiver that resolves only
    /// after the first real microphone sample chunk has entered the capture path.
    /// `Stream::play()` returning is not sufficient: some Bluetooth and USB
    /// devices take much longer to begin delivering callbacks.
    ///
    /// Also returns the buffer the recording fills, readable while it runs.
    pub fn start(
        &self,
        vad_policy: VadPolicy,
    ) -> Result<(mpsc::Receiver<()>, Arc<LiveRecording>), Box<dyn std::error::Error>> {
        let tx = self
            .cmd_tx
            .as_ref()
            .ok_or_else(|| Error::other("Recorder is not open"))?;
        let (ready_tx, ready_rx) = mpsc::channel();
        let live = Arc::new(LiveRecording::default());
        tx.send(Cmd::Start(
            vad_policy,
            Instant::now(),
            ready_tx,
            Arc::clone(&live),
        ))?;
        self.wake_consumer();
        Ok((ready_rx, live))
    }

    /// A verified warm input is ready with the first actual audio callback,
    /// even if the room is silent. Other headsets still wait out the switch.
    pub fn waits_for_bluetooth_sound(&self) -> bool {
        #[cfg(target_os = "macos")]
        if self.stereo.is_some() {
            return false;
        }
        self.bluetooth
    }

    /// Retry a capable headset on the next dictation after a call or
    /// transient fallback. Never rebuild a working stream during capture.
    pub(crate) fn retry_stereo(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.bluetooth
                && self.stereo.is_none()
                && self
                    .device
                    .as_ref()
                    .is_some_and(|device| super::airpods::can_retry(device, &self.stereo_retry))
        }
        #[cfg(not(target_os = "macos"))]
        false
    }

    #[cfg(target_os = "macos")]
    pub(crate) fn stereo_session(
        &mut self,
    ) -> Option<&mut super::airpods::Stereo<super::airpods::MacHeadset>> {
        self.stereo.as_mut()
    }

    /// Selecting the current default by name (or changing just the input
    /// channel) replaces CPAL's stream but still uses the same headset.
    #[cfg(target_os = "macos")]
    pub(crate) fn inherit_stereo(&mut self, previous: &mut Self) {
        if previous.stereo.is_none() || self.stereo.is_some() {
            return;
        }
        let id = |rec: &Self| rec.device.as_ref().and_then(|device| device.id().ok());
        if id(self).is_some_and(|current| Some(current) == id(previous)) {
            self.stereo = previous.stereo.take();
        }
    }

    pub fn stop(&self) -> Result<CapturedRecording, Box<dyn std::error::Error>> {
        self.stop_with_standby(None)
    }

    /// Only a completed dictation can keep the device ready. Cancel, setup
    /// and microphone checks always go through the ordinary stop path.
    pub fn finish_dictation(&self) -> Result<CapturedRecording, Box<dyn std::error::Error>> {
        #[cfg(windows)]
        let standby = self
            .device
            .as_ref()
            .filter(|_| !self.reopen_requested.load(Ordering::Relaxed))
            .map(|input| Standby::after_dictation(input.clone(), self.opened_default_id.is_some()));
        #[cfg(not(windows))]
        let standby = None;
        self.stop_with_standby(standby)
    }

    fn stop_with_standby(
        &self,
        standby: Option<Standby>,
    ) -> Result<CapturedRecording, Box<dyn std::error::Error>> {
        let tx = self.cmd_tx.as_ref().ok_or_else(|| {
            Error::new(std::io::ErrorKind::NotConnected, "Microphone is not open")
        })?;
        let (resp_tx, resp_rx) = mpsc::channel();
        tx.send(Cmd::Stop(resp_tx, standby))?;
        self.wake_consumer();
        Ok(resp_rx.recv()?) // wait for the samples
    }

    /// True when the active capture stream must be rebuilt: it was asked to be
    /// (`reopen_requested`), it failed, or the system default mic it
    /// follows changed. cpal may report a device disconnect asynchronously
    /// without closing its callback channel, so also honor the error
    /// callback's explicit flag.
    pub fn needs_reopen(&self) -> bool {
        #[cfg(target_os = "macos")]
        if self.stereo.as_ref().is_some_and(|session| !session.ready()) {
            return true;
        }
        self.stream_error.load(Ordering::Relaxed)
            || self.reopen_requested.load(Ordering::Relaxed)
            || self
                .worker_handle
                .as_ref()
                .is_some_and(|handle| handle.is_finished())
            || self.opened_default_id.as_ref().is_some_and(|opened| {
                crate::audio_toolkit::default_input_id().as_ref() != Some(opened)
            })
    }

    /// Rebuild a stream that accepted capture but failed to deliver samples.
    pub fn mark_needs_reopen(&self) {
        self.reopen_requested.store(true, Ordering::Relaxed);
    }

    pub fn close(&mut self) -> Result<(), Box<dyn std::error::Error>> {
        if let Some(tx) = self.cmd_tx.take() {
            let _ = tx.send(Cmd::Shutdown);
            self.wake_consumer();
        }
        let joined = self.worker_handle.take().map(|worker| worker.join());
        #[cfg(target_os = "macos")]
        if self.stereo.take().is_some() {
            // The profile owns the sample rate. Never reuse its config after
            // the device has gone back to the media profile.
            *self.config_cache.lock().unwrap() = None;
        }
        self.device = None;
        self.bluetooth = false;
        self.opened_default_id = None;
        self.wake_tx = None;
        if let Some(Err(_)) = joined {
            return Err(Error::other("Microphone worker panicked").into());
        }
        Ok(())
    }

    fn wake_consumer(&self) {
        if let Some(tx) = &self.wake_tx {
            let _ = tx.send(AudioChunk::Wake);
        }
    }

    /// Build a capture stream for `config` in whichever sample format it uses.
    fn build_capture_stream(
        device: &cpal::Device,
        config: &cpal::SupportedStreamConfig,
        sample_tx: mpsc::Sender<AudioChunk>,
        selected_channel: Option<usize>,
        stop_flag: Arc<AtomicU8>,
        stream_error: Arc<AtomicBool>,
    ) -> Result<cpal::Stream, String> {
        let channels = config.channels() as usize;
        let stream = match config.sample_format() {
            cpal::SampleFormat::U8 => Self::build_stream::<u8>(
                device,
                config,
                sample_tx,
                channels,
                selected_channel,
                stop_flag,
                stream_error,
            ),
            cpal::SampleFormat::I8 => Self::build_stream::<i8>(
                device,
                config,
                sample_tx,
                channels,
                selected_channel,
                stop_flag,
                stream_error,
            ),
            cpal::SampleFormat::I16 => Self::build_stream::<i16>(
                device,
                config,
                sample_tx,
                channels,
                selected_channel,
                stop_flag,
                stream_error,
            ),
            cpal::SampleFormat::I32 => Self::build_stream::<i32>(
                device,
                config,
                sample_tx,
                channels,
                selected_channel,
                stop_flag,
                stream_error,
            ),
            cpal::SampleFormat::F32 => Self::build_stream::<f32>(
                device,
                config,
                sample_tx,
                channels,
                selected_channel,
                stop_flag,
                stream_error,
            ),
            sample_format => return Err(format!("Unsupported sample format: {sample_format:?}")),
        };
        stream.map_err(|e| format!("Failed to build input stream: {e}"))
    }

    fn build_stream<T>(
        device: &cpal::Device,
        config: &cpal::SupportedStreamConfig,
        sample_tx: mpsc::Sender<AudioChunk>,
        channels: usize,
        selected_channel: Option<usize>,
        stop_flag: Arc<AtomicU8>,
        stream_error: Arc<AtomicBool>,
    ) -> Result<cpal::Stream, cpal::Error>
    where
        T: Sample + SizedSample + Send + 'static,
        f32: cpal::FromSample<T>,
    {
        let mut output_buffer = Vec::new();
        let input_channel = effective_input_channel(channels, selected_channel);

        let stream_cb = move |data: &[T], _: &cpal::InputCallbackInfo| {
            // The block that first observes the stop flag was captured before
            // the stop, so it is still forwarded — dropping it loses up to a
            // callback period of tail audio (worst on Bluetooth) — followed by
            // the end-of-stream sentinel; later blocks are dropped until the
            // flag clears.
            let stopping = match stop_flag.load(Ordering::Relaxed) {
                DISCARD => return,
                FINISH => {
                    if stop_flag
                        .compare_exchange(FINISH, DISCARD, Ordering::Relaxed, Ordering::Relaxed)
                        .is_err()
                    {
                        return;
                    }
                    true
                }
                _ => false,
            };

            output_buffer.clear();

            if channels == 1 {
                output_buffer.extend(data.iter().map(|&sample| sample.to_sample::<f32>()));
            } else {
                let frame_count = data.len() / channels;
                output_buffer.reserve(frame_count);

                for frame in data.chunks_exact(channels) {
                    output_buffer.push(frame[input_channel].to_sample::<f32>());
                }
            }

            // A failed send means the consumer thread is gone. During shutdown
            // that is expected (the consumer exits before the stream is
            // dropped), so only report it when capture was supposed to be live.
            if sample_tx
                .send(AudioChunk::Samples(output_buffer.clone()))
                .is_err()
                && !stopping
            {
                log::error!("Failed to send samples");
            }
            if stopping {
                let _ = sample_tx.send(AudioChunk::EndOfStream);
            }
        };

        device.build_input_stream(
            config.clone().into(),
            stream_cb,
            move |err| {
                if matches!(
                    err.kind(),
                    cpal::ErrorKind::DeviceChanged
                        | cpal::ErrorKind::Xrun
                        | cpal::ErrorKind::RealtimeDenied
                ) {
                    log::warn!("Audio stream notification: {err}");
                    return;
                }
                log::error!("Stream error: {}", err);
                stream_error.store(true, Ordering::Relaxed);
            },
            None,
        )
    }

    pub fn preferred_input_channel_count(
        device: &cpal::Device,
    ) -> Result<u16, Box<dyn std::error::Error>> {
        let default_config = device.default_input_config()?;
        let target_rate = default_config.sample_rate();
        let mut maximum_channels = default_config.channels();
        let supported_configs = match device.supported_input_configs() {
            Ok(configs) => configs,
            Err(_) => return Ok(maximum_channels),
        };
        for config in supported_configs {
            if config.min_sample_rate() <= target_rate && config.max_sample_rate() >= target_rate {
                maximum_channels = maximum_channels.max(config.channels());
            }
        }
        Ok(maximum_channels)
    }

    fn get_preferred_config(
        device: &cpal::Device,
        selected_channel: Option<usize>,
    ) -> Result<cpal::SupportedStreamConfig, Box<dyn std::error::Error>> {
        // Stay at the device's native/default rate and ask for a mono stream at
        // that rate when one exists. Otherwise capture the preferred native
        // stream and select one channel in software. Avoid forcing a different
        // hardware rate because that is unreliable with Bluetooth and some ALSA
        // devices.
        let default_config = device.default_input_config()?;
        let target_rate = default_config.sample_rate();

        // Try to find the best sample format at the device's default rate.
        let supported_configs = match device.supported_input_configs() {
            Ok(configs) => configs,
            Err(e) => {
                log::warn!("Could not enumerate input configs ({e}), using device default");
                return Ok(default_config);
            }
        };
        let mut best_preferred_config: Option<cpal::SupportedStreamConfigRange> = None;
        let mut best_fallback_config: Option<cpal::SupportedStreamConfigRange> = None;

        let format_score = |format: cpal::SampleFormat| match format {
            cpal::SampleFormat::F32 => 4,
            cpal::SampleFormat::I16 => 3,
            cpal::SampleFormat::I32 => 2,
            cpal::SampleFormat::U8 | cpal::SampleFormat::I8 => 1,
            _ => 0,
        };

        for config_range in supported_configs {
            if config_range.min_sample_rate() <= target_rate
                && config_range.max_sample_rate() >= target_rate
                && format_score(config_range.sample_format()) > 0
            {
                let supports_channel_policy = selected_channel.map_or_else(
                    || config_range.channels() == 1,
                    |channel| channel < usize::from(config_range.channels()),
                );
                let best = if supports_channel_policy {
                    &mut best_preferred_config
                } else {
                    &mut best_fallback_config
                };
                let replace = best.as_ref().is_none_or(|current| {
                    let candidate_score = format_score(config_range.sample_format());
                    let current_score = format_score(current.sample_format());
                    candidate_score > current_score
                        || (candidate_score == current_score
                            && config_range.channels() < current.channels())
                });
                if replace {
                    *best = Some(config_range);
                }
            }
        }

        if let Some(config) = best_preferred_config.or(best_fallback_config) {
            return Ok(config.with_sample_rate(target_rate));
        }

        // Fall back to device default if no config matched (exotic/virtual devices)
        log::warn!(
            "No supported config matched device default rate {:?}, using default config",
            target_rate
        );
        Ok(default_config)
    }
}

pub fn is_microphone_access_denied(error_message: &str) -> bool {
    let normalized = error_message.to_lowercase();
    normalized.contains("access is denied")
        || normalized.contains("permission denied")
        || normalized.contains("0x80070005")
}

pub fn is_no_input_device_error(error_message: &str) -> bool {
    let normalized = error_message.to_lowercase();
    normalized.contains("no input device found")
        || (normalized.contains("failed to fetch preferred config")
            && normalized.contains("coreaudio"))
}

#[cfg(test)]
mod tests {
    use super::{
        effective_input_channel, is_microphone_access_denied, is_no_input_device_error,
        run_consumer, AudioChunk, AudioRecorder, Cmd, VadConfig, VadPolicy, CAPTURE, FINISH,
    };
    use crate::audio_toolkit::vad::{SmoothedVad, VadFrame, VoiceActivityDetector};
    use std::{
        sync::{
            atomic::{AtomicBool, AtomicU8, Ordering},
            mpsc, Arc, Mutex,
        },
        thread,
        time::{Duration, Instant},
    };

    /// Detector stub: speech for the first `speech_frames` frames, noise after.
    struct ScriptedVad {
        speech_frames: usize,
        seen: usize,
    }

    impl VoiceActivityDetector for ScriptedVad {
        fn push_frame<'a>(&'a mut self, frame: &'a [f32]) -> anyhow::Result<VadFrame<'a>> {
            self.seen += 1;
            if self.seen <= self.speech_frames {
                Ok(VadFrame::Speech(frame))
            } else {
                Ok(VadFrame::Noise)
            }
        }
    }

    #[test]
    fn the_recording_in_progress_is_readable_until_it_is_handed_off() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let stop_flag_worker = stop_flag.clone();
        let worker = thread::spawn(move || {
            run_consumer(
                16_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                stop_flag_worker,
                Arc::new(AtomicBool::new(false)),
                true,
                false,
                || Ok(()),
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
        });
        let live = Arc::new(super::LiveRecording::default());
        let (ready_tx, _ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Disabled,
                Instant::now(),
                ready_tx,
                Arc::clone(&live),
            ))
            .unwrap();
        for i in 0..10 {
            sample_tx
                .send(AudioChunk::Samples(vec![i as f32; 480]))
                .unwrap();
        }
        let deadline = Instant::now() + Duration::from_secs(2);
        while live.sample_count() < 4_800 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(live.copy(480..482), Some(vec![1.0, 1.0]));

        let (resp_tx, resp_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(resp_tx, None)).unwrap();
        let eos_tx = sample_tx.clone();
        thread::spawn(move || {
            while stop_flag.load(Ordering::Relaxed) != FINISH {
                thread::sleep(Duration::from_millis(1));
            }
            let _ = eos_tx.send(AudioChunk::EndOfStream);
        });
        let captured = resp_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_eq!(captured.samples.len(), 4_800);
        assert_eq!(live.copy(0..1), None);
        let _ = cmd_tx.send(Cmd::Shutdown);
        drop(sample_tx);
        worker.join().unwrap();
    }

    #[test]
    fn reconnect_requires_the_original_id_or_a_unique_name_without_one() {
        let devices = [(Some(1), "Mic", 1), (Some(2), "Mic", 2)];
        let find =
            |id, name, count| super::reconnect_device(id, name, devices.into_iter().take(count));
        assert_eq!(find(Some(&2), "Mic", 2), Some(2));
        assert_eq!(find(Some(&2), "Mic", 1), None);
        assert_eq!(find(Some(&2), "", 2), Some(2));
        assert_eq!(find(None, "Mic", 2), None);
        assert_eq!(find(None, "Mic", 1), Some(1));
        assert_eq!(
            super::reconnect_device(Some(&2), "Mic", [(None, "Mic", 1)].into_iter()),
            None
        );
    }

    #[test]
    fn stopping_an_unopened_or_closed_recorder_returns_an_error() {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut recorder = AudioRecorder::new().unwrap();
            assert!(recorder.stop().is_err());
            recorder.close().unwrap();
            assert!(recorder.stop().is_err());
            tx.send(()).unwrap();
        });
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
    }

    #[test]
    fn close_releases_the_recorder_even_when_the_worker_panicked() {
        let mut recorder = AudioRecorder::new().unwrap();
        recorder.worker_handle = Some(thread::spawn(|| panic!("capture failed")));
        recorder.cmd_tx = Some(mpsc::channel().0);
        recorder.wake_tx = Some(mpsc::channel().0);
        recorder.bluetooth = true;
        assert!(recorder
            .close()
            .unwrap_err()
            .to_string()
            .contains("panicked"));
        assert!(recorder.worker_handle.is_none() && recorder.cmd_tx.is_none());
        assert!(recorder.wake_tx.is_none() && !recorder.bluetooth);
        recorder.close().unwrap();
    }

    /// Runs a consumer whose microphone dropped out, recording ten 480-sample
    /// chunks before the dropout and, if `new_rate` is set, ten after it comes back
    /// on the second attempt. Returns the capture and the reconnect attempts.
    fn record_through_dropout(new_rate: Option<u32>) -> (super::CapturedRecording, usize) {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let stream_error = Arc::new(AtomicBool::new(false));
        let attempts = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let worker = {
            let stop_flag = Arc::clone(&stop_flag);
            let stream_error = Arc::clone(&stream_error);
            let attempts = Arc::clone(&attempts);
            thread::spawn(move || {
                run_consumer(
                    16_000,
                    None,
                    sample_rx,
                    cmd_rx,
                    None,
                    stop_flag,
                    Arc::clone(&stream_error),
                    true,
                    false,
                    || Ok(()),
                    || Ok(()),
                    || {
                        // The device is back on the second look.
                        if attempts.fetch_add(1, Ordering::SeqCst) == 0 || new_rate.is_none() {
                            return Err("not connected".into());
                        }
                        stream_error.store(false, Ordering::Relaxed);
                        Ok(new_rate.unwrap())
                    },
                );
            })
        };
        let live = Arc::new(super::LiveRecording::default());
        let (ready_tx, _ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Disabled,
                Instant::now(),
                ready_tx,
                Arc::clone(&live),
            ))
            .unwrap();
        let wait_for = |done: &dyn Fn() -> bool| {
            let deadline = Instant::now() + Duration::from_secs(2);
            while !done() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(1));
            }
        };
        for _ in 0..10 {
            sample_tx.send(AudioChunk::Samples(vec![0.1; 480])).unwrap();
        }
        wait_for(&|| live.sample_count() >= 4_800);
        if new_rate == Some(48_000) {
            // This distinctive partial frame is still buffered at the dropout.
            sample_tx.send(AudioChunk::Samples(vec![0.7; 160])).unwrap();
        }
        stream_error.store(true, Ordering::Relaxed);
        if new_rate.is_some() {
            wait_for(&|| !stream_error.load(Ordering::Relaxed));
            for _ in 0..10 {
                sample_tx.send(AudioChunk::Samples(vec![0.2; 480])).unwrap();
            }
            // The reconnected stream acknowledges the stop like any other.
            let eos_flag = Arc::clone(&stop_flag);
            let eos_tx = sample_tx.clone();
            thread::spawn(move || {
                while eos_flag.load(Ordering::Relaxed) != FINISH {
                    thread::sleep(Duration::from_millis(1));
                }
                let _ = eos_tx.send(AudioChunk::EndOfStream);
            });
        } else {
            wait_for(&|| attempts.load(Ordering::SeqCst) >= 2);
        }
        let (resp_tx, resp_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(resp_tx, None)).unwrap();
        // A dead stream never acknowledges the stop; the 2 s wait is skipped.
        let captured = resp_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        cmd_tx.send(Cmd::Shutdown).unwrap();
        worker.join().unwrap();
        (captured, attempts.load(Ordering::SeqCst))
    }

    #[test]
    fn a_recording_continues_once_its_microphone_reconnects() {
        let (captured, attempts) = record_through_dropout(Some(16_000));
        assert_eq!(attempts, 2);
        assert_eq!(captured.samples.len(), 20 * 480);
        assert_eq!(captured.samples.last(), Some(&0.2));
    }

    #[test]
    fn changing_rate_preserves_the_last_partial_frame_before_dropout() {
        let (captured, _) = record_through_dropout(Some(48_000));
        assert_eq!(&captured.samples[4800..4960], &[0.7; 160]);
        assert!(captured.samples[5280..]
            .iter()
            .any(|&s| (s - 0.2).abs() < 0.01));
    }

    #[test]
    fn stopping_after_a_dropout_keeps_what_was_captured_without_waiting() {
        let (captured, _) = record_through_dropout(None);
        assert_eq!(captured.samples.len(), 10 * 480);
    }

    fn scripted(speech_frames: usize) -> Box<dyn VoiceActivityDetector> {
        Box::new(ScriptedVad {
            speech_frames,
            seen: 0,
        })
    }

    /// Drives one offline recording session through run_consumer: start, feed
    /// `n_frames` 30 ms frames at 16 kHz (passthrough), stop, and return the
    /// samples the consumer replies with.
    fn run_offline_session(
        detector: Box<dyn VoiceActivityDetector>,
        n_frames: usize,
    ) -> super::CapturedRecording {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let stop_flag_worker = stop_flag.clone();
        let vad = Some(VadConfig {
            detector: Arc::new(Mutex::new(detector)),
            hangover_frames: 2,
        });
        let worker = thread::spawn(move || {
            run_consumer(
                16_000,
                vad,
                sample_rx,
                cmd_rx,
                None,
                stop_flag_worker,
                Arc::new(AtomicBool::new(false)),
                true,
                false,
                || Ok(()),
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
        });

        let (ready_tx, _ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Offline,
                Instant::now(),
                ready_tx,
                Arc::default(),
            ))
            .expect("send start");
        for _ in 0..n_frames {
            sample_tx
                .send(AudioChunk::Samples(vec![0.1f32; 480]))
                .expect("send samples");
        }
        let (resp_tx, resp_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(resp_tx, None)).expect("send stop");
        // Play the producer's part of the stop handshake: once the consumer
        // raises the stop flag, confirm end-of-stream so the drain completes.
        let eos_flag = stop_flag.clone();
        let eos_tx = sample_tx.clone();
        thread::spawn(move || {
            while eos_flag.load(Ordering::Relaxed) != FINISH {
                thread::sleep(Duration::from_millis(1));
            }
            let _ = eos_tx.send(AudioChunk::EndOfStream);
        });

        let samples = resp_rx
            .recv_timeout(Duration::from_secs(5))
            .expect("stop reply");
        let _ = cmd_tx.send(Cmd::Shutdown);
        drop(sample_tx);
        worker.join().expect("join consumer");
        samples
    }

    #[test]
    fn offline_policy_keeps_every_frame_when_speech_is_detected() {
        // Only the first frame is classified as speech; the other nine must
        // still be captured. Guards against regressing to VAD-as-scissors,
        // which spliced audio and mangled words at speech boundaries.
        let samples = run_offline_session(scripted(1), 10);
        assert_eq!(samples.samples.len(), 10 * 480);
        assert!(samples.speech.any());
        // The verdicts still mark where the speech was.
        assert!(samples.speech.overlaps(&(0..480)));
        assert!(!samples.speech.overlaps(&(480..10 * 480)));
    }

    #[test]
    fn speech_ranges_leave_out_smoothing_padding() {
        // Voice in the first three frames. Smoothing confirms it on the second
        // and pads it with the first and a two-frame hangover, none of which
        // count: a window holding only padding holds no voice.
        let smoothed = SmoothedVad::new(scripted(3), 1, 2, 2);
        let samples = run_offline_session(Box::new(smoothed), 10);
        assert!(samples.speech.any());
        assert!(samples.speech.overlaps(&(480..1_440)));
        assert!(!samples.speech.overlaps(&(0..480)));
        assert!(!samples.speech.overlaps(&(1_440..10 * 480)));
        let mut replay = SmoothedVad::new(scripted(3), 1, 2, 2);
        assert_eq!(
            super::SpeechRanges::detect(&samples.samples, &mut replay),
            samples.speech
        );
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn history_draw_marks_ignore_the_pause_after_speech_without_word_times() {
        let samples = vec![0.; 10 * 480];
        let speech = super::SpeechRanges::detect(&samples, scripted(3).as_mut());
        assert_eq!(
            crate::draw::annotate(
                "Move this button",
                &[(4 * 480, None)],
                &speech,
                samples.len(),
                &[]
            ),
            "Move this button [image 1]"
        );
    }

    #[test]
    fn offline_policy_gates_out_silent_sessions() {
        // Preserve silence for diagnostics, but keep the gate closed so the
        // transcription pipeline does not hallucinate words from it.
        let samples = run_offline_session(scripted(0), 10);
        assert_eq!(samples.samples.len(), 10 * 480);
        assert!(!samples.speech.any());
    }

    #[test]
    fn unopened_recorder_does_not_need_reopen() {
        // No worker has been spawned yet, so there is nothing to reap. Guards
        // against inverting the "no worker" case, which would make every first
        // open() take the rebuild path.
        let recorder = AudioRecorder::new().expect("recorder");
        assert!(!recorder.needs_reopen());
    }

    #[test]
    fn a_stream_marked_for_rebuild_requires_reopen() {
        let recorder = AudioRecorder::new().expect("recorder");
        recorder.mark_needs_reopen();
        assert!(recorder.needs_reopen());
    }

    #[test]
    fn failed_resume_closes_readiness_and_requires_reopen() {
        let recorder = AudioRecorder::new().unwrap();
        let stream_error = Arc::clone(&recorder.stream_error);
        let (_sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            run_consumer(
                16_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                Arc::new(AtomicU8::new(CAPTURE)),
                stream_error,
                false,
                false,
                || Err("microphone resume failed".into()),
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
        });
        let (ready_tx, ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Disabled,
                Instant::now(),
                ready_tx,
                Arc::default(),
            ))
            .unwrap();
        assert_eq!(
            ready_rx.recv_timeout(Duration::from_secs(1)),
            Err(mpsc::RecvTimeoutError::Disconnected)
        );
        assert!(recorder.needs_reopen());
        let (stopped_tx, stopped_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(stopped_tx, None)).unwrap();
        assert!(stopped_rx
            .recv_timeout(Duration::from_secs(1))
            .unwrap()
            .samples
            .is_empty());
        cmd_tx.send(Cmd::Shutdown).unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn cancelled_start_cannot_signal_readiness_for_the_next_recording() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (played_tx, played_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let worker_stop_flag = Arc::clone(&stop_flag);
        let worker = thread::spawn(move || {
            run_consumer(
                16_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                worker_stop_flag,
                Arc::new(AtomicBool::new(false)),
                false,
                false,
                || {
                    played_tx.send(()).unwrap();
                    Ok(())
                },
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
        });

        let (old_ready_tx, old_ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Disabled,
                Instant::now(),
                old_ready_tx,
                Arc::default(),
            ))
            .unwrap();
        played_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        let (stopped_tx, stopped_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(stopped_tx, None)).unwrap();
        assert_eq!(
            old_ready_rx.recv_timeout(Duration::from_secs(1)),
            Err(mpsc::RecvTimeoutError::Disconnected)
        );
        sample_tx.send(AudioChunk::EndOfStream).unwrap();
        stopped_rx.recv_timeout(Duration::from_secs(1)).unwrap();

        // Simulate a late callback from the old stream before it was paused.
        sample_tx.send(AudioChunk::Samples(vec![0.1; 480])).unwrap();
        let (ready_tx, ready_rx) = mpsc::channel();
        cmd_tx
            .send(Cmd::Start(
                VadPolicy::Disabled,
                Instant::now(),
                ready_tx,
                Arc::default(),
            ))
            .unwrap();
        played_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert_eq!(
            ready_rx.recv_timeout(Duration::from_millis(20)),
            Err(mpsc::RecvTimeoutError::Timeout)
        );
        sample_tx.send(AudioChunk::Samples(vec![0.2; 480])).unwrap();
        ready_rx.recv_timeout(Duration::from_secs(1)).unwrap();

        cmd_tx.send(Cmd::Shutdown).unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn standby_ends_when_the_pair_loses_stereo_or_the_mic_changes() {
        let now = Instant::now();
        let available = Arc::new(AtomicBool::new(true));
        let probe = Arc::clone(&available);
        let mut hold = super::Standby {
            until: now + Duration::from_secs(7),
            next_check: now,
            compatible: Box::new(move || probe.load(Ordering::Relaxed)),
        };
        assert!(hold.active(now));
        available.store(false, Ordering::Relaxed);
        assert!(!hold.active(now + Duration::from_secs(1)));
        available.store(true, Ordering::Relaxed);
        assert!(!hold.active(now + Duration::from_secs(7)));
    }

    #[test]
    fn standby_reuses_the_stream_but_only_fresh_audio_can_start_a_dictation() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (events, transitions) = mpsc::channel();
        let gate = Arc::new(AtomicU8::new(CAPTURE));
        let worker_gate = Arc::clone(&gate);
        let mut recorder = AudioRecorder::new().unwrap();
        recorder.cmd_tx = Some(cmd_tx);
        recorder.wake_tx = Some(sample_tx.clone());
        recorder.worker_handle = Some(thread::spawn(move || {
            run_consumer(
                16_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                worker_gate,
                Arc::new(AtomicBool::new(false)),
                false,
                false,
                || {
                    events.send("play").unwrap();
                    Ok(())
                },
                || {
                    events.send("pause").unwrap();
                    Ok(())
                },
                || Err("no reconnect in this test".into()),
            )
        }));
        let wait = Duration::from_secs(2);
        let event = || transitions.recv_timeout(wait).unwrap();
        let finish = |duration: Duration, allowed: bool| {
            let producer = sample_tx.clone();
            let signal = Arc::clone(&gate);
            let last = thread::spawn(move || {
                let deadline = Instant::now() + wait;
                while signal.load(Ordering::Relaxed) != FINISH {
                    assert!(Instant::now() < deadline);
                    thread::yield_now();
                }
                producer.send(AudioChunk::EndOfStream).unwrap();
            });
            let now = Instant::now();
            let result = recorder
                .stop_with_standby(Some(super::Standby {
                    until: now + duration,
                    next_check: now,
                    compatible: Box::new(move || allowed),
                }))
                .unwrap();
            last.join().unwrap();
            result
        };

        let (ready, _) = recorder.start(VadPolicy::Disabled).unwrap();
        assert_eq!(event(), "play");
        sample_tx.send(AudioChunk::Samples(vec![0.1; 480])).unwrap();
        ready.recv_timeout(wait).unwrap();
        finish(wait, true);
        // Even a stray callback already in flight cannot leak into the next take.
        sample_tx.send(AudioChunk::Samples(vec![0.9; 480])).unwrap();
        let (ready, live) = recorder.start(VadPolicy::Disabled).unwrap();
        let deadline = Instant::now() + wait;
        while !live.resumed_from_standby() {
            assert!(Instant::now() < deadline);
            thread::yield_now();
        }
        assert!(matches!(ready.try_recv(), Err(mpsc::TryRecvError::Empty)));
        sample_tx.send(AudioChunk::Samples(vec![0.2; 480])).unwrap();
        ready.recv_timeout(wait).unwrap();
        let audio = finish(Duration::from_millis(80), true);
        assert_eq!(&audio.samples[..480], &[0.2; 480]);
        assert_eq!(event(), "pause");
        assert_eq!(gate.load(Ordering::Relaxed), super::DISCARD);

        let (ready, live) = recorder.start(VadPolicy::Disabled).unwrap();
        assert_eq!(event(), "play");
        sample_tx.send(AudioChunk::Samples(vec![0.3; 480])).unwrap();
        ready.recv_timeout(wait).unwrap();
        assert!(!live.resumed_from_standby());
        finish(Duration::from_secs(7), false);
        assert_eq!(event(), "pause");
        recorder.close().unwrap();
    }

    #[test]
    fn command_wakes_preserve_the_final_callback_across_rapid_restarts() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (paused_tx, paused_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let worker_stop_flag = Arc::clone(&stop_flag);
        let mut recorder = AudioRecorder::new().unwrap();
        recorder.cmd_tx = Some(cmd_tx);
        recorder.wake_tx = Some(sample_tx.clone());
        recorder.worker_handle = Some(thread::spawn(move || {
            run_consumer(
                16_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                worker_stop_flag,
                Arc::new(AtomicBool::new(false)),
                false,
                false,
                || Ok(()),
                || {
                    let _ = paused_tx.send(());
                    Ok(())
                },
                || Err("no reconnect in this test".into()),
            );
        }));

        for _ in 0..10 {
            // A callback that finished after the previous pause is stale.
            sample_tx.send(AudioChunk::Samples(vec![0.9; 480])).unwrap();
            let (ready, _live) = recorder.start(VadPolicy::Disabled).unwrap();
            assert_eq!(
                ready.recv_timeout(Duration::from_millis(10)),
                Err(mpsc::RecvTimeoutError::Timeout),
                "a command wake signalled readiness without microphone audio"
            );
            sample_tx.send(AudioChunk::Samples(vec![0.1; 480])).unwrap();
            ready.recv_timeout(Duration::from_secs(1)).unwrap();
            let producer_tx = sample_tx.clone();
            let producer_flag = Arc::clone(&stop_flag);
            let producer = thread::spawn(move || {
                let deadline = Instant::now() + Duration::from_secs(1);
                while producer_flag.load(Ordering::Relaxed) != FINISH {
                    assert!(Instant::now() < deadline, "stop did not reach the consumer");
                    thread::yield_now();
                }
                // Wake messages can also land inside the drain. The final
                // microphone callback must still precede EndOfStream.
                producer_tx.send(AudioChunk::Wake).unwrap();
                producer_tx
                    .send(AudioChunk::Samples(vec![0.2; 240]))
                    .unwrap();
                producer_tx.send(AudioChunk::EndOfStream).unwrap();
            });
            let captured = recorder.stop().unwrap();
            producer.join().unwrap();
            paused_rx.recv_timeout(Duration::from_secs(1)).unwrap();
            assert!(captured.speech.any());
            assert_eq!(&captured.samples[..480], &[0.1; 480]);
            assert_eq!(&captured.samples[480..720], &[0.2; 240]);
            assert!(captured.samples[720..].iter().all(|sample| *sample == 0.0));
        }
        recorder.close().unwrap();
    }

    #[test]
    fn automatic_channel_selection_uses_the_first_input() {
        assert_eq!(effective_input_channel(4, None), 0);
    }

    #[test]
    fn manual_channel_selection_is_preserved_when_valid() {
        assert_eq!(effective_input_channel(4, Some(2)), 2);
    }

    #[test]
    fn invalid_channel_selection_falls_back_to_the_first_input() {
        assert_eq!(effective_input_channel(2, Some(4)), 0);
    }

    #[test]
    fn shutdown_is_processed_without_audio_samples() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (done_tx, done_rx) = mpsc::channel();
        let worker = thread::spawn(move || {
            run_consumer(
                48_000,
                None,
                sample_rx,
                cmd_rx,
                None,
                Arc::new(AtomicU8::new(CAPTURE)),
                Arc::new(AtomicBool::new(false)),
                false,
                false,
                || Ok(()),
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
            let _ = done_tx.send(());
        });

        cmd_tx.send(Cmd::Shutdown).expect("send shutdown");
        let stopped = done_rx.recv_timeout(Duration::from_secs(1));

        // Unblock the old implementation so a failing test still exits cleanly.
        drop(sample_tx);
        worker.join().expect("join consumer");
        assert!(stopped.is_ok(), "shutdown waited for an audio sample");
    }

    #[test]
    fn detects_access_is_denied() {
        assert!(is_microphone_access_denied("Access is denied"));
    }

    #[test]
    fn detects_permission_denied() {
        assert!(is_microphone_access_denied("permission denied"));
    }

    #[test]
    fn detects_windows_error_code() {
        assert!(is_microphone_access_denied("WASAPI error: 0x80070005"));
    }

    #[test]
    fn does_not_match_unrelated_errors() {
        assert!(!is_microphone_access_denied("device not found"));
    }

    #[test]
    fn detects_no_input_device() {
        assert!(is_no_input_device_error("No input device found"));
    }

    #[test]
    fn detects_coreaudio_config_error() {
        assert!(is_no_input_device_error(
            "Failed to fetch preferred config: A backend-specific error has occurred: An unknown error unknown to the coreaudio-rs API occurred"
        ));
    }

    #[test]
    fn level_monitor_emits_without_retaining_audio() {
        let (sample_tx, sample_rx) = mpsc::channel();
        let (cmd_tx, cmd_rx) = mpsc::channel();
        let (level_tx, level_rx) = mpsc::channel();
        let stop_flag = Arc::new(AtomicU8::new(CAPTURE));
        let worker_stop_flag = Arc::clone(&stop_flag);
        let worker = std::thread::spawn(move || {
            run_consumer(
                48_000,
                None,
                sample_rx,
                cmd_rx,
                Some(Arc::new(move |levels| {
                    let _ = level_tx.send(levels);
                })),
                worker_stop_flag,
                Arc::new(AtomicBool::new(false)),
                true,
                true,
                || Ok(()),
                || Ok(()),
                || Err("no reconnect in this test".into()),
            );
        });
        sample_tx
            .send(AudioChunk::Samples(vec![0.1; 4096]))
            .unwrap();
        assert!(!level_rx
            .recv_timeout(Duration::from_secs(1))
            .unwrap()
            .is_empty());
        let (stop_tx, stop_rx) = mpsc::channel();
        cmd_tx.send(Cmd::Stop(stop_tx, None)).unwrap();
        // Mirror the native callback's acknowledgement once Stop is consumed.
        let producer_tx = sample_tx.clone();
        let producer = std::thread::spawn(move || {
            while stop_flag.load(Ordering::Relaxed) != FINISH {
                std::thread::sleep(Duration::from_millis(1));
            }
            producer_tx.send(AudioChunk::EndOfStream).unwrap();
        });
        let captured = stop_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert!(captured.samples.is_empty());
        assert!(!captured.speech.any());
        cmd_tx.send(Cmd::Shutdown).unwrap();
        producer.join().unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn does_not_match_other_errors_for_no_device() {
        assert!(!is_no_input_device_error("permission denied"));
        assert!(!is_no_input_device_error("device not found"));
    }

    #[test]
    fn speech_counts_only_from_where_a_request_starts_listening() {
        let live = super::LiveRecording::default();
        // Before the request listens: audio caught as capture started.
        live.push_for_test(&[0.1; 3200], true);
        let from = live.sample_count();
        assert_eq!(live.spoken_since(from, 16_000), Some(0));
        live.push_for_test(&[0.0; 1600], false);
        assert_eq!(live.spoken_since(from, 16_000), Some(0));
        live.push_for_test(&[0.1; 2400], true);
        assert_eq!(live.spoken_since(from, 16_000), Some(2400));
    }

    #[test]
    fn without_vad_an_open_microphone_is_not_speech_but_a_voice_is() {
        let live = super::LiveRecording::default();
        live.captured().speech = super::SpeechRanges::UNKNOWN;
        // A steady hum, as an open microphone in a quiet room hears.
        let hum: Vec<f32> = (0..9600).map(|i| 0.003 * (i as f32 * 0.07).sin()).collect();
        live.push_for_test(&hum, false);
        assert_eq!(live.spoken_since(0, 16_000), Some(0));
        // A voice well above it.
        let voice: Vec<f32> = (0..3200).map(|i| 0.2 * (i as f32 * 0.1).sin()).collect();
        live.push_for_test(&voice, false);
        assert!(live.spoken_since(0, 16_000).unwrap() >= 2400);
        // Only the latest window counts.
        live.push_for_test(&hum, false);
        assert_eq!(live.spoken_since(0, 6400), Some(0));
    }
}

#[allow(clippy::too_many_arguments)]
fn run_consumer(
    mut in_sample_rate: u32,
    vad: Option<VadConfig>,
    sample_rx: mpsc::Receiver<AudioChunk>,
    cmd_rx: mpsc::Receiver<Cmd>,
    level_cb: Option<Arc<dyn Fn(Vec<f32>) + Send + Sync + 'static>>,
    stop_flag: Arc<AtomicU8>,
    stream_error: Arc<AtomicBool>,
    keep_active_when_idle: bool,
    monitor_levels: bool,
    mut play_stream: impl FnMut() -> Result<(), String>,
    mut pause_stream: impl FnMut() -> Result<(), String>,
    mut reconnect_stream: impl FnMut() -> Result<u32, String>,
) {
    let asr_resampler = |sample_rate: u32| {
        FrameResampler::new(
            sample_rate as usize,
            constants::ASR_SAMPLE_RATE as usize,
            constants::ASR_FRAME_DURATION,
        )
    };
    let mut frame_resampler = asr_resampler(in_sample_rate);

    // Shared with readers of the recording in progress; replaced at each start.
    let mut live = Arc::new(LiveRecording::default());
    let mut recording = false;
    let mut vad_policy = VadPolicy::Offline;
    let mut stream_active = keep_active_when_idle;
    let mut standby: Option<Standby> = None;
    let mut stream_running_at = keep_active_when_idle.then(Instant::now);

    // ---------- latency instrumentation ---------------------------------- //
    // First-chunk arrival exposes the play()->samples-flowing gap; the
    // first-captured log confirms capture begins with the chunk in flight
    // when Cmd::Start lands.
    let mut first_chunk_logged = false;
    let mut awaiting_first_captured_chunk: Option<Instant> = None;
    let mut capture_ready_tx: Option<mpsc::Sender<()>> = None;

    // ---------- spectrum visualisation setup ---------------------------- //
    // Scale the FFT window to the device sample rate so the analysis window
    // (~33 ms) and frequency resolution (~30 Hz/bin) stay roughly constant
    // across devices. A fixed 512-sample window collapses the low vocal
    // buckets onto a single bin at 48 kHz (e.g. built-in laptop mics), and
    // would stutter at ~4-8 updates/sec on an 8-16 kHz Bluetooth headset.
    // Targets: 48 kHz -> 2048, 16 kHz -> 512, 8 kHz -> 256.
    let level_visualiser = |sample_rate: u32| {
        const BUCKETS: usize = 16;
        let target_window = (f64::from(sample_rate) / 30.0).round() as usize;
        let window_size = [256usize, 512, 1024, 2048]
            .into_iter()
            .min_by_key(|w| w.abs_diff(target_window))
            .unwrap();
        AudioVisualiser::new(
            sample_rate,
            window_size,
            BUCKETS,
            400.0,  // vocal_min_hz
            4000.0, // vocal_max_hz
        )
    };
    let mut visualizer = level_visualiser(in_sample_rate);
    // Set while a recording waits for its microphone to come back.
    let mut last_reconnect_attempt: Option<Instant> = None;

    fn handle_frame(
        samples: &[f32],
        recording: bool,
        vad_policy: VadPolicy,
        vad: &Option<VadConfig>,
        out: &mut CapturedRecording,
    ) {
        if !recording {
            return;
        }
        // Keep every frame; the verdicts only mark where speech is, which
        // gates silent recordings and the silent windows of long ones.
        out.samples.extend_from_slice(samples);

        // With VAD disabled (or unavailable: fail open), speech stays unknown.
        let Some(cfg) = vad.as_ref().filter(|_| vad_policy != VadPolicy::Disabled) else {
            return;
        };

        out.speech.observe(
            cfg.detector.lock().unwrap().as_mut(),
            samples,
            out.samples.len(),
        );
    }

    // Poll commands even when a disconnected device stops producing samples
    // without closing its CoreAudio stream.
    loop {
        // A paused stream (on-demand idle) delivers no samples, so waiting on
        // sample_rx there would delay every Cmd::Start by up to the full poll
        // timeout — dead time in which the first word's onset is lost. Wait on
        // the command channel instead so a start is handled the moment it
        // arrives.
        let mut queued_cmd = None;
        if let Some(hold) = &mut standby {
            if stream_error.load(Ordering::Relaxed) || !hold.active(Instant::now()) {
                standby = None;
                if let Err(error) = pause_stream() {
                    log::warn!("Closing standby microphone after pause failed: {error}");
                    return;
                }
                stream_active = false;
                stream_running_at = None;
            }
        }
        let mut pending = if stream_active && standby.is_none() {
            match sample_rx.recv_timeout(Duration::from_millis(50)) {
                Ok(chunk) => Some(chunk),
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
        } else {
            let wait = standby.as_ref().map_or(Duration::from_millis(50), |hold| {
                hold.until
                    .min(hold.next_check)
                    .saturating_duration_since(Instant::now())
            });
            match cmd_rx.recv_timeout(wait) {
                Ok(cmd) => queued_cmd = Some(cmd),
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            }
            None
        };

        // A microphone that drops out mid-recording (a USB reset, say) is
        // reattached as soon as the same device is back, so the rest of the
        // dictation is still captured. It never switches to another microphone.
        // Waiting for an empty queue first keeps the failed stream's last
        // audio on its own sample rate.
        if recording
            && pending.is_none()
            && stream_error.load(Ordering::Relaxed)
            && last_reconnect_attempt.is_none_or(|at| at.elapsed() >= RECONNECT_INTERVAL)
        {
            if last_reconnect_attempt.is_none() {
                log::warn!("Microphone stopped mid-recording; reconnecting when it is back");
            }
            last_reconnect_attempt = Some(Instant::now());
            match reconnect_stream() {
                Ok(sample_rate) => {
                    log::info!("Microphone reconnected; recording continues");
                    last_reconnect_attempt = None;
                    if sample_rate != in_sample_rate {
                        frame_resampler.finish(|frame| {
                            handle_frame(frame, true, vad_policy, &vad, &mut live.captured())
                        });
                        in_sample_rate = sample_rate;
                        frame_resampler = asr_resampler(sample_rate);
                        visualizer = level_visualiser(sample_rate);
                    }
                }
                Err(error) => log::debug!("Microphone reconnect failed: {error}"),
            }
        }

        // Handle pending commands BEFORE the in-flight chunk so a Start
        // captures it. Commands used to be polled after processing, which
        // silently dropped one buffer period of audio (~10ms built-in, up to
        // ~100ms on Bluetooth) at every recording start.
        while let Some(cmd) = queued_cmd.take().or_else(|| cmd_rx.try_recv().ok()) {
            match cmd {
                Cmd::Start(policy, sent_at, ready_tx, recording_buffer) => {
                    let resumed = standby.take().is_some();
                    if resumed || !stream_active || stop_flag.load(Ordering::Relaxed) == DISCARD {
                        // A callback in flight at the previous stop's pause may
                        // have enqueued chunks after the drain finished; while
                        // paused, nothing reads sample_rx, so they are still
                        // queued. Discard them: they are audio from the old
                        // session's stop moment and would otherwise be
                        // prepended to this recording and satisfy the
                        // readiness signal before capture actually resumes.
                        while sample_rx.try_recv().is_ok() {}
                        pending = None;
                        stop_flag.store(CAPTURE, Ordering::Relaxed);
                    }
                    if !stream_active {
                        if let Err(error) = play_stream() {
                            log::error!("{error}");
                            stream_error.store(true, Ordering::Relaxed);
                            // Closing the ready sender triggers start recovery;
                            // the next attempt rebuilds this failed stream.
                            continue;
                        }
                        stream_active = true;
                        stream_running_at = Some(Instant::now());
                        first_chunk_logged = false;
                    }
                    log::debug!(
                        "Cmd::Start processed {:?} after send; capture begins with {} chunk",
                        sent_at.elapsed(),
                        if pending.is_some() {
                            "the in-flight"
                        } else {
                            "the next available"
                        }
                    );
                    awaiting_first_captured_chunk = Some(Instant::now());
                    capture_ready_tx = Some(ready_tx);
                    last_reconnect_attempt = None;
                    vad_policy = policy;
                    live = recording_buffer;
                    live.resumed.store(resumed, Ordering::Relaxed);
                    live.captured().speech = if vad.is_some() && vad_policy != VadPolicy::Disabled {
                        SpeechRanges::default()
                    } else {
                        SpeechRanges::UNKNOWN
                    };
                    recording = true;
                    visualizer.reset();
                    frame_resampler.reset();
                    // Reset the detector and its smoothing before the next recording.
                    if vad_policy != VadPolicy::Disabled {
                        if let Some(cfg) = &vad {
                            let mut det = cfg.detector.lock().unwrap();
                            det.set_hangover_frames(cfg.hangover_frames);
                            det.reset();
                        }
                    }
                }
                Cmd::Stop(reply_tx, requested) => {
                    let received_audio = recording && capture_ready_tx.is_none();
                    recording = false;
                    // If Stop was queued before the first chunk, dropping this
                    // sender prevents a stale ready UI event or start chime.
                    capture_ready_tx = None;
                    awaiting_first_captured_chunk = None;
                    stop_flag.store(FINISH, Ordering::Relaxed);

                    // The chunk in hand arrived before the stop; it belongs to
                    // the recording, so feed it ahead of the drain below.
                    if let Some(AudioChunk::Samples(raw)) = pending.take() {
                        frame_resampler.push(&raw, &mut |frame: &[f32]| {
                            handle_frame(frame, true, vad_policy, &vad, &mut live.captured())
                        });
                    }

                    // Drain all remaining audio until the producer confirms end-of-stream.
                    // The cpal callback sees the stop flag, sends EndOfStream, and goes
                    // silent — guaranteeing every captured sample is in the channel
                    // ahead of the sentinel.
                    // A failed resume left the stream paused, so no callback
                    // can acknowledge the stop and there is nothing to drain.
                    // A failed stream cannot either, so take only what it sent.
                    let mut drained = false;
                    if stream_active {
                        let failed = stream_error.load(Ordering::Relaxed);
                        let wait = if failed {
                            Duration::ZERO
                        } else {
                            Duration::from_secs(2)
                        };
                        loop {
                            match sample_rx.recv_timeout(wait) {
                                Ok(AudioChunk::Samples(remaining)) => {
                                    frame_resampler.push(&remaining, &mut |frame: &[f32]| {
                                        handle_frame(
                                            frame,
                                            true,
                                            vad_policy,
                                            &vad,
                                            &mut live.captured(),
                                        )
                                    });
                                }
                                Ok(AudioChunk::EndOfStream) => {
                                    drained = true;
                                    break;
                                }
                                Ok(AudioChunk::Wake) => {}
                                Err(_) => {
                                    if !failed {
                                        log::warn!(
                                            "Timed out waiting for EndOfStream from audio callback"
                                        );
                                    }
                                    break;
                                }
                            }
                        }
                    }

                    frame_resampler.finish(&mut |frame: &[f32]| {
                        handle_frame(frame, true, vad_policy, &vad, &mut live.captured())
                    });

                    live.handed_off.store(true, Ordering::Release);
                    let _ = reply_tx.send(std::mem::take(&mut *live.captured()));

                    if keep_active_when_idle {
                        stop_flag.store(CAPTURE, Ordering::Relaxed);
                    } else {
                        stop_flag.store(DISCARD, Ordering::Relaxed);
                        if received_audio && drained && last_reconnect_attempt.is_none() {
                            standby = requested;
                        }
                        if standby.is_some() {
                            // Check eligibility before a queued restart can
                            // treat the previous stream as already warm.
                            break;
                        }
                        if let Err(error) = pause_stream() {
                            log::warn!("{error}");
                            // Some ALSA devices cannot pause. Keep their stream
                            // running with the callback gate closed until Start.
                            #[cfg(target_os = "linux")]
                            continue;
                            #[cfg(not(target_os = "linux"))]
                            return;
                        }
                        stream_active = false;
                        stream_running_at = None;
                    }
                }
                Cmd::Shutdown => {
                    stop_flag.store(DISCARD, Ordering::Relaxed);
                    return;
                }
            }
        }

        let raw = match pending.take() {
            Some(AudioChunk::Samples(s)) => s,
            // EndOfStream, or the chunk was consumed by a Stop above.
            _ => continue,
        };

        let chunk_ms = raw.len() as f64 * 1000.0 / in_sample_rate as f64;
        if !first_chunk_logged {
            first_chunk_logged = true;
            log::debug!(
                "first audio chunk arrived {:?} after stream start ({:.1}ms of audio)",
                stream_running_at
                    .map(|started| started.elapsed())
                    .unwrap_or_default(),
                chunk_ms
            );
        }

        // Setup can monitor the same channel and spectrum as dictation without
        // retaining samples. Ordinary idle streams still skip all processing.
        if recording || monitor_levels {
            if let Some(buckets) = visualizer.feed(&raw) {
                if let Some(cb) = &level_cb {
                    cb(buckets);
                }
            }
        }

        if recording {
            frame_resampler.push(&raw, &mut |frame: &[f32]| {
                handle_frame(frame, recording, vad_policy, &vad, &mut live.captured())
            });
        }

        if recording {
            if let Some(started) = awaiting_first_captured_chunk.take() {
                log::debug!(
                    "first captured chunk ({:.1}ms of audio) processed {:?} after Cmd::Start",
                    chunk_ms,
                    started.elapsed()
                );
            }
            if let Some(ready_tx) = capture_ready_tx.take() {
                // Signal only after this chunk has passed through the visualizer
                // and resampler. Silence still counts: readiness means the host
                // is delivering samples, not that VAD has detected speech.
                let _ = ready_tx.send(());
            }
        }
    }
}
