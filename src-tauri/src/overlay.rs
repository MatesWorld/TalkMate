use crate::input;
use crate::live_transcription::LiveTranscript;
use crate::settings;
use crate::settings::{AppSettings, DictationIndicator, OverlayPosition, OverlayStyle};
use serde::{Deserialize, Serialize};
use specta::Type;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager, PhysicalPosition, PhysicalSize};

#[cfg(not(target_os = "macos"))]
use log::debug;

#[cfg(not(target_os = "macos"))]
use tauri::WebviewWindowBuilder;

#[cfg(target_os = "macos")]
use tauri::{utils::config::BackgroundThrottlingPolicy, WebviewUrl};

#[cfg(target_os = "macos")]
use tauri_nspanel::{tauri_panel, CollectionBehavior, PanelBuilder, PanelLevel, StyleMask};

#[cfg(target_os = "linux")]
use gtk_layer_shell::{Edge, KeyboardMode, Layer, LayerShell};

#[cfg(target_os = "linux")]
use std::env;

#[cfg(target_os = "macos")]
tauri_panel! {
    panel!(RecordingOverlayPanel {
        config: {
            can_become_key_window: false,
            is_floating_panel: true
        }
    })
}

// Native overlay window sizes (logical points). One window is reused for every
// state and resized in `show_overlay_state`; each size need only be at least as
// large as the card it hosts (the card sizes in RecordingOverlay.css). The
// card is CSS-anchored flush to the screen edge, so window height doesn't move
// where the card sits — only OVERLAY_TOP_OFFSET / OVERLAY_BOTTOM_OFFSET do. Keep
// these in sync with the CSS card geometry.
//
// Compact capsule (recording / transcribing / processing) showing the waveform:
// a rounded pill sized to its content and centered in the window. The window is
// wider/taller than the pill so its drop shadow has room. The margin is
// click-through inside the webview (see the pointer-events rules in
// RecordingOverlay.css), but the shown window still catches clicks across its
// whole area on macOS and Windows.
const OVERLAY_WIDTH: f64 = 256.0;
const OVERLAY_HEIGHT: f64 = 54.0;

// The orb capsule: the bare 108px Voice Ring canvas (the ring rests ~64px
// across; the rest is room for its swings), or cancel and accept tucked
// beside it (144x108), with room for the buttons' shadows. The ring has no
// drop shadow, so the window stays tight.
const ORB_WIDTH: f64 = 156.0;
const ORB_HEIGHT: f64 = 112.0;

// Live transcription adds the 320x56 transcript card beneath either capsule,
// with its 8px edge gap and room for its drop shadow.
const LIVE_WIDTH: f64 = 400.0;
const LIVE_CARD_HEIGHT: f64 = 66.0;

/// The capsule window's size: the orb or the waveform pill, with room for the
/// live transcript card beneath it when that shows.
fn capsule_dimensions(settings: &AppSettings) -> (f64, f64) {
    capsule_size(settings, settings.live_transcription)
}

/// The orb or the waveform pill, with room for the card beneath it when
/// `card` shows.
fn capsule_size(settings: &AppSettings, card: bool) -> (f64, f64) {
    let (width, height) = match settings.dictation_indicator {
        DictationIndicator::Orb => (ORB_WIDTH, ORB_HEIGHT),
        DictationIndicator::Capsule => (OVERLAY_WIDTH, OVERLAY_HEIGHT),
    };
    if card {
        (LIVE_WIDTH, height + LIVE_CARD_HEIGHT)
    } else {
        (width, height)
    }
}

/// The Write for me editor's window: the capsule with its editable card
/// beneath it, the same size as the live transcript card.
pub(crate) fn write_editor_size(settings: &AppSettings) -> (f64, f64) {
    capsule_size(settings, true)
}

/// What the TalkMate Bar shows: the small resting pill, the open bar with
/// its buttons, the open bar with a menu above it, or with the Recent
/// Dictations or Clipboard menu, which has room beside it for a row's whole
/// text.
#[derive(Serialize, Deserialize, Type, Clone, Copy, Debug, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum BarLayout {
    Idle,
    Open,
    Menu,
    Recent,
}

impl BarLayout {
    /// The window size (logical) for each layout (`.bar-*` in
    /// RecordingOverlay.css): the idle pill; the five buttons (a 182px row)
    /// with the hint above them; a menu (230px) above the buttons; or the
    /// Recent Dictations or Clipboard menu with room for its preview to the
    /// right (the window stays centered, so
    /// it is wide both ways: hovering never resizes it). Each has
    /// its 8px edge gap and room for the opening overshoot. The window fits
    /// the bar, so the bar blocks no clicks around it.
    ///
    /// On a side of the screen the bar is upright: the buttons stack, and the
    /// hint, the menus and the preview open toward the middle of the screen.
    /// The window stays centered on the dictation button, so it is tall
    /// enough for a menu growing up from the lowest button or down from the
    /// highest.
    fn size(self, position: OverlayPosition) -> (f64, f64) {
        let upright = matches!(position, OverlayPosition::Left | OverlayPosition::Right);
        match (self, upright) {
            (BarLayout::Idle, false) => (72.0, 28.0),
            (BarLayout::Open, false) => (260.0, 80.0),
            (BarLayout::Menu, false) => (260.0, 300.0),
            (BarLayout::Recent, false) => (786.0, 300.0),
            (BarLayout::Idle, true) => (28.0, 72.0),
            (BarLayout::Open, true) => (300.0, 200.0),
            (BarLayout::Menu, true) => (300.0, 360.0),
            (BarLayout::Recent, true) => (560.0, 360.0),
        }
    }
}

/// Whether the overlay rests as the TalkMate Bar between dictations: the bar
/// and the capsule are on, and setup is done. Not on Wayland without layer
/// shell (GNOME): there the overlay is a plain window the compositor places,
/// which is bearable while dictating but not on screen at all times.
pub(crate) fn bar_enabled(settings: &AppSettings) -> bool {
    #[cfg(target_os = "linux")]
    if crate::utils::is_wayland() && !LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
        return false;
    }
    !crate::pause::is_paused()
        && settings.show_talkmate_bar
        && settings.overlay_style != OverlayStyle::None
        && settings.onboarding_completed
}

/// The Copy Fallback Modal shown now holds screenshots, beside Copy, so its
/// card is taller. Set before the modal shows, as is about how many lines
/// its text takes (`lines_of` in write.rs).
pub(crate) static FALLBACK_SCREENSHOTS: AtomicBool = AtomicBool::new(false);
pub(crate) static FALLBACK_LINES: AtomicUsize = AtomicUsize::new(0);

/// The most lines of text the Copy Fallback Modal shows, and Write for me's
/// notices. Longer text scrolls.
pub(crate) const MODAL_LINES: usize = 6;

/// The window of the Copy Fallback Modal and Write for me's cards: the 440px
/// card in 30px shadow margins, tall enough for `lines` lines of text (at
/// least three) and `extra` more pixels. It holds little more than the card,
/// as all of it catches clicks.
fn card_window(lines: usize, extra: f64) -> (f64, f64) {
    const LINE_HEIGHT: f64 = 22.0;
    let more = lines.max(3) - 3;
    (500.0, 232.0 + more as f64 * LINE_HEIGHT + extra)
}

/// Overlay window size (logical) for a given UI state.
fn overlay_dimensions(state: &str, settings: &AppSettings) -> (f64, f64) {
    match state {
        // The 60px thumbnails are taller than Copy, which they sit beside.
        "copy_fallback" => card_window(
            FALLBACK_LINES.load(Ordering::SeqCst).min(MODAL_LINES),
            if FALLBACK_SCREENSHOTS.load(Ordering::SeqCst) {
                28.0
            } else {
                0.0
            },
        ),
        "models_preparing" | "models_ready" => (480.0, 232.0),
        // One-line toasts, 48px high, in 30px shadow margins. The words a
        // vocabulary toast names make it wider.
        "transcription_failure" | "models_failed" => (480.0, 100.0),
        "vocabulary_suggestion" => (640.0, 100.0),
        // This computer's models took over from the paired one, which a long
        // name puts on two lines.
        "took_over" => (480.0, 126.0),
        // Write for me: the capsule while it listens and writes, then its
        // card, which is the Copy Fallback Modal's (see `show_write`).
        "write" => match write_layout() {
            WriteLayout::Capsule { transcript } => capsule_size(settings, transcript),
            WriteLayout::Card {
                lines,
                long_request,
            } => card_window(lines, if long_request { 12.0 } else { 0.0 }),
        },
        _ => capsule_dimensions(settings),
    }
}

static LAST_MIC_LEVEL_EMIT: Mutex<Option<Instant>> = Mutex::new(None);
const EMIT_THROTTLE: Duration = Duration::from_millis(33); // ~30 FPS

#[cfg(target_os = "macos")]
const OVERLAY_TOP_OFFSET: f64 = 46.0;
#[cfg(any(target_os = "windows", target_os = "linux"))]
const OVERLAY_TOP_OFFSET: f64 = 4.0;

// From the bottom of the area the overlay is placed in (overlay_area): above
// the Dock on macOS and the taskbar on Windows, but the screen's own edge on
// Linux, where the offset has to clear a panel itself.
#[cfg(target_os = "macos")]
const OVERLAY_BOTTOM_OFFSET: f64 = 15.0;
#[cfg(target_os = "windows")]
const OVERLAY_BOTTOM_OFFSET: f64 = 0.0;
#[cfg(target_os = "linux")]
const OVERLAY_BOTTOM_OFFSET: f64 = 40.0;

const EXPANDED_CARD_INSET: f64 = 30.0;

/// Where `state` is placed: a Write for me request listens and writes in the
/// Dictation Capsule's own spot, and its cards show where the others do.
fn placement_state(state: &str) -> &str {
    match (state, write_layout()) {
        ("write", WriteLayout::Capsule { .. }) => "recording",
        ("write", WriteLayout::Card { .. }) => "copy_fallback",
        _ => state,
    }
}

/// The edge `state` shows at. Only the TalkMate Bar follows the setting. The
/// Dictation Capsule and the cards always show at the bottom.
fn overlay_side(state: &str, position: OverlayPosition) -> OverlayPosition {
    if state == "bar" {
        position
    } else {
        OverlayPosition::Bottom
    }
}

/// How far in from `side` of its area the overlay window sits for `state`.
fn overlay_edge_offset(state: &str, side: OverlayPosition) -> f64 {
    let expanded_card = matches!(
        state,
        "copy_fallback" | "transcription_failure" | "vocabulary_suggestion" | "took_over" | "write"
    ) || is_model_readiness_state(state);
    match side {
        OverlayPosition::Top => OVERLAY_TOP_OFFSET,
        OverlayPosition::Bottom if expanded_card => {
            // Native places the 232-point window two points above visibleFrame's
            // lower edge. Its 30-point transparent inset puts the card at 32.
            #[cfg(target_os = "macos")]
            {
                32.0 - EXPANDED_CARD_INSET
            }
            #[cfg(any(target_os = "windows", target_os = "linux"))]
            {
                // The card sits where the capsule's 8px edge gap would put it.
                OVERLAY_BOTTOM_OFFSET - (EXPANDED_CARD_INSET - 8.0)
            }
        }
        OverlayPosition::Bottom => OVERLAY_BOTTOM_OFFSET,
        // The bar draws its own 8px edge gap.
        OverlayPosition::Left | OverlayPosition::Right => 0.0,
    }
}

/// A rectangle on a display, in whichever units its caller places windows in.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Area {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

impl Area {
    fn new(position: PhysicalPosition<i32>, size: PhysicalSize<u32>) -> Self {
        Self {
            x: position.x as f64,
            y: position.y as f64,
            width: size.width as f64,
            height: size.height as f64,
        }
    }

    fn scaled(self, factor: f64) -> Self {
        Self {
            x: self.x * factor,
            y: self.y * factor,
            width: self.width * factor,
            height: self.height * factor,
        }
    }
}

