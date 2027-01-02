use anyhow::Result;
use chrono::{DateTime, Days, Local, NaiveDate, Utc};
use log::{debug, error, info, warn};
use rusqlite::{params, Connection, OptionalExtension};
use rusqlite_migration::{Migrations, M};
use serde::{Deserialize, Serialize};
use specta::Type;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use tauri::{AppHandle, Manager};
use tauri_specta::Event;

pub(crate) mod media;
mod screenshots;
pub use screenshots::{NewScreenshot, Screenshot};

/// Page sizes for `get_history_entries`; the frontend asks for 30.
const DEFAULT_HISTORY_PAGE: usize = 50;
const MAX_HISTORY_PAGE: usize = 100;
const RECORDING_CLEANUP_INTERVAL: std::time::Duration =
    std::time::Duration::from_secs(24 * 60 * 60);
const RECORDING_CLEANUP_BATCH: usize = 100;

/// Database migrations for transcription history.
/// Each migration is applied in order. The library tracks which migrations
/// have been applied using SQLite's user_version pragma.
///
/// Older builds keep using a database that newer builds migrated (see
/// `migrate_to_latest`). So a new migration may only add tables, or columns
/// that are nullable or have a default. It must not rename, drop or rebuild
/// anything, and must not rely on a one-time backfill, because rows an older
/// build writes later won't get that data.
///
/// Note: For users upgrading from tauri-plugin-sql, migrate_from_tauri_plugin_sql()
/// converts the old _sqlx_migrations table tracking to the user_version pragma,
/// ensuring migrations don't re-run on existing databases.
static MIGRATIONS: &[M] = &[
    M::up(
        "CREATE TABLE IF NOT EXISTS transcription_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            file_name TEXT NOT NULL,
            timestamp INTEGER NOT NULL,
            saved BOOLEAN NOT NULL DEFAULT 0,
            title TEXT NOT NULL,
            transcription_text TEXT NOT NULL
        );",
    ),
    M::up("ALTER TABLE transcription_history ADD COLUMN post_processed_text TEXT;"),
    M::up("ALTER TABLE transcription_history ADD COLUMN post_process_prompt TEXT;"),
    M::up("ALTER TABLE transcription_history ADD COLUMN post_process_requested BOOLEAN NOT NULL DEFAULT 0;"),
    // History is unbounded, so every timestamp-ordered read needs an index.
    M::up("CREATE INDEX IF NOT EXISTS idx_transcription_history_timestamp ON transcription_history(timestamp);"),
    // Sync tells dictations apart by `sync_id`, a UUID that is unique across
    // computers, and finds changed ones by `updated_at` (milliseconds). The
    // integer id stays this computer's own handle.
    M::up(
        "ALTER TABLE transcription_history ADD COLUMN sync_id TEXT;
         ALTER TABLE transcription_history ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0;
         UPDATE transcription_history SET
             sync_id = lower(printf('%s-%s-4%s-%s%s-%s',
                 hex(randomblob(4)), hex(randomblob(2)), substr(hex(randomblob(2)), 2),
                 substr('89ab', 1 + (random() & 3), 1), substr(hex(randomblob(2)), 2),
                 hex(randomblob(6)))),
             updated_at = timestamp * 1000;
         CREATE UNIQUE INDEX idx_transcription_history_sync_id ON transcription_history(sync_id);",
    ),
    // Only the computer that ran cleanup knows the outcome. Old and synced
    // rows have no report. This column is never part of the sync payload.
    M::up("ALTER TABLE transcription_history ADD COLUMN cleanup_report TEXT;"),
    M::up(crate::usage::SCHEMA),
    // Screenshots drawn while dictating, and parts of synced ones still
    // arriving. See `screenshots`.
    M::up(screenshots::SCHEMA),
    M::up(crate::usage::AUDIO_TOKENS),
    M::up(crate::usage::IMAGE_TOKENS),
];

/// Applies any migrations this build has not run yet. A newer build, such as
/// a development build that shares this data folder or a release the user
/// rolled back from, may have run migrations this build doesn't know.
/// Migrations only add (see `MIGRATIONS`), so this build can still use that
/// database and leaves it as it is. Refusing it would stop TalkMate from
/// opening.
fn migrate_to_latest(conn: &mut Connection) -> Result<()> {
    let version: usize = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
    if version > MIGRATIONS.len() {
        warn!(
            "Database version {version} is newer than this build's {}; using it as it is",
            MIGRATIONS.len()
        );
        return Ok(());
    }
    Migrations::new(MIGRATIONS.to_vec()).to_latest(conn)?;
    Ok(())
}

#[derive(Clone, Debug, Serialize, Deserialize, Type)]
pub struct PaginatedHistory {
    pub entries: Vec<HistoryEntry>,
    pub has_more: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, Type, tauri_specta::Event)]
#[serde(tag = "action")]
pub enum HistoryUpdatePayload {
    #[serde(rename = "added")]
    Added { entry: HistoryEntry },
    #[serde(rename = "updated")]
    Updated { entry: HistoryEntry },
    #[serde(rename = "deleted")]
    Deleted { id: i64 },
    #[serde(rename = "recordings_expired")]
    RecordingsExpired { ids: Vec<i64> },
    // Sync added, changed or removed dictations: reload the list.
    #[serde(rename = "synced")]
    Synced,
}

// A dictation as sync sends it to the user's other computers: text only.
// Its `id` is the row's `sync_id`.
pub use talkmate_core::sync::payloads::SyncedDictation;

#[derive(Clone, Debug, Serialize, Deserialize, Type)]
pub struct HistoryEntry {
    pub id: i64,
    pub file_name: String,
    pub timestamp: i64,
    pub saved: bool,
    pub title: String,
    pub transcription_text: String,
    pub post_processed_text: Option<String>,
    pub post_process_prompt: Option<String>,
    pub post_process_requested: bool,
    /// Drawn while dictating, in number order.
    #[serde(default)]
    pub screenshots: Vec<Screenshot>,
}

/// Words and dictation count for one local-timezone day.
#[derive(Clone, Debug, Serialize, Deserialize, Type)]
pub struct DayActivity {
    /// Local date as YYYY-MM-DD
    pub date: String,
    pub words: u32,
    pub dictations: u32,
}

/// Aggregated dictation stats for the Home screen. Computed on demand from
/// `transcription_history`, so deleted/cleaned-up entries no longer count.
#[derive(Clone, Debug, Serialize, Deserialize, Type)]
pub struct DictationStats {
    pub today_words: u32,
    pub today_dictations: u32,
    pub week_words: u32,
    pub week_dictations: u32,
    /// Last 7 days (oldest first, ends today) for the bar chart.
    pub week_days: Vec<DayActivity>,
    pub current_streak: u32,
    pub best_streak: u32,
    /// Last 70 days (oldest first, ends today) for the streak heatmap.
    pub activity: Vec<DayActivity>,
}

pub struct HistoryManager {
    app_handle: AppHandle,
    db_path: PathBuf,
    stats: Mutex<Option<StatsCache>>,
    pending_saves: Arc<PendingSaves>,
    draining: AtomicBool,
    /// The connection sync stores dictations with, open from its first look
    /// until TalkMate quits: see [`HistoryManager::sync_mark`].
    sync_connection: Mutex<Option<Connection>>,
}

#[derive(PartialEq, Eq)]
struct StatsClock {
    today: NaiveDate,
    timezone: Option<String>,
    timezone_override: Option<std::ffi::OsString>,
    offset: i32,
}

impl StatsClock {
    fn now() -> Self {
        let now = Local::now();
        Self {
            today: now.date_naive(),
            timezone: iana_time_zone::get_timezone().ok(),
            timezone_override: std::env::var_os("TZ"),
            offset: now.offset().local_minus_utc(),
        }
    }
}

struct StatsCache {
    clock: StatsClock,
    word_cutoff: i64,
    days: HashMap<NaiveDate, (u32, u32)>,
}

impl StatsCache {
    fn load(conn: &Connection, clock: StatsClock) -> Result<Self> {
        let cutoff = clock
            .today
            .checked_sub_days(Days::new(71))
            .and_then(|day| day.and_hms_opt(0, 0, 0))
            .and_then(|naive| naive.and_local_timezone(Local).single())
            .map(|dt| dt.timestamp())
            .unwrap_or(0);
        let mut days: HashMap<NaiveDate, (u32, u32)> = HashMap::new();
        let mut stmt = conn.prepare(
            "SELECT timestamp FROM transcription_history WHERE transcription_text != ''",
        )?;
        for timestamp in stmt.query_map([], |row| row.get::<_, i64>(0))? {
            if let Some(day) = local_day(timestamp?) {
                days.entry(day).or_default().1 += 1;
            }
        }
        let mut stmt = conn.prepare(
            "SELECT timestamp, transcription_text FROM transcription_history WHERE timestamp >= ?1",
        )?;
        for row in stmt.query_map(params![cutoff], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })? {
            let (timestamp, text) = row?;
            if let Some(day) = local_day(timestamp) {
                days.entry(day).or_default().0 += text.split_whitespace().count() as u32;
            }
        }
        Ok(Self {
            clock,
            word_cutoff: cutoff,
            days,
        })
    }

    fn apply(&mut self, timestamp: i64, words: u32, added: bool) {
        let Some(day) = local_day(timestamp) else {
            return;
        };
        let counts = self.days.entry(day).or_default();
        let words = if timestamp >= self.word_cutoff {
            words
        } else {
            0
        };
        if added {
            counts.0 += words;
            counts.1 += 1;
        } else {
            counts.0 = counts.0.saturating_sub(words);
            counts.1 = counts.1.saturating_sub(1);
            if counts.1 == 0 {
                self.days.remove(&day);
            }
        }
    }
}

