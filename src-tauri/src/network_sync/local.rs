//! Sync's view of the stores: Voice Shortcuts, Personal Vocabulary, notes,
//! dictation history and its screenshots, and the Clipboard list.
//! Each item's version is its last-changed time, which every store already
//! bumps on a change.

use std::sync::{Arc, Mutex};

use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;
use tauri::{AppHandle, Emitter, Manager};

use super::data::Data;
use crate::commands::notes::NOTES_CHANGED_EVENT;
use crate::managers::history::{HistoryManager, SyncedDictation};
use crate::stores::notes::NoteStore;
use crate::stores::TalkMateStores;
use talkmate_core::sync::engine::{Applied, Outgoing};
use talkmate_core::sync::merge::Kind;
use talkmate_core::sync::payloads::{screenshot_part_id, ScreenshotPart};

/// Tells open Voice Shortcut and Personal Vocabulary pages to reload.
const SYNC_APPLIED_EVENT: &str = "sync-applied";

#[derive(Clone)]
pub struct AppData(pub AppHandle);

impl AppData {
    fn stores(&self) -> Arc<TalkMateStores> {
        Arc::clone(&self.0.state::<Arc<TalkMateStores>>())
    }

    fn history(&self) -> Arc<HistoryManager> {
        Arc::clone(&self.0.state::<Arc<HistoryManager>>())
    }

    fn with_notes<T>(&self, read: impl FnOnce(&mut NoteStore) -> T) -> T {
        let notes = self.0.state::<Mutex<NoteStore>>();
        let mut notes = notes
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        read(&mut notes)
    }
}

impl Data for AppData {
    /// Dictations are the one list that grows without end.
    async fn mark(&self, kind: Kind) -> anyhow::Result<Option<i64>> {
        match kind {
            Kind::Dictation => self.history().sync_mark().map(Some),
            _ => Ok(None),
        }
    }

    async fn versions(&self, kind: Kind) -> anyhow::Result<Vec<(String, String)>> {
        Ok(match kind {
            Kind::Shortcut => self
                .stores()
                .sync_shortcuts()?
                .into_iter()
                .map(|shortcut| (shortcut.id, shortcut.updated_at))
                .collect(),
            Kind::Vocabulary => self
                .stores()
                .sync_vocabulary()?
                .into_iter()
                .map(|entry| (entry.id, entry.updated_at))
                .collect(),
            Kind::Note => self
                .with_notes(|notes| notes.sync_notes())?
                .into_iter()
                .map(|note| (note.id, note.updated_at))
                .collect(),
            Kind::Dictation => self.history().sync_versions()?,
            Kind::Screenshot | Kind::NoteScreenshot => {
                self.history().screenshot_sync_versions(kind)?
            }
            Kind::Clipboard => self
                .stores()
                .clipboard_entries()
                .into_iter()
                .map(|entry| (entry.id, entry.copied_at.to_string()))
                .collect(),
        })
    }

    async fn payloads(&self, kind: Kind, ids: &[String]) -> anyhow::Result<Vec<Outgoing>> {
        let wanted = |id: &String| ids.contains(id);
        match kind {
            Kind::Shortcut => self
                .stores()
                .sync_shortcuts()?
                .into_iter()
                .filter(|shortcut| wanted(&shortcut.id))
                .map(|shortcut| outgoing(&shortcut.id, &shortcut.updated_at, &shortcut))
                .collect(),
            Kind::Vocabulary => self
                .stores()
                .sync_vocabulary()?
                .into_iter()
                .filter(|entry| wanted(&entry.id))
                .map(|entry| outgoing(&entry.id, &entry.updated_at, &entry))
                .collect(),
            Kind::Note => self
                .with_notes(|notes| notes.sync_notes())?
                .into_iter()
                .filter(|note| wanted(&note.id))
                .map(|note| outgoing(&note.id, &note.updated_at, &note))
                .collect(),
            Kind::Dictation => self
                .history()
                .sync_payloads(ids)?
                .into_iter()
                .map(|(version, dictation)| outgoing(&dictation.id, &version, &dictation))
                .collect(),
            Kind::Screenshot | Kind::NoteScreenshot => self
                .history()
                .screenshot_sync_payloads(kind, ids)?
                .into_iter()
                .map(|(version, part)| {
                    let id = screenshot_part_id(&part.screenshot, part.part);
                    outgoing(&id, &version, &part)
                })
                .collect(),
            Kind::Clipboard => self
                .stores()
                .clipboard_entries()
                .into_iter()
                .filter(|entry| wanted(&entry.id))
                .map(|entry| outgoing(&entry.id, &entry.copied_at.to_string(), &entry))
                .collect(),
        }
    }