/// Top-left of a `width` x `height` window resting against `side` of `area`:
/// `offset` in from that edge, centered along it.
fn origin_in_area(
    area: Area,
    width: f64,
    height: f64,
    side: OverlayPosition,
    offset: f64,
) -> (f64, f64) {
    let centered_x = area.x + (area.width - width) / 2.0;
    let centered_y = area.y + (area.height - height) / 2.0;
    match side {
        OverlayPosition::Top => (centered_x, area.y + offset),
        OverlayPosition::Bottom => (centered_x, area.y + area.height - height - offset),
        OverlayPosition::Left => (area.x + offset, centered_y),
        OverlayPosition::Right => (area.x + area.width - width - offset, centered_y),
    }
}

/// The part of `monitor` the overlay rests against `side` of, in physical
/// pixels.
///
/// Windows: the work area, so the overlay sits beside the taskbar, or the
/// whole screen while an app is full screen and the taskbar is away.
///
/// macOS: the work area (visibleFrame) for Bottom, Left and Right, so the
/// overlay tracks the Dock: beside it when shown, at the screen edge when
/// hidden. Bottom stays centered on the whole screen. This relies on the
/// corrected `work_area.position.y` in Tauri 2.11. Top uses a fixed offset
/// past the menu bar.
///
/// Linux: the whole screen and fixed offsets for Top and Bottom (work_area is
/// unreliable on Wayland), the work area for the sides.
fn overlay_area(monitor: &tauri::Monitor, side: OverlayPosition) -> Area {
    let full = Area::new(*monitor.position(), *monitor.size());
    let work = Area::new(monitor.work_area().position, monitor.work_area().size);
    #[cfg(target_os = "windows")]
    {
        let _ = side;
        if full_screen_app_covers(full) {
            full
        } else {
            work
        }
    }
    #[cfg(target_os = "macos")]
    match side {
        OverlayPosition::Top => full,
        OverlayPosition::Bottom => Area {
            y: work.y,
            height: work.height,
            ..full
        },
        OverlayPosition::Left | OverlayPosition::Right => work,
    }
    #[cfg(target_os = "linux")]
    match side {
        OverlayPosition::Top | OverlayPosition::Bottom => full,
        OverlayPosition::Left | OverlayPosition::Right => work,
    }
}

/// Whether the app in front fills `screen` (physical pixels), which sends the
/// taskbar away. The desktop fills it too, but keeps the taskbar.
#[cfg(target_os = "windows")]
fn full_screen_app_covers(screen: Area) -> bool {
    use windows::Win32::Foundation::RECT;
    use windows::Win32::UI::WindowsAndMessaging::{
        GetClassNameW, GetDesktopWindow, GetForegroundWindow, GetShellWindow, GetWindowRect,
    };

    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.0.is_null() || hwnd == GetShellWindow() || hwnd == GetDesktopWindow() {
            return false;
        }
        // The desktop is one of these while the wallpaper changes.
        let mut class = [0u16; 32];
        let length = GetClassNameW(hwnd, &mut class).max(0) as usize;
        let class = String::from_utf16_lossy(&class[..length]);
        if class == "Progman" || class == "WorkerW" {
            return false;
        }
        let mut rect = RECT::default();
        if GetWindowRect(hwnd, &mut rect).is_err() {
            return false;
        }
        rect.left as f64 <= screen.x
            && rect.top as f64 <= screen.y
            && rect.right as f64 >= screen.x + screen.width
            && rect.bottom as f64 >= screen.y + screen.height
    }
}

/// Configures the edge and offset of a GTK layer surface. gtk-layer-shell
/// commits anchor and margin changes itself, including while the surface is
/// mapped, so changing position does not require a manual hide/show cycle.
/// Anchored to one edge, the surface is centered along it.
#[cfg(target_os = "linux")]
fn configure_layer_shell_position(
    gtk_window: &gtk::ApplicationWindow,
    position: OverlayPosition,
    state: &str,
) {
    let side = overlay_side(state, position);
    let margin = overlay_edge_offset(state, side).round() as i32;
    for (edge, at) in [
        (Edge::Top, OverlayPosition::Top),
        (Edge::Bottom, OverlayPosition::Bottom),
        (Edge::Left, OverlayPosition::Left),
        (Edge::Right, OverlayPosition::Right),
    ] {
        gtk_window.set_anchor(edge, at == side);
        gtk_window.set_layer_shell_margin(edge, if at == side { margin } else { 0 });
    }
}

/// Configures a GTK layer surface before it is shown.
///
/// Tauri's normal `set_size` path calls `gtk_window_resize`, but layer surfaces
/// derive their dimensions from GTK's size request. gtk-layer-shell documents
/// the `set_size_request` + `resize(1, 1)` sequence for forcing a new size.
#[cfg(target_os = "linux")]
fn configure_layer_shell_surface(
    gtk_window: &gtk::ApplicationWindow,
    position: OverlayPosition,
    state: &str,
    width: f64,
    height: f64,
) {
    use gtk::prelude::{GtkWindowExt, WidgetExt};

    configure_layer_shell_position(gtk_window, position, state);

    gtk_window.set_size_request(
        width.round().max(1.0) as i32,
        height.round().max(1.0) as i32,
    );
    gtk_window.resize(1, 1);
}

/// Returns true when the environment variable is set to a truthy value
/// (e.g. "1", "true", "yes", "on").
/// "0", "false", "no", "off" and empty string are treated as falsy (case-insensitive).
/// Returns false when the variable is not set.
#[cfg(target_os = "linux")]
fn env_flag_enabled(name: &str) -> bool {
    match env::var(name) {
        Ok(v) => !matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "" | "0" | "false" | "no" | "off"
        ),
        Err(_) => false,
    }
}

/// Initializes GTK layer shell for Linux overlay window
/// Returns true if layer shell was successfully initialized, false otherwise
#[cfg(target_os = "linux")]
fn init_gtk_layer_shell(overlay_window: &tauri::webview::WebviewWindow) -> bool {
    if env_flag_enabled("TALKMATE_NO_GTK_LAYER_SHELL") {
        debug!("Skipping GTK layer shell init (TALKMATE_NO_GTK_LAYER_SHELL is enabled)");
        return false;
    }

    if !gtk_layer_shell::is_supported() {
        return false;
    }

    // Try to get the GTK window from the Tauri webview
    if let Ok(gtk_window) = overlay_window.gtk_window() {
        gtk_window.init_layer_shell();
        gtk_window.set_layer(Layer::Overlay);
        gtk_window.set_keyboard_mode(KeyboardMode::None);
        gtk_window.set_exclusive_zone(0);

        let overlay_position = settings::get_settings(overlay_window.app_handle()).overlay_position;
        configure_layer_shell_surface(
            &gtk_window,
            overlay_position,
            "recording",
            OVERLAY_WIDTH,
            OVERLAY_HEIGHT,
        );

        let initialized = gtk_window.is_layer_window();
        LAYER_SHELL_ACTIVE.store(initialized, Ordering::SeqCst);
        return initialized;
    }
    false
}

/// Called on the main thread.
///
/// macOS and Windows never hide the overlay window. A hidden overlay is
/// transparent and click-through instead, so the webview keeps the page awake
/// and drawing, and the parked capsule is drawn while transparent, so showing
/// it is a single alpha change. Ordering the macOS panel out made the first
/// frame after idle take up to ~0.7s. On Windows, after a few minutes hidden,
/// ShowWindow alone took ~230ms while WebView2 woke.
///
/// Windows uses native calls only: Tao's show can activate the capsule, and Tao
/// still caches the window as hidden, so any Tao style change would hide it.
pub(crate) fn set_overlay_visible(
    window: &tauri::webview::WebviewWindow,
    visible: bool,
) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    {
        use windows::Win32::Foundation::COLORREF;
        use windows::Win32::UI::WindowsAndMessaging::{
            GetWindowLongW, IsWindowVisible, SetLayeredWindowAttributes, SetWindowLongW,
            ShowWindow, GWL_EXSTYLE, LWA_ALPHA, SW_SHOWNA, WS_EX_LAYERED, WS_EX_TRANSPARENT,
        };

        let hwnd = window.hwnd().map_err(|error| error.to_string())?;
        unsafe {
            // Layered for the window-wide alpha; WS_EX_TRANSPARENT passes clicks
            // through while parked.
            let mut style = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32 | WS_EX_LAYERED.0;
            if visible {
                style &= !WS_EX_TRANSPARENT.0;
            } else {
                style |= WS_EX_TRANSPARENT.0;
            }
            SetWindowLongW(hwnd, GWL_EXSTYLE, style as i32);
            SetLayeredWindowAttributes(hwnd, COLORREF(0), if visible { 255 } else { 0 }, LWA_ALPHA)
                .map_err(|error| error.to_string())?;
            // Also when parking: the window is created hidden, and must be shown
            // (transparent) for WebView2 to keep the page awake.
            if !IsWindowVisible(hwnd).as_bool() {
                let _ = ShowWindow(hwnd, SW_SHOWNA);
            }
        }
        Ok(())
    }
    #[cfg(target_os = "macos")]
    {
        use tauri_nspanel::ManagerExt;
        let app = window.app_handle().clone();
        let label = window.label().to_string();
        let apply = move || {
            let Ok(panel) = app.get_webview_panel(&label) else {
                return;
            };
            panel.set_ignores_mouse_events(!visible);
            panel.set_alpha_value(if visible { 1.0 } else { 0.0 });
            // Also when parking: anything that ordered the panel out (launch,
            // activation policy changes) must not leave WebKit treating it
            // hidden.
            panel.order_front_regardless();
        };
        if visible {
            // Tao queues size and position changes on the main dispatch queue,
            // even from the main thread. Reveal behind them, so the pre-drawn
            // capsule never shows a frame at its parked spot.
            dispatch2::DispatchQueue::main().exec_async(apply);
        } else {
            apply();
        }
        Ok(())
    }
    #[cfg(target_os = "linux")]
    {
        if visible {
            window.show()
        } else {
            window.hide()
        }
        .map_err(|error| error.to_string())
    }
}

/// Reassert topmost on the UI thread after showing the overlay.
/// This is more reliable than Tauri's set_always_on_top which can be overridden
#[cfg(target_os = "windows")]
fn force_overlay_topmost(overlay_window: &tauri::webview::WebviewWindow) {
    use windows::Win32::UI::WindowsAndMessaging::{
        SetWindowPos, HWND_TOPMOST, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_SHOWWINDOW,
    };

    if let Ok(hwnd) = overlay_window.hwnd() {
        unsafe {
            // Force Z-order: make this window topmost without changing size/pos or stealing focus
            let _ = SetWindowPos(
                hwnd,
                Some(HWND_TOPMOST),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            );
        }
    }
}

/// A rect in the cursor's coordinate space, for `is_mouse_within_monitor`.
type CursorRect = (PhysicalPosition<i32>, PhysicalSize<u32>);

pub(crate) fn get_monitor_with_cursor(app_handle: &AppHandle) -> Option<tauri::Monitor> {
    input::get_cursor_position(app_handle)
        .and_then(|cursor| monitor_at(app_handle, cursor))
        .or_else(|| app_handle.primary_monitor().ok().flatten())
}

/// The monitor containing `point`, in cursor space; None if none does.
fn monitor_at(app_handle: &AppHandle, point: (i32, i32)) -> Option<tauri::Monitor> {
    app_handle
        .available_monitors()
        .ok()?
        .into_iter()
        .find(|monitor| {
            let (pos, size) = monitor_in_cursor_space(monitor);
            is_mouse_within_monitor(point, &pos, &size)
        })
}

/// A monitor's bounds in the cursor's coordinate space: physical pixels on
/// Windows (enigo -> GetCursorPos), logical points on macOS/Linux.
pub(crate) fn monitor_in_cursor_space(monitor: &tauri::Monitor) -> CursorRect {
    cursor_bounds(*monitor.position(), *monitor.size(), monitor.scale_factor())
}

fn cursor_bounds(
    position: PhysicalPosition<i32>,
    size: PhysicalSize<u32>,
    scale: f64,
) -> CursorRect {
    if cfg!(target_os = "windows") {
        return (position, size);
    }
    (
        PhysicalPosition::new(
            (position.x as f64 / scale) as i32,
            (position.y as f64 / scale) as i32,
        ),
        PhysicalSize::new(
            (size.width as f64 / scale) as u32,
            (size.height as f64 / scale) as u32,
        ),
    )
}

