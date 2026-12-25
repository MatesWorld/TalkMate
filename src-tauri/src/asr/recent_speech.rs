//! The user's recent speech, put in front of a one-word recording.
//!
//! Fluid Speech Pro knows 25 languages. Given one word and no context
//! they sometimes pick the wrong one ("six" as "seks", "nine" as "nein") or
//! drop it. Decoding the word after the last 6 s of the user's own speech, and
//! keeping only the word's own span, cut wrong single words on Speech Commands
//! from 18.9% to 7.1% for Pro and from 18.3% to 7.3% for Mini (speech-model
//! benchmark on an M4), and added no words to 100 recordings of room noise.
//! When no word comes out after it, the recording is decoded alone as before,
//! which also helped casual one-word replies. 3-6 s phrases got worse, so only
//! recordings up to 3 s use it. The buffer keeps each dictation's speech, not
//! the silence around it, and at launch is rebuilt from the newest History
//! recordings: speech on another mic, or even another voice, still beat none
//! on Speech Commands (though not on casual replies).

use crate::audio_toolkit::constants::ASR_SAMPLE_RATE;
use talkmate_core::recognition::RecognitionTerm;

const SAMPLES_PER_SECOND: usize = ASR_SAMPLE_RATE as usize;
/// How much recent speech is kept: 6 s beat 1.5, 3 and 10 s.
const KEPT_SAMPLES: usize = SAMPLES_PER_SECOND * 6;
/// Quiet between remembered dictations.
const JOIN_SAMPLES: usize = SAMPLES_PER_SECOND / 4;
/// Quiet between the recent speech and the new recording. The models emit a
/// word's first token up to ~0.2 s before it is spoken, and FluidAudio reports
/// tokens a frame (80 ms) early, so words are kept from halfway through a 1 s
/// pause: a 0.3 s one dropped the first of two words spoken at once.
const GAP_SAMPLES: usize = SAMPLES_PER_SECOND;

/// Speech from the user's latest dictations, newest last, at most 6 s.
#[derive(Default)]
pub(crate) struct RecentSpeech {
    samples: Vec<f32>,
}

/// What to decode a short recording after, and where its own words start.
pub(crate) struct LeadIn {
    /// The recent speech, then a pause; the recording goes after it.
    pub(crate) audio: Vec<f32>,
    /// Seconds into `audio` from which words are kept: halfway through the
    /// pause, so a word spoken the instant the recording starts is kept, and
    /// the remembered speech (which ends 100 ms before the pause) is not.
    pub(crate) keep_from: f64,
}

