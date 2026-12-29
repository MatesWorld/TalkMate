//! Notes: dictations the user keeps, edited later on the Notes page. Each note
//! is one JSON file in `notes/` (`<id>.json`) so an edit rewrites only that
//! note, and its body is the editor's HTML so every format round-trips.
//!
//! Every note carries a short version history: one version when it is
//! created, one per editing session (edits within `EDIT_SESSION_GAP` of the
//! last one fold into it), and one per restore.

use std::fs;
use std::path::{Path, PathBuf};

use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};

use super::{json_file, json_file::Load, new_id};

const DIR_NAME: &str = "notes";
/// Versions kept per note; the oldest drop off first.
const MAX_VERSIONS: usize = 20;
/// Edits closer together than this belong to the same editing session.
const EDIT_SESSION_GAP_SECS: i64 = 120;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, specta::Type)]
#[serde(rename_all = "lowercase")]
pub enum NoteVersionKind {
    Created,
    Edited,
    Restored,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, specta::Type)]
#[serde(rename_all = "camelCase")]
pub struct NoteVersion {
    pub html: String,
    pub saved_at: String,
    pub kind: NoteVersionKind,
}

/// One note as stored on disk.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredNote {
    id: String,
    html: String,
    created_at: String,
    updated_at: String,
    versions: Vec<NoteVersion>,
}

// A note without its history, as the Notes page lists it and sync sends it.
pub use talkmate_core::notes::{plain_text_to_html, Note};

impl From<&StoredNote> for Note {
    fn from(note: &StoredNote) -> Self {
        Self {
            id: note.id.clone(),
            html: note.html.clone(),
            created_at: note.created_at.clone(),
            updated_at: note.updated_at.clone(),
        }
    }
}

pub struct NoteStore {
    notes: Vec<StoredNote>,
    dir: PathBuf,
    pub(super) load: Load,
}

