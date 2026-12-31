//! The words safe to show between recognition passes. The final transcript
//! always bypasses this filter, including when Stop precedes the first pass.
use unicode_segmentation::UnicodeSegmentation;

#[derive(Default)]
pub struct Draft {
    words: Vec<(String, u64)>,
    shown: String,
    last: u64,
}

impl Draft {
    /// Time is monotonic milliseconds within this recording. Require a second
    /// reading, hold the newest word back and leave its neighbour's punctuation
    /// for the next update. A revision needs longer agreement than an addition.
    pub fn hear(&mut self, text: &str, now: u64) -> Option<String> {
        if now < self.last {
            return None;
        }
        self.last = now;
        let text = text.trim();
        // Keep intervening emoji and punctuation verbatim. Only a word
        // can advance the visible boundary.
        let words: Vec<_> = text.unicode_word_indices().collect();
        self.words = words
            .iter()
            .enumerate()
            .map(|(i, (_, word))| {
                let key = word.to_lowercase();
                let since = self
                    .words
                    .get(i)
                    .filter(|(old, _)| *old == key)
                    .map_or(now, |(_, t)| *t);
                (key, since)
            })
            .collect();
        let shown_words: Vec<String> = self.shown.unicode_words().map(str::to_lowercase).collect();
        let mut next = "";
        let mut next_word_count = 0;
        let mut diverged = false;
        let mut accepted_divergence = false;
        for (i, (&(start, word), (key, since))) in words
            .iter()
            .zip(&self.words)
            .take(words.len().saturating_sub(1))
            .enumerate()
        {
            if i < shown_words.len() && shown_words[i] != *key {
                diverged = true;
            }
            if now - *since < if diverged { 700 } else { 300 } {
                break;
            }
            if diverged {
                accepted_divergence = true;
            }
            next = &text[..start + word.len()];
            next_word_count = i + 1;
        }
        if next.is_empty() || self.shown.starts_with(next) {
            return None;
        }
        // A pause often toggles commas or capitals on every pass. Keep
        // those alone until the final transcript or the next addition,
        // and never shrink back to a prefix of the already-shown words.
        if !accepted_divergence && next_word_count <= shown_words.len() {
            return None;
        }
        self.shown = next.to_owned();
        Some(self.shown.clone())
    }
}

/// A single native replacement, relative to the beginning of the draft.
#[derive(Debug, PartialEq)]
pub struct Edit {
    pub offset: usize,
    pub length: usize,
    pub text: String,
}

