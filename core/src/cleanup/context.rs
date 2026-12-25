//! Cursor context for AI Text Cleanup: the document the model sees, and the
//! dictated span recovered from its reply.
//!
//! The model's reply is prefilled with the text before the cursor, so it can
//! only continue the document from the cursor. It never rewrites or echoes the
//! preceding text, and it does not spend time regenerating it. Generation stops
//! once the text after the cursor resumes.

use crate::formatter::TextInsertionFormatter;
use crate::FocusedTextContext;

/// The sentence-sized text either side of the cursor. Whitespace touching the
/// cursor is kept so the document can be rebuilt exactly as it will read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CursorCleanupContext {
    pub preceding_text: String,
    pub following_text: String,
}

pub struct ContextualCleanup;

/// How many words of the following text must reappear in order before the
/// dictated span is known to have ended. Following text shorter than this is
/// never used to stop early: the whole of it must close the reply instead.
/// A match the transcript itself contains is never trusted.
const RESUME_ANCHOR_WORDS: usize = 3;

impl ContextualCleanup {
    /// Mirrors the platform capture width (`CONTEXT_SIDE_LIMIT` = 350 in both
    /// macOS and Windows capture). The window trims to the nearest genuine
    /// sentence ending when one exists; otherwise it keeps the captured text
    /// up to this width.
    pub const CONTEXT_CHARS_PER_SIDE: usize = 350;
    const CHARACTER_LIMIT: usize = Self::CONTEXT_CHARS_PER_SIDE;

    pub fn window(context: &FocusedTextContext) -> Option<CursorCleanupContext> {
        let preceding_text = preceding_window(&context.text_before_cursor);
        let following_text = following_window(&context.text_after_cursor);
        if preceding_text.trim().is_empty() && following_text.trim().is_empty() {
            None
        } else {
            Some(CursorCleanupContext {
                preceding_text,
                following_text,
            })
        }
    }

    /// The document as a raw insertion would leave it: the transcript joined
    /// to its surroundings with the same spacing the paste path applies.
    pub fn document(context: &CursorCleanupContext, transcript: &str) -> String {
        let insertion = TextInsertionFormatter::prepare(
            transcript.trim(),
            Some(&FocusedTextContext {
                text_before_cursor: context.preceding_text.clone(),
                selected_text: String::new(),
                text_after_cursor: context.following_text.clone(),
            }),
        );
        format!(
            "{}{insertion}{}",
            context.preceding_text, context.following_text
        )
        .trim()
        .to_string()
    }

    /// The start of the model's reply. Trailing whitespace is left for the
    /// model, whose next token carries its own leading space.
    pub fn reply_prefill(context: &CursorCleanupContext) -> &str {
        context.preceding_text.trim_end()
    }

    /// Whether generation can stop: the following text has resumed within
    /// the words the model has finished. The word still being generated may
    /// yet grow ("1" becoming "15"), so it never counts.
    pub fn following_has_resumed(continuation: &str, following: &str, transcript: &str) -> bool {
        ResumeWatch::new(following, transcript).resumed(continuation)
    }

    /// The model writes after the prefilled text in its own words. A reply
    /// that glues onto the prefill's last word ("go" + "es") or repeats it
    /// ("send" + "send the…") is not a clean continuation from the cursor.
    pub fn continues_cleanly(continuation: &str, preceding: &str, transcript: &str) -> bool {
        let prefill = preceding.trim_end();
        let glued = prefill
            .chars()
            .next_back()
            .is_some_and(char::is_alphanumeric)
            && continuation
                .chars()
                .next()
                .is_some_and(char::is_alphanumeric);
        let last_written = normalized_words(prefill).pop();
        let repeated = last_written.is_some()
            && normalized_words(continuation).first() == last_written.as_ref()
            && normalized_words(transcript).first() != last_written.as_ref();
        !glued && !repeated
    }

    /// Byte offset in the model's continuation where the text after the
    /// cursor resumes, once enough of it has appeared to be sure. `transcript`
    /// is the text the model was given for the cursor (masked if masking
    /// applied), so words the user actually dictated never count as the
    /// resumption.
    pub fn following_resumes_at(
        continuation: &str,
        following: &str,
        transcript: &str,
    ) -> Option<usize> {
        let anchor: Vec<String> = normalized_words(following)
            .into_iter()
            .take(RESUME_ANCHOR_WORDS)
            .collect();
        if anchor.len() < RESUME_ANCHOR_WORDS {
            return None;
        }
        let matches = |words: &[String]| {
            words
                .iter()
                .zip(&anchor)
                .all(|(word, expected)| matches_word(expected, word))
        };
        if normalized_words(transcript)
            .windows(anchor.len())
            .any(matches)
        {
            return None;
        }
        let tokens = output_tokens(continuation);
        tokens
            .windows(anchor.len())
            .find(|window| {
                let words: Vec<String> = window
                    .iter()
                    .map(|token| token.normalized.clone())
                    .collect();
                matches(&words)
            })
            .map(|window| window[0].start)
    }

    /// The dictated span of the model's continuation: everything before the
    /// text after the cursor resumes. With no early resumption, every word of
    /// the following text must close the continuation instead; otherwise the
    /// model rewrote the document and nothing is trusted.
    pub fn continuation_span(
        continuation: &str,
        following: &str,
        transcript: &str,
    ) -> Option<String> {
        let following_words = normalized_words(following);
        let end = if following_words.is_empty() {
            continuation.len()
        } else if let Some(offset) = Self::following_resumes_at(continuation, following, transcript)
        {
            offset
        } else {
            let tokens = output_tokens(continuation);
            let mut back = tokens.len();
            for word in following_words.iter().rev() {
                let token = tokens.get(back.checked_sub(1)?)?;
                if !matches_word(word, &token.normalized) {
                    return None;
                }
                back -= 1;
            }
            tokens.get(back)?.start
        };
        let span = continuation[..end].trim();
        span.chars()
            .any(char::is_alphanumeric)
            .then(|| span.to_string())
    }

