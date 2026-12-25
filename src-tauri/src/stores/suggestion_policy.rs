use std::path::{Path, PathBuf};

pub use talkmate_core::vocabulary::learning::SuggestionOutcome;
use talkmate_core::vocabulary::learning::{Decision, ProposedCorrection, SuggestionPolicy};

const FILE_NAME: &str = "vocabulary-suggestions.json";

/// The shared rule for when a dictation correction becomes a Personal
/// Vocabulary suggestion (`talkmate_core::vocabulary::learning`), saved in the
/// app's data folder after each change.
pub struct VocabularySuggestionPolicy {
    policy: SuggestionPolicy,
    file_path: PathBuf,
}

impl VocabularySuggestionPolicy {
    pub fn load(base_dir: &Path) -> Self {
        let file_path = base_dir.join(FILE_NAME);
        let policy = super::json_file::load_or(&file_path, SuggestionPolicy::default());
        Self { policy, file_path }
    }

    pub fn filter_declined(
        &mut self,
        batch: &mut Vec<talkmate_core::vocabulary::learning::Candidate>,
    ) {
        let now = chrono::Utc::now().timestamp_millis();
        self.policy.prune(now);
        batch.retain(|c| {
            self.policy
                .eligible(&c.correction.heard_text, &c.correction.term, now)
        });
    }

    /// Count the batch only when it can be presented. Save once per paste.
    pub fn due(
        &mut self,
        candidates: impl Iterator<Item = ProposedCorrection>,
    ) -> Vec<ProposedCorrection> {
        let now = chrono::Utc::now().timestamp_millis();
        let due = candidates
            .filter(|(fix, _, decision)| {
                self.policy.consider_at(
                    &fix.heard_text,
                    &fix.term,
                    now,
                    *decision != Decision::WaitForRepeat,
                )
            })
            .collect();
        self.save();
        due
    }

    pub fn decline_terms(&mut self, terms: &[String]) {
        for term in terms {
            self.policy
                .decline_term(term, chrono::Utc::now().timestamp_millis());
        }
        self.save();
    }

    pub fn undo_pair(&mut self, heard_text: &str, term: &str) {
        self.policy
            .undo_pair(heard_text, term, chrono::Utc::now().timestamp_millis());
        self.save();
    }

    pub fn record(&mut self, heard_text: &str, term: &str, outcome: SuggestionOutcome) {
        self.policy.record_at(
            heard_text,
            term,
            outcome,
            chrono::Utc::now().timestamp_millis(),
        );
        self.save();
    }

    fn save(&self) {
        if let Err(error) = super::json_file::save(&self.policy, &self.file_path) {
            log::debug!("Vocabulary suggestion policy save failed: {error:#}");
        }
    }
}
