//! Splits a long transcript into pieces a cleanup model can clean one at a
//! time. A model that was trained on short text loses its place in a long
//! one: it drops passages, or repeats earlier ones until it is stopped (see
//! `CleanupModel::words_per_pass`).

/// Pieces of at most `max_words` words that together hold all of `text`, in
/// order. Text within the limit comes back as one piece. Longer text is cut at
/// the first sentence end past an even share of the words, so the last piece
/// is not a stub; a stretch with no sentence end inside the limit is cut
/// between words.
pub fn split_into_pieces(text: &str, max_words: usize) -> Vec<&str> {
    let max_words = max_words.max(1);
    let total = text.split_whitespace().count();
    // An even share of the words, for the fewest pieces that fit.
    let share = total.div_ceil(total.div_ceil(max_words).max(1));
    cut(text, max_words, share)
}

/// Pieces like those of [`split_into_pieces`], but cut past nine tenths of
/// the limit however long the text is. Words added at the end then never move
/// an earlier cut, so every piece but the last can be cleaned while the user
/// still speaks (see `super::clean_ahead`).
pub fn split_steadily(text: &str, max_words: usize) -> Vec<&str> {
    let max_words = max_words.max(1);
    cut(text, max_words, (max_words * 9).div_ceil(10))
}

/// Cuts `text` at the first sentence end past `share` words, or at the last
/// one before `max_words`.
fn cut(text: &str, max_words: usize, share: usize) -> Vec<&str> {
    let text = text.trim();
    if text.split_whitespace().count() <= max_words {
        return vec![text];
    }

    let mut pieces = Vec::new();
    let mut piece_start = 0;
    let mut words = 0;
    let mut previous_word_end = 0;
    // Where the open piece could end, as a byte offset and the piece's word
    // count there: at its last sentence end, or after an even share of words.
    let mut sentence_end: Option<(usize, usize)> = None;
    let mut share_end: Option<(usize, usize)> = None;
    for word in text.split_whitespace() {
        if words == max_words {
            let (end, kept) = sentence_end
                .or(share_end)
                .unwrap_or((previous_word_end, words));
            pieces.push(text[piece_start..end].trim());
            piece_start = end;
            words -= kept;
            (sentence_end, share_end) = (None, None);
        }
        words += 1;
        // `word` is a slice of `text`, so this is its byte offset there.
        let word_end = word.as_ptr() as usize - text.as_ptr() as usize + word.len();
        previous_word_end = word_end;
        if words == share {
            share_end = Some((word_end, words));
        }
        if ends_sentence(word) {
            if words >= share {
                pieces.push(text[piece_start..word_end].trim());
                piece_start = word_end;
                words = 0;
                (sentence_end, share_end) = (None, None);
            } else {
                sentence_end = Some((word_end, words));
            }
        }
    }
    if words > 0 {
        pieces.push(text[piece_start..].trim());
    }
    pieces
}

/// Punctuation that ends or joins a sentence. How one piece runs into the
/// next is decided when the next is cleaned, so this is left for then.
const STOPS: [char; 7] = ['.', ',', '!', '?', ';', ':', '…'];

/// A cleaned piece without its closing punctuation, for the model to
/// continue: it then ends the sentence, joins it to the next, or starts the
/// next list item, as it would in one unbroken pass.
pub fn open_end(piece: &str) -> &str {
    piece.trim_end().trim_end_matches(STOPS)
}

/// The text of a continuation, without the punctuation it opens with: that
/// closes the piece before it.
pub fn own_text(continuation: &str) -> &str {
    continuation.trim_start_matches(|character: char| {
        STOPS.contains(&character) || character.is_whitespace()
    })
}

/// Adds a piece the model wrote as the continuation of `joined`, after the
/// whitespace (`gap`) it put between the two. Its opening punctuation
/// replaces the punctuation `joined` closed with.
pub fn join_continued(joined: &mut String, gap: &str, continuation: &str) {
    joined.truncate(open_end(joined).len());
    joined.push_str(if gap.matches('\n').count() > 1 {
        "\n\n"
    } else if gap.contains('\n') {
        "\n"
    } else if gap.is_empty() {
        ""
    } else {
        " "
    });
    joined.push_str(continuation);
}

/// Adds a piece that was cleaned on its own. Where it, or the text before
/// it, is laid out in lines (paragraphs or a list), a paragraph break keeps
/// that layout intact; otherwise one piece reads on into the next.
pub fn join_separate(joined: &mut String, piece: &str) {
    if !joined.is_empty() {
        // The paragraph the piece follows, not the whole text before it.
        let before = joined.rsplit("\n\n").next().unwrap_or("");
        let lines = before.contains('\n') || piece.contains('\n');
        joined.push_str(if lines { "\n\n" } else { " " });
    }
    joined.push_str(piece);
}

