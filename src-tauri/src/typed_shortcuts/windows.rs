//! Windows reports a key before the receiving editor has applied it. Ask a
//! separate UI Automation thread for a bounded caret range after the edit.
//! No character events, document contents or keyboard history are queued.
use super::{
    enabled,
    popup::{Action, Popup},
    Config, TypedShortcutsMode,
};
use std::{
    cell::Cell,
    sync::{
        atomic::{AtomicU32, AtomicU64, Ordering},
        mpsc::{self, Receiver, Sender, SyncSender},
        Arc, OnceLock,
    },
    thread,
    time::Duration,
};
use windows::Win32::{
    Foundation::{LPARAM, LRESULT, POINT, RECT, WPARAM},
    System::{
        Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_MULTITHREADED,
        },
        Threading::GetCurrentThreadId,
    },
    UI::{
        Accessibility::{CUIAutomation8, IUIAutomation},
        Input::KeyboardAndMouse::*,
        WindowsAndMessaging::*,
    },
};

#[path = "editor.rs"]
mod editor;
use editor::Candidate;

const WAKE: u32 = WM_APP + 41;
const REFRESH: u32 = WAKE + 1;
static THREAD: AtomicU32 = AtomicU32::new(0);
static REVISION: AtomicU64 = AtomicU64::new(0);
static WORK: OnceLock<Sender<Request>> = OnceLock::new();

#[derive(Clone, Copy, Debug, PartialEq)]
enum Phase {
    Suggest,
    Expand,
    Undo,
}
#[derive(Clone, Copy, Debug, PartialEq)]
enum Edit {
    Click,
    Space,
    Undo,
}
enum Request {
    Inspect(u64, isize),
    Clear,
    Check(Edit, SyncSender<Option<Insertion>>),
}
struct Insertion {
    remove: u32,
    text: String,
}
enum Update {
    Show(u64, isize, RECT, Arc<Config>, String),
    Clear(u64),
}
thread_local! {
    static ARMED: Cell<Option<(Phase, isize)>> = const { Cell::new(None) };
    static PANEL: std::cell::OnceCell<Popup> = const { std::cell::OnceCell::new() };
}

fn notify(msg: u32) {
    let id = THREAD.load(Ordering::Acquire);
    if id != 0 {
        unsafe {
            let _ = PostThreadMessageW(id, msg, WPARAM(0), LPARAM(0));
        }
    }
}

pub(super) fn refresh() {
    notify(REFRESH);
}

pub(super) fn start() {
    if let Err(err) = thread::Builder::new()
        .name("shortcut-panel".into())
        .spawn(|| {
            if let Err(err) = unsafe { run() } {
                log::warn!("Shortcut suggestions unavailable: {err}");
            }
        })
    {
        log::warn!("Could not start shortcut suggestions: {err}");
    }
}

unsafe fn run() -> anyhow::Result<()> {
    let panel = Popup::new(|action| match action {
        Action::Accept => {
            apply(Edit::Click);
        }
        Action::Dismiss => clear(),
    })?;
    PANEL.with(|p| {
        let _ = p.set(panel);
    });
    let (tx, rx) = mpsc::channel();
    let (ui, updates) = mpsc::channel();
    thread::Builder::new()
        .name("shortcut-caret".into())
        .spawn(move || {
            if CoInitializeEx(None, COINIT_MULTITHREADED).is_err() {
                return;
            }
            if let Ok(automation) =
                CoCreateInstance::<_, IUIAutomation>(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)
            {
                observe(automation, rx, ui);
            }
            CoUninitialize();
        })?;
    let _ = WORK.set(tx);
    THREAD.store(GetCurrentThreadId(), Ordering::Release);
    refresh();
    let mut hooks = None;
    let mut msg = MSG::default();
    while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
        match msg.message {
            REFRESH => {
                clear();
                if enabled().is_none() {
                    if let Some((keys, mouse)) = hooks.take() {
                        let _ = UnhookWindowsHookEx(keys);
                        let _ = UnhookWindowsHookEx(mouse);
                    }
                } else if hooks.is_none() {
                    let keys = SetWindowsHookExW(WH_KEYBOARD_LL, Some(key_event), None, 0)?;
                    let mouse = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_event), None, 0)?;
                    hooks = Some((keys, mouse));
                }
            }
            WAKE => {
                while let Ok(update) = updates.try_recv() {
                    match update {
                        Update::Show(ticket, hwnd, anchor, config, text)
                            if current(ticket, hwnd) =>
                        {
                            let space = config.mode == TypedShortcutsMode::ExpandOnSpace;
                            let shown = PANEL.with(|p| {
                                if let Some(p) = p.get() {
                                    p.set_theme(config.theme);
                                    p.show(
                                        anchor,
                                        &text,
                                        space.then_some(config.space.as_str()),
                                        &config.close,
                                    )
                                } else {
                                    false
                                }
                            });
                            if shown && current(ticket, hwnd) {
                                ARMED.set(Some((
                                    if space { Phase::Expand } else { Phase::Suggest },
                                    hwnd,
                                )));
                            } else {
                                hide();
                            }
                        }
                        Update::Clear(ticket) if ticket == REVISION.load(Ordering::Acquire) => {
                            hide()
                        }
                        _ => {}
                    }
                }
            }
            _ => {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
    Ok(())
}

