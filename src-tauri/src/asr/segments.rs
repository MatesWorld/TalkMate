//! Splits long recordings into windows the speech model decodes in one pass.
//!
//! Parakeet decodes at most ~15 s at a time. Recordings up to
//! [`WHOLE_RECORDING_SAMPLES`] go to the engine whole, which windows them
//! itself. Longer audio is cut at pauses into spans of at most
//! [`KEEP_MAX_SAMPLES`]; each span is decoded with a few seconds of
//! neighbouring audio on both sides, and only the words that start inside the
//! span are kept. The context keeps casing and punctuation natural across
//! cuts, and cutting in a pause keeps every word on one side.
//!
//! Measured on LibriSpeech: whole decoding is more accurate up to ~30 s
//! (3.2% vs 3.6% words wrong on 15–30 s clips), pause cuts from ~45 s on
//! (2.1% vs 2.3% at 90 s, 2.2% vs 2.6% at 9 min), and long engine-windowed
//! recordings occasionally lose a whole window of speech.
//!
//! Those are [`SegmentPolicy::PARAKEET`]'s values. Models without word timings
//! use [`SegmentPolicy::pause_cut`]: spans cut at pauses, decoded without
//! context, and cut even in short dictations so most decode while recording.
//!
//! Cut decisions only look at audio up to `span start + keep_max_samples`, so a
//! cut made while recording never moves when more audio arrives. That lets
//! finished spans be decoded during dictation and reused unchanged at release.
//!
//! A span decoded on its own ends where the model hears the audio end, so the
//! model closes it with a full stop and capitalizes the next span, even when
//! the cut fell mid-sentence. A policy with `lookahead` also decodes each span
//! together with the speech that follows its cut (see
//! [`Segmenter::lookaheads`]). That text lends the span its punctuation and
//! casing (see [`talkmate_core::seams`]), never its words.

use std::collections::HashMap;
use std::ops::Range;
use std::sync::Mutex;

use talkmate_core::seams;

use crate::audio_toolkit::constants::ASR_SAMPLE_RATE;

const SAMPLES_PER_SECOND: usize = ASR_SAMPLE_RATE as usize;
/// Recordings up to this length are decoded whole, without cuts.
pub(crate) const WHOLE_RECORDING_SAMPLES: usize = SAMPLES_PER_SECOND * 30;
/// Longest audio FluidAudio decodes in one model pass (14.96 s); windows
/// stay within it so the engine never splits and re-merges them.
pub(super) const SINGLE_PASS_SAMPLES: usize = 239_360;
/// Longest span kept from one window.
const KEEP_MAX_SAMPLES: usize = SAMPLES_PER_SECOND * 9;
/// A cut lands in the last part of each span, where a pause is searched for.
const PAUSE_SEARCH_SAMPLES: usize = SAMPLES_PER_SECOND * 4;
/// Audio decoded before and after a span, so words near a cut keep context.
const LEFT_CONTEXT_SAMPLES: usize = SAMPLES_PER_SECOND * 3;
const RIGHT_CONTEXT_SAMPLES: usize = SAMPLES_PER_SECOND * 29 / 10;
/// Pause detection resolution (10 ms).
const FRAME_SAMPLES: usize = SAMPLES_PER_SECOND / 100;
/// A frame is quiet when it is this far below the span's loud (90th
/// percentile) frames; a pause needs at least `MIN_PAUSE_FRAMES` in a row.
const QUIET_BELOW_LOUD_DB: f32 = 25.0;
const MIN_PAUSE_FRAMES: usize = 3;
/// Speech a lookahead window hears past its span's cut.
const LOOKAHEAD_SAMPLES: usize = SAMPLES_PER_SECOND * 3;
/// Longest lookahead window. With its trailing silence it stays within
/// [`SINGLE_PASS_SAMPLES`].
const LOOKAHEAD_WINDOW_MAX_SAMPLES: usize = SAMPLES_PER_SECOND * 144 / 10;
/// Silence after a window that ends mid-speech. Without it Fluid Speech Pro
/// returned 7 of 510 such windows blank or cut short.
const TRAILING_SILENCE_SAMPLES: usize = SAMPLES_PER_SECOND * 3 / 10;
/// Windows that start mid-recording fade in over 50 ms: an abrupt start can
/// leave a Parakeet model emitting only blanks for the whole window (seen with
/// Parakeet Unified).
const FADE_IN_SAMPLES: usize = SAMPLES_PER_SECOND / 20;

