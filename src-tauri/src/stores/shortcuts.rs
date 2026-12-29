//! Voice Shortcuts: spoken abbreviations that expand to replacement text after
//! transcription, each with optional misspellings that always become the
//! abbreviation. Persisted in `voice-shortcuts.json`.

use std::collections::HashSet;
use std::fmt;
use std::path::{Path, PathBuf};

use super::vocabulary::collapse_whitespace;
use super::{json_file, new_id, now_iso8601};
use talkmate_core::recognition::MINIMUM_TERM_LENGTH;
use talkmate_core::sync::merge::{deduplicate_shortcuts, shortcut_name};

const FILE_NAME: &str = "voice-shortcuts.json";

pub use talkmate_core::VoiceShortcut;

/// A fresh shortcut stamped with a new id and the current time.
pub(crate) fn new_shortcut(
    abbreviation: impl Into<String>,
    replacement: impl Into<String>,
) -> VoiceShortcut {
    let now = now_iso8601();
    VoiceShortcut {
        id: new_id(),
        abbreviation: abbreviation.into(),
        typed_version: None,
        replacement: replacement.into(),
        aliases: Vec::new(),
        created_at: now.clone(),
        updated_at: now,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceShortcutValidationError {
    EmptyAbbreviation,
    EmptyReplacement,
    DuplicateAbbreviation(String),
    DuplicateTyped {
        typed: String,
        abbreviation: String,
    },
    MisspellingTooShort,
    /// A misspelling with the same letters as its own abbreviation.
    MisspellingIsTheAbbreviation,
    /// Another shortcut already uses this spelling as its abbreviation or a
    /// misspelling.
    MisspellingTaken {
        misspelling: String,
        abbreviation: String,
    },
}

impl fmt::Display for VoiceShortcutValidationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyAbbreviation => write!(formatter, "Abbreviation cannot be empty."),
            Self::EmptyReplacement => write!(formatter, "Replacement cannot be empty."),
            Self::DuplicateAbbreviation(abbreviation) => {
                write!(formatter, "“{abbreviation}” is already a shortcut.")
            }
            Self::DuplicateTyped {
                typed,
                abbreviation,
            } => write!(
                formatter,
                "“{typed}” is already used by the shortcut {abbreviation}."
            ),
            Self::MisspellingTooShort => write!(
                formatter,
                "Misspellings need at least {MINIMUM_TERM_LENGTH} characters."
            ),
            Self::MisspellingIsTheAbbreviation => write!(
                formatter,
                "A misspelling can't be the same as the shortcut."
            ),
            Self::MisspellingTaken {
                misspelling,
                abbreviation,
            } => write!(
                formatter,
                "“{misspelling}” is already used by the shortcut {abbreviation}."
            ),
        }
    }
}

impl std::error::Error for VoiceShortcutValidationError {}

pub struct VoiceShortcutStore {
    shortcuts: Vec<VoiceShortcut>,
    file_path: PathBuf,
    pub(super) load: json_file::Load,
}

impl VoiceShortcutStore {
    /// Loads the store from `base_dir` (callers pass the Tauri app data
    /// directory).
    pub fn load(base_dir: &Path) -> Self {
        Self::load_file(base_dir.join(FILE_NAME))
    }

    /// Loads from an explicit file path. A missing or unreadable file is an
    /// empty list, never an error.
    pub fn load_file(file_path: PathBuf) -> Self {
        let (mut shortcuts, load) = json_file::load_list::<VoiceShortcut>(&file_path);
        shortcuts.sort_by(|left, right| left.created_at.cmp(&right.created_at));
        Self {
            shortcuts,
            file_path,
            load,
        }
    }

    pub fn shortcuts(&self) -> &[VoiceShortcut] {
        &self.shortcuts
    }

    pub fn add(
        &mut self,
        abbreviation: &str,
        replacement: &str,
        aliases: &[String],
        typed_version: Option<&str>,
    ) -> anyhow::Result<()> {
        let trimmed = self.validated(abbreviation, replacement, None)?;
        let aliases = self.validated_aliases(aliases, &trimmed, None)?;
        let typed_version = self.validated_type(&trimmed, typed_version, None)?;
        // The replacement is stored verbatim; only the abbreviation is trimmed.
        let mut shortcut = new_shortcut(trimmed, replacement);
        shortcut.aliases = aliases;
        shortcut.typed_version = typed_version;
        let mut shortcuts = self.shortcuts.clone();
        shortcuts.push(shortcut);
        self.save(shortcuts)
    }

