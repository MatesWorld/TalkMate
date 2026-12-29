//! The downloaded update, and how it is installed.
//!
//! Rust holds the verified download, so "Update & restart" and quitting
//! install it the same way. A quit installs it only where that needs no
//! password and shows no window (see `installs_on_quit`), and only while
//! automatic updates are on.
//!
//! Side-by-side updates on Windows (see the "VERSION FOLDERS" notes in
//! `nsis/installer.nsi`):
//!
//! Windows launches each installed version through its numbered folder and
//! runs it from `<root>\versions\current\` (see windows_runtime.rs). To update, the
//! app downloads the signed installer through the updater plugin, which
//! verifies its signature, and runs it silently in update mode. The installer
//! unpacks the new version beside this one and points shortcuts, the taskbar
//! pin, autostart and the uninstall entry at it while this version keeps
//! running. "Restart to update" exits and starts the new exe, which removes
//! older version folders shortly after it starts.
//!
//! Automatic updates from the regular feed install as soon as the download
//! ends. Preview downloads wait for restart or quit: the installer changes
//! what launches next, and the user may leave preview before then.
//!
//! Elsewhere the download waits in `HELD`. macOS swaps the app bundle and an
//! AppImage is replaced by one rename, so neither is ever half installed.
//! Linux packages and Windows flat installs run their own installer, which
//! asks for a password or reopens the app: only "Update & restart" does that.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use tauri::{AppHandle, Manager};

const VERSIONS_DIR: &str = "versions";

/// The staged exe to start once the app has exited, set by `restart_to_update`.
static RELAUNCH: Mutex<Option<PathBuf>> = Mutex::new(None);

/// A downloaded, verified update that is not installed yet.
struct Held {
    update: tauri_plugin_updater::Update,
    bytes: Vec<u8>,
    preview_code: Option<String>,
}

static HELD: Mutex<Option<Arc<Held>>> = Mutex::new(None);

/// The longest a quit waits for its install.
const QUIT_LIMIT: std::time::Duration = std::time::Duration::from_secs(20);

/// How this copy of TalkMate takes an update.
#[cfg_attr(not(test), allow(dead_code))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Target {
    /// Windows: the new version is unpacked beside the running one.
    Beside,
    /// The macOS app bundle or the AppImage is replaced where it is.
    /// `writable`: the user may do that without a password.
    Replace { writable: bool },
    /// A system installer runs: a deb or rpm, or a Windows flat install.
    Installer,
}

/// Whether a quit installs the downloaded update: only with automatic
/// updates on, and only where it asks nothing and opens nothing. A version
/// whose install on quit did not finish before (`tried`) is left to
/// "Update & restart": the system may refuse it however writable the app
/// looks, and each try costs the quit its wait.
fn installs_on_quit(automatic: bool, target: Target, tried: bool) -> bool {
    automatic && !tried && matches!(target, Target::Beside | Target::Replace { writable: true })
}

/// Holds the version a quit is installing. It is removed once that install
/// has succeeded, so what it names later is a version not to try again.
const QUIT_TRY: &str = "update-on-quit";

fn held() -> std::sync::MutexGuard<'static, Option<Arc<Held>>> {
    HELD.lock().unwrap_or_else(|e| e.into_inner())
}

fn install_immediately(target: Target, automatic: bool, preview_code: Option<&str>) -> bool {
    target == Target::Beside && automatic && preview_code.is_none()
}

/// Why staging failed. Only a download is worth retrying; an installer that
/// failed once (antivirus, full disk, ...) is reported to the user instead.
#[derive(Debug, serde::Serialize, specta::Type)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum StageError {
    Download { message: String },
    Install { message: String },
}

impl StageError {
    fn download(error: impl std::fmt::Display) -> Self {
        Self::Download {
            message: error.to_string(),
        }
    }

    fn install(error: impl std::fmt::Display) -> Self {
        Self::Install {
            message: error.to_string(),
        }
    }
}