/// Words to keep from a decoded window, in seconds from the window start.
/// `end: None` keeps everything after `start`.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct KeepSpan {
    pub start: f64,
    pub end: Option<f64>,
}

impl KeepSpan {
    pub(crate) fn contains(&self, seconds: f64) -> bool {
        // Emission times are quantized to 80 ms frames; a word starting at the
        // span start belongs to it.
        seconds >= self.start - 0.001 && self.end.is_none_or(|end| seconds < end)
    }

    pub(crate) fn shifted(self, seconds: f64) -> Self {
        Self {
            start: self.start + seconds,
            end: self.end.map(|end| end + seconds),
        }
    }
}

/// One unit of decoding: the window of the recording to decode, and the span
/// of words it contributes. `keep: None` keeps the whole window.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Segment {
    pub window: Range<usize>,
    pub keep: Option<KeepSpan>,
    keep_samples: Range<usize>,
    /// Whether the window ends mid-speech and is decoded with silence after it.
    trailing_silence: bool,
}

type SegmentKey = (usize, usize, usize, usize, bool);

impl Segment {
    /// A window whose words all count.
    pub(crate) fn whole(window: Range<usize>) -> Self {
        Self {
            keep: None,
            keep_samples: window.clone(),
            window,
            trailing_silence: false,
        }
    }

    /// Identifies a decode independently of when it ran.
    fn key(&self) -> SegmentKey {
        (
            self.window.start,
            self.window.end,
            self.keep_samples.start,
            self.keep_samples.end,
            self.trailing_silence,
        )
    }

    /// The recording samples whose words this segment contributes.
    pub(crate) fn kept_samples(&self) -> &Range<usize> {
        &self.keep_samples
    }

    /// The window's audio, faded in when it starts mid-recording.
    pub(crate) fn audio(&self, recording: &[f32]) -> Vec<f32> {
        self.prepare(recording[self.window.clone()].to_vec())
    }

    /// Fades in a window copied out of the recording (see [`Self::audio`]),
    /// and adds the silence after one that ends mid-speech.
    pub(crate) fn prepare(&self, mut audio: Vec<f32>) -> Vec<f32> {
        if self.window.start > 0 {
            let fade = FADE_IN_SAMPLES.min(audio.len());
            for (i, sample) in audio[..fade].iter_mut().enumerate() {
                *sample *= i as f32 / fade as f32;
            }
        }
        if self.trailing_silence {
            audio.resize(audio.len() + TRAILING_SILENCE_SAMPLES, 0.0);
        }
        audio
    }
}

/// How a recording is cut into windows. Parakeet decodes each span with
/// context on both sides and keeps words by timestamp; a model without word
/// timings decodes each pause-cut span on its own instead.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct SegmentPolicy {
    /// Recordings up to this length are decoded whole, without cuts.
    pub whole_recording_samples: usize,
    /// Longest span kept from one window.
    pub keep_max_samples: usize,
    /// Whether windows carry neighbouring audio (needs word timings).
    pub context: bool,
    /// Whether windows without voice are left undecoded, for a model that
    /// makes text up when given only silence.
    pub skip_silent_windows: bool,
    /// Whether each span is also decoded with the speech after its cut, for
    /// its punctuation and casing (see [`Segmenter::lookaheads`]).
    pub lookahead: bool,
}

impl SegmentPolicy {
    pub(crate) const PARAKEET: Self = Self {
        whole_recording_samples: WHOLE_RECORDING_SAMPLES,
        keep_max_samples: KEEP_MAX_SAMPLES,
        context: true,
        skip_silent_windows: false,
        lookahead: false,
    };

    /// Context-free spans of at most `keep_max_seconds`, cut at pauses, for
    /// recordings longer than `whole_seconds`.
    pub(crate) const fn pause_cut(keep_max_seconds: usize, whole_seconds: usize) -> Self {
        Self {
            whole_recording_samples: SAMPLES_PER_SECOND * whole_seconds,
            keep_max_samples: SAMPLES_PER_SECOND * keep_max_seconds,
            context: false,
            skip_silent_windows: false,
            lookahead: false,
        }
    }

    /// The cut search covers the last part of each span, never all of it.
    fn pause_search_samples(&self) -> usize {
        PAUSE_SEARCH_SAMPLES.min(self.keep_max_samples / 2)
    }
}

