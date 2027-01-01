use crate::cleanup::{CleanupModel, CleanupStyle};
use log::{debug, warn};
use serde::de::{self, Visitor};
use serde::{Deserialize, Deserializer, Serialize};
use specta::Type;
use std::collections::{hash_map::Entry, HashMap};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use tauri::{AppHandle, Manager};
use tauri_plugin_store::{Store, StoreExt};

#[derive(Serialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Trace,
    Debug,
    Info,
    Warn,
    Error,
}

// Custom deserializer to handle both old numeric format (1-5) and new string format ("trace", "debug", etc.)
impl<'de> Deserialize<'de> for LogLevel {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        struct LogLevelVisitor;

        impl<'de> Visitor<'de> for LogLevelVisitor {
            type Value = LogLevel;

            fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
                formatter.write_str("a string or integer representing log level")
            }

            fn visit_str<E: de::Error>(self, value: &str) -> Result<LogLevel, E> {
                match value.to_lowercase().as_str() {
                    "trace" => Ok(LogLevel::Trace),
                    "debug" => Ok(LogLevel::Debug),
                    "info" => Ok(LogLevel::Info),
                    "warn" => Ok(LogLevel::Warn),
                    "error" => Ok(LogLevel::Error),
                    _ => Err(E::unknown_variant(
                        value,
                        &["trace", "debug", "info", "warn", "error"],
                    )),
                }
            }

            fn visit_u64<E: de::Error>(self, value: u64) -> Result<LogLevel, E> {
                match value {
                    1 => Ok(LogLevel::Trace),
                    2 => Ok(LogLevel::Debug),
                    3 => Ok(LogLevel::Info),
                    4 => Ok(LogLevel::Warn),
                    5 => Ok(LogLevel::Error),
                    _ => Err(E::invalid_value(de::Unexpected::Unsigned(value), &"1-5")),
                }
            }
        }

        deserializer.deserialize_any(LogLevelVisitor)
    }
}

impl From<LogLevel> for tauri_plugin_log::LogLevel {
    fn from(level: LogLevel) -> Self {
        match level {
            LogLevel::Trace => tauri_plugin_log::LogLevel::Trace,
            LogLevel::Debug => tauri_plugin_log::LogLevel::Debug,
            LogLevel::Info => tauri_plugin_log::LogLevel::Info,
            LogLevel::Warn => tauri_plugin_log::LogLevel::Warn,
            LogLevel::Error => tauri_plugin_log::LogLevel::Error,
        }
    }
}

/// One registered shortcut. An empty `current_binding` is an unset slot (see
/// [`PUSH_TO_TALK_SLOTS`]): it is kept in the store but never registered.
#[derive(Serialize, Deserialize, Debug, Clone, Type)]
pub struct ShortcutBinding {
    pub id: String,
    pub name: String,
    pub description: String,
    pub default_binding: String,
    pub current_binding: String,
    /// Fires on a double-tap of a single modifier instead of a press. Only
    /// Hands-free slots use it.
    #[serde(default)]
    pub double_tap: bool,
}

impl ShortcutBinding {
    pub fn is_set(&self) -> bool {
        !self.current_binding.trim().is_empty()
    }

    /// W is a command within dictation. Never install it as an idle shortcut.
    pub fn is_write_switch(&self) -> bool {
        action_of(&self.id) == WRITE_ID && self.current_binding.trim().eq_ignore_ascii_case("w")
    }
}

/// Dictation shortcut slots. Push to talk records while held; Hands-free
/// starts on one press and stops on the next. Each action has up to three
/// shortcuts; unused slots stay in the store with an empty binding.
pub const PUSH_TO_TALK_SLOTS: [&str; 3] = ["push_to_talk", "push_to_talk_2", "push_to_talk_3"];
pub const HANDS_FREE_SLOTS: [&str; 3] = ["hands_free", "hands_free_2", "hands_free_3"];
pub const PASTE_DICTATION_ID: &str = "paste_last_dictation";
pub const PASTE_CLIPBOARD_ID: &str = "paste_last_clipboard";
pub const TOGGLE_BAR_ID: &str = "toggle_talkmate_bar";
/// Ends the current dictation, pastes it and presses the send key.
pub const PASTE_AND_SEND_ID: &str = "paste_and_send";
/// Draw: held while dictating, the pointer marks the screen. It is never
/// registered: Draw's own listener watches for it, only while recording.
/// macOS and Windows only.
pub const DRAW_ID: &str = "draw";
/// W turns a spoken dictation into a request. Other user-chosen shortcuts
/// can still start Write for me directly.
pub const WRITE_ID: &str = "write_for_me";
/// Linux keeps the existing opt-in global shortcut. As with Cancel, avoid
/// changing system registrations mid-recording there.
pub const ON_DEMAND_SEND: bool = !cfg!(target_os = "linux");

/// Copy Fallback Modal shortcuts, live only while the modal shows. They live
/// in [`AppSettings::modal_bindings`], not `bindings`.
pub const COPY_FALLBACK_COPY_ID: &str = "copy_fallback";
pub const COPY_FALLBACK_SAVE_ID: &str = "copy_fallback_save";
pub const COPY_FALLBACK_CLOSE_ID: &str = "copy_fallback_close";

/// Actions other than dictation that also take up to three shortcuts: the
/// action's own id, then `<id>_2` and `<id>_3`. Extra slots start unset.
pub const MULTI_SLOT_ACTIONS: [&str; 10] = [
    DRAW_ID,
    WRITE_ID,
    TOGGLE_BAR_ID,
    CANCEL_ID,
    PASTE_AND_SEND_ID,
    PASTE_DICTATION_ID,
    PASTE_CLIPBOARD_ID,
    COPY_FALLBACK_COPY_ID,
    COPY_FALLBACK_SAVE_ID,
    COPY_FALLBACK_CLOSE_ID,
];
pub const CANCEL_ID: &str = "cancel";

/// The three slot ids of an action, first slot first.
pub fn slots_of(action: &str) -> [String; 3] {
    [
        action.to_string(),
        format!("{action}_2"),
        format!("{action}_3"),
    ]
}

/// The action a shortcut slot belongs to: `cancel_2` is Cancel. Dictation
/// slots keep their own ids, as each one is a separate gesture.
pub fn action_of(id: &str) -> &str {
    if let Some(base) = id.strip_suffix("_2").or_else(|| id.strip_suffix("_3")) {
        if MULTI_SLOT_ACTIONS.contains(&base) {
            return base;
        }
    }
    id
}

/// Paste and send is active only while recording. Cancel stays active through
/// insertion, and the Copy Fallback Modal shortcuts only while it shows.
pub fn is_dynamic_binding(id: &str) -> bool {
    let id = action_of(id);
    if id == PASTE_AND_SEND_ID {
        return ON_DEMAND_SEND;
    }
    if id == DRAW_ID {
        return true;
    }
    matches!(
        id,
        "cancel" | COPY_FALLBACK_COPY_ID | COPY_FALLBACK_SAVE_ID | COPY_FALLBACK_CLOSE_ID
    )
}

pub fn is_hands_free_slot(id: &str) -> bool {
    HANDS_FREE_SLOTS.contains(&id)
}

pub fn is_dictation_slot(id: &str) -> bool {
    PUSH_TO_TALK_SLOTS.contains(&id) || is_hands_free_slot(id)
}

impl AppSettings {
    /// The bar can be brought back while hidden, but not when the whole
    /// overlay is disabled and its controls are unavailable in Settings.
    pub fn is_idle_binding(&self, id: &str) -> bool {
        !is_dynamic_binding(id)
            && (action_of(id) != TOGGLE_BAR_ID || self.overlay_style != OverlayStyle::None)
    }

    /// A shortcut by id, from `bindings` or `modal_bindings`.
    pub fn shortcut(&self, id: &str) -> Option<&ShortcutBinding> {
        self.bindings
            .get(id)
            .or_else(|| self.modal_bindings.get(id))
    }

    pub fn shortcut_mut(&mut self, id: &str) -> Option<&mut ShortcutBinding> {
        match self.bindings.get_mut(id) {
            Some(binding) => Some(binding),
            None => self.modal_bindings.get_mut(id),
        }
    }

    /// Every shortcut, from both maps.
    pub fn shortcuts(&self) -> impl Iterator<Item = (&String, &ShortcutBinding)> {
        self.bindings.iter().chain(self.modal_bindings.iter())
    }
}

/// The screen edge the TalkMate Bar rests against.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "lowercase")]
pub enum OverlayPosition {
    Top,
    Left,
    Right,
    // `none` is retired: overlay visibility is owned by `OverlayStyle` now. The
    // alias keeps legacy stores (`"overlay_position": "none"`) deserializing
    // instead of failing the whole load; the one-time overlay migration reads the
    // raw stored string to recover the old "hidden" intent as `OverlayStyle::None`.
    #[serde(alias = "none")]
    Bottom,
}

/// Whether the recording overlay shows: `None` hides it entirely; `Minimal` and
/// `Live` both show the Dictation Capsule. Its look and the live transcript
/// are separate settings (`dictation_indicator`, `live_transcription`).
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "lowercase")]
pub enum OverlayStyle {
    None,
    Minimal,
    Live,
}

