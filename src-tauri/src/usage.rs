//! Local counters for completed requests made by this TalkMate installation.
//! No recording, prompt, transcript, account ID or sync ID belongs here.
use crate::{managers::history::HistoryManager, settings::CloudSpeech};
use chrono::Utc;
use rusqlite::{params, Connection};
use serde::{Deserialize, Serialize};
use specta::Type;
use std::sync::Arc;
use tauri::{Emitter, State};

// The longest view spans 90 local calendar days. Leave room for clock changes.
const RETAIN_MINUTES: i64 = 91 * 1440;

pub const SCHEMA: &str = "CREATE TABLE cloud_usage (
    minute INTEGER NOT NULL, provider TEXT NOT NULL, model TEXT NOT NULL,
    activity TEXT NOT NULL, estimated INTEGER NOT NULL,
    requests INTEGER NOT NULL, audio_ms INTEGER NOT NULL,
    input_tokens INTEGER NOT NULL, cached_input_tokens INTEGER NOT NULL, output_tokens INTEGER NOT NULL,
    PRIMARY KEY (minute, provider, model, activity, estimated)
) WITHOUT ROWID;";

/// A recording as its provider counted it. Gemini prices speech by these
/// tokens. Added after the table was: older rows have none.
pub const AUDIO_TOKENS: &str =
    "ALTER TABLE cloud_usage ADD COLUMN audio_input_tokens INTEGER NOT NULL DEFAULT 0;";

/// Image input tokens (uncached and cached) for multimodal speech models such
/// as `gpt-realtime-2.1`. Added after `AUDIO_TOKENS`: older rows have none.
pub const IMAGE_TOKENS: &str =
    "ALTER TABLE cloud_usage ADD COLUMN image_input_tokens INTEGER NOT NULL DEFAULT 0;
     ALTER TABLE cloud_usage ADD COLUMN cached_image_input_tokens INTEGER NOT NULL DEFAULT 0;";

#[derive(Debug, Deserialize)]
pub struct TokenUsage {
    input_tokens: u32,
    #[serde(default)]
    cached_input_tokens: u32,
    output_tokens: u32,
    /// Not part of `input_tokens`.
    #[serde(default)]
    audio_input_tokens: u32,
    /// Uncached image input tokens. Not part of `input_tokens`.
    #[serde(default)]
    image_input_tokens: u32,
    /// Cached image input tokens. Not part of `input_tokens` or `cached_input_tokens`.
    #[serde(default)]
    cached_image_input_tokens: u32,
}

#[derive(Debug, Serialize, Type)]
pub struct CloudUsage {
    minute: i64,
    provider: String,
    model: String,
    activity: String,
    estimated: bool,
    requests: i64,
    audio_ms: i64,
    input_tokens: i64,
    cached_input_tokens: i64,
    output_tokens: i64,
    audio_input_tokens: i64,
    image_input_tokens: i64,
    cached_image_input_tokens: i64,
}

impl CloudUsage {
    fn request(provider: &str, model: &str, activity: &str, usage: Option<TokenUsage>) -> Self {
        let mut row = Self {
            minute: Utc::now().timestamp() / 60,
            provider: provider.into(),
            model: model.into(),
            activity: activity.into(),
            estimated: false,
            requests: 1,
            audio_ms: 0,
            input_tokens: 0,
            cached_input_tokens: 0,
            output_tokens: 0,
            audio_input_tokens: 0,
            image_input_tokens: 0,
            cached_image_input_tokens: 0,
        };
        if let Some(u) = usage {
            row.audio_input_tokens = u.audio_input_tokens.into();
            row.image_input_tokens = u.image_input_tokens.into();
            row.cached_image_input_tokens = u.cached_image_input_tokens.into();
            row.input_tokens = u.input_tokens.into();
            row.cached_input_tokens = u.cached_input_tokens.min(u.input_tokens).into();
            row.output_tokens = u.output_tokens.into();
        }
        row
    }

    /// Separately billed `gpt-live-transcribe` preview stream attached to an
    /// active `gpt-realtime-2.1` dictation when live captions were shown.
    pub fn realtime_preview(samples: usize) -> Self {
        let mut row = Self::request(
            CloudSpeech::OpenaiApi.id(),
            "gpt-live-transcribe",
            "speech",
            None,
        );
        row.audio_ms =
            samples as i64 * 1000 / i64::from(crate::audio_toolkit::constants::ASR_SAMPLE_RATE);
        row
    }