fn is_mouse_within_monitor(
    mouse_pos: (i32, i32),
    monitor_pos: &PhysicalPosition<i32>,
    monitor_size: &PhysicalSize<u32>,
) -> bool {
    let (mouse_x, mouse_y) = mouse_pos;
    let PhysicalPosition {
        x: monitor_x,
        y: monitor_y,
    } = *monitor_pos;
    let PhysicalSize {
        width: monitor_width,
        height: monitor_height,
    } = *monitor_size;

    mouse_x >= monitor_x
        && mouse_x < (monitor_x + monitor_width as i32)
        && mouse_y >= monitor_y
        && mouse_y < (monitor_y + monitor_height as i32)
}

/// Returns overlay position in logical coordinates (points on macOS), on the
/// display under the cursor: against `state`'s edge of `overlay_area`.
///
/// We must use LogicalPosition (not PhysicalPosition) because Tauri/tao
/// converts PhysicalPosition using the scale factor of the monitor the window
/// is *currently* on, which is wrong when moving cross-monitor. Windows uses
/// `place_windows_overlay` instead (no single logical space across mixed DPI).
fn calculate_overlay_position(
    app_handle: &AppHandle,
    width: f64,
    height: f64,
    state: &str,
) -> Option<(f64, f64)> {
    let state = placement_state(state);
    let monitor = get_monitor_with_cursor(app_handle)?;
    let side = overlay_side(state, settings::get_settings(app_handle).overlay_position);
    let area = overlay_area(&monitor, side).scaled(1.0 / monitor.scale_factor());
    Some(origin_in_area(
        area,
        width,
        height,
        side,
        overlay_edge_offset(state, side),
    ))
}

/// Current overlay window size in logical units (points), for repositioning
/// without assuming a fixed size (compact vs. live vs. a presentation card).
#[cfg(not(target_os = "windows"))]
fn current_overlay_logical_size(window: &tauri::webview::WebviewWindow) -> Option<(f64, f64)> {
    let size = window.inner_size().ok()?;
    let scale = window.scale_factor().ok()?;
    Some((size.width as f64 / scale, size.height as f64 / scale))
}

/// Overlay rectangle (x, y, width, height) against `side` of `area`, both in
/// the destination monitor's physical pixels, so nothing is converted through
/// the window's previous-monitor DPI. The size and `offset` are logical.
#[cfg(target_os = "windows")]
fn windows_overlay_bounds(
    area: Area,
    scale: f64,
    logical_width: f64,
    logical_height: f64,
    side: OverlayPosition,
    offset: f64,
) -> (i32, i32, i32, i32) {
    let width = (logical_width * scale).round().max(1.0);
    let height = (logical_height * scale).round().max(1.0);
    let (x, y) = origin_in_area(area, width, height, side, offset * scale);

    (
        x.round() as i32,
        y.round() as i32,
        width as i32,
        height as i32,
    )
}

/// Where the overlay window goes for `state` on the display under the cursor,
/// in physical pixels: Windows' cursor space.
#[cfg(target_os = "windows")]
fn windows_overlay_target(
    app_handle: &AppHandle,
    logical_width: f64,
    logical_height: f64,
    state: &str,
) -> Option<CursorRect> {
    let state = placement_state(state);
    let monitor = get_monitor_with_cursor(app_handle)?;
    let side = overlay_side(state, settings::get_settings(app_handle).overlay_position);
    Some(windows_overlay_rect(
        overlay_area(&monitor, side),
        monitor.scale_factor(),
        (logical_width, logical_height),
        state,
        side,
    ))
}

#[cfg(target_os = "windows")]
fn windows_overlay_rect(
    area: Area,
    scale: f64,
    (logical_width, logical_height): (f64, f64),
    state: &str,
    side: OverlayPosition,
) -> CursorRect {
    let (x, y, width, height) = windows_overlay_bounds(
        area,
        scale,
        logical_width,
        logical_height,
        side,
        overlay_edge_offset(state, side),
    );
    (
        PhysicalPosition::new(x, y),
        PhysicalSize::new(width as u32, height as u32),
    )
}

/// The area and scale of the display under `cursor`, as `overlay_area` and
/// Tauri give them, but read from Windows on the calling thread: Tauri asks
/// the main thread. None when the cursor is on no display.
#[cfg(target_os = "windows")]
fn windows_area_at(cursor: (i32, i32)) -> Option<(Area, f64)> {
    use windows::Win32::Foundation::{POINT, RECT};
    use windows::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MonitorFromPoint, MONITORINFO, MONITOR_DEFAULTTONULL,
    };
    use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};

    let (x, y) = cursor;
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    let (mut dpi, mut vertical) = (0, 0);
    unsafe {
        let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONULL);
        if monitor.is_invalid() || !GetMonitorInfoW(monitor, &mut info).as_bool() {
            return None;
        }
        GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut vertical).ok()?;
    }
    let area = |rect: RECT| Area {
        x: rect.left as f64,
        y: rect.top as f64,
        width: (rect.right - rect.left) as f64,
        height: (rect.bottom - rect.top) as f64,
    };
    let full = area(info.rcMonitor);
    let area = if full_screen_app_covers(full) {
        full
    } else {
        area(info.rcWork)
    };
    Some((area, f64::from(dpi) / 96.0))
}

/// Moves and sizes the overlay with native SetWindowPos, bypassing tao's
/// current-DPI logical conversion that mislands cross-monitor moves. Returns
/// the bounds set, in physical pixels: Windows' cursor space.
#[cfg(target_os = "windows")]
fn place_windows_overlay(
    app_handle: &AppHandle,
    overlay_window: &tauri::webview::WebviewWindow,
    logical_width: f64,
    logical_height: f64,
    state: &str,
) -> Result<CursorRect, String> {
    use windows::Win32::UI::WindowsAndMessaging::{SetWindowPos, SWP_NOACTIVATE, SWP_NOZORDER};

    let (position, size) = windows_overlay_target(app_handle, logical_width, logical_height, state)
        .ok_or_else(|| "failed to determine the monitor containing the cursor".to_string())?;
    let (x, y, width, height) = (
        position.x,
        position.y,
        size.width as i32,
        size.height as i32,
    );
    let hwnd = overlay_window
        .hwnd()
        .map_err(|error| format!("failed to get overlay window handle: {error}"))?;

    // Twice: a move across a DPI boundary is reflowed by tao's WM_DPICHANGED
    // handler, which clobbers the first placement. The overlay is shown
    // (parked) by then, so the reflow happens during the first call.
    for _ in 0..2 {
        unsafe {
            SetWindowPos(
                hwnd,
                None,
                x,
                y,
                width,
                height,
                SWP_NOACTIVATE | SWP_NOZORDER,
            )
            .map_err(|error| format!("failed to set overlay bounds: {error}"))?;
        }
    }

    log::debug!("windows overlay bounds: x={x} y={y} width={width} height={height}");
    Ok((position, size))
}

/// Where the overlay window would go for `state`, in cursor space, without
/// moving it there.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn overlay_target(
    app_handle: &AppHandle,
    width: f64,
    height: f64,
    state: &str,
) -> Option<CursorRect> {
    #[cfg(target_os = "windows")]
    {
        windows_overlay_target(app_handle, width, height, state)
    }
    #[cfg(target_os = "macos")]
    {
        calculate_overlay_position(app_handle, width, height, state)
            .map(|(x, y)| logical_rect_to_cursor_space(app_handle, x, y, width, height))
    }
}

/// Creates the recording overlay window, hidden until shown (Linux) or parked
/// after launch (Windows, see park_overlay_after_launch)
#[cfg(not(target_os = "macos"))]
pub fn create_recording_overlay(app_handle: &AppHandle) {
    // On Linux (Wayland), monitor detection often fails, but we don't need exact coordinates
    // for Layer Shell as we use anchors. On other platforms, we require a monitor.
    #[cfg(not(target_os = "linux"))]
    {
        let position =
            calculate_overlay_position(app_handle, OVERLAY_WIDTH, OVERLAY_HEIGHT, "recording");
        if position.is_none() {
            debug!("Failed to determine overlay position, not creating overlay window");
            return;
        }
    }

    // Position starts unset — each show (and, on Windows, parking) places the
    // overlay before it becomes visible.
    let builder = WebviewWindowBuilder::new(
        app_handle,
        "recording_overlay",
        tauri::WebviewUrl::App("src/overlay/index.html".into()),
    )
    .title("Recording")
    .resizable(false)
    .inner_size(OVERLAY_WIDTH, OVERLAY_HEIGHT)
    .shadow(false)
    .maximizable(false)
    .minimizable(false)
    .closable(false)
    .accept_first_mouse(true)
    .decorations(false)
    .always_on_top(true)
    .skip_taskbar(true)
    .transparent(true)
    .focusable(false)
    .focused(false)
    .visible(false);

    #[allow(unused_variables)]
    match builder.build() {
        Ok(window) => {
            #[cfg(target_os = "linux")]
            {
                // Try to initialize GTK layer shell, ignore errors if compositor doesn't support it
                if init_gtk_layer_shell(&window) {
                    debug!("GTK layer shell initialized for overlay window");
                } else {
                    debug!("GTK layer shell not available, falling back to regular window");
                }
            }

            debug!("Recording overlay window created successfully (hidden)");
        }
        Err(e) => {
            debug!("Failed to create recording overlay window: {}", e);
        }
    }
}

/// Creates the recording overlay panel, parked (transparent and click-through)
/// until first shown (macOS). See `set_overlay_visible`.
#[cfg(target_os = "macos")]
pub fn create_recording_overlay(app_handle: &AppHandle) {
    if let Some((x, y)) =
        calculate_overlay_position(app_handle, OVERLAY_WIDTH, OVERLAY_HEIGHT, "recording")
    {
        // PanelBuilder creates a Tauri window then converts it to NSPanel.
        // The window remains registered, so get_webview_window() still works.
        match PanelBuilder::<_, RecordingOverlayPanel>::new(app_handle, "recording_overlay")
            .url(WebviewUrl::App("src/overlay/index.html".into()))
            .title("Recording")
            .position(tauri::Position::Logical(tauri::LogicalPosition { x, y }))
            .level(PanelLevel::Status)
            .size(tauri::Size::Logical(tauri::LogicalSize {
                width: OVERLAY_WIDTH,
                height: OVERLAY_HEIGHT,
            }))
            .has_shadow(false)
            .transparent(true)
            .no_activate(true)
            // NSPanel orders itself out when TalkMate deactivates, which would
            // undo parking (and could hide a capsule mid-dictation).
            .hides_on_deactivate(false)
            .corner_radius(0.0)
            .style_mask(StyleMask::empty().borderless().nonactivating_panel())
            // WebKit suspends inactive webviews after a short idle, which
            // delayed show-overlay by ~0.4s on the first hotkey press. The
            // parked page is idle, so keeping it awake costs nothing.
            .with_window(|w| {
                w.decorations(false)
                    .transparent(true)
                    .focusable(false)
                    .background_throttling(BackgroundThrottlingPolicy::Disabled)
            })
            .collection_behavior(
                CollectionBehavior::new()
                    .can_join_all_spaces()
                    .full_screen_auxiliary(),
            )
            .build()
        {
            Ok(panel) => {
                // Parked for real once launch finishes (park_overlay_after_launch).
                panel.set_ignores_mouse_events(true);
                panel.set_alpha_value(0.0);
            }
            Err(e) => {
                log::error!("Failed to create recording overlay panel: {}", e);
            }
        }
    }
}

// The TalkMate Bar's toast window: the app's own toasts (AppToaster, 356px
// wide with a 16px margin) for a delete in a bar menu, up to three stacked,
// at the bottom-right corner of the screen that holds the bar. Its page is
// src/overlay/toast.html. It never takes focus, so the user's typing target
// keeps it. Hidden, it is transparent and click-through on macOS and Windows,
// like the parked overlay, so its page stays awake to hear "bar-delete".
const BAR_TOAST: &str = "bar_toast";
const BAR_TOAST_URL: &str = "src/overlay/toast.html";
const BAR_TOAST_WIDTH: f64 = 388.0;
const BAR_TOAST_HEIGHT: f64 = 280.0;

