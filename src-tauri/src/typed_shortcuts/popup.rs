//! A non-activating suggestion owned by the typing thread.

use std::cell::{Cell, RefCell};
use std::mem::size_of;
use std::sync::Once;

use windows::core::{w, Result, BSTR, HSTRING, PCWSTR};
use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Accessibility::{
    NotificationKind_Other, NotificationProcessing_MostRecent, NotifyWinEvent,
    UiaClientsAreListening, UiaHostProviderFromHwnd, UiaRaiseNotificationEvent, HCF_HIGHCONTRASTON,
    HIGHCONTRASTW,
};
use windows::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
use windows::Win32::UI::Shell::{DefSubclassProc, RemoveWindowSubclass, SetWindowSubclass};
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::settings::Theme;

pub(super) enum Action {
    Accept,
    Dismiss,
}

pub(super) struct Popup {
    window: HWND,
    accept: HWND,
    close: HWND,
    theme: Cell<Theme>,
    state: Box<State>,
}

struct State {
    on_action: fn(Action),
    view: RefCell<Option<View>>,
}

const CLASS: PCWSTR = w!("TalkMateShortcutSuggestion");
const ACCEPT: usize = 1;
const CLOSE: usize = 2;

impl Popup {
    pub(super) fn new(on_action: fn(Action)) -> Result<Self> {
        unsafe {
            let instance = GetModuleHandleW(None)?.into();
            static REGISTER: Once = Once::new();
            REGISTER.call_once(|| {
                RegisterClassW(&WNDCLASSW {
                    style: CS_DROPSHADOW,
                    hInstance: instance,
                    lpszClassName: CLASS,
                    lpfnWndProc: Some(window_proc),
                    hCursor: LoadCursorW(None, IDC_HAND).unwrap_or_default(),
                    ..Default::default()
                });
            });
            let window = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                CLASS,
                None,
                WS_POPUP | WS_CLIPCHILDREN,
                0,
                0,
                0,
                0,
                None,
                None,
                Some(instance),
                None,
            )?;
            let mut popup = Self {
                window,
                accept: HWND::default(),
                close: HWND::default(),
                theme: Cell::new(Theme::System),
                state: Box::new(State {
                    on_action,
                    view: RefCell::new(None),
                }),
            };
            popup.accept = popup.button(ACCEPT)?;
            popup.close = popup.button(CLOSE)?;
            Ok(popup)
        }
    }

    unsafe fn button(&self, id: usize) -> Result<HWND> {
        let button = CreateWindowExW(
            WS_EX_NOACTIVATE,
            w!("BUTTON"),
            None,
            WS_VISIBLE | WS_CHILD | WINDOW_STYLE(BS_OWNERDRAW as u32),
            0,
            0,
            0,
            0,
            Some(self.window),
            Some(HMENU(id as _)),
            None,
            None,
        )?;
        // The box stays put even when Popup moves. DestroyWindow removes both
        // children on this same thread before the box is dropped.
        let data = self.state.as_ref() as *const State as usize;
        SetWindowSubclass(button, Some(button_proc), id, data).ok()?;
        Ok(button)
    }

    pub(super) fn set_theme(&self, theme: Theme) {
        self.theme.set(theme);
    }

    pub(super) fn show(
        &self,
        anchor: RECT,
        text: &str,
        space: Option<&str>,
        close_label: &str,
    ) -> bool {
        self.hide();
        let line = text.replace(['\r', '\n', '\t', '\0'], " ");
        unsafe {
            let monitor = MonitorFromRect(&anchor, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !GetMonitorInfoW(monitor, &mut info).as_bool() {
                return false;
            }
            let (mut dpi, mut vertical) = (0, 0);
            if GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut vertical).is_err() {
                dpi = 96;
            }
            let view = View::new(&line, space, self.theme.get(), dpi, info.rcWork);
            let (x, y) = position(anchor, info.rcWork, view.width, view.height, view.px(4));
            let radius = view.px(8);
            let (width, height, split) = (view.width, view.height, view.split);
            let flags = SWP_NOACTIVATE | SWP_NOZORDER;
            if SetWindowPos(self.accept, None, 0, 0, split, height, flags).is_err()
                || SetWindowPos(self.close, None, split, 0, width - split, height, flags).is_err()
            {
                return false;
            }
            // Windows owns the region only on success.
            let region = CreateRoundRectRgn(0, 0, width + 1, height + 1, 2 * radius, 2 * radius);
            if SetWindowRgn(self.window, Some(region), false) == 0 {
                let _ = DeleteObject(region.into());
                return false;
            }
            self.state.view.replace(Some(view));
            let _ = SetWindowTextW(self.accept, &HSTRING::from(&line));
            let _ = SetWindowTextW(self.close, &HSTRING::from(close_label));
            if SetWindowPos(
                self.window,
                Some(HWND_TOPMOST),
                x,
                y,
                width,
                height,
                SWP_SHOWWINDOW | SWP_NOACTIVATE,
            )
            .is_err()
            {
                self.hide();
                return false;
            }
            let _ = RedrawWindow(
                Some(self.window),
                None,
                None,
                RDW_INVALIDATE | RDW_ALLCHILDREN | RDW_UPDATENOW,
            );
            announce(self.accept, &line);
            true
        }
    }

    pub(super) fn hide(&self) {
        if self.state.view.take().is_some() {
            unsafe {
                let _ = ShowWindow(self.window, SW_HIDE);
                let _ = SetWindowTextW(self.accept, w!(""));
            }
        }
    }

    pub(super) fn contains(&self, point: POINT) -> bool {
        unsafe { GetAncestor(WindowFromPoint(point), GA_ROOT) == self.window }
    }
}

