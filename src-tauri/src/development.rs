//! Local development only. One executable can serve many checkouts, each with
//! its own Tauri instance, data directories, credentials and ServeMate home.
use tauri::{AppHandle, Manager};

pub fn name() -> String {
    if tauri::is_dev() {
        if let Ok(label) = std::env::var("TALKMATE_DEV_LABEL") {
            return format!("TalkMate Dev · {label}");
        }
        return "TalkMate Dev".into();
    }
    "TalkMate".into()
}

pub fn configure(context: &mut tauri::Context<tauri::Wry>) {
    if !tauri::is_dev() {
        return;
    }
    let id = std::env::var("TALKMATE_DEV_ID").unwrap_or_else(|_| {
        // Direct 'tauri dev' outside the launcher still must not touch production.
        use sha2::{Digest, Sha256};
        format!("{:x}", Sha256::digest(env!("CARGO_MANIFEST_DIR")))[..16].to_string()
    });
    assert!(id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit()));
    let config = context.config_mut();
    config.identifier = format!("com.talkmate.dev.w{id}");
    if let Ok(port) = std::env::var("TALKMATE_DEV_PORT") {
        let port = port.parse::<u16>().expect("Invalid development port");
        config.build.dev_url = Some(format!("http://127.0.0.1:{port}").parse().unwrap());
    }
    config.product_name = Some(name());
    context.package_info_mut().name = "TalkMate Dev".into();
}

fn selected_file(app: &AppHandle) -> std::path::PathBuf {
    app.path()
        .cache_dir()
        .expect("user cache")
        .join("TalkMateDev")
        .join("selected")
}

pub fn select(app: &AppHandle) {
    if !tauri::is_dev() {
        return;
    }
    let file = selected_file(app);
    if let Err(error) = std::fs::create_dir_all(file.parent().unwrap())
        .and_then(|_| std::fs::write(file, &app.config().identifier))
    {
        log::warn!("Could not select this preview: {error}");
    }
}

pub fn selected(app: &AppHandle) -> bool {
    !tauri::is_dev()
        || std::fs::read_to_string(selected_file(app)).is_ok_and(|id| id == app.config().identifier)
}

pub fn start(app: &AppHandle) {
    if !tauri::is_dev() {
        return;
    }
    select(app);
    // A different preview can be selected even while this one is hidden.
    // Pause releases its hotkeys, microphone and models once any dictation
    // finishes. Never undo a pause the user chose.
    let handle = app.clone();
    std::thread::spawn(move || loop {
        std::thread::sleep(std::time::Duration::from_millis(200));
        crate::pause::select_preview(&handle, selected(&handle));
    });
    if std::env::var_os("TALKMATE_DEV_PORT").is_some() {
        let app = app.clone();
        std::thread::spawn(move || {
            for command in std::io::stdin().lines() {
                if command.as_deref().ok() == Some("replace") {
                    // Close only between dictations, including when the user
                    // was still speaking as the next worktree finished building.
                    while crate::pause::pause(&app).is_err() {
                        std::thread::sleep(std::time::Duration::from_millis(200));
                    }
                    break;
                }
                if command.as_deref().ok() != Some("focus") {
                    break;
                }
                select(&app);
                crate::window_presentation::raise_current(&app);
            }
            // The launcher closed or is about to replace this build.
            app.exit(0);
        });
    }
}
