//! Atomic JSON persistence for the small list-shaped stores. Files are
//! pretty-printed with recursively sorted object keys so diffs and re-saves
//! stay stable, and written via temp-file + rename so a crash never leaves a
//! half-written file behind.

use std::fs;
use std::path::Path;

use serde::{de::DeserializeOwned, Serialize};
use serde_json::Value;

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
    let sorted = sort_keys(serde_json::to_value(value)?);
    let json = serde_json::to_string_pretty(&sorted)?;
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let temp_path = path.with_extension("json.tmp");
    fs::write(&temp_path, json)?;
    fs::rename(&temp_path, path)?;
    Ok(())
}

/// Rebuilds every object with its keys in sorted order. Done explicitly rather
/// than relying on `serde_json`'s map type, whose ordering flips if any crate
/// in the workspace turns on the `preserve_order` feature.
fn sort_keys(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut entries: Vec<(String, Value)> = map.into_iter().collect();
            entries.sort_by(|left, right| left.0.cmp(&right.0));
            Value::Object(
                entries
                    .into_iter()
                    .map(|(key, value)| (key, sort_keys(value)))
                    .collect(),
            )
        }
        Value::Array(items) => Value::Array(items.into_iter().map(sort_keys).collect()),
        other => other,
    }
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
