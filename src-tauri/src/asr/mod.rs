//! Speech recognition as the app sees it. ServeMate runs the models;
//! everything TalkMate knows about turning a recording into text is here:
//! how a recording is cut into windows, which words of a window are kept,
//! Personal Vocabulary, the user's languages, and what a one-word recording
//! is decoded after.

use std::sync::Arc;

use anyhow::Result;

use talkmate_core::recognition::RecognitionTerm;
use talkmate_core::seams;

mod audio_llm;
pub(crate) mod cancellation;
mod recent_speech;
mod segments;
mod short_audio;

use segments::{DecodedSegment, KeepSpan, Segment, SegmentPolicy};
pub(crate) use segments::{SegmentCache, Segmenter};
pub(crate) use short_audio::NoSpeech;
use short_audio::{transcribe_with_lead_in_retry, transcribe_with_silence_retry};

use crate::audio_toolkit::audio::{speech_level, SpeechRanges};
use crate::audio_toolkit::constants::ASR_SAMPLE_RATE;
use crate::talkmate_server::{Planned, ServerLink, SpeechOptions};

/// How TalkMate dictates with a speech model. ServeMate's catalogue names
/// each model's family, so a newer catalogue can bring new models of the
/// families this app knows; a model of another family is not used.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SpeechFamily {
    /// Parakeet TDT, such as the Fluid Speech fine-tunes: it times its tokens,
    /// so a window keeps only its own words.
    Parakeet,
    /// Audio LLMs, such as Qwen3-ASR and Rumble 2 Flash: they take the user's
    /// language and Personal Vocabulary, and time nothing.
    AudioLlm,
    /// A validated import with no family-specific timing or vocabulary requirements.
    Imported,
    /// Cohere Transcribe 2 and its Nano: an encoder-decoder that takes the
    /// user's language and produces 10 ms word timestamps. Only models
    /// with a trained context decoder also take spelling hints.
    /// Short recordings (up to 13 s) decode whole without timestamps; longer
    /// recordings decode 10 s pause-cut spans with left/right context while
    /// speaking, and skip silent windows (given only silence, it can make
    /// words up).
    Cohere { vocabulary: bool },
}

impl SpeechFamily {
    /// The family the catalogue names `name`; `None` for one this app does not
    /// know.
    pub fn named(name: &str, vocabulary: bool) -> Option<Self> {
        match name {
            "parakeet" => Some(Self::Parakeet),
            "qwen3_asr" => Some(Self::AudioLlm),
            "cohere_v2" => Some(Self::Cohere { vocabulary }),
            _ => None,
        }
    }
}

/// A speech model to dictate with, as ServeMate's catalogue describes it:
/// its id on the server, its family, and the languages it transcribes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpeechModel {
    id: Arc<str>,
    family: SpeechFamily,
    languages: Arc<[DictationLanguage]>,
}

impl Default for SpeechModel {
    /// Cohere Transcribe 2 Nano, TalkMate's default, until the server names
    /// its choice.
    fn default() -> Self {
        use DictationLanguage::*;
        Self::new(
            "cohere_transcribe_2_nano",
            SpeechFamily::Cohere { vocabulary: false },
            &[En, Fr, De, It, Es, Pt, El, Nl, Pl, Zh, Ja, Ko, Vi, Ar],
        )
    }
}

/// A language the user dictates in, by BCP-47 code: every language some
/// speech model transcribes (see [`SpeechModel::languages`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize, specta::Type)]
#[serde(rename_all = "lowercase")]
pub enum DictationLanguage {
    En,
    Zh,
    Yue,
    Ar,
    De,
    Fr,
    Es,
    Pt,
    Id,
    It,
    Ko,
    Ru,
    Th,
    Vi,
    Ja,
    Tr,
    Hi,
    Ms,
    Nl,
    Sv,
    Da,
    Fi,
    Pl,
    Cs,
    Fil,
    Fa,
    El,
    Ro,
    Hu,
    Mk,
    Bg,
    Hr,
    Et,
    Lv,
    Lt,
    Mt,
    Sk,
    Sl,
    Uk,
}

impl DictationLanguage {
    /// Every language TalkMate can dictate in.
    pub fn all() -> impl Iterator<Item = Self> {
        use DictationLanguage::*;
        [
            En, Zh, Yue, Ar, De, Fr, Es, Pt, Id, It, Ko, Ru, Th, Vi, Ja, Tr, Hi, Ms, Nl, Sv, Da,
            Fi, Pl, Cs, Fil, Fa, El, Ro, Hu, Mk, Bg, Hr, Et, Lv, Lt, Mt, Sk, Sl, Uk,
        ]
        .into_iter()
    }

    /// The language of ISO code `code`; `None` for one TalkMate does not know.
    pub fn from_code(code: &str) -> Option<Self> {
        serde_json::from_value(code.into()).ok()
    }

    pub fn code(self) -> &'static str {
        match self {
            Self::En => "en",
            Self::Zh => "zh",
            Self::Yue => "yue",
            Self::Ar => "ar",
            Self::De => "de",
            Self::Fr => "fr",
            Self::Es => "es",
            Self::Pt => "pt",
            Self::Id => "id",
            Self::It => "it",
            Self::Ko => "ko",
            Self::Ru => "ru",
            Self::Th => "th",
            Self::Vi => "vi",
            Self::Ja => "ja",
            Self::Tr => "tr",
            Self::Hi => "hi",
            Self::Ms => "ms",
            Self::Nl => "nl",
            Self::Sv => "sv",
            Self::Da => "da",
            Self::Fi => "fi",
            Self::Pl => "pl",
            Self::Cs => "cs",
            Self::Fil => "fil",
            Self::Fa => "fa",
            Self::El => "el",
            Self::Ro => "ro",
            Self::Hu => "hu",
            Self::Mk => "mk",
            Self::Bg => "bg",
            Self::Hr => "hr",
            Self::Et => "et",
            Self::Lv => "lv",
            Self::Lt => "lt",
            Self::Mt => "mt",
            Self::Sk => "sk",
            Self::Sl => "sl",
            Self::Uk => "uk",
        }
    }
}

/// The codes of `languages` that `model` knows: a language picked for another
/// model would mistranscribe if forced. With none left, the model detects
/// the language; with one, it is forced, as the picker shows.
fn known_codes(model: &SpeechModel, languages: &[DictationLanguage]) -> Vec<&'static str> {
    languages
        .iter()
        .filter(|language| model.languages().contains(language))
        .map(|language| language.code())
        .collect()
}

impl SpeechModel {
    pub fn new(id: &str, family: SpeechFamily, languages: &[DictationLanguage]) -> Self {
        Self {
            id: id.into(),
            family,
            languages: languages.into(),
        }
    }

    /// The model's name on a ServeMate.
    pub fn id(&self) -> &str {
        &self.id
    }

    /// The languages the model transcribes, as its catalogue entry lists them.
    pub fn languages(&self) -> &[DictationLanguage] {
        &self.languages
    }

    /// How recordings are windowed. Parakeet and Cohere time their outputs
    /// (tokens / 10 ms words); audio LLMs time nothing and decode spans on
    /// their own with lookaheads.
    fn segment_policy(&self) -> SegmentPolicy {
        match self.family {
            SpeechFamily::Parakeet => FLUID_SPEECH_SEGMENT_POLICY,
            SpeechFamily::AudioLlm | SpeechFamily::Imported => AUDIO_LLM_SEGMENT_POLICY,
            SpeechFamily::Cohere { .. } => COHERE_SEGMENT_POLICY,
        }
    }

