//! Playback stays off the microphone thread. A single worker finishes restoring
//! one dictation before taking the next snapshot, even on a fast restart.
use crate::settings::DictationSound;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::thread::{self, JoinHandle};
#[cfg(any(windows, target_os = "macos", test))]
use std::time::Duration;

#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub(crate) use macos::request_muffle_access;
#[cfg(any(target_os = "macos", test))]
mod muffle;
#[cfg(windows)]
mod windows;

#[derive(Default)]
pub(super) struct Playback {
    requests: Option<Sender<(DictationSound, Receiver<()>)>>,
    worker: Option<JoinHandle<()>>,
    active: Option<Sender<()>>,
}

impl Playback {
    pub fn start(&mut self, sound: DictationSound) {
        if sound == DictationSound::KeepPlaying || self.active.is_some() {
            return;
        }
        if self.requests.is_none() {
            let (tx, rx) = mpsc::channel::<(DictationSound, Receiver<()>)>();
            let worker = thread::Builder::new()
                .name("dictation-playback".into())
                .spawn(move || {
                    for (sound, stop) in rx {
                        if !pending(&stop) {
                            continue;
                        }
                        #[cfg(windows)]
                        windows::run(sound, &stop);
                        #[cfg(target_os = "macos")]
                        macos::run(sound, &stop);
                        #[cfg(target_os = "linux")]
                        if sound == DictationSound::Mute {
                            linux::run(&stop);
                        }
                    }
                });
            let Ok(worker) = worker else { return };
            self.worker = Some(worker);
            self.requests = Some(tx);
        }
        let (cancel, stop) = mpsc::channel();
        if self.requests.as_ref().unwrap().send((sound, stop)).is_ok() {
            self.active = Some(cancel);
        }
    }

    pub fn stop(&mut self) {
        self.active = None;
    }