#[derive(Default)]
struct PendingSaves {
    count: Mutex<usize>,
    finished: Condvar,
    #[cfg(test)]
    waiting: Option<std::sync::mpsc::Sender<usize>>,
}

impl PendingSaves {
    fn begin(self: &Arc<Self>) -> PendingSave {
        *self.count.lock().unwrap_or_else(|e| e.into_inner()) += 1;
        PendingSave(Arc::clone(self))
    }

    fn is_pending(&self) -> bool {
        *self.count.lock().unwrap_or_else(|e| e.into_inner()) != 0
    }

    /// Waits for the saves, but no longer than `limit`.
    fn wait_for(&self, limit: std::time::Duration) {
        let count = self.count.lock().unwrap_or_else(|e| e.into_inner());
        drop(
            self.finished
                .wait_timeout_while(count, limit, |count| *count != 0)
                .unwrap_or_else(|e| e.into_inner()),
        );
    }

    fn wait(&self) {
        let count = self.count.lock().unwrap_or_else(|e| e.into_inner());
        drop(
            self.finished
                .wait_while(count, |count| {
                    #[cfg(test)]
                    if let Some(sender) = &self.waiting {
                        sender.send(*count).unwrap();
                    }
                    *count != 0
                })
                .unwrap_or_else(|e| e.into_inner()),
        );
    }
}

pub(crate) struct PendingSave(Arc<PendingSaves>);
impl Drop for PendingSave {
    fn drop(&mut self) {
        *self.0.count.lock().unwrap_or_else(|e| e.into_inner()) -= 1;
        self.0.finished.notify_all();
    }
}

impl HistoryManager {
    pub fn new(app_handle: &AppHandle) -> Result<Self> {
        let app_data_dir = app_handle.path().app_data_dir()?;
        std::fs::create_dir_all(&app_data_dir)?;
        let db_path = app_data_dir.join("history.db");

        let manager = Self {
            app_handle: app_handle.clone(),
            db_path,
            stats: Mutex::new(None),
            pending_saves: Arc::new(PendingSaves::default()),
            draining: AtomicBool::new(false),
            sync_connection: Mutex::new(None),
        };

        manager.init_database()?;
        if let Err(error) = manager.forget_unowned_screenshots() {
            warn!("Could not clear unsaved screenshots: {error:#}");
        }

        Ok(manager)
    }

    fn init_database(&self) -> Result<()> {
        info!("Initializing database at {:?}", self.db_path);

        let mut conn = Connection::open(&self.db_path)?;

        Self::migrate_from_tauri_plugin_sql(&conn)?;

        #[cfg(debug_assertions)]
        Migrations::new(MIGRATIONS.to_vec())
            .validate()
            .expect("Invalid migrations");

        let version_before: i32 =
            conn.pragma_query_value(None, "user_version", |row| row.get(0))?;
        debug!("Database version before migration: {}", version_before);

        migrate_to_latest(&mut conn)?;

        let version_after: i32 = conn.pragma_query_value(None, "user_version", |row| row.get(0))?;

        if version_after > version_before {
            info!(
                "Database migrated from version {} to {}",
                version_before, version_after
            );
        } else if version_after as usize == MIGRATIONS.len() {
            debug!("Database already at latest version {}", version_after);
        }

        Ok(())
    }

    fn migrate_from_tauri_plugin_sql(conn: &Connection) -> Result<()> {
        let has_sqlx_migrations: bool = conn.query_row(
            "SELECT COUNT(*) > 0 FROM sqlite_master WHERE type='table' AND name='_sqlx_migrations'",
            [],
            |row| row.get(0),
        )?;

        if !has_sqlx_migrations {
            return Ok(());
        }

        let current_version: i32 =
            conn.pragma_query_value(None, "user_version", |row| row.get(0))?;

        if current_version > 0 {
            return Ok(());
        }

        let old_version: i32 = conn.query_row(
            "SELECT COALESCE(MAX(version), 0) FROM _sqlx_migrations WHERE success = 1",
            [],
            |row| row.get(0),
        )?;

        if old_version > 0 {
            conn.pragma_update(None, "user_version", old_version)?;

            info!(
                "Migration tracking converted: user_version set to {}",
                old_version
            );
        }

        Ok(())
    }

    pub(crate) fn get_connection(&self) -> Result<Connection> {
        let conn = Connection::open(&self.db_path)?;
        // A stats read can overlap the per-dictation insert. Without WAL and a
        // busy handler that races to SQLITE_BUSY ("database is locked") and the
        // losing side just fails. The native app sets both for the same reason.
        conn.busy_timeout(std::time::Duration::from_secs(5))?;
        conn.pragma_update(None, "journal_mode", "WAL")?;
        Ok(conn)
    }

    fn map_history_entry(row: &rusqlite::Row<'_>) -> rusqlite::Result<HistoryEntry> {
        Ok(HistoryEntry {
            id: row.get("id")?,
            file_name: row.get("file_name")?,
            timestamp: row.get("timestamp")?,
            saved: row.get("saved")?,
            title: row.get("title")?,
            transcription_text: row.get("transcription_text")?,
            post_processed_text: row.get("post_processed_text")?,
            post_process_prompt: row.get("post_process_prompt")?,
            post_process_requested: row.get("post_process_requested")?,
            screenshots: Vec::new(),
        })
    }

    /// Persistence runs independently of insertion. Count work before dispatch so
    /// an orderly quit can wait for every accepted save, including queued jobs.
    pub fn queue_entry(
        self: &Arc<Self>,
        text: String,
        requested: bool,
        processed: Option<String>,
        cleanup_report: String,
        existing_id: Option<(i64, bool)>,
    ) {
        let pending = self.pending_saves.begin();
        let history = Arc::clone(self);
        tauri::async_runtime::spawn_blocking(move || {
            let _pending = pending;
            let result = match existing_id {
                Some((id, is_new)) => history.update_transcript(
                    id,
                    text,
                    requested,
                    processed,
                    Some(cleanup_report),
                    is_new,
                ),
                None => history.insert_entry(
                    text,
                    requested,
                    processed,
                    Some(cleanup_report),
                    String::new(),
                ),
            };
            if let Err(error) = result {
                error!("Failed to save history entry: {error:#}");
            }
        });
    }

    pub(crate) fn begin_save(&self) -> PendingSave {
        self.pending_saves.begin()
    }

    pub fn has_pending_saves(&self) -> bool {
        self.pending_saves.is_pending()
    }

    /// For an exit that cannot be put off: lets saves under way finish,
    /// within `limit`.
    pub fn wait_for_saves(&self, limit: std::time::Duration) {
        self.pending_saves.wait_for(limit);
    }

    pub fn drain_on_exit(self: &Arc<Self>, app: AppHandle, code: i32) {
        if self.draining.swap(true, Ordering::AcqRel) {
            return;
        }
        let history = Arc::clone(self);
        std::thread::spawn(move || {
            history.pending_saves.wait();
            history.draining.store(false, Ordering::Release);
            app.exit(code);
        });
    }

    /// Remove expired audio at startup and daily while the app remains open.
    pub fn start_recording_cleanup(self: &Arc<Self>) {
        let history = Arc::clone(self);
        tauri::async_runtime::spawn(async move {
            loop {
                history.run_recording_cleanup().await;
                tokio::time::sleep(RECORDING_CLEANUP_INTERVAL).await;
            }
        });
    }

    /// One cleanup pass against the current retention setting. Also run when
    /// that setting changes. It is not a pending save, so quitting and pasting
    /// the last dictation don't wait for it: a pass cut short is finished by
    /// the one at the next start.
    pub async fn run_recording_cleanup(self: &Arc<Self>) {
        let worker = Arc::clone(self);
        match tauri::async_runtime::spawn_blocking(move || worker.cleanup_expired_recordings())
            .await
        {
            Ok(Ok(())) => {}
            Ok(Err(error)) => error!("Recording cleanup failed: {error:#}"),
            Err(error) => error!("Recording cleanup worker failed: {error}"),
        }
    }

    fn cleanup_expired_recordings(&self) -> Result<()> {
        let retention = crate::settings::get_settings(&self.app_handle).recording_retention;
        let Some(max_age) = retention.max_age_seconds() else {
            return Ok(());
        };
        expire_recordings(
            &mut self.get_connection()?,
            &self.recordings_dir()?,
            Utc::now().timestamp() - max_age,
            &self.stats,
            // Changing the setting starts a pass of its own.
            || crate::settings::get_settings(&self.app_handle).recording_retention == retention,
            |ids| {
                info!("Removed {} recordings older than {retention:?}", ids.len());
                if let Err(error) =
                    (HistoryUpdatePayload::RecordingsExpired { ids }).emit(&self.app_handle)
                {
                    error!("Failed to emit recording expiration: {error}");
                }
            },
        )
    }

