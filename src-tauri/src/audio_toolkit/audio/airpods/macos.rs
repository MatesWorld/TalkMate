use super::{Headset, Levels, Retry, Stereo};
use crate::audio_toolkit::audio::device::macos::bluetooth_id;
use std::time::{Duration, Instant};

unsafe extern "C" {
    fn tm_mac_active() -> bool;
    fn tm_stereo_output(input: u32) -> u32;
    fn tm_headset_running(device: u32) -> bool;
    fn tm_music_playing(input: u32, output: u32) -> bool;
    fn tm_mic_busy(input: u32, output: u32) -> bool;
    fn tm_profile(output: u32) -> u32;
    fn tm_set_stereo(output: u32, enable: bool) -> bool;
    fn tm_stereo_channel(output: u32, channel: u32, level: *mut f32, write: bool) -> bool;
    fn tm_hold_input(input: u32) -> *mut std::ffi::c_void;
    fn tm_release_input(input: u32, proc: *mut std::ffi::c_void);
    fn tm_rate(device: u32) -> f64;
    fn tm_volume(device: u32, level: *mut f32, write: bool) -> bool;
    fn tm_mute(device: u32, mute: *mut u32, write: bool) -> bool;
}

pub(crate) fn mac_active() -> bool {
    unsafe { tm_mac_active() }
}

fn headset(device: &cpal::Device) -> Option<MacHeadset> {
    let input = bluetooth_id(device)?;
    let output = unsafe { tm_stereo_output(input) };
    (output != 0).then_some(MacHeadset { input, output })
}

/// Don't disturb a song or call when launching, resuming, or switching
/// the default microphone in the background. The next shortcut can open it.
pub(crate) fn defer_preparation(device: Option<&cpal::Device>) -> bool {
    device
        .cloned()
        .or_else(crate::audio_toolkit::default_input_device)
        .as_ref()
        .and_then(headset)
        .is_some_and(|h| !mac_active() || h.busy() || h.playing())
}

pub(crate) fn can_retry(device: &cpal::Device, retry: &Retry) -> bool {
    headset(device)
        .is_some_and(|h| retry.allowed(h.input, Instant::now()) && mac_active() && !h.busy())
}

pub(crate) fn prepare(device: &cpal::Device, retry: &mut Retry) -> Option<Stereo<MacHeadset>> {
    let headset = headset(device)?;
    let now = Instant::now();
    if !retry.allowed(headset.input, now) || !mac_active() || headset.busy() {
        return None;
    }
    retry.attempt(headset.input, now);
    Stereo::prepare(headset)
}

pub(crate) struct MacHeadset {
    input: u32,
    output: u32,
}

pub(crate) struct InputHold {
    input: u32,
    proc: *mut std::ffi::c_void,
}

// SAFETY: Core Audio's IOProc ID is an opaque token with no thread affinity.
// It has no client data and only Drop uses it, under the recorder lock.
unsafe impl Send for InputHold {}

impl Drop for InputHold {
    fn drop(&mut self) {
        unsafe { tm_release_input(self.input, self.proc) };
    }
}

impl Headset for MacHeadset {
    type Hold = InputHold;

    fn profile(&self) -> u32 {
        unsafe { tm_profile(self.output) }
    }

    fn busy(&self) -> bool {
        unsafe { tm_mic_busy(self.input, self.output) }
    }

    fn playing(&self) -> bool {
        unsafe { tm_music_playing(self.input, self.output) }
    }

    fn switch(&self, enable: bool) -> bool {
        unsafe { tm_set_stereo(self.output, enable) }
    }

    fn hold(&self) -> Option<Self::Hold> {
        // Give the headset time to publish the new clock before opening CPAL.
        std::thread::sleep(Duration::from_millis(60));
        if unsafe { tm_rate(self.output) } < 48_000.0 {
            return None;
        }
        let proc = unsafe { tm_hold_input(self.input) };
        if proc.is_null() {
            return None;
        }
        Some(InputHold {
            input: self.input,
            proc,
        })
    }

    fn healthy(&self) -> bool {
        unsafe {
            tm_rate(self.input) >= 48_000.0
                && tm_rate(self.output) >= 48_000.0
                && tm_headset_running(self.input)
        }
    }

    fn levels(&self) -> Option<Levels> {
        let mut level = 0.0;
        let main = unsafe { tm_volume(self.output, &mut level, false) }.then_some(level);
        let channel = |id| {
            let mut value = 0.0;
            unsafe { tm_stereo_channel(self.output, id, &mut value, false) }
                .then_some(value)
                .or(main)
                .filter(|v| (0.0..=1.0).contains(v))
        };
        let mut mute = 0;
        Some(Levels {
            left: channel(1)?,
            right: channel(2)?,
            muted: unsafe { tm_mute(self.output, &mut mute, false) }.then_some(mute != 0),
        })
    }

    fn restore(&self, profile: u32, mut levels: Levels) {
        if self.profile() != profile {
            return;
        }
        let Some(previous) = self.levels() else {
            return;
        };
        unsafe {
            if levels.muted == Some(true) && previous.muted == Some(false) {
                tm_mute(self.output, &mut 1, true);
            }
            if !levels.close(previous) {
                let mut main = (levels.left + levels.right) / 2.0;
                if (levels.left - levels.right).abs() > 0.015
                    || !tm_volume(self.output, &mut main, true)
                    || (previous.left - previous.right).abs() > 0.015
                {
                    let mut left = previous.left;
                    if self.profile() == profile
                        && tm_stereo_channel(self.output, 1, &mut levels.left, true)
                        && self.profile() == profile
                        && !tm_stereo_channel(self.output, 2, &mut levels.right, true)
                    {
                        tm_stereo_channel(self.output, 1, &mut left, true);
                    }
                }
            }
            if levels.muted == Some(false)
                && previous.muted == Some(true)
                && self.profile() == profile
            {
                tm_mute(self.output, &mut 0, true);
            }
        }
    }
}
