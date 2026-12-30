mod actions;
mod asr;
mod audio_feedback;
pub mod audio_toolkit;
mod autostart;
mod background_checks;
mod bundled_server;
pub mod cleanup;
pub mod cli;
mod clipboard;
mod clipboard_watch;
mod cloud_prices;
mod commands;
mod development;
pub mod dictation_pipeline;
mod dictation_session;
#[cfg(any(target_os = "macos", windows))]
mod draw;
mod gesture_coordinator;
mod helpers;
mod input;
pub mod insertion;
mod installation;
pub mod licensing;
mod live_api;
mod live_transcription;
mod login_entry;
mod managers;
mod memory;
mod model_move;
mod model_readiness;
mod network_sync;
mod overlay;
mod paired_computer;
mod paste_tx;
mod pause;
mod secure_input;
mod server_pin;
mod server_status;
mod settings;
mod shortcut;
mod signal_handle;
mod staged_update;
mod stop_phrase;
pub mod stores;
mod talkmate_server;
mod tray;
mod tray_i18n;
mod typed_shortcuts;
mod usage;
mod utils;
mod window_presentation;
mod write;

pub use cli::CliArgs;
#[cfg(debug_assertions)]
use specta_typescript::{BigIntExportBehavior, Typescript};
use tauri_specta::{collect_commands, collect_events, Builder};

use asr::TalkMateAsr;
use dictation_session::{DictationSessionStore, RecoverableDictationStore};
use env_filter::Builder as EnvFilterBuilder;
pub use gesture_coordinator::TranscriptionCoordinator;
use insertion::FocusedInsertionService;
use managers::audio::AudioRecordingManager;
use managers::history::HistoryManager;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::Arc;
use stores::TalkMateStores;
use tauri::image::Image;

use tauri::tray::TrayIconBuilder;
use tauri::{AppHandle, Emitter, Listener, Manager};
use tauri_plugin_autostart::MacosLauncher;
use tauri_plugin_log::{Builder as LogBuilder, RotationStrategy, Target, TargetKind};

use crate::settings::get_settings;

pub(crate) fn site_url() -> String {
    // Dev override so the app can point at a local site (`wrangler pages dev`).
    std::env::var("TALKMATE_SITE_URL").unwrap_or_else(|_| "https://gettalkmate.com".to_string())
}

// Global atomic to store the file log level filter
// We use u8 to store the log::LevelFilter as a number
pub static FILE_LOG_LEVEL: AtomicU8 = AtomicU8::new(log::LevelFilter::Debug as u8);

/// When `true`, log records are also forwarded to the webview via the
/// `log://log` event for the debug panel's live log viewer. Gated on debug
/// mode — the live log viewer is its only consumer and only exists in debug
/// mode — so normal runs never broadcast log records (which can include file
/// paths or transcribed text) onto the frontend event bus. Synced at startup
/// and whenever debug mode is toggled (see `shortcut::change_debug_mode_setting`).
pub static WEBVIEW_LOG_STREAMING: AtomicBool = AtomicBool::new(false);

fn level_filter_from_u8(value: u8) -> log::LevelFilter {
    match value {
        0 => log::LevelFilter::Off,
        1 => log::LevelFilter::Error,
        2 => log::LevelFilter::Warn,
        3 => log::LevelFilter::Info,
        4 => log::LevelFilter::Debug,
        5 => log::LevelFilter::Trace,
        _ => log::LevelFilter::Trace,
    }
}

fn build_console_filter() -> env_filter::Filter {
    let mut builder = EnvFilterBuilder::new();

    match std::env::var("RUST_LOG") {
        Ok(spec) if !spec.trim().is_empty() => {
            if let Err(err) = builder.try_parse(&spec) {
                log::warn!(
                    "Ignoring invalid RUST_LOG value '{}': {}. Falling back to info-level console logging",
                    spec,
                    err
                );
                builder.filter_level(log::LevelFilter::Info);
            }
        }
        _ => {
            builder.filter_level(log::LevelFilter::Info);
        }
    }

    builder.build()
}

fn show_main_window(app: &AppHandle) {
    window_presentation::main(app, None);
}

fn show_window(app: &AppHandle, label: &str) {
    if let Some(main_window) = app.get_webview_window(label) {
        if let Err(e) = main_window.unminimize() {
            log::error!("Failed to unminimize webview window: {}", e);
        }
        if let Err(e) = main_window.show() {
            log::error!("Failed to show webview window: {}", e);
        }
        if let Err(e) = main_window.set_focus() {
            log::error!("Failed to focus webview window: {}", e);
        }
        if tauri::is_dev() && main_window.is_visible().unwrap_or(false) {
            log::info!("{} is visible ({label})", development::name());
        }
        #[cfg(target_os = "macos")]
        {
            if let Err(e) = app.set_activation_policy(tauri::ActivationPolicy::Regular) {
                log::error!("Failed to set activation policy to Regular: {}", e);
            }
        }
        return;
    }

    let webview_labels = app.webview_windows().keys().cloned().collect::<Vec<_>>();
    log::error!(
        "Main window not found. Webview labels: {:?}",
        webview_labels
    );
}

