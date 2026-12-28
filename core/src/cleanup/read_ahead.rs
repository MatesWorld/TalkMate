//! Reading ahead: while the user still speaks, a cleanup model that keeps
//! what it read (ServeMate's text models do) reads the start of the prompt
//! [`clean`] will give it, as far as the words heard so far settle it. At
//! release it then reads only what is new. Cleanup still builds its
//! prompt from the whole transcript, and the model keeps
//! only the part of what it read that the prompt starts with.
//!
//! The app gives the words heard so far, [`marked`] where they end, the same
//! way it gives a transcript to cleanup, so they are masked and laid out in
//! the document exactly as they will be. The prompt then stops a few words
//! before the mark: words next to the end can still change once the next
//! ones are heard.

use super::{clean, CleanupSettings, Completion, CursorCleanupContext};
use crate::{CleanupModel, WritingFormat};

/// Stands in for the words not heard yet. Letters only, so nothing on the
/// way to the prompt rewrites it, though it may be capitalized.
const MARK: &str = "qxzvkjq";

/// Words just before the mark that are not read ahead. Spoken Formatting,
/// spellings and vocabulary can join a word to the ones after it ("new
/// line"), and a word at the end of a window can still change.
const HELD_BACK_WORDS: usize = 2;

/// Live APIs can revise even apparently complete words. Only offer a prefix
/// shared by two growing snapshots, at word boundaries. The normal prompt
/// builder still holds back the last two words, and the model checks tokens
/// against the full final prompt. Never append generated text to a later turn.
#[derive(Default)]
pub struct LivePrefix {
    previous: String,
    offered: usize,
}

impl LivePrefix {
    pub fn update(&mut self, snapshot: &str) -> Option<String> {
        // Bound both retained text and speculative work on long streams.
        const STEP: usize = 8;
        const LIMIT: usize = 128;
        if self.offered >= LIMIT {
            return None;
        }
        let snapshot = snapshot.get(..snapshot.floor_char_boundary(4096))?;
        if snapshot == self.previous {
            return None;
        }
        let shared = self
            .previous
            .bytes()
            .zip(snapshot.bytes())
            .take_while(|(a, b)| a == b)
            .count();
        self.previous.clear();
        self.previous.push_str(snapshot);
        let common = &snapshot[..snapshot.floor_char_boundary(shared)];
        let mut words = common.split_whitespace().take(LIMIT);
        let mut count = 0;
        let mut end = 0;
        for word in &mut words {
            let at = word.as_ptr() as usize - snapshot.as_ptr() as usize + word.len();
            if !snapshot[at..].starts_with(char::is_whitespace) {
                break;
            }
            count += 1;
            end = at;
        }
        if count < self.offered + STEP {
            return None;
        }
        self.offered = count;
        Some(snapshot[..end].to_owned())
    }
}

/// `heard`, the start of a transcript, followed by the mark where it ends.
pub fn marked(heard: &str) -> String {
    format!("{} {MARK}", heard.trim_end())
}

/// The start of the first prompt [`clean`] would build for a transcript that
/// starts with `marked`'s words, up to a few words before its mark. `None`
/// when that start holds none of the heard words, or cleanup would not build
/// one prompt with the mark in it, as for a dictation cleaned in pieces.
pub fn prompt_start(
    marked: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
) -> Option<String> {
    // Changing where S1-mini reads an email in batches can drop a sign-off.
    // Keep its normal fixed prompt warm-up until the complete email is ready.
    if settings.model == CleanupModel::S1Mini && settings.format == WritingFormat::Email {
        return None;
    }
    // Where the transcript starts: after the fixed prompt and any text
    // before the cursor.
    let (empty, transcript_at) = first_prompt(MARK, settings, context)?;
    let (prompt, mark_at) = first_prompt(marked, settings, context)?;
    let mut start = prompt[..mark_at].trim_end();
    for _ in 0..HELD_BACK_WORDS {
        start = start[..start.rfind(char::is_whitespace)?].trim_end();
    }
    // Shorter, it would also drop what the model has read of the fixed start.
    (start.len() > transcript_at && start.starts_with(&empty[..transcript_at]))
        .then(|| start.to_string())
}