/// Finds cut points incrementally as audio arrives.
pub(crate) struct Segmenter {
    policy: SegmentPolicy,
    frame_db: Vec<f32>,
    pending: Vec<f32>,
    /// Cut positions in frames; final once made.
    cuts: Vec<usize>,
    /// The level below which a frame counted as quiet when each cut was made.
    quiet_below_db: Vec<f32>,
}

impl Default for Segmenter {
    fn default() -> Self {
        Self::new(SegmentPolicy::PARAKEET)
    }
}

impl Segmenter {
    pub(crate) fn new(policy: SegmentPolicy) -> Self {
        Self {
            policy,
            frame_db: Vec::new(),
            pending: Vec::new(),
            cuts: Vec::new(),
            quiet_below_db: Vec::new(),
        }
    }

    pub(crate) fn push(&mut self, samples: &[f32]) {
        self.pending.extend_from_slice(samples);
        let whole = self.pending.len() / FRAME_SAMPLES * FRAME_SAMPLES;
        for frame in self.pending[..whole].chunks_exact(FRAME_SAMPLES) {
            let power = frame.iter().map(|s| s * s).sum::<f32>() / FRAME_SAMPLES as f32;
            self.frame_db.push(10.0 * (power + 1e-12).log10());
        }
        self.pending.drain(..whole);
        let keep_max = self.policy.keep_max_samples / FRAME_SAMPLES;
        loop {
            let start = self.cuts.last().copied().unwrap_or(0);
            if self.frame_db.len() - start <= keep_max {
                break;
            }
            let (cut, quiet_below_db) = choose_cut(&self.frame_db, start, &self.policy);
            self.cuts.push(cut);
            self.quiet_below_db.push(quiet_below_db);
        }
    }

    /// Segments of a recording of `total` samples, given the audio pushed so
    /// far. With `finished`, the last span runs to the end of the recording;
    /// otherwise only spans whose whole window has arrived are returned.
    pub(crate) fn segments(&self, total: usize, finished: bool) -> Vec<Segment> {
        if total <= self.policy.whole_recording_samples {
            // A recording this short may still finish whole.
            return if finished {
                vec![Segment::whole(0..total)]
            } else {
                Vec::new()
            };
        }
        let mut bounds = vec![0];
        bounds.extend(self.cuts.iter().map(|cut| cut * FRAME_SAMPLES));
        if finished {
            bounds.push(total);
        }
        bounds
            .windows(2)
            .enumerate()
            .filter_map(|(index, span)| {
                let (start, end) = (span[0], span[1]);
                let last = finished && index == bounds.len() - 2;
                if !self.policy.context {
                    return Some(Segment::whole(start..end));
                }
                let mut window_end = if last {
                    total
                } else {
                    end + RIGHT_CONTEXT_SAMPLES
                };
                if window_end > total {
                    if !finished {
                        // The right context has not been recorded yet.
                        return None;
                    }
                    window_end = total;
                }
                let window = start.saturating_sub(LEFT_CONTEXT_SAMPLES)..window_end;
                let seconds =
                    |sample: usize| (sample - window.start) as f64 / SAMPLES_PER_SECOND as f64;
                Some(Segment {
                    keep: Some(KeepSpan {
                        start: seconds(start),
                        end: (!last).then(|| seconds(end)),
                    }),
                    keep_samples: start..if last { usize::MAX } else { end },
                    window,
                    trailing_silence: false,
                })
            })
            .collect()
    }

    /// The lookahead window of each span but the last, in span order: the span
    /// and [`LOOKAHEAD_SAMPLES`] of the speech that follows its cut, counted
    /// from where that speech starts. `None` where only silence follows the
    /// cut, or where the window has not all been recorded yet. With
    /// `finished`, a window the recording ended in runs to the recording's end.
    pub(crate) fn lookaheads(&self, total: usize, finished: bool) -> Vec<Option<Segment>> {
        if !self.policy.lookahead || total <= self.policy.whole_recording_samples {
            return Vec::new();
        }
        let mut next_start = 0;
        self.cuts
            .iter()
            .zip(&self.quiet_below_db)
            .map(|(&cut, &quiet_below_db)| {
                let start = std::mem::replace(&mut next_start, cut) * FRAME_SAMPLES;
                let longest = start + LOOKAHEAD_WINDOW_MAX_SAMPLES;
                // Speech resumes at the first frames as loud as the span's
                // pauses are quiet.
                let searched = self.frame_db.len().min(longest / FRAME_SAMPLES);
                let mut loud = 0;
                let resumes = (cut..searched).find(|&frame| {
                    loud = if self.frame_db[frame] >= quiet_below_db {
                        loud + 1
                    } else {
                        0
                    };
                    loud == MIN_PAUSE_FRAMES
                })? + 1
                    - MIN_PAUSE_FRAMES;
                let end = (resumes * FRAME_SAMPLES + LOOKAHEAD_SAMPLES).min(longest);
                let window = if end <= total {
                    start..end
                } else if finished {
                    start..total
                } else {
                    return None;
                };
                Some(Segment {
                    // The recording's own end is no cut mid-speech.
                    trailing_silence: window.end == end,
                    ..Segment::whole(window)
                })
            })
            .collect()
    }
}