/// Gives the first one-word dictation of this run the speech of the latest
/// History recordings, read in the background.
fn recall_recent_speech(history: &Arc<HistoryManager>, asr: &Arc<TalkMateAsr>) {
    // Enough for 6 s of speech even from one-word dictations.
    const RECORDINGS: usize = 10;
    let (history, asr) = (history.clone(), asr.clone());
    tauri::async_runtime::spawn_blocking(move || {
        match history.transcribed_recordings(RECORDINGS) {
            Ok(paths) => asr.recall_speech(paths.iter().filter_map(|path| {
                audio_toolkit::audio::read_wav_samples(path)
                    .inspect_err(|error| log::debug!("Skipped {}: {error:#}", path.display()))
                    .ok()
            })),
            Err(error) => log::warn!("Could not read recent recordings: {error:#}"),
        }
    });
}

fn initialize_core_logic(app_handle: &AppHandle) {
    // Note: Enigo (keyboard/mouse simulation) is NOT initialized here.
    // The frontend is responsible for calling the `initialize_enigo` command
    // after onboarding completes. This avoids triggering permission dialogs
    // on macOS before the user is ready.

    app_handle.manage(commands::microphone_check::MicrophoneCheck::default());
    let recording_manager = Arc::new(
        AudioRecordingManager::new(app_handle).expect("Failed to initialize recording manager"),
    );
    #[cfg(target_os = "macos")]
    AudioRecordingManager::watch_microphone(&recording_manager);
    let history_manager =
        Arc::new(HistoryManager::new(app_handle).expect("Failed to initialize history manager"));
    let app_data_dir = app_handle
        .path()
        .app_data_dir()
        .expect("Failed to resolve app data dir");
    let talkmate_stores = Arc::new(TalkMateStores::load(&app_data_dir));
    let licensing_store = Arc::new(licensing::LicensingStore::load(&app_data_dir));
    // ServeMate runs every model. The models an earlier TalkMate
    // downloaded move to the server's folder before it starts.
    let server_home = app_data_dir.join("server");
    model_move::move_models(&app_data_dir.join("models"), &server_home.join("models"));
    let own_server = bundled_server::BundledServer::start(server_home);
    let server_link = Arc::new(talkmate_server::ServerLink::load(
        Box::new(talkmate_server::SystemKeyVault::paired_computer(
            &app_handle.config().identifier,
        )),
        Box::new({
            let own_server = Arc::clone(&own_server);
            move || own_server.connection()
        }),
        Some(paired_computer::Pairing::file(&app_data_dir)),
    ));
    server_link.on_usage(usage::recorder(history_manager.clone(), app_handle.clone()));
    let talkmate_asr = Arc::new(TalkMateAsr::new(Arc::clone(&server_link)));

    // Add managers to Tauri's managed state
    app_handle.manage(recording_manager.clone());
    app_handle.manage(history_manager.clone());
    history_manager.start_recording_cleanup();
    app_handle.manage(talkmate_stores.clone());
    typed_shortcuts::start(app_handle, talkmate_stores.voice_shortcuts());
    let notes = stores::notes::NoteStore::load(&app_data_dir);
    let missing_lists = talkmate_stores.missing_lists(&notes);
    app_handle.manage(std::sync::Mutex::new(notes));
    app_handle.manage(licensing_store);
    app_handle.manage(installation::Installation::load(&app_data_dir));
    app_handle.manage(Arc::new(cloud_prices::CloudPrices::new(&app_data_dir)));
    app_handle.manage(own_server);
    app_handle.manage(Arc::clone(&server_link));
    app_handle.manage(commands::ai_models::FoundComputers::default());
    app_handle.manage(Arc::new(network_sync::NetworkSync::open(
        &app_data_dir,
        Arc::new(network_sync::config::SystemVault::new(
            &app_handle.config().identifier,
        )),
        paired_computer::this_computer(),
        &missing_lists,
    )));
    clipboard_watch::start(app_handle);
    app_handle.manage(commands::network_sync::FoundSyncComputers::default());
    app_handle.manage(Arc::new(DictationSessionStore::default()));
    app_handle.manage(Arc::new(RecoverableDictationStore::default()));
    app_handle.manage(Arc::new(write::WriteStore::default()));
    app_handle.manage(Arc::new(model_readiness::ModelReadiness::default()));
    app_handle.manage(talkmate_asr.clone());
    recall_recent_speech(&history_manager, &talkmate_asr);
    app_handle.manage(Arc::new(
        FocusedInsertionService::new().expect("Failed to initialize focused insertion service"),
    ));
    app_handle.manage(tray::TrayState::new());

    if !tauri::is_dev() {
        background_checks::start(app_handle.clone());
        tauri::async_runtime::spawn_blocking(move || {
            // The former account key used this service name on all builds.
            let vault = network_sync::config::SystemVault::new("com.talkmate.app");
            network_sync::config::forget_legacy_sign_in(&app_data_dir, &vault);
        });
        login_entry::remove(app_handle);
    }
    // Does nothing until the user turns on Network access.
    network_sync::start(app_handle);

    // Follows the server from here on. Each change of its status has the
    // server load the models in use, and reaches the windows.
    model_readiness::start(app_handle);
    server_link.follow({
        let app = app_handle.clone();
        move || {
            model_readiness::server_changed(&app);
            commands::ai_models::show_status(&app);
        }
    });

    // Note: Shortcuts are NOT initialized here.
    // The frontend is responsible for calling the `initialize_shortcuts` command
    // after permissions are confirmed (on macOS) or after onboarding completes.
    // This matches the pattern used for Enigo initialization.

    #[cfg(unix)]
    signal_handle::setup_signal_handler(app_handle.clone());

    // Apply the persisted Dock / taskbar visibility. Promoting to Regular here
    // is the supported direction; hiding the Dock at launch is handled before
    // the event loop runs (see `apply_startup_activation_policy`) because a
    // runtime Regular → Accessory demotion is unreliable on macOS 26+.
    #[cfg(target_os = "macos")]
    {
        if settings::get_settings(app_handle).show_dock_icon {
            let _ = app_handle.set_activation_policy(tauri::ActivationPolicy::Regular);
        }
    }
    // Windows has no launch-timing quirk: the taskbar entry can be toggled at
    // runtime. Hide it when menu-bar-only mode has a tray to fall back on.
    #[cfg(target_os = "windows")]
    {
        tray::apply_dock_visibility(app_handle);
    }
    // Get the current theme to set the appropriate initial icon
    let initial_theme = tray::get_current_theme(app_handle);

    // Choose the appropriate initial icon based on theme
    let initial_icon_path =
        tray::get_icon_path(initial_theme, tray::TrayIconState::Idle, false, false);

    let mut tray_builder = TrayIconBuilder::new()
        .icon(
            Image::from_path(
                app_handle
                    .path()
                    .resolve(initial_icon_path, tauri::path::BaseDirectory::Resource)
                    .unwrap(),
            )
            .unwrap(),
        )
        .tooltip(tray::tray_tooltip())
        .icon_as_template(true);

    // Windows notification-area convention: left click opens the app, right click
    // shows the menu. Elsewhere (macOS menu bar, Linux) the menu stays on left click.
    #[cfg(target_os = "windows")]
    {
        tray_builder = tray_builder
            .show_menu_on_left_click(false)
            .on_tray_icon_event(|tray, event| {
                use tauri::tray::{MouseButton, MouseButtonState, TrayIconEvent};
                let opens_window = matches!(
                    event,
                    TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        ..
                    } | TrayIconEvent::DoubleClick {
                        button: MouseButton::Left,
                        ..
                    }
                );
                if opens_window {
                    window_presentation::raise_current(tray.app_handle());
                }
            });
    }
    #[cfg(not(target_os = "windows"))]
    {
        tray_builder = tray_builder.show_menu_on_left_click(true);
    }

    let tray = tray_builder
        .on_menu_event(|app, event| match event.id.as_ref() {
            // The brand header just opens the app.
            "version" => {
                show_main_window(app);
            }
            // Nav rows mirror the sidebar: open the window and navigate to the
            // matching section. IDs equal the frontend SidebarSection keys,
            // except "settings", which opens the Settings modal.
            id @ ("home" | "vocabulary" | "shortcuts" | "settings") => {
                window_presentation::main(app, Some(id.into()));
            }
            "setup_assistant" | "permission_warning" => {
                window_presentation::setup(app);
            }
            "secure_input_warning" => {
                // Full explanation lives in the settings-window banner
                show_main_window(app);
            }
            "pause_toggle" => pause::toggle_in_background(app),
            "write_for_me" => write::listen_in_background(app),
            "check_updates" => {
                // By hand it works with automatic updates off too.
                show_main_window(app);
                let _ = app.emit("check-for-updates", ());
            }
            "cancel" => {
                use crate::utils::cancel_current_operation;

                // Use centralized cancellation that handles all operations
                cancel_current_operation(app);
            }
            "quit" => {
                app.exit(0);
            }
            _ => {}
        })
        .build(app_handle)
        .unwrap();
    app_handle.manage(tray);

    // Initialize tray menu with idle state
    tray::update_tray_menu(app_handle);

    // Apply show_tray_icon setting
    let settings = settings::get_settings(app_handle);
    if !settings.show_tray_icon {
        tray::set_tray_visibility(app_handle, false);
    }

    // Refresh tray menu when model state changes
    let app_handle_for_listener = app_handle.clone();
    app_handle.listen("model-state-changed", move |_| {
        tray::update_tray_menu(&app_handle_for_listener);
    });

    // Apply the autostart preference (SMAppService login item on macOS 13+,
    // tauri-plugin-autostart elsewhere)
    autostart::apply_autostart(app_handle, settings.autostart_enabled);

    // After an update on Windows, delete the version folders it replaced.
    if !tauri::is_dev() {
        staged_update::remove_outdated_versions();
    }

    // Create the recording overlay window (hidden until parked after launch on
    // macOS and Windows)
    utils::create_recording_overlay(app_handle);
    // After the overlay: on Linux it decides whether there is a layer shell.
    overlay::create_bar_toast(app_handle);
}