impl NoteStore {
    /// Loads every note under `base_dir/notes`. Unreadable files are skipped.
    pub fn load(base_dir: &Path) -> Self {
        let dir = base_dir.join(DIR_NAME);
        let mut notes = Vec::new();
        let mut load = Load::Complete;
        match fs::read_dir(&dir) {
            Ok(files) => {
                for entry in files {
                    let Ok(entry) = entry else {
                        load = Load::Failed;
                        continue;
                    };
                    let path = entry.path();
                    if path.extension().is_some_and(|ext| ext == "json") {
                        match json_file::load_or::<Option<StoredNote>>(&path, None) {
                            Some(note) if path.file_stem() == Some(note.id.as_ref()) => {
                                notes.push(note)
                            }
                            _ => load = Load::Failed,
                        }
                    }
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => load = Load::Missing,
            Err(_) => load = Load::Failed,
        }
        Self { notes, dir, load }
    }

    pub fn sync_notes(&self) -> anyhow::Result<Vec<Note>> {
        self.load.check()?;
        Ok(self.notes())
    }

    /// Notes, most recently edited first.
    pub fn notes(&self) -> Vec<Note> {
        let mut notes: Vec<Note> = self.notes.iter().map(Note::from).collect();
        notes.sort_by(|left, right| right.updated_at.cmp(&left.updated_at));
        notes
    }

    pub fn versions(&self, id: &str) -> Vec<NoteVersion> {
        self.find(id)
            .map(|note| note.versions.clone())
            .unwrap_or_default()
    }

    pub fn create(&mut self, html: &str) -> anyhow::Result<Note> {
        self.create_at(html, Utc::now())
    }

    pub fn update(&mut self, id: &str, html: &str) -> anyhow::Result<Note> {
        self.update_at(id, html, Utc::now())
    }

    /// Sync can shift or evict versions while the menu is open.
    pub fn restore(&mut self, id: &str, version: NoteVersion) -> anyhow::Result<Note> {
        let now = timestamp(Utc::now());
        let mut note = self.cloned(id)?;
        if !note.versions.contains(&version) {
            anyhow::bail!("That version no longer exists.");
        }
        let html = version.html;
        note.html = html.clone();
        note.updated_at = now.clone();
        push_version(&mut note, html, now, NoteVersionKind::Restored);
        self.commit(note)
    }

    pub fn remove(&mut self, id: &str) -> anyhow::Result<()> {
        if self.find(id).is_none() {
            return Ok(());
        }
        match fs::remove_file(self.path(id)?) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => return Err(error.into()),
            _ => {}
        }
        self.notes.retain(|note| note.id != id);
        Ok(())
    }

    /// Sync: stores another computer's copy of a note. Sync sends only the
    /// current text, which becomes a new version here, so the text it
    /// replaces stays in this computer's history.
    pub fn apply_synced(&mut self, incoming: Note) -> anyhow::Result<()> {
        let note = match self.find(&incoming.id).cloned() {
            Some(mut note) => {
                if note.html != incoming.html {
                    push_version(
                        &mut note,
                        incoming.html.clone(),
                        incoming.updated_at.clone(),
                        NoteVersionKind::Edited,
                    );
                }
                note.html = incoming.html;
                note.updated_at = incoming.updated_at;
                note
            }
            None => StoredNote {
                versions: vec![NoteVersion {
                    html: incoming.html.clone(),
                    saved_at: incoming.updated_at.clone(),
                    kind: NoteVersionKind::Created,
                }],
                id: incoming.id,
                html: incoming.html,
                created_at: incoming.created_at,
                updated_at: incoming.updated_at,
            },
        };
        self.commit(note).map(|_| ())
    }

    fn create_at(&mut self, html: &str, now: DateTime<Utc>) -> anyhow::Result<Note> {
        let now = timestamp(now);
        self.commit(StoredNote {
            id: new_id(),
            html: html.to_string(),
            created_at: now.clone(),
            updated_at: now.clone(),
            versions: vec![NoteVersion {
                html: html.to_string(),
                saved_at: now,
                kind: NoteVersionKind::Created,
            }],
        })
    }

    fn update_at(&mut self, id: &str, html: &str, now: DateTime<Utc>) -> anyhow::Result<Note> {
        let mut note = self.cloned(id)?;
        if note.html == html {
            return Ok(Note::from(&note));
        }
        let saved_at = timestamp(now);
        note.html = html.to_string();
        note.updated_at = saved_at.clone();
        let continues_session = note.versions.last().is_some_and(|last| {
            last.kind == NoteVersionKind::Edited
                && DateTime::parse_from_rfc3339(&last.saved_at).is_ok_and(|at| {
                    now - at.with_timezone(&Utc) < Duration::seconds(EDIT_SESSION_GAP_SECS)
                })
        });
        if continues_session {
            let last = note.versions.last_mut().expect("checked above");
            last.html = html.to_string();
            last.saved_at = saved_at;
        } else {
            push_version(
                &mut note,
                html.to_string(),
                saved_at,
                NoteVersionKind::Edited,
            );
        }
        self.commit(note)
    }

    fn find(&self, id: &str) -> Option<&StoredNote> {
        self.notes.iter().find(|note| note.id == id)
    }

    /// A copy to change; the store only takes it back once it is on disk.
    fn cloned(&self, id: &str) -> anyhow::Result<StoredNote> {
        self.find(id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("That note no longer exists."))
    }

    /// Writes `note` to disk, then makes it the store's copy. A failed write
    /// leaves memory matching disk.
    fn commit(&mut self, note: StoredNote) -> anyhow::Result<Note> {
        json_file::save(&note, &self.path(&note.id)?)?;
        let saved = Note::from(&note);
        match self
            .notes
            .iter_mut()
            .find(|existing| existing.id == note.id)
        {
            Some(existing) => *existing = note,
            None => self.notes.push(note),
        }
        Ok(saved)
    }

    /// Ids come from `new_id` (hex digits and dashes); anything else could
    /// escape the notes directory, so it is refused.
    fn path(&self, id: &str) -> anyhow::Result<PathBuf> {
        if id.is_empty() || !id.chars().all(|c| c.is_ascii_hexdigit() || c == '-') {
            anyhow::bail!("Invalid note id.");
        }
        Ok(self.dir.join(format!("{id}.json")))
    }
}

fn push_version(note: &mut StoredNote, html: String, saved_at: String, kind: NoteVersionKind) {
    note.versions.push(NoteVersion {
        html,
        saved_at,
        kind,
    });
    let overflow = note.versions.len().saturating_sub(MAX_VERSIONS);
    note.versions.drain(..overflow);
}

/// Same fixed-width format as `now_iso8601`, for an explicit instant.
fn timestamp(at: DateTime<Utc>) -> String {
    at.to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(seconds: i64) -> DateTime<Utc> {
        DateTime::from_timestamp(1_800_000_000 + seconds, 0).unwrap()
    }

    #[test]
    fn notes_persist_one_file_each_and_reload_newest_first() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let first = store.create_at("<p>first</p>", at(0)).unwrap();
        let second = store.create_at("<p>second</p>", at(10)).unwrap();
        store
            .update_at(&first.id, "<p>first, edited</p>", at(20))
            .unwrap();

        let reloaded = NoteStore::load(dir.path());
        let ids: Vec<_> = reloaded.notes().into_iter().map(|note| note.id).collect();
        assert_eq!(ids, vec![first.id.clone(), second.id]);
        assert_eq!(reloaded.notes()[0].html, "<p>first, edited</p>");

        store.remove(&first.id).unwrap();
        assert_eq!(NoteStore::load(dir.path()).notes().len(), 1);
    }

