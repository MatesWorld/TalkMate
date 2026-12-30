//! The TalkMate Bar's Clipboard list: the texts the user copied while the
//! bar was on, newest first. Persisted in `clipboard.json`. The rules match
//! the iOS keyboard's list (`ClipboardHistory` in TalkMateCore): text only,
//! each text once, at most `LIMIT` items, blank and over-long texts left out.
//! `clipboard_watch.rs` adds to it.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use specta::Type;

use super::{json_file, new_id};
use talkmate_core::sync::engine::Applied;

const FILE_NAME: &str = "clipboard.json";

/// How many texts the list keeps.
pub const LIMIT: usize = 50;
/// Longer texts are left out, counted in UTF-16 units as iOS counts them.
pub const MAX_LENGTH: usize = 10_000;

/// A copied text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "camelCase")]
pub struct ClipboardEntry {
    pub id: String,
    pub text: String,
    /// When it was last copied, in milliseconds since 1970.
    pub copied_at: i64,
}

/// Whether the list takes `text` at all: not blank, and not too long.
pub fn keeps(text: &str) -> bool {
    !text.trim().is_empty() && text.encode_utf16().count() <= MAX_LENGTH
}

/// `entries` with `text` as the newest, even if a peer's clock is ahead. A text already in
/// the list moves to the top and keeps its id. None when the list takes no
/// such text.
pub fn adding(entries: &[ClipboardEntry], text: &str, now: i64) -> Option<Vec<ClipboardEntry>> {
    if !keeps(text) {
        return None;
    }
    let id = entries
        .iter()
        .find(|entry| entry.text == text)
        .map_or_else(new_id, |entry| entry.id.clone());
    let newest = ClipboardEntry {
        id,
        text: text.to_string(),
        copied_at: entries
            .iter()
            .map(|entry| entry.copied_at.saturating_add(1))
            .fold(now, i64::max),
    };
    Some(
        std::iter::once(newest)
            .chain(entries.iter().filter(|entry| entry.text != text).cloned())
            .take(LIMIT)
            .collect(),
    )
}

pub struct ClipboardStore {
    entries: Vec<ClipboardEntry>,
    file_path: PathBuf,
    loaded: bool,
}

