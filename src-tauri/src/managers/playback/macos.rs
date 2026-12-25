use super::{lower, muffle::Filter, pending, DictationSound, Receiver, Volume};
use std::ffi::c_void;
use std::sync::mpsc::RecvTimeoutError;
use std::time::Duration;

extern "C" {
    fn tm_output() -> u32;
    fn tm_volume(device: u32, value: *mut f32, write: bool) -> bool;
    fn tm_mute(device: u32, value: *mut u32, write: bool) -> bool;
    fn tm_rate(device: u32) -> f64;
    fn tm_request_muffle_access();
    fn tm_start_muffle(device: u32, filter: *mut Filter) -> *mut c_void;
    fn tm_muffle_active(tap: *mut c_void) -> bool;
    fn tm_stop_muffle(tap: *mut c_void);
}

pub(crate) fn request_muffle_access() {
    unsafe { tm_request_muffle_access() }
}

struct Output(u32);

impl Volume for Output {
    fn read(&self) -> Option<f32> {
        let mut volume = 0.0;
        unsafe { tm_volume(self.0, &mut volume, false) }.then_some(volume)
    }

    fn write(&self, mut volume: f32) -> bool {
        unsafe { tm_volume(self.0, &mut volume, true) }
    }
}

pub(super) fn run(sound: DictationSound, stop: &Receiver<()>) {
    let device = unsafe { tm_output() };
    if device == 0 || !pending(stop) {
        return;
    }
    match sound {
        DictationSound::KeepPlaying => return,
        DictationSound::Mute => unsafe {
            let mut muted = 0;
            if tm_mute(device, &mut muted, false) && muted == 0 && tm_mute(device, &mut 1, true) {
                let _ = stop.recv();
                tm_mute(device, &mut 0, true);
            }
            return;
        },
        DictationSound::Muffle => muffle(device, stop),
        DictationSound::Lower => {}
    }
    if pending(stop) && unsafe { tm_output() } == device {
        lower([Output(device)], stop);
    }
}

fn muffle(device: u32, stop: &Receiver<()>) {
    let rate = unsafe { tm_rate(device) };
    if !(8000.0..=384000.0).contains(&rate) {
        return;
    }
    let mut filter = Filter::new(rate as f32);
    // Core Audio owns exclusive access to the filter until tm_stop_muffle
    // synchronously removes the callback. The worker stays here throughout.
    unsafe {
        let tap = tm_start_muffle(device, &mut filter);
        if tap.is_null() {
            return;
        }
        while stop.recv_timeout(Duration::from_millis(350)) == Err(RecvTimeoutError::Timeout) {
            if tm_output() != device || !tm_muffle_active(tap) {
                break;
            }
        }
        tm_stop_muffle(tap);
    }
}

// Called serially by the aggregate device with interleaved Float32 output.
#[no_mangle]
unsafe extern "C" fn tm_filter(
    filter: *mut Filter,
    data: *mut f32,
    count: u32,
    channels: u32,
    restoring: bool,
) {
    let samples = std::slice::from_raw_parts_mut(data, count as usize);
    for frame in samples.chunks_exact_mut(channels as usize) {
        (*filter).frame(frame, restoring);
    }
}