/// Whether `word` closes a sentence, allowing for a closing quote or bracket.
fn ends_sentence(word: &str) -> bool {
    word.trim_end_matches(['"', '\'', ')', ']', '”', '’'])
        .ends_with(['.', '?', '!', '…'])
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sentence(words: usize) -> String {
        let mut text = vec!["word"; words].join(" ");
        text.push('.');
        text
    }

    #[test]
    fn text_within_the_limit_stays_whole() {
        assert_eq!(
            split_into_pieces("  One two. Three four.  ", 4),
            ["One two. Three four."]
        );
    }

    #[test]
    fn long_text_is_cut_at_sentence_ends() {
        // Seven 10-word sentences against a limit of 30 need three pieces.
        let text = vec![sentence(10); 7].join(" ");
        let pieces = split_into_pieces(&text, 30);
        let sizes: Vec<usize> = pieces
            .iter()
            .map(|piece| piece.split_whitespace().count())
            .collect();
        assert_eq!(sizes, [30, 30, 10]);
        assert!(pieces.iter().all(|piece| piece.ends_with('.')));
        assert_eq!(pieces.join(" "), text);

        let text = vec![sentence(10); 8].join(" ");
        let sizes: Vec<usize> = split_into_pieces(&text, 30)
            .iter()
            .map(|piece| piece.split_whitespace().count())
            .collect();
        assert_eq!(sizes, [30, 30, 20]);
    }

    #[test]
    fn a_piece_that_reaches_the_limit_falls_back_to_its_last_sentence_end() {
        // 4 + 8 words overflow a limit of 10 before the second sentence ends.
        let text = format!("{} {} {}", sentence(4), sentence(8), sentence(3));
        assert_eq!(
            split_into_pieces(&text, 10),
            [sentence(4), sentence(8), sentence(3)]
        );
    }

    #[test]
    fn text_without_sentence_ends_is_cut_evenly_between_words() {
        // One word over the limit must not leave a one-word piece.
        for (total, expected) in [(11, vec![6, 5]), (25, vec![9, 9, 7])] {
            let text = vec!["wörd"; total].join(" ");
            let pieces = split_into_pieces(&text, 10);
            let sizes: Vec<usize> = pieces
                .iter()
                .map(|piece| piece.split_whitespace().count())
                .collect();
            assert_eq!(sizes, expected);
            assert_eq!(pieces.join(" "), text);
        }
    }

    #[test]
    fn words_added_at_the_end_never_move_a_steady_cut() {
        let text = (0..400)
            .map(|index| match index * index % 23 {
                0 | 7 => format!("w{index}."),
                _ => format!("w{index}"),
            })
            .collect::<Vec<_>>()
            .join(" ");
        let whole = split_steadily(&text, 30);
        assert!(whole.len() > 10);
        assert_eq!(whole.join(" "), text);
        for (end, _) in text.match_indices(' ') {
            let heard = split_steadily(&text[..end], 30);
            let settled = &heard[..heard.len() - 1];
            assert_eq!(settled, &whole[..settled.len()]);
        }
    }

    #[test]
    fn a_continuation_rewrites_the_punctuation_it_follows() {
        assert_eq!(open_end("1. One.\n2. Two. "), "1. One.\n2. Two");
        assert_eq!(own_text(".\n3. Three."), "3. Three.");
        // The next list item, a joined sentence, and a new paragraph.
        for (gap, continuation, expected) in [
            ("", ".\n3. Three.", "1. One.\n2. Two.\n3. Three."),
            (" ", "and three.", "1. One.\n2. Two and three."),
            ("", ", then three.", "1. One.\n2. Two, then three."),
            ("\n\n", "Three.", "1. One.\n2. Two\n\nThree."),
        ] {
            let mut joined = String::from("1. One.\n2. Two.");
            join_continued(&mut joined, gap, continuation);
            assert_eq!(joined, expected);
        }
    }

    #[test]
    fn separate_pieces_join_with_a_paragraph_break_only_beside_laid_out_text() {
        let mut joined = String::new();
        for piece in ["One.", "Two:\n- a\n- b", "Three.", "Four."] {
            join_separate(&mut joined, piece);
        }
        assert_eq!(joined, "One.\n\nTwo:\n- a\n- b\n\nThree. Four.");
    }

    #[test]
    fn closing_quotes_and_line_breaks_do_not_hide_a_sentence_end() {
        let text = "He said \"go now.\"\nThen we left (quietly.) All done here";
        assert_eq!(
            split_into_pieces(text, 4),
            [
                "He said \"go now.\"",
                "Then we left (quietly.)",
                "All done here"
            ]
        );
    }
}
