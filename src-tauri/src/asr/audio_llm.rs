//! What TalkMate knows about the audio LLMs (Qwen3-ASR, Rumble 2 Flash),
//! beyond running them, which ServeMate does: when a short window is
//! decoded again in the user's language, and how a recital of the vocabulary
//! is taken out of a transcript.

/// Windows up to this long are where Qwen3-ASR's detection is unreliable:
/// it turned 16 of 195 one-word English clips into other languages.
pub(super) const SHORT_WINDOW_SAMPLES: usize =
    3 * crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize;

/// The language to decode a short window again in when the user speaks
/// several `languages` and the model heard another: English if they speak it,
/// since short English is what it mishears, else their first. Longer windows
/// keep the detection, which may be a near relative of theirs (Indonesian for
/// Malay) that forcing another language would mangle.
pub(super) fn redecode_language(
    languages: &[&'static str],
    detected: Option<&str>,
    samples: usize,
) -> Option<&'static str> {
    let elsewhere = detected.is_some_and(|code| !languages.contains(&code));
    if languages.len() < 2 || !elsewhere || samples > SHORT_WINDOW_SAMPLES {
        return None;
    }
    Some(
        languages
            .iter()
            .copied()
            .find(|&code| code == "en")
            .unwrap_or(languages[0]),
    )
}

/// Saved terms in a row that mark a recital (see [`strip_vocabulary_echo`]).
/// In 3,461 real dictations no more than two ever appeared in a row.
const RECITAL_MIN_TERMS: usize = 4;

