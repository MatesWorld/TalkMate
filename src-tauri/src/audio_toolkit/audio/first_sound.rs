//! When a Bluetooth microphone carries real sound.
//!
//! A Bluetooth headset that switches into its call profile as a recording
//! starts delivers near-digital silence for up to about 1.5 s. A start tone
//! played on its first chunk invites the user to speak into that silence,
//! and their first word is lost. So for a Bluetooth input the recording is
//! ready only once a chunk rises above that silence, or after
//! [`BLUETOOTH_SETTLE_CAP`] in a room that quiet. Wired and built-in
//! microphones are ready with their first chunk, silent or not.
//! Adapted from Hex (MIT), `src/dictation/audio/first_audio.rs`.

use std::time::Duration;

/// RMS level below which a Bluetooth chunk is still the silence of a headset
/// switching profiles (about -86 dBFS). Room noise on a live microphone sits
/// well above it.
const BLUETOOTH_SILENCE_DBFS: f32 = -70.0;

/// The longest a Bluetooth recording waits for real sound before it is ready.
pub const BLUETOOTH_SETTLE_CAP: Duration = Duration::from_millis(2_500);

/// Whether `samples` carry sound above a switching headset's silence.
pub fn carries_sound(samples: &[f32]) -> bool {
    rms_dbfs(samples) >= BLUETOOTH_SILENCE_DBFS
}

fn rms_dbfs(samples: &[f32]) -> f32 {
    if samples.is_empty() {
        return f32::NEG_INFINITY;
    }
    let mean = samples.iter().map(|sample| sample * sample).sum::<f32>() / samples.len() as f32;
    10.0 * mean.max(f32::MIN_POSITIVE).log10()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_switching_headsets_silence_is_not_sound() {
        assert!(!carries_sound(&[]));
        assert!(!carries_sound(&[0.0; 160]));
        // About -86 dBFS.
        assert!(!carries_sound(&[0.00005; 160]));
    }

    #[test]
    fn room_noise_on_a_live_microphone_is_sound() {
        // About -50 dBFS.
        assert!(carries_sound(&[0.003; 160]));
    }
}
