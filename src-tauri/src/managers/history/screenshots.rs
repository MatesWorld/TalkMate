//! Screenshots that belong to a dictation or a note. Each is a PNG file in
//! `screenshots/` in the app data folder, with a row in history.db. A
//! dictation's screenshots stay until the dictation is deleted, here or on
//! another computer. Expiring its audio leaves them.
//!
//! Paired computers exchange each screenshot in parts
//! ([`ScreenshotPart`]). Parts can arrive in any order and over several
//! syncs: they wait in `screenshot_parts` until the last one is in.

use super::{HistoryEntry, HistoryManager};
use anyhow::{ensure, Result};
use base64::{engine::general_purpose::STANDARD, Engine};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use specta::Type;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use talkmate_core::sync::merge::Kind;
use talkmate_core::sync::payloads::{
    screenshot_part_id, screenshot_parts, ScreenshotPart, MAX_SCREENSHOT_BYTES,
    SCREENSHOT_PART_BYTES,
};

pub(super) const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS screenshots (
        id TEXT PRIMARY KEY,
        owner TEXT NOT NULL,
        number INTEGER NOT NULL,
        bytes INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        mime TEXT NOT NULL DEFAULT 'image/png',
        sample INTEGER,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_screenshots_owner ON screenshots(owner, number);
    CREATE TABLE IF NOT EXISTS screenshot_parts (
        screenshot TEXT NOT NULL,
        part INTEGER NOT NULL,
        parts INTEGER NOT NULL,
        owner TEXT NOT NULL,
        number INTEGER NOT NULL,
        bytes INTEGER NOT NULL,
        sha256 TEXT NOT NULL,
        mime TEXT NOT NULL,
        sample INTEGER,
        data BLOB NOT NULL,
        PRIMARY KEY (screenshot, part)
    );";

/// The owner of a note's screenshots.
pub fn note_owner(note_id: &str) -> String {
    format!("note:{note_id}")
}

/// A screenshot as the app shows it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize, Type)]
pub struct Screenshot {
    pub id: String,
    /// Its number in the text: `[image 1]` is 1.
    pub number: u32,
    /// Only native copy, drag and paste need the path.
    #[serde(skip)]
    pub path: String,
}

/// A new screenshot: the recording sample it was marked at, and its PNG.
pub struct NewScreenshot {
    pub sample: Option<u64>,
    pub letter: char,
    pub png: Vec<u8>,
}

struct Row {
    id: String,
    owner: String,
    number: u32,
    bytes: u64,
    sha256: String,
    mime: String,
    sample: Option<u64>,
}

fn sha256(bytes: &[u8]) -> String {
    Sha256::digest(bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// An id that names a file in the folder and nothing else.
fn safe_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

fn file(directory: &Path, id: &str) -> PathBuf {
    directory.join(format!("{id}.png"))
}

fn shown(directory: &Path, id: String, number: u32) -> Screenshot {
    Screenshot {
        path: file(directory, &id).to_string_lossy().into_owned(),
        id,
        number,
    }
}

fn owner_of_entry(conn: &Connection, id: i64) -> Result<String> {
    Ok(conn
        .query_row(
            "SELECT sync_id FROM transcription_history WHERE id = ?1",
            params![id],
            |row| row.get::<_, Option<String>>(0),
        )?
        .unwrap_or_default())
}

fn of_owner(conn: &Connection, directory: &Path, owner: &str) -> Result<Vec<Screenshot>> {
    let mut statement =
        conn.prepare("SELECT id, number FROM screenshots WHERE owner = ?1 ORDER BY number")?;
    let rows = statement
        .query_map(params![owner], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<Vec<(String, u32)>>>()?;
    Ok(rows
        .into_iter()
        .map(|(id, number)| shown(directory, id, number))
        .collect())
}

/// Writes `png` and files it under `owner`, numbered after what it has.
fn insert(
    conn: &Connection,
    directory: &Path,
    owner: &str,
    number: Option<u32>,
    sample: Option<u64>,
    png: &[u8],
) -> Result<Screenshot> {
    ensure!(
        png.len() <= MAX_SCREENSHOT_BYTES,
        "The screenshot is too large"
    );
    std::fs::create_dir_all(directory)?;
    let id = uuid::Uuid::new_v4().to_string();
    let path = file(directory, &id);
    let number = match number {
        Some(number) => number,
        None => conn.query_row(
            "SELECT COALESCE(MAX(number), 0) + 1 FROM screenshots WHERE owner = ?1",
            params![owner],
            |row| row.get(0),
        )?,
    };
    std::fs::write(&path, png)?;
    let inserted = conn.execute(
        "INSERT INTO screenshots (id, owner, number, bytes, sha256, mime, sample, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 'image/png', ?6, ?7)",
        params![
            id,
            owner,
            number,
            png.len() as i64,
            sha256(png),
            sample.map(|s| s as i64),
            chrono::Utc::now().timestamp_millis()
        ],
    );
    if let Err(error) = inserted {
        let _ = std::fs::remove_file(&path);
        return Err(error.into());
    }
    Ok(shown(directory, id, number))
}

/// Deletes one screenshot, its file and any parts still arriving.
fn remove(conn: &Connection, directory: &Path, id: &str) -> Result<()> {
    conn.execute("DELETE FROM screenshots WHERE id = ?1", params![id])?;
    conn.execute(
        "DELETE FROM screenshot_parts WHERE screenshot = ?1",
        params![id],
    )?;
    if safe_id(id) {
        match std::fs::remove_file(file(directory, id)) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                log::warn!("Could not delete a screenshot file: {error}")
            }
            _ => {}
        }
    }
    Ok(())
}

/// Deletes every screenshot `owner` holds.
pub(super) fn remove_owner(conn: &Connection, directory: &Path, owner: &str) -> Result<()> {
    let ids: Vec<String> = conn
        .prepare("SELECT id FROM screenshots WHERE owner = ?1 UNION SELECT screenshot FROM screenshot_parts WHERE owner = ?1")?
        .query_map(params![owner], |row| row.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for id in ids {
        remove(conn, directory, &id)?;
    }
    Ok(())
}

/// Fills in each entry's screenshots.
pub(super) fn attach(
    conn: &Connection,
    directory: &Path,
    entries: &mut [HistoryEntry],
) -> Result<()> {
    if entries.is_empty() {
        return Ok(());
    }
    let ids: Vec<i64> = entries.iter().map(|entry| entry.id).collect();
    let mut statement = conn.prepare(
        "SELECT h.id, s.id, s.number FROM screenshots s
         JOIN transcription_history h ON h.sync_id = s.owner
         WHERE h.id IN (SELECT value FROM json_each(?1))
         ORDER BY s.number",
    )?;
    let mut found: HashMap<i64, Vec<Screenshot>> = HashMap::new();
    for row in statement.query_map(params![serde_json::to_string(&ids)?], |row| {
        Ok((row.get::<_, i64>(0)?, row.get(1)?, row.get(2)?))
    })? {
        let (entry, id, number) = row?;
        found
            .entry(entry)
            .or_default()
            .push(shown(directory, id, number));
    }
    for entry in entries {
        entry.screenshots = found.remove(&entry.id).unwrap_or_default();
    }
    Ok(())
}

/// Every part of the screenshots sync carries: a dictation's once it has
/// text, and a note's. Parts still arriving are listed too, so sync does not
/// take them for deleted.
fn versions(conn: &Connection, kind: Kind) -> Result<Vec<(String, String)>> {
    let mut versions = Vec::new();
    let mut statement = conn.prepare(
        // A dictation without text stays on this computer, and so do its
        // screenshots. One that came in ahead of its dictation is held.
        "SELECT s.id, s.bytes, s.sha256 FROM screenshots s
         WHERE (s.owner LIKE 'note:%') = ?1 AND s.owner != ''
            AND (?1 OR NOT EXISTS (
                SELECT 1 FROM transcription_history h
                WHERE h.sync_id = s.owner AND h.transcription_text = ''))
         ORDER BY s.created_at, s.id",
    )?;
    for row in statement.query_map([kind == Kind::NoteScreenshot], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, String>(2)?,
        ))
    })? {
        let (id, bytes, sha256) = row?;
        for part in 0..screenshot_parts(bytes as usize) {
            versions.push((screenshot_part_id(&id, part), version(&sha256)));
        }
    }
    let mut statement = conn.prepare(
        "SELECT screenshot, part, sha256 FROM screenshot_parts
         WHERE (owner LIKE 'note:%') = ?1 ORDER BY screenshot, part",
    )?;
    for row in statement.query_map([kind == Kind::NoteScreenshot], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, u32>(1)?,
            row.get::<_, String>(2)?,
        ))
    })? {
        let (id, part, sha256) = row?;
        versions.push((screenshot_part_id(&id, part), version(&sha256)));
    }
    Ok(versions)
}

