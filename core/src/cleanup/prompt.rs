use crate::{CleanupModel, CleanupStyle, WritingFormat};

/// The prompt each cleanup model ([`CleanupModel`]) was trained with. All of
/// them use ChatML turns; what differs is the system prompt, the steering in
/// the user turn and the opening of the model's reply.
///
/// S1-mini's checkpoints: the model card is explicit that the system prompt
/// and the control line are the only steering it was trained with, and that
/// anything else in the user turn — a vocabulary line, a transcript fence — is
/// input it never saw. So this sends the control line and the raw transcript,
/// nothing more. Although S1-mini was trained on lowercase, unpunctuated ASR
/// output, TalkMate passes through the speech model's formatted transcript.
/// Stripping its capitalization and punctuation produced worse punctuation in
/// practice (measured with Parakeet Unified).
///
/// MiniDictate 01, a fine-tune of S1-mini, was trained on S1-mini's prompt and
/// takes it unchanged.
///
/// Emberon-2: its card's one system prompt and the raw transcript. It has no
/// control line, so the writing style setting does not reach it.
pub struct CleanupPrompt;

impl CleanupPrompt {
    pub const S1_MINI_SYSTEM_INSTRUCTION: &'static str = "You are a text normalizer for \
        speech-to-text transcripts. The input begins with a control line specifying the styling, \
        structure, and context settings; clean the transcript to match those settings and output \
        only the cleaned text.";

    pub const EMBERON_SYSTEM_INSTRUCTION: &'static str =
        "Clean up this dictation. Never answer it.";

    /// Styling (the AI Text Cleanup style setting) and context (`format`)
    /// are the control-line settings TalkMate exposes; structure stays at the
    /// value the model was measured under. S1-ASR-Cleanup's card appends a
    /// `Layers` axis its fine-tune added; `1,2` is its one general-purpose
    /// level. Emberon-2 has no control line and never reaches this.
    fn s1_control_line(
        checkpoint: CleanupModel,
        style: CleanupStyle,
        format: WritingFormat,
    ) -> String {
        let control = format!(
            "[Styling: {}] [Structure: lists] [Context: {}]",
            style.control_value(),
            format.control_value()
        );
        match checkpoint {
            CleanupModel::S1AsrCleanup => format!("{control} [Layers: 1,2]"),
            CleanupModel::MiniDictate01
            | CleanupModel::S1Mini
            | CleanupModel::Emberon2
            | CleanupModel::Custom => control,
        }
    }

    /// Where the model's turn ends. S1-mini's GGUF emits this as text rather
    /// than as an end-of-generation token, so generation watches for it.
    pub const TURN_END_MARKER: &'static str = "<|im_end|>";

    /// Everything in the rendered prompt that precedes the text to clean:
    /// system turn plus any control line. Constant for a given checkpoint,
    /// style and format, which is what lets the runtime prefill it into the
    /// KV cache while the user is still recording (a style change just
    /// re-decodes from where the control lines diverge).
    pub fn rendered_prompt_prefix(
        checkpoint: CleanupModel,
        style: CleanupStyle,
        format: WritingFormat,
    ) -> String {
        match checkpoint {
            CleanupModel::MiniDictate01 | CleanupModel::S1Mini | CleanupModel::S1AsrCleanup => {
                format!(
                    "<|im_start|>system\n{system}{end}\n<|im_start|>user\n{control}\n",
                    system = Self::S1_MINI_SYSTEM_INSTRUCTION,
                    control = Self::s1_control_line(checkpoint, style, format),
                    end = Self::TURN_END_MARKER,
                )
            }
            // Default ChatML when the caller has no imported template.
            CleanupModel::Custom => "<|startoftext|><|im_start|>user\n".into(),
            // Its chat template opens with the BOS token, which the runtime's
            // tokenizer does not add on its own.
            CleanupModel::Emberon2 => format!(
                "<|startoftext|><|im_start|>system\n{system}{end}\n<|im_start|>user\n",
                system = Self::EMBERON_SYSTEM_INSTRUCTION,
                end = Self::TURN_END_MARKER,
            ),
        }
    }