    pub fn update(
        &mut self,
        id: &str,
        abbreviation: &str,
        replacement: &str,
        aliases: &[String],
        typed_version: Option<&str>,
    ) -> anyhow::Result<()> {
        let trimmed = self.validated(abbreviation, replacement, Some(id))?;
        let aliases = self.validated_aliases(aliases, &trimmed, Some(id))?;
        let typed_version = self.validated_type(&trimmed, typed_version, Some(id))?;
        let mut shortcuts = self.shortcuts.clone();
        let Some(shortcut) = shortcuts.iter_mut().find(|shortcut| shortcut.id == id) else {
            return Ok(());
        };
        shortcut.abbreviation = trimmed;
        shortcut.replacement = replacement.to_string();
        shortcut.aliases = aliases;
        shortcut.typed_version = typed_version;
        shortcut.updated_at = now_iso8601();
        self.save(shortcuts)
    }

    pub fn remove(&mut self, id: &str) -> anyhow::Result<()> {
        let mut shortcuts = self.shortcuts.clone();
        let count_before = shortcuts.len();
        shortcuts.retain(|shortcut| shortcut.id != id);
        if shortcuts.len() == count_before {
            return Ok(());
        }
        self.save(shortcuts)
    }

    fn validated_type(
        &self,
        phrase: &str,
        typed: Option<&str>,
        existing_id: Option<&str>,
    ) -> Result<Option<String>, VoiceShortcutValidationError> {
        let typed = typed
            .map(collapse_whitespace)
            .filter(|s| !s.is_empty() && s.to_lowercase() != phrase.to_lowercase());
        let effective = typed.as_deref().unwrap_or(phrase);
        let key = effective.to_lowercase();
        if let Some(owner) = self
            .shortcuts
            .iter()
            .find(|s| Some(s.id.as_str()) != existing_id && s.typed_phrase().to_lowercase() == key)
        {
            return Err(VoiceShortcutValidationError::DuplicateTyped {
                typed: effective.to_string(),
                abbreviation: owner.abbreviation.clone(),
            });
        }
        Ok(typed)
    }

    fn validated(
        &self,
        abbreviation: &str,
        replacement: &str,
        existing_id: Option<&str>,
    ) -> Result<String, VoiceShortcutValidationError> {
        let trimmed = collapse_whitespace(abbreviation);
        if trimmed.is_empty() {
            return Err(VoiceShortcutValidationError::EmptyAbbreviation);
        }
        if replacement.trim().is_empty() {
            return Err(VoiceShortcutValidationError::EmptyReplacement);
        }
        let target = trimmed.to_lowercase();
        let duplicate = self.shortcuts.iter().any(|shortcut| {
            Some(shortcut.id.as_str()) != existing_id
                && shortcut.abbreviation.to_lowercase() == target
        });
        if duplicate {
            return Err(VoiceShortcutValidationError::DuplicateAbbreviation(trimmed));
        }
        // A trigger that is another shortcut's misspelling would silence it.
        let spelling = trimmed.to_lowercase();
        let owner = self.shortcuts.iter().find(|shortcut| {
            Some(shortcut.id.as_str()) != existing_id && shortcut.aliases.contains(&spelling)
        });
        if let Some(owner) = owner {
            return Err(VoiceShortcutValidationError::MisspellingTaken {
                misspelling: spelling,
                abbreviation: owner.abbreviation.clone(),
            });
        }
        Ok(trimmed)
    }

    /// Typed misspellings, whitespace-collapsed, lowercased and de-duplicated.
    /// One that is too short, repeats the abbreviation, or belongs to another
    /// shortcut is refused rather than dropped, so the user sees why.
    fn validated_aliases(
        &self,
        aliases: &[String],
        abbreviation: &str,
        existing_id: Option<&str>,
    ) -> Result<Vec<String>, VoiceShortcutValidationError> {
        let own = abbreviation.to_lowercase();
        let mut seen = HashSet::new();
        let mut validated = Vec::new();
        for alias in aliases {
            let normalized = collapse_whitespace(alias).to_lowercase();
            if normalized.is_empty() || !seen.insert(normalized.clone()) {
                continue;
            }
            if normalized.chars().count() < MINIMUM_TERM_LENGTH {
                return Err(VoiceShortcutValidationError::MisspellingTooShort);
            }
            if normalized == own {
                return Err(VoiceShortcutValidationError::MisspellingIsTheAbbreviation);
            }
            let owner = self.shortcuts.iter().find(|shortcut| {
                Some(shortcut.id.as_str()) != existing_id
                    && (shortcut.abbreviation.to_lowercase() == normalized
                        || shortcut.aliases.contains(&normalized))
            });
            if let Some(owner) = owner {
                return Err(VoiceShortcutValidationError::MisspellingTaken {
                    misspelling: normalized,
                    abbreviation: owner.abbreviation.clone(),
                });
            }
            validated.push(normalized);
        }
        Ok(validated)
    }