    /// Parakeet returns token timings, so a window can keep only its own
    /// words and a one-word recording can be decoded after recent speech.
    fn is_parakeet(&self) -> bool {
        self.family == SpeechFamily::Parakeet
    }

    /// Cohere returns 10 ms CTC+boundary-head word timings when requested,
    /// letting long recordings overlap windows with left/right context in one
    /// pass per span (no lookahead re-decode).
    fn has_word_times(&self) -> bool {
        matches!(self.family, SpeechFamily::Cohere { .. })
    }

    /// Cohere's English hints supplement the spelling pass. Saved terms
    /// already precede screen terms. Keep shortcut triggers out of the prompt.
    fn prompt_terms(&self, languages: &[&str], vocabulary: &[RecognitionTerm]) -> Vec<String> {
        match self.family {
            SpeechFamily::AudioLlm => vocabulary.iter().map(|term| term.text.clone()).collect(),
            SpeechFamily::Cohere { vocabulary: true } if languages == ["en"] => vocabulary
                .iter()
                .filter(|term| {
                    !term.shortcut
                        && term.text.len() <= 256
                        && !term.text.trim().is_empty()
                        && !term.text.contains(['\0', ';', '\n', '\r'])
                        && !term.text.contains("<|")
                })
                .take(50)
                .map(|term| term.text.clone())
                .collect(),
            _ => Vec::new(),
        }
    }

    /// Whether a one-word recording is decoded after the user's recent speech
    /// (see [`recent_speech`]): Parakeet's word timings let the recording keep
    /// only its own words.
    fn hears_recent_speech(&self) -> bool {
        self.is_parakeet()
    }

    /// Whether the live transcript waits for a pause before decoding the words
    /// since the last finished window. Qwen3-ASR takes about a second per
    /// window, too slow to redo on every update; Rumble was measured the same
    /// way. Cohere's decoder writes a token at a time, as theirs does.
    pub(crate) fn transcribes_live_at_pauses(&self) -> bool {
        !self.is_parakeet()
    }
}

/// An audio LLM's release latency grows with the audio left to decode, so
/// dictations are cut at pauses and finished spans decoded while recording.
/// Measured with Qwen3-ASR: same WER as whole decoding, half the p90 latency.
/// Given only silence, Qwen3-ASR recited its vocabulary or made text up in 53
/// of 70 silent windows of real dictations, so those windows are skipped.
/// Spans decoded on their own end in a full stop wherever they are cut, so
/// each is also decoded with the speech after it, for its punctuation and
/// casing (see [`seams`]). Replaying 94 real dictations of 12 to 80 s on a
/// GPU, against the same recordings decoded whole: full stops the whole
/// decode does not have fell from 160 to 36, with every word unchanged and
/// text 4 ms later after release (150 ms).
const AUDIO_LLM_SEGMENT_POLICY: SegmentPolicy = SegmentPolicy {
    skip_silent_windows: true,
    lookahead: true,
    ..SegmentPolicy::pause_cut(10, 12)
};

/// Recordings up to 13 s decode whole in a single pass without timestamps
/// (`TimestampKind::None`), keeping short dictations fast with zero background
/// work. Past 13 s, pause-cut 10 s spans decode in the background with 3.0 s
/// left and 2.9 s right context (`10 + 2.9 <= 13`, so the first span is ready
/// the moment 13 s is crossed) using Cohere's native 10 ms word timestamps.
/// Each span decodes once (no lookahead double-decode) and aligns the next
/// span's opening casing from its right context (`seams::join_timed`).
///
/// Measured on 35 Earnings-22 clips (3,246 words, RTX 5070 Vulkan):
/// - 18–35 s: Nano 7.66% WER vs 8.05% single-pass whole, release median 77 ms
///   vs 177 ms (2.3x faster, 0 casing glitches at cuts).
/// - 35–64 s: Nano 11.60% WER vs 12.68% untimed pause-cut + lookahead, with
///   30% less background GPU work and 44% fewer server calls.
const COHERE_SEGMENT_POLICY: SegmentPolicy = SegmentPolicy {
    whole_recording_samples: ASR_SAMPLE_RATE as usize * 13,
    keep_max_samples: ASR_SAMPLE_RATE as usize * 10,
    context: true,
    skip_silent_windows: true,
    lookahead: false,
};

/// Fluid Speech Mini, trained to ignore background voices, sometimes drops
/// most of a window that starts mid-sentence. Windows that start at pauses
/// fixed it: 3.3% vs 8.5% WER on 5-minute LibriSpeech chapters. Pro, its
/// sibling, was measured with the same windows. Each span is also decoded
/// with the speech after it, as an audio LLM's spans are.
const FLUID_SPEECH_SEGMENT_POLICY: SegmentPolicy = SegmentPolicy {
    lookahead: true,
    ..SegmentPolicy::pause_cut(10, 30)
};

/// How long the graphics card that runs speech is left alone while the user
/// speaks, before it is asked to stay warm again (see [`TalkMateAsr::wake`]).
#[cfg(not(target_os = "macos"))]
const KEEP_WARM_INTERVAL: std::time::Duration = std::time::Duration::from_millis(250);

/// Turns recordings into text with the speech model ServeMate has in
/// use. Orchestration passes the same immutable vocabulary on every platform.
pub struct TalkMateAsr {
    /// Runs the models.
    server: Arc<ServerLink>,
    /// The user's latest speech, decoded before a one-word recording.
    recent_speech: std::sync::Mutex<recent_speech::RecentSpeech>,
}

/// What one dictation is recognized with: the speech model, the server it
/// was chosen on, and the languages the user dictates in there. All are
/// fixed at the dictation's start; how the recording is cut into windows
/// follows the model.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Plan {
    pub(crate) model: SpeechModel,
    pub(crate) server: Planned,
    /// Empty means any. Only the audio LLMs use them, each the ones it knows
    /// (see [`known_codes`]).
    pub(crate) languages: Vec<DictationLanguage>,
}

impl TalkMateAsr {
    pub fn new(server: Arc<ServerLink>) -> Self {
        Self {
            server,
            recent_speech: std::sync::Mutex::default(),
        }
    }

    /// The model new dictations use: the server's choice. A dictation keeps
    /// the model it started with.
    pub fn speech_model(&self) -> SpeechModel {
        self.server.selection().speech_model
    }

    /// The plan a dictation started now keeps: the server in use, and the
    /// model and languages chosen there.
    pub(crate) fn plan(&self) -> Plan {
        loop {
            let server = self.server.plan();
            let selection = self.server.selection();
            // The choice is read from the server in use; read again if that
            // changed meanwhile, so the two always belong together.
            if self.server.plan() == server {
                return Plan {
                    model: selection.speech_model,
                    server,
                    languages: selection.languages,
                };
            }
        }
    }

    /// A fresh segmenter for `model`'s windowing.
    pub(crate) fn segmenter(&self, model: &SpeechModel) -> Segmenter {
        Segmenter::new(model.segment_policy())
    }

    /// Keeps the speech model quick to answer while the user is still
    /// speaking: once on macOS, and until `speaking` returns false on Windows
    /// and Linux. On macOS the first decode after an idle stretch takes
    /// hundreds of milliseconds longer, so the server decodes a second of
    /// silence at recording start. On Windows and Linux a graphics card
    /// slows down again within seconds, so the server is asked a few times a
    /// second; it does nothing for a model that runs on the processor.
    pub fn wake(&self, speaking: impl Fn() -> bool) {
        let model = self.speech_model();
        #[cfg(target_os = "macos")]
        {
            let _ = speaking;
            self.server.keep_speech_warm(&model);
        }
        #[cfg(not(target_os = "macos"))]
        loop {
            std::thread::sleep(KEEP_WARM_INTERVAL);
            if !speaking() {
                return;
            }
            self.server.keep_speech_warm(&model);
        }
    }