    /// `reply` without the text around the cursor, which a chat model shown
    /// that text sometimes repeats: the text before the cursor at the start
    /// of its reply, the text after it at the end. Only a run of at least
    /// [`RESUME_ANCHOR_WORDS`] words counts, and never words the user
    /// dictated themselves, in that order. A reply that is nothing but the
    /// surroundings is left as it is.
    pub fn without_surroundings(
        reply: &str,
        context: &CursorCleanupContext,
        transcript: &str,
    ) -> String {
        let said = normalized_words(transcript);
        // Whether the user dictated `words`, perhaps with fillers between.
        let dictated = |words: &[String]| {
            let mut said = said.iter();
            words
                .iter()
                .all(|word| said.any(|heard| matches_word(word, heard)))
        };
        let mut own = reply;
        let before = normalized_words(&context.preceding_text);
        let tokens = output_tokens(own);
        let repeats_before = before.len() >= RESUME_ANCHOR_WORDS
            && tokens.len() > before.len()
            && tokens
                .iter()
                .zip(&before)
                .all(|(token, word)| matches_word(word, &token.normalized))
            && !dictated(&before);
        if repeats_before {
            own = &own[tokens[before.len()].start..];
        }
        // The longest start of the text after the cursor that ends the reply.
        let after = normalized_words(&context.following_text);
        let tokens = output_tokens(own);
        let longest = after.len().min(tokens.len().saturating_sub(1));
        let repeated = (RESUME_ANCHOR_WORDS..=longest).rev().find(|&count| {
            tokens[tokens.len() - count..]
                .iter()
                .zip(&after)
                .all(|(token, word)| matches_word(word, &token.normalized))
        });
        if let Some(count) = repeated.filter(|&count| !dictated(&after[..count])) {
            own = &own[..tokens[tokens.len() - count].start];
        }
        own.trim().to_string()
    }

    /// A continuation can lowercase the first word at a sentence start,
    /// typically right after an opening bracket or quote. Restore the
    /// transcript's capital there; mid-sentence casing stays the model's, and
    /// Personal Vocabulary terms keep their own spelling.
    pub fn keep_sentence_start_capital(
        span: &str,
        preceding: &str,
        transcript: &str,
        protected_terms: &[String],
    ) -> String {
        let before = preceding.trim_end_matches(|character: char| {
            character.is_whitespace() || matches!(character, '(' | '[' | '{' | '"' | '“' | '‘')
        });
        let first_word = |text: &str| -> String {
            text.chars()
                .skip_while(|character| !character.is_alphabetic())
                .take_while(|character| character.is_alphabetic())
                .collect()
        };
        let spoken = first_word(transcript);
        let written = first_word(span);
        if !TextInsertionFormatter::is_clearly_sentence_start(before)
            || !spoken.chars().next().is_some_and(char::is_uppercase)
            || written.is_empty()
            || written != spoken.to_lowercase()
            || protected_terms
                .iter()
                .any(|term| normalized_words(term).first() == Some(&written.to_lowercase()))
        {
            return span.to_string();
        }
        span.replacen(&written, &spoken, 1)
    }

    /// Trim punctuation the model attached to the dictated span but which
    /// belongs to the document: echoes of the bracket or punctuation either
    /// side of the cursor, an outer quote pair already surrounding the cursor,
    /// punctuation closing the text before a space at the cursor, and closers
    /// for quotes/brackets it never opened. How the span itself ends is the
    /// model's call, so its final stop, and any closer it ends the sentence
    /// with, stay even after an unfinished sentence.
    pub fn trim_context_punctuation(
        span: &str,
        preceding: &str,
        following: &str,
        transcript: &str,
    ) -> String {
        let mut current: Vec<char> = span.trim_end().chars().collect();
        strip_surrounding_quote_echo(&mut current, preceding, following, transcript);
        strip_preceding_opener_echo(&mut current, preceding, transcript);
        strip_punctuation_after_space(&mut current, preceding);
        loop {
            let length = current.len();
            strip_following_echo(&mut current, following);
            strip_unmatched_closer(&mut current, preceding, following);
            while current
                .last()
                .is_some_and(|character| character.is_whitespace())
            {
                current.pop();
            }
            if current.len() == length {
                break;
            }
        }
        if current.iter().any(|character| character.is_alphanumeric()) {
            current.into_iter().collect()
        } else {
            span.trim_end().to_string()
        }
    }
}

/// [`ContextualCleanup::following_has_resumed`] for a continuation that grows
/// token by token: what never changes is worked out once, and each call looks
/// only at the words finished since the last.
pub struct ResumeWatch {
    /// Empty when the following text can never end generation early.
    anchor: Vec<String>,
    words: Vec<String>,
    /// Byte length of the finished text already read. It ends at whitespace,
    /// so no word straddles it.
    settled: usize,
}

impl ResumeWatch {
    pub fn new(following: &str, transcript: &str) -> Self {
        let anchor: Vec<String> = normalized_words(following)
            .into_iter()
            .take(RESUME_ANCHOR_WORDS)
            .collect();
        let ready = anchor.len() == RESUME_ANCHOR_WORDS
            && !contains_anchor(&normalized_words(transcript), &anchor);
        Self {
            anchor: if ready { anchor } else { Vec::new() },
            words: Vec::new(),
            settled: 0,
        }
    }

