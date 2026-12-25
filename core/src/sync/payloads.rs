//! Synced items as they are sent. Voice Shortcuts, Personal Vocabulary
//! entries and notes are sent as they are stored (`VoiceShortcut`,
//! `PersonalVocabularyEntry`, `Note`); a dictation is sent as text only,
//! and its screenshots follow it in parts ([`ScreenshotPart`]).

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;

/// A dictation as sync sends it to the user's other devices: text only.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncedDictation {
    /// Names the dictation on every device it syncs to.
    pub id: String,
    pub timestamp: i64,
    pub text: String,
    pub cleaned_text: Option<String>,
    pub cleanup_requested: bool,
}

/// Bytes of a screenshot in one part. In base64 they take 96,000
/// characters, so a part and its details fit the original 100,000-byte item limit.
pub const SCREENSHOT_PART_BYTES: usize = 72_000;
/// The largest screenshot sync carries: 223 parts. A Draw screenshot is at
/// most 2048 pixels on its longer side, which stays far below this.
pub const MAX_SCREENSHOT_BYTES: usize = 16_000_000;

/// One part of a screenshot. Every part carries the screenshot's details,
/// so the first to arrive can file it, whatever the order.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenshotPart {
    /// Names the screenshot on every device.
    pub screenshot: String,
    /// What it belongs to: a dictation's id, or `note:` and a note's id.
    pub owner: String,
    /// Its number in the owner's text: `[image 1]` is 1.
    pub number: u32,
    /// This part's place, from 0, and how many parts there are.
    pub part: u32,
    pub parts: u32,
    /// The whole screenshot's size in bytes and its SHA-256, in hex, to
    /// check it once every part is in.
    pub bytes: u64,
    pub sha256: String,
    /// Its media type, such as `image/png`.
    pub mime: String,
    /// The recording sample it was marked at, to place its number again
    /// when the dictation is transcribed again.
    #[serde(default)]
    pub sample: Option<u64>,
    /// This part's bytes, in base64.
    pub data: String,
}

/// The id a part travels under: the screenshot's id and the part's place.
pub fn screenshot_part_id(screenshot: &str, part: u32) -> String {
    format!("{screenshot}.{part}")
}

/// How many parts a screenshot of `bytes` travels in.
pub fn screenshot_parts(bytes: usize) -> u32 {
    bytes.div_ceil(SCREENSHOT_PART_BYTES).max(1) as u32
}

/// An incoming payload as a stored item. The id the peer filed the item
/// under is the one it gets here. `None` for an item this version cannot
/// read.
pub fn read<T: DeserializeOwned>(
    id: String,
    payload: Value,
    id_of: impl Fn(&mut T) -> &mut String,
) -> Option<T> {
    match serde_json::from_value::<T>(payload) {
        Ok(mut item) => {
            *id_of(&mut item) = id;
            Some(item)
        }
        Err(error) => {
            log::warn!("Sync skipped an item it could not read: {error}");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::notes::Note;
    use crate::sync::merge::MAX_PAYLOAD_BYTES;

    #[test]
    fn a_full_screenshot_part_fits_in_one_sync_item() {
        let part = ScreenshotPart {
            screenshot: "0".repeat(36),
            owner: format!("note:{}", "0".repeat(36)),
            number: 12,
            part: 222,
            parts: 223,
            bytes: MAX_SCREENSHOT_BYTES as u64,
            sha256: "f".repeat(64),
            mime: "image/png".into(),
            sample: Some(u64::from(u32::MAX)),
            data: "A".repeat(SCREENSHOT_PART_BYTES.div_ceil(3) * 4),
        };
        let json = serde_json::to_string(&part).unwrap();
        assert!(json.len() < MAX_PAYLOAD_BYTES, "{}", json.len());
        assert!(screenshot_part_id(&part.screenshot, part.part).len() <= 100);
        assert_eq!(screenshot_parts(MAX_SCREENSHOT_BYTES), 223);
        assert_eq!(screenshot_parts(0), 1);
        assert_eq!(screenshot_parts(SCREENSHOT_PART_BYTES), 1);
        assert_eq!(screenshot_parts(SCREENSHOT_PART_BYTES + 1), 2);
    }

    #[test]
    fn an_item_is_read_under_the_servers_id_or_skipped() {
        let payload = serde_json::json!({
            "id": "theirs", "html": "<p>Hi</p>", "createdAt": "1", "updatedAt": "2"
        });
        let note: Note = read("filed".into(), payload, |note: &mut Note| &mut note.id).unwrap();
        assert_eq!(
            (note.id.as_str(), note.html.as_str()),
            ("filed", "<p>Hi</p>")
        );
        let unreadable = serde_json::json!({ "id": "a" });
        assert!(read("a".into(), unreadable, |note: &mut Note| &mut note.id).is_none());
    }

    #[test]
    fn a_dictation_is_sent_as_text_only() {
        let dictation = SyncedDictation {
            id: "d".into(),
            timestamp: 100,
            text: "heard".into(),
            cleaned_text: None,
            cleanup_requested: true,
        };
        assert_eq!(
            serde_json::to_value(&dictation).unwrap(),
            serde_json::json!({
                "id": "d", "timestamp": 100, "text": "heard",
                "cleanedText": null, "cleanupRequested": true
            })
        );
    }
}