    /// A recording outside a live dictation (a history retry): it is neither
    /// decoded after the user's recent speech nor remembered as it. `left`
    /// is why the paired computer was left, when its API was to do it.
    pub(crate) fn transcribe_history(
        &self,
        samples: &[f32],
        vocabulary: &[RecognitionTerm],
        mut word_starts: Option<&mut Vec<usize>>,
        left: Option<anyhow::Error>,
    ) -> Result<String> {
        let mut transcribe = |plan: Plan| {
            self.transcribe_recording(
                &plan,
                samples,
                &SpeechRanges::UNKNOWN,
                vocabulary,
                None,
                false,
                word_starts.as_deref_mut(),
                || false,
            )
        };
        if let Some(error) = left {
            return transcribe(self.own_plan(&error));
        }
        match transcribe(self.plan()) {
            Err(error) if crate::talkmate_server::left_paired(&error) => {
                transcribe(self.own_plan(&error))
            }
            result => result,
        }
    }

    /// The plan to redo a recording with after the paired computer was left
    /// during it (`error`): this computer's own server and model, even when
    /// the paired computer is back by now.
    pub(crate) fn own_plan(&self, error: &anyhow::Error) -> Plan {
        log::info!("Transcribing again with this computer's own models: {error:#}");
        let own = self.server.own_selection();
        Plan {
            model: own.speech_model,
            server: Planned::Own,
            languages: own.languages,
        }
    }

    /// Transcribes a dictation, one model window at a time (see
    /// [`segments`]), leaving out windows without `speech` when the model's
    /// policy skips them. `cache` holds windows already decoded while the
    /// recording was in progress, and fixes the plan to the one they used.
    /// On Mini and Pro a one-word dictation is decoded after the user's recent
    /// speech, and a dictation that produced words is remembered as it (see
    /// [`recent_speech`]).
    pub(crate) fn transcribe_with_cache(
        &self,
        samples: &[f32],
        speech: &SpeechRanges,
        vocabulary: &[RecognitionTerm],
        cache: Option<&SegmentCache>,
        mut word_starts: Option<&mut Vec<usize>>,
        is_cancelled: impl Fn() -> bool + Sync,
    ) -> Result<String> {
        let plan = cache.map_or_else(|| self.plan(), |cache| cache.plan().clone());
        let mut recent = plan.model.hears_recent_speech();
        let mut result = self.transcribe_recording(
            &plan,
            samples,
            speech,
            vocabulary,
            cache,
            recent,
            word_starts.as_deref_mut(),
            &is_cancelled,
        );
        // The paired computer was left during this dictation, or before its
        // first request: it is redone whole with this computer's own model
        // and its windows. What the paired computer decoded meanwhile is of
        // its model, and dropped.
        if let Err(error) = &result {
            if crate::talkmate_server::left_paired(error) {
                let plan = self.own_plan(error);
                recent = plan.model.hears_recent_speech();
                result = self.transcribe_recording(
                    &plan,
                    samples,
                    speech,
                    vocabulary,
                    None,
                    recent,
                    word_starts,
                    &is_cancelled,
                );
            }
        }
        if recent && result.as_ref().is_ok_and(|text| !text.is_empty()) {
            self.remember_speech(samples);
        }
        result
    }

    /// `recent` decodes a one-word recording after the user's recent speech.
    #[allow(clippy::too_many_arguments)]
    fn transcribe_recording(
        &self,
        plan: &Plan,
        samples: &[f32],
        speech: &SpeechRanges,
        vocabulary: &[RecognitionTerm],
        cache: Option<&SegmentCache>,
        recent: bool,
        mut word_starts: Option<&mut Vec<usize>>,
        is_cancelled: impl Fn() -> bool + Sync,
    ) -> Result<String> {
        if let Some(starts) = &mut word_starts {
            starts.clear();
        }
        let policy = plan.model.segment_policy();
        let mut segmenter = Segmenter::new(policy);
        segmenter.push(samples);
        let segments = segmenter.segments(samples.len(), true);
        if let [only] = segments.as_slice() {
            if only.keep.is_none() {
                if recent {
                    if let Some(text) = self.transcribe_after_recent_speech(
                        plan,
                        samples,
                        vocabulary,
                        &is_cancelled,
                    )? {
                        return Ok(text);
                    }
                }
                // Choose once, before adding silence. A padded short recording
                // must never qualify for a second, leading-silence retry.
                let short = samples.len() <= short_audio::SHORT_RECORDING_SAMPLES;
                return transcribe_with_silence_retry(samples, &is_cancelled, |audio| {
                    let decode = |audio: &[f32], keep: Option<KeepSpan>| {
                        // In Draw, ask Cohere for timings on the whole recording.
                        let keep = keep.or_else(|| {
                            (word_starts.is_some() && plan.model.has_word_times()).then_some(
                                KeepSpan {
                                    start: 0.,
                                    end: None,
                                },
                            )
                        });
                        self.transcribe_once(plan, audio, keep, vocabulary, &is_cancelled)
                    };
                    let decoded = if short {
                        decode(audio, None)
                    } else {
                        transcribe_with_lead_in_retry(audio, None, decode)
                    }?;
                    if let Some(starts) = &mut word_starts {
                        **starts = decoded.word_starts;
                    }
                    Ok(decoded.text)
                });
            }
        }
        let started = std::time::Instant::now();
        let mut lookaheads = segmenter.lookaheads(samples.len(), true).into_iter();
        let mut spans = Vec::with_capacity(segments.len());
        let mut decoded_now = 0;
        let mut silent = 0;
        for segment in &segments {
            cancellation::check(&is_cancelled)?;
            let lookahead = lookaheads.next().flatten();
            // As the live pass does (`LiveRecording::worth_decoding`): a
            // window is skipped only when it is quiet by both measures.
            let kept = segment.kept_samples();
            if policy.skip_silent_windows
                && !speech.overlaps(kept)
                && !samples.get(kept.clone()).is_some_and(speech_level)
            {
                silent += 1;
                spans.push((DecodedSegment::default(), None, None));
                continue;
            }
            let mut decode = |window: &Segment| {
                decoded_now += 1;
                self.transcribe_segment(
                    plan,
                    window,
                    window.audio(samples),
                    vocabulary,
                    &is_cancelled,
                )
            };
            let decoded = match cache {
                Some(cache) => cache.get_or_decode(segment, &is_cancelled, || decode(segment))?,
                None => decode(segment)?,
            };
            // A recording transcribed after it was made has no one waiting on
            // its last words, so its lookaheads are decoded here. They only
            // refine the text, so one that fails is left out.
            let lookahead_text = match (&lookahead, cache) {
                (Some(lookahead), None) => decode(lookahead)
                    .map(|decoded| decoded.text)
                    .inspect_err(|error| log::debug!("Lookahead left out: {error:#}"))
                    .ok(),
                _ => None,
            };
            if let Some(starts) = &mut word_starts {
                starts.extend(
                    decoded
                        .word_starts
                        .iter()
                        .map(|at| segment.window.start + at),
                );
            }
            spans.push((decoded, lookahead_text, lookahead));
        }
        let text = if policy.context && !policy.lookahead {
            let timed: Vec<seams::TimedSpan> = spans
                .into_iter()
                .map(|(decoded, _, _)| seams::TimedSpan {
                    text: decoded.text,
                    next_word: decoded.next_word,
                })
                .collect();
            log::info!(
                "Transcribed {} timed windows ({} after recording stopped, {} silent skipped) in {:?}",
                segments.len(),
                decoded_now,
                silent,
                started.elapsed()
            );
            seams::join_timed(&timed)
        } else {
            // A dictation uses the lookaheads decoded while it was recorded and
            // starts no other. They are read after the last window, which waited
            // for any decode still running when the recording stopped.
            let spans: Vec<seams::Span> = spans
                .into_iter()
                .map(|(decoded, lookahead_text, lookahead)| seams::Span {
                    text: decoded.text,
                    lookahead: lookahead_text
                        .or_else(|| cache?.cached(&lookahead?).map(|d| d.text)),
                })
                .collect();
            let with_lookahead = spans.iter().filter(|span| span.lookahead.is_some()).count();
            log::info!(
                "Transcribed {} windows ({} after recording stopped, {} silent skipped, {} with lookahead) in {:?}",
                segments.len(),
                decoded_now,
                silent,
                with_lookahead,
                started.elapsed()
            );
            seams::join(&spans)
        };
        if text.is_empty() {
            Err(NoSpeech.into())
        } else {
            Ok(text)
        }
    }

