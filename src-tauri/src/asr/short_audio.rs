use anyhow::Result;

use super::segments::SINGLE_PASS_SAMPLES;
use super::{DecodedSegment, KeepSpan};
use crate::audio_toolkit::constants::ASR_SAMPLE_RATE;

/// Recognition completed without producing any words, rather than failing to run.
#[derive(Debug)]
pub(crate) struct NoSpeech;

impl std::fmt::Display for NoSpeech {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("no speech detected")
    }
}

impl std::error::Error for NoSpeech {}

pub(super) const SHORT_RECORDING_SAMPLES: usize = ASR_SAMPLE_RATE as usize * 3;
const RETRY_SILENCE_SAMPLES: usize = ASR_SAMPLE_RATE as usize / 2;

/// A short word can decode as blank until the model gets more trailing context.
/// Retry that result once with silence, keeping the captured recording intact.
pub(super) fn transcribe_with_silence_retry(
    samples: &[f32],
    is_cancelled: &impl Fn() -> bool,
    mut transcribe: impl FnMut(&[f32]) -> Result<String>,
) -> Result<String> {
    super::cancellation::check(is_cancelled)?;
    let result = transcribe(samples);
    super::cancellation::check(is_cancelled)?;
    if samples.is_empty()
        || samples.len() > SHORT_RECORDING_SAMPLES
        || !matches!(&result, Err(error) if error.is::<NoSpeech>())
    {
        return result;
    }

    log::info!("Empty transcript for short recording; retrying once with 500 ms trailing silence");
    let mut padded = Vec::with_capacity(samples.len() + RETRY_SILENCE_SAMPLES);
    padded.extend_from_slice(samples);
    padded.resize(samples.len() + RETRY_SILENCE_SAMPLES, 0.0);
    super::cancellation::check(is_cancelled)?;
    let result = transcribe(&padded);
    super::cancellation::check(is_cancelled)?;
    result
}

const LEAD_IN_SAMPLES: usize = ASR_SAMPLE_RATE as usize * 3 / 10;