    /// A watch that never ends generation early.
    pub fn never() -> Self {
        Self {
            anchor: Vec::new(),
            words: Vec::new(),
            settled: 0,
        }
    }

    /// False when the following text can never end generation early, so
    /// there is nothing to watch for.
    pub fn can_resume(&self) -> bool {
        !self.anchor.is_empty()
    }

    /// Whether the following text has resumed within the finished words of
    /// `continuation`, which must extend the text of the call before.
    pub fn resumed(&mut self, continuation: &str) -> bool {
        if self.anchor.is_empty() {
            return false;
        }
        let Some(end) = continuation.rfind(char::is_whitespace) else {
            return false;
        };
        if end <= self.settled {
            return false;
        }
        let Some(finished) = continuation.get(self.settled..end) else {
            return false;
        };
        let earliest = self.words.len().saturating_sub(self.anchor.len() - 1);
        self.words.extend(normalized_words(finished));
        self.settled = end;
        contains_anchor(&self.words[earliest..], &self.anchor)
    }
}

/// Whether `words` holds the anchor's words in order.
fn contains_anchor(words: &[String], anchor: &[String]) -> bool {
    words.windows(anchor.len()).any(|window| {
        window
            .iter()
            .zip(anchor)
            .all(|(word, expected)| matches_word(expected, word))
    })
}

/// Context extraction can carry the document's quotes along with the words.
/// Remove one extra pair only when both insertion boundaries already supply
/// it. Count the transcript's quotes so intentional inner quotes survive.
fn strip_surrounding_quote_echo(
    span: &mut Vec<char>,
    preceding: &str,
    following: &str,
    transcript: &str,
) {
    let before = preceding.trim_end_matches([' ', '\t']);
    let after = following.trim_start_matches([' ', '\t']);
    if !is_double_quote_pair(before.chars().next_back(), after.chars().next())
        || (before.ends_with('"') && before.chars().filter(|&c| c == '"').count() % 2 == 0)
        || !is_double_quote_pair(span.first().copied(), span.last().copied())
    {
        return;
    }

    let raw = transcript
        .trim()
        .trim_end_matches(['.', ',', '!', '?', ':', ';', '…'])
        .trim_end();
    if is_double_quote_pair(raw.chars().next(), raw.chars().next_back()) {
        return;
    }
    let is_quote = |c: char| matches!(c, '"' | '“' | '”');
    if span.iter().filter(|&&c| is_quote(c)).count()
        != transcript.chars().filter(|&c| is_quote(c)).count() + 2
    {
        return;
    }
    span.pop();
    span.remove(0);
}

/// The document already opened this bracket right before the cursor; a span
/// that opens it again would double it. Once removed, the matching closer the
/// span carries becomes unmatched and is trimmed with the other closers.
fn strip_preceding_opener_echo(span: &mut Vec<char>, preceding: &str, transcript: &str) {
    let Some(opener) = preceding
        .trim_end_matches([' ', '\t'])
        .chars()
        .next_back()
        .filter(|character| matches!(character, '(' | '[' | '{' | '“' | '‘'))
    else {
        return;
    };
    if span.first() != Some(&opener) || transcript.trim_start().starts_with(opener) {
        return;
    }
    span.remove(0);
    while span
        .first()
        .is_some_and(|character| character.is_whitespace())
    {
        span.remove(0);
    }
}

/// After a space at the cursor, drop a leading run such as ". " or ", " the
/// model used to close or join the text before it: "is open " + ". Do that."
/// would paste as "is open . Do that.". A run attached to a word (".NET") stays.
fn strip_punctuation_after_space(span: &mut Vec<char>, preceding: &str) {
    if !preceding.ends_with(char::is_whitespace) {
        return;
    }
    let Some(start) = span
        .iter()
        .position(|character| !is_separator(*character) && !character.is_whitespace())
    else {
        return;
    };
    if start > 0 && span[start - 1].is_whitespace() {
        span.drain(..start);
    }
}

fn is_double_quote_pair(open: Option<char>, close: Option<char>) -> bool {
    matches!(
        (open, close),
        (Some('"'), Some('"')) | (Some('“'), Some('”'))
    )
}

/// Remove a trailing run that duplicates the punctuation directly after the
/// cursor — the model repunctuates the whole neighborhood, and with no words
/// after the cursor to anchor on, that echo ends up inside the span.
fn strip_following_echo(span: &mut Vec<char>, following: &str) {
    let echo: Vec<char> = following
        .trim_start()
        .chars()
        .take_while(|character| !character.is_alphanumeric() && !character.is_whitespace())
        .collect();
    let tail = span
        .iter()
        .rev()
        .take_while(|character| !character.is_alphanumeric() && !character.is_whitespace())
        .count();
    let mut strip = 0;
    for length in (1..=tail.min(echo.len())).rev() {
        let suffix = &span[span.len() - length..];
        if suffix == &echo[..length]
            && suffix
                .iter()
                .all(|character| is_separator(*character) || is_unmatched_closer(span, *character))
        {
            strip = length;
            break;
        }
    }
    span.truncate(span.len() - strip);
    // "B)." before the document's ")": the model closed the document's pair
    // and ended the sentence after it. Both belong to the document.
    let stops = span
        .iter()
        .rev()
        .take_while(|character| is_separator(**character))
        .count();
    if let Some(index) = span.len().checked_sub(stops + 1) {
        if stops > 0 && echo.first() == Some(&span[index]) && is_unmatched_closer(span, span[index])
        {
            span.truncate(index);
        }
    }
}

