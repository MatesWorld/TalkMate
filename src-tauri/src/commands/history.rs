use crate::managers::history::{DictationStats, HistoryEntry, HistoryManager, PaginatedHistory};
use std::sync::Arc;
use tauri::{AppHandle, State};

#[tauri::command]
#[specta::specta]
pub async fn get_history_entries(
    _app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    cursor: Option<i64>,
    limit: Option<usize>,
) -> Result<PaginatedHistory, String> {
    history_manager
        .get_history_entries(cursor, limit)
        .await
        .map_err(|e| e.to_string())
}

#[tauri::command]
#[specta::specta]
pub async fn get_dictation_stats(
    _app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
) -> Result<DictationStats, String> {
    let history = Arc::clone(&history_manager);
    tauri::async_runtime::spawn_blocking(move || history.get_dictation_stats())
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub async fn search_history_entries(
    _app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    query: String,
    limit: usize,
) -> Result<Vec<HistoryEntry>, String> {
    let history = Arc::clone(&history_manager);
    tauri::async_runtime::spawn_blocking(move || history.search_history(&query, limit.min(100)))
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())
}

#[tauri::command]
#[specta::specta]
pub async fn delete_history_entry(
    _app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    id: i64,
) -> Result<(), String> {
    let history = Arc::clone(&history_manager);
    tauri::async_runtime::spawn_blocking(move || history.delete_entry(id))
        .await
        .map_err(|e| e.to_string())?
        .map_err(|e| e.to_string())
}

/// A history retry updates its row only; it never pastes into a new focus target.
#[tauri::command]
#[specta::specta]
pub async fn retry_history_transcription(
    app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    id: i64,
) -> Result<HistoryEntry, String> {
    use crate::cleanup::TextMode;
    use crate::dictation_session::DictationSession;
    use tauri::Manager;

    let _retry = crate::pause::begin_retry()?;

    let history = Arc::clone(&history_manager);
    let reader = Arc::clone(&history);
    let handle = app.clone();
    let (samples, marks, speech) =
        tauri::async_runtime::spawn_blocking(move || -> anyhow::Result<_> {
            use crate::audio_toolkit::audio::{read_wav_samples, SpeechRanges};
            let samples = read_wav_samples(reader.recording_path(id)?)?;
            let marks = reader.screenshot_marks(id)?;
            let speech = if !marks.is_empty() && crate::settings::get_settings(&handle).vad_enabled
            {
                crate::managers::audio::recording_vad(&handle)
                    .map(|mut vad| SpeechRanges::detect(&samples, &mut vad))
                    .unwrap_or(SpeechRanges::UNKNOWN)
            } else {
                SpeechRanges::UNKNOWN
            };
            Ok((samples, marks, speech))
        })
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())?;
    crate::actions::log_recording_diagnostics(Some(id), &samples);
    let status = crate::model_readiness::wait_for_choices(&app, || false)
        .await
        .map_err(|e| e.to_string())?;
    let settings = crate::settings::get_settings(&app);
    let selection = crate::talkmate_server::selection_of(Some(&status));
    let route = selection.cloud.route(settings.cloud_speech);
    let requested = selection.cloud.combined(route) || status.cleanup.is_some();
    let mut session = DictationSession::capture(
        &app.state::<Arc<crate::stores::TalkMateStores>>(),
        if requested {
            TextMode::Clean
        } else {
            TextMode::Raw
        },
        &settings,
        &selection,
    );
    let sample_count = samples.len();
    let duration = std::time::Duration::from_secs_f64(
        sample_count as f64 / f64::from(crate::audio_toolkit::constants::ASR_SAMPLE_RATE),
    );
    let samples = Arc::new(samples);
    let mut left = None;
    let mut heard = None;
    if let Some(provider) = session.cloud_speech {
        match crate::actions::cloud_transcript(provider, &app, &samples, &session).await {
            // This computer's own speech model takes it, and cleanup is separate.
            Err(error) if crate::talkmate_server::left_paired(&error) => {
                session.cloud_speech = None;
                left = Some(error);
            }
            result => heard = Some(result.map(|text| (text, Vec::new()))),
        }
    }
    let (transcript, word_starts) = if let Some(heard) = heard {
        heard
    } else {
        let asr = Arc::clone(&app.state::<Arc<crate::asr::TalkMateAsr>>());
        let vocabulary = session.recognition_vocabulary.clone();
        // Re-transcribe the full recording. Speech detection only positions
        // markers when the model doesn't return word times.
        let timed = !marks.is_empty();
        tauri::async_runtime::spawn_blocking(move || {
            let mut starts = Vec::new();
            asr.transcribe_history(&samples, &vocabulary, timed.then_some(&mut starts), left)
                .map(|text| (text, starts))
        })
        .await
        .map_err(|error| {
            log::error!("History transcription worker failed: history_id={id}, reason={error}");
            error.to_string()
        })?
    }
    .map_err(|error| {
        log::error!("History transcription failed: history_id={id}, reason={error:#}");
        if error.is::<crate::asr::NoSpeech>() {
            "No speech detected".into()
        } else {
            format!("{error:#}")
        }
    })?;
    if transcript.trim().is_empty() {
        return Err("No speech detected".into());
    }
    let processed =
        crate::actions::process_transcription_output(&app, &transcript, session, duration).await;
    let pending = history.begin_save();
    tauri::async_runtime::spawn_blocking(move || {
        let _pending = pending;
        // The new text names the dictation's screenshots again, placed by
        // where each was marked in the recording.
        #[cfg(any(target_os = "macos", windows))]
        let mark =
            |text: &str| crate::draw::annotate(text, &marks, &speech, sample_count, &word_starts);
        #[cfg(not(any(target_os = "macos", windows)))]
        let mark = |text: &str| {
            let _ = (&speech, &word_starts);
            text.to_owned()
        };
        history.update_transcript(
            id,
            mark(&transcript),
            requested,
            processed.post_processed_text.as_deref().map(mark),
            Some(processed.cleanup_report),
            false,
        )
    })
    .await
    .map_err(|error| error.to_string())?
    .map_err(|error| error.to_string())
}