/// Picks a cut in the policy's pause search (the last [`PAUSE_SEARCH_SAMPLES`],
/// at most half the span) of the span starting at
/// frame `start`: the middle of the longest pause (the later one on a tie), or
/// the quietest 50 ms when there is no pause. Also returns the level below
/// which a frame of the span counts as quiet.
fn choose_cut(frame_db: &[f32], start: usize, policy: &SegmentPolicy) -> (usize, f32) {
    let hi = start + policy.keep_max_samples / FRAME_SAMPLES;
    let lo = hi - policy.pause_search_samples() / FRAME_SAMPLES;
    let threshold = percentile(&frame_db[start..hi], 0.9) - QUIET_BELOW_LOUD_DB;
    let search = &frame_db[lo..hi];
    let (mut best, mut best_len, mut run) = (None, 0, 0);
    for (index, db) in search.iter().enumerate() {
        run = if *db < threshold { run + 1 } else { 0 };
        if run >= MIN_PAUSE_FRAMES && run >= best_len {
            best_len = run;
            best = Some(index - run / 2);
        }
    }
    let offset = best.unwrap_or_else(|| {
        (0..search.len())
            .min_by(|a, b| {
                let mean = |i: usize| {
                    let window = &search[i.saturating_sub(2)..(i + 3).min(search.len())];
                    window.iter().sum::<f32>() / window.len() as f32
                };
                mean(*a).total_cmp(&mean(*b))
            })
            .unwrap_or(search.len() / 2)
    });
    (lo + offset, threshold)
}

fn percentile(values: &[f32], fraction: f32) -> f32 {
    let mut sorted = values.to_vec();
    sorted.sort_by(f32::total_cmp);
    let position = fraction * (sorted.len() - 1) as f32;
    let below = position.floor() as usize;
    let above = position.ceil() as usize;
    sorted[below] + (sorted[above] - sorted[below]) * (position - below as f32)
}

/// Splits a recording into segments in one go.
#[cfg(test)]
pub(crate) fn segment(samples: &[f32]) -> Vec<Segment> {
    segment_with(samples, SegmentPolicy::PARAKEET)
}

#[cfg(test)]
pub(crate) fn segment_with(samples: &[f32], policy: SegmentPolicy) -> Vec<Segment> {
    let mut segmenter = Segmenter::new(policy);
    segmenter.push(samples);
    segmenter.segments(samples.len(), true)
}

/// Words of a decoded window that start inside `keep`. Tokens are SentencePiece
/// pieces as decoders print them: a leading space starts a word, other pieces
/// continue it. Returns the kept token indices.
pub(crate) fn kept_token_indices(
    tokens: &[impl AsRef<str>],
    starts: &[f32],
    keep: KeepSpan,
) -> Vec<usize> {
    let mut kept = Vec::new();
    let mut keeping = false;
    for (index, token) in tokens.iter().enumerate() {
        if index == 0 || token.as_ref().starts_with(' ') {
            keeping = starts
                .get(index)
                .is_some_and(|start| keep.contains(f64::from(*start)));
        }
        if keeping {
            kept.push(index);
        }
    }
    kept
}

/// Text decoded from one segment, plus the first word heard in its right
/// context (past `keep.end`) when the model timed its words.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct DecodedSegment {
    pub(crate) text: String,
    pub(crate) next_word: Option<String>,
    /// Sample offsets in this window for lining up Draw marks.
    pub(crate) word_starts: Vec<usize>,
}

impl DecodedSegment {
    pub(crate) fn plain(text: String) -> Self {
        Self {
            text,
            next_word: None,
            word_starts: Vec::new(),
        }
    }
}

