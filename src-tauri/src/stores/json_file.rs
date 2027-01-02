//! Atomic JSON persistence for the small list-shaped stores. Files are
//! pretty-printed with recursively sorted object keys so diffs and re-saves
//! stay stable, and written via temp-file + rename so a crash never leaves a
//! half-written file behind.

use std::fs;
use std::io::Write;
use std::path::Path;

use serde::{de::DeserializeOwned, Serialize};

/// Loads a JSON value from `path`. A missing, unreadable, or corrupt file
/// yields `default` — a bad file must never discard the caller's data model.
pub fn load_or<T: DeserializeOwned>(path: &Path, default: T) -> T {
    fs::read(path)
        .ok()
        .and_then(|data| serde_json::from_slice(&data).ok())
        .unwrap_or(default)
}

/// A missing list can be recreated from peers. A damaged one must not be
/// overwritten or advertised as empty.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Load {
    Missing,
    Complete,
    Failed,
}

impl Load {
    pub(super) fn check(self) -> anyhow::Result<()> {
        anyhow::ensure!(self != Self::Failed, "Could not read all saved items");
        Ok(())
    }
}

pub(super) fn load_list<T: DeserializeOwned>(path: &Path) -> (Vec<T>, Load) {
    match fs::read(path) {
        Ok(data) => match serde_json::from_slice(&data) {
            Ok(items) => (items, Load::Complete),
            Err(_) => (Vec::new(), Load::Failed),
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => (Vec::new(), Load::Missing),
        Err(_) => (Vec::new(), Load::Failed),
    }
}

/// Saves `value` as pretty-printed JSON with sorted keys, atomically.
/// Parent directories are created as needed (callers hand us a path inside
/// the Tauri app data directory, which may not exist on first run).
pub fn save<T: Serialize>(value: &T, path: &Path) -> anyhow::Result<()> {
    let mut sorted = serde_json::to_value(value)?;
    sorted.sort_all_objects();
    let json = serde_json::to_vec_pretty(&sorted)?;
    replace(path, |file| file.write_all(&json))
}

/// Saves `value` as compact JSON, atomically, and on the disk before it
/// replaces the old file. For a large file that is saved often.
pub fn save_compact<T: Serialize>(value: &T, path: &Path) -> anyhow::Result<()> {
    let json = serde_json::to_vec(value)?;
    replace(path, |file| {
        file.write_all(&json)?;
        file.sync_all()
    })
}

fn replace(
    path: &Path,
    write: impl FnOnce(&mut fs::File) -> std::io::Result<()>,
) -> anyhow::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let temp_path = path.with_extension("json.tmp");
    write(&mut fs::File::create(&temp_path)?)?;
    fs::rename(&temp_path, path)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde::Deserialize;

    #[derive(Debug, PartialEq, Serialize, Deserialize)]
    struct Sample {
        zebra: String,
        apple: u32,
    }

    #[test]
    fn load_or_returns_default_for_missing_or_corrupt_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("missing.json");
        assert_eq!(load_or::<Vec<u32>>(&path, vec![7]), vec![7]);

        fs::write(&path, "not json {").unwrap();
        assert_eq!(load_or::<Vec<u32>>(&path, vec![7]), vec![7]);
    }

    #[test]
    fn save_sorts_nested_keys_without_reordering_lists() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("list.json");
        let list = serde_json::json!({"items": [{"z": 2, "a": 3}, {"z": 0, "a": 1}]});
        save(&list, &path).unwrap();
        let written = fs::read_to_string(path).unwrap();
        assert_eq!(
            written.split_whitespace().collect::<String>(),
            r#"{"items":[{"a":3,"z":2},{"a":1,"z":0}]}"#
        );
    }

    #[test]
    fn save_writes_pretty_json_with_sorted_keys_and_round_trips() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("nested").join("sample.json");
        let sample = Sample {
            zebra: "z".into(),
            apple: 1,
        };

        save(&sample, &path).unwrap();

        let written = fs::read_to_string(&path).unwrap();
        assert!(written.contains('\n'), "expected pretty output");
        assert!(
            written.find("\"apple\"").unwrap() < written.find("\"zebra\"").unwrap(),
            "keys must be sorted"
        );
        assert_eq!(
            load_or(
                &path,
                Sample {
                    zebra: String::new(),
                    apple: 0
                }
            ),
            sample
        );
        assert!(
            !path.with_extension("json.tmp").exists(),
            "temp file must be renamed away"
        );
    }
}
