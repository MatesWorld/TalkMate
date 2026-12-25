use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::{PersonalVocabularyEntry, VoiceShortcut};

/// Keep screenshot parts compatible with earlier devices.
pub const MAX_PAYLOAD_BYTES: usize = 100_000;
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    Shortcut,
    Vocabulary,
    Note,
    Dictation,
    Clipboard,
    /// Part of a dictation screenshot. See [`crate::sync::payloads::ScreenshotPart`].
    Screenshot,
    /// A copy saved in Notes follows the note's sync preferences.
    NoteScreenshot,
}

impl Kind {
    pub const PEER: [Kind; 7] = [
        Kind::Shortcut,
        Kind::Vocabulary,
        Kind::Note,
        Kind::Dictation,
        Kind::Screenshot,
        Kind::NoteScreenshot,
        Kind::Clipboard,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Shortcut => "shortcut",
            Kind::Vocabulary => "vocabulary",
            Kind::Note => "note",
            Kind::Dictation => "dictation",
            Kind::Clipboard => "clipboard",
            Kind::Screenshot => "screenshot",
            Kind::NoteScreenshot => "notescreenshot",
        }
    }

    pub fn screenshot_owner(self) -> Option<Kind> {
        match self {
            Kind::Screenshot => Some(Kind::Dictation),
            Kind::NoteScreenshot => Some(Kind::Note),
            _ => None,
        }
    }
}

/// The result of taking incoming items into a list where a name (a vocabulary
/// word, a shortcut phrase) can exist only once.
#[derive(Debug, PartialEq, Eq)]
pub struct Deduplicated<T> {
    /// Incoming items to store.
    pub keep: Vec<T>,
    /// Ids, incoming or local, that lost their name to another item. They
    /// must go from this computer and from paired devices.
    pub losers: Vec<String>,
}

/// When an incoming item has the name of another item under a different id,
/// the smaller id survives. The rule reads nothing but the two ids, so every
/// computer picks the same survivor whichever copy it held first.
pub fn deduplicate<T>(
    incoming: Vec<T>,
    local: &[T],
    id: impl Fn(&T) -> &String,
    name: impl Fn(&T) -> String,
) -> Deduplicated<T> {
    let replaced: HashSet<&String> = incoming.iter().map(&id).collect();
    // Who holds each name. A local item about to be replaced holds the name
    // its incoming copy carries, not its old one.
    let mut owners: HashMap<String, String> = local
        .iter()
        .filter(|item| !replaced.contains(id(item)))
        .map(|item| (name(item), id(item).clone()))
        .collect();
    let mut keep: Vec<T> = Vec::new();
    let mut losers = Vec::new();
    for item in incoming {
        let item_id = id(&item).clone();
        let item_name = name(&item);
        match owners.get(&item_name).cloned() {
            Some(owner) if owner < item_id => losers.push(item_id),
            owner => {
                if let Some(owner) = owner.filter(|owner| *owner != item_id) {
                    keep.retain(|kept| *id(kept) != owner);
                    losers.push(owner);
                }
                owners.insert(item_name, item_id);
                keep.push(item);
            }
        }
    }
    Deduplicated { keep, losers }
}

/// A shortcut has two independent names. Resolve simultaneous edits in id
/// order so a rejected item cannot reserve its other name on another device.
pub fn deduplicate_shortcuts<T>(
    incoming: Vec<T>,
    local: &[T],
    id: impl Fn(&T) -> &String,
    name: impl Fn(&T) -> String,
    typed_name: impl Fn(&T) -> String,
) -> Deduplicated<T> {
    let replaced: HashSet<_> = incoming.iter().map(&id).collect();
    let mut items: Vec<_> = local
        .iter()
        .filter(|s| !replaced.contains(id(s)))
        .chain(&incoming)
        .collect();
    items.sort_by(|a, b| id(a).cmp(id(b)));
    let mut spoken = HashSet::new();
    let mut typed = HashSet::new();
    let mut losers = Vec::new();
    for item in items {
        let voice = name(item);
        let text = typed_name(item);
        if spoken.contains(&voice) || typed.contains(&text) {
            losers.push(id(item).clone());
        } else {
            spoken.insert(voice);
            typed.insert(text);
        }
    }
    let keep = incoming
        .into_iter()
        .filter(|s| !losers.contains(id(s)))
        .collect();
    Deduplicated { keep, losers }
}