    pub fn shutdown(&mut self) {
        self.stop();
        self.requests = None;
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

fn pending(stop: &Receiver<()>) -> bool {
    matches!(stop.try_recv(), Err(TryRecvError::Empty))
}

#[cfg(any(windows, target_os = "macos", test))]
trait Volume {
    fn read(&self) -> Option<f32>;
    fn write(&self, value: f32) -> bool;
}

#[cfg(any(windows, target_os = "macos", test))]
struct Level<V> {
    output: V,
    original: f32,
    observed: f32,
    requested: f32,
}

#[cfg(any(windows, target_os = "macos", test))]
impl<V: Volume> Level<V> {
    fn new(output: V) -> Option<Self> {
        let original = output.read()?;
        (original > 0.0).then_some(Self {
            output,
            original,
            observed: original,
            requested: original,
        })
    }

    fn adjust(&mut self, factor: f32) -> bool {
        // Bluetooth controls can report our previous write a few ticks late.
        // A change outside that range belongs to the user. Leave it alone.
        let Some(current) = self.output.read() else {
            if self.requested != self.original {
                self.output.write(self.original);
            }
            return false;
        };
        // Allow half a conventional 16-step hardware volume increment when
        // a write has not yet settled. Software mixers report exact levels.
        let tolerance = if self.observed == self.requested {
            0.002
        } else {
            1.0 / 32.0
        };
        let low = self.observed.min(self.requested) - tolerance;
        let high = self.observed.max(self.requested) + tolerance;
        if !(low..=high).contains(&current) {
            return false;
        }
        let target = self.original * factor;
        if !self.output.write(target) {
            // A transient failure partway through the fade must not strand
            // this output at the previous step.
            self.output.write(self.original);
            return false;
        }
        self.requested = target;
        self.observed = self.output.read().unwrap_or(current);
        true
    }
}

#[cfg(any(windows, target_os = "macos", test))]
fn lower(outputs: impl IntoIterator<Item = impl Volume>, stop: &Receiver<()>) {
    let mut levels: Vec<_> = outputs.into_iter().filter_map(Level::new).collect();
    if levels.is_empty() || !pending(stop) {
        return;
    }
    // Fade to 30% over 120 ms and ease back over 320 ms.
    let mut step = 0;
    let factor = |step: i32| 1.0 - 0.7 * step as f32 / 8.0;
    while step < 8
        && stop
            .recv_timeout(Duration::from_millis(15))
            .is_err_and(|e| e == mpsc::RecvTimeoutError::Timeout)
    {
        step += 1;
        levels.retain_mut(|level| level.adjust(factor(step)));
        if levels.is_empty() {
            return;
        }
    }
    if step == 8 {
        let _ = stop.recv();
    }
    while step > 0 && !levels.is_empty() {
        step -= 1;
        levels.retain_mut(|level| level.adjust(factor(step)));
        if step > 0 {
            thread::sleep(Duration::from_millis(40));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    impl Volume for &Cell<f32> {
        fn read(&self) -> Option<f32> {
            Some(self.get())
        }
        fn write(&self, value: f32) -> bool {
            self.set(value);
            true
        }
    }

    #[test]
    fn stop_and_shutdown_cancel_only_the_current_request() {
        // Keep the real cancellation channels, with a test receiver in place
        // of the worker so this never touches the machine's output.
        let (tx, requests) = mpsc::channel();
        let mut playback = Playback {
            requests: Some(tx),
            ..Playback::default()
        };
        playback.start(DictationSound::KeepPlaying);
        assert!(requests.try_recv().is_err());
        playback.start(DictationSound::Lower);
        let (sound, first) = requests.try_recv().unwrap();
        assert_eq!(sound, DictationSound::Lower);
        playback.start(DictationSound::Mute);
        assert!(requests.try_recv().is_err());
        assert!(pending(&first));
        playback.stop();
        playback.stop();
        playback.start(DictationSound::Muffle);
        let (_, second) = requests.try_recv().unwrap();
        assert!(!pending(&first));
        assert!(pending(&second));
        playback.shutdown();
        assert!(!pending(&second));
    }

    #[test]
    fn lower_is_relative_and_preserves_manual_changes() {
        let volume = Cell::new(0.5);
        let mut level = Level::new(&volume).unwrap();
        assert!(level.adjust(0.3));
        assert_eq!(volume.get(), 0.15);
        assert!(level.adjust(1.0));
        assert_eq!(volume.get(), 0.5);
        assert!(level.adjust(0.3));
        volume.set(0.75);
        assert!(!level.adjust(1.0));
        assert_eq!(volume.get(), 0.75);
        assert!(Level::new(&Cell::new(0.0)).is_none());
    }

    #[test]
    fn delayed_volume_reads_and_failed_writes_do_not_strand_audio() {
        struct Delayed {
            current: Cell<f32>,
            requested: Cell<f32>,
            fail: Cell<bool>,
        }
        impl Volume for Delayed {
            fn read(&self) -> Option<f32> {
                Some(self.current.get())
            }

            fn write(&self, value: f32) -> bool {
                if self.fail.replace(false) {
                    return false;
                }
                self.requested.set(value);
                true
            }
        }
        let mut level = Level::new(Delayed {
            current: Cell::new(0.8),
            requested: Cell::new(0.8),
            fail: Cell::new(false),
        })
        .unwrap();
        assert!(level.adjust(0.5));
        level.output.current.set(0.375); // delayed, rounded down from 0.4
        assert!(level.adjust(0.3));
        level.output.current.set(level.output.requested.get());
        assert!(level.adjust(1.0));
        assert_eq!(level.output.requested.get(), 0.8);
        level.output.current.set(0.8);
        assert!(level.adjust(0.5));
        level.output.current.set(0.4);
        level.output.fail.set(true);
        assert!(!level.adjust(0.3));
        assert_eq!(level.output.requested.get(), 0.8);
    }

    #[test]
    fn cancelled_request_does_not_change_volume() {
        let volume = Cell::new(0.8);
        let (cancel, stop) = mpsc::channel();
        drop(cancel);
        lower([&volume], &stop);
        assert_eq!(volume.get(), 0.8);
    }
}
