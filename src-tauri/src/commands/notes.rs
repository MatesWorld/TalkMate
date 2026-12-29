use std::sync::{Arc, Mutex};

use tauri::{AppHandle, Emitter, Manager, State};

use crate::managers::history::{HistoryManager, Screenshot};

use crate::stores::notes::{plain_text_to_html, Note, NoteStore, NoteVersion};

/// Emitted when the overlay saves a dictation or sync brings in changes, so
/// an open Notes page picks them up. Edits on the Notes page update that
/// page directly.
pub(crate) const NOTES_CHANGED_EVENT: &str = "notes-changed";

type Notes<'a> = State<'a, Mutex<NoteStore>>;

fn lock<'a>(notes: &'a Notes<'_>) -> std::sync::MutexGuard<'a, NoteStore> {
    notes
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The result of the user's own change to a note, for the page. A change
/// that worked is also one for sync to send.
fn changed<T>(result: anyhow::Result<T>) -> Result<T, String> {
    if result.is_ok() {
        crate::network_sync::changed();
    }
    result.map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn get_notes(notes: Notes<'_>) -> Vec<Note> {
    lock(&notes).notes()
}

#[tauri::command]
#[specta::specta]
pub fn create_note(notes: Notes<'_>, html: String) -> Result<Note, String> {
    changed(lock(&notes).create(&html))
}

/// Saves a dictation as a new note, with copies of its screenshots after
/// the text. From the Copy Fallback Modal and History.
#[tauri::command]
#[specta::specta]
pub fn save_dictation_to_notes(
    app: AppHandle,
    notes: Notes<'_>,
    text: String,
    screenshots: Option<Vec<String>>,
) -> Result<Note, String> {
    let screenshots = screenshots.unwrap_or_default();
    let html = plain_text_to_html(&text);
    let mut store = lock(&notes);
    let note = store.create(&html).map_err(|error| error.to_string())?;
    if !screenshots.is_empty() {
        let history = app.state::<Arc<HistoryManager>>();
        if let Err(error) = history.copy_screenshots_to_note(&screenshots, &note.id) {
            let _ = store.remove(&note.id);
            let _ = history.delete_note_screenshots(&note.id);
            return Err(error.to_string());
        }
    }
    drop(store);
    crate::network_sync::changed();
    let _ = app.emit(NOTES_CHANGED_EVENT, ());
    Ok(note)
}

/// The screenshots a note holds, to show them.
#[tauri::command]
#[specta::specta]
pub fn get_note_screenshots(app: AppHandle, id: String) -> Vec<Screenshot> {
    app.state::<Arc<HistoryManager>>()
        .note_screenshots(&id)
        .unwrap_or_default()
}

#[tauri::command]
#[specta::specta]
pub fn update_note(notes: Notes<'_>, id: String, html: String) -> Result<Note, String> {
    changed(lock(&notes).update(&id, &html))
}

#[tauri::command]
#[specta::specta]
pub fn delete_note(app: AppHandle, notes: Notes<'_>, id: String) -> Result<(), String> {
    changed(lock(&notes).remove(&id))?;
    if let Err(error) = app
        .state::<Arc<HistoryManager>>()
        .delete_note_screenshots(&id)
    {
        log::warn!("Could not delete a note's screenshots: {error:#}");
    }
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn get_note_versions(notes: Notes<'_>, id: String) -> Vec<NoteVersion> {
    lock(&notes).versions(&id)
}

#[tauri::command]
#[specta::specta]
pub fn restore_note_version(
    notes: Notes<'_>,
    id: String,
    version: NoteVersion,
) -> Result<Note, String> {
    changed(lock(&notes).restore(&id, version))
}