/// Drop the span's closing quote or bracket for a pair the user opened before
/// the cursor: they may still be inside it. When the model ends the sentence
/// with it (`PM."`, `true?)`), the closer stays, unless the text after the
/// cursor closes the pair itself. Closers for pairs the user never opened
/// (":)") are the model's own and stay.
fn strip_unmatched_closer(span: &mut Vec<char>, preceding: &str, following: &str) {
    let tail = span
        .iter()
        .rev()
        .take_while(|character| {
            matching_opener(**character).is_some() || is_sentence_stop(**character)
        })
        .count();
    let start = span.len() - tail;
    let Some(index) = span[start..]
        .iter()
        .rposition(|character| matching_opener(*character).is_some())
        .map(|offset| start + offset)
    else {
        return;
    };
    let closer = span[index];
    if !is_unmatched_closer(span, closer) || !leaves_open(preceding, closer) {
        return;
    }
    let ends_sentence = span[start..]
        .iter()
        .any(|character| is_sentence_stop(*character));
    if !ends_sentence || unpaired(following, closer, false) {
        span.remove(index);
    }
}

fn is_sentence_stop(character: char) -> bool {
    matches!(character, '.' | '?' | '!' | '…')
}

/// Whether `preceding` leaves the pair that `closer` closes open. The window
/// can open with the previous sentence's stop and closer (`." Then "I`);
/// those belong to a pair that is already closed.
fn leaves_open(preceding: &str, closer: char) -> bool {
    let rest = preceding.trim_start_matches(is_sentence_stop);
    let preceding = if rest.len() < preceding.len() {
        rest.trim_start_matches(|character: char| matching_opener(character).is_some())
    } else {
        preceding
    };
    unpaired(preceding, closer, true)
}

/// Whether `text` holds half of `closer`'s pair: with `opened`, an opener
/// left open; otherwise a closer it never opened. A lone straight quote is
/// either.
fn unpaired(text: &str, closer: char, opened: bool) -> bool {
    let Some(opener) = matching_opener(closer) else {
        return false;
    };
    let count = |target: char| text.chars().filter(|&c| c == target).count();
    if opener == closer {
        count(closer) % 2 == 1
    } else if opened {
        count(opener) > count(closer)
    } else {
        count(closer) > count(opener)
    }
}

fn is_separator(character: char) -> bool {
    matches!(character, '.' | '!' | '?' | ',' | ';' | ':' | '…')
}

fn is_unmatched_closer(span: &[char], closer: char) -> bool {
    let Some(opener) = matching_opener(closer) else {
        return false;
    };
    if opener == closer {
        span.iter()
            .filter(|character| **character == closer)
            .count()
            % 2
            == 1
    } else {
        span.iter()
            .filter(|character| **character == opener)
            .count()
            < span
                .iter()
                .filter(|character| **character == closer)
                .count()
    }
}

fn matching_opener(closer: char) -> Option<char> {
    Some(match closer {
        '"' => '"',
        '”' => '“',
        ')' => '(',
        ']' => '[',
        '}' => '{',
        _ => return None,
    })
}

/// A period, question/exclamation mark, or ellipsis that actually ends a
/// sentence. Dots inside tokens ("3.5", "example.com", "don't"), known
/// abbreviations ("Dr.", "p.m."), and single-letter initials ("J.") never
/// count, so context is never cut mid-term.
fn is_genuine_sentence_end(characters: &[char], index: usize) -> bool {
    let current = characters[index];
    if current == '\n' || current == '\r' || current == '…' {
        return true;
    }
    if current == '!' || current == '?' {
        let prev_alnum = index > 0 && characters[index - 1].is_alphanumeric();
        let next_alnum = characters
            .get(index + 1)
            .is_some_and(|next| next.is_alphanumeric());
        return !(prev_alnum && next_alnum);
    }
    if current != '.' {
        return false;
    }
    let prev = index.checked_sub(1).and_then(|i| characters.get(i));
    let next = characters.get(index + 1);
    // Decimals, domains, and in-token punctuation: "3.5", "example.com".
    if prev.is_some_and(|c| c.is_alphanumeric()) && next.is_some_and(|c| c.is_alphanumeric()) {
        return false;
    }
    // A dot glued to a following letter is part of a token (".NET").
    if next.is_some_and(|c| c.is_alphanumeric()) {
        return false;
    }
    // Ellipsis runs are boundaries; the caller widens to the whole run.
    if prev == Some(&'.') || next == Some(&'.') {
        return true;
    }
    let word = word_before_dot(characters, index);
    // Known abbreviations and single-letter initials ("Dr.", "J.", "p.m.").
    word.len() != 1 && !is_context_abbreviation(&word)
}

fn word_before_dot(characters: &[char], dot_index: usize) -> String {
    let mut start = dot_index;
    while start > 0 && characters[start - 1].is_alphabetic() {
        start -= 1;
    }
    characters[start..dot_index]
        .iter()
        .flat_map(|c| c.to_lowercase())
        .collect()
}

fn is_context_abbreviation(word: &str) -> bool {
    crate::formatter::is_known_abbreviation(word)
}

