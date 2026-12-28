use anyhow::Result;
use std::time::Duration;

use super::{CorrectionObservationValue, FocusedInsertionSnapshot, ReadOnlySelection};

pub struct FocusedInsertionService {
    pub(crate) drafts: super::draft::Drafts,
    #[cfg(target_os = "windows")]
    windows_worker: super::windows::WindowsAutomationWorker,
}

impl FocusedInsertionService {
    pub fn new() -> Result<Self> {
        Ok(Self {
            drafts: Default::default(),
            #[cfg(target_os = "windows")]
            windows_worker: super::windows::WindowsAutomationWorker::new()?,
        })
    }

    pub(crate) fn begin_draft(
        self: &std::sync::Arc<Self>,
        generation: u64,
        snapshot: &FocusedInsertionSnapshot,
    ) -> Option<std::sync::mpsc::Sender<String>> {
        if snapshot.secure
            || snapshot.unverified
            || snapshot.context.is_none()
            || snapshot.selection.is_none()
        {
            return None;
        }
        #[cfg(target_os = "macos")]
        let editor = super::macos::draft_editor(snapshot);
        #[cfg(target_os = "windows")]
        let editor = self.windows_worker.draft_editor(snapshot);
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        let editor: Option<Box<dyn super::draft::Editor>> = None;
        if !self.drafts.begin(generation, snapshot, editor?) {
            return None;
        }
        let (send, receive) = std::sync::mpsc::channel::<String>();
        let service = std::sync::Arc::downgrade(self);
        // Keep native reads off the audio and websocket threads. Watch even
        // during silence and cleanup, so moving away and back loses ownership.
        std::thread::Builder::new()
            .name("dictation-draft".into())
            .spawn(move || {
                let interval = Duration::from_millis(200);
                while let Some(service) = service.upgrade() {
                    if !service.drafts.watch(generation) {
                        break;
                    }
                    match receive.recv_timeout(interval) {
                        Ok(first) => {
                            let latest = receive.try_iter().last().unwrap_or(first);
                            service.drafts.preview(generation, &latest, false);
                        }
                        Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                            std::thread::sleep(interval)
                        }
                        Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
                    }
                }
            })
            .ok()?;
        Some(send)
    }

    /// One-time launch prewarm, called once Accessibility permission is
    /// settled. On macOS this announces assistive access to apps as they
    /// activate, so lazily-built accessibility trees (Chromium, Electron)
    /// exist before the first dictation. Other platforms need no preparation.
    pub fn start_prewarm(&self) {
        #[cfg(target_os = "macos")]
        super::macos::start_assistive_access_prewarm();
    }

    /// The focused target now. `with_destination` also reads the app and,
    /// in a browser, the website's host name, for Automatic styling.
    pub fn capture(&self, with_destination: bool) -> Result<Option<FocusedInsertionSnapshot>> {
        #[cfg(target_os = "windows")]
        {
            return self.windows_worker.capture(with_destination);
        }
        #[cfg(not(target_os = "windows"))]
        capture_platform(with_destination)
    }

    pub fn observation_value(
        &self,
        snapshot: &FocusedInsertionSnapshot,
    ) -> Result<Option<CorrectionObservationValue>> {
        #[cfg(target_os = "windows")]
        {
            return self.windows_worker.observation_value(snapshot);
        }
        #[cfg(not(target_os = "windows"))]
        observation_value_platform(snapshot)
    }

    /// Text selected where nothing can be typed, for Write for me only.
    /// See [`ReadOnlySelection`].
    pub fn read_only_selection(&self) -> Result<Option<ReadOnlySelection>> {
        #[cfg(target_os = "windows")]
        {
            self.windows_worker.read_only_selection()
        }
        #[cfg(target_os = "macos")]
        {
            super::macos::read_only_selection()
        }
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        {
            Ok(None)
        }
    }

    pub fn wait_for_observation_change(
        &self,
        snapshot: &FocusedInsertionSnapshot,
        timeout: Duration,
    ) -> Result<bool> {
        wait_for_observation_change_platform(snapshot, timeout)
    }
}

#[cfg(target_os = "macos")]
fn capture_platform(with_destination: bool) -> Result<Option<FocusedInsertionSnapshot>> {
    super::macos::capture(with_destination)
}

#[cfg(target_os = "macos")]
fn observation_value_platform(
    snapshot: &FocusedInsertionSnapshot,
) -> Result<Option<CorrectionObservationValue>> {
    super::macos::observation_value(snapshot)
}

#[cfg(target_os = "macos")]
fn wait_for_observation_change_platform(
    snapshot: &FocusedInsertionSnapshot,
    timeout: Duration,
) -> Result<bool> {
    super::macos::wait_for_observation_change(snapshot, timeout)
}

#[cfg(not(target_os = "macos"))]
fn wait_for_observation_change_platform(
    _snapshot: &FocusedInsertionSnapshot,
    timeout: Duration,
) -> Result<bool> {
    // Platform accessibility stacks that do not expose a reliable value-change
    // event keep the same shared observer contract through a timed fallback.
    std::thread::sleep(timeout.min(Duration::from_millis(250)));
    Ok(true)
}

/// Linux reads no focused target, so no destination either: a dictation
/// there gets the style of Everything else.
#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn capture_platform(_with_destination: bool) -> Result<Option<FocusedInsertionSnapshot>> {
    Ok(None)
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn observation_value_platform(
    _snapshot: &FocusedInsertionSnapshot,
) -> Result<Option<CorrectionObservationValue>> {
    Ok(None)
}
