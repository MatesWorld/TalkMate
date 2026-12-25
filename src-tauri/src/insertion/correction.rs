use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};

use super::{FocusedInsertionService, FocusedInsertionSnapshot, TextInsertionFormatter};
use crate::asr::DictationLanguage;
use crate::managers::audio::AudioRecordingManager;
use crate::settings::get_settings;
use crate::stores::{AddedMisspelling, TalkMateStores};
use crate::talkmate_server::{ServerCleanupTarget, ServerLink};
use talkmate_core::vocabulary::learning;
use talkmate_core::vocabulary::screen::private_field;

const ANCHOR_RETRIES: usize = 40;
const ANCHOR_INTERVAL: Duration = Duration::from_millis(50);
const FALLBACK_POLL_INTERVAL: Duration = Duration::from_millis(250);
const SETTLE_DELAY: Duration = Duration::from_secs(3);
const OBSERVATION_WINDOW: Duration = Duration::from_secs(30);

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LearnedWord {
    id: String,
    term: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Suggestions {
    learned: Vec<LearnedWord>,
    /// Added to words already saved. Each has its own Undo.
    misspellings: Vec<AddedMisspelling>,
    suggestions: Vec<CorrectionSuggestion>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CorrectionSuggestion {
    pub heard_text: String,
    pub term: String,
    pub kind: CorrectionSuggestionKind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum CorrectionSuggestionKind {
    NewTerm,
    NewAlias,
}

struct Observation {
    inserted_text: String,
    last_value: Vec<u16>,
    inserted_start: usize,
    inserted_len: usize,
    region_starts_sentence: bool,
    pending_since: Option<Instant>,
}

/// Watches only the verified field that received a paste. The platform adapter
/// refuses secure fields and values over 20,000 characters.
/// Each observation evaluates at most once, after edits settle or observation
/// ends, so multiple edits to one dictation cannot inflate its correction count.
#[allow(clippy::too_many_arguments)]
pub fn observe_after_paste(
    app: AppHandle,
    snapshot: FocusedInsertionSnapshot,
    inserted_text: String,
    shown: Vec<String>,
    destination: Option<talkmate_core::styling::Destination>,
    review_target: Option<ServerCleanupTarget>,
    languages: Vec<DictationLanguage>,
    generation: u64,
) {
    if inserted_text.is_empty()
        || snapshot.secure
        || snapshot.unverified
        || snapshot
            .context
            .as_ref()
            .is_some_and(|field| private_field(&field.text_before_cursor, &field.text_after_cursor))
    {
        return;
    }
    std::thread::spawn(move || {
        let audio = app.state::<Arc<AudioRecordingManager>>();
        let current = || !audio.was_cancelled_since(generation);
        let finish = |observation: &Observation| {
            if current() {
                emit_suggestions(
                    &app,
                    observation,
                    &shown,
                    review_target.as_ref(),
                    &languages,
                    generation,
                );
            }
        };
        let service = app.state::<Arc<FocusedInsertionService>>();
        // Reuse the start destination only for the same field. If the paste
        // moved, resolve its privacy policy here, off the insertion path.
        let destination = destination.or_else(|| {
            service
                .capture(true)
                .ok()
                .flatten()
                .filter(|s| {
                    !s.secure && !s.unverified && s.target_identifier == snapshot.target_identifier
                })
                .and_then(|s| s.destination)
        });
        if !super::window_text::context_allowed(destination.as_ref()) {
            return;
        }
        let inserted = inserted_text.encode_utf16().collect::<Vec<_>>();
        let mut observation = None;
        for _ in 0..ANCHOR_RETRIES {
            if !current() {
                return;
            }
            let Ok(Some(field)) = service.observation_value(&snapshot) else {
                std::thread::sleep(ANCHOR_INTERVAL);
                continue;
            };
            if field.selection_length != 0 || field.selection_location < inserted.len() {
                std::thread::sleep(ANCHOR_INTERVAL);
                continue;
            }
            let value = field.value.encode_utf16().collect::<Vec<_>>();
            let start = field.selection_location - inserted.len();
            if value.get(start..field.selection_location) == Some(inserted.as_slice()) {
                observation = Some(Observation {
                    inserted_text: inserted_text.clone(),
                    last_value: value,
                    inserted_start: start,
                    inserted_len: inserted.len(),
                    region_starts_sentence: snapshot.context.as_ref().is_none_or(|context| {
                        TextInsertionFormatter::is_clearly_sentence_start(
                            &context.text_before_cursor,
                        )
                    }),
                    pending_since: None,
                });
                break;
            }
            std::thread::sleep(ANCHOR_INTERVAL);
        }
        let Some(mut observation) = observation else {
            return;
        };

        let deadline = Instant::now() + OBSERVATION_WINDOW;
        while current() && Instant::now() < deadline {
            let until_deadline = deadline.saturating_duration_since(Instant::now());
            let wait = observation.pending_since.map_or(until_deadline, |changed| {
                SETTLE_DELAY
                    .saturating_sub(changed.elapsed())
                    .min(until_deadline)
            });
            let should_read = match service.wait_for_observation_change(&snapshot, wait) {
                Ok(changed) => changed,
                Err(_) => {
                    // Some controls do not publish accessibility value events.
                    // Keep correction learning available through a portable,
                    // bounded fallback instead of disabling it for those apps.
                    std::thread::sleep(FALLBACK_POLL_INTERVAL.min(wait));
                    true
                }
            };
            if should_read {
                let field = match service.observation_value(&snapshot) {
                    Ok(Some(field)) => field,
                    _ if observation.pending_since.is_some() => {
                        finish(&observation);
                        return;
                    }
                    _ => break,
                };
                let next = field.value.encode_utf16().collect::<Vec<_>>();
                // Sending a message can clear the field before edits settle.
                // Use the last observed correction and stop before the next message.
                if next.is_empty() {
                    if observation.pending_since.is_some() {
                        finish(&observation);
                    }
                    return;
                }
                if next != observation.last_value && !apply_change(&mut observation, next) {
                    return;
                }
            }
            if observation
                .pending_since
                .is_some_and(|changed| changed.elapsed() >= SETTLE_DELAY)
            {
                finish(&observation);
                return;
            }
        }
        if observation.pending_since.is_some() {
            finish(&observation);
        }
    });
}

fn apply_change(observation: &mut Observation, next: Vec<u16>) -> bool {
    let change = changed_range(&observation.last_value, &next);
    let inserted_end = observation.inserted_start + observation.inserted_len;
    let delta = change.new_len as isize - change.old_len as isize;

    if change.old_end <= observation.inserted_start && change.old_start < observation.inserted_start
    {
        observation.inserted_start = observation.inserted_start.saturating_add_signed(delta);
    } else if change.old_start >= observation.inserted_start
        && change.old_end <= inserted_end
        && (change.old_start < inserted_end || change.old_len == 0)
    {
        observation.inserted_len = observation.inserted_len.saturating_add_signed(delta);
        observation.pending_since = Some(Instant::now());
    } else if change.old_start >= inserted_end {
        // Changes after the insertion cannot be a correction, but they become
        // the baseline for the next focused-field event.
    } else {
        return false;
    }
    observation.last_value = next;
    true
}

struct ChangedRange {
    old_start: usize,
    old_end: usize,
    old_len: usize,
    new_len: usize,
}

fn changed_range(before: &[u16], after: &[u16]) -> ChangedRange {
    let prefix = before
        .iter()
        .zip(after)
        .take_while(|(left, right)| left == right)
        .count();
    let suffix = before[prefix..]
        .iter()
        .rev()
        .zip(after[prefix..].iter().rev())
        .take_while(|(left, right)| left == right)
        .count();
    ChangedRange {
        old_start: prefix,
        old_end: before.len() - suffix,
        old_len: before.len() - prefix - suffix,
        new_len: after.len() - prefix - suffix,
    }
}

fn emit_suggestions(
    app: &AppHandle,
    observation: &Observation,
    shown: &[String],
    target: Option<&ServerCleanupTarget>,
    languages: &[DictationLanguage],
    generation: u64,
) {
    let end = observation.inserted_start + observation.inserted_len;
    let Some(region) = observation.last_value.get(observation.inserted_start..end) else {
        return;
    };
    let settings = get_settings(app);
    if !settings.learn_vocabulary {
        return;
    }
    let stores = app.state::<Arc<TalkMateStores>>();
    let mut batch = learning::candidates(
        &observation.inserted_text,
        &String::from_utf16_lossy(region),
        observation.region_starts_sentence,
        if settings.screen_vocabulary {
            shown
        } else {
            &[]
        },
        &stores.vocabulary_entries(),
        &stores.voice_shortcuts(),
    );
    stores.filter_declined_corrections(&mut batch);
    if batch.is_empty() {
        return;
    }
    let terms = learning::review_terms(&batch);
    // This observer already has its own thread. Never delay insertion or
    // run the chat instructions against a dictation-only completion model.
    let link = app.state::<Arc<ServerLink>>();
    let reply = target
        .filter(|_| !terms.is_empty())
        .and_then(|target| tauri::async_runtime::block_on(link.review_vocabulary(target, &terms)));
    let approved = reply
        .as_deref()
        .and_then(|text| learning::reviewed(&terms, text));
    let audio = app.state::<Arc<AudioRecordingManager>>();
    let settings = get_settings(app);
    if audio.was_cancelled_since(generation)
        || !settings.learn_vocabulary
        || (!shown.is_empty() && !settings.screen_vocabulary)
        || (reply.is_some() && link.cleanup_target().as_ref() != target)
    {
        return;
    }
    let decisions = batch
        .iter()
        .filter_map(|candidate| {
            let correction = &candidate.correction;
            let decision = candidate.decision(
                approved
                    .as_ref()
                    .map(|words| words.contains(correction.term.as_str())),
            );
            (decision != learning::Decision::Skip)
                .then(|| (correction.clone(), candidate.kind, decision))
        })
        .collect::<Vec<_>>();
    if decisions.is_empty() {
        return;
    }
    let pending = PendingLearning {
        generation,
        decisions,
        languages: languages.to_vec(),
        used_screen: !shown.is_empty(),
    };
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let state = crate::overlay::overlay_hydration();
        if !pending.current(&handle) {
            return;
        }
        if state.visible && !state.bar && !state.parked {
            *PENDING.lock().unwrap_or_else(|e| e.into_inner()) = Some(pending);
        } else {
            pending.present(&handle);
        }
    });
}

// At most one observation completes per dictation. A newer dictation
// invalidates the previous generation. Only keep the proposed spellings
// while another card has the overlay, never the field or dictated sentence.
static PENDING: Mutex<Option<PendingLearning>> = Mutex::new(None);

struct PendingLearning {
    generation: u64,
    decisions: Vec<learning::ProposedCorrection>,
    /// What the dictation could be in; empty means any language.
    languages: Vec<DictationLanguage>,
    used_screen: bool,
}

/// Called on the main thread as the previous presentation finishes.
pub(crate) fn present_pending(app: &AppHandle) -> bool {
    let pending = PENDING.lock().unwrap_or_else(|e| e.into_inner()).take();
    pending.is_some_and(|batch| batch.current(app) && batch.present(app))
}

impl PendingLearning {
    fn current(&self, app: &AppHandle) -> bool {
        let settings = get_settings(app);
        settings.learn_vocabulary
            && (!self.used_screen || settings.screen_vocabulary)
            && !app
                .state::<Arc<AudioRecordingManager>>()
                .was_cancelled_since(self.generation)
            && app.get_webview_window("recording_overlay").is_some()
    }

    fn present(self, handle: &AppHandle) -> bool {
        let stores = handle.state::<Arc<TalkMateStores>>();
        let outcome = apply_decisions(&stores, self.decisions, &self.languages);
        if !outcome.learned.is_empty() || !outcome.misspellings.is_empty() {
            let _ = handle.emit("vocabulary-changed", ());
        }
        if outcome == Suggestions::default() {
            return false;
        }
        crate::overlay::show_overlay_presentation(handle, "vocabulary_suggestion");
        let _ = handle.emit_to("recording_overlay", "vocabulary-suggestion", outcome);
        true
    }
}

/// Saves what is learned without asking, and returns it with what is left to
/// ask about. A misspelling of a saved word is added once it was corrected
/// often enough, unless it is, or could be, an everyday word itself.
fn apply_decisions(
    stores: &TalkMateStores,
    decisions: Vec<learning::ProposedCorrection>,
    languages: &[DictationLanguage],
) -> Suggestions {
    let only_in_english = languages == [DictationLanguage::En];
    let vocabulary = stores.vocabulary_entries();
    let shortcuts = stores.voice_shortcuts();
    let mut save = Vec::new();
    let mut outcome = Suggestions::default();
    let valid = decisions.into_iter().filter(|(correction, kind, _)| {
        learning::learnable(correction, &vocabulary, &shortcuts) == Some(*kind)
    });
    for (correction, kind, decision) in stores.due_corrections(valid) {
        let kind = match kind {
            learning::LearnedKind::NewTerm if decision == learning::Decision::Learn => {
                save.push(correction.term);
                continue;
            }
            learning::LearnedKind::NewAlias
                if !learning::needs_confirmation(&correction.heard_text, only_in_english) =>
            {
                match stores.learn_misspelling(&correction.heard_text, &correction.term) {
                    Ok(added) => outcome.misspellings.extend(added),
                    Err(_) => log::warn!("Could not save a learned misspelling"),
                }
                continue;
            }
            learning::LearnedKind::NewTerm => CorrectionSuggestionKind::NewTerm,
            learning::LearnedKind::NewAlias => CorrectionSuggestionKind::NewAlias,
        };
        outcome.suggestions.push(CorrectionSuggestion {
            heard_text: correction.heard_text,
            term: correction.term,
            kind,
        });
    }
    outcome.learned = stores
        .learn_vocabulary(&save)
        .unwrap_or_else(|_| {
            log::warn!("Could not save learned vocabulary");
            vec![]
        })
        .into_iter()
        .map(|entry| LearnedWord {
            id: entry.id,
            term: entry.term,
        })
        .collect();
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What one dictation, corrected from `before` to `after`, leads to.
    fn corrected(stores: &TalkMateStores, before: &str, after: &str) -> Suggestions {
        corrected_in(&[DictationLanguage::En], stores, before, after)
    }

    fn corrected_in(
        languages: &[DictationLanguage],
        stores: &TalkMateStores,
        before: &str,
        after: &str,
    ) -> Suggestions {
        let mut batch = learning::candidates(
            before,
            after,
            false,
            &[],
            &stores.vocabulary_entries(),
            &stores.voice_shortcuts(),
        );
        stores.filter_declined_corrections(&mut batch);
        let decisions = batch
            .into_iter()
            .map(|c| (c.correction.clone(), c.kind, c.decision(None)))
            .collect();
        apply_decisions(stores, decisions, languages)
    }

    #[test]
    fn a_repeated_misspelling_is_added_and_undo_takes_back_only_it() {
        let dir = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(dir.path());
        stores
            .add_vocabulary("ServeMate", &["serve mate".into()], false)
            .unwrap();
        let fix = || corrected(&stores, "open surf mate now", "open ServeMate now");
        assert_eq!(fix(), Suggestions::default());

        let outcome = fix();
        assert!(outcome.learned.is_empty() && outcome.suggestions.is_empty());
        let [added] = outcome.misspellings.as_slice() else {
            panic!("{outcome:?}");
        };
        assert_eq!(added.misspelling, "surf mate");
        assert_eq!(
            stores.vocabulary_entries()[0].aliases,
            ["serve mate", "surf mate"]
        );
        // Once saved, it is not offered again.
        assert_eq!(fix(), Suggestions::default());

        stores.undo_misspelling(added).unwrap();
        assert_eq!(stores.vocabulary_entries()[0].aliases, ["serve mate"]);
        // Correcting it again does not bring it straight back, also after a
        // restart.
        assert_eq!(fix(), Suggestions::default());
        let stores = TalkMateStores::load(dir.path());
        for _ in 0..3 {
            corrected(&stores, "open surf mate now", "open ServeMate now");
        }
        assert_eq!(stores.vocabulary_entries()[0].aliases, ["serve mate"]);
    }

    #[test]
    fn an_everyday_word_still_asks() {
        let dir = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(dir.path());
        stores.add_vocabulary("Priya", &[], false).unwrap();
        let fix = || corrected(&stores, "ask price about it", "ask Priya about it");
        assert_eq!(fix(), Suggestions::default());

        let outcome = fix();
        assert!(outcome.misspellings.is_empty());
        assert_eq!(outcome.suggestions.len(), 1);
        assert_eq!(outcome.suggestions[0].heard_text, "price");
        assert_eq!(
            outcome.suggestions[0].kind,
            CorrectionSuggestionKind::NewAlias
        );
        assert!(stores.vocabulary_entries()[0].aliases.is_empty());
    }

    #[test]
    fn a_single_word_is_added_unasked_only_when_all_dictation_is_in_english() {
        use DictationLanguage::{De, En};
        // The languages, what was heard for which word, and whether it asks.
        let cases: [(&[DictationLanguage], &str, &str, bool); 7] = [
            (&[En], "servmate", "ServeMate", false),
            (&[De], "servmate", "ServeMate", true),
            (&[De], "Preis", "Priya", true),
            (&[En, De], "Preis", "Priya", true),
            (&[], "Preis", "Priya", true),
            (&[De], "surf mate", "ServeMate", false),
            (&[], "surf mate", "ServeMate", false),
        ];
        for (languages, heard, term, asks) in cases {
            let dir = tempfile::tempdir().unwrap();
            let stores = TalkMateStores::load(dir.path());
            stores.add_vocabulary(term, &[], false).unwrap();
            let before = format!("open {heard} now");
            let after = format!("open {term} now");
            corrected_in(languages, &stores, &before, &after);
            let outcome = corrected_in(languages, &stores, &before, &after);
            let case = format!("{languages:?} {heard}: {outcome:?}");
            assert_eq!(outcome.suggestions.len(), usize::from(asks), "{case}");
            assert_eq!(outcome.misspellings.len(), usize::from(!asks), "{case}");
        }
    }

    #[test]
    fn tracks_an_edit_inside_the_inserted_range() {
        let before = "Before Rhea after".encode_utf16().collect::<Vec<_>>();
        let mut observation = Observation {
            inserted_text: "Rhea".into(),
            last_value: before,
            inserted_start: 7,
            inserted_len: 4,
            region_starts_sentence: false,
            pending_since: None,
        };
        let after = "Before Rheaa after".encode_utf16().collect();
        assert!(apply_change(&mut observation, after));
        assert_eq!(observation.inserted_len, 5);
        assert!(observation.pending_since.is_some());
    }
}
