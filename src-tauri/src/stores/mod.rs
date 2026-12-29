//! Personal Vocabulary, Voice Shortcut and Clipboard list persistence: small
//! JSON list files in the app data directory, written atomically with stable
//! formatting. The file format matches the macOS app (camelCase keys, ISO-8601
//! dates) so the two implementations stay behaviour-compatible. Notes
//! (`notes.rs`) live in their own directory, one file per note, managed as
//! separate app state.

pub mod clipboard;
pub mod json_file;
pub mod notes;
pub mod shortcuts;
pub mod suggestion_policy;
pub mod vocabulary;

pub use clipboard::{ClipboardEntry, ClipboardStore};
pub use shortcuts::{VoiceShortcut, VoiceShortcutStore, VoiceShortcutValidationError};
pub use vocabulary::{
    AddedMisspelling, PersonalVocabularyEntry, PersonalVocabularyStore,
    PersonalVocabularyValidationError,
};

use std::path::Path;
use std::sync::Mutex;
use suggestion_policy::{SuggestionOutcome, VocabularySuggestionPolicy};
use talkmate_core::sync::merge::Kind;
use talkmate_core::vocabulary::learning::ProposedCorrection;

/// Process-wide access to the small JSON stores. Callers take snapshots,
/// so locks never cross recognition, cleanup, or UI work.
pub struct TalkMateStores {
    vocabulary: Mutex<PersonalVocabularyStore>,
    shortcuts: Mutex<VoiceShortcutStore>,
    suggestion_policy: Mutex<VocabularySuggestionPolicy>,
    clipboard: Mutex<ClipboardStore>,
}

impl TalkMateStores {
    pub fn load(app_data_dir: &Path) -> Self {
        Self {
            vocabulary: Mutex::new(PersonalVocabularyStore::load(app_data_dir)),
            shortcuts: Mutex::new(VoiceShortcutStore::load(app_data_dir)),
            suggestion_policy: Mutex::new(VocabularySuggestionPolicy::load(app_data_dir)),
            clipboard: Mutex::new(ClipboardStore::load(app_data_dir)),
        }
    }

    /// The Clipboard list, newest first.
    pub fn clipboard_entries(&self) -> Vec<ClipboardEntry> {
        self.clipboard
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .entries()
            .to_vec()
    }

    /// When a whole file is missing at startup, ask peers for another copy.
    pub fn missing_lists(&self, notes: &notes::NoteStore) -> Vec<Kind> {
        let mut missing = Vec::new();
        if !self
            .clipboard
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .loaded()
        {
            missing.push(Kind::Clipboard);
        }
        if self
            .shortcuts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .load
            == json_file::Load::Missing
        {
            missing.push(Kind::Shortcut);
        }
        if self
            .vocabulary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .load
            == json_file::Load::Missing
        {
            missing.push(Kind::Vocabulary);
        }
        if notes.load == json_file::Load::Missing {
            missing.push(Kind::Note);
        }
        missing
    }