/// The first prompt `clean` builds for `text`, and where the mark is in it.
fn first_prompt(
    text: &str,
    settings: &CleanupSettings,
    context: Option<&CursorCleanupContext>,
) -> Option<(String, usize)> {
    let mut first = None;
    // The first turn is all that is needed: the reply never comes.
    let _ = clean::<()>(text, settings, context, &mut |turn| {
        first = Some(turn.prompt.to_string());
        Err::<Completion, ()>(())
    });
    let prompt = first?;
    // Capitalizing keeps byte offsets: the mark is ASCII.
    let lower = prompt.to_ascii_lowercase();
    let at = lower.find(MARK)?;
    (lower.matches(MARK).count() == 1).then_some((prompt, at))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cleanup::CleanupPrompt;
    use crate::CleanupStyle;

    #[test]
    fn live_snapshots_must_agree_and_leave_a_revisable_tail() {
        let mut live = LivePrefix::default();
        let early = "Please book a table for the team on Tuesday at five";
        assert_eq!(live.update(early), None);
        assert_eq!(live.update(early), None);
        let later = "Please book a table for the team on Wednesday at five, but not six";
        let heard = live.update(later).unwrap();
        assert_eq!(heard, "Please book a table for the team on");
        let settings = settings(CleanupModel::MiniDictate01, &[]);
        let start = prompt_start(&marked(&heard), &settings, None).unwrap();
        assert!(start.ends_with("for the"));
        assert!(final_prompt(later, &settings, None).starts_with(&start));
        assert!(!final_prompt("Please cancel the table", &settings, None).starts_with(&start));
        assert!(live.update(&format!("{later} today")).is_none());
    }

    #[test]
    fn live_snapshots_bound_work_and_never_split_unicode() {
        let mut live = LivePrefix::default();
        live.update("éclair");
        assert!(live.update("ê").is_none());
        let many = "é ".repeat(5000);
        assert!(live.update(&many).is_none());
        assert_eq!(live.update(&format!(" {many}")), None);
        live.update(&many);
        assert_eq!(
            live.update(&format!("{}end", "é ".repeat(500)))
                .unwrap()
                .split_whitespace()
                .count(),
            128
        );
        assert!(live.update(&many).is_none());
    }

    fn settings(model: CleanupModel, vocabulary: &[String]) -> CleanupSettings<'_> {
        CleanupSettings {
            model,
            template: None,
            style: CleanupStyle::SemiFormal,
            format: WritingFormat::Email,
            vocabulary,
        }
    }

    /// The prompt cleanup actually builds for `transcript`.
    fn final_prompt(
        transcript: &str,
        settings: &CleanupSettings,
        context: Option<&CursorCleanupContext>,
    ) -> String {
        let mut prompts = Vec::new();
        let _ = clean::<()>(transcript, settings, context, &mut |turn| {
            prompts.push(turn.prompt.to_string());
            Err(())
        });
        prompts.remove(0)
    }

    #[test]
    fn the_prompt_read_ahead_is_how_the_final_prompt_starts() {
        let vocabulary = vec!["TalkMate".to_string()];
        let heard = "Um, so I tried TalkMate today and it worked well. Then we";
        let whole = format!("{heard} talked about the launch, no wait, the budget.");
        let context = CursorCleanupContext {
            preceding_text: "Hi Sam, ".into(),
            following_text: " Thanks.".into(),
        };
        for model in [CleanupModel::MiniDictate01, CleanupModel::Emberon2] {
            let settings = settings(model, &vocabulary);
            for context in [None, Some(&context)] {
                let start = prompt_start(&marked(heard), &settings, context).unwrap();
                let prompt = final_prompt(&whole, &settings, context);
                assert!(prompt.starts_with(&start), "{start:?}\n{prompt:?}");
                // The words just before the mark are held back, and the
                // vocabulary is masked as in the final prompt.
                assert!(start.ends_with("worked well."), "{start:?}");
                assert!(!start.contains("TalkMate"));
                assert!(!start.to_ascii_lowercase().contains(MARK));
            }
        }
    }

    #[test]
    fn the_read_ahead_never_stops_before_the_fixed_start() {
        let settings = settings(CleanupModel::MiniDictate01, &[]);
        assert_eq!(prompt_start(&marked("Hello there"), &settings, None), None);
        let start = prompt_start(&marked("Hello there my friend"), &settings, None).unwrap();
        let fixed =
            CleanupPrompt::rendered_prompt_prefix(settings.model, settings.style, settings.format);
        assert_eq!(start, format!("{fixed}Hello there"));
    }

    #[test]
    fn s1_mini_keeps_the_original_email_path() {
        let mut settings = settings(CleanupModel::S1Mini, &[]);
        let heard = marked("Hi Jordan, thanks for the update. Talk soon, Alex");
        assert_eq!(prompt_start(&heard, &settings, None), None);
        settings.format = WritingFormat::General;
        assert!(prompt_start(&heard, &settings, None).is_some());
    }

    #[test]
    fn a_dictation_cleaned_in_pieces_is_not_read_ahead() {
        let settings = settings(CleanupModel::Emberon2, &[]);
        let heard = "word ".repeat(CleanupModel::Emberon2.words_per_pass() + 10);
        assert_eq!(prompt_start(&marked(&heard), &settings, None), None);
    }
}