pub fn create_bar_toast(app_handle: &AppHandle) {
    create_floating_window(
        app_handle,
        BAR_TOAST,
        BAR_TOAST_URL,
        BAR_TOAST_WIDTH,
        BAR_TOAST_HEIGHT,
    );
}

/// Creates a floating window, hidden (Windows, Linux). Not on
/// Wayland without layer shell, where the bar never shows (`bar_enabled`).
#[cfg(not(target_os = "macos"))]
pub(crate) fn create_floating_window(
    app_handle: &AppHandle,
    label: &str,
    url: &str,
    width: f64,
    height: f64,
) {
    #[cfg(target_os = "linux")]
    if crate::utils::is_wayland() && !LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
        return;
    }

    let builder = WebviewWindowBuilder::new(app_handle, label, tauri::WebviewUrl::App(url.into()))
        .title("TalkMate")
        .content_protected(label.starts_with("draw-"))
        .resizable(false)
        .inner_size(width, height)
        .shadow(false)
        .maximizable(false)
        .minimizable(false)
        .closable(false)
        .accept_first_mouse(true)
        .decorations(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .transparent(true)
        .focusable(false)
        .focused(false)
        .visible(false);

    match builder.build() {
        #[allow(unused_variables)]
        Ok(window) => {
            // On a layer shell the compositor places it: the bottom-right
            // corner, with no keyboard focus.
            #[cfg(target_os = "linux")]
            if LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
                if let Ok(gtk_window) = window.gtk_window() {
                    gtk_window.init_layer_shell();
                    gtk_window.set_layer(Layer::Overlay);
                    gtk_window.set_keyboard_mode(KeyboardMode::None);
                    gtk_window.set_exclusive_zone(0);
                    gtk_window.set_anchor(Edge::Bottom, true);
                    gtk_window.set_anchor(Edge::Right, true);
                }
            }
        }
        Err(error) => log::error!("Failed to create the floating window {label}: {error}"),
    }
}

/// Creates a floating panel, transparent and click-through
/// (macOS). A non-activating panel, as the recording overlay.
#[cfg(target_os = "macos")]
pub(crate) fn create_floating_window(
    app_handle: &AppHandle,
    label: &str,
    url: &str,
    width: f64,
    height: f64,
) {
    match PanelBuilder::<_, RecordingOverlayPanel>::new(app_handle, label)
        .url(WebviewUrl::App(url.into()))
        .title("TalkMate")
        .level(PanelLevel::Status)
        .size(tauri::Size::Logical(tauri::LogicalSize { width, height }))
        .has_shadow(false)
        .transparent(true)
        .no_activate(true)
        .hides_on_deactivate(false)
        .corner_radius(0.0)
        .style_mask(StyleMask::empty().borderless().nonactivating_panel())
        .with_window(|w| {
            w.decorations(false)
                .transparent(true)
                .focusable(false)
                .accept_first_mouse(true)
                .background_throttling(BackgroundThrottlingPolicy::Disabled)
        })
        .collection_behavior(
            CollectionBehavior::new()
                .can_join_all_spaces()
                .full_screen_auxiliary(),
        )
        .build()
    {
        Ok(panel) => {
            panel.set_ignores_mouse_events(true);
            panel.set_alpha_value(0.0);
        }
        Err(error) => log::error!("Failed to create the floating panel {label}: {error}"),
    }
}

/// Shows the TalkMate Bar's toast window at the bottom-right corner of the
/// screen that holds the bar, without focus, or hides it.
pub fn set_bar_toast_shown(app_handle: &AppHandle, shown: bool) {
    let handle = app_handle.clone();
    let _ = app_handle.run_on_main_thread(move || {
        let Some(toast) = handle.get_webview_window(BAR_TOAST) else {
            return;
        };
        if shown {
            place_bar_toast(&handle, &toast);
        }
        let _ = set_overlay_visible(&toast, shown);
    });
}

/// Puts the toast window in the bottom-right corner of the work area (above
/// the taskbar or Dock) of the screen that holds the TalkMate Bar. A layer
/// shell places it itself. Runs on the main thread.
fn place_bar_toast(app_handle: &AppHandle, toast: &tauri::webview::WebviewWindow) {
    #[cfg(target_os = "linux")]
    if LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
        return;
    }
    let Some(monitor) = app_handle
        .get_webview_window("recording_overlay")
        .and_then(|bar| bar.current_monitor().ok().flatten())
        .or_else(|| get_monitor_with_cursor(app_handle))
    else {
        return;
    };
    let work = Area::new(monitor.work_area().position, monitor.work_area().size);
    let scale = monitor.scale_factor();

    // Native, in the destination monitor's physical pixels, as
    // place_windows_overlay does, and topmost again.
    #[cfg(target_os = "windows")]
    {
        use windows::Win32::UI::WindowsAndMessaging::{SetWindowPos, HWND_TOPMOST, SWP_NOACTIVATE};

        let width = (BAR_TOAST_WIDTH * scale).round();
        let height = (BAR_TOAST_HEIGHT * scale).round();
        let x = (work.x + work.width - width).round() as i32;
        let y = (work.y + work.height - height).round() as i32;
        let Ok(hwnd) = toast.hwnd() else {
            return;
        };
        // Twice: a move across a DPI boundary is reflowed by tao.
        for _ in 0..2 {
            unsafe {
                let _ = SetWindowPos(
                    hwnd,
                    Some(HWND_TOPMOST),
                    x,
                    y,
                    width as i32,
                    height as i32,
                    SWP_NOACTIVATE,
                );
            }
        }
    }
    #[cfg(not(target_os = "windows"))]
    {
        let area = work.scaled(1.0 / scale);
        let _ = toast.set_position(tauri::Position::Logical(tauri::LogicalPosition {
            x: area.x + area.width - BAR_TOAST_WIDTH,
            y: area.y + area.height - BAR_TOAST_HEIGHT,
        }));
    }
}

fn show_overlay_state(app_handle: &AppHandle, state: &str) {
    // Whether the overlay shows at all is governed by overlay_style; position
    // only places the TalkMate Bar. Checked here (off the main thread)
    // so the common overlay-disabled case never pays for a main-thread hop.
    let settings = settings::get_settings(app_handle);
    if settings.overlay_style == OverlayStyle::None {
        return;
    }
    // Dictating in setup shows its own Orb, so the capsule stays away there.
    // A failure toast goes all the same: the dictation replaces it.
    if is_capsule_state(state) && crate::window_presentation::setup_has_focus(app_handle) {
        replace_failure_toast(app_handle);
        return;
    }

    show_overlay_presentation(app_handle, state);
}

/// Safety and suggestion presentations are part of the insertion contract, so
/// they remain available even when the recording capsule is disabled.
pub fn show_overlay_presentation(app_handle: &AppHandle, state: &str) {
    // GDK/Xlib and NSScreen queries must stay on the main thread.
    let handle = app_handle.clone();
    let state = state.to_string();
    let _ =
        app_handle.run_on_main_thread(move || show_overlay_state_on_main(&handle, &state, None));
}

#[derive(Serialize, Type, Clone, Debug)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum RecoveryCard {
    CopyFallback {
        text: String,
        screenshots: Vec<crate::managers::history::Screenshot>,
    },
    TranscriptionFailure {
        recording_saved: bool,
    },
}

pub(crate) fn show_recovery(app: &AppHandle, card: RecoveryCard) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let state = match card {
            RecoveryCard::CopyFallback { .. } => "copy_fallback",
            RecoveryCard::TranscriptionFailure { .. } => "transcription_failure",
        };
        show_overlay_state_on_main(&handle, state, Some(card));
    });
}

fn show_overlay_state_on_main(app_handle: &AppHandle, state: &str, recovery: Option<RecoveryCard>) {
    // Size the overlay for this state (compact vs. live), then position it.
    let settings = settings::get_settings(app_handle);
    let (width, height) = overlay_dimensions(state, &settings);
    // The capsule is pre-drawn in the parked overlay, so it shows at once.
    // Not when it takes over from a TalkMate Bar at another edge: the window
    // still shows the bar as it moves to the bottom, so it reveals itself
    // once the capsule is drawn (reveal_overlay), as the cards do.
    let bar_elsewhere =
        OVERLAY_BAR.load(Ordering::SeqCst) && settings.overlay_position != OverlayPosition::Bottom;
    let pre_drawn = is_capsule_state(state) && !bar_elsewhere;
    if let Some(overlay_window) = app_handle.get_webview_window("recording_overlay") {
        // The model readiness card stays up while it updates (preparing to
        // ready), so it doesn't blink. Its failure is a toast in a smaller
        // window, which is shown anew.
        // So does a Write for me card as it goes from listening to its draft.
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        let updating_card = OVERLAY_VISIBLE.load(Ordering::SeqCst)
            && OVERLAY_STATE
                .lock()
                .map(|current| {
                    let current = &current.0;
                    (is_model_readiness_state(state)
                        && is_model_readiness_state(current)
                        && overlay_dimensions(current, &settings) == (width, height))
                        || (state == "write" && *current == "write")
                })
                .unwrap_or(false);
        // Showing the native window can wake its webview before show-overlay
        // arrives. Its first hydration must already see this presentation.
        remember_overlay_shown(state, recovery);
        if is_capsule_state(placement_state(state)) {
            crate::shortcut::hand_over_failure_toast_shortcut();
        } else if !is_failure_toast(state) {
            crate::shortcut::release_failure_toast_shortcut(app_handle);
        }
        // A card reveals itself once drawn (reveal_overlay), which assumes a
        // transparent window, as the parked one is. The bar's is not, nor is
        // a capsule's: resized while visible, its last frame would flash in
        // the card's top-left corner before the card draws.
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        if !pre_drawn && !updating_card {
            let _ = set_overlay_visible(&overlay_window, false);
        }
        // Cards and a capsule taking over from a bar at another edge reveal
        // themselves once drawn, so the parked capsule never flashes.
        let reveal = if pre_drawn || cfg!(target_os = "linux") {
            Reveal::Now
        } else {
            Reveal::WhenDrawn
        };
        place_at_capsule_spot(
            &overlay_window,
            (width, height),
            state,
            settings.overlay_position,
            reveal,
        );

        // Every show carries its generation, including those that supersede
        // a delayed recovery card. A waking page can pull the same snapshot.
        let _ = overlay_window.emit_to("recording_overlay", "show-overlay", overlay_hydration());

        // Timed cards need hover to pause their countdown. Rather than
        // read the NSPanel frame back (Cocoa's bottom-left origin and the stale
        // frame right after set_size make outer_position/outer_size unreliable),
        // cache the SAME rect we compute to place the window: a logical top-left
        // from calculate_overlay_position plus the logical dimensions. This is in
        // points, matching enigo's cursor space on macOS/Linux; on Windows enigo
        // reports physical pixels, so scale the rect up by the monitor factor.
        if has_modal_timer(state) {
            let (w, h) = (width, height);
            if let Some((x, y)) = calculate_overlay_position(app_handle, w, h, state) {
                // Cache the window's logical top-left; the frontend reports the
                // visible card's rect (relative to this origin) via
                // set_modal_hover_rect so the watcher clamps to the card. Seed
                // MODAL_RECT with the full window until that first report lands.
                if let Ok(mut origin) = MODAL_ORIGIN.lock() {
                    *origin = Some((x, y));
                }
                if let Ok(mut rect) = MODAL_RECT.lock() {
                    *rect = Some(logical_rect_to_cursor_space(app_handle, x, y, w, h));
                }
                start_modal_hover_watch(app_handle);
            }
        }
    }
}

/// Convert a logical rect (points, screen space) into the cursor's coordinate
/// space for `is_mouse_within_monitor`: enigo reports logical points on
/// macOS/Linux (compare directly) and physical pixels on Windows (scale up by
/// the cursor monitor's factor).
fn logical_rect_to_cursor_space(
    app_handle: &AppHandle,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
) -> CursorRect {
    #[cfg(target_os = "windows")]
    {
        let scale = get_monitor_with_cursor(app_handle)
            .map(|m| m.scale_factor())
            .unwrap_or(1.0);
        (
            PhysicalPosition::new((x * scale) as i32, (y * scale) as i32),
            PhysicalSize::new((w * scale) as u32, (h * scale) as u32),
        )
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = app_handle;
        (
            PhysicalPosition::new(x as i32, y as i32),
            PhysicalSize::new(w.max(0.0) as u32, h.max(0.0) as u32),
        )
    }
}