    /// A short recording decoded after the user's recent speech, keeping only
    /// its own words. `None` when there is no recent speech or no word came
    /// out of it, so the recording is decoded alone as before.
    fn transcribe_after_recent_speech(
        &self,
        plan: &Plan,
        samples: &[f32],
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
    ) -> Result<Option<String>> {
        if samples.len() > short_audio::SHORT_RECORDING_SAMPLES {
            return Ok(None);
        }
        let Some(lead_in) = self
            .recent_speech
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .lead_in()
        else {
            return Ok(None);
        };
        let keep = KeepSpan {
            start: lead_in.keep_from,
            end: None,
        };
        let mut audio = lead_in.audio;
        audio.extend_from_slice(samples);
        match self.transcribe_parakeet(plan, &audio, Some(keep), vocabulary, is_cancelled, true) {
            Ok(decoded) if !decoded.text.trim().is_empty() => Ok(Some(
                recent_speech::as_standalone(&decoded.text, vocabulary),
            )),
            Ok(_) => Ok(None),
            Err(error) if error.is::<NoSpeech>() => Ok(None),
            Err(error) => Err(error),
        }
    }

    /// Keeps `recording`'s speech for the next one-word recording.
    pub(crate) fn remember_speech(&self, recording: &[f32]) {
        self.recent_speech
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remember(recording);
    }

    /// Fills the remembered speech from earlier dictations, given newest
    /// first, unless a dictation already filled it. Used once at launch.
    pub(crate) fn recall_speech(&self, newest_first: impl IntoIterator<Item = Vec<f32>>) {
        let recalled = recent_speech::RecentSpeech::recalled(newest_first);
        let mut recent = self.recent_speech.lock().unwrap_or_else(|e| e.into_inner());
        if recent.is_empty() {
            *recent = recalled;
        }
    }

    /// Decodes the windows of an in-progress recording that are already
    /// complete, then their lookaheads where the model's policy has them. A
    /// lookahead still running when the user stops delays their text by up to
    /// its length, the price accepted for the punctuation: replaying 148
    /// recordings of 30 to 120 s on a CPU that decodes a lookahead in 400 ms,
    /// text arrived 225 ms after release with lookaheads and 223 ms without,
    /// and a simulation of a CPU six times slower puts it 18% later. `heard`
    /// samples have arrived so far, and `read` copies a range of them;
    /// results land in `cache`, decoded with its plan. Windows that
    /// `may_hold_speech` rules out are skipped when the final pass skips them.
    /// `is_stopped` ends the pass between windows; `is_cancelled` also aborts
    /// the window being decoded.
    pub(crate) fn transcribe_finished_segments(
        &self,
        segmenter: &Segmenter,
        heard: usize,
        read: impl Fn(std::ops::Range<usize>) -> Option<Vec<f32>>,
        may_hold_speech: impl Fn(&std::ops::Range<usize>) -> bool,
        vocabulary: &[RecognitionTerm],
        cache: &SegmentCache,
        is_stopped: impl Fn() -> bool,
        is_cancelled: impl Fn() -> bool + Sync,
    ) -> Result<()> {
        let skip_silent = cache.model().segment_policy().skip_silent_windows;
        for segment in segmenter.segments(heard, false) {
            if cache.cached(&segment).is_some()
                || (skip_silent && !may_hold_speech(segment.kept_samples()))
            {
                continue;
            }
            if is_stopped() {
                return Ok(());
            }
            cancellation::check(&is_cancelled)?;
            let Some(audio) = read(segment.window.clone()) else {
                anyhow::bail!("recording ended before its window was read");
            };
            cache.get_or_decode(&segment, &is_cancelled, || {
                self.transcribe_segment(
                    cache.plan(),
                    &segment,
                    segment.prepare(audio),
                    vocabulary,
                    &is_cancelled,
                )
            })?;
        }
        // Lookaheads come after the windows: the release path decodes a
        // missing window, never a lookahead.
        for lookahead in segmenter.lookaheads(heard, false).into_iter().flatten() {
            if cache.cached(&lookahead).is_some() {
                continue;
            }
            if is_stopped() {
                return Ok(());
            }
            cancellation::check(&is_cancelled)?;
            let Some(audio) = read(lookahead.window.clone()) else {
                anyhow::bail!("recording ended before its window was read");
            };
            cache.get_or_decode(&lookahead, &is_cancelled, || {
                self.transcribe_segment(
                    cache.plan(),
                    &lookahead,
                    lookahead.prepare(audio),
                    vocabulary,
                    &is_cancelled,
                )
            })?;
        }
        Ok(())
    }

    /// Decodes `range` of an in-progress recording, the part no finished window
    /// covers yet, for the live transcript only: the release path decodes this
    /// audio again in its own windows.
    pub(crate) fn transcribe_unfinished(
        &self,
        plan: &Plan,
        range: std::ops::Range<usize>,
        audio: Vec<f32>,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
    ) -> Result<String> {
        let segment = Segment::whole(range);
        let audio = segment.prepare(audio);
        self.transcribe_segment(plan, &segment, audio, vocabulary, is_cancelled)
            .map(|decoded| decoded.text)
    }

    /// One window of a long recording. Words outside its span are dropped, and
    /// an empty span is an empty string rather than [`NoSpeech`].
    pub(crate) fn transcribe_segment(
        &self,
        plan: &Plan,
        segment: &Segment,
        audio: Vec<f32>,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
    ) -> Result<DecodedSegment> {
        match transcribe_with_lead_in_retry(&audio, segment.keep, |audio, keep| {
            self.transcribe_once(plan, audio, keep, vocabulary, is_cancelled)
        }) {
            Err(error) if error.is::<NoSpeech>() => Ok(DecodedSegment::default()),
            result => result,
        }
    }

    /// One decode on the plan's server, as its model needs it: a Parakeet
    /// model's words inside `keep`, or Cohere / an audio LLM's text in the
    /// user's languages (with 10 ms word timings for Cohere when `keep` is set).
    fn transcribe_once(
        &self,
        plan: &Plan,
        samples: &[f32],
        keep: Option<KeepSpan>,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
    ) -> Result<DecodedSegment> {
        let started = std::time::Instant::now();
        let model = &plan.model;
        let decoded = if model.is_parakeet() {
            self.transcribe_parakeet(plan, samples, keep, vocabulary, is_cancelled, false)
        } else {
            debug_assert!(
                keep.is_none() || model.has_word_times(),
                "audio LLM windows carry no context"
            );
            self.transcribe_audio_llm(plan, samples, keep, vocabulary, is_cancelled)
        };
        // Splits the "dictation timing" asr= figure by decode. Windows of a
        // long recording log only at debug level.
        log::log!(
            if keep.is_none() {
                log::Level::Info
            } else {
                log::Level::Debug
            },
            "speech stages: {}={:.0}ms for {} ms of audio",
            model.id(),
            started.elapsed().as_secs_f64() * 1000.0,
            samples.len() * 1000 / ASR_SAMPLE_RATE as usize
        );
        decoded
    }