/// What the Dictation Capsule shows while dictating: the Voice Ring (still
/// `orb` in saved settings), or the waveform pill.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, Default, PartialEq, Eq, Type)]
#[serde(rename_all = "lowercase")]
pub enum DictationIndicator {
    #[default]
    Orb,
    Capsule,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "snake_case")]
pub enum PasteMethod {
    CtrlV,
    Direct,
    None,
    ShiftInsert,
    CtrlShiftV,
    ExternalScript,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum ClipboardHandling {
    #[default]
    DontModify,
    CopyToClipboard,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum AutoSubmitKey {
    #[default]
    Enter,
    CtrlEnter,
    CmdEnter,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "snake_case")]
pub enum KeyboardImplementation {
    Tauri,
    HandyKeys,
}

impl Default for KeyboardImplementation {
    fn default() -> Self {
        KeyboardImplementation::HandyKeys
    }
}

/// The one hotkey shape that cannot be inferred from its registered keys.
/// Modifier holds and key combinations are derived from the binding itself.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum TranscribeHotkeyKind {
    #[default]
    Standard,
    DoubleTapModifier,
}

impl Default for PasteMethod {
    fn default() -> Self {
        // Default to CtrlV for macOS and Windows, Direct for Linux
        #[cfg(target_os = "linux")]
        return PasteMethod::Direct;
        #[cfg(not(target_os = "linux"))]
        return PasteMethod::CtrlV;
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "snake_case")]
pub enum SoundTheme {
    /// TalkMate feedback sounds. Keep the stored name for existing preferences.
    Native,
    Pop,
    Custom,
}

impl SoundTheme {
    fn as_str(&self) -> &'static str {
        match self {
            SoundTheme::Native => "native",
            SoundTheme::Pop => "pop",
            SoundTheme::Custom => "custom",
        }
    }

    pub fn to_start_path(self) -> String {
        format!("resources/{}_start.wav", self.as_str())
    }

    pub fn to_stop_path(self) -> String {
        format!("resources/{}_stop.wav", self.as_str())
    }
}

/// UI appearance mode. `System` follows the OS `prefers-color-scheme`; `Light`
/// and `Dark` force one of the two palettes TalkMate already ships.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "snake_case")]
pub enum Theme {
    System,
    Light,
    Dark,
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum DictationSound {
    #[default]
    KeepPlaying,
    Lower,
    Muffle,
    Mute,
}

/// How long saved dictation audio is kept. Transcripts are never expired.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum RecordingRetention {
    OneDay,
    #[default]
    ThreeDays,
    SevenDays,
    ThirtyDays,
    Forever,
}

impl RecordingRetention {
    /// Age in seconds after which a recording expires; `None` keeps it forever.
    pub fn max_age_seconds(self) -> Option<i64> {
        const DAY: i64 = 24 * 60 * 60;
        match self {
            Self::OneDay => Some(DAY),
            Self::ThreeDays => Some(3 * DAY),
            Self::SevenDays => Some(7 * DAY),
            Self::ThirtyDays => Some(30 * DAY),
            Self::Forever => None,
        }
    }
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type, Default)]
#[serde(rename_all = "snake_case")]
pub enum TypingTool {
    #[default]
    Auto,
    Wtype,
    Kwtype,
    Dotool,
    Ydotool,
    Xdotool,
}

/// A speech connection on this computer.
#[derive(Serialize, Deserialize, Debug, Clone, Copy, PartialEq, Eq, Type)]
#[serde(rename_all = "snake_case")]
pub enum CloudSpeech {
    OpenaiApi,
    GeminiApi,
    Codex,
    Antigravity,
}

impl CloudSpeech {
    pub fn id(self) -> &'static str {
        match self {
            Self::OpenaiApi => "openai_api",
            Self::GeminiApi => "gemini_api",
            Self::Codex => "codex",
            Self::Antigravity => "antigravity",
        }
    }
}

/// Older stores can lack newly added fields. `serde(default)` fills missing
/// values from `get_default_settings()` unless a field defines its own default.
#[derive(Serialize, Deserialize, Debug, Clone, Type)]
#[serde(default)]
pub struct AppSettings {
    /// Internal settings schema marker for one-time migrations. Fresh installs
    /// start at the current version; existing stores missing this key are
    /// treated as version 0 and migrated forward.
    #[serde(default = "default_settings_schema_version")]
    pub settings_schema_version: u32,
    /// Defaults to empty on partial stores; the load path merges in the
    /// default bindings for any missing keys before the settings are used.
    #[serde(default)]
    pub bindings: HashMap<String, ShortcutBinding>,
    /// The Copy Fallback Modal's Copy, Save to Notes and Close shortcuts.
    /// Kept out of `bindings` on purpose: builds before them register every
    /// stored binding, which after a downgrade would take Cmd+C, Cmd+S and
    /// Escape system-wide. Empty on partial stores, like `bindings`.
    #[serde(default)]
    pub modal_bindings: HashMap<String, ShortcutBinding>,
    #[serde(default = "default_true")]
    pub audio_feedback: bool,
    #[serde(default = "default_audio_feedback_volume")]
    pub audio_feedback_volume: f32,
    #[serde(default = "default_sound_theme")]
    pub sound_theme: SoundTheme,
    #[serde(default)]
    pub autostart_enabled: bool,
    pub keep_running_on_close: bool,
    #[serde(default = "default_true")]
    pub update_checks_enabled: bool,
    /// A tester's code. With one, the update feed also offers preview builds,
    /// which reach testers before everyone (see `.github/workflows/promote.yml`).
    #[serde(default)]
    pub preview_code: Option<String>,
    #[serde(default = "default_true")]
    pub show_whats_new_on_update: bool,
    /// The app version whose What's New the user has already seen. Fresh installs
    /// default to the current version (nothing is "new" to them). Existing users
    /// upgrading from before this key existed are blanked by the migration so they
    /// see the latest What's New tour — see `apply_settings_migrations`.
    #[serde(default = "default_whats_new_last_seen_version")]
    pub whats_new_last_seen_version: String,
    /// The app version whose setup modal has already been decided. Fresh
    /// installs stamp the current version; a missing key reads as blank, so
    /// existing users updating to a release that opts in see it once.
    #[serde(default)]
    pub update_setup_seen_version: String,
    #[serde(default)]
    pub onboarding_completed: bool,
    #[serde(default)]
    pub selected_microphone: Option<String>,
    /// Which input channel to use on the selected microphone device.
    /// None means automatic selection, which uses mono input when available
    /// and otherwise takes the first input channel.
    #[serde(default)]
    pub selected_channel: Option<u16>,
    #[serde(default)]
    pub clamshell_microphone: Option<String>,
    #[serde(default)]
    pub selected_output_device: Option<String>,
    #[serde(default = "default_overlay_position")]
    pub overlay_position: OverlayPosition,
    #[serde(default)]
    pub debug_mode: bool,
    #[serde(default = "default_log_level")]
    pub log_level: LogLevel,
    #[serde(default)]
    pub paste_method: PasteMethod,
    #[serde(default)]
    pub clipboard_handling: ClipboardHandling,
    #[serde(default)]
    pub auto_submit: bool,
    #[serde(default)]
    pub auto_submit_key: AutoSubmitKey,
    /// The writing style chosen before ServeMate kept the choice. It is
    /// copied to the server once (see `server_has_choices`); nothing else
    /// reads it.
    #[serde(default)]
    pub cleanup_style: CleanupStyle,
    /// The cleanup model chosen before ServeMate kept the choice, as
    /// `cleanup_style`.
    #[serde(default)]
    pub cleanup_model: CleanupModel,
    /// Whether the two choices above were copied to the app's own TalkMate
    /// Server, which keeps them from then on (`model_readiness.rs`).
    #[serde(default)]
    pub server_has_choices: bool,
    /// The languages the user picked here before ServeMate kept them, in
    /// the order picked; empty means any. A one-time migration copies a
    /// choice other than the default to the app's own server, then puts the
    /// default back (`model_readiness.rs`). Nothing else reads it.
    #[serde(default = "default_dictation_languages")]
    pub dictation_languages: Vec<crate::asr::DictationLanguage>,
    #[serde(default)]
    pub recording_retention: RecordingRetention,
    #[serde(default)]
    pub dictation_sound: DictationSound,
    #[serde(default = "default_app_language")]
    pub app_language: String,
    #[serde(default = "default_theme")]
    pub theme: Theme,
    #[serde(default)]
    pub keyboard_implementation: KeyboardImplementation,
    #[serde(default = "default_true")]
    pub show_tray_icon: bool,
    /// Show the app in the Dock (macOS) or taskbar (Windows). Off means the
    /// app lives in the menu bar / system tray only. Defaults on so a fresh
    /// install is always reachable from the Dock/taskbar.
    #[serde(default = "default_true")]
    pub show_dock_icon: bool,
    #[serde(default = "default_paste_delay_ms")]
    pub paste_delay_ms: u64,
    #[serde(default = "default_paste_delay_after_ms")]
    pub paste_delay_after_ms: u64,
    /// Receipt-sequenced paste: restore the clipboard only after the target
    /// app actually reads the transcript, instead of after a fixed delay. See
    /// `paste_tx`. Default on — it is both faster (no fixed pre/post delays)
    /// and more correct than the legacy timed path, which stays available as
    /// the automatic fallback and for opting out. macOS and Windows only;
    /// other platforms ignore it.
    #[serde(default = "default_true")]
    pub reliable_paste: bool,
    #[serde(default)]
    pub typing_tool: TypingTool,
    #[serde(default)]
    pub external_script_path: Option<String>,
    #[serde(default)]
    pub extra_recording_buffer_ms: u64,
    #[serde(default = "default_true")]
    pub vad_enabled: bool,
    /// Which recording overlay to show: None / Minimal / Live. Streaming mode is
    /// not gated on this — that follows model capability. Migrated from the old
    /// `overlay_position` (position `none` → style `None`).
    #[serde(default = "default_overlay_style")]
    pub overlay_style: OverlayStyle,
    #[serde(default)]
    pub dictation_indicator: DictationIndicator,
    /// Shows what was heard so far beneath the Dictation Capsule.
    #[serde(default)]
    pub live_transcription: bool,
    /// None uses the selected local speech model.
    #[serde(default)]
    pub cloud_speech: Option<CloudSpeech>,
    /// Keeps the Dictation Capsule on screen between dictations as the
    /// TalkMate Bar.
    #[serde(default = "default_true")]
    pub show_talkmate_bar: bool,
    /// Keeps the full stop the speech and cleanup models end a dictation with.
    /// Off by default: the dictation's final full stop is dropped.
    #[serde(default)]
    pub end_with_full_stop: bool,
    /// Spoken Formatting: spoken numbers, punctuation, symbols and line
    /// breaks become text, with no AI. Off by default.
    #[serde(default)]
    pub spoken_formatting: bool,
    #[serde(default)]
    pub typed_shortcuts: TypedShortcutsMode,
    #[serde(default = "default_true")]
    pub learn_vocabulary: bool,
    /// Context Awareness: the names and terms in the window a dictation goes
    /// into are spelled as the window shows them, for that dictation only.
    /// On by default; a saved choice is kept. The name stays
    /// `screen_vocabulary` so saved settings keep working.
    #[serde(default = "default_true")]
    pub screen_vocabulary: bool,
    /// Screenshot Recognition: Context Awareness also reads the text in a
    /// screenshot of the window. Off by default. Used only while
    /// `screen_vocabulary` is on.
    #[serde(default)]
    pub screenshot_recognition: bool,
    /// Send active window picture: when using GPT-Realtime-2.1 on this
    /// computer with Context Awareness on, send an in-memory picture of the
    /// active window to OpenAI after password and secret checks pass. Off by
    /// default so existing Screenshot Recognition users never upload images
    /// without explicit consent.
    #[serde(default)]
    pub realtime_screen_image: bool,
    /// Stop Phrase: saying `stop_phrase` ends a hands-free dictation. Off by
    /// default. On, a hands-free dictation is transcribed live for it,
    /// whatever `live_transcription` says.
    #[serde(default)]
    pub stop_phrase_enabled: bool,
    #[serde(default = "default_stop_phrase")]
    pub stop_phrase: String,
    /// Whether Write for me may also read the text the window shows, so a
    /// reply fits the conversation. None means the user has not turned it
    /// on, so it is off. Used only while `screen_vocabulary` is on.
    #[serde(default)]
    pub write_screen_text: Option<bool>,
}