/// Update the hover rect to the visible card, whose position the frontend
/// measures relative to the overlay window. Absolute rect = cached window
/// origin + the reported offset. Ignored if no modal origin is cached (the
/// modal isn't showing).
#[allow(clippy::too_many_arguments)]
pub fn set_modal_hover_rect(
    app_handle: &AppHandle,
    left: f64,
    top: f64,
    width: f64,
    height: f64,
    close_left: f64,
    close_top: f64,
    close_width: f64,
    close_height: f64,
) {
    let origin = MODAL_ORIGIN.lock().ok().and_then(|o| *o);
    if let Some((ox, oy)) = origin {
        let rect = logical_rect_to_cursor_space(app_handle, ox + left, oy + top, width, height);
        if let Ok(mut r) = MODAL_RECT.lock() {
            *r = Some(rect);
        }
        if let Ok(mut size) = MODAL_CARD_SIZE.lock() {
            *size = Some((width, height));
        }
        let close_rect = logical_rect_to_cursor_space(
            app_handle,
            ox + close_left,
            oy + close_top,
            close_width,
            close_height,
        );
        if let Ok(mut r) = MODAL_CLOSE_RECT.lock() {
            *r = Some(close_rect);
        }
    }
}

/// While the Copy Fallback Modal is up, poll the global cursor against its cached
/// window rect (~25 Hz) and push hover changes to the frontend as `modal-hover`.
/// Runs off the main thread; the cursor read and event emit are both thread-safe,
/// and the rect is cached so no NSWindow is touched off-thread.
fn start_modal_hover_watch(app_handle: &AppHandle) {
    if MODAL_HOVER_WATCH.swap(true, Ordering::SeqCst) {
        return; // already watching
    }
    let app = app_handle.clone();
    std::thread::spawn(move || {
        let mut last_inside: Option<bool> = None;
        let mut last_close_inside: Option<bool> = None;
        let mut last_point: Option<Option<(i32, i32)>> = None;
        loop {
            let still_open = OVERLAY_VISIBLE.load(Ordering::SeqCst)
                && OVERLAY_STATE
                    .lock()
                    .map(|state| has_modal_timer(&state.0))
                    .unwrap_or(false);
            if !still_open {
                break;
            }
            let cursor = crate::input::get_cursor_position(&app);
            let inside = MODAL_RECT
                .lock()
                .ok()
                .and_then(|rect| *rect)
                .zip(cursor)
                .map(|((pos, size), cursor)| is_mouse_within_monitor(cursor, &pos, &size))
                .unwrap_or(false);
            if last_inside != Some(inside) {
                last_inside = Some(inside);
                let _ = app.emit_to("recording_overlay", "modal-hover", inside);
            }
            let close_inside = MODAL_CLOSE_RECT
                .lock()
                .ok()
                .and_then(|rect| *rect)
                .zip(cursor)
                .map(|((pos, size), cursor)| is_mouse_within_monitor(cursor, &pos, &size))
                .unwrap_or(false);
            if last_close_inside != Some(close_inside) {
                last_close_inside = Some(close_inside);
                let _ = app.emit_to("recording_overlay", "modal-close-hover", close_inside);
            }
            // Where the pointer is on the card, in its CSS pixels, for what
            // shows only on hover (the screenshot row's scroll arrows).
            let point = MODAL_RECT
                .lock()
                .ok()
                .and_then(|rect| *rect)
                .zip(cursor)
                .zip(MODAL_CARD_SIZE.lock().ok().and_then(|size| *size))
                .and_then(|(((pos, size), cursor), (width, height))| {
                    is_mouse_within_monitor(cursor, &pos, &size).then(|| {
                        (
                            ((cursor.0 - pos.x) as f64 * width / size.width.max(1) as f64).round()
                                as i32,
                            ((cursor.1 - pos.y) as f64 * height / size.height.max(1) as f64).round()
                                as i32,
                        )
                    })
                });
            if last_point != Some(point) {
                last_point = Some(point);
                let _ = app.emit_to("recording_overlay", "modal-pointer", point);
            }
            std::thread::sleep(std::time::Duration::from_millis(40));
        }
        // Don't leave the countdown paused once the modal is gone.
        let _ = app.emit_to("recording_overlay", "modal-hover", false);
        let _ = app.emit_to("recording_overlay", "modal-close-hover", false);
        let _ = app.emit_to("recording_overlay", "modal-pointer", None::<(i32, i32)>);
        if let Ok(mut r) = MODAL_RECT.lock() {
            *r = None;
        }
        if let Ok(mut size) = MODAL_CARD_SIZE.lock() {
            *size = None;
        }
        if let Ok(mut o) = MODAL_ORIGIN.lock() {
            *o = None;
        }
        if let Ok(mut r) = MODAL_CLOSE_RECT.lock() {
            *r = None;
        }
        MODAL_HOVER_WATCH.store(false, Ordering::SeqCst);
    });
}

/// What the overlay window holds for Write for me: the capsule, with room
/// for the card beneath it when `transcript` shows, or a result or notice
/// that shows about `lines` lines, with a request quoted above it on two
/// lines when `long_request`. Both grow the window (`card_window`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum WriteLayout {
    Capsule { transcript: bool },
    Card { lines: usize, long_request: bool },
}

static WRITE_LAYOUT: Mutex<WriteLayout> = Mutex::new(WriteLayout::Capsule { transcript: false });

fn write_layout() -> WriteLayout {
    WRITE_LAYOUT
        .lock()
        .map(|layout| *layout)
        .unwrap_or(WriteLayout::Capsule { transcript: false })
}

fn has_modal_timer(state: &str) -> bool {
    state == "copy_fallback"
}

/// Shows Write for me in the overlay, laid out as `layout`. It is part of
/// the request's contract (its result), so it shows even when the Dictation
/// Capsule is turned off.
pub fn show_write(app_handle: &AppHandle, layout: WriteLayout) {
    if let Ok(mut current) = WRITE_LAYOUT.lock() {
        *current = layout;
    }
    show_overlay_presentation(app_handle, "write");
}

/// Puts `window`, `width` by `height`, exactly where the Dictation Capsule
/// shows: at the bottom of the display under the cursor. Runs on the main
/// thread.
pub(crate) fn place_like_capsule(
    app_handle: &AppHandle,
    window: &tauri::webview::WebviewWindow,
    width: f64,
    height: f64,
) {
    #[cfg(target_os = "windows")]
    if let Err(error) = place_windows_overlay(app_handle, window, width, height, "recording") {
        log::error!("Failed to place the Write for me editor: {error}");
    }
    #[cfg(not(target_os = "windows"))]
    {
        let _ = window.set_size(tauri::Size::Logical(tauri::LogicalSize { width, height }));
        if let Some((x, y)) = calculate_overlay_position(app_handle, width, height, "recording") {
            let _ = window.set_position(tauri::Position::Logical(tauri::LogicalPosition { x, y }));
        }
    }
}

/// Shows the recording overlay window with fade-in animation
pub fn show_recording_overlay(app_handle: &AppHandle) {
    show_overlay_state(app_handle, "recording");
}

/// Shows the transcribing overlay window
pub fn show_transcribing_overlay(app_handle: &AppHandle) {
    show_overlay_state(app_handle, "transcribing");
}

/// Shows the processing overlay window
pub fn show_processing_overlay(app_handle: &AppHandle) {
    show_overlay_state(app_handle, "processing");
}

fn is_model_readiness_state(state: &str) -> bool {
    matches!(state, "models_preparing" | "models_ready" | "models_failed")
}

/// The one-line "Something went wrong" toasts, which Escape closes.
fn is_failure_toast(state: &str) -> bool {
    matches!(state, "transcription_failure" | "models_failed")
}

pub fn failure_toast_visible() -> bool {
    let current = overlay_hydration();
    current.visible && is_failure_toast(&current.state)
}

/// Takes a failure toast down, and nothing that replaced it.
pub fn hide_failure_toast(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if failure_toast_visible() {
            hide_recording_overlay(&handle);
        }
    });
}

/// Takes a failure toast down for a dictation that shows no capsule. The
/// dictation uses Cancel from here on.
pub fn replace_failure_toast(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if failure_toast_visible() {
            crate::shortcut::hand_over_failure_toast_shortcut();
            hide_recording_overlay(&handle);
        }
    });
}

/// Whether the overlay shows a dictation or a Write for me request that runs.
pub fn capsule_visible() -> bool {
    let current = overlay_hydration();
    current.visible && is_capsule_state(placement_state(&current.state))
}

/// States drawn as the Dictation Capsule rather than a larger presentation.
fn is_capsule_state(state: &str) -> bool {
    matches!(state, "recording" | "transcribing" | "processing")
}

/// Reveals a presentation (`bar` false) or the TalkMate Bar the overlay page
/// has finished drawing. On macOS and Windows the parked overlay only
/// pre-draws the capsule, so the rest stay transparent until the page calls
/// this, as does a capsule that follows a bar at another edge. On Linux they
/// are already shown. A Write for me editor that a presentation takes over
/// from hides only now, beneath it.
pub fn reveal_overlay(app_handle: &AppHandle, bar: bool) {
    let handle = app_handle.clone();
    let _ = app_handle.run_on_main_thread(move || {
        // A hide, show, or rest since the page drew must win over its
        // late reveal.
        let current = if bar {
            OVERLAY_BAR.load(Ordering::SeqCst)
        } else {
            OVERLAY_VISIBLE.load(Ordering::SeqCst)
        };
        if !current {
            return;
        }
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        {
            let Some(window) = handle.get_webview_window("recording_overlay") else {
                return;
            };
            if set_overlay_visible(&window, true).is_err() {
                return;
            }
            // The bar stays on screen, so keep it above other topmost
            // windows, as every show does.
            #[cfg(target_os = "windows")]
            force_overlay_topmost(&window);
        }
        if bar || !OVERLAY_STATE.lock().is_ok_and(|state| state.0 == "write") {
            return;
        }
        // macOS queues the reveal (set_overlay_visible), so queue behind it.
        #[cfg(target_os = "macos")]
        dispatch2::DispatchQueue::main().exec_async(move || crate::write::overlay_drawn(&handle));
        #[cfg(not(target_os = "macos"))]
        crate::write::overlay_drawn(&handle);
    });
}

enum Reveal {
    Rest,
    Now,
    WhenDrawn,
}

/// Sizes and positions the overlay on the main thread. The resting bar
/// uses the returned rectangle for its hover watcher on macOS and Windows.
fn place_at_capsule_spot(
    window: &tauri::webview::WebviewWindow,
    (width, height): (f64, f64),
    state: &str,
    _edge: OverlayPosition,
    reveal: Reveal,
) -> Option<CursorRect> {
    let app_handle = window.app_handle();
    #[cfg(target_os = "linux")]
    if LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
        match window.gtk_window() {
            Ok(gtk_window) => {
                configure_layer_shell_surface(&gtk_window, _edge, state, width, height)
            }
            Err(error) => log::error!("Failed to access GTK overlay window: {error}"),
        }
        if matches!(reveal, Reveal::Now) {
            let _ = set_overlay_visible(window, true);
        }
        return None;
    }

    let size_started = Instant::now();
    #[cfg(not(target_os = "windows"))]
    let _ = window.set_size(tauri::Size::Logical(tauri::LogicalSize { width, height }));
    let size_elapsed = size_started.elapsed();

    let pos_started = Instant::now();
    #[cfg(not(target_os = "windows"))]
    let position = calculate_overlay_position(app_handle, width, height, state);
    let pos_calc_elapsed = pos_started.elapsed();
    let set_pos_started = Instant::now();
    #[cfg(not(target_os = "windows"))]
    let rect = position.map(|(x, y)| {
        let _ = window.set_position(tauri::Position::Logical(tauri::LogicalPosition { x, y }));
        logical_rect_to_cursor_space(app_handle, x, y, width, height)
    });
    #[cfg(target_os = "windows")]
    let rect = place_windows_overlay(app_handle, window, width, height, state)
        .map_err(|error| log::error!("Failed to place recording overlay: {error}"))
        .ok();
    let set_pos_elapsed = set_pos_started.elapsed();

    if !matches!(reveal, Reveal::Rest) {
        let show_started = Instant::now();
        if matches!(reveal, Reveal::Now) {
            let _ = set_overlay_visible(window, true);
        }
        let show_elapsed = show_started.elapsed();
        #[cfg(target_os = "windows")]
        force_overlay_topmost(window);
        log::debug!(
            "overlay '{}': set_size={:?} pos_calc={:?} set_pos={:?} show={:?}",
            state,
            size_elapsed,
            pos_calc_elapsed,
            set_pos_elapsed,
            show_elapsed
        );
    }
    rect
}