/// A screenshot never changes, so its hash is every part's version.
fn version(sha256: &str) -> String {
    sha256.chars().take(16).collect()
}

/// Splits a part's id into the screenshot's id and the part's place.
fn split(part_id: &str) -> Option<(&str, u32)> {
    let (id, part) = part_id.rsplit_once('.')?;
    Some((id, part.parse().ok()?)).filter(|(id, _)| safe_id(id))
}

fn payloads(
    conn: &Connection,
    directory: &Path,
    kind: Kind,
    ids: &[String],
) -> Result<Vec<(String, ScreenshotPart)>> {
    let mut wanted: HashMap<&str, Vec<u32>> = HashMap::new();
    for (id, part) in ids.iter().filter_map(|id| split(id)) {
        wanted.entry(id).or_default().push(part);
    }
    let mut payloads = Vec::new();
    for (id, parts) in wanted {
        let Some(row) = conn
            .query_row(
                "SELECT id, owner, number, bytes, sha256, mime, sample FROM screenshots
                 WHERE id = ?1 AND (owner LIKE 'note:%') = ?2 AND owner != ''",
                params![id, kind == Kind::NoteScreenshot],
                |row| {
                    Ok(Row {
                        id: row.get(0)?,
                        owner: row.get(1)?,
                        number: row.get(2)?,
                        bytes: row.get::<_, i64>(3)? as u64,
                        sha256: row.get(4)?,
                        mime: row.get(5)?,
                        sample: row.get::<_, Option<i64>>(6)?.map(|s| s as u64),
                    })
                },
            )
            .optional()?
        else {
            continue;
        };
        let bytes = match std::fs::read(file(directory, &row.id)) {
            Ok(bytes) if sha256(&bytes) == row.sha256 => bytes,
            _ => {
                log::warn!("A screenshot file is missing or changed; it is not synced");
                continue;
            }
        };
        let count = screenshot_parts(bytes.len());
        for part in parts.into_iter().filter(|part| *part < count) {
            let start = part as usize * SCREENSHOT_PART_BYTES;
            let end = (start + SCREENSHOT_PART_BYTES).min(bytes.len());
            payloads.push((
                version(&row.sha256),
                ScreenshotPart {
                    screenshot: row.id.clone(),
                    owner: row.owner.clone(),
                    number: row.number,
                    part,
                    parts: count,
                    bytes: row.bytes,
                    sha256: row.sha256.clone(),
                    mime: row.mime.clone(),
                    sample: row.sample,
                    data: STANDARD.encode(&bytes[start..end]),
                },
            ));
        }
    }
    Ok(payloads)
}

