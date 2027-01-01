//! Whether a model kept every passage of the text it cleaned. A cleanup model
//! can jump between two look-alike sentences and leave out, or write again,
//! all that is between them.

use std::collections::HashMap;

/// The fewest words in a row that count as a passage. Over 7,424 measured
/// passes, 11, 12 and 13 pick out the same replies. Any fewer also turns down
/// corrections a model carried out ("4:15, or wait, Tom finishes late, so make
/// it"), and more lets lost sentences through.
const PASSAGE_WORDS: usize = 12;

/// A run of this many words is only ever written again in error.
const REPEATED_WORDS: usize = 8;

/// Whether `reply` leaves out a passage of `source`, or holds one more.
pub fn differ(source: &str, reply: &str) -> bool {
    let (source, reply) = (words(source), words(reply));
    repeats(&source, &reply) || differ_in_length(&source, &reply)
}

/// Whether `reply` writes words of `source` again, perhaps in the place of
/// others, which leaves its length as it was.
fn repeats(source: &[String], reply: &[String]) -> bool {
    let mut times = HashMap::new();
    for run in source.windows(REPEATED_WORDS) {
        *times.entry(run).or_insert(0) += 1;
    }
    reply.windows(REPEATED_WORDS).any(|run| {
        times.get_mut(run).is_some_and(|left| {
            *left -= 1;
            *left < 0
        })
    })
}

/// Whether `reply` has a passage more or fewer than `source` in one place.
fn differ_in_length(source: &[String], reply: &[String]) -> bool {
    // `common[i][j]`: the most words that source[i..] and reply[j..] share in
    // order. Both are one piece long, so the table stays small.
    let mut common = vec![vec![0u16; reply.len() + 1]; source.len() + 1];
    for i in (0..source.len()).rev() {
        for j in (0..reply.len()).rev() {
            common[i][j] = if source[i] == reply[j] {
                common[i + 1][j + 1] + 1
            } else {
                common[i + 1][j].max(common[i][j + 1])
            };
        }
    }
    let (mut i, mut j) = (0, 0);
    // The words on each side since the last one they share.
    let (mut left_out, mut added) = (0usize, 0usize);
    while i < source.len() || j < reply.len() {
        if i < source.len() && j < reply.len() && source[i] == reply[j] {
            (left_out, added) = (0, 0);
            (i, j) = (i + 1, j + 1);
            continue;
        }
        if j == reply.len() || (i < source.len() && common[i + 1][j] >= common[i][j + 1]) {
            (i, left_out) = (i + 1, left_out + 1);
        } else {
            (j, added) = (j + 1, added + 1);
        }
        // Reworded text has words on both sides, so only the rest counts. A
        // run is judged where it ends.
        let ends = i < source.len() && j < reply.len() && source[i] == reply[j];
        if (ends || (i == source.len() && j == reply.len()))
            && left_out.abs_diff(added) >= PASSAGE_WORDS
        {
            return true;
        }
    }
    false
}

fn words(text: &str) -> Vec<String> {
    text.split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(str::to_lowercase)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A piece MiniDictate 01 was given, and the passage it left out: it went
    /// from the first "The new chairs arrive on" to the second.
    const BEFORE: &str = "Sales in Lisbon went up by 73 percent. Could you book a table for 7019 at the place near the Bristol office. One more thing. The new chairs arrive on";
    const LOST: &str = "Saturday and the old ones go to the school in Leeds. Do we have a budget for this. The number to remember is 6772. The kitchen needs new shelves. We tested TalkMate with 13 people in Bristol and only one of them got stuck. Okay. The new chairs arrive on";
    const AFTER: &str = "Tuesday and the old ones go to the school in Denver.";

    #[test]
    fn a_passage_skipped_between_look_alike_sentences_is_noticed() {
        let spoken = format!("{BEFORE} {LOST} {AFTER}");
        let skipped = format!("? {BEFORE} {AFTER}").replace("73 percent", "73%");
        assert!(differ(&spoken, &skipped));
        // The other way round, the passage was written twice.
        assert!(differ(&skipped, &spoken));
        // Left out at either end.
        assert!(differ(&spoken, LOST));
        assert!(differ(&spoken, BEFORE));
        assert!(differ(&spoken, ""));
    }

    #[test]
    fn a_passage_written_in_the_place_of_another_is_noticed() {
        let again = "Please check the door. Please check the window and the gate.";
        let spoken = format!(
            "Tom called on Thursday. Wei called again on Saturday from Leeds. {BEFORE} {again}"
        );
        let replaced = format!("{again} {BEFORE} {again}");
        assert!(differ(&spoken, &replaced));
        // Said twice, it is written twice.
        assert!(!differ(&replaced, &replaced));
    }

    #[test]
    fn cleaned_text_holds_every_passage() {
        for (source, reply) in [
            ("", ""),
            (
                "um so let's meet at 2:15 on Friday, actually make that 3:30, since Tom has, uh, an appointment",
                "Let's meet at 3:30, since Tom has an appointment.",
            ),
            (
                "number one call Sarah number two email Tom number three pay twenty five dollars",
                "1. Call Sarah\n2. Email Tom\n3. Pay $25",
            ),
        ] {
            assert!(!differ(source, reply), "{reply}");
        }
        let spoken = format!("{BEFORE} {LOST} {AFTER}");
        assert!(!differ(&spoken, &spoken.to_uppercase()));
    }
}