/// Makes the overlay transparent at the capsule's size and asks the page
/// to draw the resting capsule into it, so the next hotkey press only has to
/// make it opaque (macOS and Windows). Runs on the main thread.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn park_overlay(window: &tauri::webview::WebviewWindow) {
    let _ = set_overlay_visible(window, false);
    // Wait where the next capsule will most likely appear, at its size.
    let settings = settings::get_settings(window.app_handle());
    place_at_capsule_spot(
        window,
        capsule_dimensions(&settings),
        "recording",
        settings.overlay_position,
        Reveal::Rest,
    );
}

/// Puts the overlay at rest between dictations: the TalkMate Bar when it's on,
/// otherwise parked (macOS, Windows) or hidden (Linux). The page learns which
/// from `overlay-parked`. Runs on the main thread.
fn rest_overlay(window: &tauri::webview::WebviewWindow) {
    let app_handle = window.app_handle();
    let bar = bar_enabled(&settings::get_settings(app_handle));
    let was_bar = OVERLAY_BAR.swap(bar, Ordering::SeqCst);
    // A late hide from the preceding fade must not clear the resting bar.
    let presentation = (OVERLAY_GENERATION.fetch_add(1, Ordering::SeqCst) + 1) as u32;
    if bar {
        // On macOS and Windows the bar stays transparent until the page has
        // drawn it (reveal_overlay), so the parked capsule never flashes.
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        let _ = set_overlay_visible(window, false);
        place_bar(window, BarLayout::Idle);
        #[cfg(target_os = "linux")]
        let _ = set_overlay_visible(window, true);
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        start_bar_hover_watch(app_handle);
    } else {
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        park_overlay(window);
        #[cfg(target_os = "linux")]
        let _ = set_overlay_visible(window, false);
    }
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    {
        OVERLAY_PARKED.store(true, Ordering::SeqCst);
        let _ = window.emit("overlay-parked", (presentation, bar));
    }
    // Linux has no parked capsule: its hidden page draws nothing, so the
    // window never shows a stale capsule before a card.
    #[cfg(target_os = "linux")]
    if bar {
        let _ = window.emit("overlay-parked", (presentation, true));
    } else if was_bar {
        let _ = window.emit("hide-overlay", presentation);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = was_bar;
}

/// Sizes the resting TalkMate Bar's window for `layout` on the display under
/// the cursor, and remembers where it is for the hover watcher (macOS,
/// Windows). Runs on the main thread.
fn place_bar(window: &tauri::webview::WebviewWindow, layout: BarLayout) {
    let edge = settings::get_settings(window.app_handle()).overlay_position;
    let size = layout.size(edge);
    let rect = place_at_capsule_spot(window, size, "bar", edge, Reveal::Rest);
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    if let Ok(mut current) = BAR_PLACEMENT.lock() {
        *current = Some(BarPlacement {
            layout,
            size,
            #[cfg(target_os = "windows")]
            edge,
            rect,
        });
    }
    #[cfg(target_os = "linux")]
    let _ = rect;
}

/// Places the resting TalkMate Bar again once its spot has moved: the cursor
/// went to another display (the bar follows it, as Wispr Flow's does), or the
/// taskbar or Dock came or went, as when an app enters or leaves full screen.
/// Called by the hover watcher.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn keep_bar_in_place(app_handle: &AppHandle) {
    let handle = app_handle.clone();
    let _ = app_handle.run_on_main_thread(move || {
        if !OVERLAY_BAR.load(Ordering::SeqCst) {
            return;
        }
        let Some(placement) = BAR_PLACEMENT.lock().ok().and_then(|current| *current) else {
            return;
        };
        // Stays put while the cursor reads as on no display.
        if input::get_cursor_position(&handle)
            .and_then(|cursor| monitor_at(&handle, cursor))
            .is_none()
        {
            return;
        }
        let target = overlay_target(&handle, placement.size.0, placement.size.1, "bar");
        if target.is_none() || target == placement.rect {
            return;
        }
        if let Some(window) = handle.get_webview_window("recording_overlay") {
            place_bar(&window, placement.layout);
        }
    });
}

/// Resizes the resting TalkMate Bar for the layout its page is about to draw.
pub fn set_bar_layout(app_handle: &AppHandle, layout: BarLayout) {
    let handle = app_handle.clone();
    let _ = app_handle.run_on_main_thread(move || {
        // A dictation may have taken the bar's place since the page asked.
        if !OVERLAY_BAR.load(Ordering::SeqCst) {
            return;
        }
        if let Some(window) = handle.get_webview_window("recording_overlay") {
            place_bar(&window, layout);
        }
    });
}

/// How long the bar's watcher waits before it reads the cursor again.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn bar_poll(over_bar: bool, still_for: Duration) -> Duration {
    Duration::from_millis(if !over_bar && still_for >= Duration::from_secs(1) {
        150
    } else {
        50
    })
}

/// While the TalkMate Bar rests, polls the global cursor (~20 Hz, slower while
/// it is still and elsewhere): pushes where it is over the bar to the page as
/// `bar-pointer` (null once it leaves), since the non-activating macOS panel
/// gets no hover events, and keeps the bar in its place as the cursor changes
/// display or the taskbar or Dock comes and goes. Linux has no watcher:
/// Wayland reports no cursor, and the page's own hover events work there. Each
/// rest starts a new watcher, which retires the previous one.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn start_bar_hover_watch(app_handle: &AppHandle) {
    use std::time::{Duration, Instant};
    // How often the bar's place is checked: on macOS, a hop to the main thread.
    const PLACE_INTERVAL: Duration = Duration::from_millis(300);
    let generation = BAR_WATCH_GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
    let app = app_handle.clone();
    std::thread::spawn(move || {
        let mut last_point: Option<Option<BarPoint>> = None;
        let mut last_placed: Option<Instant> = None;
        let mut last_cursor = None;
        let mut last_moved = Instant::now();
        while OVERLAY_BAR.load(Ordering::SeqCst)
            && BAR_WATCH_GENERATION.load(Ordering::SeqCst) == generation
        {
            let placement = BAR_PLACEMENT.lock().ok().and_then(|current| *current);
            let mut over_bar = false;
            if let Some(cursor) = crate::input::get_cursor_position(&app) {
                if last_cursor != Some(cursor) {
                    last_cursor = Some(cursor);
                    last_moved = Instant::now();
                }
                let point = placement.and_then(|p| p.point(cursor));
                over_bar = point.is_some();
                if last_point != Some(point) {
                    last_point = Some(point);
                    let _ = app.emit_to("recording_overlay", "bar-pointer", point);
                }
                if last_placed.is_none_or(|at| at.elapsed() >= PLACE_INTERVAL) {
                    last_placed = Some(Instant::now());
                    // Windows can tell here that the bar is still in place,
                    // so the main thread is asked only when it may not be.
                    #[cfg(target_os = "windows")]
                    let in_place = placement
                        .zip(windows_area_at(cursor))
                        .is_some_and(|(placement, (area, scale))| placement.fits(area, scale));
                    #[cfg(not(target_os = "windows"))]
                    let in_place = false;
                    if !in_place {
                        keep_bar_in_place(&app);
                    }
                }
            }
            std::thread::sleep(bar_poll(over_bar, last_moved.elapsed()));
        }
    });
}

/// Rests the overlay once launch finishes, so even the first hotkey press finds
/// the window shown. Called from RunEvent::Ready on the main thread.
#[cfg(any(target_os = "windows", target_os = "linux"))]
pub fn park_overlay_after_launch(app_handle: &AppHandle) {
    // Shown transparent, so WebView2 keeps its page awake (Windows).
    #[cfg(target_os = "windows")]
    if let Some(toast) = app_handle.get_webview_window(BAR_TOAST) {
        let _ = set_overlay_visible(&toast, false);
    }
    if OVERLAY_VISIBLE.load(Ordering::SeqCst) {
        return;
    }
    if let Some(window) = app_handle.get_webview_window("recording_overlay") {
        rest_overlay(&window);
    }
}

/// Parks the panel once launch finishes. It is created during setup, when
/// ordering it in does not stick, and the window server only counts a
/// transparent panel as on screen after it has been opaque once. So it is made
/// opaque while the page is still empty (nothing is drawn before parking), then
/// parked on a later main-loop pass. Called from RunEvent::Ready on the main
/// thread.
#[cfg(target_os = "macos")]
pub fn park_overlay_after_launch(app_handle: &AppHandle) {
    use tauri_nspanel::ManagerExt;
    // The toast panel is parked the same way. Its page draws nothing until a
    // toast shows, so its opaque frame is empty.
    if let Ok(toast) = app_handle.get_webview_panel(BAR_TOAST) {
        toast.set_ignores_mouse_events(true);
        toast.set_alpha_value(1.0);
        toast.order_front_regardless();
        let handle = app_handle.clone();
        std::thread::spawn(move || {
            let app = handle.clone();
            let _ = handle.run_on_main_thread(move || {
                if let Some(toast) = app.get_webview_window(BAR_TOAST) {
                    let _ = set_overlay_visible(&toast, false);
                }
            });
        });
    }
    if OVERLAY_VISIBLE.load(Ordering::SeqCst) {
        return;
    }
    let Ok(panel) = app_handle.get_webview_panel("recording_overlay") else {
        return;
    };
    panel.set_ignores_mouse_events(true);
    panel.set_alpha_value(1.0);
    panel.order_front_regardless();
    // run_on_main_thread runs inline when called on the main thread; hop off
    // it so the opaque frame is committed before the panel turns transparent.
    let handle = app_handle.clone();
    std::thread::spawn(move || {
        let app = handle.clone();
        let _ = handle.run_on_main_thread(move || {
            if OVERLAY_VISIBLE.load(Ordering::SeqCst) {
                return;
            }
            if let Some(window) = app.get_webview_window("recording_overlay") {
                rest_overlay(&window);
            }
        });
    });
}

/// A blocked hotkey always gets feedback, even if recording visuals are disabled.
pub fn show_model_readiness_overlay(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || present_model_readiness_on_main(&handle));
}

pub fn model_readiness_overlay_visible() -> bool {
    let current = overlay_hydration();
    current.visible && is_model_readiness_state(&current.state)
}

/// Preparation only updates a modal the user has already requested.
pub fn refresh_model_readiness_overlay(app: &AppHandle) {
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        if model_readiness_overlay_visible() {
            present_model_readiness_on_main(&handle);
        }
    });
}

fn present_model_readiness_on_main(app: &AppHandle) {
    use crate::model_readiness::{DictationReadiness, ModelReadiness};
    let status = app.state::<std::sync::Arc<ModelReadiness>>().status(app);
    let state = match status {
        DictationReadiness::Preparing => "models_preparing",
        DictationReadiness::Ready => "models_ready",
        DictationReadiness::Failed => "models_failed",
    };
    // Read the latest status on the UI thread so a fast load cannot leave a
    // delayed "getting ready" presentation behind after completion.
    show_overlay_state_on_main(app, state, None);
    if status == DictationReadiness::Ready {
        let generation = OVERLAY_GENERATION.load(Ordering::SeqCst);
        let handle = app.clone();
        tauri::async_runtime::spawn(async move {
            // Long enough for the loader to sew its remaining stitches (StitchLoader.tsx).
            tokio::time::sleep(std::time::Duration::from_millis(800)).await;
            let app = handle.clone();
            let _ = handle.run_on_main_thread(move || {
                // Never dismiss a newer recording, retry, or presentation.
                if OVERLAY_GENERATION.load(Ordering::SeqCst) == generation
                    && overlay_hydration().state == "models_ready"
                {
                    hide_recording_overlay(&app);
                }
            });
        });
    }
}