impl ClipboardStore {
    /// Loads the list from `base_dir` (the app data directory). A missing or
    /// unreadable file is an empty list.
    pub fn load(base_dir: &Path) -> Self {
        let file_path = base_dir.join(FILE_NAME);
        let saved: Option<Vec<ClipboardEntry>> = json_file::load_or(&file_path, None);
        let loaded = saved.is_some();
        let mut entries = saved.unwrap_or_default();
        entries.sort_by(|left, right| right.copied_at.cmp(&left.copied_at));
        entries.truncate(LIMIT);
        Self {
            entries,
            file_path,
            loaded,
        }
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    /// Newest first.
    pub fn entries(&self) -> &[ClipboardEntry] {
        &self.entries
    }

    /// Puts `text` at the top and saves. Does nothing when the list takes no
    /// such text.
    pub fn add(&mut self, text: &str, now: i64) -> anyhow::Result<()> {
        let Some(entries) = adding(&self.entries, text, now) else {
            return Ok(());
        };
        self.save(entries)
    }

    pub fn remove(&mut self, id: &str) -> anyhow::Result<()> {
        let mut entries = self.entries.clone();
        entries.retain(|entry| entry.id != id);
        if entries.len() == self.entries.len() {
            return Ok(());
        }
        self.save(entries)
    }

    /// Network sync: takes paired devices' entries and removes the `removed`
    /// ones. Returns each stored entry's version, and the ids that lost: an
    /// entry whose text another entry holds (the smaller id keeps it, as on
    /// every device), and an incoming entry older than the list keeps.
    pub fn apply_synced(
        &mut self,
        incoming: Vec<ClipboardEntry>,
        removed: &[String],
    ) -> anyhow::Result<Applied> {
        let mut entries: Vec<ClipboardEntry> = self
            .entries
            .iter()
            .filter(|entry| !removed.contains(&entry.id))
            .cloned()
            .collect();
        let incoming: Vec<ClipboardEntry> = incoming
            .into_iter()
            .filter(|entry| keeps(&entry.text))
            .collect();
        let merged = talkmate_core::sync::merge::deduplicate(
            incoming,
            &entries,
            |entry| &entry.id,
            |entry| entry.text.clone(),
        );
        let mut losers = merged.losers;
        entries.retain(|entry| !losers.contains(&entry.id));
        for entry in &merged.keep {
            entries.retain(|kept| kept.id != entry.id);
        }
        entries.extend(merged.keep.iter().cloned());
        entries.sort_by(|left, right| {
            right
                .copied_at
                .cmp(&left.copied_at)
                .then_with(|| left.id.cmp(&right.id))
        });
        for entry in entries.drain(LIMIT.min(entries.len())..) {
            losers.push(entry.id);
        }
        let stored = merged
            .keep
            .iter()
            .filter(|entry| !losers.contains(&entry.id))
            .map(|entry| (entry.id.clone(), entry.copied_at.to_string()))
            .collect();
        if entries != self.entries {
            self.save(entries)?;
        }
        Ok(Applied { stored, losers })
    }

    fn save(&mut self, entries: Vec<ClipboardEntry>) -> anyhow::Result<()> {
        json_file::save(&entries, &self.file_path)?;
        self.entries = entries;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_writes_preserve_the_saved_list_and_identical_sync_retries() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = ClipboardStore::load(dir.path());
        store.add("first", 1).unwrap();
        let before = store.entries.clone();
        let blocked = store.file_path.with_extension("json.tmp");
        std::fs::create_dir(&blocked).unwrap();
        assert!(store.add("second", 2).is_err());
        assert_eq!(store.entries, before);
        assert!(store.remove(&before[0].id).is_err());
        assert_eq!(store.entries, before);
        let incoming = adding(&[], "remote", 3).unwrap();
        assert!(store.apply_synced(incoming.clone(), &[]).is_err());
        assert_eq!(store.entries, before);
        std::fs::remove_dir(blocked).unwrap();
        store.apply_synced(incoming.clone(), &[]).unwrap();
        assert_eq!(ClipboardStore::load(dir.path()).entries[0], incoming[0]);
    }

    fn texts(entries: &[ClipboardEntry]) -> Vec<&str> {
        entries.iter().map(|entry| entry.text.as_str()).collect()
    }

    #[test]
    fn newest_text_goes_first() {
        let list = adding(&[], "one", 1).unwrap();
        let list = adding(&list, "two", 2).unwrap();
        assert_eq!(texts(&list), ["two", "one"]);
        assert_eq!(list[0].copied_at, 2);
    }

    #[test]
    fn recopy_stays_first_after_sync_even_when_the_clock_ties_or_lags() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = ClipboardStore::load(dir.path());
        store.add("earlier", 99).unwrap();
        store.add("remote", 100).unwrap();
        store.add("earlier", 100).unwrap();
        store.add("local", 50).unwrap();
        let reloaded = ClipboardStore::load(dir.path());
        assert_eq!(texts(reloaded.entries()), ["local", "earlier", "remote"]);
        assert_eq!(reloaded.entries()[0].copied_at, 102);
    }

    #[test]
    fn a_text_copied_again_moves_up_and_keeps_its_id() {
        let list = adding(&[], "one", 1).unwrap();
        let list = adding(&list, "two", 2).unwrap();
        let id = list[1].id.clone();

        let list = adding(&list, "one", 3).unwrap();

        assert_eq!(texts(&list), ["one", "two"]);
        assert_eq!(list[0].id, id);
        assert_eq!(list[0].copied_at, 3);
    }

    #[test]
    fn keeps_at_most_the_limit_dropping_the_oldest() {
        let mut list = Vec::new();
        for index in 0..=LIMIT {
            list = adding(&list, &format!("text {index}"), index as i64).unwrap();
        }
        assert_eq!(list.len(), LIMIT);
        assert_eq!(list[0].text, format!("text {LIMIT}"));
        assert!(!texts(&list).contains(&"text 0"));
    }