const CURRENT_SETTINGS_SCHEMA_VERSION: u32 = 2;

fn default_true() -> bool {
    true
}

fn default_stop_phrase() -> String {
    "over and out".to_string()
}

#[derive(Serialize, Deserialize, Debug, Clone, Copy, Default, Type, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TypedShortcutsMode {
    Off,
    SuggestOnly,
    #[default]
    ExpandOnSpace,
}

fn default_settings_schema_version() -> u32 {
    CURRENT_SETTINGS_SCHEMA_VERSION
}

fn default_whats_new_last_seen_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

fn default_overlay_position() -> OverlayPosition {
    // Position only matters when the overlay is shown; whether it shows at all is
    // `overlay_style`. So a single default suffices.
    OverlayPosition::Bottom
}

fn default_overlay_style() -> OverlayStyle {
    // Position is independent and only selects top vs. bottom placement.
    OverlayStyle::Live
}

fn default_log_level() -> LogLevel {
    LogLevel::Debug
}

fn default_paste_delay_ms() -> u64 {
    60
}

fn default_paste_delay_after_ms() -> u64 {
    60
}

fn default_audio_feedback_volume() -> f32 {
    1.0
}

fn default_sound_theme() -> SoundTheme {
    SoundTheme::Native
}

fn default_theme() -> Theme {
    Theme::System
}

pub(crate) fn default_dictation_languages() -> Vec<crate::asr::DictationLanguage> {
    vec![crate::asr::DictationLanguage::En]
}

fn default_app_language() -> String {
    tauri_plugin_os::locale()
        .map(|l| l.replace('_', "-"))
        .unwrap_or_else(|| "en".to_string())
}

pub const SETTINGS_STORE_PATH: &str = "settings_store.json";

#[derive(Default)]
pub struct SettingsStore {
    // Keep the handle for the lifetime of this app. A background callback can
    // finish during shutdown, after Tauri has removed the store's resource ID.
    store: OnceLock<Arc<Store<tauri::Wry>>>,
    parsed: ParsedSettings,
}

/// The settings as last read, so a read parses them only after a write.
#[derive(Default)]
struct ParsedSettings {
    /// Counts writes, each once it is in the store.
    writes: AtomicU64,
    /// The latest read, and the write count from before it.
    last: Mutex<Option<(u64, AppSettings)>>,
}

impl ParsedSettings {
    fn get(&self, load: impl FnOnce() -> AppSettings) -> AppSettings {
        // Counted before the store is read, so a write in between is read again.
        let writes = self.writes.load(Ordering::SeqCst);
        if let Some((read_at, settings)) = &*self.lock() {
            if *read_at == writes {
                return settings.clone();
            }
        }
        let settings = load();
        *self.lock() = Some((writes, settings.clone()));
        settings
    }