    /// One window through an audio LLM or Cohere, in the user's languages: one
    /// language is forced; with several or none the model detects any, and a
    /// short window heard in another language is decoded again (see
    /// [`audio_llm::redecode_language`]). Cohere keeps the spelling pass
    /// even when the decoder has already seen the terms. When
    /// `keep` is set on Cohere, 10 ms word timings are requested so only the
    /// span's own words are kept.
    fn transcribe_audio_llm(
        &self,
        plan: &Plan,
        samples: &[f32],
        keep: Option<KeepSpan>,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
    ) -> Result<DecodedSegment> {
        let model = &plan.model;
        let languages = known_codes(model, &plan.languages);
        let terms = model.prompt_terms(&languages, vocabulary);
        let want_word_times = model.has_word_times() && keep.is_some();
        let decode = |language: Option<&str>| -> Result<transcribe_cpp::Transcript> {
            let options = SpeechOptions {
                language,
                vocabulary: &terms,
                token_times: want_word_times,
            };
            let mut transcript =
                self.server
                    .transcribe(&plan.server, model, samples, &options, is_cancelled)?;
            let kept = audio_llm::strip_vocabulary_echo(&transcript.text, &terms);
            if kept != transcript.text {
                // Retry before slicing a timed window. Removing words from
                // the text alone would invalidate Cohere's word timestamps.
                if model.has_word_times() {
                    log::info!(
                        "{} recited its vocabulary; retrying without hints",
                        model.id()
                    );
                    let retry = SpeechOptions {
                        vocabulary: &[],
                        ..options
                    };
                    return self.server.transcribe(
                        &plan.server,
                        model,
                        samples,
                        &retry,
                        is_cancelled,
                    );
                }
                log::info!("{} recited its vocabulary; removed the recital", model.id());
                transcript.text = kept;
            }
            Ok(transcript)
        };
        let mut transcript = decode(match languages.as_slice() {
            [only] => Some(*only),
            _ => None,
        })?;
        if let Some(language) =
            audio_llm::redecode_language(&languages, transcript.language.as_deref(), samples.len())
        {
            log::info!(
                "{} heard {:?}; decoding again in {language}",
                model.id(),
                transcript.language
            );
            let again = decode(Some(language))?;
            // Nothing heard in the user's language; the detected text stands.
            if !again.text.trim().is_empty() {
                transcript = again;
            }
        }
        // A blank window is retried; words outside a keep span are not.
        let window_has_words = !transcript.text.trim().is_empty();
        let word_starts =
            timed_samples(transcript.words.iter().map(|word| word.t0_ms as f64), keep);
        let (base, next_word) = match keep {
            Some(keep) if model.has_word_times() => kept_cohere_words(transcript, keep),
            _ => (transcript.text, None),
        };
        let text = if model.family == SpeechFamily::AudioLlm {
            base.trim().to_string()
        } else {
            talkmate_core::vocabulary::apply(base.trim(), vocabulary)
                .trim()
                .to_string()
        };
        if text.is_empty() && !window_has_words {
            return Err(NoSpeech.into());
        }
        Ok(DecodedSegment {
            text,
            next_word,
            word_starts,
        })
    }

    /// One window through a Parakeet model, with token timings so a long
    /// recording's windows keep only their own words. Personal Vocabulary
    /// goes to the model, which writes a term where the audio sounds like
    /// it, and is then applied to its text as well.
    fn transcribe_parakeet(
        &self,
        plan: &Plan,
        samples: &[f32],
        keep: Option<KeepSpan>,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
        after_recent_speech: bool,
    ) -> Result<DecodedSegment> {
        let terms: Vec<String> = vocabulary.iter().map(|term| term.text.clone()).collect();
        let options = SpeechOptions {
            vocabulary: &terms,
            token_times: true,
            ..Default::default()
        };
        let transcript =
            self.server
                .transcribe(&plan.server, &plan.model, samples, &options, is_cancelled)?;
        // A blank window is retried; words outside a keep span are not.
        let window_has_words = !transcript.text.trim().is_empty();
        let word_starts = timed_samples(
            transcript
                .tokens
                .iter()
                .enumerate()
                .filter(|(i, token)| *i == 0 || token.text.starts_with(' '))
                .map(|(_, token)| token.t0_ms as f64),
            keep,
        );
        let base = match keep {
            Some(keep) => match kept_transcript_text(&transcript, keep) {
                Some(text) => text,
                // Never return a previous dictation. Decode the new audio alone.
                None if after_recent_speech => return Ok(DecodedSegment::default()),
                None => transcript.text,
            },
            None => transcript.text,
        };
        let text = talkmate_core::vocabulary::apply(&base, vocabulary);
        if text.trim().is_empty() && !window_has_words {
            Err(NoSpeech.into())
        } else {
            Ok(DecodedSegment {
                word_starts,
                ..DecodedSegment::plain(text.trim().to_string())
            })
        }
    }
}

fn timed_samples(milliseconds: impl Iterator<Item = f64>, keep: Option<KeepSpan>) -> Vec<usize> {
    milliseconds
        .map(|ms| ms / 1000.)
        .filter(|&t| keep.is_none_or(|span| span.contains(t)))
        .map(|t| (t * f64::from(ASR_SAMPLE_RATE)).round() as usize)
        .collect()
}

/// The words of a decoded window that start inside `keep`, rebuilt from their
/// SentencePiece tokens (a leading space starts a word). Words are placed by
/// their tokens, which must spell the transcript; one decoded alone can differ
/// (a byte-fallback piece). None means the words cannot be separated.
fn kept_transcript_text(transcript: &transcribe_cpp::Transcript, keep: KeepSpan) -> Option<String> {
    let tokens: Vec<String> = transcript.tokens.iter().map(|t| t.text.clone()).collect();
    let spelled = |s: &str| s.split_whitespace().collect::<String>();
    if tokens.is_empty() || spelled(&tokens.concat()) != spelled(&transcript.text) {
        if !transcript.text.trim().is_empty() {
            log::warn!("Speech model returned no usable token timings");
        }
        return None;
    }
    let starts: Vec<f32> = transcript
        .tokens
        .iter()
        .map(|t| t.t0_ms as f32 / 1000.0)
        .collect();
    Some(
        segments::kept_token_indices(&tokens, &starts, keep)
            .into_iter()
            .map(|i| tokens[i].as_str())
            .collect::<String>()
            .trim()
            .to_string(),
    )
}

