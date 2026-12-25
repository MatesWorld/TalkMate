//! Personal Vocabulary: user-curated words that guide recognition, each with
//! optional misspellings that always become the word. Persisted in
//! `personal-vocabulary.json`.

use std::collections::HashSet;
use std::fmt;
use std::path::{Path, PathBuf};

use super::{json_file, new_id, now_iso8601};
use talkmate_core::recognition::MINIMUM_TERM_LENGTH;
use talkmate_core::sync::merge::{deduplicate, vocabulary_name};

const FILE_NAME: &str = "personal-vocabulary.json";

pub use talkmate_core::PersonalVocabularyEntry;

/// A fresh entry stamped with a new id and the current time.
pub(crate) fn new_entry(
    term: impl Into<String>,
    aliases: Vec<String>,
    added_from_suggestion: bool,
) -> PersonalVocabularyEntry {
    let now = now_iso8601();
    PersonalVocabularyEntry {
        id: new_id(),
        term: term.into(),
        aliases,
        added_from_suggestion,
        created_at: now.clone(),
        updated_at: now,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PersonalVocabularyValidationError {
    EmptyTerm,
    TermTooShort,
    MisspellingTooShort,
    /// A misspelling with the same letters as its own word, which only
    /// differs in capitals.
    MisspellingIsTheWord,
    /// Another entry already has this word.
    AlreadyInVocabulary(String),
    /// Another entry already corrects this misspelling to its word.
    AlreadyCorrected {
        misspelling: String,
        term: String,
    },
}

impl fmt::Display for PersonalVocabularyValidationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyTerm => write!(formatter, "Vocabulary term cannot be empty."),
            Self::TermTooShort => write!(
                formatter,
                "Terms need at least {MINIMUM_TERM_LENGTH} characters to guide recognition."
            ),
            Self::MisspellingTooShort => write!(
                formatter,
                "Misspellings need at least {MINIMUM_TERM_LENGTH} characters."
            ),
            Self::MisspellingIsTheWord => write!(
                formatter,
                "A misspelling can't be the same as the correct spelling."
            ),
            Self::AlreadyInVocabulary(term) => {
                write!(formatter, "“{term}” is already in your vocabulary.")
            }
            Self::AlreadyCorrected { misspelling, term } => {
                write!(formatter, "“{misspelling}” already corrects to {term}.")
            }
        }
    }
}

impl std::error::Error for PersonalVocabularyValidationError {}

/// Misspellings are lowercased, de-duplicated, and never allowed to repeat
/// the term itself, which would correct nothing. Too-short ones are dropped.
pub fn normalized_aliases(aliases: &[String], term: &str) -> Vec<String> {
    let mut seen: HashSet<String> = HashSet::from([term.to_lowercase()]);
    aliases
        .iter()
        .filter_map(|alias| {
            let normalized = collapse_whitespace(alias).to_lowercase();
            (!normalized.is_empty()
                && normalized.chars().count() >= MINIMUM_TERM_LENGTH
                && seen.insert(normalized.clone()))
            .then_some(normalized)
        })
        .collect()
}

/// A misspelling that was added to a saved word, for Undo.
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize, specta::Type)]
pub struct AddedMisspelling {
    /// The word's entry.
    pub id: String,
    pub misspelling: String,
    pub term: String,
}

pub struct PersonalVocabularyStore {
    entries: Vec<PersonalVocabularyEntry>,
    file_path: PathBuf,
}

impl PersonalVocabularyStore {
    /// Loads the store from `base_dir` (callers pass the Tauri app data
    /// directory).
    pub fn load(base_dir: &Path) -> Self {
        Self::load_file(base_dir.join(FILE_NAME))
    }

    /// Loads from an explicit file path. A missing or unreadable file is an
    /// empty vocabulary, never an error.
    pub fn load_file(file_path: PathBuf) -> Self {
        let mut entries: Vec<PersonalVocabularyEntry> = json_file::load_or(&file_path, Vec::new());
        entries.sort_by(|left, right| left.created_at.cmp(&right.created_at));
        Self { entries, file_path }
    }

    pub fn entries(&self) -> &[PersonalVocabularyEntry] {
        &self.entries
    }

    /// The canonical spellings alone, for the stages that never need aliases:
    /// cleanup prompts and insertion-boundary casing protection.
    pub fn terms(&self) -> Vec<String> {
        self.entries
            .iter()
            .map(|entry| entry.term.clone())
            .collect()
    }