    pub fn sync_vocabulary(&self) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let store = self.vocabulary.lock().unwrap_or_else(|e| e.into_inner());
        store.load.check()?;
        Ok(store.entries().to_vec())
    }

    pub fn sync_shortcuts(&self) -> anyhow::Result<Vec<VoiceShortcut>> {
        let store = self.shortcuts.lock().unwrap_or_else(|e| e.into_inner());
        store.load.check()?;
        Ok(store.shortcuts().to_vec())
    }

    pub fn latest_clipboard_text(&self) -> Option<String> {
        self.clipboard
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .entries()
            .first()
            .map(|entry| entry.text.clone())
    }

    /// Puts a copied text at the top of the Clipboard list, copied now.
    pub fn add_clipboard_text(&self, text: &str) -> anyhow::Result<()> {
        self.clipboard
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .add(text, chrono::Utc::now().timestamp_millis())?;
        crate::network_sync::changed();
        Ok(())
    }

    pub fn remove_clipboard_entry(&self, id: &str) -> anyhow::Result<()> {
        self.clipboard
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .remove(id)?;
        crate::network_sync::changed();
        Ok(())
    }

    /// Network sync: takes paired devices' Clipboard list entries. See
    /// [`ClipboardStore::apply_synced`].
    pub fn apply_synced_clipboard(
        &self,
        incoming: Vec<ClipboardEntry>,
        removed: &[String],
    ) -> anyhow::Result<talkmate_core::sync::engine::Applied> {
        self.clipboard
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .apply_synced(incoming, removed)
    }

    pub fn vocabulary_entries(&self) -> Vec<PersonalVocabularyEntry> {
        self.vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .entries()
            .to_vec()
    }

    pub fn voice_shortcuts(&self) -> Vec<VoiceShortcut> {
        self.shortcuts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .shortcuts()
            .to_vec()
    }

    pub fn add_vocabulary(
        &self,
        term: &str,
        aliases: &[String],
        added_from_suggestion: bool,
    ) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let mut store = self
            .vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.add(term, aliases, added_from_suggestion)?;
        Ok(store.entries().to_vec())
    }

    pub fn update_vocabulary(
        &self,
        id: &str,
        term: &str,
        aliases: &[String],
    ) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let mut store = self
            .vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.update(id, term, aliases)?;
        Ok(store.entries().to_vec())
    }

    pub fn add_vocabulary_alias(
        &self,
        heard_text: &str,
        term: &str,
    ) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let mut store = self
            .vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.add_alias(heard_text, term)?;
        Ok(store.entries().to_vec())
    }

    pub fn remove_vocabulary(&self, id: &str) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        let mut store = self
            .vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let term = store
            .entries()
            .iter()
            .find(|e| e.id == id)
            .map(|e| e.term.clone());
        store.remove(id)?;
        if let Some(term) = term {
            self.suggestion_policy
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .decline_terms(&[term]);
        }
        Ok(store.entries().to_vec())
    }

    pub fn learn_vocabulary(
        &self,
        terms: &[String],
    ) -> anyhow::Result<Vec<PersonalVocabularyEntry>> {
        self.vocabulary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .learn(terms)
    }

    /// Takes learned words back and says how many went. One the user edited
    /// since stays: it is theirs now.
    pub fn undo_learning(&self, ids: &[String]) -> anyhow::Result<usize> {
        let removed = self
            .vocabulary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .undo_learning(ids)?;
        if !removed.is_empty() {
            self.suggestion_policy
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .decline_terms(&removed);
        }
        Ok(removed.len())
    }

    /// Adds a misspelling the user corrected again. `None` when it adds
    /// nothing, such as when its word is gone.
    pub fn learn_misspelling(
        &self,
        heard_text: &str,
        term: &str,
    ) -> anyhow::Result<Option<AddedMisspelling>> {
        let added = self
            .vocabulary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .add_alias(heard_text, term)?;
        if added.is_some() {
            self.record_vocabulary_suggestion(heard_text, term, SuggestionOutcome::Accepted);
        }
        Ok(added)
    }

    /// Takes a learned misspelling back, and keeps it from being added again
    /// straight away.
    pub fn undo_misspelling(&self, added: &AddedMisspelling) -> anyhow::Result<()> {
        self.vocabulary
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .undo_alias(&added.id, &added.misspelling)?;
        self.suggestion_policy
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .undo_pair(&added.misspelling, &added.term);
        Ok(())
    }

    pub fn filter_declined_corrections(
        &self,
        batch: &mut Vec<talkmate_core::vocabulary::learning::Candidate>,
    ) {
        self.suggestion_policy
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .filter_declined(batch);
    }

    pub fn due_corrections(
        &self,
        candidates: impl Iterator<Item = ProposedCorrection>,
    ) -> Vec<ProposedCorrection> {
        self.suggestion_policy
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .due(candidates)
    }

    pub fn record_vocabulary_suggestion(
        &self,
        heard_text: &str,
        term: &str,
        outcome: SuggestionOutcome,
    ) {
        self.suggestion_policy
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .record(heard_text, term, outcome);
    }

    pub fn add_voice_shortcut(
        &self,
        abbreviation: &str,
        replacement: &str,
        aliases: &[String],
        typed_version: Option<&str>,
    ) -> anyhow::Result<Vec<VoiceShortcut>> {
        let mut store = self
            .shortcuts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.add(abbreviation, replacement, aliases, typed_version)?;
        Ok(store.shortcuts().to_vec())
    }

    pub fn update_voice_shortcut(
        &self,
        id: &str,
        abbreviation: &str,
        replacement: &str,
        aliases: &[String],
        typed_version: Option<&str>,
    ) -> anyhow::Result<Vec<VoiceShortcut>> {
        let mut store = self
            .shortcuts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.update(id, abbreviation, replacement, aliases, typed_version)?;
        Ok(store.shortcuts().to_vec())
    }

    pub fn remove_voice_shortcut(&self, id: &str) -> anyhow::Result<Vec<VoiceShortcut>> {
        let mut store = self
            .shortcuts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        store.remove(id)?;
        Ok(store.shortcuts().to_vec())
    }

    /// Sync: takes other computers' vocabulary. See
    /// [`PersonalVocabularyStore::apply_synced`].
    pub fn apply_synced_vocabulary(
        &self,
        incoming: Vec<PersonalVocabularyEntry>,
        removed: &[String],
    ) -> anyhow::Result<Vec<String>> {
        self.vocabulary
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .apply_synced(incoming, removed)
    }

    /// Sync: takes other computers' Voice Shortcuts. See
    /// [`VoiceShortcutStore::apply_synced`].
    pub fn apply_synced_shortcuts(
        &self,
        incoming: Vec<VoiceShortcut>,
        removed: &[String],
    ) -> anyhow::Result<Vec<String>> {
        self.shortcuts
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .apply_synced(incoming, removed)
    }
}

