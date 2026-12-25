//! Notes: text the user keeps and edits later. A note's body is the editor's
//! HTML, so every format reads the same on every platform.

use serde::{Deserialize, Serialize};

/// A note as every platform lists it, and as sync sends it: the current
/// text only.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(rename_all = "camelCase")]
pub struct Note {
    pub id: String,
    pub html: String,
    pub created_at: String,
    pub updated_at: String,
}

/// Wraps dictated plain text as editor HTML: one paragraph per line, with
/// markup characters escaped so the text shows exactly as dictated.
pub fn plain_text_to_html(text: &str) -> String {
    text.lines()
        .map(|line| {
            let escaped = line
                .replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;");
            format!("<p>{escaped}</p>")
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dictated_text_becomes_escaped_paragraphs() {
        assert_eq!(
            plain_text_to_html("Use <b> & stuff\nSecond line"),
            "<p>Use &lt;b&gt; &amp; stuff</p><p>Second line</p>"
        );
    }
}