/// Files incoming parts, and deletes the screenshots of `removed` parts.
/// A screenshot is written once its last part is in and its hash matches.
/// Returns each part stored with its version.
fn apply(
    conn: &mut Connection,
    directory: &Path,
    kind: Kind,
    incoming: &[ScreenshotPart],
    removed: &[String],
) -> Result<Vec<(String, String)>> {
    let transaction = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let mut stored = Vec::new();
    let mut touched = Vec::new();
    for part in incoming {
        let valid = safe_id(&part.screenshot)
            && !part.owner.is_empty()
            && part.owner.starts_with("note:") == (kind == Kind::NoteScreenshot)
            && part.parts == screenshot_parts(part.bytes as usize)
            && part.part < part.parts
            && part.bytes as usize <= MAX_SCREENSHOT_BYTES
            && part.mime == "image/png"
            && part.sha256.len() == 64;
        let Some(data) = valid
            .then(|| STANDARD.decode(&part.data).ok())
            .flatten()
            .filter(|data| data.len() <= SCREENSHOT_PART_BYTES)
        else {
            log::warn!("Sync skipped a screenshot part it cannot read");
            continue;
        };
        let id = screenshot_part_id(&part.screenshot, part.part);
        let existing_owner: Option<String> = transaction
            .query_row(
                "SELECT owner FROM screenshots WHERE id = ?1 UNION ALL
             SELECT owner FROM screenshot_parts WHERE screenshot = ?1 LIMIT 1",
                params![part.screenshot],
                |row| row.get(0),
            )
            .optional()?;
        if existing_owner.is_some_and(|owner| owner != part.owner) {
            continue;
        }
        let complete: Option<String> = transaction
            .query_row(
                "SELECT sha256 FROM screenshots WHERE id = ?1",
                params![part.screenshot],
                |row| row.get(0),
            )
            .optional()?;
        if complete.as_deref() != Some(part.sha256.as_str()) {
            transaction.execute(
                "INSERT OR REPLACE INTO screenshot_parts
                 (screenshot, part, parts, owner, number, bytes, sha256, mime, sample, data)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                params![
                    part.screenshot,
                    part.part,
                    part.parts,
                    part.owner,
                    part.number,
                    part.bytes as i64,
                    part.sha256,
                    part.mime,
                    part.sample.map(|s| s as i64),
                    data
                ],
            )?;
            if !touched.contains(&part.screenshot) {
                touched.push(part.screenshot.clone());
            }
        }
        stored.push((id, version(&part.sha256)));
    }
    for id in &touched {
        assemble(&transaction, directory, id)?;
    }
    let mut gone = Vec::new();
    for (id, _) in removed.iter().filter_map(|id| split(id)) {
        if !gone.contains(&id) && transaction.query_row(
            "SELECT EXISTS (SELECT 1 FROM screenshots WHERE id = ?1 AND (owner LIKE 'note:%') = ?2
             UNION ALL SELECT 1 FROM screenshot_parts WHERE screenshot = ?1 AND (owner LIKE 'note:%') = ?2)",
            params![id, kind == Kind::NoteScreenshot], |row| row.get::<_, bool>(0),
        )? {
            gone.push(id);
            remove(&transaction, directory, id)?;
        }
    }
    transaction.commit()?;
    Ok(stored)
}