/// Downloads and verifies the update behind the updater plugin resource `rid`
/// using the preview code from the original check to decide when to install.
#[tauri::command]
#[specta::specta]
pub async fn stage_update(
    app: AppHandle,
    webview: tauri::Webview,
    rid: u32,
    preview_code: Option<String>,
) -> Result<(), StageError> {
    let mut update = {
        let resources = webview.resources_table();
        let update = resources
            .get::<tauri_plugin_updater::Update>(rid)
            .map_err(StageError::download)?;
        (*update).clone()
    };
    update.timeout = Some(std::time::Duration::from_secs(15 * 60));
    let bytes = update
        .download(|_, _| {}, || {})
        .await
        .map_err(StageError::download)?;
    let version = update.version.clone();
    let settings = crate::settings::get_settings(&app);
    if preview_code != settings.preview_code {
        return Ok(());
    }
    let update = Arc::new(Held {
        update,
        bytes,
        preview_code,
    });
    if install_immediately(
        target(),
        settings.update_checks_enabled,
        update.preview_code.as_deref(),
    ) {
        install_in_background(&app, update)
            .await
            .map_err(StageError::install)?;
        *held() = None;
        log::info!("Staged TalkMate {version}");
    } else {
        *held() = Some(update);
        log::info!("TalkMate {version} is downloaded");
    }
    Ok(())
}

/// Forgets the downloaded `version`, which must not be installed. Another
/// version downloaded since is kept.
#[tauri::command]
#[specta::specta]
pub fn discard_update(version: String) {
    let mut held = held();
    if held
        .as_ref()
        .is_some_and(|held| held.update.version == version)
    {
        *held = None;
    }
}

/// "Update & restart": installs the downloaded update, then starts
/// `version` in place of this one. A failed install keeps the download, so
/// it can be tried again.
#[tauri::command]
#[specta::specta]
pub async fn restart_to_update(app: AppHandle, version: String) -> Result<(), String> {
    let update = held().take_if(|held| held.update.version == version);
    match update {
        Some(update) => {
            if update.preview_code != crate::settings::get_settings(&app).preview_code {
                return Err("The update channel changed".into());
            }
            if let Err(e) = install_in_background(&app, update.clone()).await {
                *held() = Some(update);
                return Err(e);
            }
        }
        // Nothing was installed: a restart would start this version again.
        None if target() != Target::Beside => {
            return Err(format!("TalkMate {version} is not downloaded"));
        }
        None => {}
    }
    if target() != Target::Beside {
        app.restart();
    }
    let exe = staged_exe(&version).ok_or_else(|| format!("TalkMate {version} is not staged"))?;
    *RELAUNCH.lock().unwrap_or_else(|e| e.into_inner()) = Some(exe);
    app.exit(0);
    Ok(())
}

/// Installs the downloaded update as the app quits, where `installs_on_quit`
/// allows. Runs on `RunEvent::Exit`, once the microphone and server are
/// released. A quit from the tray or the window has drained its saves by
/// then; Cmd+Q, the Dock's Quit, a log out and a shutdown come straight
/// here, so `before` waits for them first. It waits no longer than
/// `QUIT_LIMIT`. An install that fails or does not finish is logged and not
/// tried at a quit again: that version waits for "Update & restart".
///
/// The plugin's macOS install asks for an administrator's password, on the
/// main thread, when the system refuses the swap. This runs on the main
/// thread and the app is leaving, so that question is never shown: the
/// install only runs out of time.
pub fn install_on_quit(app: &AppHandle, before: impl FnOnce()) {
    let Some(update) = held().take() else {
        return;
    };
    let version = update.update.version.clone();
    let tried = app.path().app_data_dir().ok().map(|dir| dir.join(QUIT_TRY));
    let tried_before = tried
        .as_ref()
        .and_then(|file| std::fs::read_to_string(file).ok())
        .is_some_and(|tried| tried == version);
    let settings = crate::settings::get_settings(app);
    if update.preview_code != settings.preview_code
        || !installs_on_quit(settings.update_checks_enabled, target(), tried_before)
    {
        return;
    }
    before();
    if let Some(file) = &tried {
        let _ = std::fs::write(file, &version);
    }
    let lock = lock_path(app);
    let (done, result) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = done.send(update.install(lock.as_deref()));
    });
    match result.recv_timeout(QUIT_LIMIT) {
        Ok(Ok(())) => {
            if let Some(file) = &tried {
                let _ = std::fs::remove_file(file);
            }
            log::info!("Installed TalkMate {version} on quit");
        }
        Ok(Err(e)) => log::warn!("Could not install TalkMate {version} on quit: {e}"),
        Err(_) => log::warn!("Installing TalkMate {version} on quit took too long"),
    }
}