    #[test]
    fn leaves_out_blank_and_too_long_text() {
        assert!(adding(&[], "  \n\t", 1).is_none());
        assert!(adding(&[], "", 1).is_none());
        assert!(adding(&[], &"a".repeat(MAX_LENGTH + 1), 1).is_none());
        assert!(adding(&[], &"a".repeat(MAX_LENGTH), 1).is_some());
        // An emoji is two UTF-16 units, as iOS counts.
        assert!(adding(&[], &"😀".repeat(MAX_LENGTH / 2 + 1), 1).is_none());
    }

    #[test]
    fn shortcut_reads_the_top_entry_verbatim_without_changing_history() {
        let dir = tempfile::tempdir().unwrap();
        let stores = crate::stores::TalkMateStores::load(dir.path());
        assert_eq!(stores.latest_clipboard_text(), None);
        stores.add_clipboard_text("  first\n").unwrap();
        stores.add_clipboard_text("second").unwrap();
        assert_eq!(stores.latest_clipboard_text().as_deref(), Some("second"));
        stores.add_clipboard_text("  first\n").unwrap();
        let entries = stores.clipboard_entries();
        assert_eq!(stores.latest_clipboard_text().as_deref(), Some("  first\n"));
        assert_eq!(stores.clipboard_entries(), entries);
        stores.remove_clipboard_entry(&entries[0].id).unwrap();
        assert_eq!(stores.latest_clipboard_text().as_deref(), Some("second"));
    }

    fn entry(id: &str, text: &str, copied_at: i64) -> ClipboardEntry {
        ClipboardEntry {
            id: id.into(),
            text: text.into(),
            copied_at,
        }
    }

    #[test]
    fn synced_entries_merge_once_each_and_the_newest_are_kept() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = ClipboardStore::load(dir.path());
        store
            .apply_synced(vec![entry("m", "mine", 10), entry("o", "old", 5)], &[])
            .unwrap();

        // The same text under another id: the smaller id keeps it.
        let Applied { stored, losers } = store
            .apply_synced(
                vec![entry("a", "from the phone", 20), entry("z", "mine", 30)],
                &["o".to_string()],
            )
            .unwrap();
        assert_eq!(losers, ["z"]);
        assert_eq!(stored, [("a".to_string(), "20".to_string())]);
        assert_eq!(texts(store.entries()), ["from the phone", "mine"]);

        // Past the limit the oldest go, an incoming one among them.
        let many: Vec<ClipboardEntry> = (0..LIMIT as i64)
            .map(|index| {
                entry(
                    &format!("n{index:03}"),
                    &format!("new {index}"),
                    100 + index,
                )
            })
            .chain(std::iter::once(entry("ancient", "ancient", 1)))
            .collect();
        let losers = store.apply_synced(many, &[]).unwrap().losers;
        assert_eq!(store.entries().len(), LIMIT);
        assert!(losers.contains(&"ancient".to_string()));
        assert!(losers.contains(&"m".to_string()));
        assert_eq!(ClipboardStore::load(dir.path()).entries(), store.entries());
    }

    #[test]
    fn missing_and_unreadable_files_are_not_user_deletes() {
        let dir = tempfile::tempdir().unwrap();
        assert!(!ClipboardStore::load(dir.path()).loaded());
        let file = dir.path().join(FILE_NAME);
        std::fs::write(&file, "[").unwrap();
        assert!(!ClipboardStore::load(dir.path()).loaded());
        std::fs::write(&file, "[]").unwrap();
        assert!(ClipboardStore::load(dir.path()).loaded());
    }

    #[test]
    fn the_list_survives_a_restart_and_deletes_save() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = ClipboardStore::load(dir.path());
        store.add("one", 1).unwrap();
        store.add("two", 2).unwrap();

        let mut reloaded = ClipboardStore::load(dir.path());
        assert_eq!(texts(reloaded.entries()), ["two", "one"]);

        let id = reloaded.entries()[0].id.clone();
        reloaded.remove(&id).unwrap();
        assert_eq!(texts(ClipboardStore::load(dir.path()).entries()), ["one"]);
    }
}