/// A UUID: sync tells items apart by id alone, so an id made on one computer
/// must never match one made on another. Items made before sync keep their
/// `<unix-millis>-<counter>` ids.
pub(crate) fn new_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

/// ISO-8601 UTC at fixed millisecond width, so lexicographic order is
/// chronological order and "sorted by createdAt" can compare plain strings.
pub(crate) fn now_iso8601() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

#[cfg(test)]
mod learning_tests {
    use super::*;

    #[test]
    fn sync_distinguishes_a_missing_list_a_bad_read_and_a_saved_deletion() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        let notes = notes::NoteStore::load(path);
        let stores = TalkMateStores::load(path);
        assert!(stores.missing_lists(&notes).contains(&Kind::Shortcut));
        assert!(stores.missing_lists(&notes).contains(&Kind::Vocabulary));
        let shortcut = stores.add_voice_shortcut("hello", "hi", &[], None).unwrap();
        let words = stores.add_vocabulary("Figma", &[], false).unwrap();
        stores.remove_voice_shortcut(&shortcut[0].id).unwrap();
        stores.remove_vocabulary(&words[0].id).unwrap();
        let stores = TalkMateStores::load(path);
        assert!(!stores.missing_lists(&notes).contains(&Kind::Shortcut));
        assert!(!stores.missing_lists(&notes).contains(&Kind::Vocabulary));
        assert!(stores.sync_shortcuts().unwrap().is_empty());
        assert!(stores.sync_vocabulary().unwrap().is_empty());