/// The words of a Cohere window that start inside `keep`, sliced directly from
/// `transcript.text` by walking each aligned word's byte range so both
/// space-separated languages and CJK (`zh`, `ja`) preserve exact spacing.
/// Also returns the first word right after `keep.end` (from the right context),
/// which aligns the next span's opening casing (`seams::join_timed`). Falls
/// back to the whole window when usable word timings are absent.
fn kept_cohere_words(
    transcript: transcribe_cpp::Transcript,
    keep: KeepSpan,
) -> (String, Option<String>) {
    if transcript.words.is_empty() {
        if !transcript.text.trim().is_empty() {
            log::warn!("Speech model returned no usable word timings; keeping the whole window");
        }
        return (transcript.text, None);
    }
    let text = transcript.text.as_str();
    let mut ranges: Vec<(usize, usize)> = Vec::with_capacity(transcript.words.len());
    let mut cursor = 0usize;
    for word in &transcript.words {
        let needle = word.text.trim();
        if needle.is_empty() {
            ranges.push((cursor, cursor));
            continue;
        }
        let Some(offset) = text[cursor..].find(needle) else {
            log::warn!("Word timings did not align to transcript text; keeping the whole window");
            return (transcript.text, None);
        };
        let start = cursor + offset;
        let end = start + needle.len();
        ranges.push((start, end));
        cursor = end;
    }
    let mut kept_indices: Option<(usize, usize)> = None;
    let mut next_word: Option<String> = None;
    for (index, word) in transcript.words.iter().enumerate() {
        let t0 = word.t0_ms as f64 / 1000.0;
        if keep.contains(t0) {
            kept_indices = Some(match kept_indices {
                Some((first, _)) => (first, index),
                None => (index, index),
            });
        } else if next_word.is_none()
            && keep.end.is_some_and(|cut| t0 >= cut)
            && !word.text.trim().is_empty()
        {
            next_word = Some(word.text.trim().to_string());
        }
    }
    let kept = kept_indices
        .map(|(first, last)| {
            // Forced alignment skips standalone punctuation tokens that carry no
            // CTC labels (e.g. CJK `。`, `「`); keep punctuation directly attached
            // to the kept span's edges without crossing into neighbouring words.
            const OPENING: [char; 7] = ['"', '“', '(', '[', '「', '『', '（'];
            let prev_end = first.checked_sub(1).map_or(0, |i| ranges[i].1);
            let mut start = ranges[first].0;
            while let Some(ch) = text[prev_end..start].chars().next_back() {
                if OPENING.contains(&ch) {
                    start -= ch.len_utf8();
                } else {
                    break;
                }
            }
            let next_start = ranges.get(last + 1).map_or(text.len(), |r| r.0);
            let mut end = ranges[last].1;
            for ch in text[end..next_start].chars() {
                if ch.is_whitespace() || OPENING.contains(&ch) {
                    break;
                }
                end += ch.len_utf8();
            }
            text[start..end].trim().to_string()
        })
        .unwrap_or_default();
    (kept, next_word)
}

#[cfg(test)]
mod redo_tests {
    use super::*;
    use crate::talkmate_server::tests::{link_to, pair, status_saying, stub_server};
    use crate::talkmate_server::Connection;

    #[test]
    fn a_recording_the_paired_computer_failed_is_redone_on_this_one() {
        let port = stub_server(Some(status_saying("qwen3_asr")));
        let own = Connection {
            address: format!("http://127.0.0.1:{port}"),
            key: None,
            pin: None,
        };
        let link = Arc::new(link_to(Some(own)));
        // The paired computer is back, at a new address, by the redo.
        pair(&link, "192.168.1.21");
        let asr = TalkMateAsr::new(Arc::clone(&link));
        let left = anyhow::anyhow!("the paired computer was left");
        assert_eq!(
            asr.own_plan(&left),
            Plan {
                model: crate::server_status::tests::speech_model("qwen3_asr"),
                server: Planned::Own,
                languages: vec![DictationLanguage::En],
            }
        );
    }
}

#[cfg(test)]
mod speech_model_tests {
    use super::*;
    use crate::server_status::tests::speech_model;

    /// How the app dictates with a model follows its family, whatever its
    /// name: a newer catalogue's model of a known family needs no new app.
    #[test]
    fn a_model_is_dictated_with_as_its_family_is() {
        assert_eq!(SpeechFamily::named("a_new_family", true), None);
        let terms = [RecognitionTerm::new("TalkMate")];
        let pro = speech_model("fluid_speech_pro");
        assert!(pro.is_parakeet() && pro.hears_recent_speech());
        let qwen = speech_model("qwen3_asr");
        assert_eq!(qwen.prompt_terms(&[], &terms), ["TalkMate"]);
        assert!(qwen.transcribes_live_at_pauses());
        let nano = speech_model("cohere_transcribe_2_nano");
        assert_eq!(nano, SpeechModel::default());
        assert!(!nano.is_parakeet() && nano.has_word_times());
        assert!(nano.prompt_terms(&["en"], &terms).is_empty());
        assert!(speech_model("cohere_transcribe_2")
            .prompt_terms(&["en"], &terms)
            .is_empty());
        assert!(nano.segment_policy().skip_silent_windows);
        assert!(nano.segment_policy().context);
        assert!(!nano.segment_policy().lookahead);
        assert_eq!(
            nano.segment_policy().whole_recording_samples,
            13 * ASR_SAMPLE_RATE as usize
        );
    }

    fn recognizer_with_replies(
        replies: impl IntoIterator<Item = transcribe_cpp::Transcript>,
    ) -> (TalkMateAsr, std::sync::mpsc::Receiver<String>) {
        use crate::talkmate_server::{
            tests::{link_to, recording_replies},
            Connection,
        };
        let replies: Vec<_> = replies
            .into_iter()
            .map(|reply| serde_json::to_string(&reply).unwrap())
            .collect();
        let (port, requests) = recording_replies("200 OK", replies.into_iter());
        let link = link_to(Some(Connection {
            address: format!("http://127.0.0.1:{port}"),
            key: None,
            pin: None,
        }));
        (TalkMateAsr::new(Arc::new(link)), requests)
    }

    fn request_audio(request: &str) -> Vec<u8> {
        use base64::Engine;
        let body: serde_json::Value =
            serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
        base64::engine::general_purpose::STANDARD
            .decode(body["audio"].as_str().unwrap())
            .unwrap()
    }

    #[test]
    fn unusable_parakeet_tokens_retry_only_the_current_recording() {
        use transcribe_cpp::{Token, Transcript};
        let plan = Plan {
            model: speech_model("fluid_speech_pro"),
            server: Planned::Own,
            languages: vec![DictationLanguage::En],
        };
        for tokens in [
            vec![],
            vec![Token {
                text: "other".into(),
                id: 1,
                p: 1.,
                t0_ms: 0,
                t1_ms: 100,
                seg_index: 0,
                word_index: 0,
            }],
        ] {
            let (asr, requests) = recognizer_with_replies([
                Transcript {
                    text: "Previous words. Yes.".into(),
                    tokens,
                    ..Default::default()
                },
                Transcript {
                    text: "Yes.".into(),
                    ..Default::default()
                },
            ]);
            asr.remember_speech(&[0.2; 1600]);
            let current = [0.1; 3200];
            let text = asr
                .transcribe_recording(
                    &plan,
                    &current,
                    &SpeechRanges::UNKNOWN,
                    &[],
                    None,
                    true,
                    None,
                    || false,
                )
                .unwrap();
            assert_eq!(text, "Yes.");
            let audio = crate::talkmate_server::pcm16(&current);
            assert!(request_audio(&requests.recv().unwrap()).len() > audio.len());
            assert_eq!(request_audio(&requests.recv().unwrap()), audio);
        }
    }