    /// Store the recording independently of recognition so failures remain playable.
    pub fn save_recording(&self, samples: &[f32], requested: bool) -> Result<HistoryEntry> {
        let directory = self.recordings_dir()?;
        std::fs::create_dir_all(&directory)?;
        let name = format!("talkmate-{}.wav", Utc::now().timestamp_nanos_opt().unwrap());
        let path = directory.join(&name);
        let save = crate::audio_toolkit::audio::save_wav_file(&path, samples)
            .and_then(|_| self.insert_entry(String::new(), requested, None, None, name));
        if save.is_err() {
            let _ = std::fs::remove_file(path);
        }
        save
    }

    /// Stop can already have saved the audio when Cancel arrives. A retry
    /// borrows an existing entry, which belongs to the original dictation.
    pub fn discard_cancelled_recording(self: &Arc<Self>, id: Option<i64>, is_new: bool) {
        let Some(id) = id.filter(|_| is_new) else {
            return;
        };
        let history = Arc::clone(self);
        let pending = self.begin_save();
        tauri::async_runtime::spawn_blocking(move || {
            let _pending = pending;
            if let Err(error) = history.delete_entry(id) {
                error!("Failed to discard cancelled recording: history_id={id}, reason={error:#}");
            }
        });
    }

    pub fn publish_failed_recording(&self, id: i64, is_new: bool) {
        let _history_write = self.stats.lock().unwrap_or_else(|error| error.into_inner());
        match self.get_entry(id) {
            Ok(entry) => {
                let event = if is_new {
                    HistoryUpdatePayload::Added { entry }
                } else {
                    HistoryUpdatePayload::Updated { entry }
                };
                if let Err(error) = event.emit(&self.app_handle) {
                    error!("Failed to publish recording: {error}");
                }
            }
            Err(error) => error!("Failed to find recording: history_id={id}, reason={error:#}"),
        }
    }

    fn recordings_dir(&self) -> Result<PathBuf> {
        Ok(self.app_handle.path().app_data_dir()?.join("recordings"))
    }

    pub fn get_entry(&self, id: i64) -> Result<HistoryEntry> {
        let conn = self.get_connection()?;
        let mut entry = conn.query_row(
            "SELECT * FROM transcription_history WHERE id = ?1",
            params![id],
            Self::map_history_entry,
        )?;
        screenshots::attach(
            &conn,
            &self.screenshots_dir()?,
            std::slice::from_mut(&mut entry),
        )?;
        Ok(entry)
    }

    /// Resolve only filenames stored for a history ID, never a caller's path.
    pub fn recording_path(&self, id: i64) -> Result<PathBuf> {
        media::recording(&self.get_connection()?, &self.recordings_dir()?, id)
    }

    /// The newest recordings that produced a transcript, newest first, at
    /// most `limit`.
    pub fn transcribed_recordings(&self, limit: usize) -> Result<Vec<PathBuf>> {
        transcribed_recordings(&self.get_connection()?, &self.recordings_dir()?, limit)
    }

    pub fn update_transcript(
        &self,
        id: i64,
        text: String,
        requested: bool,
        processed: Option<String>,
        cleanup_report: Option<String>,
        is_new: bool,
    ) -> Result<HistoryEntry> {
        let mut stats = self.stats.lock().unwrap_or_else(|e| e.into_inner());
        let conn = self.get_connection()?;
        let previous = conn.query_row(
            "SELECT * FROM transcription_history WHERE id = ?1",
            params![id],
            Self::map_history_entry,
        )?;
        let mut entry = Self::write_transcript(
            &conn,
            id,
            &text,
            requested,
            processed.as_deref(),
            cleanup_report.as_deref(),
        )?;
        screenshots::attach(
            &conn,
            &self.screenshots_dir()?,
            std::slice::from_mut(&mut entry),
        )?;
        if let Some(cache) = stats.as_mut() {
            if !previous.transcription_text.is_empty() {
                cache.apply(
                    previous.timestamp,
                    previous.transcription_text.split_whitespace().count() as u32,
                    false,
                );
            }
            if !entry.transcription_text.is_empty() {
                cache.apply(
                    entry.timestamp,
                    entry.transcription_text.split_whitespace().count() as u32,
                    true,
                );
            }
        }
        let event = if is_new {
            HistoryUpdatePayload::Added {
                entry: entry.clone(),
            }
        } else {
            HistoryUpdatePayload::Updated {
                entry: entry.clone(),
            }
        };
        if let Err(error) = event.emit(&self.app_handle) {
            error!("Failed to emit history update: {error}");
        }
        drop(stats);
        crate::network_sync::changed();
        Ok(entry)
    }

    fn write_transcript(
        conn: &Connection,
        id: i64,
        text: &str,
        requested: bool,
        processed: Option<&str>,
        cleanup_report: Option<&str>,
    ) -> Result<HistoryEntry> {
        anyhow::ensure!(
            !text.trim().is_empty() && !processed.unwrap_or(text).trim().is_empty(),
            "No speech detected"
        );
        let changed = conn.execute(
            "UPDATE transcription_history SET transcription_text = ?1, post_processed_text = ?2, cleanup_report = ?3, post_process_prompt = NULL, post_process_requested = ?6, updated_at = MAX(?5, updated_at + 1) WHERE id = ?4",
            params![text, processed, cleanup_report, id, Utc::now().timestamp_millis(), requested],
        )?;
        anyhow::ensure!(changed == 1, "History entry was deleted");
        Ok(conn.query_row(
            "SELECT * FROM transcription_history WHERE id = ?1",
            params![id],
            Self::map_history_entry,
        )?)
    }

    fn insert_entry(
        &self,
        transcription_text: String,
        post_process_requested: bool,
        post_processed_text: Option<String>,
        cleanup_report: Option<String>,
        file_name: String,
    ) -> Result<HistoryEntry> {
        let timestamp = Utc::now().timestamp();
        let title = format_timestamp_title(timestamp);

        let mut stats = self.stats.lock().unwrap_or_else(|error| error.into_inner());
        let conn = self.get_connection()?;
        conn.execute(
            "INSERT INTO transcription_history (
                file_name,
                timestamp,
                saved,
                title,
                transcription_text,
                post_processed_text,
                cleanup_report,
                post_process_requested,
                sync_id,
                updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                &file_name,
                timestamp,
                false,
                &title,
                &transcription_text,
                &post_processed_text,
                &cleanup_report,
                post_process_requested,
                uuid::Uuid::new_v4().to_string(),
                Utc::now().timestamp_millis(),
            ],
        )?;

        let entry = HistoryEntry {
            id: conn.last_insert_rowid(),
            file_name,
            timestamp,
            saved: false,
            title,
            transcription_text,
            post_processed_text,
            post_process_prompt: None,
            post_process_requested,
            screenshots: Vec::new(),
        };

        if let Some(cache) = stats
            .as_mut()
            .filter(|_| !entry.transcription_text.is_empty())
        {
            cache.apply(
                timestamp,
                entry.transcription_text.split_whitespace().count() as u32,
                true,
            );
        }
        drop(stats);
        debug!("Saved history entry with id {}", entry.id);

        // Pending recordings are published only once their attempt finishes.
        if entry.transcription_text.is_empty() {
            return Ok(entry);
        }
        crate::network_sync::changed();
        // Emit typed event for real-time frontend updates
        if let Err(e) = (HistoryUpdatePayload::Added {
            entry: entry.clone(),
        })
        .emit(&self.app_handle)
        {
            error!("Failed to emit history-updated event: {}", e);
        }

