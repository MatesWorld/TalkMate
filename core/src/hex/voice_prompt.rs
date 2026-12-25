//! An excerpt of Hex's `src/dictation/voice_prompt.rs`: lines 134 to 197,
//! unchanged. They are the word helpers `stop_phrase.rs` imports; the rest of
//! that file is Hex's "Rewrite by voice", which TalkMate does not import.

/// [`text`] without the whitespace and joining marks that only set a phrase
/// off, so the words' own final sentence punctuation stays.
pub(crate) fn trim_joining_end(text: &str) -> &str {
    text.trim_end_matches(is_joining)
}

/// A word of a transcript or phrase and where its bytes sit in the original.
pub(crate) struct Word {
    /// Letters and digits, lowercased, with apostrophes and hyphens dropped.
    pub(crate) key: String,
    pub(crate) start: usize,
    pub(crate) end: usize,
}

/// The words of `text` at their byte offsets. Letters, digits, apostrophes,
/// and hyphens make a word; everything else separates words. Apostrophes
/// and hyphens stay in the span but leave the key, so "don't" and "dont"
/// compare equal while "this's" stays different from "this".
pub(crate) fn words(text: &str) -> Vec<Word> {
    let mut words = Vec::new();
    let mut current: Option<(String, usize, usize)> = None;
    for (index, character) in text.char_indices() {
        if character.is_alphanumeric() || is_word_joiner(character) {
            match &mut current {
                Some((key, _, end)) => {
                    if character.is_alphanumeric() {
                        key.extend(character.to_lowercase());
                    }
                    *end = index + character.len_utf8();
                }
                None => {
                    let key = if character.is_alphanumeric() {
                        character.to_lowercase().collect()
                    } else {
                        String::new()
                    };
                    current = Some((key, index, index + character.len_utf8()));
                }
            }
        } else if let Some((key, start, end)) = current.take()
            && !key.is_empty()
        {
            words.push(Word { key, start, end });
        }
    }
    if let Some((key, start, end)) = current
        && !key.is_empty()
    {
        words.push(Word { key, start, end });
    }
    words
}

/// Characters that stay inside a word so its apostrophes and hyphens can be
/// ignored: `re-write`, `don't`, and `don’t` are single words.
fn is_word_joiner(character: char) -> bool {
    matches!(character, '\'' | '’' | '-')
}

/// What sits between a word and the phrase: whitespace and the marks that
/// join a phrase to the words around it.
fn is_joining(character: char) -> bool {
    character.is_whitespace() || matches!(character, ',' | ';' | ':' | '–' | '—')
}
