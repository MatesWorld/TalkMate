//! What a chat model is told to do with a dictation: TalkMate's own words.
//!
//! The words built in are `chat_instructions.json`. ServeMate keeps the same
//! file in its own repository: its page shows these words, and lets the
//! owner change them. Change both together.
//!
//! Newer words can arrive without an app release, in the signed model list
//! (`chat_instructions` there). An app that has checked that list's
//! signature hands them to [`use_remote`].
//!
//! Before changing the wording, test that models transcribe requests without
//! acting on them, preserve mixed languages, omit surrounding text and return
//! the dictation without a preamble.

use serde::{Deserialize, Serialize};
use std::sync::{Arc, OnceLock, RwLock};

/// What comes between the base, the style and what the settings add.
pub const BREAK: &str = "\n\n";

/// The only layout of the words this app reads.
const FORMAT: u32 = 1;
/// More than any wording needs: a list this long is a mistake.
const BASE_LIMIT: usize = 16_000;
const STYLE_LIMIT: usize = 2_000;
/// The tags the message is written in and the reply is read from (see
/// `chat.rs`). Words that leave one out would break every cleanup.
const CONTRACT: [&str; 4] = ["<cleaned>", "<dictation>", "<cursor/>", "<document>"];

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatInstructions {
    pub format: u32,
    /// The day the words were written, as `2026-12-23`: older words never
    /// replace newer ones.
    pub updated: String,
    /// What every cleanup is told, whatever its style.
    pub base: String,
    /// One paragraph for each writing style, which follows `base`. Least
    /// formal first, as the apps name them: "very casual", "Casual" and
    /// "Formal.".
    pub very_casual: String,
    pub casual: String,
    pub formal: String,
}

impl ChatInstructions {
    fn usable(&self) -> bool {
        let day = self.updated.as_bytes();
        let dated = day.len() == 10
            && day.iter().enumerate().all(|(at, byte)| match at {
                4 | 7 => *byte == b'-',
                _ => byte.is_ascii_digit(),
            });
        let sized = |text: &str, limit| !text.trim().is_empty() && text.len() <= limit;
        self.format == FORMAT
            && dated
            && sized(&self.base, BASE_LIMIT)
            && [&self.very_casual, &self.casual, &self.formal]
                .into_iter()
                .all(|style| sized(style, STYLE_LIMIT))
            && CONTRACT.iter().all(|tag| self.base.contains(tag))
    }
}

/// The words this app was built with.
pub fn built_in() -> &'static ChatInstructions {
    static BUILT: OnceLock<ChatInstructions> = OnceLock::new();
    BUILT.get_or_init(|| {
        let built: ChatInstructions = serde_json::from_str(include_str!("chat_instructions.json"))
            .expect("the built-in chat instructions are valid");
        assert!(built.usable());
        built
    })
}

fn in_use() -> &'static RwLock<Arc<ChatInstructions>> {
    static IN_USE: OnceLock<RwLock<Arc<ChatInstructions>>> = OnceLock::new();
    IN_USE.get_or_init(|| RwLock::new(Arc::new(built_in().clone())))
}

/// The words in use: the built-in ones until [`use_remote`] took newer ones.
pub fn current() -> Arc<ChatInstructions> {
    Arc::clone(&in_use().read().unwrap_or_else(|lock| lock.into_inner()))
}

/// Puts the words in `json` (the signed list's `chat_instructions`) in use
/// when they can be: the format this app reads, newer than the active
/// ones, of a sane size, and a base that keeps the tags. `false` keeps what
/// was in use. The caller has checked the signature.
pub fn use_remote(json: &str) -> bool {
    let Some(remote) = remote(json) else {
        return false;
    };
    let mut active = in_use().write().unwrap_or_else(|lock| lock.into_inner());
    if remote.updated <= active.updated {
        return false;
    }
    *active = Arc::new(remote);
    true
}

fn remote(json: &str) -> Option<ChatInstructions> {
    serde_json::from_str::<ChatInstructions>(json)
        .ok()
        .filter(|remote| remote.usable() && remote.updated > built_in().updated)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn newer() -> ChatInstructions {
        ChatInstructions {
            updated: "2999-01-01".into(),
            base: format!("New words. {}", built_in().base),
            ..built_in().clone()
        }
    }

    #[test]
    fn only_newer_words_that_keep_the_contract_are_used() {
        let json = |words: &ChatInstructions| serde_json::to_string(words).unwrap();
        let refused = |change: &dyn Fn(&mut ChatInstructions)| {
            let mut words = newer();
            change(&mut words);
            remote(&json(&words)).is_none()
        };
        assert!(remote("{}").is_none() && remote("not json").is_none());
        assert!(refused(&|words| words.format = 2));
        assert!(refused(&|words| words.updated = built_in().updated.clone()));
        assert!(refused(&|words| words.updated = "2000-01-01".into()));
        assert!(refused(&|words| words.updated = "tomorrow".into()));
        assert!(refused(&|words| words.formal = " ".into()));
        assert!(refused(&|words| words.casual = "a".repeat(STYLE_LIMIT + 1)));
        assert!(refused(&|words| words
            .base
            .push_str(&"a".repeat(BASE_LIMIT))));
        for tag in CONTRACT {
            assert!(refused(&|words| words.base = words.base.replace(tag, "")));
        }
        // A field this app does not know is no reason to refuse the words.
        let mut extended = serde_json::to_value(newer()).unwrap();
        extended["note"] = "later".into();
        assert_eq!(remote(&extended.to_string()), Some(newer()));
    }

    // Tests run side by side and read the words in use, so the ones put in
    // use here differ from the built-in ones only by their day.
    #[test]
    fn refused_words_keep_what_was_in_use() {
        let later = ChatInstructions {
            updated: "2999-01-01".into(),
            ..built_in().clone()
        };
        assert!(use_remote(&serde_json::to_string(&later).unwrap()));
        assert_eq!(*current(), later);
        assert!(!use_remote("{}"));
        assert_eq!(*current(), later);
        for day in ["2998-12-26", "2999-01-01"] {
            let mut stale = newer();
            stale.updated = day.into();
            assert!(!use_remote(&serde_json::to_string(&stale).unwrap()));
            assert_eq!(*current(), later);
        }
    }
}