fn foreground() -> isize {
    unsafe {
        let window = GetForegroundWindow();
        let mut process = 0;
        // A WebView can report the renderer's process instead of TalkMate's.
        if GetWindowThreadProcessId(window, Some(&mut process)) == 0
            || process == std::process::id()
        {
            return 0;
        }
        window.0 as isize
    }
}

fn current(ticket: u64, hwnd: isize) -> bool {
    ticket == REVISION.load(Ordering::Acquire)
        && hwnd != 0
        && foreground() == hwnd
        && enabled().is_some()
}

fn work(request: Request) {
    if let Some(channel) = WORK.get() {
        let _ = channel.send(request);
    }
}

fn hide() {
    ARMED.set(None);
    PANEL.with(|panel| {
        if let Some(panel) = panel.get() {
            panel.hide()
        }
    });
}

fn clear() {
    REVISION.fetch_add(1, Ordering::AcqRel);
    hide();
    work(Request::Clear);
}

unsafe extern "system" fn mouse_event(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code >= 0
        && matches!(
            w.0 as u32,
            WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_MOUSEWHEEL | WM_MOUSEHWHEEL
        )
    {
        let point: POINT = (*(l.0 as *const MSLLHOOKSTRUCT)).pt;
        if !PANEL.with(|p| p.get().is_some_and(|p| p.contains(point))) {
            clear();
        }
    }
    CallNextHookEx(None, code, w, l)
}

fn held(key: VIRTUAL_KEY) -> bool {
    unsafe { GetAsyncKeyState(key.0 as i32) < 0 }
}

unsafe extern "system" fn key_event(code: i32, w: WPARAM, l: LPARAM) -> LRESULT {
    if code >= 0 && matches!(w.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN) {
        let event = &*(l.0 as *const KBDLLHOOKSTRUCT);
        if !event.flags.contains(LLKHF_INJECTED) && key_down(VIRTUAL_KEY(event.vkCode as u16)) {
            return LRESULT(1);
        }
    }
    CallNextHookEx(None, code, w, l)
}

fn key_down(key: VIRTUAL_KEY) -> bool {
    if matches!(key, VK_LSHIFT | VK_RSHIFT | VK_SHIFT | VK_CAPITAL) {
        return false;
    }
    if enabled().is_none()
        || [VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN]
            .into_iter()
            .any(held)
    {
        clear();
        return false;
    }
    let hwnd = foreground();
    if let Some((phase, owner)) = ARMED.get() {
        if hwnd == owner && !held(VK_SHIFT) {
            match (phase, key) {
                (Phase::Expand | Phase::Suggest, VK_ESCAPE) => {
                    clear();
                    return true;
                }
                (Phase::Expand, VK_SPACE) => return apply(Edit::Space),
                (Phase::Undo, VK_BACK) => return apply(Edit::Undo),
                _ => {}
            }
        }
    }
    hide();
    let ticket = REVISION.fetch_add(1, Ordering::AcqRel) + 1;
    // Navigation, Enter, modifiers and hotkeys must not trigger a lookup.
    if matches!(key.0, 0x30..=0x39 | 0x41..=0x5a | 0x60..=0x6f | 0xba..=0xc0 | 0xdb..=0xdf | 0xe2 | 0xe5 | 0xe7)
        || key == VK_BACK
    {
        work(Request::Inspect(ticket, hwnd));
    } else {
        work(Request::Clear);
    }
    false
}

fn apply(edit: Edit) -> bool {
    let Some((_, owner)) = ARMED.get() else {
        return false;
    };
    hide();
    let (tx, rx) = mpsc::sync_channel(1);
    work(Request::Check(edit, tx));
    // Never swallow a key if the provider is stuck or the target changed.
    let Ok(Some(insertion)) = rx.recv_timeout(Duration::from_millis(65)) else {
        clear();
        return false;
    };
    if owner != foreground() || enabled().is_none() {
        clear();
        return false;
    }
    let input = events(insertion);
    let sent = unsafe { SendInput(&input, std::mem::size_of::<INPUT>() as i32) };
    match delivery(sent, input.len()) {
        Delivery::Complete => {
            if edit != Edit::Undo {
                ARMED.set(Some((Phase::Undo, owner)));
            }
            true
        }
        Delivery::Partial => {
            // Some deletions may already have landed. Neither replay the
            // trigger nor offer undo for a replacement we didn't finish.
            clear();
            true
        }
        Delivery::None => {
            clear();
            false
        }
    }
}