        Ok(entry)
    }

    pub async fn get_history_entries(
        &self,
        cursor: Option<i64>,
        limit: Option<usize>,
    ) -> Result<PaginatedHistory> {
        let conn = self.get_connection()?;
        // Newest first by time, not by id: a dictation synced from another
        // computer gets a new id here but keeps its own time.
        // `None` used to mean "every row, with both full text columns" — a
        // multi-megabyte IPC payload once history grew. Cap it like the
        // cursor path does.
        let limit = limit.unwrap_or(DEFAULT_HISTORY_PAGE).min(MAX_HISTORY_PAGE);

        let fetch_count = (limit + 1) as i64;
        let mut entries: Vec<HistoryEntry> = match cursor {
            Some(cursor_id) => {
                let mut stmt = conn.prepare(
                    "SELECT id, file_name, timestamp, saved, title, transcription_text, post_processed_text, post_process_prompt, post_process_requested
                     FROM transcription_history
                     WHERE (timestamp, id) < (SELECT timestamp, id FROM transcription_history WHERE id = ?1)
                     ORDER BY timestamp DESC, id DESC
                     LIMIT ?2",
                )?;
                let result = stmt
                    .query_map(params![cursor_id, fetch_count], Self::map_history_entry)?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                result
            }
            None => {
                let mut stmt = conn.prepare(
                    "SELECT id, file_name, timestamp, saved, title, transcription_text, post_processed_text, post_process_prompt, post_process_requested
                     FROM transcription_history
                     ORDER BY timestamp DESC, id DESC
                     LIMIT ?1",
                )?;
                let result = stmt
                    .query_map(params![fetch_count], Self::map_history_entry)?
                    .collect::<std::result::Result<Vec<_>, _>>()?;
                result
            }
        };

        let has_more = entries.len() > limit;
        if has_more {
            entries.pop();
        }
        screenshots::attach(&conn, &self.screenshots_dir()?, &mut entries)?;

        Ok(PaginatedHistory { entries, has_more })
    }

    /// The newest dictation's final text and its screenshots.
    pub fn latest_dictation(&self) -> Result<Option<(String, Vec<Screenshot>)>> {
        // A user can dismiss the fallback before the background save finishes.
        self.pending_saves.wait();
        let Some((id, text)) = Self::latest_dictation_with_conn(&self.get_connection()?)? else {
            return Ok(None);
        };
        Ok(Some((text, self.entry_screenshots(id)?)))
    }

    #[cfg(test)]
    fn latest_dictation_text_with_conn(conn: &Connection) -> Result<Option<String>> {
        Ok(Self::latest_dictation_with_conn(conn)?.map(|(_, text)| text))
    }

    fn latest_dictation_with_conn(conn: &Connection) -> Result<Option<(i64, String)>> {
        let mut stmt = conn.prepare(
            "SELECT id, COALESCE(post_processed_text, transcription_text)
             FROM transcription_history
             ORDER BY timestamp DESC, id DESC",
        )?;
        // Match Recent Dictations, including when the newest recording failed.
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let text: String = row.get(1)?;
            if !text.trim().is_empty() {
                return Ok(Some((row.get(0)?, text)));
            }
        }
        Ok(None)
    }

    /// Case-insensitive substring search over transcription text, newest first.
    pub fn search_history(&self, query: &str, limit: usize) -> Result<Vec<HistoryEntry>> {
        let conn = self.get_connection()?;
        // Escape LIKE wildcards so the user's query is matched literally.
        let escaped = query
            .replace('\\', "\\\\")
            .replace('%', "\\%")
            .replace('_', "\\_");
        let pattern = format!("%{}%", escaped);
        let mut stmt = conn.prepare(
            "SELECT id, file_name, timestamp, saved, title, transcription_text, post_processed_text, post_process_prompt, post_process_requested
             FROM transcription_history
             WHERE transcription_text LIKE ?1 ESCAPE '\\' OR post_processed_text LIKE ?1 ESCAPE '\\'
             ORDER BY timestamp DESC, id DESC
             LIMIT ?2",
        )?;
        let mut entries = stmt
            .query_map(params![pattern, limit as i64], Self::map_history_entry)?
            .collect::<std::result::Result<Vec<_>, _>>()?;
        screenshots::attach(&conn, &self.screenshots_dir()?, &mut entries)?;
        Ok(entries)
    }

    pub fn get_dictation_stats(&self) -> Result<DictationStats> {
        let clock = StatsClock::now();
        let mut stats = self.stats.lock().unwrap_or_else(|error| error.into_inner());
        if stats.as_ref().is_none_or(|cache| cache.clock != clock) {
            let conn = self.get_connection()?;
            *stats = Some(StatsCache::load(&conn, clock)?);
        }
        let cache = stats.as_ref().expect("stats initialized");
        Ok(stats_from_days(&cache.days, cache.clock.today))
    }

    pub fn delete_entry(&self, id: i64) -> Result<()> {
        let mut stats = self.stats.lock().unwrap_or_else(|error| error.into_inner());
        if let Some(entry) = Self::remove_entry(
            &self.get_connection()?,
            &self.recordings_dir()?,
            &self.screenshots_dir()?,
            id,
        )? {
            if let Some(cache) = stats
                .as_mut()
                .filter(|_| !entry.transcription_text.is_empty())
            {
                cache.apply(
                    entry.timestamp,
                    entry.transcription_text.split_whitespace().count() as u32,
                    false,
                );
            }
        }
        drop(stats);
        debug!("Deleted history entry and recording: id={id}");
        if let Err(e) = (HistoryUpdatePayload::Deleted { id }).emit(&self.app_handle) {
            error!("Failed to emit history-updated event: {e}");
        }
        crate::network_sync::changed();
        Ok(())
    }

    fn remove_entry(
        conn: &Connection,
        directory: &Path,
        screenshot_directory: &Path,
        id: i64,
    ) -> Result<Option<HistoryEntry>> {
        let entry = conn
            .query_row(
                "SELECT * FROM transcription_history WHERE id = ?1",
                params![id],
                Self::map_history_entry,
            )
            .optional()?;
        if let Some(entry) = &entry {
            remove_recording(directory, &entry.file_name)?;
            let owner: Option<String> = conn.query_row(
                "SELECT sync_id FROM transcription_history WHERE id = ?1",
                params![id],
                |row| row.get(0),
            )?;
            if let Some(owner) = owner.filter(|owner| !owner.is_empty()) {
                screenshots::remove_owner(conn, screenshot_directory, &owner)?;
            }
            conn.execute(
                "DELETE FROM transcription_history WHERE id = ?1",
                params![id],
            )?;
        }
        Ok(entry)
    }

    fn with_sync_connection<T>(
        &self,
        action: impl FnOnce(&mut Connection) -> Result<T>,
    ) -> Result<T> {
        let mut connection = self
            .sync_connection
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        if connection.is_none() {
            *connection = Some(self.get_connection()?);
        }
        action(connection.as_mut().expect("just opened"))
    }

    /// Sync: a number that changes when anything but [`Self::apply_synced`]
    /// writes to the database.
    pub fn sync_mark(&self) -> Result<i64> {
        self.with_sync_connection(|connection| data_version(connection))
    }

    /// Sync: every dictation with text as (sync id, version), oldest first,
    /// which is the order sync sends them in.
    pub fn sync_versions(&self) -> Result<Vec<(String, String)>> {
        sync_versions(&self.get_connection()?)
    }

    /// Sync: the listed dictations as other computers receive them, each
    /// with the version it was read at.
    pub fn sync_payloads(&self, ids: &[String]) -> Result<Vec<(String, SyncedDictation)>> {
        sync_payloads(&self.get_connection()?, ids)
    }

    /// Sync: stores other computers' dictations and deletes the `removed`
    /// ones, recordings included. Returns each stored dictation's version.
    pub fn apply_synced(
        &self,
        incoming: &[SyncedDictation],
        removed: &[String],
    ) -> Result<Vec<(String, String)>> {
        if incoming.is_empty() && removed.is_empty() {
            return Ok(Vec::new());
        }
        let mut stats = self.stats.lock().unwrap_or_else(|error| error.into_inner());
        let (recordings, screenshots) = (self.recordings_dir()?, self.screenshots_dir()?);
        let stored = self.with_sync_connection(|connection| {
            apply_synced(connection, &recordings, &screenshots, incoming, removed)
        })?;
        // Rebuilt from the table on the next read.
        *stats = None;
        if let Err(error) = HistoryUpdatePayload::Synced.emit(&self.app_handle) {
            error!("Failed to emit history update: {error}");
        }
        Ok(stored)
    }
}

fn format_timestamp_title(timestamp: i64) -> String {
    if let Some(utc_datetime) = DateTime::from_timestamp(timestamp, 0) {
        // Convert UTC to local timezone
        let local_datetime = utc_datetime.with_timezone(&Local);
        local_datetime.format("%B %e, %Y - %l:%M%p").to_string()
    } else {
        format!("Recording {}", timestamp)
    }
}

fn plain_recording_name(name: &Path) -> bool {
    let mut parts = name.components();
    matches!(parts.next(), Some(std::path::Component::Normal(_))) && parts.next().is_none()
}

/// Deletes a recording by its stored name. No name or no file is fine.
fn remove_recording(directory: &Path, file_name: &str) -> Result<()> {
    if file_name.is_empty() {
        return Ok(());
    }
    let name = Path::new(file_name);
    anyhow::ensure!(plain_recording_name(name), "Invalid recording filename");
    match std::fs::remove_file(directory.join(name)) {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error.into()),
        _ => Ok(()),
    }
}

/// Changes when another connection commits, and not for this one's commits.
/// SQLite numbers it per connection, so only one connection's compare.
fn data_version(conn: &Connection) -> Result<i64> {
    Ok(conn.pragma_query_value(None, "data_version", |row| row.get(0))?)
}

