use std::sync::Arc;

use tauri::{AppHandle, Emitter, State};

use crate::stores::suggestion_policy::SuggestionOutcome;
use crate::stores::{
    AddedMisspelling, ClipboardEntry, PersonalVocabularyEntry, TalkMateStores, VoiceShortcut,
};

#[tauri::command]
#[specta::specta]
pub fn get_personal_vocabulary(
    stores: State<'_, Arc<TalkMateStores>>,
) -> Vec<PersonalVocabularyEntry> {
    stores.vocabulary_entries()
}

#[tauri::command]
#[specta::specta]
pub fn add_personal_vocabulary(
    stores: State<'_, Arc<TalkMateStores>>,
    term: String,
    aliases: Vec<String>,
) -> Result<Vec<PersonalVocabularyEntry>, String> {
    stores
        .add_vocabulary(&term, &aliases, false)
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn update_personal_vocabulary(
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
    term: String,
    aliases: Vec<String>,
) -> Result<Vec<PersonalVocabularyEntry>, String> {
    stores
        .update_vocabulary(&id, &term, &aliases)
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn remove_personal_vocabulary(
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
) -> Result<Vec<PersonalVocabularyEntry>, String> {
    stores
        .remove_vocabulary(&id)
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn undo_vocabulary_learning(
    app: AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    ids: Vec<String>,
) -> Result<(), String> {
    let removed = stores.undo_learning(&ids).map_err(|e| e.to_string())?;
    // Words removed meanwhile are gone already, as Undo wants.
    if removed == 0
        && stores
            .vocabulary_entries()
            .iter()
            .any(|entry| ids.contains(&entry.id))
    {
        return Err("The learned words have changed.".into());
    }
    let _ = app.emit("vocabulary-changed", ());
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn undo_learned_misspelling(
    app: AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    added: AddedMisspelling,
) -> Result<(), String> {
    stores
        .undo_misspelling(&added)
        .map_err(|error| error.to_string())?;
    let _ = app.emit("vocabulary-changed", ());
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn accept_vocabulary_suggestion(
    app: AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    heard_text: String,
    term: String,
    kind: String,
) -> Result<Vec<PersonalVocabularyEntry>, String> {
    let entries = match kind.as_str() {
        "new_term" => stores.add_vocabulary(&term, &[], true),
        "new_alias" => stores.add_vocabulary_alias(&heard_text, &term),
        _ => return Err("Unknown vocabulary suggestion kind".into()),
    }
    .map_err(|error| error.to_string())?;
    stores.record_vocabulary_suggestion(&heard_text, &term, SuggestionOutcome::Accepted);
    let _ = app.emit("vocabulary-changed", ());
    Ok(entries)
}

#[tauri::command]
#[specta::specta]
pub fn record_vocabulary_suggestion_outcome(
    stores: State<'_, Arc<TalkMateStores>>,
    heard_text: String,
    term: String,
    outcome: String,
) -> Result<(), String> {
    let outcome = match outcome.as_str() {
        "dismissed" => SuggestionOutcome::Dismissed,
        "ignored" => SuggestionOutcome::Ignored,
        _ => return Err("Unknown vocabulary suggestion outcome".into()),
    };
    stores.record_vocabulary_suggestion(&heard_text, &term, outcome);
    Ok(())
}

/// The TalkMate Bar's Clipboard list, newest first. Always empty on Linux,
/// where nothing is recorded.
#[tauri::command]
#[specta::specta]
pub fn get_clipboard_entries(stores: State<'_, Arc<TalkMateStores>>) -> Vec<ClipboardEntry> {
    stores.clipboard_entries()
}

/// Pastes a Clipboard entry exactly as copied where the user is typing, or
/// offers it in the Copy Fallback Modal. The paste adds no entry.
#[tauri::command]
#[specta::specta]
pub fn insert_clipboard_entry(
    app: tauri::AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
) -> Result<(), String> {
    let entry = stores
        .clipboard_entries()
        .into_iter()
        .find(|entry| entry.id == id)
        .ok_or_else(|| "That copied text is no longer in the Clipboard list".to_string())?;
    crate::actions::insert_text_at_focus(&app, entry.text, true);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn delete_clipboard_entry(
    app: AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
) -> Result<(), String> {
    stores
        .remove_clipboard_entry(&id)
        .map_err(|error| error.to_string())?;
    crate::clipboard_watch::changed(&app);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn get_voice_shortcuts(stores: State<'_, Arc<TalkMateStores>>) -> Vec<VoiceShortcut> {
    stores.voice_shortcuts()
}

/// Pastes a Voice Shortcut's text where the user is typing, or offers it in
/// the Copy Fallback Modal. The TalkMate Bar's shortcut list.
#[tauri::command]
#[specta::specta]
pub fn insert_voice_shortcut(
    app: tauri::AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
) -> Result<(), String> {
    let shortcut = stores
        .voice_shortcuts()
        .into_iter()
        .find(|shortcut| shortcut.id == id)
        .ok_or_else(|| "That shortcut no longer exists".to_string())?;
    crate::actions::insert_text_at_focus(&app, shortcut.replacement, false);
    Ok(())
}

#[tauri::command]
#[specta::specta]
pub fn add_voice_shortcut(
    stores: State<'_, Arc<TalkMateStores>>,
    abbreviation: String,
    replacement: String,
    aliases: Vec<String>,
    typed_version: Option<String>,
) -> Result<Vec<VoiceShortcut>, String> {
    stores
        .add_voice_shortcut(
            &abbreviation,
            &replacement,
            &aliases,
            typed_version.as_deref(),
        )
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn update_voice_shortcut(
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
    abbreviation: String,
    replacement: String,
    aliases: Vec<String>,
    typed_version: Option<String>,
) -> Result<Vec<VoiceShortcut>, String> {
    stores
        .update_voice_shortcut(
            &id,
            &abbreviation,
            &replacement,
            &aliases,
            typed_version.as_deref(),
        )
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub fn remove_voice_shortcut(
    app: AppHandle,
    stores: State<'_, Arc<TalkMateStores>>,
    id: String,
) -> Result<Vec<VoiceShortcut>, String> {
    let remaining = stores
        .remove_voice_shortcut(&id)
        .map_err(|error| error.to_string())?;
    let _ = app.emit("voice-shortcut-removed", id);
    Ok(remaining)
}
