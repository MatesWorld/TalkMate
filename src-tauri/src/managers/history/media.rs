//! Webviews request history IDs, never filesystem paths. A request after
//! deletion must pass the same database lookup as the original request.
use super::{screenshots, HistoryManager};
use anyhow::{ensure, Result};
use http_range::HttpRange;
use rusqlite::Connection;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tauri::http::{header::*, Method, Request, Response, StatusCode};
use tauri::{Manager, UriSchemeContext, UriSchemeResponder, Wry};

pub(super) fn check_file(directory: &Path, path: &Path) -> Result<()> {
    // Don't follow a link out of the library, including a redirected folder.
    let expected = directory
        .parent()
        .unwrap()
        .canonicalize()?
        .join(directory.file_name().unwrap());
    ensure!(
        path.canonicalize()?.parent() == Some(expected.as_path())
            && path.symlink_metadata()?.is_file(),
        "Media is unavailable"
    );
    Ok(())
}

pub(super) fn recording(conn: &Connection, directory: &Path, id: i64) -> Result<PathBuf> {
    let name: String = conn.query_row(
        "SELECT file_name FROM transcription_history WHERE id = ?1",
        [id],
        |row| row.get(0),
    )?;
    ensure!(
        name.ends_with(".wav") && !name.contains(['/', '\\', ':']),
        "Invalid recording filename"
    );
    let path = directory.join(name);
    check_file(directory, &path)?;
    Ok(path)
}

pub(crate) fn serve(
    context: UriSchemeContext<'_, Wry>,
    request: Request<Vec<u8>>,
    responder: UriSchemeResponder,
) {
    let app = context.app_handle().clone();
    let window = context.webview_label().to_owned();
    tauri::async_runtime::spawn_blocking(move || {
        let result = (|| {
            let history = app
                .try_state::<Arc<HistoryManager>>()
                .ok_or_else(|| anyhow::anyhow!("History unavailable"))?;
            respond(
                &history.get_connection()?,
                &app.path().app_data_dir()?,
                &window,
                &request,
            )
        })();
        let mut response = result.unwrap_or_else(|_| {
            Response::builder()
                .status(StatusCode::NOT_FOUND)
                .body(Vec::new())
                .unwrap()
        });
        // Copy fetches the PNG across origins to embed it in rich text.
        let origin = if tauri::is_dev() {
            app.config()
                .build
                .dev_url
                .as_ref()
                .unwrap()
                .origin()
                .ascii_serialization()
        } else if cfg!(windows) {
            "http://tauri.localhost".into()
        } else {
            "tauri://localhost".into()
        };
        response
            .headers_mut()
            .insert(ACCESS_CONTROL_ALLOW_ORIGIN, origin.parse().unwrap());
        responder.respond(response);
    });
}

