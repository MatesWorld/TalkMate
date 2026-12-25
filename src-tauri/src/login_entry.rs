//! Earlier versions could start ServeMate at login, without the app. Now
//! the server runs only while the app does, so the app removes that entry
//! once at each start. It was the user's own: a value under the Run key on
//! Windows, a LaunchAgent on macOS, an XDG autostart entry on Linux.

use tauri::AppHandle;

/// Removes the entry that started ServeMate at login, if one is there.
pub fn remove(app: &AppHandle) {
    match remove_entry(app) {
        Ok(true) => log::info!("ServeMate no longer starts at login"),
        Ok(false) => {}
        Err(error) => log::warn!("ServeMate's login entry could not be removed: {error:#}"),
    }
}

/// Whether an entry was there.
#[cfg(windows)]
fn remove_entry(app: &AppHandle) -> anyhow::Result<bool> {
    use winreg::enums::{HKEY_CURRENT_USER, KEY_SET_VALUE};
    let run = match winreg::RegKey::predef(HKEY_CURRENT_USER).open_subkey_with_flags(
        r"Software\Microsoft\Windows\CurrentVersion\Run",
        KEY_SET_VALUE,
    ) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        run => run?,
    };
    // Named "TalkMate Server", ServeMate's first name.
    match run.delete_value(format!("{} Server", app.package_info().name)) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        removed => removed.map(|()| true).map_err(Into::into),
    }
}

/// Whether an entry was there.
#[cfg(not(windows))]
fn remove_entry(app: &AppHandle) -> anyhow::Result<bool> {
    let identifier = &app.config().identifier;
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
    #[cfg(target_os = "macos")]
    let path = home.map(|home| {
        home.join("Library/LaunchAgents")
            .join(format!("{identifier}.server.plist"))
    });
    #[cfg(not(target_os = "macos"))]
    let path = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|folder| !folder.is_empty())
        .map(std::path::PathBuf::from)
        .or_else(|| home.map(|home| home.join(".config")))
        .map(|config| {
            config
                .join("autostart")
                .join(format!("{identifier}.server.desktop"))
        });
    let Some(path) = path else {
        return Ok(false);
    };
    match std::fs::remove_file(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        removed => removed.map(|()| true).map_err(Into::into),
    }
}