#[tauri::command]
#[specta::specta]
fn show_main_window_command(app: AppHandle) -> Result<(), String> {
    show_main_window(&app);
    Ok(())
}

/// Choose the macOS activation policy the process *launches* with.
///
/// Must run between `build()` and `run()`: that is the only point where
/// `App::set_activation_policy` sets the initial policy, which the system then
/// applies directly at launch. Calling the `AppHandle` variant from `setup`
/// (which runs after launch) is instead a runtime Regular → Accessory demotion
/// of an already-activated app — the transition Apple documents as unreliable,
/// which can leave a Dock icon behind on macOS 26+.
///
/// The app launches without a Dock icon only when the user chose menu-bar-only
/// mode (`show_dock_icon` off) AND it will start hidden (onboarding done or
/// `--start-hidden`) AND a tray icon is available. Otherwise the Dock icon
/// stays as a way back into the app. Headless one-shot runs are left alone.
#[cfg(target_os = "macos")]
fn apply_startup_activation_policy(app: &mut tauri::App, headless_mode: bool) {
    if headless_mode {
        return;
    }
    let settings = settings::get_settings(app.handle());
    let cli_args = app.state::<CliArgs>().inner().clone();
    let will_hide = settings.onboarding_completed || cli_args.start_hidden;
    let tray_available = settings.show_tray_icon && !cli_args.no_tray;
    if !settings.show_dock_icon && will_hide && tray_available {
        log::info!("Menu-bar-only mode starting hidden: launching as Accessory (no Dock icon)");
        app.set_activation_policy(tauri::ActivationPolicy::Accessory);
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run(cli_args: CliArgs) {
    // Pin glibc's dynamic mmap threshold before the first large allocation,
    // so per-dictation transient buffers are returned to the OS on free
    // instead of accumulating in malloc arenas. No-op off Linux/glibc.
    memory::init_allocator();

    // Parse console logging directives from RUST_LOG, falling back to info-level logging
    // when the variable is unset
    let console_filter = build_console_filter();

    let specta_builder = Builder::<tauri::Wry>::new()
        .commands(collect_commands![
            shortcut::change_binding,
            shortcut::reset_binding,
            shortcut::set_shortcut,
            shortcut::clear_shortcut,
            shortcut::reset_shortcuts,
            shortcut::change_recording_retention_setting,
            shortcut::change_audio_feedback_setting,
            shortcut::change_audio_feedback_volume_setting,
            shortcut::change_sound_theme_setting,
            shortcut::change_theme_setting,
            shortcut::change_autostart_setting,
            shortcut::change_keep_running_on_close_setting,
            shortcut::change_overlay_position_setting,
            shortcut::change_overlay_style_setting,
            shortcut::change_dictation_indicator_setting,
            shortcut::change_live_transcription_setting,
            shortcut::change_show_talkmate_bar_setting,
            shortcut::change_end_with_full_stop_setting,
            shortcut::change_typed_shortcuts_setting,
            shortcut::change_spoken_formatting_setting,
            shortcut::change_learn_vocabulary_setting,
            shortcut::change_screen_vocabulary_setting,
            shortcut::change_screenshot_recognition_setting,
            shortcut::change_stop_phrase_enabled_setting,
            shortcut::change_stop_phrase_setting,
            shortcut::change_debug_mode_setting,
            shortcut::change_extra_recording_buffer_setting,
            shortcut::change_paste_delay_ms_setting,
            shortcut::change_paste_delay_after_ms_setting,
            shortcut::change_reliable_paste_setting,
            shortcut::change_paste_method_setting,
            shortcut::get_available_typing_tools,
            shortcut::change_typing_tool_setting,
            shortcut::change_clipboard_handling_setting,
            shortcut::change_auto_submit_setting,
            shortcut::change_auto_submit_key_setting,
            shortcut::change_dictation_sound_setting,
            shortcut::change_vad_enabled_setting,
            shortcut::change_app_language_setting,
            shortcut::change_update_checks_setting,
            shortcut::change_preview_code_setting,
            shortcut::change_show_whats_new_on_update_setting,
            shortcut::change_whats_new_last_seen_version_setting,
            shortcut::change_update_setup_seen_version_setting,
            shortcut::change_keyboard_implementation_setting,
            shortcut::get_keyboard_implementation,
            shortcut::change_show_tray_icon_setting,
            shortcut::change_show_dock_icon_setting,
            shortcut::handy_keys::start_handy_keys_recording,
            shortcut::handy_keys::stop_handy_keys_recording,
            secure_input::get_secure_input_status,
            pause::get_paused,
            pause::set_paused,
            show_main_window_command,
            window_presentation::get_window_presentation,
            window_presentation::complete_window_startup,
            window_presentation::open_setup_assistant,
            window_presentation::window_content_ready,
            window_presentation::finish_setup_window,
            commands::cancel_operation,
            commands::finish_operation,
            commands::arm_copy_fallback_shortcuts,
            write::get_write_card,
            write::arm_write_shortcuts,
            write::write_accept,
            write::write_edit_request,
            write::write_open_settings,
            write::get_write_editor,
            write::write_submit,
            write::write_speak_instead,
            write::write_type_instead,
            write::write_editor_close,
            write::write_editor_text,
            write::change_write_screen_text_setting,
            commands::perform_alignment_haptic,
            commands::set_modal_hover_rect,
            commands::get_overlay_state,
            commands::reveal_overlay,
            commands::set_bar_layout,
            commands::set_bar_toast_shown,
            commands::toggle_transcription,
            commands::open_new_voice_shortcut,
            commands::dismiss_overlay_presentation,
            commands::arm_failure_toast_shortcut,
            staged_update::stage_update,
            staged_update::discard_update,
            staged_update::restart_to_update,
            commands::get_system_theme,
            commands::get_app_settings,
            commands::set_log_level,
            commands::initialize_enigo,
            commands::initialize_shortcuts,
            commands::stores::get_personal_vocabulary,
            commands::stores::add_personal_vocabulary,
            commands::stores::update_personal_vocabulary,
            commands::stores::remove_personal_vocabulary,
            commands::stores::undo_vocabulary_learning,
            commands::stores::undo_learned_misspelling,
            commands::stores::accept_vocabulary_suggestion,
            commands::stores::record_vocabulary_suggestion_outcome,
            commands::stores::get_clipboard_entries,
            commands::stores::insert_clipboard_entry,
            commands::stores::delete_clipboard_entry,
            commands::stores::get_voice_shortcuts,
            commands::stores::insert_voice_shortcut,
            commands::stores::add_voice_shortcut,
            commands::stores::update_voice_shortcut,
            commands::stores::remove_voice_shortcut,
            commands::notes::get_notes,
            commands::notes::create_note,
            commands::notes::save_dictation_to_notes,
            commands::notes::get_note_screenshots,
            commands::notes::update_note,
            commands::notes::delete_note,
            commands::notes::get_note_versions,
            commands::notes::restore_note_version,
            commands::readiness::get_dictation_readiness,
            commands::readiness::retry_dictation_models,
            commands::readiness::complete_talkmate_onboarding,
            commands::ai_models::get_ai_models,
            commands::ai_models::get_unavailable_computer,
            commands::ai_models::change_ai_models_settings,
            commands::ai_models::download_ai_model,
            commands::ai_models::remove_ai_model,
            commands::ai_models::prepare_speech_model,
            commands::ai_models::check_ai_plans,
            commands::ai_models::install_ai_plan,
            commands::ai_models::sign_in_chatgpt,
            commands::ai_models::codex_account,
            commands::ai_models::change_cloud_speech,
            commands::ai_models::save_api_key,
            commands::ai_models::sign_out_chatgpt,
            commands::ai_models::sign_in_ai_plan,
            commands::ai_models::finish_ai_plan_sign_in,
            commands::ai_models::sign_out_antigravity,
            commands::ai_models::sign_out_claude_code,
            commands::ai_models::create_pairing_code,
            commands::ai_models::cancel_pairing_code,
            commands::ai_models::disconnect_device,
            commands::ai_models::find_computers,
            commands::ai_models::connect_to_computer,
            commands::ai_models::disconnect_from_computer,
            commands::ai_models::open_ai_models_page,
            commands::audio::get_windows_microphone_permission_status,
            commands::audio::open_microphone_privacy_settings,
            commands::audio::get_available_microphones,
            commands::audio::set_selected_microphone,
            commands::audio::get_selected_microphone,
            commands::audio::get_available_output_devices,
            commands::audio::set_selected_output_device,
            commands::audio::get_selected_output_device,
            commands::audio::set_clamshell_microphone,
            commands::audio::get_clamshell_microphone,
            commands::audio::is_recording,
            commands::microphone_check::get_microphone_check_input,
            commands::microphone_check::start_microphone_check,
            commands::microphone_check::stop_microphone_check,
            commands::audio::get_microphone_channels,
            commands::audio::set_selected_channel,
            commands::licensing::get_licensing_status,
            commands::licensing::activate_licence,
            commands::network_sync::get_network_sync,
            commands::network_sync::set_network_access,
            commands::network_sync::set_network_sync_kind,
            commands::network_sync::create_sync_code,
            commands::network_sync::copy_sync_code,
            commands::network_sync::cancel_sync_code,
            commands::network_sync::find_sync_computers,
            commands::network_sync::pair_sync_computer,
            commands::network_sync::remove_sync_device,
            commands::network_sync::sync_devices_now,
            commands::dictation::retry_failed_dictation,
            commands::dictation::dismiss_failed_dictation,
            commands::dictation::set_onboarding_practice,
            commands::history::get_history_entries,
            commands::history::get_dictation_stats,
            usage::get_cloud_usage,
            cloud_prices::get_cloud_prices,
            commands::history::search_history_entries,
            commands::history::delete_history_entry,
            commands::history::retry_history_transcription,
            commands::history::insert_history_entry,
            commands::history::copy_screenshot,
            commands::history::drag_screenshots,
            helpers::clamshell::is_laptop,
        ])
        .events(collect_events![
            managers::history::HistoryUpdatePayload,
            server_status::AiModelsStatus,
            network_sync::NetworkSyncStatus,
        ]);

    // Opening a worktree preview must not overwrite the developer's source.
    #[cfg(debug_assertions)]
    if std::env::var_os("TALKMATE_DEV_PORT").is_none() {
        specta_builder
            .export(
                Typescript::default().bigint(BigIntExportBehavior::Number),
                "../src/bindings.ts",
            )
            .expect("Failed to export typescript bindings");
    }

    let invoke_handler = specta_builder.invoke_handler();
    #[cfg(any(target_os = "macos", windows))]
    let invoke_handler = {
        let draw_handler: fn(tauri::ipc::Invoke<tauri::Wry>) -> bool =
            tauri::generate_handler![draw::draw_control, draw::draw_stroke, draw::draw_copy];
        move |invoke: tauri::ipc::Invoke<tauri::Wry>| {
            if invoke.message.command().starts_with("draw_") {
                draw_handler(invoke)
            } else {
                invoke_handler(invoke)
            }
        }
    };

    // --asr-status must run as its own instance (see the single-instance note
    // below), not forward to an already-running app.
    let headless_mode = cli_args.asr_status;

    #[allow(unused_mut)]
    let mut builder = tauri::Builder::default()
        .device_event_filter(tauri::DeviceEventFilter::Always)
        .plugin(tauri_plugin_dialog::init())
        .plugin(
            LogBuilder::new()
                .level(log::LevelFilter::Trace) // Set to most verbose level globally
                // Enigo logs typed text and individual characters, including on
                // some error paths. Our input adapter reports failures instead.
                .level_for("enigo", log::LevelFilter::Off)
                .max_file_size(500_000)
                .rotation_strategy(RotationStrategy::KeepOne)
                .clear_targets()
                .targets([
                    // Console output respects RUST_LOG. Under --asr-status stdout
                    // carries only the result, so console logs go to stderr to keep
                    // stdout clean for CI parsing.
                    Target::new(if headless_mode {
                        TargetKind::Stderr
                    } else {
                        TargetKind::Stdout
                    })
                    .filter({
                        let console_filter = console_filter.clone();
                        move |metadata| console_filter.enabled(metadata)
                    }),
                    // File logs respect the user's settings (stored in FILE_LOG_LEVEL atomic)
                    Target::new(TargetKind::LogDir {
                        file_name: Some("talkmate".into()),
                    })
                    .filter(|metadata| {
                        let file_level = FILE_LOG_LEVEL.load(Ordering::Relaxed);
                        metadata.level() <= level_filter_from_u8(file_level)
                    }),
                    // Stream logs to the webview (via the `log://log` event) so the
                    // debug panel's live log viewer can show them in real time. Only
                    // active while debug mode is on (its sole consumer), and shares the
                    // file log level so the "Log Level" setting controls verbosity.
                    Target::new(TargetKind::Webview).filter(|metadata| {
                        WEBVIEW_LOG_STREAMING.load(Ordering::Relaxed)
                            && metadata.level()
                                <= level_filter_from_u8(FILE_LOG_LEVEL.load(Ordering::Relaxed))
                    }),
                ])
                .build(),
        );

    #[cfg(target_os = "macos")]
    {
        builder = builder.plugin(tauri_nspanel::init());
    }

    // Single-instance forwards CLI args to an already-running TalkMate and
    // exits. That would make --asr-status a silent no-op whenever the app is
    // already open, so skip it and run a standalone instance instead.
    if !headless_mode {
        builder = builder.plugin(tauri_plugin_single_instance::init(|app, args, _cwd| {
            if args.iter().any(|a| a == "--toggle-transcription") {
                signal_handle::send_transcription_input(app, "transcribe", "CLI");
            } else if args.iter().any(|a| a == "--cancel") {
                crate::utils::cancel_current_operation(app);
            } else {
                // A second process was launched without remote-control flags
                // (e.g. the binary run from a shell). On macOS, relaunching the
                // bundle from Spotlight/Finder/Dock does not start a process —
                // it arrives as RunEvent::Reopen below — but treat this the
                // same way: raise the window and recreate a possibly vanished
                // tray icon.
                #[cfg(target_os = "macos")]
                tray::recreate_tray_icon(app);
                window_presentation::raise_current(app);
            }
        }));
    }

    if !tauri::is_dev() {
        builder = builder.plugin(tauri_plugin_updater::Builder::new().build());
    }
    #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
    let mut app = builder
        .register_asynchronous_uri_scheme_protocol(
            "talkmate-media",
            managers::history::media::serve,
        )
        .plugin(tauri_plugin_process::init())
        .plugin(tauri_plugin_os::init())
        .plugin(tauri_plugin_clipboard_manager::init())
        .plugin(tauri_plugin_macos_permissions::init())
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_store::Builder::default().build())
        .manage(settings::SettingsStore::default())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        // Remembers the main window's size, position and maximized state
        // between launches. Other windows keep their fixed frames, and
        // window_presentation alone decides when a window is shown.
        .plugin(
            tauri_plugin_window_state::Builder::new()
                .with_state_flags(
                    tauri_plugin_window_state::StateFlags::SIZE
                        | tauri_plugin_window_state::StateFlags::POSITION
                        | tauri_plugin_window_state::StateFlags::MAXIMIZED,
                )
                .with_filter(|label| label == "main")
                .build(),
        )
        // A launch at login stays in the tray; any other launch shows the
        // window (window_presentation::complete_window_startup). macOS 13+
        // registers a login item instead, which cannot carry arguments.
        .plugin(tauri_plugin_autostart::init(
            MacosLauncher::LaunchAgent,
            Some(vec!["--start-hidden"]),
        ))
        .manage(cli_args.clone())
        .manage(window_presentation::PresentationState::default())
        .setup(move |app| {
            specta_builder.mount_events(app);

            // --asr-status: check the app's own native speech code and exit.
            // This is the packaged-binary smoke test. It loads the voice
            // activity detector, the one model the app runs itself, so a
            // broken transcribe.cpp link or a missing processor module fails
            // here rather than at first dictation. ServeMate, which
            // runs every other model, has its own check. Deliberately skips
            // the window, tray, overlay, audio recorder and autostart.
            if headless_mode {
                let app_handle = app.handle().clone();
                std::thread::spawn(move || {
                    let detector = app_handle
                        .path()
                        .resolve(
                            "resources/models/silero-vad-v6.2-F32.gguf",
                            tauri::path::BaseDirectory::Resource,
                        )
                        .map_err(|error| anyhow::anyhow!("{error}"))
                        .and_then(|model| {
                            audio_toolkit::SileroVad::new(model, audio_toolkit::vad::VAD_THRESHOLD)
                        });
                    let code = match detector {
                        Ok(_) => {
                            println!("voice activity detector: ready");
                            0
                        }
                        Err(error) => {
                            eprintln!("voice activity detector unavailable: {error:#}");
                            1
                        }
                    };
                    // process::exit (not app.exit, which exits 0 regardless) so the
                    // code reaches the shell for CI gating. Flush first, since
                    // process::exit runs no destructors.
                    use std::io::Write;
                    let _ = std::io::stdout().flush();
                    let _ = std::io::stderr().flush();
                    std::process::exit(code);
                });
                return Ok(());
            }

            // Create the main window programmatically to set platform chrome.
            // This size and place apply to the first launch only: after that
            // the window-state plugin reopens the window as the user left it.
            let default_size = window_presentation::default_size(app.handle());
            #[cfg_attr(target_os = "linux", allow(unused_mut))]
            let mut win_builder =
                tauri::WebviewWindowBuilder::new(app, "main", tauri::WebviewUrl::App("/".into()))
                    .title(development::name())
                    .inner_size(default_size.width, default_size.height)
                    .min_inner_size(900.0, 600.0)
                    .resizable(true)
                    .maximizable(true)
                    .center()
                    .visible(false);

            // Match the native app's chrome: content extends into a transparent
            // title bar, with only the traffic lights overlaid on the canvas.
            #[cfg(target_os = "macos")]
            {
                win_builder = win_builder
                    .title_bar_style(tauri::TitleBarStyle::Overlay)
                    .hidden_title(true);
            }

            // Windows: no native title bar; WindowControls.tsx draws ours so the
            // canvas runs to the top edge. The shadow keeps the resize border.
            #[cfg(target_os = "windows")]
            {
                win_builder = win_builder.decorations(false).shadow(true);
            }

            win_builder.build()?;

            let mut settings = get_settings(app.handle());

            // Apply the persisted appearance theme to the native title bar before
            // the window is shown, so it matches the in-app palette without a flash
            // of the wrong theme. See `apply_window_theme` for what this does per
            // platform.
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            shortcut::apply_window_theme(app.handle(), settings.theme);

            // CLI --debug flag overrides debug_mode and log level (runtime-only, not persisted)
            if cli_args.debug {
                settings.debug_mode = true;
                settings.log_level = settings::LogLevel::Trace;
            }

            let tauri_log_level: tauri_plugin_log::LogLevel = settings.log_level.into();
            let file_log_level: log::Level = tauri_log_level.into();
            // Store the file log level in the atomic for the filter to use
            FILE_LOG_LEVEL.store(file_log_level.to_level_filter() as u8, Ordering::Relaxed);
            // Only forward logs to the webview while debug mode is on (the live log
            // viewer is the sole consumer and only exists in debug mode). This also
            // honors the runtime `--debug` override applied to `settings` above.
            WEBVIEW_LOG_STREAMING.store(settings.debug_mode, Ordering::Relaxed);
            let app_handle = app.handle().clone();
            app.manage(TranscriptionCoordinator::new(app_handle.clone()));

            initialize_core_logic(&app_handle);
            development::start(&app_handle);
            #[cfg(any(target_os = "macos", windows))]
            draw::install(&app_handle);

            // Secure Input monitor (macOS): detects stuck secure input that
            // silently blocks keyed shortcuts, warns the user, and activates
            // the Carbon fallback.
            secure_input::init(&app_handle);

            // Populate the overlay-enabled cache from initial settings so the
            // audio path (overlay::emit_levels, called ~24 Hz during recording)
            // can do a single atomic load instead of reading the Tauri store.
            // Kept in sync by shortcut::change_overlay_style_setting.
            overlay::update_overlay_enabled_cache(
                settings.overlay_style != settings::OverlayStyle::None,
            );

            // Hide tray icon if --no-tray was passed
            if cli_args.no_tray {
                tray::set_tray_visibility(&app_handle, false);
            }

            // The frontend applies launch visibility once the home screen or
            // Setup Assistant is ready, including setup's fonts.

            Ok(())
        })
        .on_window_event(|window, event| match event {
            tauri::WindowEvent::CloseRequested { api, .. } => {
                api.prevent_close();
                if window.label() == "main"
                    && !get_settings(window.app_handle()).keep_running_on_close
                {
                    // Use the same exit path as Quit so pending history saves finish.
                    window.app_handle().exit(0);
                    return;
                }
                if window.label() == "recording_overlay" {
                    overlay::hide_recording_overlay(window.app_handle());
                    return;
                }
                if window.label() == "main" {
                    // What the window offered goes with it, as an Undo.
                    let _ = window.app_handle().emit("main-window-hidden", ());
                }
                let _res = window.hide();
                window_presentation::close(window.app_handle(), window.label());

                #[cfg(target_os = "macos")]
                {
                    // Menu-bar-only mode: the Dock shows while the settings
                    // window is open and hides with it, so the app lives in
                    // the menu bar. With the Dock icon on (default) the Dock
                    // stays put when the window closes.
                    let settings = get_settings(window.app_handle());
                    let tray_visible =
                        settings.show_tray_icon && !window.app_handle().state::<CliArgs>().no_tray;
                    if !settings.show_dock_icon && tray_visible {
                        // Tray is available: hide the dock icon, app lives in the tray
                        let res = window
                            .app_handle()
                            .set_activation_policy(tauri::ActivationPolicy::Accessory);
                        if let Err(e) = res {
                            log::error!("Failed to set activation policy: {}", e);
                        }
                    }
                    // No tray: keep the dock icon visible so the user can reopen
                }
            }
            tauri::WindowEvent::ThemeChanged(theme) => {
                log::info!("Theme changed to: {:?}", theme);
                // Re-apply the current tray state with the new theme's icon set
                utils::refresh_tray_icon(window.app_handle());
            }
            // Returning to the app is the moment permission may have just been
            // granted in System Settings; re-sync so the macOS Accessibility
            // nudge clears (the menu only rebuilds if the state actually changed).
            tauri::WindowEvent::Focused(true) => {
                if matches!(window.label(), "main" | "setup") {
                    development::select(window.app_handle());
                }
                tray::update_tray_menu(window.app_handle());
            }
            _ => {}
        })
        .invoke_handler(invoke_handler)
        .build(desktop_context())
        .expect("error while building tauri application");
    #[cfg(target_os = "macos")]
    apply_startup_activation_policy(&mut app, headless_mode);
    app.run(|app, event| match &event {
        tauri::RunEvent::ExitRequested { api, code, .. } => {
            if let Some(history) = app.try_state::<Arc<HistoryManager>>() {
                if history.has_pending_saves() {
                    api.prevent_exit();
                    // The app stays a moment for the save: the deletes that
                    // wait for their Undo are taken back, as for a window
                    // that closed. A quit is not the end of Undo's time.
                    let _ = app.emit("main-window-hidden", ());
                    history.drain_on_exit(app.clone(), code.unwrap_or(0));
                }
            }
        }
        tauri::RunEvent::Ready => overlay::park_overlay_after_launch(app),
        tauri::RunEvent::Exit => {
            #[cfg(any(target_os = "macos", windows))]
            draw::shutdown(app);
            if let Some(audio) = app.try_state::<Arc<AudioRecordingManager>>() {
                audio.shutdown_playback();
            }
            if let Some(server) = app.try_state::<Arc<bundled_server::BundledServer>>() {
                server.release();
            }
            if tauri::is_dev() {
                return;
            }
            staged_update::install_on_quit(app, || {
                if let Some(history) = app.try_state::<Arc<HistoryManager>>() {
                    history.wait_for_saves(std::time::Duration::from_secs(5));
                }
            });
            staged_update::launch_staged_update();
        }
        #[cfg(target_os = "macos")]
        tauri::RunEvent::Reopen { .. } => {
            // Reopening a hidden app may be the user's only way to recover a
            // missing tray icon. A visible window only needs focus.
            let window_visible = ["main", "setup"].iter().any(|label| {
                app.get_webview_window(label)
                    .and_then(|window| window.is_visible().ok())
                    .unwrap_or(false)
            });
            if !window_visible {
                tray::recreate_tray_icon(app);
            }
            window_presentation::raise_current(app);
        }
        tauri::RunEvent::WindowEvent {
            label,
            event: tauri::WindowEvent::Destroyed,
            ..
        } => window_presentation::window_destroyed(app, &label),
        _ => {}
    });
}

fn desktop_context() -> tauri::Context<tauri::Wry> {
    let mut context = tauri::generate_context!();
    development::configure(&mut context);
    context
}

#[test]
fn desktop_window_permissions() {
    // Check the permissions Tauri actually resolved, including shared grants.
    let mut context = desktop_context();
    assert!(!context.config().app.security.asset_protocol.enable);
    let acl = context.runtime_authority_mut();
    let allows = |window, command| {
        acl.resolve_access(command, window, window, &tauri::ipc::Origin::Local)
            .is_some()
    };
    for (window, needed) in [
        ("main", "copy_screenshot"),
        ("setup", "set_onboarding_practice"),
        ("recording_overlay", "toggle_transcription"),
        ("write_editor", "write_submit"),
        ("bar_toast", "set_bar_toast_shown"),
        ("draw-screen-0", "draw_stroke"),
        ("draw-tray", "draw_control"),
    ] {
        assert!(allows(window, needed), "{window} needs {needed}");
        assert!(allows(window, "plugin:event|listen"));
        for command in [
            "plugin:fs|read_file",
            "plugin:fs|read_text_file",
            "plugin:store|load",
            "plugin:opener|open_path",
            "plugin:image|from_path",
            "change_external_script_path_setting",
        ] {
            assert!(!allows(window, command), "{window} allowed {command}");
        }
        assert_eq!(allows(window, "get_notes"), window == "main");
        assert_eq!(allows(window, "copy_sync_code"), window == "main");
        assert_eq!(
            allows(window, "drag_screenshots"),
            matches!(window, "main" | "recording_overlay")
        );
    }
}