    #[test]
    fn blank_recordings_choose_one_retry_from_the_original_duration() {
        let plan = Plan {
            model: SpeechModel::default(),
            server: Planned::Own,
            languages: vec![DictationLanguage::En],
        };
        for len in [40_000, 47_999, 48_000, 48_001] {
            let (asr, requests) =
                recognizer_with_replies(vec![transcribe_cpp::Transcript::default(); 2]);
            let samples = vec![0.1; len];
            let err = asr
                .transcribe_recording(
                    &plan,
                    &samples,
                    &SpeechRanges::UNKNOWN,
                    &[],
                    None,
                    false,
                    None,
                    || false,
                )
                .unwrap_err();
            assert!(err.is::<NoSpeech>(), "{err}");
            let audio = crate::talkmate_server::pcm16(&samples);
            assert_eq!(request_audio(&requests.recv().unwrap()), audio);
            let retry = request_audio(&requests.recv().unwrap());
            if len <= 48_000 {
                assert_eq!(retry, [audio, vec![0; 2 * 8000]].concat());
            } else {
                assert_eq!(retry, [vec![0; 2 * 4800], audio].concat());
            }
        }
    }

    #[test]
    fn cohere_decodes_a_loud_tail_missed_by_voice_detection() {
        let plan = Plan {
            model: SpeechModel::default(),
            server: Planned::Own,
            languages: vec![DictationLanguage::En],
        };
        let mut samples = vec![0.; 13 * 16_000];
        samples.extend((0..3200).map(|i| 0.2 * (i as f32 * 0.1).sin()));
        let mut segmenter = Segmenter::new(plan.model.segment_policy());
        segmenter.push(&samples);
        let segments = segmenter.segments(samples.len(), true);
        let last = segments.last().unwrap();
        assert_eq!(last.kept_samples().end, samples.len());
        assert_eq!(last.keep.unwrap().end, None);
        let (asr, _requests) = recognizer_with_replies([transcribe_cpp::Transcript {
            text: "Tail.".into(),
            ..Default::default()
        }]);
        let text = asr
            .transcribe_recording(
                &plan,
                &samples,
                &SpeechRanges::default(),
                &[],
                None,
                false,
                None,
                || false,
            )
            .unwrap();
        assert_eq!(text, "Tail.");
    }

    #[test]
    fn cohere_hints_require_an_english_context_decoder_and_keep_saved_terms_first() {
        let status = crate::server_status::tests::status(serde_json::json!({
            "speech": "custom-context",
            "models": [{
                "id": "custom-context", "name": "Context", "kind": "speech", "family": "cohere_v2",
                "badge": "", "installed": true, "bytes": 1, "languages": ["en", "de"],
                "vocabulary": true, "token_times": true
            }]
        }));
        let model = status.speech_model().unwrap();
        assert!(model.has_word_times());
        let mut terms = vec![
            RecognitionTerm {
                aliases: vec!["Anchi".into()],
                ..RecognitionTerm::new("Anshy")
            },
            RecognitionTerm {
                shortcut: true,
                ..RecognitionTerm::new("brb")
            },
            RecognitionTerm::new("bad;hint"),
            RecognitionTerm::new("<|endoftext|>"),
            RecognitionTerm::new("a".repeat(257)),
            RecognitionTerm::new("  "),
        ];
        terms.extend(talkmate_core::vocabulary::screen::screen_terms(
            "Open the link in Figma.",
            &terms,
        ));
        assert_eq!(model.prompt_terms(&["en"], &terms), ["Anshy", "Figma"]);
        assert!(model.prompt_terms(&[], &terms).is_empty());
        assert!(model.prompt_terms(&["de"], &terms).is_empty());
        assert!(model.prompt_terms(&["en", "de"], &terms).is_empty());
        assert!(model.prompt_terms(&["en"], &[]).is_empty());
        terms.extend((0..60).map(|i| RecognitionTerm::new(format!("Name{i}"))));
        let hints = model.prompt_terms(&["en"], &terms);
        assert_eq!(hints.len(), 50);
        assert_eq!(hints.last().unwrap(), "Name47");
    }

    #[test]
    fn cohere_retries_an_echo_with_fresh_word_times_and_still_corrects_spelling() {
        use transcribe_cpp::{Transcript, Word};

        let echo = Transcript {
            text: "Anshy Figma GitHub".into(),
            ..Default::default()
        };
        let retry = Transcript {
            text: "Hi Anshi there".into(),
            words: ["Hi", "Anshi", "there"]
                .into_iter()
                .enumerate()
                .map(|(i, text)| Word {
                    text: text.into(),
                    t0_ms: i as i64 * 500,
                    t1_ms: i as i64 * 500 + 200,
                    seg_index: 0,
                    first_token: 0,
                    n_tokens: 0,
                })
                .collect(),
            ..Default::default()
        };
        let (asr, requests) = recognizer_with_replies([echo, retry]);
        let plan = Plan {
            model: SpeechModel::new(
                "custom-context",
                SpeechFamily::Cohere { vocabulary: true },
                &[DictationLanguage::En],
            ),
            server: Planned::Own,
            languages: vec![DictationLanguage::En],
        };
        let terms = ["Anshy", "Figma", "GitHub"].map(RecognitionTerm::new);
        let keep = KeepSpan {
            start: 0.4,
            end: Some(0.9),
        };
        let result = asr
            .transcribe_audio_llm(&plan, &[0.1; 8], Some(keep), &terms, &|| false)
            .unwrap();
        assert_eq!(result.text, "Anshy");
        assert_eq!(result.next_word.as_deref(), Some("there"));
        for expected in [
            serde_json::json!(["Anshy", "Figma", "GitHub"]),
            serde_json::json!([]),
        ] {
            let request = requests
                .recv_timeout(std::time::Duration::from_secs(2))
                .unwrap();
            let body: serde_json::Value =
                serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
            assert_eq!(body["vocabulary"], expected);
            assert_eq!(body["token_times"], true);
        }
    }

    #[test]
    fn cohere_word_slicing_keeps_span_extracts_next_word_and_preserves_cjk() {
        let word = |text: &str, t0_ms: i64| transcribe_cpp::Word {
            text: text.into(),
            t0_ms,
            t1_ms: t0_ms + 200,
            seg_index: 0,
            first_token: 0,
            n_tokens: 0,
        };
        let transcript = transcribe_cpp::Transcript {
            text: "Left context. Kept one, kept two. Right context.".into(),
            words: vec![
                word("Left", 500),
                word("context.", 1500),
                word("Kept", 3000),
                word("one,", 3500),
                word("kept", 4200),
                word("two.", 4800),
                word("Right", 6000),
                word("context.", 6500),
            ],
            ..Default::default()
        };
        let (kept, next) = kept_cohere_words(
            transcript,
            KeepSpan {
                start: 3.0,
                end: Some(5.5),
            },
        );
        assert_eq!(kept, "Kept one, kept two.");
        assert_eq!(next.as_deref(), Some("Right"));

        // CJK has no spaces between words, and forced alignment drops standalone
        // punctuation tokens (like `。` and `「`) that have no CTC labels.
        let cjk = transcribe_cpp::Transcript {
            text: "前の文。ここを残す。「次の文。」".into(),
            words: vec![
                word("前の", 500),
                word("文", 1200),
                word("ここを", 3100),
                word("残す", 3900),
                word("次の", 6000),
                word("文", 6600),
            ],
            ..Default::default()
        };
        let (kept, next) = kept_cohere_words(
            cjk.clone(),
            KeepSpan {
                start: 3.0,
                end: Some(5.5),
            },
        );
        assert_eq!(kept, "ここを残す。");
        assert_eq!(next.as_deref(), Some("次の"));
        let (tail, tail_next) = kept_cohere_words(
            cjk,
            KeepSpan {
                start: 5.5,
                end: None,
            },
        );
        assert_eq!(tail, "「次の文。」");
        assert_eq!(tail_next, None);

        // Words only outside the keep span yield empty text (not fallback).
        let outside = transcribe_cpp::Transcript {
            text: "Only context.".into(),
            words: vec![word("Only", 500), word("context.", 1000)],
            ..Default::default()
        };
        let (kept, next) = kept_cohere_words(
            outside,
            KeepSpan {
                start: 3.0,
                end: Some(5.5),
            },
        );
        assert_eq!(kept, "");
        assert_eq!(next, None);

        // Missing timings fall back to the full transcript text.
        let untimed = transcribe_cpp::Transcript {
            text: "Fallback text.".into(),
            ..Default::default()
        };
        let (kept, next) = kept_cohere_words(
            untimed,
            KeepSpan {
                start: 3.0,
                end: Some(5.5),
            },
        );
        assert_eq!(kept, "Fallback text.");
        assert_eq!(next, None);
    }
}