    async fn apply(
        &self,
        kind: Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> anyhow::Result<Applied> {
        if incoming.is_empty() && removed.is_empty() {
            return Ok(Applied::default());
        }
        crate::network_sync::changed();
        match kind {
            Kind::Shortcut => {
                let shortcuts = read(incoming, |shortcut: &mut crate::stores::VoiceShortcut| {
                    &mut shortcut.id
                });
                let versions = shortcuts
                    .iter()
                    .map(|shortcut| (shortcut.id.clone(), shortcut.updated_at.clone()))
                    .collect();
                let losers = self.stores().apply_synced_shortcuts(shortcuts, removed)?;
                let _ = self.0.emit(SYNC_APPLIED_EVENT, ());
                Ok(applied(versions, losers))
            }
            Kind::Vocabulary => {
                let entries = read(
                    incoming,
                    |entry: &mut crate::stores::PersonalVocabularyEntry| &mut entry.id,
                );
                let versions = entries
                    .iter()
                    .map(|entry| (entry.id.clone(), entry.updated_at.clone()))
                    .collect();
                let losers = self.stores().apply_synced_vocabulary(entries, removed)?;
                let _ = self.0.emit(SYNC_APPLIED_EVENT, ());
                Ok(applied(versions, losers))
            }
            Kind::Note => {
                let notes = read(incoming, |note: &mut crate::stores::notes::Note| {
                    &mut note.id
                });
                let history = self.history();
                let stored = self.with_notes(|store| {
                    apply_notes(store, notes, removed, |id| {
                        history.delete_note_screenshots(id)
                    })
                })?;
                let _ = self.0.emit(NOTES_CHANGED_EVENT, ());
                Ok(applied(stored, Vec::new()))
            }
            Kind::Dictation => {
                let dictations = read(incoming, |dictation: &mut SyncedDictation| {
                    &mut dictation.id
                });
                let stored = self.history().apply_synced(&dictations, removed)?;
                Ok(applied(stored, Vec::new()))
            }
            Kind::Screenshot | Kind::NoteScreenshot => {
                // A part names itself: the id it was filed under must match.
                let parts: Vec<ScreenshotPart> = incoming
                    .into_iter()
                    .filter_map(|(id, payload)| {
                        serde_json::from_value::<ScreenshotPart>(payload)
                            .ok()
                            .filter(|part| screenshot_part_id(&part.screenshot, part.part) == id)
                    })
                    .collect();
                let stored = self
                    .history()
                    .apply_synced_screenshots(kind, &parts, removed)?;
                if kind == Kind::NoteScreenshot && (!stored.is_empty() || !removed.is_empty()) {
                    let _ = self.0.emit(NOTES_CHANGED_EVENT, ());
                }
                Ok(applied(stored, Vec::new()))
            }
            Kind::Clipboard => {
                let entries = read(incoming, |entry: &mut crate::stores::ClipboardEntry| {
                    &mut entry.id
                });
                let applied = self.stores().apply_synced_clipboard(entries, removed)?;
                crate::clipboard_watch::changed(&self.0);
                Ok(applied)
            }
        }
    }
}

fn apply_notes(
    store: &mut NoteStore,
    notes: Vec<crate::stores::notes::Note>,
    removed: &[String],
    delete_screenshots: impl Fn(&str) -> anyhow::Result<()>,
) -> anyhow::Result<Vec<(String, String)>> {
    for id in removed {
        store.remove(id)?;
        delete_screenshots(id)?;
    }
    let mut stored = Vec::new();
    for note in notes {
        let version = (note.id.clone(), note.updated_at.clone());
        store.apply_synced(note)?;
        stored.push(version);
    }
    Ok(stored)
}

fn outgoing(id: &str, version: &str, item: &impl Serialize) -> anyhow::Result<Outgoing> {
    Ok(Outgoing {
        id: id.to_string(),
        version: version.to_string(),
        payload: serde_json::to_value(item)?,
    })
}

/// Incoming payloads as store items. The id the peer filed an item under
/// is the one it gets here. An item this version cannot read is skipped.
fn read<T: DeserializeOwned>(
    incoming: Vec<(String, Value)>,
    id_of: impl Fn(&mut T) -> &mut String,
) -> Vec<T> {
    incoming
        .into_iter()
        .filter_map(|(id, payload)| talkmate_core::sync::payloads::read(id, payload, &id_of))
        .collect()
}

fn applied(stored: Vec<(String, String)>, losers: Vec<String>) -> Applied {
    Applied {
        stored: stored
            .into_iter()
            .filter(|(id, _)| !losers.contains(id))
            .collect(),
        losers,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn an_unreadable_note_leaves_others_visible_but_stops_sync() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let kept = store.create("kept").unwrap();
        let other = store.create("other").unwrap();
        let path = dir.path().join("notes").join(format!("{}.json", other.id));
        fs::write(&path, "{").unwrap();
        let store = NoteStore::load(dir.path());
        assert_eq!(store.notes(), [kept.clone()]);
        assert!(store.sync_notes().is_err());
        fs::remove_file(path).unwrap();
        assert_eq!(NoteStore::load(dir.path()).sync_notes().unwrap(), [kept]);
    }

    #[test]
    fn note_failures_are_retried_before_deleting_screenshots() {
        let dir = tempfile::tempdir().unwrap();
        let mut store = NoteStore::load(dir.path());
        let note = store.create("original").unwrap();
        let path = dir.path().join("notes").join(format!("{}.json", note.id));
        let mut edited = note.clone();
        edited.html = "edited".into();
        fs::create_dir(path.with_extension("json.tmp")).unwrap();
        assert!(apply_notes(&mut store, vec![edited.clone()], &[], |_| unreachable!()).is_err());
        assert_eq!(store.notes(), [note]);
        fs::remove_dir(path.with_extension("json.tmp")).unwrap();
        apply_notes(&mut store, vec![edited.clone()], &[], |_| unreachable!()).unwrap();
        assert_eq!(NoteStore::load(dir.path()).notes(), [edited.clone()]);

        let removed = std::slice::from_ref(&edited.id);
        fs::rename(&path, path.with_extension("bak")).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(apply_notes(&mut store, vec![], removed, |_| panic!(
            "screenshots deleted"
        ))
        .is_err());
        assert_eq!(store.notes(), [edited.clone()]);
        fs::remove_dir(&path).unwrap();
        fs::rename(path.with_extension("bak"), &path).unwrap();
        let deleted = std::cell::Cell::new(false);
        apply_notes(&mut store, vec![], removed, |id| {
            assert_eq!(id, edited.id);
            assert!(!path.exists());
            deleted.set(true);
            Ok(())
        })
        .unwrap();
        assert!(deleted.get());
        assert!(NoteStore::load(dir.path()).notes().is_empty());
    }
}