/// Match unchanged words, punctuation and spaces. Apply backwards so UTF-16
/// offsets stay valid. Bound the alignment work for a long wholesale rewrite.
pub fn edits(old: &str, new: &str) -> Vec<Edit> {
    let a: Vec<_> = old.split_word_bounds().collect();
    let b: Vec<_> = new.split_word_bounds().collect();
    let prefix = a.iter().zip(&b).take_while(|(x, y)| x == y).count();
    let suffix = a[prefix..]
        .iter()
        .rev()
        .zip(b[prefix..].iter().rev())
        .take_while(|(x, y)| x == y)
        .count();
    let mut offset = a[..prefix].iter().map(|x| x.encode_utf16().count()).sum();
    let (a, b) = (&a[prefix..a.len() - suffix], &b[prefix..b.len() - suffix]);
    let (m, n) = (a.len(), b.len());
    if m.saturating_mul(n) > 65_536 || m == 0 || n == 0 {
        if m + n == 0 {
            return vec![];
        }
        return vec![Edit {
            offset,
            length: a.concat().encode_utf16().count(),
            text: b.concat(),
        }];
    }
    let mut common = vec![vec![0; n + 1]; m + 1];
    for i in (0..m).rev() {
        for j in (0..n).rev() {
            common[i][j] = if a[i] == b[j] {
                common[i + 1][j + 1] + 1
            } else {
                common[i + 1][j].max(common[i][j + 1])
            };
        }
    }
    let (mut i, mut j) = (0, 0);
    let mut result = Vec::new();
    while i < m || j < n {
        if i < m && j < n && a[i] == b[j] {
            offset += a[i].encode_utf16().count();
            i += 1;
            j += 1;
            continue;
        }
        let mut edit = Edit {
            offset,
            length: 0,
            text: String::new(),
        };
        while (i < m || j < n) && a.get(i) != b.get(j) {
            if j == n || (i < m && common[i + 1][j] >= common[i][j + 1]) {
                edit.length += a[i].encode_utf16().count();
                i += 1;
            } else {
                edit.text.push_str(b[j]);
                j += 1;
            }
        }
        offset += edit.length;
        result.push(edit);
    }
    result.reverse();
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delays_the_tail_punctuation_and_rapid_corrections() {
        let mut d = Draft::default();
        assert_eq!(d.hear("Try Open, Whisper", 0), None);
        assert_eq!(d.hear("Try Open, Whisper", 299), None);
        assert_eq!(
            d.hear("Try Open, Whisper", 300).as_deref(),
            Some("Try Open")
        );
        assert_eq!(
            d.hear("Try Open, Whisper today", 400).as_deref(),
            Some("Try Open, Whisper")
        );
        assert_eq!(d.hear("Try OpenWhispr today", 500), None);
        assert_eq!(d.hear("Try OpenWhispr today", 801), None);
        assert_eq!(d.hear("Old answer", 50), None);
        assert_eq!(
            d.hear("Try OpenWhispr today", 1200).as_deref(),
            Some("Try OpenWhispr")
        );
        assert_eq!(d.hear("Try", 1400), None);
    }

    #[test]
    fn no_punctuation_flicker_and_no_split_emoji() {
        let mut draft = Draft::default();
        draft.hear("Hi 👩🏽‍💻 there friend", 0);
        assert_eq!(
            draft.hear("Hi 👩🏽‍💻 there friend", 300).as_deref(),
            Some("Hi 👩🏽‍💻 there")
        );
        assert_eq!(draft.hear("Hi, 👩🏽‍💻 there friend", 800), None);
        // Earlier punctuation or casing changes must not stall new words to 700 ms.
        assert_eq!(
            draft.hear("Hi, 👩🏽‍💻 there friend today", 900).as_deref(),
            Some("Hi, 👩🏽‍💻 there friend")
        );
        let mut draft = Draft::default();
        draft.hear("你好世界。", 100);
        assert_eq!(draft.hear("你好世界。", 400).as_deref(), Some("你好世"));
    }

    #[test]
    fn earlier_comma_does_not_delay_subsequent_words_to_revision_threshold() {
        let mut draft = Draft::default();
        assert_eq!(draft.hear("Hello world foo", 0), None);
        assert_eq!(
            draft.hear("Hello world foo", 300).as_deref(),
            Some("Hello world")
        );
        // Comma added after "Hello" and a new word "bar" arrives.
        assert_eq!(
            draft.hear("Hello, world foo bar", 400).as_deref(),
            Some("Hello, world foo")
        );
        // Next word "bar" needs only 300 ms (at 700 ms), not 700 ms.
        assert_eq!(draft.hear("Hello, world foo bar baz", 650), None);
        assert_eq!(
            draft.hear("Hello, world foo bar baz", 700).as_deref(),
            Some("Hello, world foo bar")
        );
    }

    #[test]
    fn capitalization_change_with_unstable_revision_never_erases_displayed_words() {
        let mut draft = Draft::default();
        assert_eq!(draft.hear("Hello world today", 0), None);
        assert_eq!(
            draft.hear("Hello world today", 300).as_deref(),
            Some("Hello world")
        );
        // Capitalization flips on "Hello" while "there" has not reached 700 ms yet.
        assert_eq!(draft.hear("hello there friend", 400), None);
        assert_eq!(draft.hear("hello there friend", 1099), None);
        // Once "there" passes 700 ms, the revision applies cleanly.
        assert_eq!(
            draft.hear("hello there friend", 1100).as_deref(),
            Some("hello there")
        );
    }

    #[test]
    fn edits_keep_unchanged_words_and_count_utf16() {
        let old = "👩🏽‍💻 café Open Whisper today";
        let new = "👩🏽‍💻 café OpenWhispr today!";
        let changes = edits(old, new);
        assert_eq!(changes.len(), 2);
        assert_eq!(changes[1].offset, "👩🏽‍💻 café ".encode_utf16().count());
        for (a, b) in [
            (old, new),
            ("", new),
            (old, ""),
            ("e\u{301}👍🏾", "é👍"),
            ("你好世界", "您好世界！"),
            ("a a a", "a b a"),
        ] {
            let mut text = a.encode_utf16().collect::<Vec<_>>();
            for e in edits(a, b) {
                text.splice(e.offset..e.offset + e.length, e.text.encode_utf16());
            }
            assert_eq!(String::from_utf16(&text).unwrap(), b);
        }
        assert!(edits(new, new).is_empty());
    }
}