/// Pastes a past dictation's final text where the user is typing, else shows
/// the Copy Fallback Modal. The TalkMate Bar's recent dictations.
#[tauri::command]
#[specta::specta]
pub async fn insert_history_entry(
    app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    id: i64,
) -> Result<(), String> {
    let history = Arc::clone(&history_manager);
    let entry = tauri::async_runtime::spawn_blocking(move || history.get_entry(id))
        .await
        .map_err(|error| error.to_string())?
        .map_err(|error| error.to_string())?;
    let text = entry
        .post_processed_text
        .unwrap_or(entry.transcription_text);
    // Screenshots first, then the text, and never the send key.
    #[cfg(any(target_os = "macos", windows))]
    crate::actions::insert_dictation_at_focus(&app, text, entry.screenshots);
    #[cfg(not(any(target_os = "macos", windows)))]
    crate::actions::insert_text_at_focus(&app, text, false);
    Ok(())
}

/// Copies one screenshot to the clipboard as a picture.
#[tauri::command]
#[specta::specta]
pub async fn copy_screenshot(
    app: AppHandle,
    history_manager: State<'_, Arc<HistoryManager>>,
    id: String,
) -> Result<(), String> {
    use tauri_plugin_clipboard_manager::ClipboardExt;
    let history = Arc::clone(&history_manager);
    let png = tauri::async_runtime::spawn_blocking(move || -> anyhow::Result<Vec<u8>> {
        Ok(std::fs::read(history.screenshot(&id)?.path)?)
    })
    .await
    .map_err(|error| error.to_string())?
    .map_err(|error| error.to_string())?;
    let image = tauri::image::Image::from_bytes(&png).map_err(|error| error.to_string())?;
    #[cfg(not(target_os = "linux"))]
    let _own = crate::clipboard_watch::own_write();
    app.clipboard()
        .write_image(&image)
        .map_err(|error| error.to_string())
}

/// Drags screenshots out as PNG files, for any app to take. Returns once
/// the drag ends, so the page can show the thumbnail back in its place.
///
/// Each file is a copy named for its number, "Screenshot 1.png", so a drop
/// never moves or holds the library's own file. The copies stay a moment
/// after a drop, for apps that open a file later, then go.
#[tauri::command]
#[specta::specta]
pub async fn drag_screenshots(
    window: tauri::WebviewWindow,
    history_manager: State<'_, Arc<HistoryManager>>,
    ids: Vec<String>,
) -> Result<(), String> {
    #[cfg(any(target_os = "macos", windows))]
    {
        use std::sync::Mutex;
        type Done = Mutex<Option<tokio::sync::oneshot::Sender<Result<(), String>>>>;
        fn end(done: &Done, result: Result<(), String>) {
            if let Some(done) = done.lock().unwrap_or_else(|e| e.into_inner()).take() {
                let _ = done.send(result);
            }
        }

        let history = Arc::clone(&history_manager);
        let (files, paths, preview) =
            tauri::async_runtime::spawn_blocking(move || -> anyhow::Result<_> {
                anyhow::ensure!(!ids.is_empty(), "No screenshot");
                let files = tempfile::Builder::new()
                    .prefix("talkmate-screenshots-")
                    .tempdir()?;
                let mut paths = Vec::with_capacity(ids.len());
                for id in &ids {
                    let shot = history.screenshot(id)?;
                    let number = shot.number;
                    let mut path = files.path().join(format!("Screenshot {number}.png"));
                    let mut copy = 2;
                    while path.exists() {
                        path = files
                            .path()
                            .join(format!("Screenshot {number} ({copy}).png"));
                        copy += 1;
                    }
                    std::fs::copy(&shot.path, &path)?;
                    paths.push(path);
                }
                // A small picture under the pointer, not the whole screenshot.
                let mut preview = std::io::Cursor::new(Vec::new());
                image::open(&paths[0])?
                    .thumbnail(240, 150)
                    .write_to(&mut preview, image::ImageFormat::Png)?;
                Ok((Arc::new(files), paths, preview.into_inner()))
            })
            .await
            .map_err(|error| error.to_string())?
            .map_err(|error| format!("{error:#}"))?;

        let (done, ended) = tokio::sync::oneshot::channel();
        let done: Arc<Done> = Arc::new(Mutex::new(Some(done)));
        let source = window.clone();
        // Drags start on the main thread.
        window
            .run_on_main_thread(move || {
                let finished = Arc::clone(&done);
                let started = drag::start_drag(
                    &source,
                    drag::DragItem::Files(paths),
                    drag::Image::Raw(preview),
                    move |result, _| {
                        if matches!(result, drag::DragResult::Dropped) {
                            // Some apps open a dropped file a moment later.
                            let lease = Arc::clone(&files);
                            tauri::async_runtime::spawn(async move {
                                tokio::time::sleep(std::time::Duration::from_secs(30)).await;
                                drop(lease);
                            });
                        }
                        end(&finished, Ok(()));
                    },
                    Default::default(),
                );
                if let Err(error) = started {
                    end(&done, Err(error.to_string()));
                }
            })
            .map_err(|error| error.to_string())?;
        ended
            .await
            .unwrap_or_else(|_| Err("The drag ended without a result".into()))
    }
    #[cfg(not(any(target_os = "macos", windows)))]
    {
        let _ = (window, history_manager, ids);
        Err("Dragging screenshots is not available here".into())
    }
}