fn respond(
    conn: &Connection,
    root: &Path,
    window: &str,
    request: &Request<Vec<u8>>,
) -> Result<Response<Vec<u8>>> {
    ensure!(
        matches!(*request.method(), Method::GET | Method::HEAD),
        "Invalid method"
    );
    let name = request.uri().path().strip_prefix('/').unwrap_or_default();
    let (path, mime) = if let Some(id) = name.strip_suffix(".png") {
        ensure!(
            matches!(window, "main" | "recording_overlay"),
            "No screenshot access"
        );
        let shot = screenshots::lookup(conn, &root.join("screenshots"), id)?;
        (PathBuf::from(shot.path), "image/png")
    } else {
        ensure!(window == "main", "No recording access");
        let id = name.strip_suffix(".wav").unwrap_or_default().parse()?;
        (recording(conn, &root.join("recordings"), id)?, "audio/wav")
    };
    let mut file = File::open(path)?;
    let size = file.metadata()?.len();
    let mut response = Response::builder()
        .header(CONTENT_TYPE, mime)
        .header(X_CONTENT_TYPE_OPTIONS, "nosniff")
        .header(CACHE_CONTROL, "no-store")
        .header(ACCEPT_RANGES, "bytes");
    // WebKit probes the first two bytes before it starts playing a WAV.
    let mut length = size;
    if let Some(range) = request.headers().get(RANGE) {
        let ranges = HttpRange::parse_bytes(range.as_bytes(), size).unwrap_or_default();
        let Some(range) = ranges.first().filter(|r| r.length > 0 && r.start < size) else {
            return Ok(response
                .status(StatusCode::RANGE_NOT_SATISFIABLE)
                .header(CONTENT_RANGE, format!("bytes */{size}"))
                .body(Vec::new())?);
        };
        file.seek(SeekFrom::Start(range.start))?;
        length = range.length.min(1024 * 1024);
        response = response.status(StatusCode::PARTIAL_CONTENT).header(
            CONTENT_RANGE,
            format!("bytes {}-{}/{size}", range.start, range.start + length - 1),
        );
    }
    let mut body = Vec::new();
    if request.method() == Method::GET {
        file.take(length).read_to_end(&mut body)?;
    }
    Ok(response.header(CONTENT_LENGTH, length).body(body)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn library() -> (Connection, tempfile::TempDir) {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE transcription_history (id INTEGER PRIMARY KEY, file_name TEXT);
            INSERT INTO transcription_history VALUES (1, 'talkmate-1.wav')",
        )
        .unwrap();
        conn.execute_batch(screenshots::SCHEMA).unwrap();
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("recordings")).unwrap();
        fs::write(dir.path().join("recordings/talkmate-1.wav"), b"RIFFaudio").unwrap();
        (conn, dir)
    }

    fn get(name: &str) -> Request<Vec<u8>> {
        Request::get(format!("talkmate-media://localhost/{name}"))
            .body(vec![])
            .unwrap()
    }

    #[test]
    fn playback_is_main_only_and_supports_byte_ranges() {
        let (conn, dir) = library();
        let mut request = get("1.wav");
        for window in [
            "setup",
            "write_editor",
            "recording_overlay",
            "draw-tray",
            "bar_toast",
        ] {
            assert!(respond(&conn, dir.path(), window, &request).is_err());
        }
        let play = |req: &Request<Vec<u8>>| respond(&conn, dir.path(), "main", req).unwrap();
        assert_eq!(play(&request).body(), b"RIFFaudio");
        request
            .headers_mut()
            .insert(RANGE, "bytes=0-1".parse().unwrap());
        let response = play(&request);
        assert_eq!(response.status(), 206);
        assert_eq!(response.headers()[CONTENT_RANGE], "bytes 0-1/9");
        assert_eq!(response.body(), b"RI");
        request
            .headers_mut()
            .insert(RANGE, "bytes=10-".parse().unwrap());
        assert_eq!(play(&request).status(), 416);
    }

    #[test]
    fn screenshot_requires_an_allowed_window_and_a_current_row_and_file() {
        let (conn, dir) = library();
        let shots = dir.path().join("screenshots");
        let path = PathBuf::from(screenshots::tests_insert(&conn, &shots, "dictation"));
        let request = get(path.file_name().unwrap().to_str().unwrap());
        let show = |window| respond(&conn, dir.path(), window, &request);
        for window in ["main", "recording_overlay"] {
            assert_eq!(show(window).unwrap().body(), &[1]);
        }
        for window in ["setup", "write_editor", "draw-screen-0", "bar_toast"] {
            assert!(show(window).is_err());
        }
        screenshots::remove_owner(&conn, &shots, "dictation").unwrap();
        assert!(!path.exists());
        assert!(show("main").is_err());
        fs::write(path, b"unrelated").unwrap();
        assert!(show("main").is_err());
    }

    #[test]
    fn unrelated_files_are_unreachable_even_with_a_bad_stored_name() {
        let (conn, dir) = library();
        fs::write(dir.path().join("outside.wav"), b"private").unwrap();
        fs::write(dir.path().join("recordings/2.wav"), b"unlisted").unwrap();
        for name in [
            "2.wav",
            "outside.wav",
            "history.db",
            "../outside.wav",
            "%2e%2e%2foutside.png",
            "talkmate-1.wav",
        ] {
            assert!(respond(&conn, dir.path(), "main", &get(name)).is_err());
        }
        for name in [
            "../outside.wav",
            "..\\outside.wav",
            "C:outside.wav",
            "settings.json",
            "",
        ] {
            conn.execute("UPDATE transcription_history SET file_name = ?1", [name])
                .unwrap();
            assert!(respond(&conn, dir.path(), "main", &get("1.wav")).is_err());
        }
    }

    #[cfg(unix)]
    #[test]
    fn recording_cannot_redirect_to_a_file_outside_the_library() {
        let (conn, dir) = library();
        let path = dir.path().join("recordings/talkmate-1.wav");
        let outside = dir.path().join("outside.wav");
        fs::rename(&path, &outside).unwrap();
        std::os::unix::fs::symlink(outside, path).unwrap();
        assert!(respond(&conn, dir.path(), "main", &get("1.wav")).is_err());
    }
}