impl RecentSpeech {
    /// The buffer rebuilt from earlier dictations, given newest first. Stops
    /// pulling recordings once it has 6 s of speech.
    pub(crate) fn recalled(newest_first: impl IntoIterator<Item = Vec<f32>>) -> Self {
        let mut speeches = Vec::new();
        let mut kept = 0;
        for recording in newest_first {
            let speech = trimmed_to_speech(&recording);
            if speech.is_empty() {
                continue;
            }
            if !speeches.is_empty() {
                kept += JOIN_SAMPLES;
            }
            kept += speech.len();
            speeches.push(newest_kept(speech).to_vec());
            if kept >= KEPT_SAMPLES {
                break;
            }
        }
        let mut recent = Self::default();
        for speech in speeches.iter().rev() {
            recent.push(speech);
        }
        recent
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    /// Adds a dictation's speech, trimmed of the silence around it.
    pub(crate) fn remember(&mut self, recording: &[f32]) {
        self.push(trimmed_to_speech(recording));
    }

    fn push(&mut self, speech: &[f32]) {
        if speech.is_empty() {
            return;
        }
        if !self.samples.is_empty() {
            self.samples.resize(self.samples.len() + JOIN_SAMPLES, 0.0);
        }
        self.samples.extend_from_slice(newest_kept(speech));
        let excess = self.samples.len().saturating_sub(KEPT_SAMPLES);
        self.samples.drain(..excess);
    }

    /// The recent speech and a short pause to decode a recording after;
    /// `None` when there is none.
    pub(crate) fn lead_in(&self) -> Option<LeadIn> {
        if self.samples.is_empty() {
            return None;
        }
        let mut audio = Vec::with_capacity(self.samples.len() + GAP_SAMPLES);
        audio.extend_from_slice(&self.samples);
        audio.resize(self.samples.len() + GAP_SAMPLES, 0.0);
        let keep_from = (self.samples.len() + GAP_SAMPLES / 2) as f64 / SAMPLES_PER_SECOND as f64;
        Some(LeadIn { audio, keep_from })
    }
}

/// Words decoded after recent speech, cased and punctuated as the model would
/// a recording on its own: a lowercase first word (not one like "iPhone", nor
/// a Personal Vocabulary spelling like "npm") is capitalized and a trailing
/// comma becomes a full stop. TalkMate's insertion casing lowercases it again
/// when it continues a sentence.
pub(crate) fn as_standalone(text: &str, vocabulary: &[RecognitionTerm]) -> String {
    let mut text = text.trim().to_string();
    let first_word: String = text.chars().take_while(|c| c.is_alphabetic()).collect();
    let saved_spelling = vocabulary
        .iter()
        .any(|term| term.text.split_whitespace().next() == Some(first_word.as_str()));
    if !first_word.is_empty() && !saved_spelling && first_word.chars().all(char::is_lowercase) {
        let mut chars = text.chars();
        let first = chars.next().expect("non-empty");
        text = first.to_uppercase().chain(chars).collect();
    }
    if let Some(stripped) = text.strip_suffix(',') {
        text = format!("{stripped}.");
    }
    text
}

/// The end of `speech` the buffer can hold, so a long dictation is not copied whole.
fn newest_kept(speech: &[f32]) -> &[f32] {
    &speech[speech.len().saturating_sub(KEPT_SAMPLES)..]
}

/// `recording` from its first to its last voiced 20 ms frame (within 35 dB of
/// its loudest, and above -60 dBFS), with 100 ms either side.
fn trimmed_to_speech(recording: &[f32]) -> &[f32] {
    const FRAME: usize = SAMPLES_PER_SECOND / 50;
    const MARGIN: usize = SAMPLES_PER_SECOND / 10;
    let levels: Vec<f32> = recording
        .chunks_exact(FRAME)
        .map(|frame| {
            let power = frame.iter().map(|s| s * s).sum::<f32>() / FRAME as f32;
            10.0 * (power + 1e-12).log10()
        })
        .collect();
    let Some(loudest) = levels.iter().copied().reduce(f32::max) else {
        return &recording[..0];
    };
    let threshold = (loudest - 35.0).max(-60.0);
    let voiced = |level: &&f32| **level > threshold;
    let (Some(first), Some(last)) = (
        levels.iter().position(|level| voiced(&level)),
        levels.iter().rposition(|level| voiced(&level)),
    ) else {
        return &recording[..0];
    };
    let start = (first * FRAME).saturating_sub(MARGIN);
    let end = ((last + 1) * FRAME + MARGIN).min(recording.len());
    &recording[start..end]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tone(seconds: f32) -> Vec<f32> {
        (0..(seconds * SAMPLES_PER_SECOND as f32) as usize)
            .map(|i| 0.3 * (i as f32 * 0.05).sin())
            .collect()
    }

    fn padded(speech: &[f32]) -> Vec<f32> {
        let mut recording = vec![0.0; SAMPLES_PER_SECOND / 2];
        recording.extend_from_slice(speech);
        recording.resize(recording.len() + SAMPLES_PER_SECOND / 2, 0.0);
        recording
    }

    #[test]
    fn keeps_only_the_last_six_seconds_of_speech() {
        let mut recent = RecentSpeech::default();
        assert!(recent.lead_in().is_none());
        recent.remember(&padded(&tone(1.0)));
        let first = recent.lead_in().unwrap();
        // The tone with its 100 ms margins, then the pause before the new word.
        let speech = SAMPLES_PER_SECOND * 12 / 10;
        assert_eq!(first.audio.len(), speech + GAP_SAMPLES);
        assert!(first.audio[speech..].iter().all(|s| *s == 0.0));
        // Words are kept from halfway through the pause.
        assert!((first.keep_from - 1.7).abs() < 1e-9);
        for _ in 0..10 {
            recent.remember(&padded(&tone(1.0)));
        }
        assert_eq!(
            recent.lead_in().unwrap().audio.len(),
            KEPT_SAMPLES + GAP_SAMPLES
        );
    }

    #[test]
    fn ignores_recordings_without_sound() {
        let mut recent = RecentSpeech::default();
        recent.remember(&vec![0.0; SAMPLES_PER_SECOND * 2]);
        recent.remember(&[]);
        assert!(recent.lead_in().is_none());
    }

    #[test]
    fn recalls_the_newest_speech_oldest_first() {
        let loud: Vec<f32> = tone(4.0).iter().map(|s| s * 2.0).collect();
        let pulled = std::cell::Cell::new(0);
        let newest_first = [
            padded(&loud),
            vec![0.0; SAMPLES_PER_SECOND],
            padded(&tone(4.0)),
        ]
        .into_iter()
        .chain(std::iter::repeat_with(|| panic!("read past 6 s of speech")))
        .inspect(|_| pulled.set(pulled.get() + 1));
        let recent = RecentSpeech::recalled(newest_first);
        assert_eq!(pulled.get(), 3);
        let audio = recent.lead_in().unwrap().audio;
        assert_eq!(audio.len(), KEPT_SAMPLES + GAP_SAMPLES);
        // The newest (louder) recording ends the buffer, right before the pause.
        let loudest = |samples: &[f32]| samples.iter().fold(0.0f32, |m, s| m.max(s.abs()));
        assert!(loudest(&audio[..SAMPLES_PER_SECOND]) < 0.31);
        assert!(loudest(&audio[KEPT_SAMPLES - SAMPLES_PER_SECOND..KEPT_SAMPLES]) > 0.59);
        assert!(RecentSpeech::recalled(Vec::<Vec<f32>>::new()).is_empty());
    }

    #[test]
    fn recall_counts_one_pause_between_two_recordings() {
        // 2.9 s, a 0.25 s pause and 2.8 s of speech fall just short of 6 s.
        let pulled = std::cell::Cell::new(0);
        let newest_first = [tone(2.7), tone(2.6), tone(1.0)]
            .into_iter()
            .map(|speech| padded(&speech))
            .inspect(|_| pulled.set(pulled.get() + 1));
        let recent = RecentSpeech::recalled(newest_first);
        assert_eq!(pulled.get(), 3);
        assert_eq!(
            recent.lead_in().unwrap().audio.len(),
            KEPT_SAMPLES + GAP_SAMPLES
        );
    }

    #[test]
    fn kept_words_are_cased_as_a_recording_on_its_own() {
        assert_eq!(as_standalone("backward.", &[]), "Backward.");
        assert_eq!(as_standalone(" bed,", &[]), "Bed.");
        assert_eq!(as_standalone("Six.", &[]), "Six.");
        assert_eq!(as_standalone("iPhone is here", &[]), "iPhone is here");
        assert_eq!(as_standalone("4 pm.", &[]), "4 pm.");
        assert_eq!(as_standalone("élan", &[]), "Élan");
        let saved = [RecognitionTerm::new("npm")];
        assert_eq!(as_standalone("npm install", &saved), "npm install");
    }
}