/// Decoded segment text (windows and lookaheads) shared between dictation and
/// the release path.
/// Holding `decoding` across a decode lets the release path wait for a segment
/// already in flight instead of decoding it twice. `plan` is the dictation's
/// speech model and server, so a switch mid-dictation never mixes windowing
/// or sends one server's model to another.
pub(crate) struct SegmentCache {
    plan: super::Plan,
    texts: Mutex<HashMap<SegmentKey, DecodedSegment>>,
    decoding: Mutex<()>,
}

impl SegmentCache {
    pub(crate) fn new(plan: super::Plan) -> Self {
        Self {
            plan,
            texts: Mutex::default(),
            decoding: Mutex::default(),
        }
    }

    pub(crate) fn plan(&self) -> &super::Plan {
        &self.plan
    }

    pub(crate) fn model(&self) -> &super::SpeechModel {
        &self.plan.model
    }

    pub(crate) fn get_or_decode(
        &self,
        segment: &Segment,
        is_cancelled: &impl Fn() -> bool,
        decode: impl FnOnce() -> anyhow::Result<DecodedSegment>,
    ) -> anyhow::Result<DecodedSegment> {
        // A cancelled dictation must not wait out another call's native decode.
        let _decoding = super::cancellation::lock(&self.decoding, is_cancelled)?;
        if let Some(decoded) = self.cached(segment) {
            return Ok(decoded);
        }
        let decoded = decode()?;
        self.texts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(segment.key(), decoded.clone());
        Ok(decoded)
    }