/// The name a Voice Shortcut holds for [`deduplicate`]: its phrase, with the
/// ends trimmed and capitals ignored.
pub fn shortcut_name(shortcut: &VoiceShortcut) -> String {
    shortcut.abbreviation.trim().to_lowercase()
}

/// The name a Personal Vocabulary entry holds for [`deduplicate`]: its word,
/// with runs of spaces counted as one and capitals ignored.
pub fn vocabulary_name(entry: &PersonalVocabularyEntry) -> String {
    entry
        .term
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shortcut_names_resolve_independently_in_id_order() {
        let a = (String::from("a"), "email", "mag");
        let b = (String::from("b"), "contact", "mag");
        let c = (String::from("c"), "contact", "email");
        for (local, incoming) in [
            (vec![a.clone()], vec![b.clone(), c.clone()]),
            (vec![b.clone()], vec![c.clone(), a.clone()]),
            (vec![c.clone()], vec![a.clone(), b.clone()]),
        ] {
            let result = deduplicate_shortcuts(
                incoming,
                &local,
                |item| &item.0,
                |item| item.1.into(),
                |item| item.2.into(),
            );
            assert_eq!(result.losers, ["b"]);
        }
    }

    type Word = (String, String);

    fn word(id: &str, term: &str) -> Word {
        (id.to_string(), term.to_string())
    }

    fn dedupe(incoming: Vec<Word>, local: &[Word]) -> Deduplicated<Word> {
        deduplicate(
            incoming,
            local,
            |word| &word.0,
            |word| word.1.to_lowercase(),
        )
    }

    #[test]
    fn two_computers_keep_the_same_one_of_two_duplicates() {
        // One computer holds "a", the other holds "b"; each receives the other's.
        let first = dedupe(vec![word("b", "Kubernetes")], &[word("a", "kubernetes")]);
        assert_eq!(first.keep, []);
        assert_eq!(first.losers, ["b"]);
        let second = dedupe(vec![word("a", "kubernetes")], &[word("b", "Kubernetes")]);
        assert_eq!(second.keep, [word("a", "kubernetes")]);
        assert_eq!(second.losers, ["b"]);
    }

    #[test]
    fn deduplicate_leaves_updates_and_new_names_alone() {
        let result = dedupe(
            vec![word("a", "Renamed"), word("c", "Other")],
            &[word("a", "Original"), word("b", "Original two")],
        );
        assert_eq!(result.keep, [word("a", "Renamed"), word("c", "Other")]);
        assert!(result.losers.is_empty());
    }

    #[test]
    fn duplicates_inside_one_batch_resolve_the_same_way() {
        let result = dedupe(vec![word("b", "term"), word("a", "term")], &[]);
        assert_eq!(result.keep, [word("a", "term")]);
        assert_eq!(result.losers, ["b"]);
        // An incoming rename onto a name a smaller local id holds loses too.
        let renamed = dedupe(
            vec![word("z", "taken")],
            &[word("m", "taken"), word("z", "old")],
        );
        assert_eq!(renamed.keep, []);
        assert_eq!(renamed.losers, ["z"]);
    }

    #[test]
    fn a_name_ignores_capitals_and_stray_spaces() {
        let shortcut = |abbreviation: &str| VoiceShortcut {
            id: String::new(),
            abbreviation: abbreviation.into(),
            typed_version: None,
            replacement: String::new(),
            aliases: Vec::new(),
            created_at: String::new(),
            updated_at: String::new(),
        };
        assert_eq!(shortcut_name(&shortcut(" My  Email ")), "my  email");
        let entry = |term: &str| PersonalVocabularyEntry {
            id: String::new(),
            term: term.into(),
            aliases: Vec::new(),
            added_from_suggestion: false,
            created_at: String::new(),
            updated_at: String::new(),
        };
        assert_eq!(vocabulary_name(&entry(" Talk  Mate\n")), "talk mate");
    }
}