/// Runs the install off the async runtime.
async fn install_in_background(app: &AppHandle, update: Arc<Held>) -> Result<(), String> {
    let lock = lock_path(app);
    tauri::async_runtime::spawn_blocking(move || update.install(lock.as_deref()))
        .await
        .map_err(|e| e.to_string())?
}

/// The file whose lock lets one TalkMate install at a time.
fn lock_path(app: &AppHandle) -> Option<PathBuf> {
    Some(app.path().app_data_dir().ok()?.join("update-install.lock"))
}

impl Held {
    /// Installs the update the way this copy of TalkMate takes one. The
    /// system drops the lock when the process ends, however it ends.
    fn install(&self, lock: Option<&Path>) -> Result<(), String> {
        let _lock = match lock {
            Some(path) => {
                let file = std::fs::File::create(path).map_err(|e| e.to_string())?;
                file.try_lock()
                    .map_err(|_| "Another TalkMate is installing an update".to_string())?;
                Some(file)
            }
            None => None,
        };
        if let Some(root) = install_root_of_running_app() {
            return run_installer(&root, &self.update.version, &self.bytes);
        }
        #[cfg(target_os = "linux")]
        if let (Target::Replace { .. }, Some(path)) = (target(), std::env::var_os("APPIMAGE")) {
            if self.bytes.starts_with(ELF) {
                return replace_file(Path::new(&path), &self.bytes).map_err(|e| e.to_string());
            }
        }
        self.update.install(&self.bytes).map_err(|e| e.to_string())
    }
}

#[cfg(target_os = "linux")]
const ELF: &[u8] = b"\x7fELF";

/// Puts `bytes` in place of the file at `path`, keeping its permissions. The
/// new file is complete before one rename swaps it in, so `path` is always
/// the old file or the new one, even if the computer is shutting down.
#[cfg(any(target_os = "linux", test))]
fn replace_file(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let mut name = path.file_name().unwrap_or_default().to_owned();
    name.push(".update");
    let new = path.with_file_name(name);
    let written = std::fs::metadata(path)
        .and_then(|old| {
            use std::io::Write;
            let mut file = std::fs::File::create(&new)?;
            file.write_all(bytes)?;
            file.set_permissions(old.permissions())?;
            // On disk before it takes the old file's place.
            file.sync_all()
        })
        .and_then(|()| std::fs::rename(&new, path));
    if written.is_err() {
        let _ = std::fs::remove_file(&new);
    }
    written
}

/// Whether the user may replace `path`: both it and its folder are writable.
#[cfg(unix)]
fn replaceable(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let writable = |path: &Path| {
        std::ffi::CString::new(path.as_os_str().as_bytes())
            .is_ok_and(|path| unsafe { libc::access(path.as_ptr(), libc::W_OK) } == 0)
    };
    writable(path) && path.parent().is_some_and(writable)
}

fn target() -> Target {
    #[cfg(windows)]
    return if install_root_of_running_app().is_some() {
        Target::Beside
    } else {
        Target::Installer
    };
    // The bundle holding `Contents/MacOS/<exe>`.
    #[cfg(target_os = "macos")]
    return Target::Replace {
        writable: std::env::current_exe()
            .ok()
            .and_then(|exe| exe.canonicalize().ok())
            .is_some_and(|exe| {
                exe.ancestors()
                    .nth(3)
                    .is_some_and(|app| app.extension() == Some("app".as_ref()) && replaceable(app))
            }),
    };
    #[cfg(not(any(windows, target_os = "macos")))]
    return match (
        tauri::utils::platform::bundle_type(),
        std::env::var_os("APPIMAGE"),
    ) {
        (Some(tauri::utils::config::BundleType::AppImage), Some(path)) => Target::Replace {
            writable: replaceable(Path::new(&path)),
        },
        _ => Target::Installer,
    };
}

/// Starts the staged version on `RunEvent::Exit`. By then the single-instance
/// plugin has released its lock, so the new process does not hand its launch
/// back to this one.
pub fn launch_staged_update() {
    let Some(exe) = RELAUNCH.lock().unwrap_or_else(|e| e.into_inner()).take() else {
        return;
    };
    let mut command = std::process::Command::new(&exe);
    command.args(std::env::args_os().skip(1));
    // Not this version's folder, which the new version deletes.
    if let Some(dir) = exe.parent() {
        command.current_dir(dir);
    }
    if let Err(e) = command.spawn() {
        log::error!("Could not start the staged update {}: {}", exe.display(), e);
    }
}

