//! Whether audio the VAD heard no speech in is still worth decoding.
//!
//! The VAD alone misses short, soft words on a few hundred milliseconds of
//! audio, and a window skipped on its word drops them from the dictation. So
//! a window is skipped only when it is quiet by both measures: the VAD heard
//! no speech, and no frame rises to speech level over the window's own noise
//! floor.
//!
//! Speech level is any 20 ms frame at least 12 dB above an adaptive noise
//! floor and never quieter than -55 dBFS. The floor starts at the first
//! frame, falls immediately, and rises slowly, so speech between word gaps
//! cannot drag it up to the speech level.
//! Adapted from Hex (MIT): `SpeechFrames` in
//! `src/transcription/pause_segmenter.rs` and `speech_level` in
//! `src/transcription/engine/pause_chunks.rs`.

const FRAME_SAMPLES: usize = crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize / 50;
const SPEECH_MARGIN_DB: f32 = 12.0;
const MINIMUM_SPEECH_DB: f32 = -55.0;
const LOWEST_FLOOR_DB: f32 = -90.0;
/// About 3 dB per second at 50 frames per second.
const FLOOR_RISE_DB_PER_FRAME: f32 = 0.06;

/// DC-removed frame energy in dBFS. Some microphones carry a DC offset far
/// louder than the speech on it; counted as level, it would pin every frame
/// to the floor.
fn level_db(frame: &[f32]) -> f32 {
    let count = frame.len() as f32;
    let mean = frame.iter().sum::<f32>() / count;
    let energy = frame
        .iter()
        .map(|sample| (sample - mean) * (sample - mean))
        .sum::<f32>()
        / count;
    if energy.is_finite() {
        10.0 * energy.max(1e-18).log10()
    } else {
        0.0
    }
}

/// For each frame of 16 kHz `samples`, whether it rises to speech level
/// over their own noise floor.
fn at_speech_level(samples: &[f32]) -> impl Iterator<Item = bool> + '_ {
    let mut floor_db: Option<f32> = None;
    samples.chunks_exact(FRAME_SAMPLES).map(move |frame| {
        let level_db = level_db(frame);
        let floor = match floor_db {
            Some(floor) if level_db >= floor => floor + FLOOR_RISE_DB_PER_FRAME,
            _ => level_db.max(LOWEST_FLOOR_DB),
        };
        floor_db = Some(floor);
        level_db > (floor + SPEECH_MARGIN_DB).max(MINIMUM_SPEECH_DB)
    })
}

/// Whether any frame of 16 kHz `samples` rises to speech level over their
/// own noise floor.
pub fn speech_level(samples: &[f32]) -> bool {
    at_speech_level(samples).any(|speech| speech)
}

/// How many of 16 kHz `samples` are in frames at speech level.
pub fn speech_level_samples(samples: &[f32]) -> usize {
    at_speech_level(samples).filter(|speech| *speech).count() * FRAME_SAMPLES
}

#[cfg(test)]
mod tests {
    use super::*;

    /// White noise at `level_db`, as Hex's tests make it.
    fn noise(duration_ms: usize, level_db: f32, seed: &mut u32) -> Vec<f32> {
        let amplitude = 10f32.powf(level_db / 20.0) * 3f32.sqrt();
        (0..duration_ms * FRAME_SAMPLES / 20)
            .map(|_| {
                *seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                amplitude * ((*seed >> 8) as f32 / (1u32 << 24) as f32 * 2.0 - 1.0)
            })
            .collect()
    }

    #[test]
    fn a_soft_word_rises_to_speech_level_and_room_noise_does_not() {
        let mut seed = 5;
        // A pause, then a short soft word, then the release tail.
        let mut tail = noise(300, -60.0, &mut seed);
        tail.extend(noise(250, -30.0, &mut seed));
        tail.extend(noise(200, -60.0, &mut seed));
        assert!(speech_level(&tail));
        assert!(!speech_level(&noise(800, -60.0, &mut seed)));
        assert!(!speech_level(&[]));
    }
}