    /// Sync: stores other computers' shortcuts as they are and drops the
    /// `removed` ids. A phrase can exist once: when an incoming shortcut
    /// shares its phrase with another one, the smaller id survives, on every
    /// computer. Returns the ids that lost, for sync to delete everywhere.
    pub fn apply_synced(
        &mut self,
        incoming: Vec<VoiceShortcut>,
        removed: &[String],
    ) -> anyhow::Result<Vec<String>> {
        let mut shortcuts = self.shortcuts.clone();
        shortcuts.retain(|shortcut| !removed.contains(&shortcut.id));
        let merged = deduplicate_shortcuts(
            incoming,
            &shortcuts,
            |shortcut| &shortcut.id,
            shortcut_name,
            |s| s.typed_phrase().to_lowercase(),
        );
        shortcuts.retain(|shortcut| {
            !merged.losers.contains(&shortcut.id)
                && !merged.keep.iter().any(|kept| kept.id == shortcut.id)
        });
        shortcuts.extend(merged.keep);
        self.write(shortcuts)?;
        Ok(merged.losers)
    }

    /// Saves the user's own change and tells sync about it.
    fn save(&mut self, shortcuts: Vec<VoiceShortcut>) -> anyhow::Result<()> {
        self.write(shortcuts)?;
        crate::network_sync::changed();
        Ok(())
    }