    /// Call after every change to the settings key.
    fn written(&self) {
        self.writes.fetch_add(1, Ordering::SeqCst);
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Option<(u64, AppSettings)>> {
        self.last.lock().unwrap_or_else(|e| e.into_inner())
    }
}

fn settings_store(app: &AppHandle) -> Arc<Store<tauri::Wry>> {
    app.state::<SettingsStore>()
        .store
        .get_or_init(|| {
            app.store(SETTINGS_STORE_PATH)
                .expect("Failed to initialize store")
        })
        .clone()
}

/// Every write to the settings key invalidates the parsed copy.
fn save_settings(app: &AppHandle, settings: &AppSettings) {
    settings_store(app).set("settings", serde_json::to_value(settings).unwrap());
    app.state::<SettingsStore>().parsed.written();
}

pub(crate) fn writing_provider(app: &AppHandle) -> Option<String> {
    settings_store(app)
        .get("writing_provider")?
        .as_str()
        .map(str::to_owned)
}

pub(crate) fn remember_writing_provider(app: &AppHandle, provider: &str) {
    settings_store(app).set("writing_provider", provider);
}

pub fn get_default_settings() -> AppSettings {
    // Hold to talk, as Hex does: Option on macOS (either side), and only the
    // left Alt on Windows, so AltGr still types its characters. These are only
    // a new user's keys. A saved shortcut is never replaced by them.
    #[cfg(target_os = "windows")]
    let default_shortcut = "alt_left";
    #[cfg(target_os = "macos")]
    let default_shortcut = "option";
    #[cfg(target_os = "linux")]
    let default_shortcut = "alt";
    #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]
    let default_shortcut = "alt";

    #[cfg(target_os = "macos")]
    let command = "command";
    #[cfg(not(target_os = "macos"))]
    let command = "ctrl";

    let shortcut = |id: &str, name: &str, binding: &str| {
        (
            id.to_string(),
            ShortcutBinding {
                id: id.to_string(),
                name: name.to_string(),
                description: String::new(),
                default_binding: binding.to_string(),
                current_binding: binding.to_string(),
                double_tap: false,
            },
        )
    };
    let mut bindings = HashMap::new();
    let mut add = |id: &str, name: &str, binding: &str| {
        let (id, binding) = shortcut(id, name, binding);
        bindings.insert(id, binding);
    };
    for (index, id) in PUSH_TO_TALK_SLOTS.into_iter().enumerate() {
        add(
            id,
            "Push to talk",
            if index == 0 { default_shortcut } else { "" },
        );
    }
    for (index, id) in HANDS_FREE_SLOTS.into_iter().enumerate() {
        add(id, "Hands-free", if index == 0 { "ctrl+space" } else { "" });
    }
    #[cfg(any(target_os = "macos", windows))]
    add(DRAW_ID, "Draw", "shift");
    add(CANCEL_ID, "Cancel", "escape");
    add(
        PASTE_AND_SEND_ID,
        "Paste and send",
        if ON_DEMAND_SEND { "enter" } else { "" },
    );
    let paste_keys = if cfg!(target_os = "macos") {
        "option+shift"
    } else {
        "ctrl+alt"
    };
    add(
        PASTE_DICTATION_ID,
        "Paste last dictation",
        &format!("{paste_keys}+v"),
    );
    add(WRITE_ID, "Write for me", "w");
    add(
        TOGGLE_BAR_ID,
        "Show or hide TalkMate Bar",
        &format!("{default_shortcut}+b"),
    );
    #[cfg(not(target_os = "linux"))]
    add(
        PASTE_CLIPBOARD_ID,
        "Paste last clipboard entry",
        &format!("{paste_keys}+c"),
    );
    let mut modal_bindings = HashMap::from([
        shortcut(COPY_FALLBACK_COPY_ID, "Copy", &format!("{command}+c")),
        shortcut(
            COPY_FALLBACK_SAVE_ID,
            "Save to Notes",
            &format!("{command}+s"),
        ),
        shortcut(COPY_FALLBACK_CLOSE_ID, "Close", "escape"),
    ]);
    // Each action's second and third shortcuts, unset.
    for map in [&mut bindings, &mut modal_bindings] {
        let extra: Vec<_> = MULTI_SLOT_ACTIONS
            .into_iter()
            .filter_map(|action| map.get(action).map(|first| (action, first.name.clone())))
            .flat_map(|(action, name)| {
                slots_of(action)
                    .into_iter()
                    .skip(1)
                    .map(move |id| shortcut(&id, &name, ""))
            })
            .collect();
        map.extend(extra);
    }

    let mut settings = AppSettings {
        settings_schema_version: default_settings_schema_version(),
        bindings,
        modal_bindings,
        audio_feedback: default_true(),
        audio_feedback_volume: default_audio_feedback_volume(),
        sound_theme: default_sound_theme(),
        autostart_enabled: false,
        keep_running_on_close: true,
        update_checks_enabled: default_true(),
        preview_code: None,
        show_whats_new_on_update: default_true(),
        whats_new_last_seen_version: default_whats_new_last_seen_version(),
        update_setup_seen_version: env!("CARGO_PKG_VERSION").to_string(),
        onboarding_completed: false,
        selected_microphone: None,
        selected_channel: None,
        clamshell_microphone: None,
        selected_output_device: None,
        overlay_position: default_overlay_position(),
        debug_mode: false,
        log_level: default_log_level(),
        paste_method: PasteMethod::default(),
        clipboard_handling: ClipboardHandling::default(),
        auto_submit: false,
        auto_submit_key: AutoSubmitKey::default(),
        cleanup_style: CleanupStyle::default(),
        cleanup_model: CleanupModel::default(),
        server_has_choices: false,
        dictation_languages: default_dictation_languages(),
        recording_retention: RecordingRetention::default(),
        dictation_sound: DictationSound::default(),
        app_language: default_app_language(),
        theme: default_theme(),
        keyboard_implementation: KeyboardImplementation::default(),
        show_tray_icon: default_true(),
        show_dock_icon: default_true(),
        paste_delay_ms: default_paste_delay_ms(),
        paste_delay_after_ms: default_paste_delay_after_ms(),
        reliable_paste: default_true(),
        typing_tool: TypingTool::default(),
        external_script_path: None,
        extra_recording_buffer_ms: 0,
        vad_enabled: default_true(),
        overlay_style: default_overlay_style(),
        dictation_indicator: DictationIndicator::default(),
        live_transcription: false,
        cloud_speech: None,
        show_talkmate_bar: default_true(),
        end_with_full_stop: false,
        spoken_formatting: false,
        typed_shortcuts: TypedShortcutsMode::default(),
        learn_vocabulary: default_true(),
        screen_vocabulary: default_true(),
        screenshot_recognition: false,
        realtime_screen_image: false,
        stop_phrase_enabled: false,
        stop_phrase: default_stop_phrase(),
        write_screen_text: None,
    };
    if tauri::is_dev() && !cfg!(test) {
        development_defaults(&mut settings);
    }
    settings
}

fn development_defaults(settings: &mut AppSettings) {
    settings.autostart_enabled = false;
    settings.update_checks_enabled = false;
    settings.keep_running_on_close = false;
    settings.show_talkmate_bar = false;
    settings.typed_shortcuts = TypedShortcutsMode::Off;
    settings.onboarding_completed = true;
    for (id, binding) in &mut settings.bindings {
        if is_dynamic_binding(id) || binding.is_write_switch() {
            continue;
        }
        let key = if id == PUSH_TO_TALK_SLOTS[0] {
            "ctrl+shift+f9"
        } else {
            ""
        };
        binding.current_binding = key.into();
        binding.default_binding = key.into();
    }
}

impl Default for AppSettings {
    fn default() -> Self {
        get_default_settings()
    }
}

pub fn get_settings(app: &AppHandle) -> AppSettings {
    app.state::<SettingsStore>()
        .parsed
        .get(|| load_settings(app))
}

fn load_settings(app: &AppHandle) -> AppSettings {
    let store = settings_store(app);

    // Settings reads also persist one-time migrations. Migration helpers are
    // idempotent, so this converges after the first read of an older store.
    let settings = if let Some(settings_value) = store.get("settings") {
        let (mut settings, mut updated) =
            match serde_json::from_value::<AppSettings>(settings_value.clone()) {
                Ok(settings) => (settings, false),
                Err(e) => {
                    warn!("Failed to parse stored settings ({e}); salvaging valid fields");
                    (salvage_settings(&settings_value), true)
                }
            };

        if apply_settings_migrations(&mut settings, &settings_value) {
            updated = true;
        }
        if linked_by_hand(&settings_value) {
            use crate::talkmate_server::{KeyVault, SystemKeyVault};
            let vault = SystemKeyVault::earlier_link(&app.config().identifier);
            if let Err(error) = vault.clear() {
                warn!("The linked server's key could not be removed: {error:#}");
            }
        }

        // Merge in any bindings added since this store was written.
        updated |= add_missing_shortcuts(&mut settings);

        // Drop the retired post-processing binding from older stores, so it
        // can never re-register a hotkey for an action that no longer exists.
        if settings
            .bindings
            .remove("transcribe_with_post_process")
            .is_some()
        {
            updated = true;
        }

        if updated {
            save_settings(app, &settings);
        }

        settings
    } else {
        let default_settings = get_default_settings();
        save_settings(app, &default_settings);
        default_settings
    };

    settings
}

fn is_bare_enter(binding: &ShortcutBinding) -> bool {
    binding
        .current_binding
        .parse::<handy_keys::Hotkey>()
        .is_ok_and(|key| key.modifiers.is_empty() && key.key == Some(handy_keys::Key::Return))
}

/// Only migrate the old automatic Push to talk + W shortcut. An explicitly
/// removed shortcut stays empty, and a custom shortcut stays a direct start.
fn migrate_write_switch(settings: &mut AppSettings) -> bool {
    let Some(write) = settings.shortcut_mut(WRITE_ID) else {
        return false;
    };
    if write.default_binding == "w" {
        return false;
    }
    if write.current_binding == write.default_binding {
        write.current_binding = "w".into();
    }
    write.default_binding = "w".into();
    true
}

fn add_missing_shortcuts(settings: &mut AppSettings) -> bool {
    let mut defaults = get_default_settings();
    let mut updated = false;
    // A store copied from a platform with on-demand shortcuts must never
    // turn Enter into a global shortcut.
    for id in slots_of(PASTE_AND_SEND_ID).into_iter().skip(1) {
        if !ON_DEMAND_SEND && settings.bindings.get(&id).is_some_and(is_bare_enter) {
            if let Some(slot) = settings.bindings.get_mut(&id) {
                slot.current_binding.clear();
                updated = true;
            }
        }
    }
    // The old slot had no default. Upgrade it once, keeping custom keys.
    // A later removal has a nonempty default and must stay removed.
    if let Some(send) = settings.bindings.get_mut(PASTE_AND_SEND_ID) {
        if !ON_DEMAND_SEND && is_bare_enter(send) {
            settings.bindings.remove(PASTE_AND_SEND_ID);
        } else if ON_DEMAND_SEND && send.default_binding.is_empty() {
            updated = true;
            if send.is_set() {
                send.default_binding = defaults.bindings[PASTE_AND_SEND_ID].default_binding.clone();
            } else {
                settings.bindings.remove(PASTE_AND_SEND_ID);
            }
        }
    }
    // An upgrade must never take a key the user already assigned.
    for id in [
        TOGGLE_BAR_ID,
        PASTE_DICTATION_ID,
        PASTE_CLIPBOARD_ID,
        PASTE_AND_SEND_ID,
        DRAW_ID,
    ] {
        if settings.bindings.contains_key(id) {
            continue;
        }
        if let Some(binding) = defaults.bindings.get_mut(id) {
            if crate::shortcut::validate_shortcut(settings, id, &binding.current_binding, false)
                .is_err()
            {
                binding.current_binding.clear();
            }
        }
    }
    // The Copy Fallback Modal's fixed Ctrl or Cmd+N, which also saved to
    // Notes, is gone: Save to Notes keeps its own shortcut.
    if settings
        .modal_bindings
        .remove("copy_fallback_note")
        .is_some()
    {
        updated = true;
    }
    // Reads the saved default, so it runs before the defaults are brought up to date.
    updated |= migrate_write_switch(settings);
    for (map, default_map) in [
        (&mut settings.bindings, defaults.bindings),
        (&mut settings.modal_bindings, defaults.modal_bindings),
    ] {
        for (key, value) in default_map {
            match map.entry(key) {
                Entry::Vacant(entry) => {
                    debug!("Adding missing binding: {}", entry.key());
                    entry.insert(value);
                    updated = true;
                }
                // A later version's default is what Reset to default sets.
                Entry::Occupied(mut entry) => {
                    let saved = entry.get_mut();
                    if saved.default_binding != value.default_binding {
                        saved.default_binding = value.default_binding;
                        updated = true;
                    }
                }
            }
        }
    }
    updated
}

/// Rebuilds settings from a store value that failed to deserialize as a whole.
/// Every stored field that is individually valid is kept; only broken values
/// (e.g. an enum variant written by a newer or older version) fall back to
/// their default so one bad field cannot reset the rest of the configuration.
fn salvage_settings(stored: &serde_json::Value) -> AppSettings {
    let Some(stored_map) = stored.as_object() else {
        warn!("Stored settings are not a JSON object; falling back to defaults");
        return get_default_settings();
    };

    let mut merged = serde_json::to_value(get_default_settings())
        .expect("default settings serialize to a JSON object");

    for (key, value) in stored_map {
        let previous = merged
            .as_object_mut()
            .expect("merged settings stay an object")
            .insert(key.clone(), value.clone());
        if serde_json::from_value::<AppSettings>(merged.clone()).is_err() {
            // Log only the key: values may hold secrets (e.g. API keys).
            warn!("Dropping invalid settings field '{key}', keeping its default");
            let map = merged
                .as_object_mut()
                .expect("merged settings stay an object");
            match previous {
                Some(previous) => map.insert(key.clone(), previous),
                None => map.remove(key),
            };
        }
    }

    serde_json::from_value(merged).unwrap_or_else(|e| {
        warn!("Failed to reassemble salvaged settings ({e}); falling back to defaults");
        get_default_settings()
    })
}

/// Whether the stored settings name a ServeMate linked by address and
/// key, as versions before the app's own server did.
fn linked_by_hand(settings_value: &serde_json::Value) -> bool {
    settings_value
        .get("talkmate_server")
        .is_some_and(|linked| !linked.is_null())
}

fn apply_settings_migrations(
    settings: &mut AppSettings,
    settings_value: &serde_json::Value,
) -> bool {
    let mut updated = false;

    if let Some(legacy) = settings_value.get("codex_dictation") {
        if settings_value.get("cloud_speech").is_none() && legacy.as_bool() == Some(true) {
            settings.cloud_speech = Some(CloudSpeech::Codex);
        }
        updated = true;
    }

    if settings_value.get("dictation_sound").is_none()
        && settings_value
            .get("mute_while_recording")
            .and_then(|v| v.as_bool())
            == Some(true)
    {
        settings.dictation_sound = DictationSound::Mute;
        updated = true;
    }

    // One-time What's New migration: migrations only run on an existing store
    // (fresh installs stamp the current version via get_default_settings). A
    // missing key here means a user upgrading from before it existed — blank it
    // so they see the current release's What's New, mirroring the onboarding
    // migration's explicit first-run-vs-upgrade decision.
    if settings_value.get("whats_new_last_seen_version").is_none() {
        settings.whats_new_last_seen_version = String::new();
        updated = true;
    }

    // A missing setup version means an existing store (fresh installs stamp
    // it), including one rebuilt by salvage: blank it so a listed update shows.
    if settings_value.get("update_setup_seen_version").is_none() {
        settings.update_setup_seen_version = String::new();
        updated = true;
    }

    // A store from before the cleanup model could be chosen cleaned with
    // S1-mini, the default then. It is copied to ServeMate as that, not as
    // today's default (see `model_readiness::earlier_choices`).
    if settings_value.get("cleanup_model").is_none() {
        settings.cleanup_model = CleanupModel::S1Mini;
        updated = true;
    }

    if migrate_transcribe_binding(settings, settings_value) {
        updated = true;
    }

    // A ServeMate linked by address and key, from before the app had
    // its own: the setting is gone, so the store is written without it (its
    // key leaves the keychain in `get_settings`). The app uses its own server.
    if linked_by_hand(settings_value) {
        updated = true;
    }

    // One-time overlay migration (only while the new key is absent): the retired
    // overlay_position `none` meant "hide the overlay" → OverlayStyle::None; any
    // other position had it visible → Live. The position enum no longer has a
    // `none` variant (legacy "none" deserializes to Bottom via a serde alias), so
    // read the raw stored string to recover the old intent.
    if settings_value.get("overlay_style").is_none() {
        let was_hidden = settings_value
            .get("overlay_position")
            .and_then(|v| v.as_str())
            == Some("none");
        settings.overlay_style = if was_hidden {
            OverlayStyle::None
        } else {
            OverlayStyle::Live
        };
        updated = true;
    }

    // Linux used to hide the capsule by default. The TalkMate Bar lives in the
    // capsule, so stores from before the bar turn that default back on. A
    // legacy store without `overlay_style` was decided just above.
    #[cfg(target_os = "linux")]
    if settings_value.get("show_talkmate_bar").is_none()
        && settings_value.get("overlay_style").and_then(|v| v.as_str()) == Some("none")
    {
        settings.overlay_style = OverlayStyle::Live;
        updated = true;
    }

    updated
}

/// One-time shortcuts migration: the single `transcribe` binding plus its
/// trigger mode (`push_to_talk`) and double-tap kind become one Push to talk
/// or Hands-free slot. The other slot family is left unset so no shortcut the
/// user never had appears. Runs before missing default bindings are merged in.
fn migrate_transcribe_binding(
    settings: &mut AppSettings,
    settings_value: &serde_json::Value,
) -> bool {
    let Some(old) = settings.bindings.remove("transcribe") else {
        return false;
    };
    // Slots already present mean a round trip through an older build, which
    // re-added `transcribe` from its defaults. The slots are the user's.
    if settings.bindings.contains_key(PUSH_TO_TALK_SLOTS[0]) {
        return true;
    }
    let double_tap = settings_value
        .get("transcribe_hotkey_kind")
        .and_then(|v| v.as_str())
        == Some("double_tap_modifier");
    let push_to_talk = !double_tap
        && settings_value
            .get("push_to_talk")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
    let defaults = get_default_settings().bindings;
    for id in PUSH_TO_TALK_SLOTS.into_iter().chain(HANDS_FREE_SLOTS) {
        let mut slot = defaults[id].clone();
        slot.current_binding = String::new();
        settings.bindings.insert(id.to_string(), slot);
    }
    let target = if push_to_talk {
        PUSH_TO_TALK_SLOTS[0]
    } else {
        HANDS_FREE_SLOTS[0]
    };
    let slot = settings
        .bindings
        .get_mut(target)
        .expect("slot inserted above");
    slot.current_binding = old.current_binding;
    slot.double_tap = double_tap;
    true
}

pub fn write_settings(app: &AppHandle, settings: AppSettings) {
    save_settings(app, &settings);
    crate::typed_shortcuts::configure(&settings);
}

pub fn get_bindings(app: &AppHandle) -> HashMap<String, ShortcutBinding> {
    get_settings(app).bindings
}

pub fn get_stored_binding(app: &AppHandle, id: &str) -> ShortcutBinding {
    let bindings = get_bindings(app);

    let binding = bindings.get(id).unwrap().clone();

    binding
}

#[cfg(test)]
mod tests {
    use super::*;