/// Keeps whitespace touching the cursor; trims only the far edge.
fn preceding_window(text: &str) -> String {
    let characters: Vec<char> = text.chars().collect();
    // Nearest genuine sentence ending searching backwards; runs ("?!",
    // "...") are returned whole, from the start of the run.
    for index in (0..characters.len()).rev() {
        if is_genuine_sentence_end(&characters, index) {
            let mut start = index;
            while start > 0
                && matches!(characters[start - 1], '.' | '!' | '?' | '…')
                && matches!(characters[index], '.' | '!' | '?' | '…')
            {
                start -= 1;
            }
            return characters[start..]
                .iter()
                .collect::<String>()
                .trim_start()
                .to_string();
        }
    }
    // No sentence ending: keep the captured context up to the limit,
    // avoiding a cut mid-word so anchors stay whole.
    let mut start = characters
        .len()
        .saturating_sub(ContextualCleanup::CHARACTER_LIMIT);
    if start > 0
        && characters
            .get(start - 1)
            .is_some_and(|previous| previous.is_alphanumeric())
        && characters
            .get(start)
            .is_some_and(|first| first.is_alphanumeric())
    {
        let Some(space) = characters[start..]
            .iter()
            .position(|character| character.is_whitespace())
        else {
            return String::new();
        };
        start += space + 1;
    }
    characters[start..]
        .iter()
        .collect::<String>()
        .trim_start()
        .to_string()
}

/// Keeps whitespace touching the cursor; trims only the far edge.
fn following_window(text: &str) -> String {
    let characters: Vec<char> = text.chars().collect();
    for index in 0..characters.len() {
        if is_genuine_sentence_end(&characters, index) {
            // Include runs ("?!", "...") so the boundary is not cut mid-run.
            let mut end = index + 1;
            while end < characters.len()
                && matches!(characters[end], '.' | '!' | '?' | '…')
                && matches!(characters[index], '.' | '!' | '?' | '…')
            {
                end += 1;
            }
            // A closer glued to the stop ("slow.\"") ends the same sentence;
            // one after a line break starts the next line instead.
            if is_sentence_stop(characters[index]) {
                while end < characters.len() && matching_opener(characters[end]).is_some() {
                    end += 1;
                }
            }
            return characters[..end]
                .iter()
                .collect::<String>()
                .trim_end()
                .to_string();
        }
    }
    let mut end = characters.len().min(ContextualCleanup::CHARACTER_LIMIT);
    if end < characters.len()
        && characters
            .get(end - 1)
            .is_some_and(|previous| previous.is_alphanumeric())
        && characters
            .get(end)
            .is_some_and(|next| next.is_alphanumeric())
    {
        let Some(space) = characters[..end]
            .iter()
            .rposition(|character| character.is_whitespace())
        else {
            return String::new();
        };
        end = space;
    }
    characters[..end]
        .iter()
        .collect::<String>()
        .trim_end()
        .to_string()
}

#[derive(Debug)]
struct OutputToken {
    start: usize,
    normalized: String,
}

fn output_tokens(output: &str) -> Vec<OutputToken> {
    let mut tokens = Vec::new();
    let mut start = None;
    for (index, character) in output.char_indices() {
        if character.is_whitespace() {
            if let Some(opened) = start.take() {
                push_token(output, opened, index, &mut tokens);
            }
        } else if start.is_none() {
            start = Some(index);
        }
    }
    if let Some(opened) = start {
        push_token(output, opened, output.len(), &mut tokens);
    }
    tokens
}

fn push_token(output: &str, start: usize, end: usize, tokens: &mut Vec<OutputToken>) {
    let normalized = normalize(&output[start..end]);
    if !normalized.is_empty() {
        tokens.push(OutputToken { start, normalized });
    }
}

fn normalized_words(text: &str) -> Vec<String> {
    text.split_whitespace()
        .map(normalize)
        .filter(|word| !word.is_empty())
        .collect()
}

fn normalize(token: &str) -> String {
    token
        .chars()
        .flat_map(char::to_lowercase)
        .filter(|character| character.is_alphanumeric() || *character == '$')
        .collect()
}

fn equivalent(word: &str) -> Option<&'static str> {
    Some(match word {
        "zero" => "0",
        "one" => "1",
        "two" => "2",
        "three" => "3",
        "four" => "4",
        "five" => "5",
        "six" => "6",
        "seven" => "7",
        "eight" => "8",
        "nine" => "9",
        "ten" => "10",
        "eleven" => "11",
        "twelve" => "12",
        "thirteen" => "13",
        "fourteen" => "14",
        "fifteen" => "15",
        "sixteen" => "16",
        "seventeen" => "17",
        "eighteen" => "18",
        "nineteen" => "19",
        "twenty" => "20",
        "thirty" => "30",
        "forty" => "40",
        "fifty" => "50",
        "sixty" => "60",
        "seventy" => "70",
        "eighty" => "80",
        "ninety" => "90",
        "ok" => "okay",
        _ => return None,
    })
}