    fn write(&mut self, mut shortcuts: Vec<VoiceShortcut>) -> anyhow::Result<()> {
        self.load.check()?;
        shortcuts.sort_by(|left, right| left.created_at.cmp(&right.created_at));
        json_file::save(&shortcuts, &self.file_path)?;
        self.shortcuts = shortcuts;
        crate::typed_shortcuts::set_rules(&self.shortcuts);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temporary_store() -> (tempfile::TempDir, VoiceShortcutStore) {
        let dir = tempfile::tempdir().unwrap();
        let store = VoiceShortcutStore::load(dir.path());
        (dir, store)
    }

    fn validation_error(result: anyhow::Result<()>) -> VoiceShortcutValidationError {
        result
            .unwrap_err()
            .downcast_ref::<VoiceShortcutValidationError>()
            .expect("expected a validation error")
            .clone()
    }

    fn misspellings(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    #[test]
    fn typed_versions_round_trip_and_reserve_only_the_effective_name() {
        let (dir, mut store) = temporary_store();
        store
            .add("my email", "sam@example.com", &[], Some(" mag "))
            .unwrap();
        let mut store = VoiceShortcutStore::load(dir.path());
        let first = store.shortcuts()[0].clone();
        assert_eq!(first.typed_phrase(), "mag");
        assert_eq!(
            validation_error(store.add("MAG", "other", &[], None)).to_string(),
            "“MAG” is already used by the shortcut my email."
        );
        store
            .add("other", "example", &[], Some("my email"))
            .unwrap();
        assert!(store
            .update(&first.id, "my email", "text", &[], None)
            .is_err());
        store
            .update(&first.id, "new email", "text", &[], Some("NEW EMAIL"))
            .unwrap();
        assert_eq!(store.shortcuts()[0].typed_version, None);
        assert!(store.add("unused", "text", &[], Some("new email")).is_err());
    }

    // Ported from VoiceShortcutExpanderTests.testRejectsDuplicateAbbreviations.
    #[test]
    fn rejects_duplicate_abbreviations_case_insensitively() {
        let (_dir, mut store) = temporary_store();
        store.add("sig", "Thanks", &[], None).unwrap();

        assert_eq!(
            validation_error(store.add("SIG", "Cheers", &[], None)),
            VoiceShortcutValidationError::DuplicateAbbreviation("SIG".into())
        );
    }

    #[test]
    fn rejects_empty_abbreviations_and_replacements() {
        let (_dir, mut store) = temporary_store();

        assert_eq!(
            validation_error(store.add("  ", "Thanks", &[], None)),
            VoiceShortcutValidationError::EmptyAbbreviation
        );
        assert_eq!(
            validation_error(store.add("sig", "  \n", &[], None)),
            VoiceShortcutValidationError::EmptyReplacement
        );
    }

    #[test]
    fn trims_the_abbreviation_but_stores_the_replacement_verbatim() {
        let (dir, mut store) = temporary_store();

        store.add("  sig ", "Thanks,\nAnshy ", &[], None).unwrap();

        let reloaded = VoiceShortcutStore::load(dir.path());
        assert_eq!(reloaded.shortcuts()[0].abbreviation, "sig");
        assert_eq!(reloaded.shortcuts()[0].replacement, "Thanks,\nAnshy ");
    }

    #[test]
    fn update_excludes_the_edited_shortcut_from_the_duplicate_check() {
        let (_dir, mut store) = temporary_store();
        store.add("sig", "Thanks", &[], None).unwrap();
        store.add("brb", "be right back", &[], None).unwrap();
        let id = store.shortcuts()[1].id.clone();

        assert_eq!(
            validation_error(store.update(&id, "SIG", "clash", &[], None)),
            VoiceShortcutValidationError::DuplicateAbbreviation("SIG".into())
        );
        store
            .update(&id, "brb", "be right back soon", &[], None)
            .unwrap();

        assert_eq!(store.shortcuts()[1].replacement, "be right back soon");
    }

    #[test]
    fn remove_deletes_by_id_and_persists() {
        let (dir, mut store) = temporary_store();
        store.add("sig", "Thanks", &[], None).unwrap();
        store.add("brb", "be right back", &[], None).unwrap();
        let id = store.shortcuts()[0].id.clone();

        store.remove(&id).unwrap();
        store.remove("no-such-id").unwrap();

        let reloaded = VoiceShortcutStore::load(dir.path());
        assert_eq!(reloaded.shortcuts().len(), 1);
        assert_eq!(reloaded.shortcuts()[0].abbreviation, "brb");
    }

    #[test]
    fn round_trips_preserving_created_at_order() {
        let (dir, mut store) = temporary_store();
        store.add("sig", "Thanks", &[], None).unwrap();
        store.add("addr", "123 Main Street", &[], None).unwrap();

        let reloaded = VoiceShortcutStore::load(dir.path());

        assert_eq!(
            reloaded
                .shortcuts()
                .iter()
                .map(|shortcut| shortcut.abbreviation.as_str())
                .collect::<Vec<_>>(),
            ["sig", "addr"]
        );
    }

    #[test]
    fn stores_misspellings_normalized_and_round_trips_them() {
        let (dir, mut store) = temporary_store();

        store
            .add(
                "my LinkedIn",
                "linkedin.com/in/anshy",
                &misspellings(&["My  Linkdin", "my linkdin", " ", "my linked in"]),
                None,
            )
            .unwrap();

        let reloaded = VoiceShortcutStore::load(dir.path());
        assert_eq!(
            reloaded.shortcuts()[0].aliases,
            ["my linkdin", "my linked in"]
        );
    }

    #[test]
    fn refuses_misspellings_that_correct_nothing_or_clash() {
        let (_dir, mut store) = temporary_store();
        store
            .add(
                "brb",
                "be right back",
                &misspellings(&["bee are bee"]),
                None,
            )
            .unwrap();

        assert_eq!(
            validation_error(store.add("sig", "Thanks", &misspellings(&["si"]), None)),
            VoiceShortcutValidationError::MisspellingTooShort
        );
        assert_eq!(
            validation_error(store.add("sig", "Thanks", &misspellings(&["SIG"]), None)),
            VoiceShortcutValidationError::MisspellingIsTheAbbreviation
        );
        // Nor can a new trigger take an existing misspelling.
        assert_eq!(
            validation_error(store.add("Bee Are Bee", "Thanks", &[], None)),
            VoiceShortcutValidationError::MisspellingTaken {
                misspelling: "bee are bee".into(),
                abbreviation: "brb".into(),
            }
        );
        for taken in ["BRB", "bee are bee"] {
            assert_eq!(
                validation_error(store.add("sig", "Thanks", &misspellings(&[taken]), None)),
                VoiceShortcutValidationError::MisspellingTaken {
                    misspelling: taken.to_lowercase(),
                    abbreviation: "brb".into(),
                }
            );
        }
        // A shortcut's own misspellings never clash with themselves on edit.
        let id = store.shortcuts()[0].id.clone();
        store
            .update(
                &id,
                "brb",
                "be right back",
                &misspellings(&["bee are bee"]),
                None,
            )
            .unwrap();
    }

    #[test]
    fn offline_conflicts_have_the_same_winner_on_both_devices() {
        let mut a = new_shortcut("my email", "sam@example.com");
        a.id = "a".into();
        a.typed_version = Some("mag".into());
        let mut b = new_shortcut("MAG", "other");
        b.id = "b".into();
        for (local, incoming) in [(a.clone(), b.clone()), (b, a.clone())] {
            let (dir, mut store) = temporary_store();
            store.apply_synced(vec![local], &[]).unwrap();
            assert_eq!(store.apply_synced(vec![incoming], &[]).unwrap(), ["b"]);
            let reloaded = VoiceShortcutStore::load(dir.path());
            assert_eq!(reloaded.shortcuts(), std::slice::from_ref(&a));
        }
    }

    #[test]
    fn loads_files_written_before_misspellings_existed() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join(FILE_NAME),
            r#"[{"id":"1","abbreviation":"brb","replacement":"be right back","createdAt":"2026-01-01T00:00:00.000Z","updatedAt":"2026-01-01T00:00:00.000Z"}]"#,
        )
        .unwrap();

        let store = VoiceShortcutStore::load(dir.path());

        assert!(store.shortcuts()[0].aliases.is_empty());
        assert_eq!(store.shortcuts()[0].typed_phrase(), "brb");
    }
}
