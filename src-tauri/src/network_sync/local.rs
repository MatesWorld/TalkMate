//! Sync's view of the stores: Voice Shortcuts, Personal Vocabulary, notes,
//! dictation history and its screenshots, and the Clipboard list.
//! Each item's version is its last-changed time, which every store already
//! bumps on a change.

use std::sync::{Arc, Mutex};

use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::Value;
use tauri::{AppHandle, Emitter, Manager};

use crate::commands::notes::NOTES_CHANGED_EVENT;
use crate::managers::history::{HistoryManager, SyncedDictation};
use crate::stores::notes::NoteStore;
use crate::stores::TalkMateStores;
use talkmate_core::sync::engine::{Applied, LocalData, Outgoing};
use talkmate_core::sync::merge::Kind;
use talkmate_core::sync::payloads::{screenshot_part_id, ScreenshotPart};

/// Tells open Voice Shortcut and Personal Vocabulary pages to reload.
const SYNC_APPLIED_EVENT: &str = "sync-applied";

pub struct AppData<'a>(pub &'a AppHandle);

impl AppData<'_> {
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

impl LocalData for AppData<'_> {
    type Error = anyhow::Error;

    async fn versions(&self, kind: Kind) -> anyhow::Result<Vec<(String, String)>> {
        Ok(match kind {
            Kind::Shortcut => self
                .stores()
                .voice_shortcuts()
                .into_iter()
                .map(|shortcut| (shortcut.id, shortcut.updated_at))
                .collect(),
            Kind::Vocabulary => self
                .stores()
                .vocabulary_entries()
                .into_iter()
                .map(|entry| (entry.id, entry.updated_at))
                .collect(),
            Kind::Note => self.with_notes(|notes| {
                notes
                    .notes()
                    .into_iter()
                    .map(|note| (note.id, note.updated_at))
                    .collect()
            }),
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
                .voice_shortcuts()
                .into_iter()
                .filter(|shortcut| wanted(&shortcut.id))
                .map(|shortcut| outgoing(&shortcut.id, &shortcut.updated_at, &shortcut))
                .collect(),
            Kind::Vocabulary => self
                .stores()
                .vocabulary_entries()
                .into_iter()
                .filter(|entry| wanted(&entry.id))
                .map(|entry| outgoing(&entry.id, &entry.updated_at, &entry))
                .collect(),
            Kind::Note => self
                .with_notes(|notes| notes.notes())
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
                    for id in removed {
                        if let Err(error) = store.remove(id) {
                            log::warn!("Sync could not remove a note: {error:#}");
                        }
                        if let Err(error) = history.delete_note_screenshots(id) {
                            log::warn!("Sync could not remove a note's screenshots: {error:#}");
                        }
                    }
                    let mut stored = Vec::new();
                    for note in notes {
                        let version = (note.id.clone(), note.updated_at.clone());
                        match store.apply_synced(note) {
                            Ok(()) => stored.push(version),
                            Err(error) => log::warn!("Sync could not store a note: {error:#}"),
                        }
                    }
                    stored
                });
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
                self.stores().apply_synced_clipboard(entries, removed)
            }
        }
    }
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