/// Deletes version folders older than the running one in the background. It
/// waits first: the version that started this one may still be exiting.
pub fn remove_outdated_versions() {
    let Some(root) = install_root_of_running_app() else {
        return;
    };
    let Some(own) = running_version_folder() else {
        return;
    };
    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_secs(30));
        let versions = root.join(VERSIONS_DIR);
        let Ok(entries) = std::fs::read_dir(&versions) else {
            return;
        };
        let names: Vec<String> = entries
            .filter_map(Result::ok)
            .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
            .filter_map(|entry| entry.file_name().into_string().ok())
            .collect();
        for name in outdated_versions(&own, names.iter().map(String::as_str)) {
            let folder = versions.join(name);
            if !is_installed_version(&folder, &exe) {
                continue;
            }
            match std::fs::remove_dir_all(folder) {
                Ok(()) => log::info!("Removed TalkMate {name}"),
                Err(e) => log::warn!("Could not remove TalkMate {name}: {e}"),
            }
        }
    });
}

// A version number alone is not proof of ownership in a custom install root.
// Both binaries also identify installs from before the NSIS ownership marker.
fn is_installed_version(folder: &Path, exe: &Path) -> bool {
    exe.file_name()
        .is_some_and(|name| folder.join(name).is_file())
        && folder.join("talkmate-server.exe").is_file()
}

/// Install root of a side-by-side install for an exe at
/// `<root>\versions\<version>\<exe>`.
fn install_root(exe: &Path) -> Option<&Path> {
    let versions = exe.parent()?.parent()?;
    if versions.file_name()?.eq_ignore_ascii_case(VERSIONS_DIR) {
        versions.parent()
    } else {
        None
    }
}

/// Like NSIS, only remove plain release versions. A suffix such as
/// `-backup` is valid semver but may name a user's copy.
fn outdated_versions<'a>(own: &str, siblings: impl IntoIterator<Item = &'a str>) -> Vec<&'a str> {
    let release = |name: &str| {
        semver::Version::parse(name)
            .ok()
            .filter(|v| v.pre.is_empty() && v.build.is_empty())
    };
    let Some(own) = release(own) else {
        return Vec::new();
    };
    siblings
        .into_iter()
        .filter(|name| release(name).is_some_and(|version| version < own))
        .collect()
}

fn install_root_of_running_app() -> Option<PathBuf> {
    if !cfg!(windows) {
        return None;
    }
    let exe = std::env::current_exe().ok()?;
    install_root(&exe).map(Path::to_path_buf)
}

fn running_version_folder() -> Option<String> {
    let exe = std::env::current_exe().ok()?;
    let folder = exe.parent()?.file_name()?.to_str()?;
    Some(if folder.eq_ignore_ascii_case("current") {
        env!("CARGO_PKG_VERSION").to_owned()
    } else {
        folder.to_owned()
    })
}

/// The exe of a staged `version`, if that version is installed. Validating the
/// version also keeps the path inside the versions folder.
fn staged_exe(version: &str) -> Option<PathBuf> {
    semver::Version::parse(version).ok()?;
    let root = install_root_of_running_app()?;
    let exe_name = std::env::current_exe().ok()?.file_name()?.to_owned();
    let exe = root.join(VERSIONS_DIR).join(version).join(exe_name);
    exe.is_file().then_some(exe)
}

/// Runs the verified installer silently in update mode against `root` and
/// waits for it. Without /R it does not start the app; this version keeps
/// running until the user restarts or quits.
#[cfg(windows)]
fn run_installer(root: &Path, version: &str, setup: &[u8]) -> Result<(), String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    if !setup.starts_with(b"MZ") {
        return Err("The update is not a Windows installer".into());
    }
    let path = std::env::temp_dir().join(format!("TalkMate-{version}-setup.exe"));
    std::fs::write(&path, setup).map_err(|e| e.to_string())?;
    // NSIS reads /D= verbatim: it must come last and must not be quoted.
    let status = std::process::Command::new(&path)
        .args(["/S", "/UPDATE"])
        .raw_arg(format!("/D={}", root.display()))
        .creation_flags(CREATE_NO_WINDOW)
        .status();
    let _ = std::fs::remove_file(&path);
    let status = status.map_err(|e| e.to_string())?;
    if !status.success() {
        return Err(format!("The update installer failed ({status})"));
    }
    if staged_exe(version).is_none() {
        return Err(format!(
            "The update installer did not install TalkMate {version}"
        ));
    }
    Ok(())
}