/// Writes a screenshot once all its parts, with one hash, are in.
fn assemble(conn: &Connection, directory: &Path, id: &str) -> Result<()> {
    let mut statement = conn.prepare(
        "SELECT part, parts, owner, number, bytes, sha256, sample, data
         FROM screenshot_parts WHERE screenshot = ?1 ORDER BY part",
    )?;
    let parts = statement
        .query_map(params![id], |row| {
            Ok((
                row.get::<_, u32>(0)?,
                row.get::<_, u32>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, u32>(3)?,
                row.get::<_, i64>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, Option<i64>>(6)?,
                row.get::<_, Vec<u8>>(7)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let Some((_, count, owner, number, bytes, hash, sample, _)) = parts.last().cloned() else {
        return Ok(());
    };
    // A screenshot that changed in between leaves parts of two versions.
    let current: Vec<_> = parts.iter().filter(|p| p.5 == hash).collect();
    if current.len() < count as usize || current.iter().enumerate().any(|(i, p)| p.0 != i as u32) {
        return Ok(());
    }
    let png: Vec<u8> = current.iter().flat_map(|p| p.7.iter().copied()).collect();
    // Roll back this page and keep previously accepted parts for the retry.
    ensure!(
        png.len() as i64 == bytes && sha256(&png) == hash,
        "A synced screenshot did not match its size or hash"
    );
    conn.execute(
        "DELETE FROM screenshot_parts WHERE screenshot = ?1",
        params![id],
    )?;
    std::fs::create_dir_all(directory)?;
    let path = file(directory, id);
    std::fs::write(&path, &png)?;
    conn.execute(
        "INSERT OR REPLACE INTO screenshots (id, owner, number, bytes, sha256, mime, sample, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 'image/png', ?6, ?7)",
        params![
            id,
            owner,
            number,
            bytes,
            hash,
            sample,
            chrono::Utc::now().timestamp_millis()
        ],
    )?;
    Ok(())
}

pub(super) fn lookup(conn: &Connection, directory: &Path, id: &str) -> Result<Screenshot> {
    ensure!(safe_id(id), "Unknown screenshot");
    let number = conn.query_row(
        "SELECT number FROM screenshots WHERE id = ?1",
        params![id],
        |row| row.get(0),
    )?;
    let shot = shown(directory, id.to_owned(), number);
    super::media::check_file(directory, Path::new(&shot.path))?;
    Ok(shot)
}

impl HistoryManager {
    pub(super) fn screenshots_dir(&self) -> Result<PathBuf> {
        use tauri::Manager;
        Ok(self.app_handle.path().app_data_dir()?.join("screenshots"))
    }

    /// Files new screenshots under a dictation, after any it has. With no
    /// entry they are kept until the next start, for the Copy Fallback Modal.
    pub fn save_screenshots(
        &self,
        entry: Option<i64>,
        images: Vec<NewScreenshot>,
    ) -> Result<Vec<Screenshot>> {
        let conn = self.get_connection()?;
        let owner = match entry {
            Some(id) => owner_of_entry(&conn, id)?,
            None => String::new(),
        };
        let directory = self.screenshots_dir()?;
        let mut saved = Vec::new();
        for image in images {
            saved.push(insert(
                &conn,
                &directory,
                &owner,
                None,
                image.sample,
                &image.png,
            )?);
        }
        Ok(saved)
    }

    /// A dictation's screenshots, in number order.
    pub fn entry_screenshots(&self, id: i64) -> Result<Vec<Screenshot>> {
        let conn = self.get_connection()?;
        of_owner(&conn, &self.screenshots_dir()?, &owner_of_entry(&conn, id)?)
    }

    /// Where each of a dictation's screenshots was marked in its recording,
    /// in number order.
    pub fn screenshot_marks(&self, id: i64) -> Result<Vec<(usize, Option<char>)>> {
        let conn = self.get_connection()?;
        let owner = owner_of_entry(&conn, id)?;
        #[cfg(any(target_os = "macos", windows))]
        let directory = self.screenshots_dir()?;
        let marks = conn
            .prepare("SELECT sample, id FROM screenshots WHERE owner = ?1 ORDER BY number")?
            .query_map(params![owner], |row| {
                let sample = row.get::<_, Option<i64>>(0)?.unwrap_or(0).max(0) as usize;
                #[cfg(any(target_os = "macos", windows))]
                let letter = {
                    let id: String = row.get(1)?;
                    if safe_id(&id) {
                        crate::paste_tx::draw_letter(&file(&directory, &id))
                    } else {
                        None
                    }
                };
                #[cfg(not(any(target_os = "macos", windows)))]
                let letter = None;
                Ok((sample, letter))
            })?
            .collect::<rusqlite::Result<_>>()?;
        Ok(marks)
    }

    /// A screenshot's file, by its id only, never a caller's path.
    pub fn screenshot(&self, id: &str) -> Result<Screenshot> {
        lookup(&self.get_connection()?, &self.screenshots_dir()?, id)
    }

    /// Copies screenshots to a note, numbered from 1 in the order given.
    pub fn copy_screenshots_to_note(&self, ids: &[String], note_id: &str) -> Result<()> {
        let conn = self.get_connection()?;
        let directory = self.screenshots_dir()?;
        let owner = note_owner(note_id);
        for (index, id) in ids.iter().enumerate() {
            let png = std::fs::read(self.screenshot(id)?.path)?;
            insert(
                &conn,
                &directory,
                &owner,
                Some(index as u32 + 1),
                None,
                &png,
            )?;
        }
        Ok(())
    }

    /// A note's screenshots, in number order.
    pub fn note_screenshots(&self, note_id: &str) -> Result<Vec<Screenshot>> {
        of_owner(
            &self.get_connection()?,
            &self.screenshots_dir()?,
            &note_owner(note_id),
        )
    }

    pub fn delete_note_screenshots(&self, note_id: &str) -> Result<()> {
        remove_owner(
            &self.get_connection()?,
            &self.screenshots_dir()?,
            &note_owner(note_id),
        )?;
        crate::network_sync::changed();
        Ok(())
    }

    /// Screenshots kept only for a fallback that has closed by now.
    pub fn forget_unowned_screenshots(&self) -> Result<()> {
        remove_owner(&self.get_connection()?, &self.screenshots_dir()?, "")
    }

    pub fn screenshot_sync_versions(&self, kind: Kind) -> Result<Vec<(String, String)>> {
        versions(&self.get_connection()?, kind)
    }

    pub fn screenshot_sync_payloads(
        &self,
        kind: Kind,
        ids: &[String],
    ) -> Result<Vec<(String, ScreenshotPart)>> {
        payloads(&self.get_connection()?, &self.screenshots_dir()?, kind, ids)
    }

    pub fn apply_synced_screenshots(
        &self,
        kind: Kind,
        incoming: &[ScreenshotPart],
        removed: &[String],
    ) -> Result<Vec<(String, String)>> {
        if incoming.is_empty() && removed.is_empty() {
            return Ok(Vec::new());
        }
        let stored = apply(
            &mut self.get_connection()?,
            &self.screenshots_dir()?,
            kind,
            incoming,
            removed,
        )?;
        let _ = tauri_specta::Event::emit(&super::HistoryUpdatePayload::Synced, &self.app_handle);
        Ok(stored)
    }
}

/// A one-byte screenshot for `owner`, for history's tests. Returns its file.
#[cfg(test)]
pub(super) fn tests_insert(conn: &Connection, directory: &Path, owner: &str) -> String {
    insert(conn, directory, owner, None, None, &[1])
        .unwrap()
        .path
}

#[cfg(test)]
mod tests {
    use super::*;

    fn setup() -> (Connection, tempfile::TempDir) {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE transcription_history (id INTEGER PRIMARY KEY, sync_id TEXT, transcription_text TEXT NOT NULL DEFAULT '');",
        )
        .unwrap();
        conn.execute_batch(SCHEMA).unwrap();
        (conn, tempfile::tempdir().unwrap())
    }

    fn png(size: usize, seed: u8) -> Vec<u8> {
        (0..size)
            .map(|i| (i as u8).wrapping_mul(31) ^ seed)
            .collect()
    }

    /// Everything one computer sends for its screenshots.
    fn send(conn: &Connection, directory: &Path, kind: Kind) -> Vec<ScreenshotPart> {
        let ids: Vec<String> = versions(conn, kind)
            .unwrap()
            .into_iter()
            .map(|(id, _)| id)
            .collect();
        payloads(conn, directory, kind, &ids)
            .unwrap()
            .into_iter()
            .map(|(_, part)| part)
            .collect()
    }

    #[test]
    fn twelve_large_screenshots_travel_in_parts_and_arrive_whole_in_any_order() {
        let (a, a_dir) = setup();
        a.execute(
            "INSERT INTO transcription_history (id, sync_id, transcription_text) VALUES (1, 'd1', 'hi')",
            [],
        )
        .unwrap();
        let images: Vec<_> = (0..12u8)
            .map(|i| png(400_000 + i as usize * 1000, i))
            .collect();
        for image in &images {
            insert(&a, a_dir.path(), "d1", None, Some(42), image).unwrap();
        }
        let mut parts = send(&a, a_dir.path(), Kind::Screenshot);
        let per_image = screenshot_parts(400_000) as usize;
        assert!(parts.len() >= 12 * per_image);
        for part in &parts {
            let json = serde_json::to_string(part).unwrap();
            assert!(json.len() < talkmate_core::sync::merge::MAX_PAYLOAD_BYTES);
        }

        // Another computer gets them reversed, over several syncs.
        parts.reverse();
        let (mut b, b_dir) = setup();
        let (first, rest) = parts.split_at(parts.len() / 3);
        let stored = apply(&mut b, b_dir.path(), Kind::Screenshot, first, &[]).unwrap();
        assert_eq!(stored.len(), first.len());
        // Parts still arriving count as held, so sync does not delete them.
        assert_eq!(versions(&b, Kind::Screenshot).unwrap().len(), first.len());
        apply(&mut b, b_dir.path(), Kind::Screenshot, rest, &[]).unwrap();
        let held = of_owner(&b, b_dir.path(), "d1").unwrap();
        assert_eq!(held.len(), 12);
        for (shot, image) in held.iter().zip(&images) {
            assert_eq!(&std::fs::read(&shot.path).unwrap(), image);
        }
        let leftover: i64 = b
            .query_row("SELECT COUNT(*) FROM screenshot_parts", [], |r| r.get(0))
            .unwrap();
        assert_eq!(leftover, 0);
        // The same parts again change nothing.
        apply(&mut b, b_dir.path(), Kind::Screenshot, &parts, &[]).unwrap();
        assert_eq!(of_owner(&b, b_dir.path(), "d1").unwrap(), held);
    }

    #[test]
    fn note_and_dictation_copies_have_independent_sync_and_lifetimes() {
        let (mut db, dir) = setup();
        let original = insert(&db, dir.path(), "d1", None, None, &png(80, 2)).unwrap();
        let copy = insert(&db, dir.path(), "note:n", None, None, &png(80, 2)).unwrap();
        let note_parts = send(&db, dir.path(), Kind::NoteScreenshot);
        assert_eq!(note_parts.len(), 1);
        assert_eq!(note_parts[0].screenshot, copy.id);
        let dictation_parts = send(&db, dir.path(), Kind::Screenshot);
        assert_eq!(dictation_parts.len(), 1);
        assert_eq!(dictation_parts[0].screenshot, original.id);
        let id = screenshot_part_id(&copy.id, 0);
        assert!(
            payloads(&db, dir.path(), Kind::Screenshot, std::slice::from_ref(&id))
                .unwrap()
                .is_empty()
        );
        apply(&mut db, dir.path(), Kind::Screenshot, &[], &[id]).unwrap();
        remove_owner(&db, dir.path(), "d1").unwrap();
        assert!(Path::new(&copy.path).exists());
        assert!(!Path::new(&original.path).exists());
        remove_owner(&db, dir.path(), "note:n").unwrap();
        assert!(!Path::new(&copy.path).exists());
    }

    #[test]
    fn numbering_failure_leaves_no_file() {
        let (db, dir) = setup();
        db.execute("DROP TABLE screenshots", []).unwrap();
        assert!(insert(&db, dir.path(), "note:n", None, None, &png(10, 1)).is_err());
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
    }

    #[test]
    fn a_damaged_screenshot_rolls_back_the_page_and_can_be_retried() {
        let (a, a_dir) = setup();
        let original = png(100_000, 1);
        let shot = insert(&a, a_dir.path(), "note:n", None, None, &original).unwrap();
        assert!(send(&a, a_dir.path(), Kind::Screenshot).is_empty());
        let kind = Kind::NoteScreenshot;
        let parts = send(&a, a_dir.path(), kind);
        let mut damaged = parts.clone();
        damaged[1].data = STANDARD.encode(png(100_000 - SCREENSHOT_PART_BYTES, 9));
        let mut odd = parts[0].clone();
        odd.screenshot = "../evil".into();
        let (mut b, b_dir) = setup();
        let dir = b_dir.path();
        assert!(apply(&mut b, dir, kind, &[odd], &[]).unwrap().is_empty());
        assert!(apply(&mut b, dir, kind, &damaged, &[]).is_err());
        assert!(versions(&b, kind).unwrap().is_empty());

        let waiting = apply(&mut b, dir, kind, &parts[..1], &[]).unwrap();
        assert_eq!(waiting.len(), 1);
        assert!(apply(&mut b, dir, kind, &damaged[1..], &[]).is_err());
        assert_eq!(versions(&b, kind).unwrap(), waiting);
        assert!(of_owner(&b, dir, "note:n").unwrap().is_empty());
        apply(&mut b, dir, kind, &parts[1..], &[]).unwrap();
        assert_eq!(std::fs::read(file(dir, &shot.id)).unwrap(), original);
        assert_eq!(versions(&b, kind).unwrap(), versions(&a, kind).unwrap());
    }

    #[test]
    fn a_dictation_without_text_sends_nothing_and_a_delete_removes_files() {
        let (mut a, a_dir) = setup();
        a.execute(
            "INSERT INTO transcription_history (id, sync_id, transcription_text) VALUES (1, 'd1', '')",
            [],
        )
        .unwrap();
        let shot = insert(&a, a_dir.path(), "d1", None, None, &png(10, 1)).unwrap();
        assert!(versions(&a, Kind::Screenshot).unwrap().is_empty());
        a.execute(
            "UPDATE transcription_history SET transcription_text = 'hi'",
            [],
        )
        .unwrap();
        let ids = versions(&a, Kind::Screenshot).unwrap();
        assert_eq!(
            ids,
            [(format!("{}.0", shot.id), version(&sha256(&png(10, 1))))]
        );

        apply(
            &mut a,
            a_dir.path(),
            Kind::Screenshot,
            &[],
            &[ids[0].0.clone()],
        )
        .unwrap();
        assert!(of_owner(&a, a_dir.path(), "d1").unwrap().is_empty());
        assert!(!Path::new(&shot.path).exists());
    }

    #[test]
    fn deleting_an_owner_removes_its_screenshots_and_waiting_parts() {
        let (mut a, a_dir) = setup();
        let shot = insert(&a, a_dir.path(), "d1", None, None, &png(10, 1)).unwrap();
        let kept = insert(&a, a_dir.path(), "d2", None, None, &png(10, 2)).unwrap();
        let (b, b_dir) = setup();
        let big = insert(&b, b_dir.path(), "d1", None, None, &png(200_000, 3)).unwrap();
        b.execute("INSERT INTO transcription_history (id, sync_id, transcription_text) VALUES (1, 'd1', 'x')", []).unwrap();
        let part = send(&b, b_dir.path(), Kind::Screenshot);
        apply(&mut a, a_dir.path(), Kind::Screenshot, &part[..1], &[]).unwrap();
        let waiting: String = a
            .query_row(
                "SELECT screenshot FROM screenshot_parts WHERE owner = 'd1'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(waiting, big.id);
        remove_owner(&a, a_dir.path(), "d1").unwrap();
        assert!(!Path::new(&shot.path).exists());
        assert!(Path::new(&kept.path).exists());
        let waiting: i64 = a
            .query_row("SELECT COUNT(*) FROM screenshot_parts", [], |r| r.get(0))
            .unwrap();
        assert_eq!(waiting, 0);
        assert_eq!(
            insert(&a, a_dir.path(), "d2", None, None, &png(1, 1))
                .unwrap()
                .number,
            2
        );
    }
}