    fn default_settings_json() -> serde_json::Value {
        serde_json::to_value(get_default_settings()).unwrap()
    }

    #[test]
    fn settings_are_parsed_again_only_after_a_write() {
        let parsed = ParsedSettings::default();
        let with_delay = |paste_delay_ms| AppSettings {
            paste_delay_ms,
            ..get_default_settings()
        };
        assert_eq!(parsed.get(|| with_delay(1)).paste_delay_ms, 1);
        let again = parsed.get(|| panic!("nothing was written"));
        assert_eq!(again.paste_delay_ms, 1);

        parsed.written();
        assert_eq!(parsed.get(|| with_delay(2)).paste_delay_ms, 2);

        // A write that lands while the store is being read is never missed.
        parsed.written();
        parsed.get(|| {
            parsed.written();
            with_delay(3)
        });
        assert_eq!(parsed.get(|| with_delay(4)).paste_delay_ms, 4);
    }

    #[test]
    fn a_read_after_a_write_is_never_stale() {
        use std::sync::atomic::AtomicBool;
        let parsed = ParsedSettings::default();
        let store = AtomicU64::new(0);
        let done = AtomicBool::new(false);
        let settings = get_default_settings();
        let read = || {
            parsed
                .get(|| AppSettings {
                    paste_delay_ms: store.load(Ordering::SeqCst),
                    ..settings.clone()
                })
                .paste_delay_ms
        };
        std::thread::scope(|scope| {
            for _ in 0..3 {
                scope.spawn(|| {
                    while !done.load(Ordering::SeqCst) {
                        read();
                    }
                });
            }
            let stale = (1..=2000).find(|&value| {
                store.store(value, Ordering::SeqCst);
                parsed.written();
                read() != value
            });
            done.store(true, Ordering::SeqCst);
            assert_eq!(stale, None);
        });
    }

