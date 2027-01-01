//! Transcribes a dictation while the user is still speaking. The finished
//! windows of a long dictation are decoded once and kept for release, so only
//! the last window is left when they stop. Where the model's windows have
//! lookaheads, those are decoded here too: they give the text between two
//! windows its punctuation. Given a [`TranscriptSink`], the worker also builds
//! the live transcript shown beneath the Dictation Capsule. A
//! [`TranscriptWatch`] (the Stop Phrase) reads it too, and has it built
//! while it listens even when none is shown.
//!
//! The release path decodes whatever window is missing from the cache, and
//! produces the same words with or without this worker. It never starts a
//! lookahead. The live transcript never substitutes for the final pass.

use std::ops::Range;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use crate::asr::{Plan, SegmentCache, Segmenter, SpeechModel, TalkMateAsr};
use crate::audio_toolkit::constants::ASR_SAMPLE_RATE;
use crate::audio_toolkit::LiveRecording;
use crate::talkmate_server::{may_recover, Planned};
use talkmate_core::recognition::RecognitionTerm;

/// Finished windows are looked for this often when no live transcript is
/// active: one found late is still being decoded, or not yet started, when
/// the user stops.
const POLL_INTERVAL: Duration = Duration::from_millis(500);
/// After a window fails, it is tried again this much later, then twice as long
/// after each further failure up to the limit. Each try already waits several
/// seconds for a server that does not answer.
const RETRY_DELAY: Duration = Duration::from_secs(2);
const RETRY_DELAY_LIMIT: Duration = Duration::from_secs(15);
/// While live typing is active, re-read unfinished audio this often, or as
/// often as the last decode took if that was longer, so live updates take at
/// most half the model's time.
const LIVE_POLL_INTERVAL: Duration = Duration::from_millis(150);
/// A decode still running when the user stops delays their final text by up
/// to its length. One slower than this makes the transcript wait for pauses.
const SLOW_DECODE: Duration = Duration::from_millis(250);
/// Quiet this long at the end of the audio counts as a pause. By then, a user
/// who has finished has usually stopped recording, so the decode never runs.
const PAUSE_SAMPLES: usize = ASR_SAMPLE_RATE as usize;
/// Waiting for pauses, the transcript still updates this often, for a user who
/// never pauses or when voice detection is off.
const PAUSE_WAIT_LIMIT: Duration = Duration::from_secs(3);

/// The live transcript beneath the Dictation Capsule, split in two: the text
/// also there in the previous update, then the words new or revised since.
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize)]
pub(crate) struct LiveTranscript {
    pub settled: String,
    pub tentative: String,
}

/// Receives each fresh reading, including agreement with the previous pass.
pub(crate) type TranscriptSink = Box<dyn Fn(&LiveTranscript) + Send>;

/// Receives how the transcript will start each time more of it settles:
/// cleanup's read-ahead (see [`crate::asr::SegmentCache::settled_text`]).
/// It is called between decodes, so it must return at once.
pub(crate) type SettledSink = Box<dyn FnMut(&str) + Send>;

/// A [`SettledSink`] that hands the words on to `use_words` on a thread of
/// its own, so that slow work, such as a request to a server that is slow or
/// gone, never holds up decoding. One call at a time, each with the newest
/// words, skipping any that newer ones overtook; none once `is_cancelled`,
/// which `use_words` is also given to check before it acts. The thread ends
/// with the sink.
pub(crate) fn settled_in_background(
    mut use_words: impl FnMut(&str, &dyn Fn() -> bool) + Send + 'static,
    is_cancelled: impl Fn() -> bool + Send + 'static,
) -> Option<SettledSink> {
    let (send, settled) = std::sync::mpsc::channel::<String>();
    std::thread::Builder::new()
        .name("settled-words".into())
        .spawn(move || {
            while let Ok(first) = settled.recv() {
                let newest = settled.try_iter().last().unwrap_or(first);
                if !is_cancelled() {
                    use_words(&newest, &is_cancelled);
                }
            }
        })
        .map_err(|error| log::debug!("Settled words have no thread: {error}"))
        .ok()?;
    Some(Box::new(move |words: &str| {
        let _ = send.send(words.to_string());
    }))
}