/// Updates the overlay window position based on current settings
pub fn update_overlay_position(app_handle: &AppHandle) {
    // Positioning queries monitors/cursor (GDK/Xlib on Linux) and moves the
    // window, so it must run on the main thread — see show_overlay_state.
    let handle = app_handle.clone();
    let _ = app_handle.run_on_main_thread(move || update_overlay_position_on_main(&handle));
}

fn update_overlay_position_on_main(app_handle: &AppHandle) {
    if let Some(overlay_window) = app_handle.get_webview_window("recording_overlay") {
        // Rest again, so the waiting capsule or bar takes the new place and
        // style, or the bar appears or goes.
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        if OVERLAY_PARKED.load(Ordering::SeqCst) {
            rest_overlay(&overlay_window);
            return;
        }
        #[cfg(target_os = "linux")]
        if !OVERLAY_VISIBLE.load(Ordering::SeqCst) {
            rest_overlay(&overlay_window);
            return;
        }
        let state = OVERLAY_STATE
            .lock()
            .ok()
            .map(|value| value.0.clone())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| "recording".to_string());

        #[cfg(target_os = "linux")]
        if LAYER_SHELL_ACTIVE.load(Ordering::SeqCst) {
            let position = settings::get_settings(app_handle).overlay_position;
            match overlay_window.gtk_window() {
                Ok(gtk_window) => configure_layer_shell_position(&gtk_window, position, &state),
                Err(error) => log::error!("Failed to access GTK overlay window: {error}"),
            }
            return;
        }

        #[cfg(target_os = "windows")]
        {
            let (width, height) = overlay_dimensions(&state, &settings::get_settings(app_handle));
            if let Err(error) =
                place_windows_overlay(app_handle, &overlay_window, width, height, &state)
            {
                log::error!("Failed to update recording overlay position: {error}");
            }
        }

        #[cfg(not(target_os = "windows"))]
        {
            // Use the window's current size so centering stays correct whether the
            // overlay is in compact or live layout.
            let (width, height) = current_overlay_logical_size(&overlay_window)
                .unwrap_or((OVERLAY_WIDTH, OVERLAY_HEIGHT));
            if let Some((x, y)) = calculate_overlay_position(app_handle, width, height, &state) {
                let _ = overlay_window
                    .set_position(tauri::Position::Logical(tauri::LogicalPosition { x, y }));
            }
        }
    }
}

/// Resizes the waiting capsule for a changed look or live transcription, and
/// has the overlay page lay itself out again. A capsule or card on screen keeps
/// its layout: parking after it hides, or the next show, picks up the change.
pub fn refresh_capsule_layout(app_handle: &AppHandle) {
    if OVERLAY_VISIBLE.load(Ordering::SeqCst) {
        return;
    }
    update_overlay_position(app_handle);
    let _ = app_handle.emit_to("recording_overlay", "capsule-layout-changed", ());
}

/// Updates the live transcript beneath the Dictation Capsule.
pub(crate) fn emit_live_transcript(app_handle: &AppHandle, transcript: &LiveTranscript) {
    let _ = app_handle.emit_to("recording_overlay", "live-transcript", transcript);
}

/// Hides the recording overlay window with fade-out animation
pub fn hide_recording_overlay(app_handle: &AppHandle) {
    // The resting bar is not a presentation to hide (a cancel with nothing
    // running, say). Hiding it would blank it until it rests again.
    if OVERLAY_BAR.load(Ordering::SeqCst) {
        crate::actions::present_unsaved_dictation_soon(app_handle);
        return;
    }
    // The overlay is no longer meant to be visible; clear the pull-state now so a
    // webview waking mid-hide doesn't re-hydrate a stale capsule.
    let generation = {
        let mut current = OVERLAY_STATE.lock().unwrap_or_else(|e| e.into_inner());
        OVERLAY_VISIBLE.store(false, Ordering::SeqCst);
        current.1 = None;
        OVERLAY_GENERATION.fetch_add(1, Ordering::SeqCst) + 1
    };
    OVERLAY_LATCHED.store(false, Ordering::SeqCst);
    crate::shortcut::release_failure_toast_shortcut(app_handle);
    // Always hide the overlay regardless of settings - if setting was changed while recording,
    // we still want to hide it properly
    if let Some(overlay_window) = app_handle.get_webview_window("recording_overlay") {
        // Emit event to trigger fade-out animation
        let _ = overlay_window.emit("hide-overlay", generation as u32);
        // Skip the delayed hide if a newer show lands during the fade.
        let window_clone = overlay_window.clone();
        let handle = app_handle.clone();
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(300));
            // Check and hide on the same thread as shows, so a newer capsule
            // cannot appear between the generation check and the native hide.
            let _ = handle.run_on_main_thread(move || {
                let app = window_clone.app_handle();
                if OVERLAY_GENERATION.load(Ordering::SeqCst) == generation
                    && !crate::actions::present_unsaved_dictation(app)
                    && !crate::insertion::correction::present_pending(app)
                {
                    rest_overlay(&window_clone);
                }
            });
        });
    }
}

// Cached "overlay is enabled" flag, kept in sync with overlay_style. Avoids
// reading the Tauri store on every audio callback (~24 Hz during recording).
// Defaults to false so the audio path doesn't emit until lib.rs::setup
// populates the cache from initial settings.
static OVERLAY_ENABLED: AtomicBool = AtomicBool::new(false);

// The overlay's desired presentation, mirrored here so the webview can *pull*
// it on demand. The webview otherwise learns of a show only via the pushed
// `show-overlay` event, which is lost if the hidden webview's JS was suspended
// at emit time — leaving a shown-but-blank capsule while recording still runs.
// On becoming visible the frontend reads this state and hydrates, so a dropped
// event self-heals (see get_overlay_state).
static OVERLAY_VISIBLE: AtomicBool = AtomicBool::new(false);
static OVERLAY_STATE: Mutex<(String, Option<RecoveryCard>)> = Mutex::new((String::new(), None));
// Whether the current recording is hands-free: started by a toggle shortcut,
// or a hold that was double-tap latched. Drives whether the capsule shows the
// cancel/accept controls (native parity: showsControls = toggle ||
// isDoubleTapLatched). Written by the gesture coordinator, the only place
// that knows which shortcut started the recording.
static OVERLAY_LATCHED: AtomicBool = AtomicBool::new(false);
// The overlay is at rest between dictations on macOS and Windows: waiting
// transparent at capsule size for the page to draw the resting capsule into
// it (see park_overlay), or showing the TalkMate Bar. Never set on Linux.
static OVERLAY_PARKED: AtomicBool = AtomicBool::new(false);
// The overlay rests as the TalkMate Bar (see rest_overlay). Cleared by every
// show, which also retires the bar's hover watcher.
static OVERLAY_BAR: AtomicBool = AtomicBool::new(false);
/// Where the resting bar was last placed, for its hover watcher.
#[cfg(any(target_os = "macos", target_os = "windows"))]
#[derive(Clone, Copy)]
struct BarPlacement {
    layout: BarLayout,
    /// The bar's window, in logical units.
    size: (f64, f64),
    /// The side of the screen it was placed against.
    #[cfg(target_os = "windows")]
    edge: OverlayPosition,
    /// The bar's window, in cursor space.
    rect: Option<CursorRect>,
}

/// The cursor over the bar's window, in the page's CSS pixels: `bar-pointer`.
#[cfg(any(target_os = "macos", target_os = "windows"))]
#[derive(Serialize, Clone, Copy, PartialEq)]
struct BarPoint {
    x: i32,
    y: i32,
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
impl BarPlacement {
    /// Whether the bar is where it belongs on a display with this area.
    #[cfg(target_os = "windows")]
    fn fits(&self, area: Area, scale: f64) -> bool {
        let side = overlay_side("bar", self.edge);
        self.rect == Some(windows_overlay_rect(area, scale, self.size, "bar", side))
    }