/// A dictation still waiting for its text has nothing to sync yet.
fn sync_versions(conn: &Connection) -> Result<Vec<(String, String)>> {
    let mut statement = conn.prepare(
        "SELECT sync_id, updated_at FROM transcription_history
         WHERE transcription_text != '' AND sync_id IS NOT NULL
         ORDER BY timestamp, id",
    )?;
    let versions = statement
        .query_map([], |row| {
            Ok((row.get(0)?, row.get::<_, i64>(1)?.to_string()))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(versions)
}

fn sync_payloads(conn: &Connection, ids: &[String]) -> Result<Vec<(String, SyncedDictation)>> {
    let mut statement = conn.prepare(
        "SELECT sync_id, updated_at, timestamp, transcription_text, post_processed_text, post_process_requested
         FROM transcription_history
         WHERE transcription_text != '' AND sync_id IN (SELECT value FROM json_each(?1))
         ORDER BY timestamp, id",
    )?;
    let payloads = statement
        .query_map(params![serde_json::to_string(ids)?], |row| {
            Ok((
                row.get::<_, i64>(1)?.to_string(),
                SyncedDictation {
                    id: row.get(0)?,
                    timestamp: row.get(2)?,
                    text: row.get(3)?,
                    cleaned_text: row.get(4)?,
                    cleanup_requested: row.get(5)?,
                },
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(payloads)
}

/// An incoming dictation has no recording: a new row gets an empty file name,
/// and an existing row keeps the recording this computer made.
fn apply_synced(
    conn: &mut Connection,
    recordings: &Path,
    screenshot_directory: &Path,
    incoming: &[SyncedDictation],
    removed: &[String],
) -> Result<Vec<(String, String)>> {
    let now = Utc::now().timestamp_millis();
    let transaction = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let mut stored = Vec::new();
    for dictation in incoming {
        let updated: Option<i64> = transaction
            .query_row(
                "UPDATE transcription_history
                 SET transcription_text = ?1, post_processed_text = ?2, post_process_requested = ?3,
                     cleanup_report = CASE WHEN transcription_text = ?1 AND post_processed_text IS ?2
                         AND post_process_requested = ?3 THEN cleanup_report END,
                     updated_at = MAX(?4, updated_at + 1)
                 WHERE sync_id = ?5 RETURNING updated_at",
                params![
                    dictation.text,
                    dictation.cleaned_text,
                    dictation.cleanup_requested,
                    now,
                    dictation.id
                ],
                |row| row.get(0),
            )
            .optional()?;
        let version = match updated {
            Some(version) => version,
            None => {
                transaction.execute(
                    "INSERT INTO transcription_history (
                        file_name, timestamp, saved, title, transcription_text,
                        post_processed_text, post_process_requested, sync_id, updated_at
                    ) VALUES ('', ?1, 0, ?2, ?3, ?4, ?5, ?6, ?7)",
                    params![
                        dictation.timestamp,
                        format_timestamp_title(dictation.timestamp),
                        dictation.text,
                        dictation.cleaned_text,
                        dictation.cleanup_requested,
                        dictation.id,
                        now
                    ],
                )?;
                now
            }
        };
        stored.push((dictation.id.clone(), version.to_string()));
    }
    for sync_id in removed {
        let file_name: Option<String> = transaction
            .query_row(
                "DELETE FROM transcription_history WHERE sync_id = ?1 RETURNING file_name",
                params![sync_id],
                |row| row.get(0),
            )
            .optional()?;
        // The row goes either way; a recording that will not delete is left
        // on disk rather than keeping a dictation the user removed.
        if let Some(Err(error)) = file_name.map(|name| remove_recording(recordings, &name)) {
            error!("Failed to delete a synced dictation's recording: {error:#}");
        }
        // Its screenshots go with it, even before their own deletes arrive.
        screenshots::remove_owner(&transaction, screenshot_directory, sync_id)?;
    }
    transaction.commit()?;
    Ok(stored)
}

/// Delete audio recorded at or before `cutoff`, keeping transcript rows intact.
/// Failed file deletions retain their reference for the next cleanup pass;
/// already-missing files can be cleared immediately, which also finishes a pass
/// that stopped between deleting files and updating their rows.
///
/// A finishing dictation needs `history_write` and the database before it can
/// paste, so files are deleted while holding neither. `still_due` is asked
/// before each batch, and `expired` gets the ids of each batch.
fn expire_recordings<T>(
    conn: &mut Connection,
    directory: &Path,
    cutoff: i64,
    history_write: &Mutex<T>,
    still_due: impl Fn() -> bool,
    mut expired: impl FnMut(Vec<i64>),
) -> Result<()> {
    let recordings = conn
        .prepare(
            "SELECT id, file_name FROM transcription_history WHERE timestamp <= ?1 AND file_name != ''",
        )?
        .query_map(params![cutoff], |row| {
            Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for batch in recordings.chunks(RECORDING_CLEANUP_BATCH) {
        if !still_due() {
            break;
        }
        let mut removed = Vec::new();
        for (id, filename) in batch {
            match remove_recording(directory, filename) {
                Ok(()) => removed.push((id, filename)),
                Err(error) => error!("Recording cleanup failed: history_id={id}, reason={error}"),
            }
        }
        // Serialize with transcript writes and their events so a retry cannot
        // restore an expired filename in an open history view.
        let _history_write = history_write
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let transaction =
            conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let mut ids = Vec::new();
        for (id, filename) in removed {
            // The row may have been deleted since it was listed.
            if transaction.execute(
                "UPDATE transcription_history SET file_name = '' WHERE id = ?1 AND file_name = ?2",
                params![id, filename],
            )? == 1
            {
                ids.push(*id);
            }
        }
        transaction.commit()?;
        if !ids.is_empty() {
            expired(ids);
        }
    }
    Ok(())
}

/// Files of the newest `limit` entries with both audio and a transcript,
/// newest first, skipping any stored name that is not a plain file name.
fn transcribed_recordings(
    conn: &Connection,
    directory: &Path,
    limit: usize,
) -> Result<Vec<PathBuf>> {
    let mut statement = conn.prepare(
        "SELECT file_name FROM transcription_history
         WHERE file_name != '' AND transcription_text != ''
         ORDER BY id DESC
         LIMIT ?1",
    )?;
    let names = statement
        .query_map(params![limit as i64], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(names
        .iter()
        .map(Path::new)
        .filter(|name| plain_recording_name(name))
        .map(|name| directory.join(name))
        .collect())
}

fn local_day(timestamp: i64) -> Option<NaiveDate> {
    DateTime::from_timestamp(timestamp, 0).map(|utc| utc.with_timezone(&Local).date_naive())
}

/// Render cached daily totals without rereading or recounting transcripts.
fn stats_from_days(per_day: &HashMap<NaiveDate, (u32, u32)>, today: NaiveDate) -> DictationStats {
    let active_days: std::collections::HashSet<NaiveDate> = per_day
        .iter()
        .filter(|(_, (_, count))| *count > 0)
        .map(|(day, _)| *day)
        .collect();

    let day_activity = |day: NaiveDate| {
        let (words, dictations) = per_day.get(&day).copied().unwrap_or((0, 0));
        DayActivity {
            date: day.format("%Y-%m-%d").to_string(),
            words,
            dictations,
        }
    };

    let last_days = |count: u64| -> Vec<DayActivity> {
        (0..count)
            .rev()
            .filter_map(|n| today.checked_sub_days(Days::new(n)))
            .map(day_activity)
            .collect()
    };

    let week_days = last_days(7);
    let activity = last_days(70);

    // Current streak: consecutive active days ending today, or ending
    // yesterday if the user hasn't dictated yet today.
    let mut current_streak = 0u32;
    let mut cursor = today;
    if !active_days.contains(&cursor) {
        cursor = cursor.checked_sub_days(Days::new(1)).unwrap_or(cursor);
    }
    while active_days.contains(&cursor) {
        current_streak += 1;
        match cursor.checked_sub_days(Days::new(1)) {
            Some(prev) => cursor = prev,
            None => break,
        }
    }

    // Best streak: longest consecutive run over all active days.
    let mut active_days: Vec<NaiveDate> = active_days.into_iter().collect();
    active_days.sort();
    let mut best_streak = 0u32;
    let mut run = 0u32;
    let mut prev: Option<NaiveDate> = None;
    for day in active_days {
        run = match prev {
            Some(p) if p.checked_add_days(Days::new(1)) == Some(day) => run + 1,
            _ => 1,
        };
        best_streak = best_streak.max(run);
        prev = Some(day);
    }

    let sum = |days: &[DayActivity]| {
        days.iter().fold((0u32, 0u32), |(w, d), day| {
            (w + day.words, d + day.dictations)
        })
    };
    let (week_words, week_dictations) = sum(&week_days);
    let today_stat = day_activity(today);

    DictationStats {
        today_words: today_stat.words,
        today_dictations: today_stat.dictations,
        week_words,
        week_dictations,
        week_days,
        current_streak,
        best_streak,
        activity,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{params, Connection};

    #[test]
    fn orderly_shutdown_waits_for_all_queued_saves() {
        let (sender, entered) = std::sync::mpsc::channel();
        let pending = Arc::new(PendingSaves {
            waiting: Some(sender),
            ..Default::default()
        });
        let first = pending.begin();
        let second = pending.begin();
        let waiting = Arc::clone(&pending);
        let (done, completion) = std::sync::mpsc::channel();
        let worker = std::thread::spawn(move || {
            waiting.wait();
            done.send(()).unwrap();
        });
        let timeout = std::time::Duration::from_secs(2);
        assert_eq!(entered.recv_timeout(timeout).unwrap(), 2);
        drop(first);
        // A spurious wakeup may have checked the count again before the drop.
        loop {
            match entered.recv_timeout(timeout).unwrap() {
                2 => continue,
                1 => break,
                count => panic!("unexpected pending save count: {count}"),
            }
        }
        assert!(pending.is_pending());
        assert!(completion
            .recv_timeout(std::time::Duration::from_millis(50))
            .is_err());
        drop(second);
        completion
            .recv_timeout(std::time::Duration::from_secs(2))
            .unwrap();
        worker.join().unwrap();
        assert!(!pending.is_pending());
    }

    #[test]
    fn cached_stats_track_additions_deletions_and_streaks() {
        let today = Local::now().date_naive();
        let yesterday = today.checked_sub_days(Days::new(1)).unwrap();
        let timestamp = |day: NaiveDate| {
            day.and_hms_opt(12, 0, 0)
                .unwrap()
                .and_local_timezone(Local)
                .single()
                .unwrap()
                .timestamp()
        };
        let mut cache = StatsCache {
            clock: StatsClock::now(),
            word_cutoff: 0,
            days: HashMap::new(),
        };
        cache.apply(timestamp(yesterday), 5, true);
        cache.apply(timestamp(today), 3, true);
        cache.apply(timestamp(today), 7, true);
        let stats = stats_from_days(&cache.days, today);
        assert_eq!(
            (
                stats.today_words,
                stats.today_dictations,
                stats.current_streak
            ),
            (10, 2, 2)
        );
        cache.apply(timestamp(today), 3, false);
        assert_eq!(stats_from_days(&cache.days, today).today_words, 7);
        cache.apply(timestamp(yesterday), 5, false);
        let stats = stats_from_days(&cache.days, today);
        assert_eq!((stats.current_streak, stats.best_streak), (1, 1));
        cache.apply(timestamp(today), 7, false);
        assert!(cache.days.is_empty());
    }

    fn setup_conn() -> Connection {
        let mut conn = Connection::open_in_memory().expect("open in-memory db");
        Migrations::new(MIGRATIONS.to_vec())
            .to_latest(&mut conn)
            .expect("migrate");
        conn
    }

    /// A dictation as this computer records it, with sync id `id-<timestamp>`.
    fn insert_entry(conn: &Connection, timestamp: i64, text: &str, post_processed: Option<&str>) {
        conn.execute(
            "INSERT INTO transcription_history (
                file_name,
                timestamp,
                saved,
                title,
                transcription_text,
                post_processed_text,
                post_process_prompt,
                post_process_requested,
                sync_id,
                updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                format!("talkmate-{}.wav", timestamp),
                timestamp,
                false,
                format!("Recording {}", timestamp),
                text,
                post_processed,
                Option::<String>::None,
                false,
                format!("id-{timestamp}"),
                timestamp * 1000,
            ],
        )
        .expect("insert history entry");
    }

    #[test]
    fn migration_distinguishes_an_absent_table_from_an_unreadable_version() {
        let conn = Connection::open_in_memory().unwrap();
        HistoryManager::migrate_from_tauri_plugin_sql(&conn).unwrap();
        conn.execute("CREATE TABLE _sqlx_migrations (version INTEGER)", [])
            .unwrap();
        assert!(HistoryManager::migrate_from_tauri_plugin_sql(&conn).is_err());
        conn.execute_batch(
            "ALTER TABLE _sqlx_migrations ADD success INTEGER;
            INSERT INTO _sqlx_migrations VALUES (2, 1), (3, 0);",
        )
        .unwrap();
        HistoryManager::migrate_from_tauri_plugin_sql(&conn).unwrap();
        assert_eq!(
            conn.pragma_query_value(None, "user_version", |row| row.get::<_, i32>(0))
                .unwrap(),
            2
        );
    }

    #[test]
    fn a_database_from_a_newer_build_still_opens() {
        let mut conn = setup_conn();
        insert_entry(&conn, 100, "older", None);
        // What a newer build's migration might add.
        conn.execute_batch(
            "ALTER TABLE transcription_history ADD COLUMN future_note TEXT;
             CREATE TABLE future_table (id INTEGER PRIMARY KEY);",
        )
        .unwrap();
        let newer = MIGRATIONS.len() + 1;
        conn.pragma_update(None, "user_version", newer).unwrap();

        migrate_to_latest(&mut conn).unwrap();

        let version: usize = conn
            .pragma_query_value(None, "user_version", |row| row.get(0))
            .unwrap();
        assert_eq!(version, newer);
        // This build still saves and reads dictations.
        insert_entry(&conn, 200, "newer", None);
        let texts: Vec<String> = conn
            .prepare("SELECT transcription_text FROM transcription_history ORDER BY timestamp")
            .unwrap()
            .query_map([], |row| row.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(texts, ["older", "newer"]);
    }

    #[test]
    fn migration_gives_existing_dictations_permanent_ids_and_change_times() {
        // A database from before sync, with dictations in it.
        let mut conn = Connection::open_in_memory().unwrap();
        Migrations::new(MIGRATIONS[..5].to_vec())
            .to_latest(&mut conn)
            .unwrap();
        for timestamp in [100, 200, 300] {
            conn.execute(
                "INSERT INTO transcription_history (file_name, timestamp, title, transcription_text)
                 VALUES ('', ?1, 'title', 'text')",
                params![timestamp],
            )
            .unwrap();
        }
        let read = |conn: &Connection| -> Vec<(i64, String, i64)> {
            conn.prepare(
                "SELECT timestamp, sync_id, updated_at FROM transcription_history ORDER BY id",
            )
            .unwrap()
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap()
        };

        let migrations = Migrations::new(MIGRATIONS.to_vec());
        migrations.to_latest(&mut conn).unwrap();
        let rows = read(&conn);
        assert_eq!(rows.len(), 3);
        let mut ids = std::collections::HashSet::new();
        for (timestamp, sync_id, updated_at) in &rows {
            assert_eq!(uuid::Uuid::parse_str(sync_id).unwrap().get_version_num(), 4);
            assert_eq!(*updated_at, timestamp * 1000);
            assert!(ids.insert(sync_id.clone()), "ids must differ");
        }
        // The ids are permanent: a later launch leaves them alone.
        migrations.to_latest(&mut conn).unwrap();
        assert_eq!(read(&conn), rows);
    }

    #[test]
    fn syncs_mark_moves_for_every_write_but_its_own() {
        let dir = tempfile::tempdir().unwrap();
        let open = || {
            let conn = Connection::open(dir.path().join("history.db")).unwrap();
            conn.pragma_update(None, "journal_mode", "WAL").unwrap();
            conn
        };
        let mut sync = open();
        Migrations::new(MIGRATIONS.to_vec())
            .to_latest(&mut sync)
            .unwrap();
        let mut mark = data_version(&sync).unwrap();
        let mut moved = |sync: &Connection| {
            let now = data_version(sync).unwrap();
            std::mem::replace(&mut mark, now) != now
        };

        let dictation = |id: &str| SyncedDictation {
            id: id.into(),
            timestamp: 1,
            text: "hello".into(),
            cleaned_text: None,
            cleanup_requested: false,
        };
        let both = [dictation("a"), dictation("b")];
        apply_synced(&mut sync, dir.path(), dir.path(), &both, &[]).unwrap();
        apply_synced(&mut sync, dir.path(), dir.path(), &both, &["a".into()]).unwrap();
        assert!(!moved(&sync));

        // Each of TalkMate's own writes opens a connection of its own.
        for write in [
            "UPDATE transcription_history SET updated_at = updated_at + 1",
            "DELETE FROM transcription_history",
        ] {
            let other = open();
            other.execute(write, []).unwrap();
            assert!(moved(&sync), "{write}");
            assert!(!moved(&sync));
            // Also when that write is the last before both are read.
            drop(other);
            assert!(!moved(&sync));
        }

        // One not committed yet is not seen, and is once it is.
        let mut other = open();
        let transaction = other.transaction().unwrap();
        transaction
            .execute("CREATE TABLE later (id INTEGER)", [])
            .unwrap();
        assert!(!moved(&sync));
        transaction.commit().unwrap();
        assert!(moved(&sync));
    }

    #[test]
    fn sync_sees_dictations_with_text_oldest_first_and_every_change_to_them() {
        let conn = setup_conn();
        insert_entry(&conn, 300, "newest", None);
        insert_entry(&conn, 100, "oldest", Some("Oldest."));
        insert_entry(&conn, 200, "", None);
        let versions = sync_versions(&conn).unwrap();
        assert_eq!(
            versions,
            [
                ("id-100".to_string(), "100000".to_string()),
                ("id-300".to_string(), "300000".to_string())
            ]
        );

        // The pending recording gets its text: now it is something to send.
        HistoryManager::write_transcript(&conn, 3, "recovered", false, None, None).unwrap();
        let versions = sync_versions(&conn).unwrap();
        assert_eq!(versions.len(), 3);
        assert_eq!(versions[1].0, "id-200");
        assert_ne!(versions[1].1, "200000");

        let payloads = sync_payloads(&conn, &["id-100".into(), "missing".into()]).unwrap();
        assert_eq!(
            payloads,
            [(
                "100000".to_string(),
                SyncedDictation {
                    id: "id-100".into(),
                    timestamp: 100,
                    text: "oldest".into(),
                    cleaned_text: Some("Oldest.".into()),
                    cleanup_requested: false,
                }
            )]
        );
    }

    #[test]
    fn dictations_from_another_computer_arrive_without_audio_and_deletes_remove_audio() {
        let mut conn = setup_conn();
        let recordings = tempfile::tempdir().unwrap();
        insert_entry(&conn, 100, "to edit", None);
        insert_entry(&conn, 200, "to delete", None);
        std::fs::write(recordings.path().join("talkmate-200.wav"), b"audio").unwrap();
        let incoming = |id: &str, timestamp, text: &str| SyncedDictation {
            id: id.into(),
            timestamp,
            text: text.into(),
            cleaned_text: None,
            cleanup_requested: true,
        };

        let shots = tempfile::tempdir().unwrap();
        let doomed = screenshots::tests_insert(&conn, shots.path(), "id-200");
        let kept = screenshots::tests_insert(&conn, shots.path(), "id-100");
        let mut stored = apply_synced(
            &mut conn,
            recordings.path(),
            shots.path(),
            &[
                incoming("id-100", 100, "edited elsewhere"),
                incoming("remote", 50, "from afar"),
            ],
            &["id-200".into(), "never here".into()],
        )
        .unwrap();

        // What was stored is exactly what sync now sees, so nothing echoes back.
        let mut versions = sync_versions(&conn).unwrap();
        versions.sort();
        stored.sort();
        assert_eq!(versions, stored);
        let rows: Vec<HistoryEntry> = conn
            .prepare("SELECT * FROM transcription_history ORDER BY timestamp")
            .unwrap()
            .query_map([], HistoryManager::map_history_entry)
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(rows.len(), 2);
        // New here: no recording, and a title made from its own time.
        assert_eq!(rows[0].transcription_text, "from afar");
        assert_eq!(rows[0].file_name, "");
        assert!(!rows[0].title.is_empty());
        assert!(rows[0].post_process_requested);
        // Already here: the text changes, this computer's recording stays.
        assert_eq!(rows[1].transcription_text, "edited elsewhere");
        assert_eq!(rows[1].file_name, "talkmate-100.wav");
        assert!(!recordings.path().join("talkmate-200.wav").exists());
        // A deleted dictation's screenshots go with it; others stay.
        assert!(!Path::new(&doomed).exists());
        assert!(Path::new(&kept).exists());
    }

    #[test]
    fn compute_dictation_stats_aggregates_days_and_streaks() {
        let today = Local::now().date_naive();
        let day = |n: u64| today.checked_sub_days(Days::new(n)).unwrap();
        // Noon local time avoids timezone-boundary flakiness.
        let ts = |d: NaiveDate| {
            d.and_hms_opt(12, 0, 0)
                .unwrap()
                .and_local_timezone(Local)
                .unwrap()
                .timestamp()
        };

        let conn = setup_conn();
        let rows = [
            (ts(day(0)), "one two three"),
            (ts(day(0)) + 1, "four"),
            (ts(day(0)) + 2, ""),
            (ts(day(1)), "hello world"),
            // Gap at day(2) breaks the current streak.
            (ts(day(3)), "a b c"),
            (ts(day(4)), "d"),
            (ts(day(5)), "e"),
        ];

        for (timestamp, text) in rows {
            insert_entry(&conn, timestamp, text, None);
        }
        let cache = StatsCache::load(
            &conn,
            StatsClock {
                today,
                ..StatsClock::now()
            },
        )
        .unwrap();
        let stats = stats_from_days(&cache.days, today);
        assert_eq!(stats.today_words, 4);
        assert_eq!(stats.today_dictations, 2);
        assert_eq!(stats.week_words, 11);
        assert_eq!(stats.week_dictations, 6);
        assert_eq!(stats.week_days.len(), 7);
        assert_eq!(stats.activity.len(), 70);
        assert_eq!(stats.current_streak, 2);
        assert_eq!(stats.best_streak, 3);
    }

    /// Word counts come from the 70-day window, but streaks must still see the
    /// whole history — the stats query fetches transcript text only for recent
    /// entries and dates for everything else.
    #[test]
    fn compute_dictation_stats_counts_streaks_outside_the_word_window() {
        let today = Local::now().date_naive();
        let day = |n: u64| today.checked_sub_days(Days::new(n)).unwrap();
        let ts = |d: NaiveDate| {
            d.and_hms_opt(12, 0, 0)
                .unwrap()
                .and_local_timezone(Local)
                .unwrap()
                .timestamp()
        };

        let conn = setup_conn();
        insert_entry(&conn, ts(today), "one two", None);
        for n in 100..=103 {
            insert_entry(&conn, ts(day(n)), "old words", None);
        }
        let cutoff = day(71)
            .and_hms_opt(0, 0, 0)
            .unwrap()
            .and_local_timezone(Local)
            .unwrap()
            .timestamp();
        insert_entry(&conn, cutoff - 1, "outside", None);
        insert_entry(&conn, cutoff, "inside", None);
        let cache = StatsCache::load(
            &conn,
            StatsClock {
                today,
                ..StatsClock::now()
            },
        )
        .unwrap();
        assert_eq!(cache.days[&day(72)], (0, 1));
        assert_eq!(cache.days[&day(71)], (1, 1));
        let stats = stats_from_days(&cache.days, today);
        assert_eq!(stats.today_words, 2);
        assert_eq!(stats.current_streak, 1);
        assert_eq!(stats.best_streak, 4);
        // Old entries contribute no words to the 70-day heatmap.
        assert_eq!(stats.activity.iter().map(|d| d.words).sum::<u32>(), 2);
    }

    #[test]
    fn transcribed_recordings_are_the_newest_with_audio_and_text() {
        let conn = setup_conn();
        let directory = Path::new("recordings");
        for (timestamp, text) in [
            (1, "oldest"),
            (2, ""),
            (3, "middle"),
            (4, "expired"),
            (5, "newest"),
        ] {
            insert_entry(&conn, timestamp, text, None);
        }
        conn.execute(
            "UPDATE transcription_history SET file_name = '' WHERE id = 4",
            [],
        )
        .unwrap();
        assert_eq!(
            transcribed_recordings(&conn, directory, 2).unwrap(),
            vec![
                directory.join("talkmate-5.wav"),
                directory.join("talkmate-3.wav")
            ]
        );
    }

    fn expire_all(conn: &mut Connection, directory: &Path, cutoff: i64) -> Result<Vec<i64>> {
        let mut all = Vec::new();
        expire_recordings(
            conn,
            directory,
            cutoff,
            &Mutex::new(()),
            || true,
            |ids| all.extend(ids),
        )?;
        Ok(all)
    }

    #[test]
    fn a_dictation_can_be_saved_while_old_recordings_are_deleted() {
        let folder = tempfile::tempdir().unwrap();
        let open = || Connection::open(folder.path().join("history.db")).unwrap();
        let mut conn = open();
        migrate_to_latest(&mut conn).unwrap();
        let recording = |timestamp: i64| folder.path().join(format!("talkmate-{timestamp}.wav"));
        for timestamp in [100, 200, 300] {
            insert_entry(&conn, timestamp, "old", None);
            std::fs::write(recording(timestamp), b"audio").unwrap();
        }

        let history_write = Mutex::new(());
        let saving = history_write.lock().unwrap();
        std::thread::scope(|scope| {
            let cleanup = scope.spawn(|| {
                let mut ids = Vec::new();
                expire_recordings(
                    &mut open(),
                    folder.path(),
                    1_000,
                    &history_write,
                    || true,
                    |batch| ids.extend(batch),
                )
                .unwrap();
                ids
            });
            // The files go although a dictation holds the lock, and the
            // database takes its write.
            let started = std::time::Instant::now();
            while [100, 200, 300].iter().any(|&t| recording(t).exists()) {
                assert!(started.elapsed().as_secs() < 10, "cleanup needs the lock");
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            conn.busy_timeout(std::time::Duration::ZERO).unwrap();
            insert_entry(&conn, 2_000, "new", None);
            // A dictation deleted in between is not reported.
            conn.execute("DELETE FROM transcription_history WHERE id = 2", [])
                .unwrap();
            drop(saving);
            assert_eq!(cleanup.join().unwrap(), vec![1, 3]);
        });
        let names: Vec<String> = conn
            .prepare("SELECT file_name FROM transcription_history ORDER BY id")
            .unwrap()
            .query_map([], |row| row.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(names, ["", "", "talkmate-2000.wav"]);
    }

    #[test]
    fn recording_expiry_stops_when_the_setting_changes() {
        let mut conn = setup_conn();
        let folder = tempfile::tempdir().unwrap();
        let count = RECORDING_CLEANUP_BATCH as i64 + 1;
        for timestamp in 1..=count {
            insert_entry(&conn, timestamp, "old", None);
            std::fs::write(
                folder.path().join(format!("talkmate-{timestamp}.wav")),
                b"audio",
            )
            .unwrap();
        }
        let batches = std::cell::Cell::new(0);
        expire_recordings(
            &mut conn,
            folder.path(),
            count,
            &Mutex::new(()),
            || batches.get() == 0,
            |ids| {
                assert_eq!(ids.len(), RECORDING_CLEANUP_BATCH);
                batches.set(batches.get() + 1);
            },
        )
        .unwrap();
        assert!(folder.path().join(format!("talkmate-{count}.wav")).exists());
        // Files deleted without their rows being updated, as after a crash.
        std::fs::remove_file(folder.path().join(format!("talkmate-{count}.wav"))).unwrap();
        assert_eq!(
            expire_all(&mut conn, folder.path(), count).unwrap(),
            [count]
        );
    }

    #[test]
    fn recording_expiry_removes_only_audio_at_or_before_the_cutoff() {
        let mut conn = setup_conn();
        let directory = tempfile::tempdir().unwrap();
        let cutoff = 1_000_000;
        for (timestamp, text) in [
            (cutoff - 1, "failed retry recovered"),
            (cutoff, ""),
            (cutoff + 1, "recent transcript"),
        ] {
            insert_entry(&conn, timestamp, text, Some("Cleaned text"));
            std::fs::write(
                directory.path().join(format!("talkmate-{timestamp}.wav")),
                b"audio",
            )
            .unwrap();
        }
        // Saved flags and a later retry do not extend the recording's lifetime.
        conn.execute(
            "UPDATE transcription_history SET saved = 1 WHERE id = 1",
            [],
        )
        .unwrap();
        HistoryManager::write_transcript(
            &conn,
            1,
            "retried text",
            true,
            Some("Retried text."),
            None,
        )
        .unwrap();
        assert_eq!(
            expire_all(&mut conn, directory.path(), cutoff).unwrap(),
            vec![1, 2]
        );
        let first = conn
            .query_row(
                "SELECT * FROM transcription_history WHERE id = 1",
                [],
                HistoryManager::map_history_entry,
            )
            .unwrap();
        assert_eq!(first.transcription_text, "retried text");
        assert_eq!(first.post_processed_text.as_deref(), Some("Retried text."));
        assert!(first.saved);
        assert_eq!(first.timestamp, cutoff - 1);
        assert!(first.file_name.is_empty());
        assert!(!directory
            .path()
            .join(format!("talkmate-{}.wav", cutoff - 1))
            .exists());
        assert!(!directory
            .path()
            .join(format!("talkmate-{cutoff}.wav"))
            .exists());
        assert!(directory
            .path()
            .join(format!("talkmate-{}.wav", cutoff + 1))
            .exists());
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM transcription_history", [], |row| row
                .get::<_, i64>(
                0
            ))
            .unwrap(),
            3
        );
        assert!(expire_all(&mut conn, directory.path(), cutoff)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn recording_names_must_be_single_normal_components() {
        for name in [
            "",
            ".",
            "..",
            "../outside.wav",
            "nested/audio.wav",
            "/audio.wav",
        ] {
            assert!(!plain_recording_name(Path::new(name)), "{name}");
        }
        assert!(plain_recording_name(Path::new("talkmate-100.wav")));
    }

    #[test]
    fn recording_cleanup_retries_failed_deletions_and_keeps_paths_inside_recordings() {
        let mut conn = setup_conn();
        let temporary = tempfile::tempdir().unwrap();
        let directory = temporary.path().join("recordings");
        std::fs::create_dir(&directory).unwrap();
        // A directory instead of a file reliably fails remove_file on every OS.
        for timestamp in [100, 101, 102] {
            insert_entry(&conn, timestamp, "keep transcript", None);
        }
        std::fs::create_dir(directory.join("talkmate-100.wav")).unwrap();
        std::fs::write(temporary.path().join("outside.wav"), b"keep").unwrap();
        conn.execute(
            "UPDATE transcription_history SET file_name = '../outside.wav' WHERE id = 3",
            [],
        )
        .unwrap();
        // The missing second file is cleaned up even though the first fails.
        assert_eq!(
            expire_all(&mut conn, &directory, 1_000_000).unwrap(),
            vec![2]
        );
        assert_eq!(
            conn.query_row(
                "SELECT file_name FROM transcription_history WHERE id = 1",
                [],
                |row| row.get::<_, String>(0)
            )
            .unwrap(),
            "talkmate-100.wav"
        );
        assert!(temporary.path().join("outside.wav").is_file());
        std::fs::remove_dir(directory.join("talkmate-100.wav")).unwrap();
        std::fs::write(directory.join("talkmate-100.wav"), b"audio").unwrap();
        assert_eq!(
            expire_all(&mut conn, &directory, 1_000_000).unwrap(),
            vec![1]
        );
        assert!(!directory.join("talkmate-100.wav").exists());
    }

    #[test]
    fn discarding_a_pending_recording_removes_only_its_audio_and_row() {
        let conn = setup_conn();
        let recordings = tempfile::tempdir().unwrap();
        insert_entry(&conn, 100, "earlier", None);
        insert_entry(&conn, 200, "", None);
        let id = conn.last_insert_rowid();
        let earlier = recordings.path().join("talkmate-100.wav");
        let cancelled = recordings.path().join("talkmate-200.wav");
        std::fs::write(&earlier, b"audio").unwrap();
        std::fs::write(&cancelled, b"audio").unwrap();
        let shots = tempfile::tempdir().unwrap();
        let shot = screenshots::tests_insert(&conn, shots.path(), "id-200");
        let other = screenshots::tests_insert(&conn, shots.path(), "id-100");
        HistoryManager::remove_entry(&conn, recordings.path(), shots.path(), id).unwrap();
        assert!(!cancelled.exists());
        assert!(!Path::new(&shot).exists());
        assert!(Path::new(&other).exists());
        assert!(earlier.exists());
        assert_eq!(
            HistoryManager::latest_dictation_text_with_conn(&conn)
                .unwrap()
                .as_deref(),
            Some("earlier")
        );
        assert!(HistoryManager::write_transcript(&conn, id, "late", false, None, None).is_err());
    }

    #[test]
    fn cleanup_report_is_local_to_the_current_transcript() {
        let mut conn = setup_conn();
        let dir = tempfile::tempdir().unwrap();
        insert_entry(&conn, 100, "old text", None);
        let id = conn.last_insert_rowid();
        let report = |db: &Connection| -> Option<String> {
            db.query_row(
                "SELECT cleanup_report FROM transcription_history WHERE id=?1",
                [id],
                |row| row.get(0),
            )
            .unwrap()
        };
        assert_eq!(report(&conn), None);
        let detail = r#"{"primary":{"problem":"usage_limit"}}"#;
        HistoryManager::write_transcript(&conn, id, "words", true, None, Some(detail)).unwrap();
        assert_eq!(report(&conn).as_deref(), Some(detail));
        let mut payload = sync_payloads(&conn, &["id-100".into()])
            .unwrap()
            .remove(0)
            .1;
        assert!(!serde_json::to_string(&payload)
            .unwrap()
            .contains("usage_limit"));
        apply_synced(
            &mut conn,
            dir.path(),
            dir.path(),
            std::slice::from_ref(&payload),
            &[],
        )
        .unwrap();
        assert_eq!(report(&conn).as_deref(), Some(detail));
        payload.text = "new dictation".into();
        apply_synced(&mut conn, dir.path(), dir.path(), &[payload], &[]).unwrap();
        assert_eq!(report(&conn), None);
    }

    #[test]
    fn a_blank_retry_keeps_the_text_and_cleanup_choice_until_a_successful_retry() {
        let conn = setup_conn();
        insert_entry(&conn, 100, "speech", Some("Speech."));
        let id = conn.last_insert_rowid();
        let retried =
            HistoryManager::write_transcript(&conn, id, "words", true, Some("Words."), None)
                .unwrap();
        assert!(retried.post_process_requested);
        let versions = sync_versions(&conn).unwrap();
        for (raw, cleaned) in [("", None), ("   ", None), ("hello", Some("  "))] {
            let error =
                HistoryManager::write_transcript(&conn, id, raw, false, cleaned, None).unwrap_err();
            assert_eq!(error.to_string(), "No speech detected");
            assert_eq!(sync_versions(&conn).unwrap(), versions);
        }
        let saved = conn
            .query_row(
                "SELECT * FROM transcription_history WHERE id = ?1",
                params![id],
                HistoryManager::map_history_entry,
            )
            .unwrap();
        assert_eq!(saved.transcription_text, "words");
        assert_eq!(saved.post_processed_text.as_deref(), Some("Words."));
        assert!(saved.post_process_requested);
        let raw =
            HistoryManager::write_transcript(&conn, id, "new words", false, None, None).unwrap();
        assert!(!raw.post_process_requested);
        assert!(raw.post_processed_text.is_none());
    }

    #[test]
    fn retry_updates_the_recording_without_duplicating_or_resurrecting_it() {
        let conn = setup_conn();
        insert_entry(&conn, 100, "", None);
        let id = conn.last_insert_rowid();
        let retried = HistoryManager::write_transcript(
            &conn,
            id,
            "recovered speech",
            true,
            Some("Recovered speech."),
            None,
        )
        .unwrap();
        assert_eq!(retried.id, id);
        assert_eq!(retried.file_name, "talkmate-100.wav");
        assert_eq!(retried.timestamp, 100);
        assert_eq!(retried.transcription_text, "recovered speech");
        assert_eq!(
            retried.post_processed_text.as_deref(),
            Some("Recovered speech.")
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM transcription_history", [], |row| row
                .get::<_, i64>(
                0
            ))
            .unwrap(),
            1
        );
        conn.execute(
            "DELETE FROM transcription_history WHERE id = ?1",
            params![id],
        )
        .unwrap();
        assert!(
            HistoryManager::write_transcript(&conn, id, "late retry", false, None, None).is_err()
        );
        assert_eq!(
            conn.query_row("SELECT COUNT(*) FROM transcription_history", [], |row| row
                .get::<_, i64>(
                0
            ))
            .unwrap(),
            0
        );
    }

    #[test]
    fn no_paste_when_history_has_no_text() {
        let conn = setup_conn();
        assert_eq!(
            HistoryManager::latest_dictation_text_with_conn(&conn).unwrap(),
            None
        );
        insert_entry(&conn, 100, "", None);
        assert_eq!(
            HistoryManager::latest_dictation_text_with_conn(&conn).unwrap(),
            None
        );
    }

    #[test]
    fn paste_uses_the_newest_finished_dictation_and_its_final_text() {
        let conn = setup_conn();
        insert_entry(&conn, 100, "first", None);
        let latest = || {
            HistoryManager::latest_dictation_text_with_conn(&conn)
                .unwrap()
                .unwrap()
        };
        assert_eq!(latest(), "first");
        insert_entry(&conn, 200, "second", Some("processed"));
        insert_entry(&conn, 300, "discarded", Some(" \n"));
        insert_entry(&conn, 400, "", None);
        insert_entry(&conn, 50, "older synced entry", None);
        assert_eq!(latest(), "processed");
        conn.execute(
            "UPDATE transcription_history SET timestamp = 100 WHERE timestamp = 200",
            [],
        )
        .unwrap();
        assert_eq!(latest(), "processed");
    }
}
