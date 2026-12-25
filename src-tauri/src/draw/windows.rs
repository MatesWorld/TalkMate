//! Reuse the same non-activating panels as the Dictation Capsule. Only the
//! compact tray receives clicks. The drawing layers never do: the pen
//! follows the pointer, so a Shift-click still reaches the app under it.
use super::{keys::Pen, Draw, Tray, TRAY};
use crate::overlay::{create_floating_window, get_monitor_with_cursor, set_overlay_visible};
use tauri::{AppHandle, Emitter, Manager, Monitor, WebviewWindow};

fn panel(app: &AppHandle, label: &str) -> Option<WebviewWindow> {
    if app.get_webview_window(label).is_none() {
        create_floating_window(app, label, "src/overlay/draw.html", 280., 80.);
    }
    app.get_webview_window(label)
}

fn place(window: &WebviewWindow, x: i32, y: i32, width: u32, height: u32, scale: f64) {
    #[cfg(windows)]
    {
        use ::windows::Win32::UI::WindowsAndMessaging::{
            SetWindowPos, HWND_TOPMOST, SWP_NOACTIVATE,
        };
        let _ = scale;
        if let Ok(hwnd) = window.hwnd() {
            // The first move can change DPI and trigger a resize by Tao.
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
    }
    #[cfg(target_os = "macos")]
    {
        let _ = window.set_position(tauri::LogicalPosition::new(
            x as f64 / scale,
            y as f64 / scale,
        ));
        let _ = window.set_size(tauri::LogicalSize::new(
            width as f64 / scale,
            height as f64 / scale,
        ));
    }
}

pub(super) fn prepare(app: &AppHandle, monitors: Vec<Monitor>) {
    let handle = app.clone();
    // WebView2 creates windows on the coordinator thread. AppKit requires
    // the main thread. Geometry and visibility are applied on the main thread.
    let count = monitors.len();
    let create = move |app: &AppHandle| {
        for i in 0..count {
            panel(app, &format!("draw-screen-{i}"));
        }
        panel(app, TRAY);
    };
    #[cfg(windows)]
    create(app);
    let _ = app.run_on_main_thread(move || {
        #[cfg(target_os = "macos")]
        create(&handle);
        let Some(generation) = handle
            .state::<Draw>()
            .session
            .lock()
            .unwrap()
            .as_ref()
            .map(|s| s.generation)
        else {
            return;
        };
        for (i, m) in monitors.iter().enumerate() {
            if let Some(w) = handle.get_webview_window(&format!("draw-screen-{i}")) {
                place(
                    &w,
                    m.position().x,
                    m.position().y,
                    m.size().width,
                    m.size().height,
                    m.scale_factor(),
                );
                let _ = set_overlay_visible(&w, false);
                let _ = w.emit_to(w.label(), "draw-session", generation);
            }
        }
        super::refresh(&handle);
    });
}

pub(super) fn pen(app: &AppHandle, pen: Pen) {
    let down = pen == Pen::Down;
    let handle = app.clone();
    let _ = app.run_on_main_thread(move || {
        let count = handle
            .state::<Draw>()
            .session
            .lock()
            .unwrap()
            .as_ref()
            .filter(|s| s.recording.is_some())
            .map_or(0, |s| s.monitors.len());
        for (label, w) in handle.webview_windows() {
            if let Some(index) = label
                .strip_prefix("draw-screen-")
                .and_then(|s| s.parse::<usize>().ok())
            {
                let active = down && index < count;
                let event = match pen {
                    _ if active => "draw-pen",
                    Pen::Cancel => "draw-cancel",
                    _ => "draw-release",
                };
                let _ = w.emit_to(w.label(), event, ());
                // Keep the click-through canvas visible during the capture flash.
                // Cancel parks the panel when the session ends.
                if pen == Pen::Up {
                    continue;
                }
                #[cfg(windows)]
                {
                    let _ = set_overlay_visible(&w, active);
                    pass_clicks(&w);
                }
                // Both edges must run in order, even when Shift was a quick
                // tap. A queued show after a hide would block the desktop.
                #[cfg(target_os = "macos")]
                {
                    use tauri_nspanel::ManagerExt;
                    if let Ok(panel) = handle.get_webview_panel(&label) {
                        panel.set_ignores_mouse_events(true);
                        panel.set_alpha_value(if active { 1. } else { 0. });
                        if active {
                            panel.order_front_regardless();
                        }
                    }
                }
            }
        }
    });
}

/// Shown or not, a drawing layer lets clicks through. Native calls only:
/// a Tao style change would hide the window (see `set_overlay_visible`).
#[cfg(windows)]
fn pass_clicks(window: &WebviewWindow) {
    use ::windows::Win32::UI::WindowsAndMessaging::{
        GetWindowLongW, SetWindowLongW, GWL_EXSTYLE, WS_EX_TRANSPARENT,
    };
    if let Ok(hwnd) = window.hwnd() {
        unsafe {
            let style = GetWindowLongW(hwnd, GWL_EXSTYLE) as u32 | WS_EX_TRANSPARENT.0;
            SetWindowLongW(hwnd, GWL_EXSTYLE, style as i32);
        }
    }
}

/// Reserve letters in drawing order across displays. A tap or jitter
/// below 16 logical pixels never takes a letter.
#[derive(Default, Clone)]
pub(super) struct Stroke {
    last: Option<(i32, i32)>,
    length: f64,
    pub(super) id: Option<u32>,
}

impl Stroke {
    fn track(&mut self, point: (i32, i32), scale: f64, next: &mut u32) -> Option<u32> {
        if let Some((x, y)) = self.last.replace(point) {
            self.length += f64::from(point.0 - x).hypot(f64::from(point.1 - y)) / scale;
            if self.id.is_none() && self.length >= 16. {
                *next += 1;
                self.id = Some(*next);
            }
        }
        self.id
    }
}

#[test]
fn jitter_skips_letters_and_displays_share_the_sequence() {
    let mut next = 0;
    let mut a = Stroke::default();
    let mut b = Stroke::default();
    assert_eq!(a.track((10, 0), 2., &mut next), None);
    assert_eq!(a.track((40, 0), 2., &mut next), None);
    assert_eq!(b.track((0, 0), 1., &mut next), None);
    assert_eq!(b.track((16, 0), 1., &mut next), Some(1));
    assert_eq!(a.track((42, 0), 2., &mut next), Some(2));
    assert_eq!(b.track((60, 0), 1., &mut next), Some(1));
}

pub(super) fn pointer(app: &AppHandle, (x, y): (i32, i32)) {
    let target = {
        let state = app.state::<Draw>();
        let mut guard = state.session.lock().unwrap();
        let Some(session) = guard.as_mut().filter(|s| s.pen_down) else {
            return;
        };
        session
            .monitors
            .iter()
            .enumerate()
            .find_map(|(i, monitor)| {
                let (origin, size) = crate::overlay::monitor_in_cursor_space(monitor);
                let u = f64::from(x - origin.x) / f64::from(size.width);
                let v = f64::from(y - origin.y) / f64::from(size.height);
                if !(0.0..1.0).contains(&u) || !(0.0..1.0).contains(&v) {
                    return None;
                }
                let scale = f64::from(size.width) * monitor.scale_factor()
                    / f64::from(monitor.size().width);
                let id = session
                    .strokes
                    .get_mut(i)?
                    .track((x, y), scale, &mut session.next);
                Some((i, session.generation, u, v, id, session.next + 1))
            })
    };
    if let Some((i, generation, u, v, id, next)) = target {
        let _ = app.emit_to(
            format!("draw-screen-{i}"),
            "draw-pointer",
            (generation, u, v, id, next),
        );
    }
}

pub(super) fn tray(app: &AppHandle, state: Option<&Tray>) {
    let Some(w) = app.get_webview_window(TRAY) else {
        return;
    };
    let Some(state) = state else {
        let _ = set_overlay_visible(&w, false);
        return;
    };
    if let Some(m) = get_monitor_with_cursor(app) {
        let area = m.work_area();
        let px = |units: f64| (units * m.scale_factor()).round() as u32;
        let (width, height) = if state.expanded {
            (px(520.), px(380.))
        } else if state.permission || state.failed {
            (px(300.), px(156.))
        } else {
            // Keep the window tight around the stack so the desktop remains clickable.
            let count = state.shots.len();
            let badge = if count > 5 { 32. } else { 0. };
            (px(168.), px(14. + count.min(5) as f64 * 100. + badge))
        };
        let width = width.min(area.size.width);
        let height = height.min(area.size.height);
        place(
            &w,
            area.position.x + area.size.width.saturating_sub(width + px(16.)) as i32,
            area.position.y + area.size.height.saturating_sub(height + px(36.)) as i32,
            width,
            height,
            m.scale_factor(),
        );
    }
    let _ = set_overlay_visible(&w, true);
}