    pub fn add(
        &mut self,
        term: &str,
        aliases: &[String],
        added_from_suggestion: bool,
    ) -> anyhow::Result<()> {
        let normalized = self.validated_term(term, None)?;
        let aliases = self.validated_aliases(aliases, &normalized, None)?;
        self.entries
            .push(new_entry(normalized, aliases, added_from_suggestion));
        self.save()
    }

    /// Save a group of spelling hints together, without making any spelling
    /// an unconditional replacement. A failed write leaves memory unchanged.
    pub fn learn(&mut self, terms: &[String]) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let mut added = Vec::new();
        for term in terms {
            if let Ok(term) = self.validated_term(term, None) {
                let entry = new_entry(term, vec![], true);
                self.entries.push(entry.clone());
                added.push(entry);
            }
        }
        if !added.is_empty() {
            if let Err(error) = self.save() {
                self.entries.retain(|e| !added.contains(e));
                return Err(error);
            }
        }
        Ok(added)
    }

    /// Never undo an edit, a manual word, or a later entry with the same name.
    pub fn undo_learning(&mut self, ids: &[String]) -> anyhow::Result<Vec<String>> {
        let mut removed = Vec::new();
        self.entries.retain(|entry| {
            if ids.contains(&entry.id)
                && entry.added_from_suggestion
                && entry.created_at == entry.updated_at
                && entry.aliases.is_empty()
            {
                removed.push(entry.clone());
                false
            } else {
                true
            }
        });
        if !removed.is_empty() {
            if let Err(error) = self.save() {
                self.entries.extend(removed);
                self.entries.sort_by(|a, b| a.created_at.cmp(&b.created_at));
                return Err(error);
            }
        }
        Ok(removed.into_iter().map(|e| e.term).collect())
    }

    /// Records another misspelling on an already-saved term, and says what it
    /// added. A no-op when the term is gone, or the form adds nothing new or
    /// belongs to another entry. A failed write leaves memory unchanged.
    pub fn add_alias(
        &mut self,
        heard_text: &str,
        term: &str,
    ) -> anyhow::Result<Option<AddedMisspelling>> {
        let heard = collapse_whitespace(heard_text).to_lowercase();
        if self.spelling_owner(&heard, None).is_some() {
            return Ok(None);
        }
        let target = term.to_lowercase();
        let Some(entry) = self
            .entries
            .iter_mut()
            .find(|entry| entry.term.to_lowercase() == target)
        else {
            return Ok(None);
        };
        let Some(misspelling) = normalized_aliases(&[heard], &entry.term).pop() else {
            return Ok(None);
        };
        let before = entry.clone();
        entry.aliases.push(misspelling.clone());
        entry.updated_at = now_iso8601();
        let added = AddedMisspelling {
            id: entry.id.clone(),
            misspelling,
            term: entry.term.clone(),
        };
        self.save_or_restore(before)?;
        Ok(Some(added))
    }

    /// Takes back a misspelling [`Self::add_alias`] added to the entry `id`,
    /// and nothing else: edits made since stay, and a word that was removed
    /// stays gone. The entry counts as changed now, so sync takes the
    /// misspelling back on the user's other devices too.
    pub fn undo_alias(&mut self, id: &str, misspelling: &str) -> anyhow::Result<()> {
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) else {
            return Ok(());
        };
        if !entry.aliases.iter().any(|alias| alias == misspelling) {
            return Ok(());
        }
        let before = entry.clone();
        entry.aliases.retain(|alias| alias != misspelling);
        entry.updated_at = now_iso8601();
        self.save_or_restore(before)
    }

    /// Saves one changed entry; when that fails, it is `before` again.
    fn save_or_restore(&mut self, before: PersonalVocabularyEntry) -> anyhow::Result<()> {
        let saved = self.save();
        if saved.is_err() {
            if let Some(entry) = self.entries.iter_mut().find(|e| e.id == before.id) {
                *entry = before;
            }
        }
        saved
    }

    /// Rewrites the term and misspellings of the entry with `id`. The term
    /// can collide with one of its own misspellings, so the aliases are
    /// always re-normalized against it.
    pub fn update(&mut self, id: &str, term: &str, aliases: &[String]) -> anyhow::Result<()> {
        let normalized = self.validated_term(term, Some(id))?;
        let aliases = self.validated_aliases(aliases, &normalized, Some(id))?;
        let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) else {
            return Ok(());
        };
        entry.term = normalized;
        entry.aliases = aliases;
        entry.updated_at = now_iso8601();
        self.save()
    }

    pub fn remove(&mut self, id: &str) -> anyhow::Result<()> {
        let count_before = self.entries.len();
        self.entries.retain(|entry| entry.id != id);
        if self.entries.len() == count_before {
            return Ok(());
        }
        self.save()
    }

    fn validated_term(
        &self,
        term: &str,
        existing_id: Option<&str>,
    ) -> Result<String, PersonalVocabularyValidationError> {
        let normalized = collapse_whitespace(term);
        if normalized.is_empty() {
            return Err(PersonalVocabularyValidationError::EmptyTerm);
        }
        if normalized.chars().count() < MINIMUM_TERM_LENGTH {
            return Err(PersonalVocabularyValidationError::TermTooShort);
        }
        if let Some(error) = self.spelling_owner(&normalized.to_lowercase(), existing_id) {
            return Err(error);
        }
        Ok(normalized)
    }

    /// Typed misspellings, normalized like [`normalized_aliases`] but refused
    /// rather than dropped when one is too short or taken.
    fn validated_aliases(
        &self,
        aliases: &[String],
        term: &str,
        existing_id: Option<&str>,
    ) -> Result<Vec<String>, PersonalVocabularyValidationError> {
        let too_short = aliases.iter().any(|alias| {
            let count = collapse_whitespace(alias).chars().count();
            count > 0 && count < MINIMUM_TERM_LENGTH
        });
        if too_short {
            return Err(PersonalVocabularyValidationError::MisspellingTooShort);
        }
        // Dropped silently, it would save the word with no misspelling.
        let word = term.to_lowercase();
        if aliases
            .iter()
            .any(|alias| collapse_whitespace(alias).to_lowercase() == word)
        {
            return Err(PersonalVocabularyValidationError::MisspellingIsTheWord);
        }
        let aliases = normalized_aliases(aliases, term);
        match aliases
            .iter()
            .find_map(|alias| self.spelling_owner(alias, existing_id))
        {
            Some(error) => Err(error),
            None => Ok(aliases),
        }
    }

    /// Why another entry already owns the lowercased `spelling`, as its word
    /// or one of its misspellings. Each spelling leads to exactly one word.
    fn spelling_owner(
        &self,
        spelling: &str,
        existing_id: Option<&str>,
    ) -> Option<PersonalVocabularyValidationError> {
        self.entries
            .iter()
            .filter(|entry| Some(entry.id.as_str()) != existing_id)
            .find_map(|entry| {
                if entry.term.to_lowercase() == spelling {
                    Some(PersonalVocabularyValidationError::AlreadyInVocabulary(
                        entry.term.clone(),
                    ))
                } else if entry.aliases.iter().any(|alias| alias == spelling) {
                    Some(PersonalVocabularyValidationError::AlreadyCorrected {
                        misspelling: spelling.to_string(),
                        term: entry.term.clone(),
                    })
                } else {
                    None
                }
            })
    }

    /// Sync: stores other computers' entries as they are and drops the
    /// `removed` ids. A word can exist once: when an incoming entry shares
    /// its word with another one, the smaller id survives, on every computer.
    /// Returns the ids that lost, for sync to delete everywhere.
    pub fn apply_synced(
        &mut self,
        incoming: Vec<PersonalVocabularyEntry>,
        removed: &[String],
    ) -> anyhow::Result<Vec<String>> {
        self.entries.retain(|entry| !removed.contains(&entry.id));
        let merged = deduplicate(incoming, &self.entries, |entry| &entry.id, vocabulary_name);
        self.entries.retain(|entry| {
            !merged.losers.contains(&entry.id)
                && !merged.keep.iter().any(|kept| kept.id == entry.id)
        });
        self.entries.extend(merged.keep);
        self.write()?;
        Ok(merged.losers)
    }

    /// Saves the user's own change and tells sync about it.
    fn save(&mut self) -> anyhow::Result<()> {
        self.write()?;
        crate::network_sync::changed();
        Ok(())
    }

    fn write(&mut self) -> anyhow::Result<()> {
        self.entries
            .sort_by(|left, right| left.created_at.cmp(&right.created_at));
        json_file::save(&self.entries, &self.file_path)
    }
}