/// Removes Qwen3-ASR reciting its vocabulary prompt instead of transcribing,
/// which it does on near-silent audio ("Superwhisper Copy Fallback Modal
/// SherpaOnnx …"). A recital is saved terms back to back, with only spaces
/// and punctuation between them, each later in `terms` than the one before
/// and skipping at most one. Recitals of [`RECITAL_MIN_TERMS`] terms are
/// removed, or of all three in a three-term list; shorter lists are kept.
pub(super) fn strip_vocabulary_echo(text: &str, terms: &[String]) -> String {
    let min_terms = match terms.len() {
        0..=2 => return text.to_string(),
        3 => 3,
        _ => RECITAL_MIN_TERMS,
    };
    // Compared without case or the punctuation around each word.
    let key = |word: &str| {
        word.trim_matches(|c: char| !c.is_alphanumeric())
            .to_lowercase()
    };
    let terms: Vec<Vec<String>> = terms
        .iter()
        .map(|term| term.split_whitespace().map(key).collect())
        .collect();
    let mut words = Vec::new();
    let mut start = None;
    for (at, c) in text.char_indices().chain([(text.len(), ' ')]) {
        match (start, c.is_whitespace()) {
            (None, false) => start = Some(at),
            (Some(from), true) => {
                let word = key(&text[from..at]);
                if !word.is_empty() {
                    words.push((from..at, word));
                }
                start = None;
            }
            _ => {}
        }
    }
    // Work backwards so both a term and a longer term with the same
    // prefix can continue a recital. Store only actual matches per word.
    let mut runs = vec![Vec::new(); words.len() + 1];
    for at in (0..words.len()).rev() {
        for (index, term) in terms.iter().enumerate() {
            let end = at + term.len();
            if term.is_empty()
                || !words
                    .get(at..end)
                    .is_some_and(|run| run.iter().map(|(_, word)| word).eq(term.iter()))
            {
                continue;
            }
            let (count, end) = runs[end]
                .iter()
                .copied()
                .filter(|&(next, _)| next > index && next <= index + 2)
                .map(|(_, run)| run)
                .max()
                .unwrap_or((0, end));
            runs[at].push((index, (count + 1, end)));
        }
    }

    let mut pieces = Vec::new();
    let mut copied = 0;
    let mut at = 0;
    while at < words.len() {
        let longest = runs[at]
            .iter()
            .map(|&(_, run)| run)
            .max()
            .unwrap_or_default();
        if longest.0 >= min_terms {
            pieces.push(&text[copied..words[at].0.start]);
            copied = words[longest.1 - 1].0.end;
            at = longest.1;
        } else {
            at += 1;
        }
    }
    if pieces.is_empty() {
        return text.to_string();
    }
    pieces.push(&text[copied..]);
    let kept = pieces
        .iter()
        .map(|piece| piece.trim())
        .filter(|piece| !piece.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    if kept.chars().any(char::is_alphanumeric) {
        kept
    } else {
        String::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHORT: usize = SHORT_WINDOW_SAMPLES;

    fn terms(texts: &[&str]) -> Vec<String> {
        texts.iter().map(|text| text.to_string()).collect()
    }

    const SAVED: &[&str] = &[
        "Claude",
        "TalkMate",
        "Superwhisper",
        "Copy Fallback Modal",
        "Hugging Face",
        "skill",
        "Wispr Flow",
        "Push to GitHub Flow",
    ];

    #[test]
    fn removes_a_recital_of_the_vocabulary() {
        let strip = |text| strip_vocabulary_echo(text, &terms(SAVED));
        // The silence after the last words, from a real dictation: the recital
        // skips the first term and is joined to the speech before it.
        assert_eq!(
            strip("Um. Yeah. TalkMate Superwhisper Copy Fallback Modal Hugging Face skill Wispr Flow Push to GitHub Flow."),
            "Um. Yeah."
        );
        // Recited twice, once skipping a term, between words of speech.
        assert_eq!(
            strip("We lost. Claude, TalkMate, Superwhisper, Hugging Face, skill. claude talkmate superwhisper copy fallback modal the undo button."),
            "We lost. the undo button."
        );
        assert_eq!(
            strip("Superwhisper Copy Fallback Modal Hugging Face skill."),
            ""
        );
    }

    #[test]
    fn checks_both_continuations_of_a_shared_prefix() {
        let saved = terms(&["Alpha", "New", "New York", "Bravo", "Charlie"]);
        for recital in ["Alpha New York Bravo Charlie", "Alpha New Bravo Charlie"] {
            assert_eq!(
                strip_vocabulary_echo(&format!("Before. {recital}. After."), &saved),
                "Before. After."
            );
        }
        assert_eq!(
            strip_vocabulary_echo("Alpha New York Bravo", &saved),
            "Alpha New York Bravo"
        );
    }

    #[test]
    fn keeps_saved_terms_said_in_speech() {
        let saved = terms(SAVED);
        for text in [
            "Claude TalkMate Superwhisper are all apps.",
            "Wispr Flow, Superwhisper, TalkMate, Claude.",
            "Claude, then TalkMate, then Superwhisper, then Hugging Face.",
            // Skipping two terms ends a recital: two in a row, then three.
            "Claude TalkMate Hugging Face skill Wispr Flow.",
        ] {
            assert_eq!(strip_vocabulary_echo(text, &saved), text);
        }
    }

    #[test]
    fn short_lists_are_recited_whole() {
        let three = terms(&SAVED[..3]);
        assert_eq!(
            strip_vocabulary_echo("Okay. Claude TalkMate Superwhisper.", &three),
            "Okay."
        );
        let two = terms(&SAVED[..2]);
        assert_eq!(
            strip_vocabulary_echo("Claude TalkMate.", &two),
            "Claude TalkMate."
        );
    }

    #[test]
    fn decodes_short_windows_again_outside_several_languages() {
        assert_eq!(
            redecode_language(&["hi", "en"], Some("nl"), SHORT),
            Some("en")
        );
        assert_eq!(
            redecode_language(&["ms", "de"], Some("id"), SHORT),
            Some("ms")
        );
        assert_eq!(redecode_language(&["hi", "en"], Some("hi"), SHORT), None);
        // The model named no language it knows.
        assert_eq!(redecode_language(&["hi", "en"], None, SHORT), None);
        // One language was forced; none detects any.
        assert_eq!(redecode_language(&["en"], Some("nl"), SHORT), None);
        assert_eq!(redecode_language(&[], Some("nl"), SHORT), None);
    }

    #[test]
    fn longer_windows_keep_the_detection() {
        assert_eq!(
            redecode_language(&["en", "ms"], Some("id"), SHORT + 1),
            None
        );
    }
}