#[cfg(test)]
mod language_tests {
    use super::*;
    use crate::server_status::tests::speech_model;

    /// A language the model does not know is left out, so it is never forced.
    #[test]
    fn audio_llms_get_only_languages_they_know() {
        use DictationLanguage::*;
        assert_eq!(known_codes(&speech_model("qwen3_asr"), &[Hr, En]), ["en"]);
        assert!(known_codes(&speech_model("rumble_2_flash"), &[Uk]).is_empty());
        assert_eq!(
            known_codes(&speech_model("cohere_transcribe_2"), &[Ru, Ja, Ar]),
            ["ja", "ar"]
        );
    }

    /// Every language a catalogue model lists is one TalkMate knows.
    #[test]
    fn every_language_of_the_catalogue_is_known() {
        let catalogue: serde_json::Value =
            serde_json::from_str(include_str!("../../../server/src/catalogue.json")).unwrap();
        for model in catalogue["models"].as_array().unwrap() {
            for code in model["languages"].as_array().into_iter().flatten() {
                let code = code.as_str().unwrap();
                assert!(DictationLanguage::from_code(code).is_some(), "{code}");
            }
        }
    }
}

/// Dictation through a real ServeMate, with its real models: what the
/// app's own engine tests checked before the server ran the models.
#[cfg(test)]
mod server_tests {
    use super::*;
    use crate::cleanup::{CleanupCancellation, CleanupDecision, CleanupProvider};
    use crate::talkmate_server::{Connection, ServerCleanup};
    use std::time::{Duration, Instant};

    fn clip(name: &str) -> Vec<f32> {
        crate::audio_toolkit::audio::read_wav_samples(
            std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join(format!("../server/resources/device-test/{name}.wav")),
        )
        .unwrap()
    }

    /// Each speech model the server has downloaded transcribes short, medium,
    /// long and windowed (over 30 s) dictations and keeps unspoken vocabulary
    /// out; the Parakeet models report silence as no speech. The server's
    /// cleanup then cleans a sentence. Prints how long each took.
    #[test]
    #[ignore = "requires TALKMATE_TEST_SERVER (and TALKMATE_TEST_SERVER_KEY): a running ServeMate with models"]
    fn a_running_server_transcribes_and_cleans() {
        let connection = Connection {
            address: std::env::var("TALKMATE_TEST_SERVER").unwrap(),
            key: std::env::var("TALKMATE_TEST_SERVER_KEY").ok(),
            pin: None,
        };
        let link = Arc::new(crate::talkmate_server::tests::link_to(Some(connection)));
        link.follow(|| {});
        let asked = Instant::now();
        let status = loop {
            match link.status() {
                Some(status) => break status,
                None if asked.elapsed() < Duration::from_secs(10) => {
                    std::thread::sleep(Duration::from_millis(50))
                }
                None => panic!("the server did not answer"),
            }
        };
        let asr = TalkMateAsr::new(Arc::clone(&link));
        let vocabulary = [
            RecognitionTerm::new("ChatGPT"),
            RecognitionTerm::new("TalkMate"),
        ];
        let silence = vec![0.0; ASR_SAMPLE_RATE as usize];
        let mut windowed = Vec::new();
        for name in ["long", "medium", "short", "long"] {
            windowed.extend(clip(name));
            windowed.extend(&silence);
        }
        let cases = [
            (clip("short"), vec!["brother", "now"]),
            (clip("medium"), vec!["middle", "gospel"]),
            (clip("long"), vec!["christmas", "beef"]),
            (windowed, vec!["christmas", "gospel", "brother", "mind"]),
        ];
        let transcribe = |model: &SpeechModel, samples: &[f32]| {
            let unknown = SpeechRanges::UNKNOWN;
            let plan = Plan {
                model: model.clone(),
                server: Planned::Own,
                languages: vec![DictationLanguage::En],
            };
            asr.transcribe_recording(
                &plan,
                samples,
                &unknown,
                &vocabulary,
                None,
                false,
                None,
                || false,
            )
        };
        let ids: Vec<String> = status.models.iter().map(|model| model.id.clone()).collect();
        let mut tested_speech = false;
        for id in ids {
            let mut chosen = status.clone();
            chosen.speech = Some(id.clone());
            let Some(model) = chosen.speech_model() else {
                continue;
            };
            if !status.has_model(&id) {
                println!("{id}: not downloaded, skipped");
                continue;
            }
            let started = Instant::now();
            tauri::async_runtime::block_on(link.prepare_speech(&model)).unwrap();
            println!("{id}: loaded in {:?}", started.elapsed());
            for (samples, expected) in &cases {
                // The second decode is the warm one.
                transcribe(&model, samples).unwrap();
                let started = Instant::now();
                let text = transcribe(&model, samples).unwrap();
                println!(
                    "{id} {} s: {:?}, {text}",
                    samples.len() / ASR_SAMPLE_RATE as usize,
                    started.elapsed()
                );
                for word in expected {
                    assert!(text.to_lowercase().contains(word), "{id}: {text}");
                }
                // Windows overlap; words spoken once must come out once.
                assert_eq!(
                    text.to_lowercase().matches("gospel").count(),
                    usize::from(expected.contains(&"gospel")),
                    "{id}: {text}"
                );
                assert!(
                    !text.contains("ChatGPT") && !text.contains("TalkMate"),
                    "{id}: {text}"
                );
            }
            // An audio LLM can answer digital silence with a word ("Okay.").
            if model.is_parakeet() {
                assert!(transcribe(&model, &silence).unwrap_err().is::<NoSpeech>());
            }
            tested_speech = true;
        }
        assert!(
            tested_speech,
            "no supported speech model was downloaded and tested"
        );

        let Some(target) = link.cleanup_target() else {
            println!("cleanup: nothing chosen and ready on the server, skipped");
            return;
        };
        let style = link.selection().styling(None);
        let sentences = [
            "um so i think we should uh move the meeting to monday",
            "can you uh send me the notes from monday when you get a chance",
            "okay so the plan is we ship it on monday and then um we watch the numbers for a week before we decide anything else",
            "i i was thinking monday works better for me",
        ];
        for sentence in sentences {
            // As in a dictation: the server reads the start of the prompt
            // while the user speaks.
            tauri::async_runtime::block_on(link.warm_cleanup(style, true, None));
            std::thread::sleep(Duration::from_millis(500));
            let until = Instant::now() + Duration::from_secs(20);
            let cleanup = ServerCleanup {
                link: Arc::clone(&link),
                conversation: String::new(),
                screen_hints: Vec::new(),
                target: target.clone(),
                practice: None,
                cancellation: CleanupCancellation::until(until),
                until,
            };
            let started = Instant::now();
            let cleaned = cleanup.clean(sentence, style, &[], None).unwrap();
            println!("cleanup: {:?}, {}", started.elapsed(), cleaned.text);
            assert_eq!(cleaned.decision, CleanupDecision::Cleaned);
            assert!(cleaned.text.to_lowercase().contains("monday"));
        }
    }
}
