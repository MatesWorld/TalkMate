//! Match only the text immediately before a caret. Unlike dictation, typing
//! never considers speech aliases, or the spoken name of a custom trigger.

use crate::VoiceShortcut;
use std::collections::HashMap;
use unicode_segmentation::UnicodeSegmentation;

impl VoiceShortcut {
    pub fn typed_phrase(&self) -> &str {
        self.typed_version
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| self.abbreviation.trim())
    }
}

pub struct Match<'a> {
    /// The original spelling, including the user's capitals, for undo.
    pub typed: &'a str,
    pub shortcut: &'a VoiceShortcut,
}

/// Retain only the user's saved rules. The index never holds editor text.
pub struct Matcher {
    rules: HashMap<String, VoiceShortcut>,
    limit: usize,
}

impl Matcher {
    pub fn new(shortcuts: Vec<VoiceShortcut>) -> Self {
        let mut rules = HashMap::new();
        let mut limit = 0;
        for shortcut in shortcuts {
            let phrase = shortcut.typed_phrase();
            if phrase.is_empty() || shortcut.replacement.is_empty() {
                continue;
            }
            let key = phrase.to_lowercase();
            limit = limit
                .max(phrase.encode_utf16().count())
                .max(key.encode_utf16().count());
            rules.entry(key).or_insert(shortcut);
        }
        Self { rules, limit }
    }

    /// Longest trigger in UTF-16 units. Read one extra character for the left boundary.
    pub fn limit(&self) -> usize {
        self.limit
    }

    pub fn find<'a>(&'a self, before: &'a str, after: &str) -> Option<Match<'a>> {
        suffix_match(before, after, self.limit, |key| self.rules.get(key))
    }
}

fn word_character(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn suffix_match<'a>(
    before: &'a str,
    after: &str,
    limit: usize,
    lookup: impl Fn(&str) -> Option<&'a VoiceShortcut>,
) -> Option<Match<'a>> {
    if limit == 0 || before.is_empty() || after.starts_with(word_character) {
        return None;
    }
    // Don't match in the middle of a grapheme split by the caret.
    if let (Some(last), Some(next)) = (before.chars().next_back(), after.chars().next())
        && !next.is_ascii()
        && format!("{last}{next}").graphemes(true).count() == 1
    {
        return None;
    }
    let mut units = 0;
    let mut best = None;
    let mut parts = before.grapheme_indices(true).rev().peekable();
    while let Some((i, unit)) = parts.next() {
        units += unit.encode_utf16().count();
        if units > limit {
            break;
        }
        if parts
            .peek()
            .is_some_and(|(_, prev)| prev.chars().any(word_character))
        {
            continue;
        }
        let typed = &before[i..];
        if let Some(shortcut) = lookup(&typed.to_lowercase()) {
            best = Some(Match { typed, shortcut });
        }
    }
    best
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn longest_whole_suffix_wins_and_preserves_the_actual_text() {
        let m = Matcher::new(vec![
            VoiceShortcut::new("late", "one"),
            VoiceShortcut::new("running late", "two"),
        ]);
        let hit = m.find("I'm RUNNING Late", ".").unwrap();
        assert_eq!(
            (hit.typed, hit.shortcut.replacement.as_str()),
            ("RUNNING Late", "two")
        );
        assert!(m.find("slate", "").is_none());
        assert!(m.find("late", "r").is_none());
        assert!(m.find("late ", "").is_none());
        assert!(m.find("late", "\u{301}").is_none());
    }

    #[test]
    fn custom_spelling_replaces_only_the_keyboard_trigger() {
        let mut s = VoiceShortcut::new("my email", "mail");
        s.typed_version = Some("mag".into());
        s.aliases.push("my e-mail".into());
        assert_eq!(
            crate::expander::expand_voice_shortcuts("my email mag", &[s.clone()]),
            "mail mag"
        );
        let m = Matcher::new(vec![s]);
        assert_eq!(m.limit(), 3);
        assert_eq!(m.find("(Mag", ")").unwrap().typed, "Mag");
        for input in [
            "my email",
            "my e-mail",
            "image",
            "_mag",
            "imag",
            "e\u{301}mag",
        ] {
            assert!(m.find(input, "").is_none(), "{input}");
        }
        assert!(m.find("mag", "net").is_none());
    }
}