impl Drop for Popup {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.window);
        }
    }
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_CLOSE => LRESULT(0), // Lifetime belongs to Popup.
        _ => DefWindowProcW(hwnd, msg, w, l),
    }
}

unsafe extern "system" fn button_proc(
    hwnd: HWND,
    msg: u32,
    w: WPARAM,
    l: LPARAM,
    id: usize,
    data: usize,
) -> LRESULT {
    let state = &*(data as *const State);
    match msg {
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        WM_ERASEBKGND => LRESULT(1),
        // Default BUTTON processing would call SetFocus even with NOACTIVATE.
        // BM_CLICK is the same action invoked through assistive technology.
        WM_LBUTTONDOWN | WM_LBUTTONDBLCLK | BM_CLICK => {
            if IsWindowVisible(hwnd).as_bool() {
                (state.on_action)(if id == CLOSE {
                    Action::Dismiss
                } else {
                    Action::Accept
                });
            }
            LRESULT(0)
        }
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let dc = BeginPaint(hwnd, &mut paint);
            if let Ok(mut view) = state.view.try_borrow_mut() {
                if let Some(view) = view.as_mut() {
                    view.paint(dc, id == CLOSE);
                }
            }
            let _ = EndPaint(hwnd, &paint);
            LRESULT(0)
        }
        WM_NCDESTROY => {
            let _ = RemoveWindowSubclass(hwnd, Some(button_proc), id);
            DefSubclassProc(hwnd, msg, w, l)
        }
        _ => DefSubclassProc(hwnd, msg, w, l),
    }
}

unsafe fn announce(button: HWND, line: &str) {
    if UiaClientsAreListening().as_bool()
        && UiaHostProviderFromHwnd(button)
            .and_then(|provider| {
                UiaRaiseNotificationEvent(
                    &provider,
                    NotificationKind_Other,
                    NotificationProcessing_MostRecent,
                    &BSTR::from(line),
                    &BSTR::from("TalkMate.Shortcut"),
                )
            })
            .is_ok()
    {
        return;
    }
    NotifyWinEvent(
        EVENT_OBJECT_LIVEREGIONCHANGED,
        button,
        OBJID_CLIENT.0,
        CHILDID_SELF as i32,
    );
}

fn position(anchor: RECT, work: RECT, width: i32, height: i32, gap: i32) -> (i32, i32) {
    let below = anchor.bottom + gap;
    let top = if below + height <= work.bottom {
        below
    } else {
        anchor.top - gap - height
    };
    (
        anchor.left.clamp(work.left, work.right - width),
        top.clamp(work.top, work.bottom - height),
    )
}

struct View {
    dpi: u32,
    width: i32,
    height: i32,
    split: i32,
    text: Vec<u16>,
    font: Font,
    key: Option<(Vec<u16>, Font, i32)>,
    colors: Colors,
}

fn pixels(dpi: u32, units: i32) -> i32 {
    (units * dpi as i32 + 48) / 96
}