/// Collapses interior whitespace runs to single spaces and trims the ends.
pub(crate) fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temporary_store() -> (tempfile::TempDir, PersonalVocabularyStore) {
        let dir = tempfile::tempdir().unwrap();
        let store = PersonalVocabularyStore::load(dir.path());
        (dir, store)
    }

    fn validation_error(result: anyhow::Result<()>) -> PersonalVocabularyValidationError {
        result
            .unwrap_err()
            .downcast_ref::<PersonalVocabularyValidationError>()
            .expect("expected a validation error")
            .clone()
    }

    // Ported from StoreTests.testPersonalVocabularyTermsPersistNormalizedAndRejectCaseInsensitiveDuplicates.
    #[test]
    fn terms_persist_normalized_and_reject_case_insensitive_duplicates() {
        let (dir, mut store) = temporary_store();

        store.add("  Wispr   Flow  ", &[], false).unwrap();

        assert_eq!(store.terms(), ["Wispr Flow"]);
        assert_eq!(
            validation_error(store.add("wispr flow", &[], false)),
            PersonalVocabularyValidationError::AlreadyInVocabulary("Wispr Flow".into())
        );
        assert_eq!(
            PersonalVocabularyStore::load(dir.path()).terms(),
            ["Wispr Flow"]
        );
    }

    // Ported from StoreTests.testPersonalVocabularyRejectsTermsTooShortToGuideRecognition.
    // Recognition skips terms below MINIMUM_TERM_LENGTH, so accepting one would
    // list a term that never fires and never says why.
    #[test]
    fn rejects_terms_too_short_to_guide_recognition() {
        let (_dir, mut store) = temporary_store();

        assert_eq!(
            validation_error(store.add("AI", &[], false)),
            PersonalVocabularyValidationError::TermTooShort
        );
        // Surrounding whitespace is stripped before the length is measured.
        assert_eq!(
            validation_error(store.add("  Jo  ", &[], false)),
            PersonalVocabularyValidationError::TermTooShort
        );
        store.add("MLX", &[], false).unwrap();

        assert_eq!(store.terms(), ["MLX"]);
    }

    #[test]
    fn rejects_empty_and_whitespace_only_terms() {
        let (_dir, mut store) = temporary_store();

        assert_eq!(
            validation_error(store.add("", &[], false)),
            PersonalVocabularyValidationError::EmptyTerm
        );
        assert_eq!(
            validation_error(store.add("   \t ", &[], false)),
            PersonalVocabularyValidationError::EmptyTerm
        );
    }

    #[test]
    fn aliases_are_collapsed_lowercased_deduped_and_never_the_term() {
        let normalized = normalized_aliases(
            &[
                "  En  Vidia ".into(),
                "EN VIDIA".into(),
                "nvidia".into(), // identical to the term: dropped
                "nv".into(),     // too short: dropped
                "".into(),
            ],
            "NVIDIA",
        );

        assert_eq!(normalized, ["en vidia"]);
    }

    #[test]
    fn add_alias_updates_the_matching_term_and_ignores_unknown_terms() {
        let (dir, mut store) = temporary_store();
        store.add("NVIDIA", &[], false).unwrap();

        // Term lookup is case-insensitive; the alias is normalized on the way in.
        store.add_alias("  En  Vidia ", "nvidia").unwrap();
        assert_eq!(store.entries()[0].aliases, ["en vidia"]);

        // A form that adds nothing new, and a term that is gone, are no-ops.
        store.add_alias("EN VIDIA", "NVIDIA").unwrap();
        store.add_alias("whatever", "missing").unwrap();
        assert_eq!(store.entries()[0].aliases, ["en vidia"]);

        assert_eq!(
            PersonalVocabularyStore::load(dir.path()).entries()[0].aliases,
            ["en vidia"]
        );
    }

    #[test]
    fn undoing_a_misspelling_takes_back_only_it() {
        let (dir, mut store) = temporary_store();
        store
            .add("ServeMate", &["serve mate".into()], false)
            .unwrap();
        let before = store.entries()[0].clone();
        let added = store.add_alias("Surf  Mate", "servemate").unwrap().unwrap();
        assert_eq!(added.misspelling, "surf mate");
        assert_eq!(added.term, "ServeMate");

        store.undo_alias(&added.id, &added.misspelling).unwrap();
        let after = &PersonalVocabularyStore::load(dir.path()).entries()[0].clone();
        assert_eq!(after.aliases, before.aliases);
        // Later than the change it takes back, so sync carries it.
        assert!(after.updated_at >= before.updated_at);

        // Edited since: the edit stays.
        let added = store.add_alias("surf mate", "ServeMate").unwrap().unwrap();
        store
            .update(
                &added.id,
                "Servemate",
                &["surf mate".into(), "serf mate".into()],
            )
            .unwrap();
        store.undo_alias(&added.id, &added.misspelling).unwrap();
        assert_eq!(store.entries()[0].term, "Servemate");
        assert_eq!(store.entries()[0].aliases, ["serf mate"]);

        // Removed since, and added again by hand: nothing changes.
        store.remove(&added.id).unwrap();
        store.undo_alias(&added.id, &added.misspelling).unwrap();
        assert!(store.entries().is_empty());
        store
            .add("ServeMate", &["surf mate".into()], false)
            .unwrap();
        store.undo_alias(&added.id, &added.misspelling).unwrap();
        assert_eq!(store.entries()[0].aliases, ["surf mate"]);
    }

    #[test]
    fn a_misspelling_that_cannot_be_saved_is_not_kept_or_lost() {
        let (dir, mut store) = temporary_store();
        store.add("ServeMate", &[], false).unwrap();
        let before = store.entries().to_vec();
        // A folder in the file's place makes every write fail.
        let path = store.file_path.clone();
        store.file_path = dir.path().to_path_buf();
        assert!(store.add_alias("surf mate", "ServeMate").is_err());
        assert_eq!(store.entries(), before);

        store.file_path = path;
        let added = store.add_alias("surf mate", "ServeMate").unwrap().unwrap();
        let before = store.entries().to_vec();
        store.file_path = dir.path().to_path_buf();
        assert!(store.undo_alias(&added.id, &added.misspelling).is_err());
        assert_eq!(store.entries(), before);
    }

    #[test]
    fn update_refuses_a_word_that_is_one_of_its_own_misspellings() {
        let (_dir, mut store) = temporary_store();
        let aliases: Vec<String> = vec!["en vidia".into(), "invidia".into()];
        store.add("NVIDIA", &aliases, false).unwrap();
        let id = store.entries()[0].id.clone();

        assert_eq!(
            validation_error(store.update(&id, "  Invidia ", &aliases)),
            PersonalVocabularyValidationError::MisspellingIsTheWord
        );
        store.update(&id, "Invidia", &["en vidia".into()]).unwrap();

        assert_eq!(store.entries()[0].term, "Invidia");
        assert_eq!(store.entries()[0].aliases, ["en vidia"]);
    }

    #[test]
    fn update_rewrites_the_misspellings() {
        let (_dir, mut store) = temporary_store();
        store.add("NVIDIA", &["en vidia".into()], false).unwrap();
        let id = store.entries()[0].id.clone();

        store.update(&id, "NVIDIA", &["invidia".into()]).unwrap();

        assert_eq!(store.entries()[0].aliases, ["invidia"]);
    }

    #[test]
    fn update_rejects_collisions_with_other_entries_but_not_itself() {
        let (_dir, mut store) = temporary_store();
        store.add("TalkMate", &[], false).unwrap();
        store.add("NVIDIA", &[], false).unwrap();
        let id = store.entries()[1].id.clone();

        assert_eq!(
            validation_error(store.update(&id, "talkmate", &[])),
            PersonalVocabularyValidationError::AlreadyInVocabulary("TalkMate".into())
        );
        // Re-saving the same spelling of itself is not a duplicate.
        store.update(&id, "NVIDIA", &[]).unwrap();
    }

    #[test]
    fn each_spelling_leads_to_one_word() {
        let (_dir, mut store) = temporary_store();
        store.add("Sarah", &["sara".into()], false).unwrap();
        store.add("Serra", &[], false).unwrap();
        let sarah = store.entries()[0].id.clone();

        // A misspelling cannot be another entry's word or misspelling.
        assert_eq!(
            validation_error(store.add("Sera", &["SERRA".into()], false)),
            PersonalVocabularyValidationError::AlreadyInVocabulary("Serra".into())
        );
        assert_eq!(
            validation_error(store.add("Zara", &["sara".into()], false)),
            PersonalVocabularyValidationError::AlreadyCorrected {
                misspelling: "sara".into(),
                term: "Sarah".into(),
            }
        );
        // Nor can a word be another entry's misspelling.
        assert_eq!(
            validation_error(store.add("Sara", &[], false)),
            PersonalVocabularyValidationError::AlreadyCorrected {
                misspelling: "sara".into(),
                term: "Sarah".into(),
            }
        );
        // An entry keeps its own misspellings when it is saved again.
        store.update(&sarah, "Sarah", &["sara".into()]).unwrap();
    }

    #[test]
    fn typed_misspellings_that_are_too_short_are_refused() {
        let (_dir, mut store) = temporary_store();

        assert_eq!(
            validation_error(store.add("Sarah", &["sar".into(), " sa ".into()], false)),
            PersonalVocabularyValidationError::MisspellingTooShort
        );
        store
            .add("Sarah", &["sar".into(), " ".into()], false)
            .unwrap();

        assert_eq!(store.entries()[0].aliases, ["sar"]);
    }

    #[test]
    fn a_misspelling_cannot_be_the_word_itself() {
        let (_dir, mut store) = temporary_store();

        assert_eq!(
            validation_error(store.add("iPhone", &["iphone".into()], false)),
            PersonalVocabularyValidationError::MisspellingIsTheWord
        );
        assert!(store.entries().is_empty());
    }

    #[test]
    fn learned_misspellings_owned_by_another_entry_are_skipped() {
        let (_dir, mut store) = temporary_store();
        store.add("Sarah", &["sara".into()], false).unwrap();
        store.add("Serra", &[], false).unwrap();
        store.add("Sera", &[], false).unwrap();

        store.add_alias("Sara", "Sera").unwrap();
        store.add_alias("serra", "Sera").unwrap();

        assert!(store.entries()[2].aliases.is_empty());
    }

    #[test]
    fn remove_deletes_by_id_and_persists() {
        let (dir, mut store) = temporary_store();
        store.add("TalkMate", &[], false).unwrap();
        store.add("NVIDIA", &[], false).unwrap();
        let id = store.entries()[0].id.clone();

        store.remove(&id).unwrap();
        store.remove("no-such-id").unwrap();

        assert_eq!(
            PersonalVocabularyStore::load(dir.path()).terms(),
            ["NVIDIA"]
        );
    }

    #[test]
    fn decodes_legacy_entries_without_aliases_or_suggestion_flag() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(FILE_NAME);
        std::fs::write(
            &path,
            r#"[
              {
                "createdAt": "2024-01-01T00:00:00.000Z",
                "id": "legacy-1",
                "term": "NVIDIA",
                "updatedAt": "2024-01-01T00:00:00.000Z"
              }
            ]"#,
        )
        .unwrap();

        let store = PersonalVocabularyStore::load(dir.path());

        assert_eq!(store.entries().len(), 1);
        assert_eq!(store.entries()[0].term, "NVIDIA");
        assert!(store.entries()[0].aliases.is_empty());
        assert!(!store.entries()[0].added_from_suggestion);
    }

    #[test]
    fn saves_camel_case_keys_sorted_and_entries_ordered_by_created_at() {
        let (dir, mut store) = temporary_store();
        store.add("TalkMate", &["talk mate".into()], true).unwrap();
        store.add("NVIDIA", &[], false).unwrap();

        let written = std::fs::read_to_string(dir.path().join(FILE_NAME)).unwrap();
        for (earlier, later) in [
            ("\"addedFromSuggestion\"", "\"aliases\""),
            ("\"aliases\"", "\"createdAt\""),
            ("\"createdAt\"", "\"id\""),
            ("\"id\"", "\"term\""),
            ("\"term\"", "\"updatedAt\""),
        ] {
            assert!(
                written.find(earlier).unwrap() < written.find(later).unwrap(),
                "{earlier} must precede {later}"
            );
        }
        // Insertion order survives the created_at sort (stable, fixed-width stamps).
        assert_eq!(
            PersonalVocabularyStore::load(dir.path()).terms(),
            ["TalkMate", "NVIDIA"]
        );
    }
}