#[cfg(not(windows))]
fn run_installer(_root: &Path, _version: &str, _setup: &[u8]) -> Result<(), String> {
    unreachable!("only Windows installs stage updates")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn install_root_needs_a_versions_folder() {
        let root = Path::new("C:/Users/a/AppData/Local/TalkMate");
        assert_eq!(
            install_root(&root.join("versions/1.0.37/talkmate.exe")),
            Some(root)
        );
        assert_eq!(
            install_root(&root.join("Versions/1.0.37/talkmate.exe")),
            Some(root)
        );
        // Flat installs (1.0.36 and earlier) and dev builds
        assert_eq!(install_root(&root.join("talkmate.exe")), None);
        assert_eq!(install_root(Path::new("target/release/talkmate.exe")), None);
    }

    #[test]
    fn a_preview_never_selects_the_next_windows_version_on_download() {
        assert!(!install_immediately(Target::Beside, true, Some("tester")));
        assert!(install_immediately(Target::Beside, true, None));
        assert!(!install_immediately(Target::Beside, false, None));
        assert!(!install_immediately(Target::Installer, true, None));
    }

    #[test]
    fn a_quit_installs_only_quietly_and_only_with_automatic_updates() {
        let writable = Target::Replace { writable: true };
        assert!(installs_on_quit(true, writable, false));
        assert!(installs_on_quit(true, Target::Beside, false));
        // A password prompt or an installer window is never shown on quit.
        let locked = Target::Replace { writable: false };
        assert!(!installs_on_quit(true, locked, false));
        assert!(!installs_on_quit(true, Target::Installer, false));
        // Off: nothing installs until "Update & restart".
        for target in [writable, Target::Beside, Target::Installer] {
            assert!(!installs_on_quit(false, target, false));
        }
        // A version that did not install on an earlier quit is not tried again.
        assert!(!installs_on_quit(true, writable, true));
        assert!(!installs_on_quit(true, Target::Beside, true));
    }

    #[test]
    fn a_file_is_replaced_whole_or_not_at_all() {
        let dir = tempfile::tempdir().unwrap();
        let app = dir.path().join("TalkMate.AppImage");
        std::fs::write(&app, b"old").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&app, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        replace_file(&app, b"new").unwrap();
        assert_eq!(std::fs::read(&app).unwrap(), b"new");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&app).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o755);
        }
        // Nothing to replace: nothing is left behind either.
        let missing = dir.path().join("Missing.AppImage");
        assert!(replace_file(&missing, b"new").is_err());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[test]
    fn numbered_user_folders_are_not_installed_versions() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("0.1.0");
        let exe = Path::new("current/talkmate.exe");
        std::fs::create_dir(&folder).unwrap();
        std::fs::write(folder.join("notes"), b"mine").unwrap();
        assert!(!is_installed_version(&folder, exe));
        std::fs::write(folder.join("talkmate.exe"), b"app").unwrap();
        assert!(!is_installed_version(&folder, exe));
        std::fs::write(folder.join("talkmate-server.exe"), b"server").unwrap();
        assert!(is_installed_version(&folder, exe));
    }

    #[test]
    fn only_older_versions_are_outdated() {
        let siblings = [
            "1.0.36",
            "1.0.37",
            "1.0.38",
            "1.0.9",
            "notes",
            "1.0.36-backup",
            "1.0.36+copy",
            "1.1.0-beta.1",
        ];
        assert_eq!(
            outdated_versions("1.0.37", siblings),
            vec!["1.0.36", "1.0.9"]
        );
        assert_eq!(
            outdated_versions("1.1.0", siblings),
            vec!["1.0.36", "1.0.37", "1.0.38", "1.0.9"]
        );
        // A folder that is not a version never deletes anything.
        assert!(outdated_versions("dev", siblings).is_empty());
        assert!(outdated_versions("1.0.37-backup", siblings).is_empty());
    }
}