/// Reads the live transcript: the Stop Phrase.
pub(crate) struct TranscriptWatch {
    /// Whether the watch needs the transcript now. While it does, the
    /// transcript is built for it even when no [`TranscriptSink`] shows it.
    pub listens: Box<dyn Fn() -> bool + Send>,
    /// Given the transcript at each update while it listens, changed or
    /// not, whenever it covers all the speech heard so far.
    pub read: Box<dyn FnMut(&str) + Send>,
}

pub(crate) struct LiveTranscription {
    /// Set once the dictation's plan is known: at its start, or once the
    /// server has said what the user chose.
    cache: OnceLock<SegmentCache>,
    stopped: AtomicBool,
}

impl std::fmt::Debug for LiveTranscription {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LiveTranscription")
            .field("stopped", &self.stopped)
            .finish_non_exhaustive()
    }
}

impl LiveTranscription {
    /// Starts decoding `recording` in the background until [`Self::stop`] or
    /// `is_cancelled`. The vocabulary is the dictation's, fixed at its start.
    /// The live transcript goes to the `transcript` sink as it changes, and
    /// to `watch` as it is updated. With neither, it is not built. `settled`
    /// is given the start of the transcript whenever it grows, until the
    /// recording stops; it costs no decode.
    ///
    /// The speech model may still be loading when the user starts to speak:
    /// nothing is decoded until `models_ready` says the dictation's model is
    /// loaded. Without a `plan`, the server has not said yet which model is
    /// in use: the plan is the one in use once `models_ready(None)`, and the
    /// audio heard until then is decoded from its start.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn start(
        asr: Arc<TalkMateAsr>,
        recording: Arc<LiveRecording>,
        plan: Option<Plan>,
        vocabulary: Vec<RecognitionTerm>,
        is_cancelled: impl Fn() -> bool + Send + Sync + 'static,
        models_ready: impl Fn(Option<&SpeechModel>) -> bool + Send + 'static,
        transcript: Option<TranscriptSink>,
        watch: Option<TranscriptWatch>,
        settled: Option<SettledSink>,
    ) -> Arc<Self> {
        let cache = OnceLock::new();
        if let Some(plan) = plan {
            let _ = cache.set(SegmentCache::new(plan));
        }
        let live = Arc::new(Self {
            cache,
            stopped: AtomicBool::new(false),
        });
        let worker = Arc::clone(&live);
        std::thread::Builder::new()
            .name("live-transcription".into())
            .spawn(move || {
                let Some(cache) = worker.planned(&asr, &is_cancelled, &models_ready) else {
                    return;
                };
                worker.run(
                    &asr,
                    &recording,
                    cache,
                    &vocabulary,
                    &is_cancelled,
                    &models_ready,
                    transcript,
                    watch,
                    settled,
                )
            })
            .map_err(|error| log::warn!("Live transcription unavailable: {error}"))
            .ok();
        live
    }

    /// Stops decoding new windows. A window already being decoded finishes and
    /// stays available through [`Self::cache`]; a live transcript update stops.
    pub(crate) fn stop(&self) {
        self.stopped.store(true, Ordering::Release);
    }

    /// Whether the recording has ended, so nothing more is heard.
    pub(crate) fn is_stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }

    /// The windows decoded so far; `None` while the plan is not known, and
    /// then the release path decodes the whole dictation itself.
    pub(crate) fn cache(&self) -> Option<&SegmentCache> {
        self.cache.get()
    }

    /// The cache once the plan is known, waiting for it; `None` when the
    /// recording ended first.
    fn planned(
        &self,
        asr: &TalkMateAsr,
        is_cancelled: &impl Fn() -> bool,
        models_ready: &impl Fn(Option<&SpeechModel>) -> bool,
    ) -> Option<&SegmentCache> {
        loop {
            if let Some(cache) = self.cache.get() {
                return Some(cache);
            }
            if self.is_stopped() || is_cancelled() {
                return None;
            }
            // The model in use is loaded only once the server has said
            // which it is.
            if models_ready(None) {
                return Some(self.cache.get_or_init(|| SegmentCache::new(asr.plan())));
            }
            std::thread::sleep(POLL_INTERVAL);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn run(
        &self,
        asr: &TalkMateAsr,
        recording: &LiveRecording,
        cache: &SegmentCache,
        vocabulary: &[RecognitionTerm],
        is_cancelled: &(impl Fn() -> bool + Sync),
        models_ready: &impl Fn(Option<&SpeechModel>) -> bool,
        transcript: Option<TranscriptSink>,
        watch: Option<TranscriptWatch>,
        mut settled: Option<SettledSink>,
    ) {
        // Stopping only prevents new windows: one already being decoded
        // finishes, so the release path can use it. Cancellation aborts it.
        let model = cache.model();
        let mut segmenter = asr.segmenter(model);
        let mut transcript = (transcript.is_some() || watch.is_some())
            .then(|| TranscriptFeed::new(transcript, watch, model));
        let mut interval = if transcript.is_some() {
            LIVE_POLL_INTERVAL
        } else {
            POLL_INTERVAL
        };
        let mut heard = 0;
        let mut decoded_windows = 0;
        // Set while the last try failed: when the next is due, and the delay
        // that led to it.
        let mut retry: Option<(Instant, Duration)> = None;
        while !self.is_stopped() && !is_cancelled() {
            std::thread::sleep(interval);
            let available = recording.sample_count();
            let Some(new) = recording.copy(heard..available) else {
                return;
            };
            segmenter.push(&new);
            heard = available;
            // A model still loading would hold up the decode; the windows
            // heard meanwhile are decoded once it has loaded.
            if !models_ready(Some(model)) {
                continue;
            }
            if retry.is_some_and(|(due, _)| Instant::now() < due) {
                continue;
            }
            if let Err(error) = asr.transcribe_finished_segments(
                &segmenter,
                heard,
                |range| recording.copy(range),
                |range| recording.worth_decoding(range),
                vocabulary,
                cache,
                || self.is_stopped(),
                // Another try at a server that just failed must not hold up
                // the release path, so stopping aborts it too.
                || is_cancelled() || (retry.is_some() && self.is_stopped()),
            ) {
                // A paired computer that fails is not asked again.
                if cache.plan().server != Planned::Own || !may_recover(&error) {
                    log::debug!("Live transcription stopped: {error:#}");
                    return;
                }
                let delay =
                    retry.map_or(RETRY_DELAY, |(_, delay)| (delay * 2).min(RETRY_DELAY_LIMIT));
                log::debug!("Live transcription tries again in {delay:?}: {error:#}");
                retry = Some((Instant::now() + delay, delay));
                continue;
            }
            retry = None;
            if let Some(send) = &mut settled {
                // Rejoin the transcript only when a new window has been decoded.
                let count = cache.decoded_window_count();
                if count > decoded_windows && !self.is_stopped() && !is_cancelled() {
                    decoded_windows = count;
                    let text = cache
                        .settled_text(&segmenter, heard, |range| recording.worth_decoding(range));
                    if !text.is_empty() {
                        send(&text);
                    }
                }
            }
            if let Some(transcript) = &mut transcript {
                let started = Instant::now();
                // The transcript is useless once recording stops, so stopping
                // also aborts its decode rather than delay the release path.
                let ended = || self.is_stopped() || is_cancelled();
                transcript.update(asr, recording, &segmenter, heard, vocabulary, cache, &ended);
                interval = LIVE_POLL_INTERVAL.max(started.elapsed());
            }
        }
    }
}

/// Builds the live transcript: the finished windows' text from the cache, then
/// the words since, decoded again whenever more speech arrives. A slow model,
/// or a slow machine, decodes them only at pauses instead.
struct TranscriptFeed {
    sink: Option<TranscriptSink>,
    watch: Option<TranscriptWatch>,
    shown: String,
    /// The audio after the finished windows, as far as it was last decoded.
    unfinished: Range<usize>,
    unfinished_text: String,
    at_pauses: bool,
    last_decode: Instant,
}

impl TranscriptFeed {
    fn new(
        sink: Option<TranscriptSink>,
        watch: Option<TranscriptWatch>,
        model: &SpeechModel,
    ) -> Self {
        Self {
            sink,
            watch,
            shown: String::new(),
            unfinished: 0..0,
            unfinished_text: String::new(),
            at_pauses: model.transcribes_live_at_pauses(),
            last_decode: Instant::now(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn update(
        &mut self,
        asr: &TalkMateAsr,
        recording: &LiveRecording,
        segmenter: &Segmenter,
        heard: usize,
        vocabulary: &[RecognitionTerm],
        cache: &SegmentCache,
        ended: &(impl Fn() -> bool + Sync),
    ) {
        // A transcript nobody sees is built only while the watch needs it.
        if self.sink.is_none() && !self.watch.as_ref().is_some_and(|watch| (watch.listens)()) {
            return;
        }
        let (finished, start) =
            cache.decoded_prefix(segmenter, heard, |range| recording.worth_decoding(range));
        let moved = start != self.unfinished.start;
        if moved {
            // Finished windows now cover what was decoded here before; decode
            // what follows them right away, so no words go missing meanwhile.
            self.unfinished = start..start;
            self.unfinished_text.clear();
        }
        let new_speech = recording.may_hold_speech(&(self.unfinished.end..heard));
        let ready = !self.at_pauses
            || moved
            || self.last_decode.elapsed() >= PAUSE_WAIT_LIMIT
            || !recording.may_hold_speech(&(heard.saturating_sub(PAUSE_SAMPLES)..heard));
        if new_speech && ready {
            let Some(audio) = recording.copy(start..heard) else {
                return;
            };
            let started = Instant::now();
            let plan = cache.plan();
            match asr.transcribe_unfinished(plan, start..heard, audio, vocabulary, ended) {
                Ok(text) => {
                    self.unfinished = start..heard;
                    self.unfinished_text = text;
                }
                Err(error) => {
                    log::debug!("Live transcript update skipped: {error:#}");
                    return;
                }
            }
            self.last_decode = Instant::now();
            if !self.at_pauses && started.elapsed() > SLOW_DECODE {
                log::info!(
                    "Live transcript waits for pauses: an update took {:?}",
                    started.elapsed()
                );
                self.at_pauses = true;
            }
        }
        let text = [finished.as_str(), self.unfinished_text.as_str()]
            .into_iter()
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        if text.is_empty() || ended() {
            // Text that drops back to nothing keeps the words already shown.
            return;
        }
        // Only text that covers all the speech so far may end with the Stop
        // Phrase: speech not decoded yet may go on after it.
        let covers_speech = self.unfinished.end == heard
            || !recording.may_hold_speech(&(self.unfinished.end..heard));
        // The watch reads only while it listens, so words said in a held
        // press never count toward the phrase.
        if let Some(watch) = self
            .watch
            .as_mut()
            .filter(|watch| covers_speech && (watch.listens)())
        {
            (watch.read)(&text);
        }
        // An identical re-decode is evidence of stability. Polls with no
        // new decode must not advance the in-field draft.
        if text != self.shown || (new_speech && ready) || moved {
            if let Some(sink) = &self.sink {
                sink(&settle(&self.shown, &text));
            }
            self.shown = text;
        }
    }
}

/// Splits `text` after the leading words it shares with `before`, which held
/// across an update; the model may still revise the rest. Text without spaces
/// (Chinese, Japanese, Thai) is compared character by character instead.
fn settle(before: &str, text: &str) -> LiveTranscript {
    let split = if text.contains(char::is_whitespace) {
        let mut previous = before.split_whitespace();
        let mut at = 0;
        let mut split = text.len();
        for word in text.split_whitespace() {
            at += text[at..].find(word).unwrap_or(0);
            if previous.next() != Some(word) {
                split = at;
                break;
            }
            at += word.len();
        }
        split
    } else {
        text.chars()
            .zip(before.chars())
            .take_while(|(character, previous)| character == previous)
            .map(|(character, _)| character.len_utf8())
            .sum()
    };
    let (settled, tentative) = text.split_at(split);
    LiveTranscript {
        settled: settled.into(),
        tentative: tentative.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Waits up to five seconds for `done`.
    fn soon(done: impl Fn() -> bool) -> bool {
        let started = Instant::now();
        while !done() {
            if started.elapsed() > Duration::from_secs(5) {
                return false;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        true
    }

    #[test]
    fn a_dictation_started_before_the_server_answered_gets_its_plan_later() {
        use std::sync::atomic::AtomicBool;
        let link = Arc::new(crate::talkmate_server::tests::link_to(None));
        let asr = Arc::new(TalkMateAsr::new(link));
        let start = |plan: Option<Plan>, ready: &Arc<AtomicBool>| {
            let recording = Arc::new(LiveRecording::default());
            // Quiet audio heard before the plan is known.
            recording.push_for_test(&vec![0.0; ASR_SAMPLE_RATE as usize], false);
            let ready = Arc::clone(ready);
            LiveTranscription::start(
                Arc::clone(&asr),
                recording,
                plan,
                Vec::new(),
                || false,
                move |_: Option<&SpeechModel>| ready.load(Ordering::SeqCst),
                None,
                None,
                None,
            )
        };

        // Known at the start: the plan is there at once.
        let not_ready = Arc::new(AtomicBool::new(false));
        let live = start(Some(asr.plan()), &not_ready);
        assert_eq!(live.cache().map(SegmentCache::plan), Some(&asr.plan()));
        live.stop();

        // Not known yet: no plan, so a release meanwhile decodes it whole.
        let ready = Arc::new(AtomicBool::new(false));
        let live = start(None, &ready);
        std::thread::sleep(POLL_INTERVAL + Duration::from_millis(200));
        assert!(live.cache().is_none());
        // The server answered with the model loaded: the plan in use.
        ready.store(true, Ordering::SeqCst);
        assert!(soon(|| live.cache().is_some()));
        assert_eq!(live.cache().map(SegmentCache::plan), Some(&asr.plan()));
        live.stop();

        // Stopped before the server answered: there is never a plan.
        let live = start(None, &not_ready);
        live.stop();
        std::thread::sleep(POLL_INTERVAL + Duration::from_millis(200));
        not_ready.store(true, Ordering::SeqCst);
        std::thread::sleep(POLL_INTERVAL + Duration::from_millis(200));
        assert!(live.cache().is_none());
    }

    /// Dictates 45 seconds of speech to a server that gives `answers`, with
    /// the requests it gets.
    fn dictate_to(
        answers: impl Iterator<Item = (&'static str, String)> + Send + 'static,
    ) -> (
        Arc<TalkMateAsr>,
        Vec<f32>,
        Arc<LiveTranscription>,
        std::sync::mpsc::Receiver<String>,
    ) {
        use crate::talkmate_server::{
            tests::{link_to, recording_answers},
            Connection,
        };
        let (port, requests) = recording_answers(answers);
        let link = link_to(Some(Connection {
            address: format!("http://127.0.0.1:{port}"),
            key: None,
            pin: None,
        }));
        let asr = Arc::new(TalkMateAsr::new(Arc::new(link)));
        // A pause every eight seconds.
        let audio: Vec<f32> = (0..45 * ASR_SAMPLE_RATE as usize)
            .map(|i| match i % (8 * ASR_SAMPLE_RATE as usize) {
                0..4_000 => 0.0,
                _ => (i as f32 * 0.05).sin() * 0.3,
            })
            .collect();
        let recording = Arc::new(LiveRecording::default());
        recording.push_for_test(&audio, true);
        let live = LiveTranscription::start(
            Arc::clone(&asr),
            recording,
            Some(asr.plan()),
            Vec::new(),
            || false,
            |_: Option<&SpeechModel>| true,
            None,
            None,
            None,
        );
        (asr, audio, live, requests)
    }

    fn failure(problem: &str) -> (&'static str, String) {
        let body = serde_json::json!({ "error": { "problem": problem, "message": "no" } });
        ("500 Internal Server Error", body.to_string())
    }

    fn segmenter_of(asr: &TalkMateAsr, audio: &[f32]) -> Segmenter {
        let mut segmenter = asr.segmenter(&asr.plan().model);
        segmenter.push(audio);
        segmenter
    }

    #[test]
    fn one_failed_window_is_tried_again_and_the_rest_follow_in_order() {
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot"];
        let answer = |word: &str| {
            let transcript = transcribe_cpp::Transcript {
                text: word.into(),
                ..Default::default()
            };
            ("200 OK", serde_json::to_string(&transcript).unwrap())
        };
        let answers: Vec<_> = [answer(words[0]), failure("upstream")]
            .into_iter()
            .chain(words[1..].iter().map(|word| answer(word)))
            .collect();
        let (asr, audio, live, requests) = dictate_to(answers.into_iter());
        let finished = segmenter_of(&asr, &audio)
            .segments(audio.len(), false)
            .len();
        assert!(finished >= 3);
        assert!(soon(
            || live.cache().unwrap().decoded_window_count() == finished
        ));
        live.stop();
        assert_eq!(requests.try_iter().count(), finished + 1);

        // Release decodes only the last window, and has each word once.
        let text = asr
            .transcribe_with_cache(
                &audio,
                &crate::audio_toolkit::audio::SpeechRanges::UNKNOWN,
                &[],
                live.cache(),
                None,
                || false,
            )
            .unwrap();
        assert_eq!(requests.try_iter().count(), 1);
        assert_eq!(text.to_lowercase(), words[..=finished].join(" "));
    }

    #[test]
    fn stopping_ends_another_try_at_a_server_that_failed() {
        // After its failure the server never answers.
        let (hold, held) = std::sync::mpsc::channel::<()>();
        let mut answers = vec![failure("upstream")].into_iter();
        let (asr, audio, live, _requests) = dictate_to(std::iter::from_fn(move || {
            answers.next().or_else(|| {
                let _ = held.recv();
                None
            })
        }));
        let window = segmenter_of(&asr, &audio)
            .segments(audio.len(), false)
            .remove(0);
        // Whether the release path would wait for the worker's decode.
        let waits = || {
            let started = Instant::now();
            let mut reached = false;
            let _ = live.cache().unwrap().get_or_decode(
                &window,
                &|| started.elapsed() > Duration::from_millis(100),
                || {
                    reached = true;
                    anyhow::bail!("not decoded here")
                },
            );
            !reached
        };
        // Let the first failure pass, then catch the next try.
        std::thread::sleep(POLL_INTERVAL + RETRY_DELAY / 2);
        assert!(soon(waits));
        live.stop();
        std::thread::sleep(Duration::from_millis(200));
        assert!(!waits());
        drop(hold);
    }

    #[test]
    fn a_model_that_is_gone_is_not_asked_for_again() {
        let (_asr, _audio, live, requests) =
            dictate_to(std::iter::repeat_with(|| failure("not_installed")));
        assert!(requests.recv_timeout(Duration::from_secs(5)).is_ok());
        assert!(requests
            .recv_timeout(RETRY_DELAY + 3 * POLL_INTERVAL)
            .is_err());
        live.stop();
    }

    #[test]
    fn words_settle_once_an_update_keeps_them() {
        assert_eq!(
            settle("", "Hey Sam"),
            LiveTranscript {
                settled: String::new(),
                tentative: "Hey Sam".into(),
            }
        );
        // "Sam" gained a comma, so it is revised and tentative again.
        assert_eq!(
            settle("Hey Sam can", "Hey Sam, can we"),
            LiveTranscript {
                settled: "Hey ".into(),
                tentative: "Sam, can we".into(),
            }
        );
        assert_eq!(
            settle("Hey Sam, can", "Hey Sam, can we"),
            LiveTranscript {
                settled: "Hey Sam, can ".into(),
                tentative: "we".into(),
            }
        );
        // Without spaces, the shared characters settle.
        assert_eq!(
            settle("我们明天", "我们明天见面"),
            LiveTranscript {
                settled: "我们明天".into(),
                tentative: "见面".into(),
            }
        );
    }

    #[test]
    fn settled_words_never_wait_and_only_the_newest_are_used() {
        use std::sync::{mpsc, Mutex};
        let (release, held) = mpsc::channel::<()>();
        let used = Arc::new(Mutex::new(Vec::<String>::new()));
        let cancelled = Arc::new(AtomicBool::new(false));
        let mut sink = {
            let used = Arc::clone(&used);
            let cancelled = Arc::clone(&cancelled);
            settled_in_background(
                move |words, _| {
                    used.lock().unwrap().push(words.into());
                    // A server that does not answer until it is let go.
                    let _ = held.recv();
                },
                move || cancelled.load(Ordering::SeqCst),
            )
            .unwrap()
        };
        sink("one");
        assert!(soon(|| used.lock().unwrap().len() == 1));
        // The first is still out: these return at once and wait their turn.
        let started = Instant::now();
        sink("one two");
        sink("one two three");
        assert!(started.elapsed() < Duration::from_millis(100));
        release.send(()).unwrap();
        assert!(soon(|| used.lock().unwrap().len() == 2));
        assert_eq!(*used.lock().unwrap(), ["one", "one two three"]);
        // Cancelled: what is left is dropped.
        cancelled.store(true, Ordering::SeqCst);
        sink("one two three four");
        release.send(()).unwrap();
        drop(sink);
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(used.lock().unwrap().len(), 2);
    }
}