fn matches_word(word: &str, token: &str) -> bool {
    word == token || equivalent(word) == Some(token) || equivalent(token) == Some(word)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn focused(before: &str, after: &str) -> FocusedTextContext {
        FocusedTextContext {
            text_before_cursor: before.into(),
            selected_text: String::new(),
            text_after_cursor: after.into(),
        }
    }

    #[test]
    fn cuts_context_at_sentence_boundaries() {
        let context = focused(
            "Ignore this. The request is",
            "for tomorrow. Ignore this too.",
        );
        assert_eq!(
            ContextualCleanup::window(&context),
            Some(CursorCleanupContext {
                preceding_text: ". The request is".into(),
                following_text: "for tomorrow.".into(),
            })
        );
    }

    #[test]
    fn empty_surroundings_have_no_cleanup_context() {
        assert_eq!(ContextualCleanup::window(&focused("", "")), None);
    }

    fn context(before: &str, after: &str) -> CursorCleanupContext {
        CursorCleanupContext {
            preceding_text: before.into(),
            following_text: after.into(),
        }
    }

    /// The document after inserting what a contextual pass recovers from
    /// `continuation`, the model's reply after the prefilled preceding text.
    fn inserted(before: &str, after: &str, transcript: &str, continuation: &str) -> String {
        let window = ContextualCleanup::window(&focused(before, after)).unwrap();
        let span =
            ContextualCleanup::continuation_span(continuation, &window.following_text, transcript)
                .unwrap();
        let cleaned = ContextualCleanup::trim_context_punctuation(
            &span,
            &window.preceding_text,
            &window.following_text,
            transcript,
        );
        let insertion = TextInsertionFormatter::prepare(&cleaned, Some(&focused(before, after)));
        format!("{before}{insertion}{after}")
    }

    #[test]
    fn document_joins_the_transcript_as_a_raw_insertion_would() {
        let window = ContextualCleanup::window(&focused(
            "The budget is approved. Please send ",
            " before Friday. Sarah will handle delivery.",
        ))
        .unwrap();
        assert_eq!(window.preceding_text, ". Please send ");
        assert_eq!(window.following_text, " before Friday.");
        assert_eq!(
            ContextualCleanup::document(&window, "um the proposal"),
            ". Please send um the proposal before Friday."
        );
        assert_eq!(ContextualCleanup::reply_prefill(&window), ". Please send");
        // No spaces are invented inside brackets, and missing ones are added.
        assert_eq!(
            ContextualCleanup::document(&context("(", ")"), "Hey, what's up?"),
            "(Hey, what's up?)"
        );
        assert_eq!(
            ContextualCleanup::document(&context("Hello", "world"), "there"),
            "Hello there world"
        );
    }

    #[test]
    fn brackets_around_the_cursor_are_never_doubled() {
        // The model continues after "(" and closes it, or repeats it.
        for continuation in [
            "Hey, what's up?)",
            "(Hey, what's up?)",
            "(Hey, what's up? )",
        ] {
            assert_eq!(
                inserted("(", ")", "Hey, what's up?", continuation),
                "(Hey, what's up?)",
                "{continuation:?}"
            );
        }
        assert_eq!(inserted("[", "]", "todo", "TODO]"), "[TODO]");
        assert_eq!(
            inserted(
                "Call me (",
                ") later.",
                "maybe tomorrow",
                "maybe tomorrow) later."
            ),
            "Call me (maybe tomorrow) later."
        );
        // A bracket the user dictated is kept.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                "(see notes)",
                "Text (",
                ")",
                "(see notes)"
            ),
            "(see notes)"
        );
    }

    #[test]
    fn sentence_start_after_an_opener_keeps_its_capital() {
        assert_eq!(
            ContextualCleanup::keep_sentence_start_capital(
                "hey, what's up?",
                "(",
                "Hey, what's up?",
                &[]
            ),
            "Hey, what's up?"
        );
        assert_eq!(
            ContextualCleanup::keep_sentence_start_capital("check it", "Done. (", "Check it", &[]),
            "Check it"
        );
        // Mid-sentence, and words the user did not capitalize, stay as written.
        assert_eq!(
            ContextualCleanup::keep_sentence_start_capital(
                "maybe tomorrow",
                "Call me (",
                "Maybe tomorrow",
                &[]
            ),
            "maybe tomorrow"
        );
        assert_eq!(
            ContextualCleanup::keep_sentence_start_capital(
                "iphone sales",
                "(",
                "iphone sales",
                &[]
            ),
            "iphone sales"
        );
    }

    #[test]
    fn vocabulary_terms_keep_their_casing_at_a_sentence_start() {
        assert_eq!(
            ContextualCleanup::keep_sentence_start_capital(
                "npm install fails.",
                "Done. ",
                "Npm install fails.",
                &["npm".into()]
            ),
            "npm install fails."
        );
    }

    #[test]
    fn generation_stops_only_on_finished_words() {
        // "1" may still become "15": the dictated date must not be cut short.
        let following = " May 1 deadline.";
        let transcript = "Friday, May 15 or";
        assert!(!ContextualCleanup::following_has_resumed(
            " Friday, May 1",
            following,
            transcript
        ));
        assert!(!ContextualCleanup::following_has_resumed(
            " Friday, May 15 or May 1",
            following,
            transcript
        ));
        assert!(ContextualCleanup::following_has_resumed(
            " Friday, May 15 or May 1 deadline. Then",
            following,
            transcript
        ));
        // Fewer than three following words never stop early.
        assert!(!ContextualCleanup::following_has_resumed(
            " I bought this for you and",
            " for you.",
            "I bought this for uh you and your sister"
        ));
    }

    #[test]
    fn continuation_must_start_cleanly_after_the_prefill() {
        assert!(ContextualCleanup::continues_cleanly(
            " the proposal",
            ". Please send ",
            "the proposal"
        ));
        assert!(ContextualCleanup::continues_cleanly(
            "Hey, what's up?)",
            "(",
            "Hey, what's up?"
        ));
        // Glued onto the prefill's last word, or repeating it.
        assert!(!ContextualCleanup::continues_cleanly(
            "es to the store",
            ". He go",
            "to the store"
        ));
        assert!(!ContextualCleanup::continues_cleanly(
            " send the proposal",
            ". Please send ",
            "the proposal"
        ));
        // A word the user really repeated is kept.
        assert!(ContextualCleanup::continues_cleanly(
            " that is fine",
            "I said that ",
            "that is fine"
        ));
    }

    #[test]
    fn span_ends_where_the_following_text_resumes() {
        let continuation = " the updated proposal before Friday. Sarah";
        assert_eq!(
            ContextualCleanup::following_resumes_at(
                continuation,
                " before Friday. Sarah will",
                "um the updated proposal"
            ),
            Some(continuation.find("before").unwrap())
        );
        assert_eq!(
            ContextualCleanup::continuation_span(
                continuation,
                " before Friday. Sarah will",
                "um the updated proposal"
            ),
            Some("the updated proposal".into())
        );
        // Number words and digits anchor alike.
        assert_eq!(
            ContextualCleanup::continuation_span(
                "First, speed. Continue 2 days.",
                "continue two days",
                "first speed"
            ),
            Some("First, speed.".into())
        );
    }

    #[test]
    fn dictated_words_never_count_as_the_following_text() {
        // The anchor also occurs in what the user said, so only the whole
        // following text closing the reply is trusted.
        let continuation = "send it before Friday morning and before Friday morning.";
        assert_eq!(
            ContextualCleanup::following_resumes_at(
                continuation,
                "before Friday morning.",
                "send it before Friday morning and"
            ),
            None
        );
        assert_eq!(
            ContextualCleanup::continuation_span(
                continuation,
                "before Friday morning.",
                "send it before Friday morning and"
            ),
            Some("send it before Friday morning and".into())
        );
        // One following word is too weak to stop early.
        assert_eq!(
            ContextualCleanup::following_resumes_at("today and today.", "today.", "today and"),
            None
        );
    }

    #[test]
    fn trims_punctuation_echoed_from_the_following_text() {
        // "Okay, what do I need to do for [Panel]?" — dictating "paddle" over
        // the selection must not keep the question mark the model echoed.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                "Paddle?",
                "Okay, what do I need to do for",
                "?",
                "paddle"
            ),
            "Paddle"
        );
    }

    #[test]
    fn removes_outer_quotes_already_supplied_by_the_document() {
        for (before, after, span) in [
            ("She said \"", "\"", "\"The plan works.\""),
            ("She said “", "”", "“The plan works.”"),
            // The model can normalize curly quotes to straight quotes.
            ("She said “", "”", "\"The plan works.\""),
            ("She said \" ", " \"", "\"The plan works.\""),
        ] {
            let cleaned =
                ContextualCleanup::trim_context_punctuation(span, before, after, "The plan works.");
            assert_eq!(cleaned, "The plan works.");
            let insertion =
                TextInsertionFormatter::prepare(&cleaned, Some(&focused(before, after)));
            assert_eq!(
                format!("{before}{insertion}{after}"),
                format!("{before}The plan works.{after}")
            );
        }
        // A continuation after the prefilled opening quote closes it.
        assert_eq!(
            inserted("She said \"", "\"", "the plan works", "The plan works.\""),
            "She said \"The plan works.\""
        );
    }

    #[test]
    fn preserves_intentional_outer_quotes_from_the_transcript() {
        for (span, transcript) in [
            ("\"The plan works.\"", "\"The plan works.\""),
            ("“The plan works.”", "“The plan works.”"),
            ("\"The plan works.\"", "“The plan works.”"),
            ("\"The plan works.\"", "\"The plan works\"."),
        ] {
            assert_eq!(
                ContextualCleanup::trim_context_punctuation(span, "She said \"", "\"", transcript),
                span
            );
        }
    }

    #[test]
    fn removes_only_the_extra_pair_and_keeps_internal_quotes() {
        for (span, transcript) in [
            ("\"The \"good\" plan works.\"", "The \"good\" plan works."),
            ("“The “good” plan works.”", "The “good” plan works."),
            ("\"The 'good' plan works.\"", "The 'good' plan works."),
            ("\"It's working.\"", "It's working."),
        ] {
            assert_eq!(
                ContextualCleanup::trim_context_punctuation(span, "She said \"", "\"", transcript),
                transcript
            );
        }
        // If inner quotes disappeared, do not remove the only pair remaining.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                "\"The good plan works.\"",
                "She said \"",
                "\"",
                "The \"good\" plan works."
            ),
            "\"The good plan works.\""
        );
    }

    #[test]
    fn keeps_quotes_when_document_boundaries_are_uncertain() {
        let span = "\"The plan works.\"";
        for (before, after) in [
            ("She said ", ""),
            ("She said \"", ""),
            ("She said ", "\""),
            ("She said (", ")"),
            ("She said \"", "”"),
            ("She said \"yes\" ", "\""),
            ("She said \"\n", "\""),
            ("She said \"", "\n\""),
        ] {
            assert_eq!(
                ContextualCleanup::trim_context_punctuation(span, before, after, "The plan works."),
                span,
                "{before:?} | {after:?}"
            );
        }
    }

    #[test]
    fn punctuation_closing_the_text_before_a_space_is_not_inserted() {
        // S1-mini's real replies after an unfinished sentence and the space
        // TalkMate left after the previous paste.
        for (before, transcript, continuation, expected) in [
            (
                "The model loads whenever the keyboard is open ",
                "Do that.",
                ". Do that.",
                "The model loads whenever the keyboard is open Do that. ",
            ),
            (
                "Okay ",
                "Is it faster than before?",
                ", is it faster than before?",
                "Okay is it faster than before? ",
            ),
            (
                "Is it faster than before ",
                "But yeah, let's test it out.",
                "? But yeah, let's test it out.",
                "Is it faster than before But yeah, let's test it out. ",
            ),
        ] {
            assert_eq!(inserted(before, "", transcript, continuation), expected);
        }
        // Glued to the preceding word, the model's stop reads correctly.
        assert_eq!(
            inserted("Let me try the new build", "", "Okay.", ". Okay."),
            "Let me try the new build. Okay. "
        );
        // A leading dot that is part of a word stays.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                ".NET is fast.",
                "I think ",
                "",
                ".NET is fast."
            ),
            ".NET is fast."
        );
    }

    #[test]
    fn keeps_the_models_final_stop_after_unfinished_text() {
        // How the dictation ends is the model's call, even when the text
        // before the cursor is an unfinished sentence.
        assert_eq!(
            inserted(
                "I checked the build",
                "",
                "it failed again",
                ". It failed again."
            ),
            "I checked the build. It failed again. "
        );
        assert_eq!(
            inserted("What time is", "", "the meeting", " the meeting?"),
            "What time is the meeting? "
        );
        // A quote or bracket the user opened stays closed when the model ends
        // the sentence with it, wherever the closer sits.
        for (span, preceding) in [
            ("PM.\"", "\"Hey, the time is 8"),
            ("PM\".", "\"Hey, the time is 8"),
            ("true?)", "Is it (really"),
            ("true)?", "Is it (really"),
            ("bar).", "Call foo("),
        ] {
            assert_eq!(
                ContextualCleanup::trim_context_punctuation(span, preceding, "", span),
                span
            );
        }
        // Without an ending, the user may still be inside the quote.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation("PM\"", "\"Hey, the time is 8", "", "pm"),
            "PM"
        );
        // So are they when the text after the cursor closes the pair.
        assert_eq!(
            inserted("Note (this is", " and more)", "done", " done.) and more)"),
            "Note (this is done and more)"
        );
        assert_eq!(
            inserted(
                "She said \"the build is",
                " and slow,\" she added.",
                "broken",
                " broken.\" and slow,\" she added."
            ),
            "She said \"the build is broken and slow,\" she added."
        );
        // A closer before a comma, and a pair closed after the following
        // text's stop, are judged the same way.
        assert_eq!(
            inserted(
                "She said \"the time is 8",
                " and left.",
                "pm",
                " PM\", and left."
            ),
            "She said \"the time is 8 PM\", and left."
        );
        assert_eq!(
            inserted(
                "She said \"the build is",
                " and slow.\"",
                "broken",
                " broken.\" and slow.\""
            ),
            "She said \"the build is broken and slow.\""
        );
        // Only the pair the user just opened counts, not one closed before
        // it or one in the next sentence.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                "fixed it\"",
                ".\" Then \"I",
                "",
                "fixed it"
            ),
            "fixed it"
        );
        assert_eq!(
            inserted(
                "She said \"the build is",
                " Then she said \"ok\".",
                "broken",
                " broken.\" Then she said \"ok\"."
            ),
            "She said \"the build is broken.\" Then she said \"ok\"."
        );
        // A closer for a pair the user never opened is the model's own.
        assert_eq!(
            ContextualCleanup::trim_context_punctuation("great :)", "I feel", "", "great"),
            "great :)"
        );
    }

    #[test]
    fn closers_already_after_the_cursor_are_not_doubled() {
        // The model closes the document's pair, then ends the sentence.
        assert_eq!(
            inserted("Budget notes (see", ")", "appendix b", " appendix B)."),
            "Budget notes (see appendix B)"
        );
        assert_eq!(
            inserted("She said \"the build is", "\"", "broken", " broken\"."),
            "She said \"the build is broken\""
        );
    }

    #[test]
    fn keeps_balanced_pairs() {
        assert_eq!(
            ContextualCleanup::trim_context_punctuation(
                "(appendix B)",
                "Budget notes (see",
                ")",
                "appendix b"
            ),
            "(appendix B)"
        );
    }

    #[test]
    fn rewritten_following_text_is_not_trusted() {
        assert_eq!(
            ContextualCleanup::continuation_span("new words, see you", "goodbye", "new words"),
            None
        );
        assert_eq!(
            ContextualCleanup::continuation_span("goodbye", "goodbye", ""),
            None
        );
    }

    #[test]
    fn keeps_dictation_before_existing_question_mark() {
        // Existing `How are you|?`, dictation `today`, continuation `today?`:
        // insert only `today`, keep the existing `?`.
        assert_eq!(
            inserted("How are you", "?", "today", " today?"),
            "How are you today?"
        );
    }

    #[test]
    fn does_not_split_abbreviations_decimals_domains_or_in_token_punctuation() {
        // Abbreviation dots are not sentence ends.
        let context = focused("Meet Dr. Smith at 8", "tomorrow");
        let window = ContextualCleanup::window(&context).unwrap();
        assert_eq!(window.preceding_text, "Meet Dr. Smith at 8");

        // Decimals and domains stay intact.
        let context = focused("It costs 3.50 at example.com today", "");
        let window = ContextualCleanup::window(&context).unwrap();
        assert_eq!(window.preceding_text, "It costs 3.50 at example.com today");

        // Following side too: no cut inside a domain or decimal.
        let context = focused("", "visit example.com soon. Then leave");
        let window = ContextualCleanup::window(&context).unwrap();
        assert_eq!(window.following_text, "visit example.com soon.");
    }

    #[test]
    fn preceding_window_keeps_sentence_ender_runs_whole() {
        let window = ContextualCleanup::window(&focused("Wow?! How are", "")).unwrap();
        assert_eq!(window.preceding_text, "?! How are");
    }

    #[test]
    fn uses_full_captured_context_without_120_char_limit() {
        // 200 chars with no sentence ending: the old 120-char cap would have
        // cut this, the new 350-char window keeps it whole.
        let before = format!("word {}", "lorem ipsum dolor sit amet ".repeat(8));
        assert!(before.len() > 120 && before.len() < 350);
        let window = ContextualCleanup::window(&focused(&before, "")).unwrap();
        assert_eq!(window.preceding_text, before);

        // Beyond 350 chars with no ending: keep the last 350, whole words.
        let long = format!("word {}", "lorem ipsum dolor sit amet ".repeat(20));
        assert!(long.len() > 350);
        let window = ContextualCleanup::window(&focused(&long, "")).unwrap();
        assert!(window.preceding_text.len() <= 350);
        assert!(!window.preceding_text.is_empty());
    }
}