impl View {
    unsafe fn new(line: &str, space: Option<&str>, theme: Theme, dpi: u32, work: RECT) -> Self {
        let px = |units| pixels(dpi, units);
        let available = work.right - work.left;
        // Only a single, short preview is laid out, even for a long insertion.
        let mut text: Vec<_> = line.encode_utf16().take(1024).collect();
        if matches!(text.last(), Some(0xd800..=0xdbff)) {
            text.pop();
        }
        let font = Font::new(px(14), FW_NORMAL);
        let dc = GetDC(None);
        let text_width = font.measure(dc, &text).min(px(300));
        let key = space.map(|label| {
            let label: Vec<_> = label.encode_utf16().collect();
            let font = Font::new(px(13), FW_MEDIUM);
            let width = (font.measure(dc, &label) + px(16)).min(available / 2);
            (label, font, width)
        });
        ReleaseDC(None, dc);
        let key_width = key.as_ref().map_or(0, |(_, _, width)| width + px(8));
        let width = (px(11) + text_width + key_width + px(39)).min(available);
        Self {
            dpi,
            width,
            height: px(38).min(work.bottom - work.top),
            split: (width - px(35)).max(0),
            text,
            font,
            key,
            colors: Colors::new(theme),
        }
    }

    fn px(&self, units: i32) -> i32 {
        pixels(self.dpi, units)
    }

    unsafe fn paint(&mut self, dc: HDC, close: bool) {
        let saved = SaveDC(dc);
        // Both buttons clip the same rounded surface to their own bounds.
        if close {
            let _ = SetViewportOrgEx(dc, -self.split, 0, None);
        }
        SelectObject(dc, GetStockObject(DC_BRUSH));
        SelectObject(dc, GetStockObject(DC_PEN));
        SetDCBrushColor(dc, self.colors.background);
        SetDCPenColor(dc, self.colors.edge);
        let diameter = self.px(16);
        let _ = RoundRect(dc, 0, 0, self.width, self.height, diameter, diameter);
        SetBkMode(dc, TRANSPARENT);
        let format = DT_SINGLELINE | DT_VCENTER | DT_NOPREFIX | DT_END_ELLIPSIS;
        if close {
            let x = self.width - self.px(19);
            let y = self.height / 2;
            let arm = self.px(4);
            SetDCPenColor(dc, self.colors.muted);
            for side in [-1, 1] {
                let _ = MoveToEx(dc, x - arm, y - side * arm, None);
                let _ = LineTo(dc, x + arm + 1, y + side * (arm + 1));
            }
        } else {
            let mut right = self.width - self.px(39);
            let gap = self.px(8);
            let inset = self.px(9);
            if let Some((label, font, width)) = &mut self.key {
                let mut key = RECT {
                    left: right - *width,
                    top: inset,
                    right,
                    bottom: self.height - inset,
                };
                SetDCPenColor(dc, self.colors.key_edge);
                let _ = RoundRect(dc, key.left, key.top, key.right, key.bottom, gap, gap);
                right = key.left - gap;
                SetTextColor(dc, self.colors.secondary);
                SelectObject(dc, font.0.into());
                DrawTextW(dc, label, &mut key, format | DT_CENTER);
            }
            let mut rect = RECT {
                left: self.px(11),
                top: 0,
                right,
                bottom: self.height,
            };
            SetTextColor(dc, self.colors.text);
            SelectObject(dc, self.font.0.into());
            DrawTextW(dc, &mut self.text, &mut rect, format);
        }
        let _ = RestoreDC(dc, saved);
    }
}

struct Font(HFONT);

impl Font {
    unsafe fn new(height: i32, weight: FONT_WEIGHT) -> Self {
        // Inter ships as web fonts. Use the design system's Windows fallback.
        Self(CreateFontW(
            -height,
            0,
            0,
            0,
            weight.0 as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET,
            Default::default(),
            Default::default(),
            CLEARTYPE_QUALITY,
            0,
            w!("Segoe UI"),
        ))
    }

    unsafe fn measure(&self, dc: HDC, text: &[u16]) -> i32 {
        let previous = SelectObject(dc, self.0.into());
        let mut size = SIZE::default();
        let _ = GetTextExtentPoint32W(dc, text, &mut size);
        SelectObject(dc, previous);
        size.cx
    }
}

impl Drop for Font {
    fn drop(&mut self) {
        unsafe {
            let _ = DeleteObject(self.0.into());
        }
    }
}