    pub(crate) fn cached(&self, segment: &Segment) -> Option<DecodedSegment> {
        self.texts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&segment.key())
            .cloned()
    }

    /// The text of an in-progress recording's finished windows decoded so far,
    /// in order, and the sample where the audio they cover ends. Stops at the
    /// first window still to decode, passing over one `may_hold_speech` rules
    /// out, which adds no text.
    pub(crate) fn decoded_prefix(
        &self,
        segmenter: &Segmenter,
        heard: usize,
        may_hold_speech: impl Fn(&Range<usize>) -> bool,
    ) -> (String, usize) {
        let mut texts = Vec::new();
        let mut end = 0;
        for segment in segmenter.segments(heard, false) {
            match self.cached(&segment) {
                Some(decoded) => texts.push(decoded.text),
                None if !may_hold_speech(segment.kept_samples()) => {}
                None => break,
            }
            end = segment.kept_samples().end;
        }
        texts.retain(|text| !text.is_empty());
        (texts.join(" "), end)
    }

    /// Finished windows and lookaheads are only added, never replaced.
    pub(crate) fn decoded_window_count(&self) -> usize {
        self.texts.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// How the transcript of an in-progress recording will start: its
    /// finished windows decoded so far, joined as the release path joins
    /// them. It stops at the first window still to decode, or whose
    /// lookahead is still to decode where the model's policy has them,
    /// since that lookahead changes the window's punctuation. Only the
    /// words at its end can still change, where the next window joins it.
    pub(crate) fn settled_text(
        &self,
        segmenter: &Segmenter,
        heard: usize,
        may_hold_speech: impl Fn(&Range<usize>) -> bool,
    ) -> String {
        let policy = self.model().segment_policy();
        let mut lookaheads = segmenter.lookaheads(heard, false).into_iter();
        let mut spans = Vec::new();
        for segment in segmenter.segments(heard, false) {
            let lookahead = lookaheads.next().flatten();
            let decoded = match self.cached(&segment) {
                Some(decoded) => decoded,
                // The release path skips it too, without a lookahead.
                None if policy.skip_silent_windows && !may_hold_speech(segment.kept_samples()) => {
                    spans.push((DecodedSegment::default(), None));
                    continue;
                }
                None => break,
            };
            let lookahead = if policy.lookahead {
                match lookahead.and_then(|lookahead| self.cached(&lookahead)) {
                    Some(lookahead) => Some(lookahead.text),
                    None => break,
                }
            } else {
                None
            };
            spans.push((decoded, lookahead));
        }
        if policy.context && !policy.lookahead {
            let spans: Vec<_> = spans
                .into_iter()
                .map(|(decoded, _)| seams::TimedSpan {
                    text: decoded.text,
                    next_word: decoded.next_word,
                })
                .collect();
            seams::join_timed(&spans)
        } else {
            let spans: Vec<_> = spans
                .into_iter()
                .map(|(decoded, lookahead)| seams::Span {
                    text: decoded.text,
                    lookahead,
                })
                .collect();
            seams::join(&spans)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SECOND: usize = SAMPLES_PER_SECOND;

    /// Speech-like tone with a silent gap at each of `pauses` (seconds).
    fn speech_with_pauses(seconds: usize, pauses: &[f64]) -> Vec<f32> {
        (0..seconds * SECOND)
            .map(|i| {
                let t = i as f64 / SECOND as f64;
                if pauses.iter().any(|p| (t - p).abs() < 0.15) {
                    0.0
                } else {
                    (t * 220.0 * std::f64::consts::TAU).sin() as f32 * 0.3
                }
            })
            .collect()
    }

    #[test]
    fn short_recordings_decode_whole() {
        let audio = speech_with_pauses(30, &[8.0, 16.0]);
        assert_eq!(segment(&audio), vec![Segment::whole(0..audio.len())]);
        assert!(lookahead_segmenter(&audio)
            .lookaheads(audio.len(), true)
            .is_empty());
    }

    const LOOKAHEAD: SegmentPolicy = SegmentPolicy {
        lookahead: true,
        ..SegmentPolicy::pause_cut(10, 30)
    };

    fn lookahead_segmenter(audio: &[f32]) -> Segmenter {
        let mut segmenter = Segmenter::new(LOOKAHEAD);
        segmenter.push(audio);
        segmenter
    }

    #[test]
    fn lookaheads_run_from_the_span_start_past_where_speech_resumes() {
        // Pauses of 0.3 s around 8.0, 16.0, 24.0 and 32.0 s.
        let audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        let segmenter = lookahead_segmenter(&audio);
        let spans = segmenter.segments(audio.len(), true);
        let lookaheads = segmenter.lookaheads(audio.len(), true);
        assert_eq!(lookaheads.len(), spans.len() - 1);
        for (span, lookahead) in spans.iter().zip(&lookaheads) {
            let lookahead = lookahead.as_ref().expect("speech follows every cut");
            assert_eq!(lookahead.window.start, span.window.start);
            // Speech resumes 0.15 s after the pause's middle.
            let resumes = span.window.end + SECOND * 15 / 100;
            let end = lookahead.window.end;
            assert!(
                end.abs_diff(resumes + LOOKAHEAD_SAMPLES) <= 2 * FRAME_SAMPLES,
                "{end}"
            );
            assert!(lookahead.window.len() <= LOOKAHEAD_WINDOW_MAX_SAMPLES);
            assert!(lookahead.trailing_silence);
            assert_eq!(
                lookahead.audio(&audio).len(),
                lookahead.window.len() + TRAILING_SILENCE_SAMPLES
            );
            assert!(lookahead.audio(&audio).len() <= SINGLE_PASS_SAMPLES);
        }
    }

    #[test]
    fn lookaheads_made_while_recording_match_the_final_ones() {
        let audio = speech_with_pauses(60, &[5.0, 8.0, 16.0, 24.5, 31.0, 40.0, 47.0, 55.0]);
        let finished = lookahead_segmenter(&audio).lookaheads(audio.len(), true);
        let mut live = Segmenter::new(LOOKAHEAD);
        let mut heard = 0;
        for chunk in audio.chunks(SECOND / 3) {
            live.push(chunk);
            heard += chunk.len();
            for (index, lookahead) in live.lookaheads(heard, false).into_iter().enumerate() {
                if let Some(lookahead) = lookahead {
                    assert!(lookahead.window.end <= heard);
                    assert_eq!(Some(&lookahead), finished[index].as_ref());
                }
            }
        }
        // Every one whose audio was all recorded is ready by the end.
        assert_eq!(live.lookaheads(audio.len(), false), finished);
    }

    #[test]
    fn a_lookahead_the_recording_ends_in_runs_to_its_end() {
        // The last cut is near 32 s; the recording stops 2.5 s after it.
        let mut audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        audio.truncate(SECOND * 345 / 10);
        let segmenter = lookahead_segmenter(&audio);
        assert_eq!(segmenter.lookaheads(audio.len(), false).last(), Some(&None));
        let finished = segmenter.lookaheads(audio.len(), true);
        let last = finished.last().unwrap().as_ref().unwrap();
        assert_eq!(last.window.end, audio.len());
        assert!(!last.trailing_silence);
    }

    #[test]
    fn silence_after_a_cut_has_no_lookahead() {
        let mut audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        audio[SECOND * 32..].fill(0.0);
        let lookaheads = lookahead_segmenter(&audio).lookaheads(audio.len(), true);
        assert_eq!(lookaheads.last(), Some(&None));
        assert!(lookaheads[0].is_some());
    }

    #[test]
    fn long_recordings_cut_in_pauses_and_cover_every_sample_once() {
        let audio = speech_with_pauses(40, &[7.0, 13.5, 21.0, 29.0, 36.0]);
        let segments = segment(&audio);
        let starts: Vec<usize> = segments.iter().map(|s| s.keep_samples.start).collect();
        // Each cut lands inside a pause.
        for start in &starts[1..] {
            let t = *start as f64 / SECOND as f64;
            assert!(
                [7.0, 13.5, 21.0, 29.0, 36.0]
                    .iter()
                    .any(|p| (t - p).abs() < 0.15),
                "cut at {t}"
            );
        }
        for pair in segments.windows(2) {
            assert_eq!(pair[0].keep_samples.end, pair[1].keep_samples.start);
        }
        for s in &segments {
            assert!(s.window.len() <= SINGLE_PASS_SAMPLES);
            assert!(s.keep_samples.start - s.window.start <= LEFT_CONTEXT_SAMPLES);
        }
        assert_eq!(segments.last().unwrap().keep.unwrap().end, None);
    }

    #[test]
    fn cuts_made_while_recording_match_the_final_ones() {
        let audio = speech_with_pauses(60, &[5.0, 8.0, 16.0, 24.5, 31.0, 40.0, 47.0, 55.0]);
        let mut live = Segmenter::default();
        let mut decoded_live = Vec::new();
        for chunk in audio.chunks(SECOND / 3) {
            live.push(chunk);
            let heard = live.frame_db.len() * FRAME_SAMPLES + live.pending.len();
            for segment in live.segments(heard, false) {
                if !decoded_live.contains(&segment) {
                    decoded_live.push(segment);
                }
            }
        }
        let finished = segment(&audio);
        assert!(decoded_live.len() >= finished.len() - 2);
        for segment in &decoded_live {
            assert!(finished.contains(segment), "{segment:?} was not final");
        }
    }

    #[test]
    fn continuous_speech_still_cuts_within_the_limit() {
        let audio = speech_with_pauses(40, &[]);
        for s in segment(&audio) {
            assert!(s.keep_samples.end.min(audio.len()) - s.keep_samples.start <= KEEP_MAX_SAMPLES);
        }
    }

    #[test]
    fn pause_cut_spans_carry_no_context_and_cover_the_recording() {
        let audio = speech_with_pauses(20, &[4.5, 9.0, 14.0]);
        let segments = segment_with(&audio, SegmentPolicy::pause_cut(6, 0));
        assert!(segments.len() >= 3);
        assert!(segments
            .iter()
            .all(|s| s.keep.is_none() && s.window == s.keep_samples));
        assert_eq!(segments[0].window.start, 0);
        assert_eq!(segments.last().unwrap().window.end, audio.len());
        for pair in segments.windows(2) {
            assert_eq!(pair[0].window.end, pair[1].window.start);
        }
    }

    #[test]
    fn keeps_whole_words_that_start_inside_the_span() {
        let tokens = [" Be", "h", "old", " it", ",", " H", "es", "ter", " was"];
        let starts = [0.9, 0.9, 1.0, 1.2, 1.4, 3.0, 3.1, 3.2, 3.6];
        let keep = KeepSpan {
            start: 1.1,
            end: Some(3.5),
        };
        assert_eq!(
            kept_token_indices(&tokens, &starts, keep),
            vec![3, 4, 5, 6, 7]
        );
        let rest = KeepSpan {
            start: 3.0,
            end: None,
        };
        assert_eq!(kept_token_indices(&tokens, &starts, rest), vec![5, 6, 7, 8]);
    }

    #[test]
    fn windows_after_the_start_fade_in() {
        let audio = vec![1.0; 40 * SECOND];
        let segments = segment(&audio);
        let second = segments[1].audio(&audio);
        assert_eq!(second[0], 0.0);
        assert!(second[FADE_IN_SAMPLES] == 1.0);
        assert_eq!(segments[0].audio(&audio)[0], 1.0);
    }

    #[test]
    fn cache_decodes_each_segment_once() {
        let cache = SegmentCache::new(Default::default());
        let audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        let segment = segment(&audio).remove(0);
        let mut calls = 0;
        for _ in 0..2 {
            let decoded = cache
                .get_or_decode(&segment, &|| false, || {
                    calls += 1;
                    Ok(DecodedSegment::plain("words".into()))
                })
                .unwrap();
            assert_eq!(decoded.text, "words");
        }
        assert_eq!(calls, 1);
    }

    #[test]
    fn decoded_prefix_stops_at_the_first_window_left_to_decode() {
        let audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        let mut segmenter = Segmenter::new(SegmentPolicy::pause_cut(10, 12));
        segmenter.push(&audio);
        let segments = segmenter.segments(audio.len(), false);
        assert!(segments.len() >= 3);
        let cache = SegmentCache::new(Default::default());
        for (segment, text) in segments.iter().zip(["one", ""]) {
            cache
                .get_or_decode(segment, &|| false, || {
                    Ok(DecodedSegment::plain(text.into()))
                })
                .unwrap();
        }
        let after_two = segments[1].kept_samples().end;
        assert_eq!(
            cache.decoded_prefix(&segmenter, audio.len(), |_| true),
            ("one".to_string(), after_two)
        );
        // Undecoded windows without speech add nothing and are passed over.
        let (text, end) =
            cache.decoded_prefix(&segmenter, audio.len(), |range| range.start < after_two);
        assert_eq!(text, "one");
        assert_eq!(end, segments.last().unwrap().kept_samples().end);
    }

    #[test]
    fn settled_cohere_words_keep_timed_casing_and_stop_at_a_gap() {
        let cache = SegmentCache::new(Default::default());
        let audio = speech_with_pauses(40, &[8.0, 16.0, 24.0, 32.0]);
        let mut segmenter = Segmenter::new(cache.model().segment_policy());
        segmenter.push(&audio);
        let segments = segmenter.segments(audio.len(), false);
        let decode = |index: usize, text: &str, next_word: Option<&str>| {
            cache
                .get_or_decode(&segments[index], &|| false, || {
                    Ok(DecodedSegment {
                        next_word: next_word.map(str::to_owned),
                        ..DecodedSegment::plain(text.to_owned())
                    })
                })
                .unwrap();
        };
        decode(0, "Please send", Some("the"));
        decode(2, "Thanks.", None);
        assert_eq!(cache.decoded_window_count(), 2);
        let settled = || cache.settled_text(&segmenter, audio.len(), |_| true);
        assert_eq!(settled(), "Please send");
        decode(1, "The invoice.", None);
        assert_eq!(settled(), "Please send the invoice. Thanks.");
    }

    #[test]
    fn settled_text_is_joined_as_at_release_up_to_a_missing_lookahead() {
        use super::super::{DictationLanguage, Plan, SpeechFamily, SpeechModel};
        let model = SpeechModel::new(
            "fluid_speech_mini",
            SpeechFamily::Parakeet,
            &[DictationLanguage::En],
        );
        let cache = SegmentCache::new(Plan {
            model: model.clone(),
            server: Default::default(),
            languages: Vec::new(),
        });
        let audio = speech_with_pauses(50, &[8.0, 16.0, 24.0, 32.0, 40.0]);
        let mut segmenter = Segmenter::new(model.segment_policy());
        segmenter.push(&audio);
        let segments = segmenter.segments(audio.len(), false);
        let lookaheads = segmenter.lookaheads(audio.len(), false);
        assert!(segments.len() >= 3);
        let decode = |segment: &Segment, text: &str| {
            cache
                .get_or_decode(segment, &|| false, || {
                    Ok(DecodedSegment::plain(text.into()))
                })
                .unwrap();
        };
        // Each window ends in a full stop, which its lookahead takes away.
        let windows = ["We met today.", "And talked about.", "The budget."];
        for (segment, text) in segments.iter().zip(windows) {
            decode(segment, text);
        }
        let settled = || cache.settled_text(&segmenter, audio.len(), |_| true);
        // Without its lookahead, the first window's punctuation may change.
        assert_eq!(settled(), "");
        let heard = ["We met today and talked", "And talked about the budget"];
        for (lookahead, text) in lookaheads.iter().zip(heard) {
            decode(lookahead.as_ref().unwrap(), text);
        }
        let expected = seams::join(&[
            seams::Span {
                text: windows[0].into(),
                lookahead: Some(heard[0].into()),
            },
            seams::Span {
                text: windows[1].into(),
                lookahead: Some(heard[1].into()),
            },
        ]);
        assert!(
            expected.starts_with("We met today and talked"),
            "{expected}"
        );
        assert_eq!(settled(), expected);
    }
}