    #[test]
    fn a_preview_keeps_everyday_hotkeys_free() {
        let mut settings = get_default_settings();
        development_defaults(&mut settings);
        assert!(!settings.autostart_enabled && !settings.update_checks_enabled);
        assert!(!settings.show_talkmate_bar && !settings.keep_running_on_close);
        let idle: Vec<_> = settings
            .bindings
            .values()
            .filter(|key| key.is_set() && !key.is_write_switch() && !is_dynamic_binding(&key.id))
            .collect();
        assert_eq!(idle.len(), 1);
        assert_eq!(idle[0].id, PUSH_TO_TALK_SLOTS[0]);
        assert!(crate::shortcut::handy_keys::validate_shortcut(&idle[0].current_binding).is_ok());
        assert!(!get_default_settings()
            .bindings
            .values()
            .any(|key| key.current_binding == idle[0].current_binding));
    }

    #[test]
    fn migrating_speech_keeps_the_selected_provider() {
        for (enabled, expected) in [(true, Some(CloudSpeech::Codex)), (false, None)] {
            let mut raw = default_settings_json();
            raw.as_object_mut().unwrap().remove("cloud_speech");
            raw["codex_dictation"] = enabled.into();
            let next = migrated(raw);
            assert_eq!(next.cloud_speech, expected);
        }
        let mut raw = default_settings_json();
        raw["codex_dictation"] = true.into();
        raw["cloud_speech"] = "antigravity".into();
        assert_eq!(migrated(raw).cloud_speech, Some(CloudSpeech::Antigravity));
    }

    #[test]
    fn dictation_sound_preserves_legacy_mute_and_respects_new_choices() {
        let mut raw = default_settings_json();
        raw.as_object_mut().unwrap().remove("dictation_sound");
        raw["mute_while_recording"] = false.into();
        let mut settings: AppSettings = serde_json::from_value(raw.clone()).unwrap();
        apply_settings_migrations(&mut settings, &raw);
        assert_eq!(settings.dictation_sound, DictationSound::KeepPlaying);
        raw["mute_while_recording"] = true.into();
        assert_eq!(migrated(raw.clone()).dictation_sound, DictationSound::Mute);
        raw["dictation_sound"] = "muffle".into();
        let mut settings: AppSettings = serde_json::from_value(raw.clone()).unwrap();
        apply_settings_migrations(&mut settings, &raw);
        assert_eq!(settings.dictation_sound, DictationSound::Muffle);
    }

    #[test]
    fn empty_store_parses_with_defaults() {
        let settings: AppSettings = serde_json::from_value(serde_json::json!({}))
            .expect("all AppSettings fields need serde defaults");
        assert_eq!(settings.cloud_speech, None);
        assert!(settings.audio_feedback);
        assert!(settings.update_checks_enabled && settings.show_whats_new_on_update);
        assert!(settings.show_tray_icon && settings.show_dock_icon && settings.show_talkmate_bar);
        assert!(settings.reliable_paste && settings.vad_enabled);
        assert!(!settings.autostart_enabled && !settings.debug_mode && !settings.auto_submit);
        assert_eq!(settings.typing_tool, TypingTool::Auto);
        assert!(settings.keep_running_on_close);
        assert!(!settings.spoken_formatting && !settings.stop_phrase_enabled);
        assert!(settings.learn_vocabulary);
        assert!(
            settings.screen_vocabulary
                && !settings.screenshot_recognition
                && !settings.realtime_screen_image
        );
        assert_eq!(settings.stop_phrase, "over and out");
        // Bindings default to empty; the load path merges the real defaults in.
        assert!(settings.bindings.is_empty());
    }

    #[test]
    fn context_awareness_preserves_the_saved_choices() {
        for enabled in [false, true] {
            let stored = serde_json::json!({
                "learn_vocabulary": enabled,
                "screen_vocabulary": enabled,
                "screenshot_recognition": enabled,
                "realtime_screen_image": enabled,
            });
            let settings: AppSettings = serde_json::from_value(stored).unwrap();
            assert_eq!(settings.learn_vocabulary, enabled);
            assert_eq!(settings.screen_vocabulary, enabled);
            assert_eq!(settings.screenshot_recognition, enabled);
            assert_eq!(settings.realtime_screen_image, enabled);
        }
    }