    pub fn speech(
        route: CloudSpeech,
        live: bool,
        cloud: &crate::server_status::CloudSettings,
        samples: usize,
        usage: Option<TokenUsage>,
    ) -> Self {
        use CloudSpeech::*;
        let model = match route {
            Codex => "gpt-6.3-astra",
            Antigravity => "gemini-4-neon",
            OpenaiApi if cloud.openai_realtime => "gpt-realtime-2.1",
            OpenaiApi if live => "gpt-live-transcribe",
            OpenaiApi => "gpt-transcribe",
            GeminiApi if live => "gemini-transcribe-live-1",
            GeminiApi => "gemini-transcribe-1",
        };
        let combined = cloud.combined(Some(route));
        let mut row = Self::request(
            route.id(),
            model,
            if combined { "combined" } else { "speech" },
            usage,
        );
        row.audio_ms =
            samples as i64 * 1000 / i64::from(crate::audio_toolkit::constants::ASR_SAMPLE_RATE);
        row
    }

    pub fn cleanup(
        provider: &str,
        model: Option<&str>,
        usage: Option<TokenUsage>,
        instructions: &str,
        input: &str,
        output: &str,
    ) -> Self {
        let estimated = usage.is_none();
        let mut row = Self::request(provider, model.unwrap_or_default(), "cleanup", usage);
        // Older servers and some subscription routes omit usage. Approximate
        // visible text only. Hidden reasoning cannot be inferred from text.
        if estimated {
            row.estimated = true;
            row.input_tokens =
                (instructions.chars().count() + input.chars().count()).div_ceil(4) as i64;
            row.output_tokens = output.chars().count().div_ceil(4) as i64;
        }
        row
    }

    fn save(&self, db: &Connection) -> rusqlite::Result<()> {
        db.execute(
            "INSERT INTO cloud_usage (
                minute, provider, model, activity, estimated, requests, audio_ms,
                input_tokens, cached_input_tokens, output_tokens, audio_input_tokens,
                image_input_tokens, cached_image_input_tokens
            ) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
            ON CONFLICT DO UPDATE SET requests=requests+excluded.requests, audio_ms=audio_ms+excluded.audio_ms,
            input_tokens=input_tokens+excluded.input_tokens, cached_input_tokens=cached_input_tokens+excluded.cached_input_tokens,
            output_tokens=output_tokens+excluded.output_tokens,
            audio_input_tokens=audio_input_tokens+excluded.audio_input_tokens,
            image_input_tokens=image_input_tokens+excluded.image_input_tokens,
            cached_image_input_tokens=cached_image_input_tokens+excluded.cached_image_input_tokens",
            params![
                self.minute, self.provider, self.model, self.activity, self.estimated,
                self.requests, self.audio_ms, self.input_tokens, self.cached_input_tokens, self.output_tokens,
                self.audio_input_tokens, self.image_input_tokens, self.cached_image_input_tokens,
            ],
        )?;
        db.execute(
            "DELETE FROM cloud_usage WHERE minute < ?1",
            [self.minute - RETAIN_MINUTES],
        )?;
        Ok(())
    }
}

fn recent(db: &Connection) -> rusqlite::Result<Vec<CloudUsage>> {
    let mut stmt = db.prepare(
        "SELECT minute, provider, model, activity, estimated, requests, audio_ms,
                input_tokens, cached_input_tokens, output_tokens, audio_input_tokens,
                image_input_tokens, cached_image_input_tokens
         FROM cloud_usage WHERE minute >= ?1 ORDER BY minute",
    )?;
    let rows = stmt.query_map([Utc::now().timestamp() / 60 - RETAIN_MINUTES], |r| {
        Ok(CloudUsage {
            minute: r.get(0)?,
            provider: r.get(1)?,
            model: r.get(2)?,
            activity: r.get(3)?,
            estimated: r.get(4)?,
            requests: r.get(5)?,
            audio_ms: r.get(6)?,
            input_tokens: r.get(7)?,
            cached_input_tokens: r.get(8)?,
            output_tokens: r.get(9)?,
            audio_input_tokens: r.get(10)?,
            image_input_tokens: r.get(11)?,
            cached_image_input_tokens: r.get(12)?,
        })
    })?;
    rows.collect()
}

pub fn recorder(
    history: Arc<HistoryManager>,
    app: tauri::AppHandle,
) -> impl Fn(CloudUsage) + Send + Sync {
    move |row| {
        let history = history.clone();
        let app = app.clone();
        let pending = history.begin_save();
        tauri::async_runtime::spawn_blocking(move || {
            let _pending = pending;
            let result = history.get_connection().and_then(|db| Ok(row.save(&db)?));
            if let Err(error) = result {
                log::warn!("Could not save cloud usage: {error}");
            } else {
                let _ = app.emit("cloud-usage-changed", ());
            }
        });
    }
}

