use crate::formatter::ends_in_known_abbreviation;

/// Drops the full stop the speech and cleanup models end a dictation with:
/// "." or, in Chinese, Japanese and Hindi, "。" and "।". Keeps "?" and "!",
/// a deliberate "...", and an abbreviation's own dot ("etc.", "8 p.m.").
pub fn drop_final_full_stop(text: &str) -> String {
    let trimmed = text.trim_end();
    let Some(last) = trimmed
        .chars()
        .next_back()
        .filter(|last| matches!(last, '.' | '。' | '।'))
    else {
        return text.to_string();
    };
    let head = &trimmed[..trimmed.len() - last.len_utf8()];
    if last == '.' && (head.ends_with('.') || ends_in_known_abbreviation(trimmed)) {
        return text.to_string();
    }
    head.trim_end().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drops_only_a_sentence_ending_full_stop() {
        for (text, expected) in [
            ("Sounds good.", "Sounds good"),
            ("I'm home. Call me.", "I'm home. Call me"),
            ("in terms . ", "in terms"),
            ("Send it to example.com.", "Send it to example.com"),
            ("Let's meet on the 1st.", "Let's meet on the 1st"),
            ("我们明天见。", "我们明天见"),
            ("मैं घर पर हूँ।", "मैं घर पर हूँ"),
            ("Really?", "Really?"),
            ("Thanks!", "Thanks!"),
            ("Wait...", "Wait..."),
            ("Bring chips, etc.", "Bring chips, etc."),
            ("Meet at 8 p.m.", "Meet at 8 p.m."),
            ("She said \"hi.\"", "She said \"hi.\""),
        ] {
            assert_eq!(drop_final_full_stop(text), expected, "{text}");
        }
    }
}