    #[test]
    fn edits_fold_into_one_version_per_session() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let note = store.create_at("<p>a</p>", at(0)).unwrap();
        store.update_at(&note.id, "<p>ab</p>", at(5)).unwrap();
        store.update_at(&note.id, "<p>abc</p>", at(60)).unwrap();
        // A pause longer than the session gap starts a new version.
        store
            .update_at(&note.id, "<p>abcd</p>", at(60 + EDIT_SESSION_GAP_SECS))
            .unwrap();

        let kinds: Vec<_> = store
            .versions(&note.id)
            .into_iter()
            .map(|version| (version.kind, version.html))
            .collect();
        assert_eq!(
            kinds,
            vec![
                (NoteVersionKind::Created, "<p>a</p>".to_string()),
                (NoteVersionKind::Edited, "<p>abc</p>".to_string()),
                (NoteVersionKind::Edited, "<p>abcd</p>".to_string()),
            ]
        );
    }

    #[test]
    fn restore_brings_back_a_version_and_records_it() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let note = store.create_at("<p>original</p>", at(0)).unwrap();
        store.update_at(&note.id, "<p>changed</p>", at(5)).unwrap();

        let original = store.versions(&note.id).remove(0);
        let restored = store.restore(&note.id, original).unwrap();
        assert_eq!(restored.html, "<p>original</p>");
        let versions = store.versions(&note.id);
        assert_eq!(versions.last().unwrap().kind, NoteVersionKind::Restored);
    }

    #[test]
    fn history_keeps_only_the_newest_versions() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let note = store.create_at("<p>0</p>", at(0)).unwrap();
        for step in 1..=30 {
            let html = format!("<p>{step}</p>");
            store
                .update_at(&note.id, &html, at(step * EDIT_SESSION_GAP_SECS))
                .unwrap();
        }
        let versions = store.versions(&note.id);
        assert_eq!(versions.len(), MAX_VERSIONS);
        assert_eq!(versions.last().unwrap().html, "<p>30</p>");

        let mut synced = store.notes().remove(0);
        synced.html = "<p>synced</p>".into();
        store.apply_synced(synced.clone()).unwrap();
        assert!(store.restore(&note.id, versions[0].clone()).is_err());
        assert_eq!(store.notes(), vec![synced]);
        let restored = store.restore(&note.id, versions[1].clone()).unwrap();
        assert_eq!(restored.html, versions[1].html);
    }

    #[test]
    fn a_synced_note_replaces_the_text_and_keeps_the_old_one_in_history() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let note = store.create_at("<p>mine</p>", at(0)).unwrap();
        let incoming = |id: &str, html: &str| Note {
            id: id.into(),
            html: html.into(),
            created_at: note.created_at.clone(),
            updated_at: timestamp(at(500)),
        };

        store
            .apply_synced(incoming(&note.id, "<p>theirs</p>"))
            .unwrap();
        let new_id = "0b6f6a1e-5d3c-4a8e-9b1a-2f4c6d8e0a1b";
        store.apply_synced(incoming(new_id, "<p>new</p>")).unwrap();
        // An id that is not a plain file name never reaches the disk.
        assert!(store
            .apply_synced(incoming("../escape", "<p>x</p>"))
            .is_err());

        let reloaded = NoteStore::load(dir.path());
        assert_eq!(reloaded.notes().len(), 2);
        let texts: Vec<_> = reloaded
            .versions(&note.id)
            .into_iter()
            .map(|version| version.html)
            .collect();
        assert_eq!(texts, ["<p>mine</p>", "<p>theirs</p>"]);
        assert_eq!(reloaded.versions(new_id).len(), 1);
    }

    #[test]
    fn a_failed_write_leaves_the_store_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        // A file where the notes directory belongs makes every write fail.
        fs::write(dir.path().join(DIR_NAME), "").unwrap();
        let mut store = NoteStore::load(dir.path());
        assert!(store.create_at("<p>lost?</p>", at(0)).is_err());
        assert!(store.notes().is_empty());
    }

    #[test]
    fn ids_that_could_leave_the_notes_directory_are_refused() {
        let dir = tempfile::tempdir().unwrap();
        let store = NoteStore::load(dir.path());
        assert!(store.path("../settings").is_err());
        assert!(store.path("").is_err());
        assert!(store.path("1800000000000-3").is_ok());
    }
}