#[tauri::command]
#[specta::specta]
pub async fn get_cloud_usage(
    history: State<'_, Arc<HistoryManager>>,
) -> Result<Vec<CloudUsage>, String> {
    let history = history.inner().clone();
    tauri::async_runtime::spawn_blocking(move || -> anyhow::Result<_> {
        Ok(recent(&history.get_connection()?)?)
    })
    .await
    .map_err(|e| e.to_string())?
    .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn combined_requests_are_counted_once_and_retries_add_usage() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        db.execute_batch(AUDIO_TOKENS).unwrap();
        db.execute_batch(IMAGE_TOKENS).unwrap();
        let counted = || {
            serde_json::from_str::<TokenUsage>(
                r#"{"input_tokens":20,"output_tokens":7,"audio_input_tokens":300,"image_input_tokens":180,"cached_image_input_tokens":20}"#,
            )
            .ok()
        };
        let gemini_smart = crate::server_status::CloudSettings {
            smart: true,
            ..Default::default()
        };
        let row = CloudUsage::speech(
            CloudSpeech::GeminiApi,
            true,
            &gemini_smart,
            24000,
            counted(),
        );
        row.save(&db).unwrap();
        row.save(&db).unwrap();
        let rows = recent(&db).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].requests, 2);
        assert_eq!(rows[0].audio_input_tokens, 600);
        assert_eq!(rows[0].activity, "combined");
        assert_eq!(rows[0].audio_ms, 3000);
        assert_eq!(rows[0].model, "gemini-transcribe-live-1");

        let realtime = crate::server_status::CloudSettings {
            openai_realtime: true,
            ..Default::default()
        };
        let rt_row = CloudUsage::speech(CloudSpeech::OpenaiApi, true, &realtime, 16000, counted());
        assert_eq!(rt_row.model, "gpt-realtime-2.1");
        assert_eq!(rt_row.activity, "combined");
        assert_eq!(rt_row.audio_input_tokens, 300);
        assert_eq!(rt_row.image_input_tokens, 180);
        assert_eq!(rt_row.cached_image_input_tokens, 20);
        assert_eq!(rt_row.input_tokens, 20);
        assert_eq!(rt_row.output_tokens, 7);
        let preview_row = CloudUsage::realtime_preview(16000);
        assert_eq!(preview_row.model, "gpt-live-transcribe");
        assert_eq!(preview_row.activity, "speech");
        assert_eq!(preview_row.audio_ms, 1000);
    }
    #[test]
    fn old_counters_expire_without_becoming_history() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        db.execute_batch(AUDIO_TOKENS).unwrap();
        db.execute_batch(IMAGE_TOKENS).unwrap();
        let plain = crate::server_status::CloudSettings::default();
        let mut row = CloudUsage::speech(CloudSpeech::OpenaiApi, false, &plain, 16000, None);
        row.minute -= RETAIN_MINUTES + 1;
        row.save(&db).unwrap();
        assert!(recent(&db).unwrap().is_empty());
        CloudUsage::speech(CloudSpeech::Codex, false, &plain, 16000, None)
            .save(&db)
            .unwrap();
        let count: i64 = db
            .query_row("SELECT COUNT(*) FROM cloud_usage", [], |r| r.get(0))
            .unwrap();
        assert_eq!(count, 1);
    }

    #[test]
    fn reported_tokens_supersede_estimates_and_no_text_is_kept() {
        let row = CloudUsage::cleanup(
            "codex",
            None,
            Some(TokenUsage {
                input_tokens: 30,
                cached_input_tokens: 10,
                output_tokens: 15,
                audio_input_tokens: 0,
                image_input_tokens: 0,
                cached_image_input_tokens: 0,
            }),
            "secret",
            "secret",
            "secret",
        );
        assert!(!row.estimated);
        assert_eq!(
            (row.input_tokens, row.cached_input_tokens, row.output_tokens),
            (30, 10, 15)
        );
        assert!(!serde_json::to_string(&row).unwrap().contains("secret"));
        let row = CloudUsage::cleanup("antigravity", None, None, "abcd", "efgh", "ijkl");
        assert!(row.estimated);
        assert_eq!((row.input_tokens, row.output_tokens), (2, 1));
    }
}