#[derive(Debug, PartialEq)]
enum Delivery {
    None,
    Partial,
    Complete,
}

fn delivery(sent: u32, total: usize) -> Delivery {
    if sent == 0 {
        Delivery::None
    } else if sent as usize == total {
        Delivery::Complete
    } else {
        Delivery::Partial
    }
}

fn events(change: Insertion) -> Vec<INPUT> {
    let mut input = Vec::new();
    let mut key = |vk, scan, flags| {
        input.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: vk,
                    wScan: scan,
                    dwFlags: flags,
                    ..Default::default()
                },
            },
        })
    };
    for _ in 0..change.remove {
        key(VK_BACK, 0, KEYBD_EVENT_FLAGS(0));
        key(VK_BACK, 0, KEYEVENTF_KEYUP);
    }
    // Submit a single batch. Unicode input keeps the clipboard untouched and
    // does not turn line breaks in a saved signature into a Send hotkey.
    for unit in change
        .text
        .replace("\r\n", "\n")
        .replace('\n', "\r")
        .encode_utf16()
    {
        key(VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE);
        key(VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP);
    }
    input
}

fn observe(automation: IUIAutomation, rx: Receiver<Request>, ui: Sender<Update>) {
    let mut active: Option<Candidate> = None;
    loop {
        let request = if let Some(item) = &active {
            match rx.recv_timeout(Duration::from_millis(140)) {
                Ok(req) => req,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
                Err(mpsc::RecvTimeoutError::Timeout) => {
                    if !item.still_current(&automation) {
                        let _ = ui.send(Update::Clear(item.ticket));
                        notify(WAKE);
                        active = None;
                    }
                    continue;
                }
            }
        } else {
            let Ok(req) = rx.recv() else {
                return;
            };
            req
        };
        match request {
            Request::Clear => active = None,
            Request::Inspect(ticket, hwnd) => {
                active = None;
                if !current(ticket, hwnd) {
                    continue;
                }
                thread::sleep(Duration::from_millis(12));
                if !current(ticket, hwnd) {
                    continue;
                }
                let Some(config) = enabled() else {
                    continue;
                };
                if let Some(item) = Candidate::read(&automation, ticket, hwnd, &config) {
                    if current(ticket, hwnd) {
                        let _ = ui.send(Update::Show(
                            ticket,
                            hwnd,
                            item.anchor,
                            config,
                            item.text.clone(),
                        ));
                        notify(WAKE);
                        active = Some(item);
                    }
                }
            }
            Request::Check(edit, reply) => {
                let change = active
                    .as_mut()
                    .and_then(|item| item.prepare(&automation, edit));
                if change.is_none() || edit == Edit::Undo {
                    active = None;
                }
                let _ = reply.send(change);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_complete_batch_can_arm_undo() {
        let total = events(Insertion {
            remove: 3,
            text: "🙂 ".into(),
        })
        .len();
        assert_eq!(delivery(0, total), Delivery::None);
        for sent in 1..total {
            assert_eq!(delivery(sent as u32, total), Delivery::Partial);
        }
        assert_eq!(delivery(total as u32, total), Delivery::Complete);
    }

    #[test]
    fn replacement_is_one_unicode_batch_without_a_return_hotkey() {
        let input = events(Insertion {
            remove: 3,
            text: "A🙂\nB ".into(),
        });
        let expected = [(VK_BACK, 0, KEYBD_EVENT_FLAGS(0)); 3].into_iter().chain(
            "A🙂\rB "
                .encode_utf16()
                .map(|unit| (VIRTUAL_KEY(0), unit, KEYEVENTF_UNICODE)),
        );
        assert_eq!(input.len(), 2 * (3 + "A🙂\rB ".encode_utf16().count()));
        for (pair, (vk, scan, flags)) in input.chunks_exact(2).zip(expected) {
            for (event, flags) in pair.iter().zip([flags, flags | KEYEVENTF_KEYUP]) {
                assert_eq!(event.r#type, INPUT_KEYBOARD);
                let key = unsafe { event.Anonymous.ki };
                assert_eq!((key.wVk, key.wScan, key.dwFlags), (vk, scan, flags));
            }
        }
    }
}
