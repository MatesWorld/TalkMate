//! Windows Firewall remembers each listening executable by its full path.
//! Keep the updater's numbered installations, but start the app and its server
//! together from versions/current. Leave firewall permissions to Windows.

use std::fs::{self, File};
use std::io::{self, Write};
use std::os::windows::fs::MetadataExt;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

const ACTIVE: &str = "current";
const MARKER: &str = ".talkmate-version";
const SERVER: &str = "talkmate-server.exe";
const REPARSE_POINT: u32 = 0x400;

/// Only the NSIS installer writes the selection. An MSI, a development build
/// and a package audit all run directly from their existing locations.
pub fn redirect() -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    match launch(&exe) {
        Ok(started) => started,
        Err(error) => {
            // The original, complete version is still runnable, including on
            // read-only installations. Never launch a partially built folder.
            eprintln!("Could not activate TalkMate: {error}");
            false
        }
    }
}

fn launch(exe: &Path) -> io::Result<bool> {
    let Some(folder) = exe.parent() else {
        return Ok(false);
    };
    let Some(versions) = folder.parent() else {
        return Ok(false);
    };
    if !versions
        .file_name()
        .is_some_and(|s| s.eq_ignore_ascii_case("versions"))
    {
        return Ok(false);
    }
    let selected = fs::read_to_string(versions.join("selected"))?;
    if semver::Version::parse(&selected).is_err() {
        return Ok(false);
    }
    let source = versions.join(&selected);
    let active = versions.join(ACTIVE);
    let Some(name) = exe.file_name() else {
        return Ok(false);
    };
    // Never swap or launch through a junction at either end.
    if fs::symlink_metadata(&source)?.file_attributes() & REPARSE_POINT != 0
        || fs::symlink_metadata(&active).is_ok_and(|m| m.file_attributes() & REPARSE_POINT != 0)
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    if folder == active {
        // A taskbar pin or login item may launch the previous active version
        // directly. Leave that process before the new version replaces it.
        if fs::read_to_string(active.join(MARKER))? == selected {
            return Ok(false);
        }
        return start(&source, name);
    }
    if folder != source {
        // A shortcut left pointing at an older numbered version must not
        // start another network listener under that old path.
        return if folder
            .file_name()
            .and_then(|v| v.to_str())
            .is_some_and(|v| semver::Version::parse(v).is_ok())
        {
            start(&source, name)
        } else {
            Ok(false)
        };
    }

    // Serialize simultaneous launches through shortcuts, login and deep links.
    let lock = File::options()
        .write(true)
        .create(true)
        .truncate(false)
        .open(versions.join(".activate"))?;
    lock.lock()?;
    if fs::read_to_string(active.join(MARKER)).ok().as_ref() != Some(&selected)
        || !active.join(name).is_file()
        || !active.join(SERVER).is_file()
    {
        activate(&source, &active, &selected, name)?;
    }
    start(&active, name)
}

fn start(folder: &Path, name: &std::ffi::OsStr) -> io::Result<bool> {
    Command::new(folder.join(name))
        .current_dir(folder)
        .args(std::env::args_os().skip(1))
        .spawn()?;
    Ok(true)
}

fn activate(source: &Path, active: &Path, version: &str, name: &std::ffi::OsStr) -> io::Result<()> {
    if !source.join(name).is_file() || !source.join(SERVER).is_file() {
        return Err(io::ErrorKind::NotFound.into());
    }
    if active.exists() && !active.join(MARKER).is_file() {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    let work = tempfile::tempdir_in(source.parent().unwrap())?;
    let next = work.path().join("next");
    mirror(source, &next)?;
    // Never overwrite a hard-linked file in the original installation.
    File::create_new(next.join(MARKER))?.write_all(version.as_bytes())?;
    let previous = work.path().join("previous");
    if active.exists() {
        // Restart-to-update can race the final moments of the old process.
        // A second launch while it is still in use must leave it intact.
        let until = Instant::now() + Duration::from_secs(3);
        for path in [active.join(name), active.join(SERVER)] {
            while path.exists() && File::options().write(true).open(&path).is_err() {
                if Instant::now() >= until {
                    return Err(io::ErrorKind::WouldBlock.into());
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        fs::rename(active, &previous)?;
    }
    if let Err(error) = fs::rename(&next, active) {
        if previous.exists() {
            if let Err(restore) = fs::rename(&previous, active) {
                // Keep the last working files if Windows locked the destination.
                let _ = work.keep();
                return Err(restore);
            }
        }
        return Err(error);
    }
    Ok(())
}

/// Hard links keep one copy of each installed file on NTFS. A volume that
/// doesn't support links gets an independent copy instead.
fn mirror(source: &Path, dest: &Path) -> io::Result<()> {
    fs::create_dir(dest)?;
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        // Do not follow junctions or symlinks outside the installed version.
        if entry.metadata()?.file_attributes() & REPARSE_POINT != 0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        let kind = entry.file_type()?;
        let target = dest.join(entry.file_name());
        if kind.is_dir() {
            mirror(&entry.path(), &target)?;
        } else if kind.is_file() {
            if fs::hard_link(entry.path(), &target).is_err() {
                fs::copy(entry.path(), target)?;
            }
        } else {
            return Err(io::ErrorKind::InvalidData.into());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsStr;

    #[test]
    fn a_partial_update_cannot_displace_the_working_pair() {
        let dir = tempfile::tempdir().unwrap();
        let active = dir.path().join(ACTIVE);
        let name = OsStr::new("talkmate.exe");
        let first = dir.path().join("1.0.0");
        fs::create_dir(&first).unwrap();
        fs::write(first.join(name), "app one").unwrap();
        fs::write(first.join(SERVER), "server one").unwrap();
        activate(&first, &active, "1.0.0", name).unwrap();

        let next = dir.path().join("1.0.1");
        fs::create_dir(&next).unwrap();
        fs::write(next.join(name), "app two").unwrap();
        assert!(activate(&next, &active, "1.0.1", name).is_err());
        assert_eq!(fs::read_to_string(active.join(name)).unwrap(), "app one");
        assert_eq!(
            fs::read_to_string(active.join(SERVER)).unwrap(),
            "server one"
        );

        fs::write(next.join(SERVER), "server two").unwrap();
        activate(&next, &active, "1.0.1", name).unwrap();
        assert_eq!(fs::read_to_string(active.join(name)).unwrap(), "app two");
        assert_eq!(
            fs::read_to_string(active.join(SERVER)).unwrap(),
            "server two"
        );
        assert_eq!(
            fs::read_to_string(first.join(SERVER)).unwrap(),
            "server one"
        );
    }

    #[test]
    fn only_a_selected_version_can_activate() {
        let dir = tempfile::tempdir().unwrap();
        let versions = dir.path().join("versions");
        let exe = versions.join("1.0.0/talkmate.exe");
        fs::create_dir_all(exe.parent().unwrap()).unwrap();
        assert!(!launch(&dir.path().join("debug/talkmate.exe")).unwrap());
        for invalid in ["", "../outside", "1.0.0/../other", "current"] {
            fs::write(versions.join("selected"), invalid).unwrap();
            assert!(!launch(&exe).unwrap());
        }
        assert!(!versions.join(ACTIVE).exists());
    }
}