        std::fs::write(path.join("voice-shortcuts.json"), "[").unwrap();
        std::fs::write(path.join("personal-vocabulary.json"), "null").unwrap();
        let stores = TalkMateStores::load(path);
        assert!(stores.sync_shortcuts().is_err());
        assert!(stores.sync_vocabulary().is_err());
        assert!(stores.apply_synced_shortcuts(shortcut, &[]).is_err());
        assert!(stores.apply_synced_vocabulary(words, &[]).is_err());
        assert_eq!(
            std::fs::read(path.join("voice-shortcuts.json")).unwrap(),
            b"["
        );
        assert_eq!(
            std::fs::read(path.join("personal-vocabulary.json")).unwrap(),
            b"null"
        );
    }

    #[test]
    fn failed_edits_and_merges_never_reach_sync_or_the_next_save() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path();
        let stores = TalkMateStores::load(path);
        let shortcuts = stores.add_voice_shortcut("hello", "hi", &[], None).unwrap();
        let words = stores.add_vocabulary("Figma", &[], false).unwrap();
        let s = &shortcuts[0].id;
        let w = &words[0].id;
        let files = ["voice-shortcuts.json.tmp", "personal-vocabulary.json.tmp"];
        for file in files {
            std::fs::create_dir(path.join(file)).unwrap();
        }
        assert!(stores
            .add_voice_shortcut("later", "bye", &[], None)
            .is_err());
        assert!(stores.add_vocabulary("TalkMate", &[], false).is_err());
        assert!(stores
            .update_voice_shortcut(s, "cheers", "thanks", &[], None)
            .is_err());
        assert!(stores.update_vocabulary(w, "Sketch", &[]).is_err());
        assert!(stores.remove_voice_shortcut(s).is_err());
        assert!(stores.remove_vocabulary(w).is_err());
        assert!(stores
            .apply_synced_shortcuts(
                vec![shortcuts::new_shortcut("remote", "text")],
                std::slice::from_ref(s)
            )
            .is_err());
        assert!(stores
            .apply_synced_vocabulary(
                vec![vocabulary::new_entry("Remote", vec![], false)],
                std::slice::from_ref(w)
            )
            .is_err());
        assert_eq!(stores.sync_shortcuts().unwrap(), shortcuts);
        assert_eq!(stores.sync_vocabulary().unwrap(), words);
        for file in files {
            std::fs::remove_dir(path.join(file)).unwrap();
        }
        stores
            .add_voice_shortcut("later", "bye", &[], None)
            .unwrap();
        stores.add_vocabulary("TalkMate", &[], false).unwrap();
        let reloaded = TalkMateStores::load(path);
        assert_eq!(reloaded.sync_shortcuts().unwrap()[0], shortcuts[0]);
        assert_eq!(reloaded.sync_vocabulary().unwrap()[0], words[0]);
    }

    #[test]
    fn undo_keeps_manual_and_edited_words_and_survives_restart() {
        let dir = tempfile::tempdir().unwrap();
        let stores = TalkMateStores::load(dir.path());
        let manual = stores.add_vocabulary("Figma", &[], false).unwrap();
        let words = stores
            .learn_vocabulary(&["Figma".into(), "TalkMate".into(), "Anshy".into()])
            .unwrap();
        assert_eq!(words.len(), 2);
        assert!(words
            .iter()
            .all(|e| e.aliases.is_empty() && e.added_from_suggestion));
        stores
            .update_vocabulary(&words[0].id, "TalkMate", &["talk mate".into()])
            .unwrap();
        let ids = stores
            .vocabulary_entries()
            .into_iter()
            .map(|e| e.id)
            .collect::<Vec<_>>();
        assert_eq!(stores.undo_learning(&ids).unwrap(), 1);
        assert_eq!(stores.undo_learning(&ids).unwrap(), 0);
        let stores = TalkMateStores::load(dir.path());
        let entries = stores.vocabulary_entries();
        assert_eq!(entries.len(), 2);
        assert!(entries.contains(&manual[0]));
        assert!(entries.iter().any(|e| e.aliases == ["talk mate"]));
        let mut batch = talkmate_core::vocabulary::learning::candidates(
            "Tell Anshi",
            "Tell Anshy",
            true,
            &[],
            &[],
            &[],
        );
        assert_eq!(batch.len(), 1);
        stores.filter_declined_corrections(&mut batch);
        assert!(batch.is_empty());
        let batch = talkmate_core::vocabulary::learning::candidates(
            "Tell Anshu",
            "Tell Anshy",
            true,
            &[],
            &[],
            &[],
        );
        assert_eq!(batch.len(), 1);
        let proposals = batch.into_iter().map(|c| {
            (
                c.correction,
                c.kind,
                talkmate_core::vocabulary::learning::Decision::Learn,
            )
        });
        assert!(stores.due_corrections(proposals).is_empty());
    }
}
