//! Setup has a known destination for each recording. These choices never
//! change the user's categories or the prompts for ordinary dictation.

use crate::styling::{Category, CategoryStyles, Styling};
use regex::Regex;
use std::borrow::Cow;
use std::sync::LazyLock;

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "snake_case")]
pub enum PracticeRound {
    Question,
    Email,
    List,
}

impl PracticeRound {
    pub fn styling(self, styles: &CategoryStyles) -> Styling {
        styles.styling(match self {
            Self::Email => Category::Email,
            // TalkMate's local models already enable list structure in the
            // general format. They have no separate list context token.
            Self::Question | Self::List => Category::EverythingElse,
        })
    }
}

/// The same layout request for chat cleanup and one-pass audio dictation.
pub fn instructions<'a>(
    base: impl Into<Cow<'a, str>>,
    round: Option<PracticeRound>,
) -> Cow<'a, str> {
    let mut base = base.into();
    let layout = match round {
        None | Some(PracticeRound::Question) => return base,
        Some(PracticeRound::Email) => {
            "Lay out the spoken email with a blank line between the greeting, body and sign-off. \
             Put the sender's name on its own line. Include only the parts actually spoken."
        }
        Some(PracticeRound::List) => {
            "Lay out the spoken list with one item per line, starting each with \"- \". \
             Keep any spoken introduction on its own line above the items. Keep multi-word \
             items together, preserve their order and never add items or a heading."
        }
    };
    base.to_mut().push_str("\n\n");
    base.to_mut().push_str(layout);
    base
}

/// Some models only return inline punctuation. Keep their actual words,
/// and leave multiline replies and ambiguous boundaries alone.
pub fn layout(round: PracticeRound, text: &str) -> Option<String> {
    if text.contains(['\n', '\r']) {
        return None;
    }
    match round {
        PracticeRound::Question => None,
        PracticeRound::Email => {
            static EMAIL: LazyLock<Regex> = LazyLock::new(|| {
                Regex::new(concat!(
                    r"(?i)^((?:hi|hey|hello|dear)\b[^,.!?]*[,!])\s+",
                    r"(.+[.!?])\s+",
                    r"((?:cheers|thanks|regards|best(?: regards)?|sincerely),?)\s+",
                    r"(?-i:([\p{Lu}][\p{L}'’ -]*\.?))$",
                ))
                .unwrap()
            });
            let parts = EMAIL.captures(text)?;
            Some(format!(
                "{}\n\n{}\n\n{}\n{}",
                &parts[1], &parts[2], &parts[3], &parts[4]
            ))
        }
        PracticeRound::List => inline_list(text),
    }
}

fn inline_list(text: &str) -> Option<String> {
    let (intro, items) = text
        .split_once(": ")
        .or_else(|| {
            // An introductory phrase may end in a pause instead of a colon.
            text.split_once(", ").filter(|(intro, _)| {
                let intro = intro.to_ascii_lowercase();
                intro.starts_with("things ") || intro.starts_with("for the ")
            })
        })
        .unwrap_or(("", text));
    let items = items.strip_suffix('.').unwrap_or(items);
    if items.contains(['.', '?', '!', ':', ';']) || items.starts_with(['-', '•']) {
        return None;
    }
    let mut parts: Vec<_> = items.split(", ").collect();
    let last = parts.pop()?;
    if let Some(last) = last.strip_prefix("and ") {
        parts.push(last);
    } else if let Some((before, after)) = last.rsplit_once(" and ") {
        parts.extend([before, after]);
    } else {
        parts.push(last);
    }
    if parts.len() < 3
        || parts
            .iter()
            .any(|item| item.is_empty() || item.split_whitespace().count() > 4)
    {
        return None;
    }
    let heading = if intro.is_empty() {
        String::new()
    } else {
        format!("{intro}:\n")
    };
    Some(format!("{heading}- {}", parts.join("\n- ")))
}

#[cfg(test)]
mod tests {
    use super::PracticeRound::*;
    use super::*;

    #[test]
    fn only_email_and_list_add_instructions() {
        for base in [
            super::super::chat::instructions(Default::default(), Default::default()),
            super::super::chat::audio_instructions(
                Default::default(),
                Default::default(),
                &[],
                None,
                "",
            ),
        ] {
            assert_eq!(instructions(base.as_str(), None), base);
            assert_eq!(instructions(base.as_str(), Some(Question)), base);
            assert!(
                instructions(base.as_str(), Some(Email)).contains("greeting, body and sign-off")
            );
            assert!(instructions(base.as_str(), Some(List)).contains("one item per line"));
        }
    }

    #[test]
    fn inline_email_keeps_the_speakers_words_and_names() {
        let email = "Hi Priya, I got the file. Thanks for sending it! Cheers, Kai";
        let formatted = "Hi Priya,\n\nI got the file. Thanks for sending it!\n\nCheers,\nKai";
        assert_eq!(layout(Email, email).as_deref(), Some(formatted));
        assert_eq!(layout(Email, formatted), None);
        assert_eq!(layout(Question, email), None);
        assert_eq!(layout(Email, "Send the file to Priya."), None);
        assert_eq!(
            layout(Email, "Hi Lee, I got it. Thanks for your help."),
            None
        );
    }

    #[test]
    fn inline_list_keeps_the_intro_and_multiword_items() {
        let list = "For the trip: socks, walking shoes, sunscreen, and a hat.";
        let formatted = "For the trip:\n- socks\n- walking shoes\n- sunscreen\n- a hat";
        assert_eq!(layout(List, list).as_deref(), Some(formatted));
        assert_eq!(
            layout(List, "Pears, tea and dish soap.").as_deref(),
            Some("- Pears\n- tea\n- dish soap")
        );
        assert_eq!(
            layout(
                List,
                "Things I need from the store, eggs, milk, bread, coffee and dish soap."
            )
            .as_deref(),
            Some("Things I need from the store:\n- eggs\n- milk\n- bread\n- coffee\n- dish soap")
        );
        assert_eq!(layout(List, formatted), None);
        assert_eq!(layout(Question, list), None);
        assert_eq!(layout(List, "What should we bring, Kai?"), None);
        assert_eq!(layout(List, "walking shoes and socks"), None);
    }
}