    /// Where `cursor` is over the bar's window; None when it is elsewhere.
    fn point(&self, cursor: (i32, i32)) -> Option<BarPoint> {
        let (pos, size) = self.rect?;
        if !is_mouse_within_monitor(cursor, &pos, &size) {
            return None;
        }
        // Scaled from cursor space, which is physical pixels on Windows.
        let (width, height) = self.size;
        Some(BarPoint {
            x: ((cursor.0 - pos.x) as f64 * width / size.width.max(1) as f64).round() as i32,
            y: ((cursor.1 - pos.y) as f64 * height / size.height.max(1) as f64).round() as i32,
        })
    }
}
#[cfg(any(target_os = "macos", target_os = "windows"))]
static BAR_PLACEMENT: Mutex<Option<BarPlacement>> = Mutex::new(None);
// Bumped by each bar hover watcher start; older watchers see it and stop.
#[cfg(any(target_os = "macos", target_os = "windows"))]
static BAR_WATCH_GENERATION: AtomicU64 = AtomicU64::new(0);

// The Copy Fallback Modal pauses its auto-dismiss countdown while the pointer is
// over it. The overlay is a non-activating panel, so the webview never receives
// hover/mouse-move events; instead a short-lived watcher compares the global
// cursor to the modal's window rect and pushes the hover state to the frontend.
static MODAL_HOVER_WATCH: AtomicBool = AtomicBool::new(false);
static MODAL_RECT: Mutex<Option<(PhysicalPosition<i32>, PhysicalSize<u32>)>> = Mutex::new(None);
static MODAL_CLOSE_RECT: Mutex<Option<(PhysicalPosition<i32>, PhysicalSize<u32>)>> =
    Mutex::new(None);
// Logical top-left (points) of the copy-fallback window, so a card rect the
// frontend measures relative to the window can be resolved to screen space.
static MODAL_ORIGIN: Mutex<Option<(f64, f64)>> = Mutex::new(None);
// The card's size in CSS pixels, once the page reports it: MODAL_RECT is
// the card then, not the whole window.
static MODAL_CARD_SIZE: Mutex<Option<(f64, f64)>> = Mutex::new(None);

// Bumped on every show, hide and park. hide_recording_overlay defers the native hide by 300ms
// to let the fade-out play; it captures this value and skips the hide if a newer
// show has since landed, so a rapid re-trigger (finish one dictation, start the
// next within 300ms) can't be hidden out from under itself. Mirrors the native
// app's showGeneration guard.
static OVERLAY_GENERATION: AtomicU64 = AtomicU64::new(0);

/// Snapshot of what the recording overlay should be showing right now, read by
/// the overlay webview on load and when its window becomes visible.
#[derive(Serialize, Type, Clone, Debug)]
pub struct OverlayHydration {
    pub visible: bool,
    pub state: String,
    pub presentation: u32,
    pub recovery: Option<RecoveryCard>,
    pub latched: bool,
    pub parked: bool,
    /// The overlay rests as the TalkMate Bar.
    pub bar: bool,
}

/// Whether the current recording is hands-free, as the gesture coordinator
/// last published it.
pub fn is_hands_free() -> bool {
    OVERLAY_LATCHED.load(Ordering::SeqCst)
}

/// Publish whether the recording is double-tap latched. Stores it for the
/// hydration pull and, on change, emits `overlay-latched` to the capsule so it
/// shows/hides the cancel+accept controls immediately. Called by the gesture
/// coordinator.
pub fn set_overlay_latched(app_handle: &AppHandle, latched: bool) {
    let previous = OVERLAY_LATCHED.swap(latched, Ordering::SeqCst);
    if previous != latched {
        let _ = app_handle.emit_to("recording_overlay", "overlay-latched", latched);
    }
}

/// Record the presentation the overlay was just shown with, so a webview that
/// missed the `show-overlay` event can recover it on wake.
fn remember_overlay_shown(state: &str, recovery: Option<RecoveryCard>) {
    let mut current = OVERLAY_STATE.lock().unwrap_or_else(|e| e.into_inner());
    OVERLAY_VISIBLE.store(true, Ordering::SeqCst);
    OVERLAY_PARKED.store(false, Ordering::SeqCst);
    OVERLAY_BAR.store(false, Ordering::SeqCst);
    OVERLAY_GENERATION.fetch_add(1, Ordering::SeqCst);
    *current = (state.to_string(), recovery);
}

/// Current overlay hydration snapshot for the frontend to pull.
pub fn overlay_hydration() -> OverlayHydration {
    let current = OVERLAY_STATE.lock().unwrap_or_else(|e| e.into_inner());
    OverlayHydration {
        visible: OVERLAY_VISIBLE.load(Ordering::SeqCst),
        state: current.0.clone(),
        presentation: OVERLAY_GENERATION.load(Ordering::SeqCst) as u32,
        recovery: current.1.clone(),
        latched: OVERLAY_LATCHED.load(Ordering::SeqCst),
        parked: OVERLAY_PARKED.load(Ordering::SeqCst),
        bar: OVERLAY_BAR.load(Ordering::SeqCst),
    }
}

/// Tracks whether gtk-layer-shell was successfully initialized (Linux only).
/// Used to skip layer-shell calls when the window is a regular fallback.
#[cfg(target_os = "linux")]
static LAYER_SHELL_ACTIVE: AtomicBool = AtomicBool::new(false);

/// Update the cached overlay-enabled flag. Called from `lib.rs` at
/// startup after settings load, and from `change_overlay_style_setting`
/// whenever the user changes whether the overlay is shown.
pub fn update_overlay_enabled_cache(enabled: bool) {
    OVERLAY_ENABLED.store(enabled, Ordering::Relaxed);
}

fn level_due(last: &mut Option<Instant>, now: Instant) -> bool {
    if last.is_some_and(|at| now.duration_since(at) < EMIT_THROTTLE) {
        return false;
    }
    *last = Some(now);
    true
}

pub fn emit_levels(app_handle: &AppHandle, levels: &[f32]) {
    let overlay_enabled =
        OVERLAY_ENABLED.load(Ordering::Relaxed) || crate::write::listening_for_levels(app_handle);
    let demo_active = crate::actions::ONBOARDING_PRACTICE
        .try_lock()
        .is_ok_and(|round| round.is_some());
    // Setup still needs live levels when the capsule is disabled.
    if !overlay_enabled && !demo_active {
        return;
    }

    // Audio callbacks outpace the UI. Cap updates at ~30 FPS to limit
    // memory growth from repeated `eval_script` calls (tauri-apps/wry#1489).
    if !LAST_MIC_LEVEL_EMIT
        .try_lock()
        .is_ok_and(|mut last| level_due(&mut last, Instant::now()))
    {
        return;
    }

    // Send the same samples to each active display without broadcasting to
    // unrelated webviews. Keep the disabled capsule free of audio events.
    if overlay_enabled {
        let _ = app_handle.emit_to("recording_overlay", "mic-level", levels);
    }
    if demo_active {
        let _ = app_handle.emit_to("setup", "mic-level", levels);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fallback_dimensions(settings: &AppSettings, lines: usize, screenshots: bool) -> (f64, f64) {
        FALLBACK_LINES.store(lines, Ordering::SeqCst);
        FALLBACK_SCREENSHOTS.store(screenshots, Ordering::SeqCst);
        overlay_dimensions("copy_fallback", settings)
    }

    #[test]
    fn copy_fallback_window_reserves_the_native_shadow_margin() {
        let settings = settings::get_default_settings();
        // It grows with its text, up to six lines, and for screenshots.
        for (lines, height) in [(1, 232.0), (3, 232.0), (4, 254.0), (6, 298.0), (40, 298.0)] {
            assert_eq!(
                fallback_dimensions(&settings, lines, false),
                (440.0 + 60.0, height)
            );
            assert_eq!(
                fallback_dimensions(&settings, lines, true),
                (440.0 + 60.0, height + 28.0)
            );
        }
        // One-line toasts sit where the cards do.
        for (state, width) in [
            ("transcription_failure", 480.0),
            ("models_failed", 480.0),
            ("vocabulary_suggestion", 640.0),
        ] {
            assert_eq!(overlay_dimensions(state, &settings), (width, 100.0));
            assert_eq!(
                overlay_edge_offset(state, OverlayPosition::Bottom),
                overlay_edge_offset("copy_fallback", OverlayPosition::Bottom)
            );
        }
        for state in ["models_preparing", "models_ready"] {
            assert_eq!(overlay_dimensions(state, &settings), (420.0 + 60.0, 232.0));
            assert_eq!(
                overlay_edge_offset(state, OverlayPosition::Bottom),
                overlay_edge_offset("copy_fallback", OverlayPosition::Bottom)
            );
        }

        #[cfg(target_os = "macos")]
        assert_eq!(
            overlay_edge_offset("copy_fallback", OverlayPosition::Bottom) + EXPANDED_CARD_INSET,
            32.0
        );
        // 8px above the taskbar (Windows) or 48px above the screen edge (Linux).
        #[cfg(any(target_os = "windows", target_os = "linux"))]
        assert_eq!(
            overlay_edge_offset("copy_fallback", OverlayPosition::Bottom) + EXPANDED_CARD_INSET,
            OVERLAY_BOTTOM_OFFSET + 8.0
        );
    }

    #[test]
    fn write_for_me_listens_in_the_capsules_spot_and_shows_results_as_cards() {
        let mut settings = settings::get_default_settings();
        let set = |layout| *WRITE_LAYOUT.lock().unwrap() = layout;
        for indicator in [DictationIndicator::Orb, DictationIndicator::Capsule] {
            settings.dictation_indicator = indicator;
            for live in [false, true] {
                settings.live_transcription = live;
                set(WriteLayout::Capsule { transcript: live });
                assert_eq!(
                    overlay_dimensions("write", &settings),
                    capsule_dimensions(&settings)
                );
                assert_eq!(placement_state("write"), "recording");
                // The editor always has room for its card.
                assert_eq!(write_editor_size(&settings), capsule_size(&settings, true));
            }
        }
        // Results and notices are the Copy Fallback Modal's size and place,
        // taller by a line for each line past three, and for a request
        // quoted on two lines.
        assert_eq!(placement_state("copy_fallback"), "copy_fallback");
        for (lines, height) in [(1, 232.0), (3, 232.0), (4, 254.0), (10, 386.0)] {
            for (long_request, extra) in [(false, 0.0), (true, 12.0)] {
                set(WriteLayout::Card {
                    lines,
                    long_request,
                });
                assert_eq!(
                    overlay_dimensions("write", &settings),
                    (500.0, height + extra)
                );
                assert_eq!(placement_state("write"), "copy_fallback");
            }
        }
        set(WriteLayout::Capsule { transcript: false });
    }

    #[test]
    fn the_overlay_rests_centered_against_its_edge() {
        let area = Area {
            x: 100.0,
            y: 50.0,
            width: 1000.0,
            height: 600.0,
        };
        let at = |side| origin_in_area(area, 200.0, 100.0, side, 10.0);

        assert_eq!(at(OverlayPosition::Top), (500.0, 60.0));
        assert_eq!(at(OverlayPosition::Bottom), (500.0, 540.0));
        assert_eq!(at(OverlayPosition::Left), (110.0, 300.0));
        assert_eq!(at(OverlayPosition::Right), (890.0, 300.0));
    }

    #[test]
    fn only_the_bar_leaves_the_bottom() {
        for position in [
            OverlayPosition::Top,
            OverlayPosition::Left,
            OverlayPosition::Right,
        ] {
            assert_eq!(overlay_side("bar", position), position);
            for state in ["recording", "copy_fallback", "vocabulary_suggestion"] {
                assert_eq!(overlay_side(state, position), OverlayPosition::Bottom);
            }
        }
    }

    #[test]
    fn monitor_hit_test_uses_half_open_physical_bounds() {
        let position = PhysicalPosition::new(-2560, -200);
        let size = PhysicalSize::new(2560, 1440);

        assert!(is_mouse_within_monitor((-2560, -200), &position, &size));
        assert!(is_mouse_within_monitor((-1, 1239), &position, &size));
        assert!(!is_mouse_within_monitor((0, 0), &position, &size));
        assert!(!is_mouse_within_monitor((-1, 1240), &position, &size));
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_cursor_hit_test_does_not_scale_physical_monitor_bounds() {
        let position = PhysicalPosition::new(1920, 0);
        let size = PhysicalSize::new(3840, 2160);
        let cursor = (5000, 1000);

        let (origin, extent) = cursor_bounds(position, size, 1.5);
        assert_eq!((origin, extent), (position, size));
        assert!(is_mouse_within_monitor(cursor, &origin, &extent));
        assert!(!is_mouse_within_monitor((5760, 1000), &origin, &extent));
    }

    #[test]
    fn level_throttle_measures_elapsed_time_since_the_last_delivery() {
        let start = Instant::now();
        let mut last = None;
        assert!(level_due(&mut last, start));
        assert!(!level_due(&mut last, start + Duration::from_millis(32)));
        assert!(level_due(&mut last, start + Duration::from_millis(33)));
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_overlay_bounds_use_destination_monitor_scale() {
        let area = Area::new(
            PhysicalPosition::new(1920, 0),
            PhysicalSize::new(3840, 2160),
        );
        let bounds = |side, offset| {
            windows_overlay_bounds(area, 1.5, OVERLAY_WIDTH, OVERLAY_HEIGHT, side, offset)
        };

        assert_eq!(bounds(OverlayPosition::Bottom, 40.0), (3648, 2019, 384, 81));
        assert_eq!(bounds(OverlayPosition::Top, 4.0), (3648, 6, 384, 81));
        assert_eq!(bounds(OverlayPosition::Left, 0.0), (1920, 1040, 384, 81));
        assert_eq!(bounds(OverlayPosition::Right, 0.0), (5376, 1040, 384, 81));
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn the_bar_is_placed_again_whenever_its_spot_moves() {
        let area = |x: i32, y: i32, width: u32, height: u32| {
            Area::new(
                PhysicalPosition::new(x, y),
                PhysicalSize::new(width, height),
            )
        };
        let work = area(0, 0, 1920, 1032);
        for edge in [
            OverlayPosition::Top,
            OverlayPosition::Bottom,
            OverlayPosition::Left,
            OverlayPosition::Right,
        ] {
            for layout in [BarLayout::Idle, BarLayout::Open, BarLayout::Recent] {
                let size = layout.size(edge);
                let placed = |rect| BarPlacement {
                    layout,
                    size,
                    edge,
                    rect,
                };
                let bar = placed(Some(windows_overlay_rect(work, 1.0, size, "bar", edge)));
                assert!(bar.fits(work, 1.0));
                // Another display, and another scale.
                assert!(!bar.fits(area(1920, 0, 1920, 1032), 1.0));
                assert!(!bar.fits(area(-2560, -200, 2560, 1392), 1.0));
                assert!(!bar.fits(work, 1.5));
                // A placement that failed is tried again.
                assert!(!placed(None).fits(work, 1.0));
            }
        }
        // An app goes full screen, or the taskbar moves to the left.
        let size = BarLayout::Idle.size(OverlayPosition::Bottom);
        let rect = windows_overlay_rect(work, 1.0, size, "bar", OverlayPosition::Bottom);
        let bar = BarPlacement {
            layout: BarLayout::Idle,
            size,
            edge: OverlayPosition::Bottom,
            rect: Some(rect),
        };
        assert!(!bar.fits(area(0, 0, 1920, 1080), 1.0));
        assert!(!bar.fits(area(48, 0, 1872, 1080), 1.0));
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn the_bar_watcher_slows_only_for_a_still_cursor_elsewhere() {
        let (still, moving) = (Duration::from_secs(1), Duration::from_millis(999));
        assert_eq!(bar_poll(false, still), Duration::from_millis(150));
        assert_eq!(bar_poll(false, moving), Duration::from_millis(50));
        assert_eq!(bar_poll(true, still), Duration::from_millis(50));
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn windows_overlay_bounds_support_negative_monitor_origins() {
        assert_eq!(
            windows_overlay_bounds(
                Area::new(
                    PhysicalPosition::new(-2560, -200),
                    PhysicalSize::new(2560, 1440),
                ),
                1.25,
                LIVE_WIDTH,
                OVERLAY_HEIGHT + LIVE_CARD_HEIGHT,
                OverlayPosition::Bottom,
                40.0,
            ),
            (-1530, 1040, 500, 150)
        );
    }
}