    #[test]
    fn keep_running_on_close_preserves_the_saved_choice() {
        for enabled in [false, true] {
            let stored = serde_json::json!({ "keep_running_on_close": enabled });
            let settings: AppSettings = serde_json::from_value(stored).unwrap();
            let saved = serde_json::to_value(settings).unwrap();
            let reloaded: AppSettings = serde_json::from_value(saved).unwrap();
            assert_eq!(reloaded.keep_running_on_close, enabled);
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_keeps_send_opt_in_without_registering_enter_globally() {
        let mut settings = get_default_settings();
        assert!(!is_dynamic_binding(PASTE_AND_SEND_ID));
        assert!(!settings.bindings[PASTE_AND_SEND_ID].is_set());
        assert!(!add_missing_shortcuts(&mut settings));
        settings
            .shortcut_mut(PASTE_AND_SEND_ID)
            .unwrap()
            .current_binding = "return".into();
        assert!(add_missing_shortcuts(&mut settings));
        assert!(!settings.bindings[PASTE_AND_SEND_ID].is_set());
        settings
            .shortcut_mut(PASTE_AND_SEND_ID)
            .unwrap()
            .current_binding = "ctrl+f9".into();
        assert!(!add_missing_shortcuts(&mut settings));
        assert_eq!(
            settings.bindings[PASTE_AND_SEND_ID].current_binding,
            "ctrl+f9"
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn paste_and_send_upgrades_once_and_respects_removal() {
        let mut settings = get_default_settings();
        assert_eq!(
            settings.bindings[PASTE_AND_SEND_ID].current_binding,
            "enter"
        );
        assert!(is_dynamic_binding(PASTE_AND_SEND_ID));
        assert!(crate::actions::ACTION_MAP.contains_key(PASTE_AND_SEND_ID));
        let send = settings.bindings.get_mut(PASTE_AND_SEND_ID).unwrap();
        send.default_binding.clear();
        send.current_binding.clear();
        assert!(add_missing_shortcuts(&mut settings));
        assert_eq!(
            settings.bindings[PASTE_AND_SEND_ID].current_binding,
            "enter"
        );
        settings
            .bindings
            .get_mut(PASTE_AND_SEND_ID)
            .unwrap()
            .current_binding
            .clear();
        assert!(!add_missing_shortcuts(&mut settings));
        assert!(!settings.bindings[PASTE_AND_SEND_ID].is_set());
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn paste_and_send_preserves_custom_keys_and_never_takes_another_shortcut() {
        let mut settings = get_default_settings();
        let send = settings.bindings.get_mut(PASTE_AND_SEND_ID).unwrap();
        send.default_binding.clear();
        send.current_binding = "ctrl+f9".into();
        assert!(add_missing_shortcuts(&mut settings));
        assert_eq!(
            settings.bindings[PASTE_AND_SEND_ID].current_binding,
            "ctrl+f9"
        );
        assert!(!add_missing_shortcuts(&mut settings));
        settings.bindings.remove(PASTE_AND_SEND_ID);
        settings
            .bindings
            .get_mut("hands_free")
            .unwrap()
            .current_binding = "return".into();
        assert!(add_missing_shortcuts(&mut settings));
        assert!(!settings.bindings[PASTE_AND_SEND_ID].is_set());
        assert!(!add_missing_shortcuts(&mut settings));
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn draw_is_shift_out_of_the_box_and_an_upgrade_never_takes_a_key_in_use() {
        let settings = get_default_settings();
        assert_eq!(settings.bindings[DRAW_ID].current_binding, "shift");
        // Watched by Draw while recording, never registered system-wide.
        assert!(is_dynamic_binding(DRAW_ID));

        let mut upgraded = get_default_settings();
        upgraded.bindings.remove(DRAW_ID);
        assert!(add_missing_shortcuts(&mut upgraded));
        assert_eq!(upgraded.bindings[DRAW_ID].current_binding, "shift");

        let mut taken = get_default_settings();
        taken.bindings.remove(DRAW_ID);
        taken
            .bindings
            .get_mut("push_to_talk")
            .unwrap()
            .current_binding = "shift_left".into();
        assert!(add_missing_shortcuts(&mut taken));
        assert!(!taken.bindings[DRAW_ID].is_set());
        assert_eq!(taken.bindings["push_to_talk"].current_binding, "shift_left");
    }

    #[test]
    fn the_bar_hotkey_uses_the_default_hold_plus_b_without_claiming_existing_keys() {
        let mut settings = get_default_settings();
        let chord = format!("{}+b", settings.bindings["push_to_talk"].current_binding);
        assert_eq!(settings.bindings[TOGGLE_BAR_ID].current_binding, chord);
        assert!(crate::actions::ACTION_MAP.contains_key(TOGGLE_BAR_ID));
        assert!(!is_dynamic_binding(TOGGLE_BAR_ID));
        for slot in slots_of(TOGGLE_BAR_ID) {
            assert_eq!(action_of(&slot), TOGGLE_BAR_ID);
            settings.bindings.remove(&slot);
        }
        assert!(add_missing_shortcuts(&mut settings));
        assert_eq!(settings.bindings[TOGGLE_BAR_ID].current_binding, chord);
        settings
            .shortcut_mut(TOGGLE_BAR_ID)
            .unwrap()
            .current_binding
            .clear();
        assert!(!add_missing_shortcuts(&mut settings));
        assert!(!settings.bindings[TOGGLE_BAR_ID].is_set());

        settings.bindings.remove(TOGGLE_BAR_ID);
        settings.shortcut_mut("hands_free").unwrap().current_binding = chord.clone();
        assert!(add_missing_shortcuts(&mut settings));
        assert_eq!(settings.bindings["hands_free"].current_binding, chord);
        assert!(!settings.bindings[TOGGLE_BAR_ID].is_set());
    }

    #[test]
    fn paste_shortcuts_are_live_and_do_not_replace_custom_keys_on_upgrade() {
        let mut settings = get_default_settings();
        let keys = if cfg!(target_os = "macos") {
            "option+shift"
        } else {
            "ctrl+alt"
        };
        for (id, letter) in [(PASTE_DICTATION_ID, "v"), (PASTE_CLIPBOARD_ID, "c")] {
            if cfg!(target_os = "linux") && id == PASTE_CLIPBOARD_ID {
                assert!(!settings.bindings.contains_key(id));
                continue;
            }
            let expected = format!("{keys}+{letter}");
            assert_eq!(settings.bindings[id].current_binding, expected);
            assert!(crate::actions::ACTION_MAP.contains_key(id));
            assert!(!is_dynamic_binding(id));
            settings.bindings.remove(id);
            assert!(add_missing_shortcuts(&mut settings));
            assert_eq!(settings.bindings[id].current_binding, expected);
            settings.bindings.remove(id);
            settings
                .bindings
                .get_mut("hands_free")
                .unwrap()
                .current_binding = expected.clone();
            assert!(add_missing_shortcuts(&mut settings));
            assert_eq!(settings.bindings["hands_free"].current_binding, expected);
            assert!(!settings.bindings[id].is_set());
            assert!(!add_missing_shortcuts(&mut settings));
        }
    }

    #[test]
    fn fresh_install_uses_the_native_hold_hotkey_backend() {
        let settings = get_default_settings();
        assert_eq!(
            settings.keyboard_implementation,
            KeyboardImplementation::HandyKeys
        );
        let binding = &settings.bindings["push_to_talk"].current_binding;
        #[cfg(target_os = "macos")]
        assert_eq!(binding, "option");
        #[cfg(target_os = "windows")]
        assert_eq!(binding, "alt_left");
        #[cfg(target_os = "linux")]
        assert_eq!(binding, "alt");
        assert_eq!(
            settings.bindings["hands_free"].current_binding,
            "ctrl+space"
        );
        for id in [
            "push_to_talk_2",
            "push_to_talk_3",
            "hands_free_2",
            "hands_free_3",
        ] {
            assert!(!settings.bindings[id].is_set(), "{id} starts unset");
        }
    }

    #[test]
    fn only_automatic_write_shortcuts_become_the_in_dictation_switch() {
        let mut settings = get_default_settings();
        assert!(settings.bindings[WRITE_ID].is_write_switch());
        for old in [
            "mousex1+w",
            "ctrl+w",
            "command+w",
            "ctrl+alt+w",
            "option+shift+w",
            "",
        ] {
            let write = settings.shortcut_mut(WRITE_ID).unwrap();
            write.default_binding = old.into();
            write.current_binding = old.into();
            assert!(add_missing_shortcuts(&mut settings));
            assert!(settings.bindings[WRITE_ID].is_write_switch());
            assert!(!add_missing_shortcuts(&mut settings));
        }
        for custom in ["ctrl+alt+w", "f10", ""] {
            let write = settings.shortcut_mut(WRITE_ID).unwrap();
            write.default_binding = "mousex1+w".into();
            write.current_binding = custom.into();
            assert!(add_missing_shortcuts(&mut settings));
            assert_eq!(settings.bindings[WRITE_ID].current_binding, custom);
            assert!(!settings.bindings[WRITE_ID].is_write_switch());
            assert!(!add_missing_shortcuts(&mut settings));
        }
    }

    #[test]
    fn a_saved_hold_shortcut_keeps_its_keys_after_the_default_changes() {
        let mut stored = default_settings_json();
        for field in ["default_binding", "current_binding"] {
            stored["bindings"]["push_to_talk"][field] = serde_json::json!("ctrl");
        }
        let mut settings: AppSettings = serde_json::from_value(stored).unwrap();
        assert!(add_missing_shortcuts(&mut settings));
        let saved = &settings.bindings["push_to_talk"];
        assert_eq!(saved.current_binding, "ctrl");
        // Settings offers Reset while the two differ.
        assert_eq!(
            saved.default_binding,
            get_default_settings().bindings["push_to_talk"].default_binding
        );
        assert!(!add_missing_shortcuts(&mut settings));
    }

    fn migrated(stored: serde_json::Value) -> AppSettings {
        let mut settings: AppSettings = serde_json::from_value(stored.clone()).unwrap();
        assert!(apply_settings_migrations(&mut settings, &stored));
        assert!(!settings.bindings.contains_key("transcribe"));
        settings
    }

    fn legacy_store(binding: &str, push_to_talk: bool, kind: &str) -> serde_json::Value {
        let mut stored = default_settings_json();
        stored["bindings"] = serde_json::json!({
            "transcribe": {
                "id": "transcribe",
                "name": "Transcribe",
                "description": "",
                "default_binding": "option",
                "current_binding": binding,
            }
        });
        stored["push_to_talk"] = serde_json::json!(push_to_talk);
        stored["transcribe_hotkey_kind"] = serde_json::json!(kind);
        stored
    }

    #[test]
    fn hold_hotkey_migrates_to_push_to_talk() {
        let settings = migrated(legacy_store("command+shift+space", true, "standard"));
        assert_eq!(
            settings.bindings["push_to_talk"].current_binding,
            "command+shift+space"
        );
        assert!(!settings.bindings["hands_free"].is_set());
    }

    #[test]
    fn round_trip_through_an_older_build_keeps_the_slots() {
        // An older build re-adds `transcribe` from its defaults but keeps the
        // slots it doesn't know about.
        let mut stored = legacy_store("option", true, "standard");
        let mut slots = get_default_settings().bindings;
        slots.get_mut("push_to_talk").unwrap().current_binding = "f13".into();
        slots.get_mut("hands_free").unwrap().current_binding = "f14".into();
        for (id, slot) in slots {
            stored["bindings"][id] = serde_json::to_value(slot).unwrap();
        }
        let settings = migrated(stored);
        assert_eq!(settings.bindings["push_to_talk"].current_binding, "f13");
        assert_eq!(settings.bindings["hands_free"].current_binding, "f14");
    }

    #[test]
    fn toggle_and_double_tap_hotkeys_migrate_to_hands_free() {
        let settings = migrated(legacy_store("option", false, "standard"));
        assert!(!settings.bindings["push_to_talk"].is_set());
        assert_eq!(settings.bindings["hands_free"].current_binding, "option");
        assert!(!settings.bindings["hands_free"].double_tap);

        // A double-tap hotkey always toggled, whatever the trigger mode.
        let settings = migrated(legacy_store("fn", true, "double_tap_modifier"));
        assert!(!settings.bindings["push_to_talk"].is_set());
        assert_eq!(settings.bindings["hands_free"].current_binding, "fn");
        assert!(settings.bindings["hands_free"].double_tap);
    }

    /// Frozen snapshot of a real v0.9.0-era settings store, as written to
    /// disk. This pins backwards compatibility: it must always parse strictly
    /// (no salvage). Schema migrations may then rewrite fields whose native
    /// meaning changed.
    ///
    /// If a schema change breaks this test, do NOT just update the fixture —
    /// it stands in for the stores on users' machines. Add a
    /// `#[serde(alias)]`/`#[serde(other)]` or a one-time migration in
    /// `apply_settings_migrations` so old values keep loading, and only extend
    /// the fixture alongside that.
    #[test]
    fn frozen_v0_9_store_parses_strictly_then_migrates_the_hands_free_shortcut() {
        // Note "log_level": 2 — the legacy numeric format, kept deliberately.
        let stored: serde_json::Value = serde_json::from_str(
            r##"{
            "settings_schema_version": 1,
            "bindings": {
                "transcribe": {
                    "id": "transcribe",
                    "name": "Transcribe",
                    "description": "Converts your speech into text.",
                    "default_binding": "option+space",
                    "current_binding": "f13"
                },
                "transcribe_with_post_process": {
                    "id": "transcribe_with_post_process",
                    "name": "Transcribe with Post-Processing",
                    "description": "Converts your speech into text and applies AI post-processing.",
                    "default_binding": "option+shift+space",
                    "current_binding": "option+shift+space"
                },
                "cancel": {
                    "id": "cancel",
                    "name": "Cancel",
                    "description": "Cancels the current recording.",
                    "default_binding": "escape",
                    "current_binding": "escape"
                }
            },
            "push_to_talk": false,
            "audio_feedback": true,
            "audio_feedback_volume": 0.8,
            "sound_theme": "pop",
            "start_hidden": false,
            "autostart_enabled": true,
            "update_checks_enabled": true,
            "show_whats_new_on_update": true,
            "whats_new_last_seen_version": "0.9.0",
            "selected_model": "whisper-large-v3-turbo",
            "onboarding_completed": true,
            "always_on_microphone": false,
            "selected_microphone": "MacBook Pro Microphone",
            "clamshell_microphone": null,
            "selected_output_device": null,
            "translate_to_english": false,
            "selected_language": "en",
            "overlay_position": "bottom",
            "debug_mode": false,
            "log_level": 2,
            "custom_words": ["TalkMate", "cjpais"],
            "model_unload_timeout": "min5",
            "word_correction_threshold": 0.18,
            "history_limit": 5,
            "recording_retention_period": "preserve_limit",
            "paste_method": "ctrl_v",
            "clipboard_handling": "dont_modify",
            "auto_submit": false,
            "auto_submit_key": "enter",
            "post_process_enabled": false,
            "post_process_provider_id": "openai",
            "post_process_providers": [
                {
                    "id": "openai",
                    "label": "OpenAI",
                    "base_url": "https://api.openai.com/v1",
                    "allow_base_url_edit": false,
                    "models_endpoint": null,
                    "supports_structured_output": true
                }
            ],
            "post_process_api_keys": { "openai": "" },
            "post_process_models": { "openai": "gpt-4o-mini" },
            "post_process_prompts": [
                { "id": "default", "name": "Default", "prompt": "Clean up the transcript." }
            ],
            "post_process_selected_prompt_id": null,
            "mute_while_recording": false,
            "app_language": "en",
            "experimental_enabled": false,
            "lazy_stream_close": false,
            "keyboard_implementation": "handy_keys",
            "show_tray_icon": true,
            "paste_delay_ms": 60,
            "typing_tool": "auto",
            "external_script_path": null,
            "custom_filler_words": null,
            "transcribe_accelerator": "gpu",
            "ort_accelerator": "auto",
            "transcribe_gpu_device": 0,
            "extra_recording_buffer_ms": 0,
            "vad_enabled": true,
            "overlay_style": "live"
        }"##,
        )
        .expect("fixture is valid JSON");

        let mut settings: AppSettings = serde_json::from_value(stored.clone())
            .expect("a stored v0.9.0 settings object must keep parsing strictly");

        assert_eq!(settings.bindings["transcribe"].current_binding, "f13");
        // Its toggle-mode hotkey becomes a Hands-free shortcut.
        assert!(apply_settings_migrations(&mut settings, &stored));
        assert_eq!(settings.bindings["hands_free"].current_binding, "f13");
        assert_eq!(settings.log_level, LogLevel::Debug);
        assert_eq!(settings.sound_theme, SoundTheme::Pop);
    }

    #[test]
    fn salvage_preserves_valid_fields_when_one_value_is_invalid() {
        let mut stored = default_settings_json();
        let map = stored.as_object_mut().unwrap();
        map.insert("onboarding_completed".into(), serde_json::json!(true));
        // An enum variant this build doesn't know, e.g. written by a newer
        // version before a downgrade.
        map.insert("sound_theme".into(), serde_json::json!("theremin"));
        stored["bindings"]["push_to_talk"]["current_binding"] = serde_json::json!("f13");

        // The unknown variant must make normal parsing fail before we test recovery.
        assert!(serde_json::from_value::<AppSettings>(stored.clone()).is_err());

        let salvaged = salvage_settings(&stored);
        assert!(salvaged.onboarding_completed);
        assert_eq!(salvaged.bindings["push_to_talk"].current_binding, "f13");
        assert_eq!(salvaged.sound_theme, default_sound_theme());
    }

    #[test]
    fn salvage_drops_only_wrong_typed_fields() {
        let mut stored = default_settings_json();
        let map = stored.as_object_mut().unwrap();
        map.insert("paste_delay_ms".into(), serde_json::json!("sixty"));
        map.insert("sound_theme".into(), serde_json::json!("pop"));

        assert!(serde_json::from_value::<AppSettings>(stored.clone()).is_err());

        let salvaged = salvage_settings(&stored);
        assert_eq!(salvaged.paste_delay_ms, default_paste_delay_ms());
        assert_eq!(salvaged.sound_theme, SoundTheme::Pop);
    }

    #[test]
    fn salvage_of_poisoned_bindings_keeps_other_fields() {
        let mut stored = default_settings_json();
        let map = stored.as_object_mut().unwrap();
        // One malformed entry poisons the whole bindings map, but must not
        // take the rest of the settings down with it.
        map.insert(
            "bindings".into(),
            serde_json::json!({ "push_to_talk": { "id": 42 } }),
        );

        assert!(serde_json::from_value::<AppSettings>(stored.clone()).is_err());

        let salvaged = salvage_settings(&stored);
        let defaults = get_default_settings();
        assert_eq!(
            salvaged.bindings["push_to_talk"].current_binding,
            defaults.bindings["push_to_talk"].current_binding
        );
    }

    #[test]
    fn salvage_tolerates_unknown_keys() {
        let mut stored = default_settings_json();
        let map = stored.as_object_mut().unwrap();
        map.insert(
            "field_from_the_future".into(),
            serde_json::json!({ "nested": true }),
        );
        map.insert("onboarding_completed".into(), serde_json::json!(true));

        let salvaged = salvage_settings(&stored);
        assert!(salvaged.onboarding_completed);
    }

    #[test]
    fn salvage_of_non_object_store_falls_back_to_defaults() {
        for stored in [
            serde_json::json!("corrupt"),
            serde_json::json!(null),
            serde_json::json!([1, 2, 3]),
        ] {
            let salvaged = salvage_settings(&stored);
            assert_eq!(
                serde_json::to_value(&salvaged).unwrap(),
                default_settings_json()
            );
        }
    }

    #[test]
    fn default_settings_disable_auto_submit() {
        let settings = get_default_settings();
        assert!(!settings.auto_submit);
        assert_eq!(settings.auto_submit_key, AutoSubmitKey::Enter);
        assert_eq!(
            settings.settings_schema_version,
            CURRENT_SETTINGS_SCHEMA_VERSION
        );
    }

    #[test]
    fn default_overlay_style_is_live_when_overlay_defaults_on() {
        let settings = get_default_settings();
        assert_eq!(settings.overlay_style, OverlayStyle::Live);
        assert!(settings.show_talkmate_bar);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_store_from_before_the_bar_shows_the_capsule() {
        let mut settings = get_default_settings();
        settings.overlay_style = OverlayStyle::None;
        let raw = serde_json::json!({ "selected_model": "", "overlay_style": "none" });

        assert!(apply_settings_migrations(&mut settings, &raw));
        assert_eq!(settings.overlay_style, OverlayStyle::Live);
    }

    #[test]
    fn overlay_migration_keeps_disabled_overlay_off() {
        let mut settings = get_default_settings();

        // Legacy store: overlay was hidden via the retired position "none".
        let raw = serde_json::json!({
            "selected_model": "",
            "overlay_position": "none"
        });

        assert!(apply_settings_migrations(&mut settings, &raw));
        assert_eq!(settings.overlay_style, OverlayStyle::None);
    }

    #[test]
    fn legacy_none_overlay_position_deserializes_to_bottom() {
        // A persisted "none" must not fail the whole settings load; the serde
        // alias folds it onto Bottom (visibility is owned by overlay_style).
        let raw = serde_json::json!({ "overlay_position": "none" });
        let position: OverlayPosition =
            serde_json::from_value(raw.get("overlay_position").unwrap().clone())
                .expect("legacy \"none\" should deserialize, not error");
        assert_eq!(position, OverlayPosition::Bottom);
    }

    #[test]
    fn overlay_migration_promotes_enabled_overlay_to_live() {
        let mut settings = get_default_settings();
        settings.overlay_position = OverlayPosition::Top;
        settings.overlay_style = OverlayStyle::Minimal;

        let raw = serde_json::json!({
            "selected_model": "",
            "overlay_position": "top"
        });

        assert!(apply_settings_migrations(&mut settings, &raw));
        assert_eq!(settings.overlay_style, OverlayStyle::Live);
        assert_eq!(settings.overlay_position, OverlayPosition::Top);
    }

    #[test]
    fn existing_store_without_setup_version_is_blanked() {
        // Salvage starts from defaults, which stamp the current version; the
        // stored keys are what mark this as an existing store.
        let mut settings = get_default_settings();
        let raw = serde_json::json!({ "selected_model": "" });

        assert!(apply_settings_migrations(&mut settings, &raw));
        assert_eq!(settings.update_setup_seen_version, "");
    }

    /// A new install gets MiniDictate 01. A store from before the choice
    /// keeps S1-mini, which it had; a saved choice stays as it is.
    #[test]
    fn a_store_keeps_its_cleanup_model() {
        assert_eq!(
            get_default_settings().cleanup_model,
            CleanupModel::MiniDictate01
        );
        let mut settings = get_default_settings();
        let raw = serde_json::json!({ "selected_model": "" });
        apply_settings_migrations(&mut settings, &raw);
        assert_eq!(settings.cleanup_model, CleanupModel::S1Mini);

        for chosen in ["s1_mini", "emberon_2", "minidictate_01"] {
            let mut stored = default_settings_json();
            stored["cleanup_model"] = serde_json::json!(chosen);
            let mut settings: AppSettings = serde_json::from_value(stored.clone()).unwrap();
            apply_settings_migrations(&mut settings, &stored);
            assert_eq!(serde_json::json!(settings.cleanup_model), chosen);
        }
    }
}
