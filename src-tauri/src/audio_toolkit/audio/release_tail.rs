//! How much audio a recording keeps after the user stops it.
//!
//! A user often lets go of the shortcut (or taps to stop) while still saying
//! the last word. When the VAD hears speech running into the stop, capture
//! goes on until that speech has been quiet for [`QUIET_END`], and never
//! longer than [`MAX_RELEASE_TAIL`]. When the user had already finished
//! speaking, the recording stops at once, so the common case adds no delay.
//! Adapted from Hex (MIT), `src/dictation/release_tail.rs`.

use std::{ops::Range, time::Duration};

const SAMPLES_PER_MS: usize = crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize / 1_000;

/// The longest a tail runs past the stop.
pub const MAX_RELEASE_TAIL: Duration = Duration::from_millis(600);
/// Quiet after the last speech that ends the tail. Long enough to ride out
/// the dips the VAD shows inside a word.
const QUIET_END: Duration = Duration::from_millis(150);
/// Speech counts as running into the stop when it ended no earlier than this
/// before it.
const TALKING_GAP: Duration = Duration::from_millis(90);
/// How much speech the window before the stop must hold, so a key click alone
/// never grows a tail.
const SUSTAINED_SPEECH: Duration = Duration::from_millis(90);
const SUSTAINED_WINDOW: Duration = Duration::from_millis(300);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ReleaseTail {
    /// Keep capturing: the last word is still being said.
    Waiting,
    /// Stop now.
    Done,
}

fn samples(duration: Duration) -> usize {
    duration.as_millis() as usize * SAMPLES_PER_MS
}

/// The tail of a recording stopped when it had `release` samples, now that it
/// has `heard`. `speech` holds where the VAD heard speech, in order; `None`
/// (VAD off) keeps no tail.
pub fn release_tail(speech: Option<&[Range<usize>]>, release: usize, heard: usize) -> ReleaseTail {
    let Some(speech) = speech else {
        return ReleaseTail::Done;
    };
    if !talking_at(speech, release) || heard >= release + samples(MAX_RELEASE_TAIL) {
        return ReleaseTail::Done;
    }
    let last_end = speech.last().map_or(0, |range| range.end);
    if heard >= last_end + samples(QUIET_END) {
        ReleaseTail::Done
    } else {
        ReleaseTail::Waiting
    }
}

/// Whether sustained speech runs into sample `at`.
fn talking_at(speech: &[Range<usize>], at: usize) -> bool {
    let Some(last) = speech.iter().rev().find(|range| range.start < at) else {
        return false;
    };
    if last.end.min(at) + samples(TALKING_GAP) < at {
        return false;
    }
    let window = at.saturating_sub(samples(SUSTAINED_WINDOW))..at;
    let heard: usize = speech
        .iter()
        .map(|range| {
            range
                .end
                .min(window.end)
                .saturating_sub(range.start.max(window.start))
        })
        .sum();
    heard >= samples(SUSTAINED_SPEECH)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ms(ms: usize) -> usize {
        ms * SAMPLES_PER_MS
    }

    /// Speech ranges given in milliseconds.
    fn speech(ranges: &[(usize, usize)]) -> Vec<Range<usize>> {
        ranges
            .iter()
            .map(|&(start, end)| ms(start)..ms(end))
            .collect()
    }

    #[test]
    fn a_word_still_said_at_the_stop_keeps_capturing() {
        // Speech from 500 ms runs into a stop at 1000 ms.
        let speech = speech(&[(500, 1_000)]);
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_000)),
            ReleaseTail::Waiting
        );
    }

    #[test]
    fn the_tail_ends_once_the_last_word_goes_quiet() {
        // The word ran on 200 ms past the stop.
        let speech = speech(&[(500, 1_200)]);
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_300)),
            ReleaseTail::Waiting
        );
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_350)),
            ReleaseTail::Done
        );
    }

    #[test]
    fn the_tail_never_runs_past_its_cap() {
        let speech = speech(&[(500, 5_000)]);
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_590)),
            ReleaseTail::Waiting
        );
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_600)),
            ReleaseTail::Done
        );
    }

    #[test]
    fn a_user_already_quiet_at_the_stop_gets_no_tail() {
        let speech = speech(&[(200, 800)]);
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_000)),
            ReleaseTail::Done
        );
    }

    #[test]
    fn a_click_at_the_stop_gets_no_tail() {
        let speech = speech(&[(200, 500), (970, 1_000)]);
        assert_eq!(
            release_tail(Some(&speech), ms(1_000), ms(1_000)),
            ReleaseTail::Done
        );
    }

    #[test]
    fn without_a_vad_there_is_no_tail() {
        assert_eq!(release_tail(None, ms(1_000), ms(1_000)), ReleaseTail::Done);
    }
}