/// A Parakeet model can emit only blanks for a whole window of real speech,
/// depending on where the window starts (seen with Parakeet Unified). Retry an empty result once
/// with 300 ms of leading silence, which shifts the window. Short recordings
/// keep their trailing-silence retry instead.
pub(super) fn transcribe_with_lead_in_retry(
    samples: &[f32],
    keep: Option<KeepSpan>,
    mut transcribe: impl FnMut(&[f32], Option<KeepSpan>) -> Result<DecodedSegment>,
) -> Result<DecodedSegment> {
    let result = transcribe(samples, keep);
    if samples.len() < SHORT_RECORDING_SAMPLES
        || !matches!(&result, Err(error) if error.is::<NoSpeech>())
    {
        return result;
    }
    log::info!(
        "Blank transcript for a {} ms window; retrying once with 300 ms leading silence",
        samples.len() * 1000 / ASR_SAMPLE_RATE as usize
    );
    let lead_in_seconds = LEAD_IN_SAMPLES as f64 / f64::from(ASR_SAMPLE_RATE);
    if samples.len() + LEAD_IN_SAMPLES > SINGLE_PASS_SAMPLES
        && keep.is_some_and(|keep| keep.start >= lead_in_seconds)
    {
        // Growing a full window would split it across two model passes;
        // silence its first 300 ms of context instead, keeping its length.
        let mut silenced = samples.to_vec();
        silenced[..LEAD_IN_SAMPLES].fill(0.0);
        return transcribe(&silenced, keep);
    }
    let mut padded = vec![0.0; LEAD_IN_SAMPLES];
    padded.extend_from_slice(samples);
    let mut decoded = transcribe(&padded, keep.map(|keep| keep.shifted(lead_in_seconds)))?;
    // Draw marks are on the original recording's timeline.
    for start in &mut decoded.word_starts {
        *start = start.saturating_sub(LEAD_IN_SAMPLES);
    }
    Ok(decoded)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retries_an_empty_window_with_leading_silence_and_a_shifted_span() {
        let window = vec![0.25; 160_000];
        let keep = KeepSpan {
            start: 3.0,
            end: Some(12.0),
        };
        let mut calls = 0;
        let decoded = transcribe_with_lead_in_retry(&window, Some(keep), |audio, span| {
            calls += 1;
            if calls == 1 {
                return Err(NoSpeech.into());
            }
            assert_eq!(audio.len(), window.len() + 4_800);
            assert!(audio[..4_800].iter().all(|sample| *sample == 0.0));
            assert_eq!(
                span,
                Some(KeepSpan {
                    start: 3.3,
                    end: Some(12.3)
                })
            );
            Ok(DecodedSegment {
                word_starts: vec![52_800],
                ..DecodedSegment::plain("words".into())
            })
        })
        .unwrap();
        assert_eq!((decoded.text.as_str(), calls), ("words", 2));
        assert_eq!(decoded.word_starts, [48_000]);
    }

    #[test]
    fn full_windows_silence_their_context_instead_of_growing() {
        let window = vec![0.25; SINGLE_PASS_SAMPLES];
        let keep = KeepSpan {
            start: 3.0,
            end: Some(12.0),
        };
        let mut calls = 0;
        let decoded = transcribe_with_lead_in_retry(&window, Some(keep), |audio, span| {
            calls += 1;
            if calls == 1 {
                return Err(NoSpeech.into());
            }
            assert_eq!(audio.len(), window.len());
            assert!(audio[..4_800].iter().all(|sample| *sample == 0.0));
            assert_eq!(audio[4_800], 0.25);
            assert_eq!(span, Some(keep));
            Ok(DecodedSegment {
                word_starts: vec![52_800],
                ..DecodedSegment::plain("words".into())
            })
        })
        .unwrap();
        assert_eq!(calls, 2);
        assert_eq!(decoded.word_starts, [52_800]);
    }

    #[test]
    fn short_windows_skip_the_lead_in_retry() {
        let mut calls = 0;
        let result = transcribe_with_lead_in_retry(&vec![0.25; 16_000], None, |_, _| {
            calls += 1;
            Err(NoSpeech.into())
        });
        assert!(result.is_err());
        assert_eq!(calls, 1);
    }

    #[test]
    fn retries_empty_recognition_with_unchanged_audio_and_half_second_silence() {
        let original = vec![0.25; 19_200];
        let mut calls = 0;
        let text = transcribe_with_silence_retry(&original, &|| false, |audio| {
            calls += 1;
            if calls == 1 {
                assert_eq!(audio, original);
                return Err(NoSpeech.into());
            }
            assert_eq!(&audio[..original.len()], original);
            assert_eq!(audio.len(), original.len() + 8_000);
            assert!(audio[original.len()..].iter().all(|sample| *sample == 0.0));
            Ok("Cause".into())
        })
        .unwrap();
        assert_eq!(text, "Cause");
        assert_eq!(calls, 2);
    }

    #[test]
    fn never_retries_success_other_errors_empty_audio_or_long_recordings() {
        for (length, outcome) in [(16_000, 0), (16_000, 1), (0, 2), (48_001, 2)] {
            let mut calls = 0;
            let result = transcribe_with_silence_retry(&vec![0.0; length], &|| false, |_| {
                calls += 1;
                match outcome {
                    0 => Ok("Cause".into()),
                    1 => Err(anyhow::anyhow!("model unavailable")),
                    _ => Err(NoSpeech.into()),
                }
            });
            assert_eq!(calls, 1);
            assert_eq!(result.is_ok(), outcome == 0);
        }
    }

    #[test]
    fn stops_after_one_retry_even_if_recognition_is_still_empty() {
        let mut calls = 0;
        let error = transcribe_with_silence_retry(&vec![0.0; 48_000], &|| false, |_| {
            calls += 1;
            Err(NoSpeech.into())
        })
        .unwrap_err();
        assert!(error.is::<NoSpeech>());
        assert_eq!(calls, 2);
    }

    #[test]
    fn cancelled_recognition_never_starts_or_retries() {
        let error = transcribe_with_silence_retry(&[0.25; 480], &|| true, |_| {
            panic!("cancelled recognition must not start")
        })
        .unwrap_err();
        assert!(!error.is::<NoSpeech>());

        let cancelled = std::cell::Cell::new(false);
        let mut calls = 0;
        let error = transcribe_with_silence_retry(&[0.25; 480], &|| cancelled.get(), |_| {
            calls += 1;
            cancelled.set(true);
            Err(NoSpeech.into())
        })
        .unwrap_err();
        assert_eq!(calls, 1);
        assert!(!error.is::<NoSpeech>());
    }
}
