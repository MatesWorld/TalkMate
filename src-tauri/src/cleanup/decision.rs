pub use talkmate_core::{CleanupDecision, CleanupResult};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn serializes_snake_case() {
        let cases = [
            (CleanupDecision::Cleaned, "\"cleaned\""),
            (
                CleanupDecision::CleanedWithContext,
                "\"cleaned_with_context\"",
            ),
            (
                CleanupDecision::CleanedContextFallback,
                "\"cleaned_context_fallback\"",
            ),
            (CleanupDecision::RawMode, "\"raw_mode\""),
            (CleanupDecision::EmptyTranscript, "\"empty_transcript\""),
            (CleanupDecision::NotEnglish, "\"not_english\""),
            (CleanupDecision::FallbackTruncated, "\"fallback_truncated\""),
            (
                CleanupDecision::FallbackOutputContract,
                "\"fallback_output_contract\"",
            ),
            (
                CleanupDecision::FallbackVocabularyGuard,
                "\"fallback_vocabulary_guard\"",
            ),
            (CleanupDecision::FallbackTimeout, "\"fallback_timeout\""),
            (
                CleanupDecision::FallbackModelError,
                "\"fallback_model_error\"",
            ),
        ];
        for (decision, expected) in cases {
            assert_eq!(serde_json::to_string(&decision).unwrap(), expected);
        }
    }
}