// Desktop raised surface, hairlines and text from theme.css, composited over
// the raised surface because GDI takes opaque COLORREFs in BGR order.
struct Colors {
    background: COLORREF,
    edge: COLORREF,
    key_edge: COLORREF,
    text: COLORREF,
    secondary: COLORREF,
    muted: COLORREF,
}

impl Colors {
    unsafe fn new(theme: Theme) -> Self {
        let mut contrast = HIGHCONTRASTW {
            cbSize: size_of::<HIGHCONTRASTW>() as u32,
            ..Default::default()
        };
        if SystemParametersInfoW(
            SPI_GETHIGHCONTRAST,
            contrast.cbSize,
            Some((&mut contrast as *mut HIGHCONTRASTW).cast()),
            Default::default(),
        )
        .is_ok()
            && contrast.dwFlags.contains(HCF_HIGHCONTRASTON)
        {
            let text = COLORREF(GetSysColor(COLOR_WINDOWTEXT));
            return Self {
                background: COLORREF(GetSysColor(COLOR_WINDOW)),
                edge: text,
                key_edge: text,
                text,
                secondary: text,
                muted: text,
            };
        }
        let dark = match theme {
            Theme::Light => false,
            Theme::Dark => true,
            Theme::System => crate::commands::get_system_theme().as_deref() == Some("dark"),
        };
        if dark {
            Self {
                background: COLORREF(0x1d1d20),
                edge: COLORREF(0x343436),
                key_edge: COLORREF(0x4e4e51),
                text: COLORREF(0xfcfcfd),
                secondary: COLORREF(0xd0d0d4),
                muted: COLORREF(0xa5a5a8),
            }
        } else {
            Self {
                background: COLORREF(0xf1f1f1),
                edge: COLORREF(0xd6d6d6),
                key_edge: COLORREF(0xbebebe),
                text: COLORREF(0x1c1c1c),
                secondary: COLORREF(0x606060),
                muted: COLORREF(0x6b6b6b),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Creates only our own window. No real mouse input or focus change.
    #[test]
    #[ignore = "requires an interactive Windows desktop"]
    fn accepts_and_dismisses_without_activating_the_popup() {
        thread_local! { static CLICK: Cell<Option<Action>> = const { Cell::new(None) }; }
        let popup = Popup::new(|action| CLICK.set(Some(action))).unwrap();
        let anchor = RECT {
            left: 20,
            top: 30,
            right: 60,
            bottom: 50,
        };
        for (theme, label) in [(Theme::Light, Some("Space")), (Theme::Dark, None)] {
            popup.set_theme(theme);
            assert!(popup.show(anchor, "sam@example.com", label, "Close"));
            unsafe {
                assert_ne!(GetForegroundWindow(), popup.window);
                assert!(IsWindowVisible(popup.accept).as_bool());
                assert_eq!(
                    popup.state.view.borrow().as_ref().unwrap().key.is_some(),
                    label.is_some()
                );
                SendMessageW(popup.accept, BM_CLICK, None, None);
                assert!(matches!(CLICK.take(), Some(Action::Accept)));
                SendMessageW(popup.close, BM_CLICK, None, None);
                assert!(matches!(CLICK.take(), Some(Action::Dismiss)));
                assert_ne!(GetForegroundWindow(), popup.window);
                popup.hide();
                assert!(!IsWindowVisible(popup.window).as_bool());
            }
        }
    }

    const WORK: RECT = RECT {
        left: -1920,
        top: -100,
        right: 0,
        bottom: 940,
    };

    #[test]
    fn aligns_with_match_on_a_scaled_secondary_monitor() {
        let anchor = RECT {
            left: -800,
            top: 100,
            right: -750,
            bottom: 130,
        };
        let px = |units| pixels(144, units);
        assert_eq!(position(anchor, WORK, px(413), px(38), px(4)), (-800, 136));
    }

    #[test]
    fn flips_above_and_avoids_the_taskbar_and_right_edge() {
        let anchor = RECT {
            left: -40,
            top: 900,
            right: -5,
            bottom: 920,
        };
        assert_eq!(position(anchor, WORK, 413, 38, 4), (-413, 858));
    }

    #[test]
    fn clamps_a_partially_offscreen_match_to_the_work_area() {
        let anchor = RECT {
            left: -2000,
            top: -150,
            right: -1900,
            bottom: -120,
        };
        assert_eq!(position(anchor, WORK, 180, 38, 4), (-1920, -100));
    }
}
