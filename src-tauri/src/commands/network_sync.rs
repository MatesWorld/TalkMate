//! Settings › Devices: Network access, the devices paired for sync, and
//! what this computer shares with them (`network_sync/`).

use std::sync::{Arc, Mutex};

use serde::Serialize;
use specta::Type;
use tauri::State;

use crate::network_sync::wire::parse_address;
use crate::network_sync::{self, NetworkSync, NetworkSyncStatus, SyncCode, DEFAULT_PORT};
use crate::paired_computer::Found;

use super::ai_models::FoundComputer;

/// Why a command failed: `problem` is a word the windows know
/// (`wrong_code`, `code_used`, `no_code`, `unreachable`, `bad_address`,
/// `failed`, …), `message` says it to a person.
#[derive(Debug, Clone, Serialize, Type)]
pub struct NetworkSyncError {
    pub problem: String,
    pub message: String,
}

impl NetworkSyncError {
    fn failed(error: impl std::fmt::Display) -> Self {
        Self {
            problem: "failed".into(),
            message: error.to_string(),
        }
    }
}

impl From<network_sync::client::Failure> for NetworkSyncError {
    fn from(failure: network_sync::client::Failure) -> Self {
        Self {
            problem: failure.problem().to_string(),
            message: failure.to_string(),
        }
    }
}

/// The computers that sync, found by the last search.
#[derive(Default)]
pub struct FoundSyncComputers(Mutex<Vec<Found>>);

type Sync<'a> = State<'a, Arc<NetworkSync>>;

#[tauri::command]
#[specta::specta]
pub fn get_network_sync(sync: Sync<'_>) -> NetworkSyncStatus {
    sync.status()
}

/// Turns Network access on or off.
#[tauri::command]
#[specta::specta]
pub fn set_network_access(sync: Sync<'_>, on: bool) -> Result<(), NetworkSyncError> {
    sync.set_enabled(on).map_err(NetworkSyncError::failed)
}

/// Changes one setting for a paired device.
#[tauri::command]
#[specta::specta]
pub fn set_network_sync_kind(
    sync: Sync<'_>,
    id: String,
    kind: String,
    on: bool,
) -> Result<(), NetworkSyncError> {
    sync.set_choice(&id, &kind, on)
        .map_err(NetworkSyncError::failed)
}

/// Shows a new Pairing Code: six digits for a computer, a QR code for a phone.
#[tauri::command]
#[specta::specta]
pub fn create_sync_code(
    sync: Sync<'_>,
    models: Option<String>,
) -> Result<SyncCode, NetworkSyncError> {
    sync.offer(models).map_err(NetworkSyncError::failed)
}

/// Copy only the current digits, keeping them out of shared Clipboard history.
#[tauri::command]
#[specta::specta]
pub fn copy_sync_code(app: tauri::AppHandle, sync: Sync<'_>) -> Result<(), NetworkSyncError> {
    use tauri_plugin_clipboard_manager::ClipboardExt;
    let digits = sync.active_digits().map_err(NetworkSyncError::failed)?;
    #[cfg(not(target_os = "linux"))]
    let _own = crate::clipboard_watch::own_write();
    app.clipboard()
        .write_text(digits)
        .map_err(NetworkSyncError::failed)
}

#[tauri::command]
#[specta::specta]
pub fn cancel_sync_code(sync: Sync<'_>) {
    sync.cancel_code();
}

/// The TalkMate computers on the local network with Network access on.
#[tauri::command]
#[specta::specta]
pub async fn find_sync_computers(
    sync: Sync<'_>,
    found: State<'_, FoundSyncComputers>,
) -> Result<Vec<FoundComputer>, NetworkSyncError> {
    let me = sync.config().device;
    let computers =
        tauri::async_runtime::spawn_blocking(move || network_sync::discovery::browse(&me))
            .await
            .map_err(NetworkSyncError::failed)?;
    let shown = computers
        .iter()
        .map(|computer| FoundComputer {
            id: computer.id.clone(),
            name: computer.name.clone(),
            system: computer.system.clone(),
        })
        .collect();
    *found.0.lock().unwrap_or_else(|e| e.into_inner()) = computers;
    Ok(shown)
}

/// Pairs with another computer, found by [`find_sync_computers`] or at an
/// address the user typed, with the six digits it shows. Returns its name.
#[tauri::command]
#[specta::specta]
pub async fn pair_sync_computer(
    sync: Sync<'_>,
    found: State<'_, FoundSyncComputers>,
    computer: Option<String>,
    address: Option<String>,
    code: String,
) -> Result<String, NetworkSyncError> {
    let (hosts, port) = match (computer, address) {
        (_, Some(address)) if !address.trim().is_empty() => {
            let (host, port) =
                parse_address(&address, DEFAULT_PORT).ok_or_else(|| NetworkSyncError {
                    problem: "bad_address".into(),
                    message: "that is not an address".into(),
                })?;
            (vec![host], port)
        }
        (Some(computer), _) => {
            let found = found
                .0
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .iter()
                .find(|found| found.id == computer)
                .cloned()
                .ok_or_else(|| NetworkSyncError {
                    problem: "unreachable".into(),
                    message: "that computer is no longer on the network".into(),
                })?;
            (found.hosts, found.port)
        }
        _ => {
            return Err(NetworkSyncError {
                problem: "bad_address".into(),
                message: "choose a computer or type its address".into(),
            })
        }
    };
    Ok(sync.pair_with(&hosts, port, &code).await?)
}

/// Removes a paired device here, and tells it when it can be reached.
#[tauri::command]
#[specta::specta]
pub async fn remove_sync_device(sync: Sync<'_>, id: String) -> Result<(), NetworkSyncError> {
    let me = sync.config().device;
    let removed = sync.remove(&id).await.map_err(NetworkSyncError::failed)?;
    if let Some((device, Some(key))) = removed {
        if !device.removed_there {
            // Not waited for: the row goes at once.
            tauri::async_runtime::spawn(async move {
                network_sync::client::forget(&device, &me, &key).await;
            });
        }
    }
    Ok(())
}

/// Syncs with the paired computers now.
#[tauri::command]
#[specta::specta]
pub fn sync_devices_now() {
    network_sync::changed();
}