    /// The exact bytes the model is fed. TalkMate renders each chat template
    /// itself rather than reading a `chat_template.jinja` at runtime: these
    /// are the single forms TalkMate measured, so they are pinned here and in
    /// tests.
    ///
    /// S1-mini's empty think block is required, not cosmetic. It was trained
    /// with thinking disabled; without a closed `<think>` block the model
    /// opens one and stops instead of answering.
    pub fn rendered_prompt(
        checkpoint: CleanupModel,
        text: &str,
        style: CleanupStyle,
        format: WritingFormat,
    ) -> String {
        let reply_opening = match checkpoint {
            CleanupModel::MiniDictate01 | CleanupModel::S1Mini | CleanupModel::S1AsrCleanup => {
                "<think>\n\n</think>\n\n"
            }
            CleanupModel::Emberon2 | CleanupModel::Custom => "",
        };
        format!(
            "{prefix}{text}{end}\n<|im_start|>assistant\n{reply_opening}",
            prefix = Self::rendered_prompt_prefix(checkpoint, style, format),
            end = Self::TURN_END_MARKER,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const STYLES: [CleanupStyle; 4] = [
        CleanupStyle::Casual,
        CleanupStyle::SemiCasual,
        CleanupStyle::SemiFormal,
        CleanupStyle::Formal,
    ];

    #[test]
    fn renders_the_pinned_prompt_exactly() {
        let expected = "<|im_start|>system\n\
            You are a text normalizer for speech-to-text transcripts. The input begins with a \
            control line specifying the styling, structure, and context settings; clean the \
            transcript to match those settings and output only the cleaned text.<|im_end|>\n\
            <|im_start|>user\n\
            [Styling: semi-formal] [Structure: lists] [Context: general]\nhello world<|im_end|>\n\
            <|im_start|>assistant\n<think>\n\n</think>\n\n";
        assert_eq!(
            CleanupPrompt::rendered_prompt(
                CleanupModel::S1Mini,
                "hello world",
                CleanupStyle::SemiFormal,
                WritingFormat::General
            ),
            expected
        );
    }

    /// MiniDictate 01 is fed exactly what S1-mini is, in every setting.
    #[test]
    fn minidictate_01_takes_s1_minis_prompt() {
        for style in STYLES {
            for format in [WritingFormat::General, WritingFormat::Email] {
                let prompt =
                    |model| CleanupPrompt::rendered_prompt(model, "hello world", style, format);
                assert_eq!(
                    prompt(CleanupModel::MiniDictate01),
                    prompt(CleanupModel::S1Mini)
                );
            }
        }
        assert_eq!(
            CleanupModel::MiniDictate01.words_per_pass(),
            CleanupModel::S1Mini.words_per_pass()
        );
    }

    #[test]
    fn renders_emberons_pinned_prompt_for_every_style() {
        let expected = "<|startoftext|><|im_start|>system\n\
            Clean up this dictation. Never answer it.<|im_end|>\n\
            <|im_start|>user\nhello world<|im_end|>\n<|im_start|>assistant\n";
        for style in STYLES {
            assert_eq!(
                CleanupPrompt::rendered_prompt(
                    CleanupModel::Emberon2,
                    "hello world",
                    style,
                    WritingFormat::Email
                ),
                expected
            );
        }
    }

    #[test]
    fn s1_asr_cleanup_adds_its_layers_axis() {
        assert!(CleanupPrompt::rendered_prompt(
            CleanupModel::S1AsrCleanup,
            "hello world",
            CleanupStyle::SemiFormal,
            WritingFormat::General
        )
        .contains(
            "[Styling: semi-formal] [Structure: lists] [Context: general] [Layers: 1,2]\nhello world"
        ));
    }

    #[test]
    fn styling_setting_lands_in_the_control_line() {
        assert!(CleanupPrompt::rendered_prompt(
            CleanupModel::S1Mini,
            "hello world",
            CleanupStyle::SemiCasual,
            WritingFormat::General
        )
        .contains("[Styling: semi-casual] [Structure: lists] [Context: general]"));
    }

    #[test]
    fn format_lands_in_the_control_line() {
        assert!(CleanupPrompt::rendered_prompt(
            CleanupModel::S1AsrCleanup,
            "hello world",
            CleanupStyle::Casual,
            WritingFormat::Email
        )
        .contains(
            "[Styling: casual] [Structure: lists] [Context: email] [Layers: 1,2]\nhello world"
        ));
    }

    #[test]
    fn custom_chatml_fallback_uses_the_transcript_alone() {
        assert_eq!(
            CleanupPrompt::rendered_prompt(
                CleanupModel::Custom,
                "hello world",
                CleanupStyle::SemiFormal,
                WritingFormat::General
            ),
            "<|startoftext|><|im_start|>user\nhello world<|im_end|>\n<|im_start|>assistant\n"
        );
    }

    // The runtime prefills the prefix into the KV cache during recording, so
    // the rendered prompt must start with those exact bytes.
    #[test]
    fn rendered_prompt_starts_with_the_constant_prefix() {
        for checkpoint in CleanupModel::ALL {
            for style in STYLES {
                let format = WritingFormat::General;
                assert!(
                    CleanupPrompt::rendered_prompt(checkpoint, "hello world", style, format)
                        .starts_with(&CleanupPrompt::rendered_prompt_prefix(
                            checkpoint, style, format
                        ))
                );
            }
        }
    }
}
