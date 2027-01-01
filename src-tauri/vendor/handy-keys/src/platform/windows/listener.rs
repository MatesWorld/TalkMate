//! Windows low-level keyboard hook implementation

use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

use windows::core::PCWSTR;
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, WAIT_FAILED, WPARAM};
use windows::Win32::System::RemoteDesktop::{
    WTSRegisterSessionNotification, WTSUnRegisterSessionNotification,
};
use windows::Win32::System::Threading::{CreateEventW, SetEvent};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS,
    KEYEVENTF_KEYUP, VIRTUAL_KEY, VK_LCONTROL, VK_LMENU, VK_LSHIFT, VK_LWIN, VK_RCONTROL, VK_RMENU,
    VK_RSHIFT, VK_RWIN,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    MsgWaitForMultipleObjects, PeekMessageW, RegisterClassW, SetWindowsHookExW, TranslateMessage,
    UnhookWindowsHookEx, HHOOK, KBDLLHOOKSTRUCT, LLKHF_EXTENDED, LLKHF_INJECTED, MSG,
    MSLLHOOKSTRUCT, PM_REMOVE, QS_ALLINPUT, WH_KEYBOARD_LL, WH_MOUSE_LL, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_KEYDOWN, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MBUTTONDOWN, WM_MBUTTONUP,
    WM_POWERBROADCAST, WM_QUIT, WM_RBUTTONDOWN, WM_RBUTTONUP, WM_SYSKEYDOWN, WM_XBUTTONDOWN,
    WM_XBUTTONUP, WNDCLASSW,
};

use crate::error::{Error, Result};
use crate::platform::state::{
    release_events, should_block_hotkey, stale_modifiers, BlockingHotkeys, ConditionalHotkey,
    RECONCILABLE,
};
use crate::types::{Key, KeyEvent, Modifiers};

use super::keycode::{is_altgr_phantom_ctrl, map_key, vk_to_modifier};

/// Every wake is signalled, so nothing depends on this. It only bounds the
/// harm if Windows ever fails to deliver one: shutdown and a requested hook
/// re-install would run late instead of never.
const SAFETY_WAKE_MS: u32 = 2_000;

/// Modifiers whose lone press-and-release makes the shell activate a menu:
/// Win opens the Start menu, Alt focuses the active window's menu bar.
const MENU_MODIFIERS: Modifiers = Modifiers::CMD.union(Modifiers::OPT);

/// Unassigned virtual key injected as the "menu mask" (AutoHotkey's default
/// mask key). The shell arms its menu when a Win/Alt down→up pair passes
/// with no other key in between; when we swallow the real key of a Win/Alt
/// hotkey, this inert keystroke is substituted so the modifier release no
/// longer reads as a lone tap (cjpais/Handy#917). The VK maps to nothing in
/// this crate (`vk_to_modifier` and `map_key` both return None), so even
/// without the dwExtraInfo marker it could never be blocked on its way to
/// the shell.
const MENU_MASK_VK: u16 = 0xE8;

/// dwExtraInfo marker stamped on injected mask events so the keyboard hook
/// recognizes its own injections and passes them through untouched
/// ("HKMM" in ASCII).
const MENU_MASK_EXTRA_INFO: usize = 0x484B_4D4D;

// WTS session notification plumbing not exposed by the `windows` crate bindings.
const NOTIFY_FOR_THIS_SESSION: u32 = 0;
const WM_WTSSESSION_CHANGE: u32 = 0x02B1;
// WM_WTSSESSION_CHANGE wParam values (wtsapi32.h).
const WTS_CONSOLE_CONNECT: usize = 0x1;
const WTS_REMOTE_CONNECT: usize = 0x3;
const WTS_SESSION_LOCK: usize = 0x7;
const WTS_SESSION_UNLOCK: usize = 0x8;
// WM_POWERBROADCAST wParam values (winuser.h) -- the PBT_* constants live
// behind the Win32_System_Power feature, not worth enabling for two values.
// RESUMEAUTOMATIC fires on every wake; RESUMESUSPEND follows it only when the
// wake was user-initiated.
const PBT_APMRESUMESUSPEND: usize = 0x7;
const PBT_APMRESUMEAUTOMATIC: usize = 0x12;

/// The side-specific modifier keys we track, paired with their virtual-key
/// codes. Ordered to match `state::MODIFIER_RELEASE_ORDER`.
const MODIFIER_KEYS: [(VIRTUAL_KEY, Modifiers); 8] = [
    (VK_LWIN, Modifiers::CMD_LEFT),
    (VK_RWIN, Modifiers::CMD_RIGHT),
    (VK_LSHIFT, Modifiers::SHIFT_LEFT),
    (VK_RSHIFT, Modifiers::SHIFT_RIGHT),
    (VK_LCONTROL, Modifiers::CTRL_LEFT),
    (VK_RCONTROL, Modifiers::CTRL_RIGHT),
    (VK_LMENU, Modifiers::OPT_LEFT),
    (VK_RMENU, Modifiers::OPT_RIGHT),
];

/// Thread-local state for the keyboard hook callback.
///
/// Windows low-level hooks require a callback function with a specific signature,
/// so we use thread-local storage to access our state from within the callback.
struct HookContext {
    event_sender: Sender<KeyEvent>,
    current_modifiers: Modifiers,
    /// Remember swallowed presses so repeats and releases take the same path,
    /// even if a binding changes while the key is held.
    blocked_modifiers: Modifiers,
    /// A shortcut may unregister itself on press. Keep its repeats and
    /// release out of the foreground app until the physical key comes up.
    blocked_keys: std::collections::HashSet<Key>,
    interrupted_keys: std::collections::HashSet<Key>,
    blocking_hotkeys: Option<BlockingHotkeys>,
    conditional: Option<ConditionalHotkey>,
    /// AltGr's phantom Left Ctrl is currently held. The hook drops the
    /// phantom's own events, but GetAsyncKeyState still reports LCtrl as
    /// down while AltGr is held, so reconciliation must not adopt it.
    altgr_phantom_ctrl: bool,
    /// A menu mask has been injected for the current Win/Alt hold. One per
    /// hold defuses the shell's menu heuristic for the whole hold; cleared
    /// once no Win/Alt modifier remains held.
    menu_mask_sent: bool,
}

thread_local! {
    static HOOK_CONTEXT: std::cell::RefCell<Option<HookContext>> = const { std::cell::RefCell::new(None) };

    /// Set by `watcher_wndproc` when a message delivered via SendMessage
    /// (bypassing the queue) asks for a hook re-install. The message loop
    /// owns the hook handles, so the wndproc can only request the re-install,
    /// not perform it. Thread-local: the wndproc runs on the hook thread, and
    /// a second listener in the same process must not see this one's requests.
    static REINSTALL_REQUESTED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Take (and clear) a pending hook re-install request from the wndproc.
fn take_reinstall_request() -> bool {
    REINSTALL_REQUESTED.with(|flag| flag.replace(false))
}

/// What draining the thread message queue observed.
#[derive(Default)]
struct DrainOutcome {
    /// WM_QUIT received -- exit the message loop.
    quit: bool,
    /// A session change (lock/unlock/connect) or a resume from sleep
    /// occurred -- reconcile modifier state, since key-ups on the secure
    /// desktop (or from before a suspend) never reach the hook.
    reconcile: bool,
    /// The interactive desktop came back (unlock, console/remote connect, or
    /// resume from sleep) -- re-install hooks in case Windows silently
    /// removed them.
    reinstall_hooks: bool,
}

/// Drain all pending thread messages.
fn drain_thread_messages(msg: &mut MSG) -> DrainOutcome {
    let mut outcome = DrainOutcome::default();
    unsafe {
        while PeekMessageW(msg, None, 0, 0, PM_REMOVE).as_bool() {
            if msg.message == WM_QUIT {
                outcome.quit = true;
                return outcome;
            }
            if msg.message == WM_WTSSESSION_CHANGE {
                match msg.wParam.0 {
                    WTS_SESSION_LOCK => outcome.reconcile = true,
                    WTS_SESSION_UNLOCK | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => {
                        outcome.reconcile = true;
                        outcome.reinstall_hooks = true;
                    }
                    _ => {}
                }
            }
            // WM_POWERBROADCAST is documented as sent, not posted, so the
            // wndproc is the expected delivery path; this arm is a cheap
            // safety net in case some Windows build posts it instead.
            if msg.message == WM_POWERBROADCAST
                && matches!(msg.wParam.0, PBT_APMRESUMESUSPEND | PBT_APMRESUMEAUTOMATIC)
            {
                outcome.reconcile = true;
                outcome.reinstall_hooks = true;
            }
            let _ = TranslateMessage(msg);
            DispatchMessageW(msg);
        }
    }
    outcome
}

/// Wakes the hook thread to stop. An event stays set, so a stop requested
/// before the thread first waits is not lost.
pub(crate) struct StopEvent(OwnedHandle);

impl StopEvent {
    fn new() -> Result<Self> {
        let event = unsafe { CreateEventW(None, true, false, PCWSTR::null()) }
            .map_err(|e| Error::Platform(format!("Failed to create stop event: {e}")))?;
        Ok(Self(unsafe { OwnedHandle::from_raw_handle(event.0) }))
    }

    fn handle(&self) -> HANDLE {
        HANDLE(self.0.as_raw_handle())
    }

    pub(crate) fn set(&self) {
        unsafe {
            let _ = SetEvent(self.handle());
        }
    }
}

/// Sleep until a hook call, a window message or a stop request arrives. Sent
/// messages count too, so a resume from sleep reaches `watcher_wndproc`.
/// The message queue must be drained first: messages already seen by
/// PeekMessageW do not end the wait early.
fn wait_for_message_or_stop(stop: &StopEvent) {
    let result = unsafe {
        MsgWaitForMultipleObjects(Some(&[stop.handle()]), false, SAFETY_WAKE_MS, QS_ALLINPUT)
    };
    if result == WAIT_FAILED {
        // Should not happen. Keep the hooks served without spinning.
        thread::sleep(std::time::Duration::from_millis(10));
    }
}

/// Snapshot which tracked modifier keys are physically held right now.
///
/// Note: if the calling thread's desktop is not active (e.g. the lock screen's
/// secure desktop is up), GetAsyncKeyState reports every key as up -- which is
/// the correct answer for our purposes: treat everything as released.
fn physical_modifiers() -> Modifiers {
    let mut held = Modifiers::empty();
    for (vk, modifier) in MODIFIER_KEYS {
        // High bit set = key currently down.
        if unsafe { GetAsyncKeyState(vk.0 as i32) } as u16 & 0x8000 != 0 {
            held |= modifier;
        }
    }
    held
}

/// Physically-held modifiers we missed the press of and should adopt.
/// (`stale_modifiers`/`release_events`, the other half of reconciliation,
/// live in crate::platform::state, shared with the Linux listener.)
///
/// While AltGr's phantom Left Ctrl is held, CTRL_LEFT is excluded: it is
/// physically down per GetAsyncKeyState, but the user only pressed Right
/// Alt. A real Left Ctrl press during that window still sets CTRL_LEFT
/// through its own hook event (which carries a non-phantom scancode).
fn adoptable_modifiers(
    tracked: Modifiers,
    physical: Modifiers,
    altgr_phantom_ctrl: bool,
) -> Modifiers {
    let mut adopt = physical & RECONCILABLE & !tracked;
    if altgr_phantom_ctrl {
        adopt &= !Modifiers::CTRL_LEFT;
    }
    adopt
}

/// Reconcile tracked modifiers against the physical keyboard state.
///
/// Corrects drift from missed events: secure desktop transitions swallow
/// key-ups (Win+L delivers the Win key DOWN but its UP happens on the secure
/// desktop), leaving modifiers stuck on until the user happens to press them
/// again. Mirrors `reconcile_modifiers` in the macOS listener.
///
/// Stale modifiers are cleared with synthetic release events so consumers
/// tracking press/release state recover; missed presses are adopted silently
/// and ride along on the next real event.
///
/// Known micro-race: GetAsyncKeyState reads the state *now*, not at the time
/// the event being processed was generated, so a modifier pressed in the
/// sub-millisecond window between a keystroke entering the queue and its hook
/// callback running gets adopted onto that earlier keystroke's event. It is
/// self-correcting (the modifier's own event arrives right after) and
/// unavoidable with this API — macOS avoids it because CGEvent flags are
/// stamped per event.
fn reconcile_modifiers(ctx: &mut HookContext, key: Option<Key>) {
    reconcile_with(ctx, key, physical_modifiers());
}

fn reconcile_with(ctx: &mut HookContext, key: Option<Key>, mut physical: Modifiers) {
    // A swallowed Alt press can be invisible to GetAsyncKeyState. Only
    // trust it for a matching registered chord. Ordinary input still heals
    // a lost Alt release after a secure desktop transition.
    let held = ctx.blocked_modifiers & ctx.current_modifiers;
    if key.is_some()
        && !held.is_empty()
        && should_block_hotkey(
            &ctx.blocking_hotkeys,
            &ctx.blocked_keys,
            physical | held,
            key,
        )
    {
        physical |= held;
    }
    // Phantom Ctrl only exists while AltGr is held; if LCtrl reads as up,
    // the phantom is gone (covers a phantom key-up swallowed by a secure
    // desktop transition, which would otherwise suppress CTRL_LEFT adoption
    // forever).
    if ctx.altgr_phantom_ctrl && !physical.contains(Modifiers::CTRL_LEFT) {
        ctx.altgr_phantom_ctrl = false;
    }
    for event in release_events(
        ctx.current_modifiers,
        stale_modifiers(ctx.current_modifiers, physical),
    ) {
        ctx.interrupted_keys.extend(&ctx.blocked_keys);
        ctx.current_modifiers = event.modifiers;
        let _ = ctx.event_sender.send(event);
    }
    ctx.current_modifiers |=
        adoptable_modifiers(ctx.current_modifiers, physical, ctx.altgr_phantom_ctrl);
    // A Win/Alt-up swallowed by a secure desktop transition ends the hold
    // without the modifier branch observing it; clear the mask flag here so
    // the next hold gets its own mask.
    if !ctx.current_modifiers.intersects(MENU_MODIFIERS) {
        ctx.menu_mask_sent = false;
    }
}

/// Reconcile modifier state from the hook thread's message loop (used on
/// session change and resume from sleep, where no input event accompanies
/// the state change).
fn reconcile_modifiers_in_context() {
    HOOK_CONTEXT.with(|ctx_cell| {
        if let Some(ctx) = ctx_cell.borrow_mut().as_mut() {
            reconcile_modifiers(ctx, None);
            ctx.blocked_keys.clear();
            ctx.interrupted_keys.clear();
            // A release can be lost across lock/sleep, ending a blocked hold.
            ctx.blocked_modifiers &= ctx.current_modifiers;
        }
    });
}

/// Wndproc for the watcher window. (The `windows` crate's DefWindowProcW is
/// a generic Rust wrapper, so it cannot be used as lpfnWndProc directly.)
///
/// Handles both delivery modes together with the drain loop: the drain loop
/// covers posted delivery of WM_WTSSESSION_CHANGE (what Windows 11 26200
/// does, verified live), while this path covers builds that deliver it via
/// SendMessage, which bypasses the message queue — and WM_POWERBROADCAST,
/// which is documented as always sent. Double handling on the posted path is
/// harmless: the second reconcile finds nothing stale, and re-install
/// requests coalesce through REINSTALL_REQUESTED. The re-install itself
/// stays on the message loop, which owns the hook handles; this wndproc only
/// requests it.
unsafe extern "system" fn watcher_wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_WTSSESSION_CHANGE => match wparam.0 {
            WTS_SESSION_LOCK => reconcile_modifiers_in_context(),
            WTS_SESSION_UNLOCK | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => {
                reconcile_modifiers_in_context();
                REINSTALL_REQUESTED.with(|flag| flag.set(true));
            }
            _ => {}
        },
        // Resume from sleep/hibernate: Windows can silently drop LL hooks
        // across a suspend (Handy #1620), and key-ups from before the
        // suspend are long gone -- re-arm the hooks and reconcile.
        WM_POWERBROADCAST => {
            if matches!(wparam.0, PBT_APMRESUMESUSPEND | PBT_APMRESUMEAUTOMATIC) {
                reconcile_modifiers_in_context();
                REINSTALL_REQUESTED.with(|flag| flag.set(true));
            }
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

/// Create a hidden top-level window that watches WTS session changes and
/// power (suspend/resume) broadcasts. Top-level, not message-only, is load-
/// bearing: broadcast messages such as WM_POWERBROADCAST are never delivered
/// to message-only windows. Without WS_VISIBLE it has no taskbar or Alt-Tab
/// presence. WM_WTSSESSION_CHANGE is posted to it and picked out of the
/// queue by `drain_thread_messages` (verified live: lock 0x7 and unlock 0x8
/// both arrive); WM_POWERBROADCAST is sent and lands in `watcher_wndproc`.
///
/// Returns None on failure. Non-fatal: hooks still work, and stale modifiers
/// are still corrected lazily by `reconcile_modifiers` on the next key event.
unsafe fn create_watcher_window() -> Option<HWND> {
    let class_name: Vec<u16> = "HandyKeysSystemWatcher\0".encode_utf16().collect();
    let wnd_class = WNDCLASSW {
        lpfnWndProc: Some(watcher_wndproc),
        lpszClassName: PCWSTR(class_name.as_ptr()),
        ..Default::default()
    };
    // May fail with ERROR_CLASS_ALREADY_EXISTS (e.g. a second listener in the
    // same process); CreateWindowExW below still succeeds against the
    // existing class, so the result is deliberately ignored.
    RegisterClassW(&wnd_class);

    let hwnd = CreateWindowExW(
        WINDOW_EX_STYLE::default(),
        PCWSTR(class_name.as_ptr()),
        PCWSTR::null(),
        WINDOW_STYLE::default(),
        0,
        0,
        0,
        0,
        None,
        None,
        None,
        None,
    )
    .ok()?;

    if WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION).is_err() {
        let _ = DestroyWindow(hwnd);
        return None;
    }

    Some(hwnd)
}

/// Clean up the watcher window. Must run on the creating thread.
unsafe fn destroy_watcher_window(hwnd: HWND) {
    let _ = WTSUnRegisterSessionNotification(hwnd);
    let _ = DestroyWindow(hwnd);
}

/// Re-install the low-level hooks, defensively: Windows silently removes an LL
/// hook whose callback exceeds its timeout budget, and a session away from the
/// interactive desktop or a suspend/resume cycle is a common moment for that
/// to surface (Handy #1620). (Note lock/unlock does NOT inherently invalidate
/// hooks -- they survived it in live testing.)
///
/// The replacements are installed before the old hooks are removed, so a
/// failure never leaves us hook-less. No messages are pumped between install
/// and unhook, so no event is delivered twice.
unsafe fn reinstall_hooks(kb_hook: &mut HHOOK, mouse_hook: &mut HHOOK) -> bool {
    let new_kb = match SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_hook_proc), None, 0) {
        Ok(h) => h,
        Err(_) => return false,
    };
    let new_mouse = match SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook_proc), None, 0) {
        Ok(h) => h,
        Err(_) => {
            let _ = UnhookWindowsHookEx(new_kb);
            return false;
        }
    };
    let _ = UnhookWindowsHookEx(*kb_hook);
    let _ = UnhookWindowsHookEx(*mouse_hook);
    *kb_hook = new_kb;
    *mouse_hook = new_mouse;
    true
}

/// Internal listener state returned to KeyboardListener
pub(crate) struct WindowsListenerState {
    pub event_receiver: mpsc::Receiver<KeyEvent>,
    pub thread_handle: Option<JoinHandle<()>>,
    pub running: Arc<AtomicBool>,
    pub stop: Arc<StopEvent>,
    pub blocking_hotkeys: Option<BlockingHotkeys>,
}

/// Spawn a Windows low-level keyboard hook listener
pub(crate) fn spawn(
    blocking_hotkeys: Option<BlockingHotkeys>,
    conditional: Option<ConditionalHotkey>,
) -> Result<WindowsListenerState> {
    let (tx, rx) = mpsc::channel();
    let running = Arc::new(AtomicBool::new(true));
    let thread_running = Arc::clone(&running);
    let stop = Arc::new(StopEvent::new()?);
    let thread_stop = Arc::clone(&stop);
    let thread_blocking = blocking_hotkeys.clone();

    let handle = thread::spawn(move || {
        // Initialize thread-local hook context
        HOOK_CONTEXT.with(|ctx| {
            *ctx.borrow_mut() = Some(HookContext {
                event_sender: tx,
                current_modifiers: Modifiers::empty(),
                blocked_modifiers: Modifiers::empty(),
                blocked_keys: Default::default(),
                interrupted_keys: Default::default(),
                blocking_hotkeys: thread_blocking,
                conditional,
                altgr_phantom_ctrl: false,
                menu_mask_sent: false,
            });
        });

        // Install the low-level keyboard hook
        let kb_hook =
            unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_hook_proc), None, 0) };

        let mut kb_hook = match kb_hook {
            Ok(h) => h,
            Err(e) => {
                eprintln!("Failed to install keyboard hook: {:?}", e);
                return;
            }
        };

        // Install the low-level mouse hook
        let mouse_hook = unsafe { SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook_proc), None, 0) };

        let mut mouse_hook = match mouse_hook {
            Ok(h) => h,
            Err(e) => {
                eprintln!("Failed to install mouse hook: {:?}", e);
                // Clean up keyboard hook before returning
                unsafe {
                    let _ = UnhookWindowsHookEx(kb_hook);
                }
                return;
            }
        };

        // Watch for session changes (Win+L lock/unlock, RDP connect) and
        // suspend/resume: the secure desktop swallows key-up events, so
        // modifier state must be reconciled when the session comes back, and
        // Windows can silently drop LL hooks across a sleep, so they are
        // re-armed on resume.
        let watcher_hwnd = unsafe { create_watcher_window() };

        // Message loop - required for low-level hooks to function.
        let mut msg = MSG::default();
        loop {
            // Check if we should stop
            if !thread_running.load(Ordering::SeqCst) {
                break;
            }

            // Process all pending messages
            let outcome = drain_thread_messages(&mut msg);
            if outcome.quit {
                break;
            }
            if outcome.reconcile {
                reconcile_modifiers_in_context();
            }
            // The wndproc requests re-installs for messages that arrive via
            // SendMessage (dispatched inside PeekMessageW, never seen by the
            // drain loop) -- WM_POWERBROADCAST always, WM_WTSSESSION_CHANGE
            // on builds that send rather than post it.
            if outcome.reinstall_hooks || take_reinstall_request() {
                unsafe {
                    if reinstall_hooks(&mut kb_hook, &mut mouse_hook) {
                        // At most a few lines per unlock/resume, and it makes
                        // the re-arm observable in the field.
                        eprintln!("handy-keys: re-armed hooks after session/power change");
                    } else {
                        // Keep the old hooks: they usually still work (the
                        // reinstall is defensive hardening, not a repair).
                        eprintln!(
                            "handy-keys: failed to re-install hooks after session/power change"
                        );
                    }
                }
            }

            wait_for_message_or_stop(&thread_stop);
        }

        // Clean up the watcher window, then the hooks
        if let Some(hwnd) = watcher_hwnd {
            unsafe {
                destroy_watcher_window(hwnd);
            }
        }
        unsafe {
            let _ = UnhookWindowsHookEx(kb_hook);
            let _ = UnhookWindowsHookEx(mouse_hook);
        }

        // Clear thread-local state
        HOOK_CONTEXT.with(|ctx| {
            *ctx.borrow_mut() = None;
        });
    });

    Ok(WindowsListenerState {
        event_receiver: rx,
        thread_handle: Some(handle),
        running,
        stop,
        blocking_hotkeys,
    })
}

/// Low-level keyboard hook callback
///
/// This function is called by Windows for every keyboard event system-wide.
/// It must return quickly to avoid input lag.
unsafe extern "system" fn keyboard_hook_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // If code < 0, we must pass to next hook without processing
    if code < 0 {
        return CallNextHookEx(None, code, wparam, lparam);
    }

    let kb_struct = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
    let is_key_down = matches!(wparam.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
    let (should_block, needs_mask) = HOOK_CONTEXT.with(|ctx_cell| {
        let mut ctx_ref = ctx_cell.borrow_mut();
        if let Some(ctx) = ctx_ref.as_mut() {
            process_keyboard_event(ctx, kb_struct, is_key_down)
        } else {
            (false, false)
        }
    });

    // Outside the HOOK_CONTEXT borrow: injected events re-enter this hook.
    if needs_mask {
        send_menu_mask();
    }

    if should_block {
        LRESULT(1)
    } else {
        CallNextHookEx(None, code, wparam, lparam)
    }
}

/// Decide delivery before performing any injection. Keeping this separate from
/// the OS callback lets tests exercise complete event sequences without typing.
fn process_keyboard_event(
    ctx: &mut HookContext,
    kb_struct: &KBDLLHOOKSTRUCT,
    is_key_down: bool,
) -> (bool, bool) {
    process_keyboard_with(ctx, kb_struct, is_key_down, physical_modifiers)
}

fn process_keyboard_with(
    ctx: &mut HookContext,
    kb_struct: &KBDLLHOOKSTRUCT,
    is_key_down: bool,
    physical: impl FnOnce() -> Modifiers,
) -> (bool, bool) {
    let mut should_block = false;
    let mut needs_mask = false;

    // Skip before modifier tracking, reconciliation, and event publication.
    // A blanket LLKHF_INJECTED filter would also disable remappers and assistive
    // input tools; only the caller's explicitly tagged input is excluded.
    if kb_struct.flags.contains(LLKHF_INJECTED)
        && kb_struct.dwExtraInfo == crate::WINDOWS_IGNORED_INPUT_MARKER
    {
        return (false, false);
    }

    // Extract key information from KBDLLHOOKSTRUCT
    let vk_code = kb_struct.vkCode as u16;
    let scan_code = kb_struct.scanCode;
    let is_extended = (kb_struct.flags.0 & LLKHF_EXTENDED.0) != 0;

    // Our own injected menu mask: pass it through untouched. It
    // exists solely for the shell's benefit and must not update
    // modifier state, trigger reconciliation, or be emitted.
    if vk_code == MENU_MASK_VK && kb_struct.dwExtraInfo == MENU_MASK_EXTRA_INFO {
        return (false, false);
    }

    // On AltGr layouts Windows synthesizes a Left Ctrl press/release
    // around every Right Alt event (captured live on UK layout:
    // identical timestamps, scancode 0x21D). Drop it entirely — no
    // modifier update, no emit — so AltGr+key reads as OptRight
    // only. The event is still passed down the hook chain.
    if is_altgr_phantom_ctrl(vk_code, scan_code) {
        ctx.altgr_phantom_ctrl = is_key_down;
        return (false, false);
    }

    // Check if this is a modifier key
    if let Some(modifier) = vk_to_modifier(vk_code) {
        let prev_modifiers = ctx.current_modifiers;

        // Update modifier state
        if is_key_down {
            ctx.current_modifiers |= modifier;
        } else {
            ctx.current_modifiers &= !modifier;
        }

        // A release must follow its own press, not the hotkey that
        // happens to match the remaining modifiers after key-up.
        if is_key_down {
            should_block = ctx.blocked_modifiers.contains(modifier)
                || (ctx.current_modifiers != prev_modifiers
                    && should_block_hotkey(
                        &ctx.blocking_hotkeys,
                        &ctx.blocked_keys,
                        ctx.current_modifiers,
                        None,
                    ));
            if should_block {
                ctx.blocked_modifiers |= modifier;
            }
        } else {
            should_block = ctx.blocked_modifiers.contains(modifier);
            ctx.blocked_modifiers &= !modifier;
        }

        // Only emit event if modifiers actually changed
        if ctx.current_modifiers != prev_modifiers {
            ctx.interrupted_keys.extend(&ctx.blocked_keys);
            // A blocked modifier press (the Shift of a Win+Shift
            // modifier-only hotkey) is as invisible to the shell as
            // a blocked regular key, so it needs the same mask.
            if needs_menu_mask(should_block, ctx.current_modifiers, ctx.menu_mask_sent) {
                ctx.menu_mask_sent = true;
                needs_mask = true;
            }

            let _ = ctx.event_sender.send(KeyEvent {
                modifiers: ctx.current_modifiers,
                key: None,
                is_key_down,
                changed_modifier: Some(modifier),
            });
        }

        // The hold ends once no Win/Alt modifier remains held; the
        // next hold gets a fresh mask.
        if !ctx.current_modifiers.intersects(MENU_MODIFIERS) {
            ctx.menu_mask_sent = false;
        }
    } else {
        // Non-modifier key: reconcile tracked modifiers against the
        // physical keyboard first, so a key-up missed during a secure
        // desktop transition can't stick a modifier onto this event.
        // (Not done for modifier events: inside a low-level hook the
        // async key state does not yet include the in-flight change,
        // so reconciling there would fight the toggle logic above.)
        let mapped = map_key(vk_code, scan_code, is_extended);
        if let Some(key) = mapped {
            if ctx.blocked_keys.contains(&key) {
                // After a modifier change the manager can recover a lost
                // key-up, but only a newly matching shortcut is a fresh press.
                if is_key_down && !ctx.interrupted_keys.contains(&key) {
                    return (true, false);
                }
                if !is_key_down {
                    ctx.interrupted_keys.remove(&key);
                    ctx.blocked_keys.remove(&key);
                }
                should_block = true;
            }
        }
        reconcile_with(ctx, mapped, physical());
        if let Some(key) = mapped {
            if is_key_down && should_block {
                if !should_block_hotkey(
                    &ctx.blocking_hotkeys,
                    &ctx.blocked_keys,
                    ctx.current_modifiers,
                    Some(key),
                ) {
                    return (true, false);
                }
                ctx.interrupted_keys.remove(&key);
            } else if is_key_down
                && (should_block_hotkey(
                    &ctx.blocking_hotkeys,
                    &ctx.blocked_keys,
                    ctx.current_modifiers,
                    Some(key),
                ) || ctx.conditional.as_ref().is_some_and(|(hotkey, claim)| {
                    hotkey.key == Some(key)
                        && hotkey.modifiers.matches(ctx.current_modifiers)
                        && !kb_struct.flags.contains(LLKHF_INJECTED)
                        && claim()
                }))
            {
                ctx.blocked_keys.insert(key);
                should_block = true;
            }

            // The shell can no longer see the key we are about to
            // swallow; without a substitute, releasing Win/Alt would
            // read as a lone tap and open the Start menu (#917).
            if needs_menu_mask(should_block, ctx.current_modifiers, ctx.menu_mask_sent) {
                ctx.menu_mask_sent = true;
                needs_mask = true;
            }

            let _ = ctx.event_sender.send(KeyEvent {
                modifiers: ctx.current_modifiers,
                key: Some(key),
                is_key_down,
                changed_modifier: None,
            });
        }
    }
    (should_block, needs_mask)
}

fn process_mouse_button(ctx: &mut HookContext, key: Key, is_down: bool) -> (bool, bool) {
    // The release belongs to the blocked press even if its modifier came up first.
    let released = !is_down && ctx.blocked_keys.remove(&key);
    if released {
        ctx.interrupted_keys.remove(&key);
    } else if matches!(key, Key::MouseLeft | Key::MouseRight) && ctx.current_modifiers.is_empty() {
        return (false, false);
    }
    let blocked = released
        || (is_down
            && should_block_hotkey(
                &ctx.blocking_hotkeys,
                &ctx.blocked_keys,
                ctx.current_modifiers,
                Some(key),
            ));
    if blocked && is_down {
        ctx.blocked_keys.insert(key);
    }
    let mask = needs_menu_mask(blocked, ctx.current_modifiers, ctx.menu_mask_sent);
    ctx.menu_mask_sent |= mask;
    let _ = ctx.event_sender.send(KeyEvent {
        modifiers: ctx.current_modifiers,
        key: Some(key),
        is_key_down: is_down,
        changed_modifier: None,
    });
    (blocked, mask)
}

/// Low-level mouse hook callback
///
/// This function is called by Windows for every mouse event system-wide.
unsafe extern "system" fn mouse_hook_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // If code < 0, we must pass to next hook without processing
    if code < 0 {
        return CallNextHookEx(None, code, wparam, lparam);
    }

    // Only button transitions matter; bail out early for moves and wheel
    // events so the hot path stays free of state access.
    if !matches!(
        wparam.0 as u32,
        WM_LBUTTONDOWN
            | WM_LBUTTONUP
            | WM_RBUTTONDOWN
            | WM_RBUTTONUP
            | WM_MBUTTONDOWN
            | WM_MBUTTONUP
            | WM_XBUTTONDOWN
            | WM_XBUTTONUP
    ) {
        return CallNextHookEx(None, code, wparam, lparam);
    }

    let mut should_block = false;
    let mut needs_mask = false;

    // Process the mouse event
    HOOK_CONTEXT.with(|ctx_cell| {
        let mut ctx_ref = ctx_cell.borrow_mut();
        if let Some(ctx) = ctx_ref.as_mut() {
            let mouse_struct = &*(lparam.0 as *const MSLLHOOKSTRUCT);

            let (key, is_down) = match wparam.0 as u32 {
                WM_LBUTTONDOWN => (Some(Key::MouseLeft), true),
                WM_LBUTTONUP => (Some(Key::MouseLeft), false),
                WM_RBUTTONDOWN => (Some(Key::MouseRight), true),
                WM_RBUTTONUP => (Some(Key::MouseRight), false),
                // Middle and X buttons always reported
                WM_MBUTTONDOWN => (Some(Key::MouseMiddle), true),
                WM_MBUTTONUP => (Some(Key::MouseMiddle), false),
                WM_XBUTTONDOWN => {
                    // High word of mouseData contains which X button (1 or 2)
                    let xbutton = (mouse_struct.mouseData >> 16) & 0xFFFF;
                    let key = if xbutton == 1 {
                        Some(Key::MouseX1)
                    } else if xbutton == 2 {
                        Some(Key::MouseX2)
                    } else {
                        None
                    };
                    (key, true)
                }
                WM_XBUTTONUP => {
                    let xbutton = (mouse_struct.mouseData >> 16) & 0xFFFF;
                    let key = if xbutton == 1 {
                        Some(Key::MouseX1)
                    } else if xbutton == 2 {
                        Some(Key::MouseX2)
                    } else {
                        None
                    };
                    (key, false)
                }
                _ => (None, false),
            };

            reconcile_modifiers(ctx, key);
            if let Some(key) = key {
                (should_block, needs_mask) = process_mouse_button(ctx, key, is_down);
            }
        }
    });

    if needs_mask {
        send_menu_mask();
    }

    if should_block {
        // Return non-zero to block the event from propagating
        LRESULT(1)
    } else {
        // Pass to next hook in chain
        CallNextHookEx(None, code, wparam, lparam)
    }
}

/// Whether blocking this event must be accompanied by a menu-mask injection:
/// a real event is being swallowed while a Win/Alt modifier is held, and the
/// current hold has not been masked yet. Key-ups need masking too: a key
/// pressed *before* the modifier and released during the hold has its up
/// blocked, but its down passed to the shell before the hold began, so it
/// never disarmed the menu heuristic (verified live: without the up-mask,
/// F20↓ Win↓ F20↑ Win↑ with Win+F20 blocked opens Start). `already_sent`
/// dedupes auto-repeat, release edges, and later events within one hold.
fn needs_menu_mask(should_block: bool, modifiers: Modifiers, already_sent: bool) -> bool {
    should_block && !already_sent && modifiers.intersects(MENU_MODIFIERS)
}

/// Inject a press+release of the menu mask key via SendInput. Must be called
/// outside the HOOK_CONTEXT borrow, since the injected events re-enter the
/// keyboard hook on this thread's next message pump.
fn send_menu_mask() {
    let key = |flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(MENU_MASK_VK),
                wScan: 0,
                dwFlags: flags,
                time: 0,
                dwExtraInfo: MENU_MASK_EXTRA_INFO,
            },
        },
    };
    let inputs = [key(KEYBD_EVENT_FLAGS(0)), key(KEYEVENTF_KEYUP)];
    let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
    if sent != inputs.len() as u32 {
        // Rare (e.g. UIPI filtering); the cost is the pre-mask behavior:
        // the shell may open its menu when the modifier is released.
        eprintln!("handy-keys: menu mask injection failed");
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::time::{Duration, Instant};
    use windows::Win32::UI::WindowsAndMessaging::{PostMessageW, PostQuitMessage, SendMessageW};

    fn test_context(hotkey: Option<crate::Hotkey>) -> (HookContext, mpsc::Receiver<KeyEvent>) {
        let (tx, rx) = mpsc::channel();
        let blocking_hotkeys = hotkey.map(|hotkey| {
            Arc::new(std::sync::Mutex::new(std::collections::HashSet::from([
                hotkey,
            ])))
        });
        (
            HookContext {
                event_sender: tx,
                current_modifiers: Modifiers::empty(),
                blocked_modifiers: Modifiers::empty(),
                blocked_keys: Default::default(),
                interrupted_keys: Default::default(),
                blocking_hotkeys,
                conditional: None,
                altgr_phantom_ctrl: false,
                menu_mask_sent: false,
            },
            rx,
        )
    }

    fn blocking_hotkeys(
        ctx: &HookContext,
    ) -> std::sync::MutexGuard<'_, std::collections::HashSet<crate::Hotkey>> {
        ctx.blocking_hotkeys.as_ref().unwrap().lock().unwrap()
    }

    fn keyboard_event(vk: VIRTUAL_KEY) -> KBDLLHOOKSTRUCT {
        KBDLLHOOKSTRUCT {
            vkCode: vk.0 as u32,
            ..Default::default()
        }
    }

    pub(crate) fn missed_release_events(hotkey: crate::Hotkey) -> Vec<KeyEvent> {
        let (mut ctx, rx) = test_context(Some(hotkey));
        let cmd = keyboard_event(VIRTUAL_KEY(0x5B));
        let k = keyboard_event(VIRTUAL_KEY(0x4B));
        let physical = || Modifiers::CMD_LEFT;
        process_keyboard_with(&mut ctx, &cmd, true, physical);
        assert!(process_keyboard_with(&mut ctx, &k, true, physical).0);
        assert!(process_keyboard_with(&mut ctx, &k, true, physical).0);
        process_keyboard_with(&mut ctx, &cmd, false, physical);
        process_keyboard_with(&mut ctx, &cmd, true, physical);
        assert!(process_keyboard_with(&mut ctx, &k, true, physical).0);
        assert!(process_keyboard_with(&mut ctx, &k, false, physical).0);
        rx.try_iter().collect()
    }

    #[test]
    fn blocked_click_releases_after_its_modifier_without_swallowing_plain_clicks() {
        for key in [Key::MouseLeft, Key::MouseRight] {
            let (mut ctx, rx) =
                test_context(Some(crate::Hotkey::new(Modifiers::CTRL, key).unwrap()));
            ctx.current_modifiers = Modifiers::CTRL_LEFT;
            assert!(process_mouse_button(&mut ctx, key, true).0);
            ctx.current_modifiers = Modifiers::empty();
            assert!(process_mouse_button(&mut ctx, key, false).0);
            assert!(!ctx.blocked_keys.contains(&key));
            for down in [true, false] {
                assert!(!process_mouse_button(&mut ctx, key, down).0);
            }
            assert_eq!(
                rx.try_iter().map(|e| e.is_key_down).collect::<Vec<_>>(),
                [true, false]
            );
        }
    }

    #[test]
    fn w_only_blocks_while_the_assigned_mouse_button_is_held() {
        let mut chord: crate::Hotkey = "w".parse().unwrap();
        chord.held_key = Some(Key::MouseX1);
        let (mut ctx, _rx) = test_context(Some(chord));
        let w = keyboard_event(VIRTUAL_KEY(0x57));
        assert!(!process_keyboard_event(&mut ctx, &w, true).0);
        assert!(!process_keyboard_event(&mut ctx, &w, false).0);
        ctx.blocked_keys.insert(Key::MouseX1);
        assert!(process_keyboard_event(&mut ctx, &w, true).0);
        ctx.blocked_keys.remove(&Key::MouseX1);
        assert!(process_keyboard_event(&mut ctx, &w, false).0);
        assert!(!process_keyboard_event(&mut ctx, &w, true).0);
    }

    #[test]
    fn releasing_or_repeating_w_does_not_release_the_held_alt() {
        let (mut ctx, rx) = test_context(Some("alt_left".parse().unwrap()));
        let alt = keyboard_event(VK_LMENU);
        let w = keyboard_event(VIRTUAL_KEY(0x57));
        assert!(process_keyboard_event(&mut ctx, &alt, true).0);
        rx.try_recv().unwrap();
        let chord = "alt_left+w".parse().unwrap();
        blocking_hotkeys(&ctx).insert(chord);
        for _ in 0..2 {
            for down in [true, false] {
                assert!(process_keyboard_event(&mut ctx, &w, down).0);
                let event = rx.try_recv().unwrap();
                assert_eq!(event.key, Some(Key::W));
                assert_eq!(event.is_key_down, down);
                assert_eq!(event.modifiers, Modifiers::OPT_LEFT);
            }
        }
        assert!(process_keyboard_event(&mut ctx, &alt, false).0);
        assert_eq!(
            rx.try_recv().unwrap().changed_modifier,
            Some(Modifiers::OPT_LEFT)
        );
        blocking_hotkeys(&ctx).remove(&chord);
        assert!(!process_keyboard_event(&mut ctx, &w, true).0);
    }

    #[test]
    fn held_alt_matches_send_but_ordinary_input_heals_a_missed_release() {
        let (mut ctx, rx) = test_context(Some("alt_left".parse().unwrap()));
        assert!(process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), true).0);
        let _ = rx.try_recv().unwrap();
        blocking_hotkeys(&ctx).insert("alt_left+enter".parse().unwrap());
        assert!(process_keyboard_event(&mut ctx, &keyboard_event(VIRTUAL_KEY(0x0D)), true).0);
        let enter = rx.try_recv().unwrap();
        assert_eq!(enter.modifiers, Modifiers::OPT_LEFT);
        assert_eq!(enter.key, Some(Key::Return));
        let ordinary = keyboard_event(VIRTUAL_KEY(0x41));
        assert!(!process_keyboard_event(&mut ctx, &ordinary, true).0);
        assert!(!ctx.current_modifiers.contains(Modifiers::OPT_LEFT));
        assert_eq!(
            rx.try_recv().unwrap().changed_modifier,
            Some(Modifiers::OPT_LEFT)
        );
    }

    #[test]
    fn unregistering_send_swallows_repeats_and_release_but_not_the_next_press() {
        let (mut ctx, rx) = test_context(Some("enter".parse().unwrap()));
        let enter = keyboard_event(VIRTUAL_KEY(0x0D));
        assert!(process_keyboard_event(&mut ctx, &enter, true).0);
        blocking_hotkeys(&ctx).clear();
        assert!(process_keyboard_event(&mut ctx, &enter, true).0);
        assert!(process_keyboard_event(&mut ctx, &enter, false).0);
        assert!(!process_keyboard_event(&mut ctx, &enter, true).0);
        assert_eq!(
            rx.try_iter()
                .map(|event| event.is_key_down)
                .collect::<Vec<_>>(),
            [true, false, true]
        );
    }

    #[test]
    fn conditional_press_blocks_only_when_claimed_and_never_claims_generated_keys() {
        let (mut ctx, rx) = test_context(None);
        let enabled = Arc::new(AtomicBool::new(false));
        let claim = enabled.clone();
        ctx.conditional = Some((
            "v".parse().unwrap(),
            Box::new(move || claim.swap(false, Ordering::SeqCst)),
        ));
        let v = keyboard_event(VIRTUAL_KEY(0x56));
        assert!(!process_keyboard_event(&mut ctx, &v, true).0);
        assert!(!process_keyboard_event(&mut ctx, &v, false).0);
        enabled.store(true, Ordering::SeqCst);
        let generated = KBDLLHOOKSTRUCT {
            flags: LLKHF_INJECTED,
            ..v
        };
        assert!(!process_keyboard_event(&mut ctx, &generated, true).0);
        assert!(!process_keyboard_event(&mut ctx, &generated, false).0);
        assert!(process_keyboard_event(&mut ctx, &v, true).0);
        assert!(process_keyboard_event(&mut ctx, &v, true).0);
        assert!(process_keyboard_event(&mut ctx, &v, false).0);
        assert!(!process_keyboard_event(&mut ctx, &v, true).0);
        assert_eq!(rx.try_iter().filter(|event| event.is_key_down).count(), 4);
    }

    #[test]
    fn tagged_paste_bypasses_ctrl_hotkey_and_all_listener_events() {
        // Cover the blocking manager and non-blocking hold-interruption listener.
        for hotkey in [
            Some(crate::Hotkey::new(Modifiers::CTRL, None).unwrap()),
            None,
        ] {
            let (mut ctx, rx) = test_context(hotkey);
            for (vk, down) in [
                (VK_LCONTROL, true),
                (VIRTUAL_KEY(0x56), true),
                (VIRTUAL_KEY(0x56), false),
                (VK_LCONTROL, false),
            ] {
                let event = KBDLLHOOKSTRUCT {
                    flags: LLKHF_INJECTED,
                    dwExtraInfo: crate::WINDOWS_IGNORED_INPUT_MARKER,
                    ..keyboard_event(vk)
                };
                assert_eq!(
                    process_keyboard_event(&mut ctx, &event, down),
                    (false, false)
                );
            }
            assert!(
                rx.try_recv().is_err(),
                "paste must not start or interrupt dictation"
            );
            assert!(ctx.current_modifiers.is_empty());
            assert!(ctx.blocked_modifiers.is_empty());
        }
    }

    #[test]
    fn other_injected_input_still_triggers_hotkeys() {
        let (mut ctx, rx) = test_context(Some(crate::Hotkey::new(Modifiers::CTRL, None).unwrap()));
        let event = KBDLLHOOKSTRUCT {
            flags: LLKHF_INJECTED,
            dwExtraInfo: 123,
            ..keyboard_event(VK_LCONTROL)
        };
        assert!(process_keyboard_event(&mut ctx, &event, true).0);
        assert!(process_keyboard_event(&mut ctx, &event, false).0);
        assert_eq!(
            rx.try_iter().map(|e| e.is_key_down).collect::<Vec<_>>(),
            [true, false]
        );
    }

    #[test]
    fn marker_does_not_ignore_physical_keys() {
        let (mut ctx, rx) = test_context(Some(crate::Hotkey::new(Modifiers::CTRL, None).unwrap()));
        let event = KBDLLHOOKSTRUCT {
            dwExtraInfo: crate::WINDOWS_IGNORED_INPUT_MARKER,
            ..keyboard_event(VK_LCONTROL)
        };
        assert!(process_keyboard_event(&mut ctx, &event, true).0);
        assert!(rx.try_recv().unwrap().is_key_down);
    }

    #[test]
    fn modifier_hotkeys_block_press_repeat_and_release_on_both_sides() {
        for (modifiers, vk) in [
            (Modifiers::OPT, VK_LMENU),
            (Modifiers::OPT, VK_RMENU),
            (Modifiers::CTRL, VK_LCONTROL),
            (Modifiers::CTRL, VK_RCONTROL),
        ] {
            let (mut ctx, rx) = test_context(Some(crate::Hotkey::new(modifiers, None).unwrap()));
            let event = keyboard_event(vk);
            assert!(process_keyboard_event(&mut ctx, &event, true).0);
            assert_eq!(
                process_keyboard_event(&mut ctx, &event, true),
                (true, false)
            );
            assert_eq!(
                process_keyboard_event(&mut ctx, &event, false),
                (true, false)
            );
            assert_eq!(
                rx.try_iter().map(|e| e.is_key_down).collect::<Vec<_>>(),
                [true, false]
            );
            assert!(ctx.blocked_modifiers.is_empty());
            assert!(ctx.current_modifiers.is_empty());
            assert!(!ctx.menu_mask_sent);
        }
    }

    #[test]
    fn left_alt_hotkey_leaves_right_alt_to_type() {
        let hotkey: crate::Hotkey = "alt_left".parse().unwrap();
        let (mut ctx, _rx) = test_context(Some(hotkey));
        for down in [true, false] {
            assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_RMENU), down).0);
        }
        for down in [true, false] {
            assert!(process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), down).0);
        }
    }

    #[test]
    fn passed_modifier_release_is_not_blocked_by_remaining_hotkey() {
        let (mut ctx, _) = test_context(Some(crate::Hotkey::new(Modifiers::CTRL, None).unwrap()));
        // Shift↓ Ctrl↓ Shift↑: the final Ctrl-only state must not swallow Shift↑.
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LSHIFT), true).0);
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LCONTROL), true).0);
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LSHIFT), false).0);
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LCONTROL), false).0);
    }

    #[test]
    fn blocked_release_stays_blocked_after_binding_is_removed() {
        let (mut ctx, _) = test_context(Some(crate::Hotkey::new(Modifiers::OPT, None).unwrap()));
        assert!(process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), true).0);
        blocking_hotkeys(&ctx).clear();
        assert!(process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), false).0);
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), true).0);
        assert!(!process_keyboard_event(&mut ctx, &keyboard_event(VK_LMENU), false).0);
    }

    fn clear_message_queue() {
        let mut msg = MSG::default();
        unsafe { while PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE).as_bool() {} }
    }

    #[test]
    fn wait_sleeps_until_stopped_and_remembers_an_early_stop() {
        clear_message_queue();
        let stop = Arc::new(StopEvent::new().unwrap());
        let start = Instant::now();
        let stopper = {
            let stop = Arc::clone(&stop);
            thread::spawn(move || {
                thread::sleep(Duration::from_millis(100));
                stop.set();
            })
        };
        wait_for_message_or_stop(&stop);
        assert!(start.elapsed() >= Duration::from_millis(80));
        stopper.join().unwrap();
        // Already set before this wait begins.
        wait_for_message_or_stop(&stop);
        assert!(start.elapsed() < Duration::from_millis(1_500));
    }

    /// Lock, unlock and sleep arrive while the thread rests. They must wake
    /// it to re-arm the hooks well before the safety wake would.
    #[test]
    fn session_and_power_changes_wake_a_resting_listener() {
        for (message, event, sent) in [
            (WM_POWERBROADCAST, PBT_APMRESUMEAUTOMATIC, true),
            (WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK, true),
            (WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK, false),
        ] {
            let (tx, rx) = mpsc::channel();
            let (done, rearmed) = mpsc::channel();
            let stop = Arc::new(StopEvent::new().unwrap());
            let thread_stop = Arc::clone(&stop);
            let resting = thread::spawn(move || {
                let hwnd = unsafe { create_watcher_window() }.expect("watcher window");
                let mut msg = MSG::default();
                drain_thread_messages(&mut msg);
                tx.send(hwnd.0 as isize).unwrap();
                wait_for_message_or_stop(&thread_stop);
                let outcome = drain_thread_messages(&mut msg);
                done.send(take_reinstall_request() || outcome.reinstall_hooks)
                    .unwrap();
                unsafe { destroy_watcher_window(hwnd) };
            });
            let hwnd = HWND(rx.recv().unwrap() as *mut _);
            thread::sleep(Duration::from_millis(50));
            unsafe {
                if sent {
                    SendMessageW(hwnd, message, WPARAM(event), LPARAM(0));
                } else {
                    PostMessageW(hwnd, message, WPARAM(event), LPARAM(0)).unwrap();
                }
            }
            let woke = rearmed.recv_timeout(Duration::from_secs(1));
            stop.set();
            resting.join().unwrap();
            assert_eq!(woke, Ok(true), "message {message:#x}, sent {sent}");
        }
    }

    #[test]
    fn wait_returns_immediately_when_message_is_pending() {
        clear_message_queue();
        unsafe {
            PostQuitMessage(0);
        }
        let start = Instant::now();
        wait_for_message_or_stop(&StopEvent::new().unwrap());
        assert!(start.elapsed() < Duration::from_secs(1));
        clear_message_queue();
    }

    #[test]
    fn drain_messages_stops_on_wm_quit() {
        clear_message_queue();
        unsafe {
            PostQuitMessage(0);
        }
        let mut msg = MSG::default();
        assert!(drain_thread_messages(&mut msg).quit);
        clear_message_queue();
    }

    #[test]
    fn should_block_registered_mouse_hotkey() {
        use crate::types::Hotkey;
        let mut hotkeys = std::collections::HashSet::new();
        hotkeys.insert(Hotkey::new(Modifiers::empty(), Key::MouseX1).unwrap());
        let blocking_hotkeys = Some(std::sync::Arc::new(std::sync::Mutex::new(hotkeys)));

        assert!(should_block_hotkey(
            &blocking_hotkeys,
            &Default::default(),
            Modifiers::empty(),
            Some(Key::MouseX1)
        ));
        assert!(!should_block_hotkey(
            &blocking_hotkeys,
            &Default::default(),
            Modifiers::empty(),
            Some(Key::MouseX2)
        ));
    }

    fn post_thread_message(message: u32, wparam: usize) {
        use windows::Win32::System::Threading::GetCurrentThreadId;
        use windows::Win32::UI::WindowsAndMessaging::PostThreadMessageW;
        unsafe {
            PostThreadMessageW(GetCurrentThreadId(), message, WPARAM(wparam), LPARAM(0)).unwrap();
        }
    }

    #[test]
    fn drain_reports_session_unlock_with_reinstall() {
        clear_message_queue();
        post_thread_message(WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK);
        let mut msg = MSG::default();
        let outcome = drain_thread_messages(&mut msg);
        assert!(outcome.reconcile);
        assert!(outcome.reinstall_hooks);
        assert!(!outcome.quit);
        clear_message_queue();
    }

    #[test]
    fn drain_reports_session_lock_without_reinstall() {
        clear_message_queue();
        post_thread_message(WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK);
        let mut msg = MSG::default();
        let outcome = drain_thread_messages(&mut msg);
        assert!(outcome.reconcile);
        assert!(!outcome.reinstall_hooks);
        clear_message_queue();
    }

    #[test]
    fn drain_ignores_unrelated_session_events() {
        clear_message_queue();
        // WTS_SESSION_LOGOFF (0x6) is not a state we react to.
        post_thread_message(WM_WTSSESSION_CHANGE, 0x6);
        let mut msg = MSG::default();
        let outcome = drain_thread_messages(&mut msg);
        assert!(!outcome.reconcile);
        assert!(!outcome.reinstall_hooks);
        clear_message_queue();
    }

    #[test]
    fn drain_reports_resume_with_reinstall() {
        clear_message_queue();
        post_thread_message(WM_POWERBROADCAST, PBT_APMRESUMEAUTOMATIC);
        let mut msg = MSG::default();
        let outcome = drain_thread_messages(&mut msg);
        assert!(outcome.reconcile);
        assert!(outcome.reinstall_hooks);
        assert!(!outcome.quit);
        clear_message_queue();
    }

    #[test]
    fn drain_ignores_non_resume_power_events() {
        clear_message_queue();
        // PBT_APMSUSPEND (0x4): nothing to re-arm while going down.
        post_thread_message(WM_POWERBROADCAST, 0x4);
        let mut msg = MSG::default();
        let outcome = drain_thread_messages(&mut msg);
        assert!(!outcome.reconcile);
        assert!(!outcome.reinstall_hooks);
        clear_message_queue();
    }

    /// Drive the wndproc directly, as SendMessage delivery would. A null HWND
    /// is fine: DefWindowProcW ignores messages for windows it can't resolve,
    /// and our handling never touches the handle.
    fn send_to_wndproc(msg: u32, wparam: usize) {
        unsafe {
            watcher_wndproc(HWND::default(), msg, WPARAM(wparam), LPARAM(0));
        }
    }

    #[test]
    fn wndproc_requests_reinstall_on_resume() {
        let _ = take_reinstall_request();
        send_to_wndproc(WM_POWERBROADCAST, PBT_APMRESUMESUSPEND);
        assert!(take_reinstall_request());
        // The request is consumed by the take.
        assert!(!take_reinstall_request());
    }

    #[test]
    fn wndproc_requests_reinstall_on_session_unlock() {
        let _ = take_reinstall_request();
        send_to_wndproc(WM_WTSSESSION_CHANGE, WTS_SESSION_UNLOCK);
        assert!(take_reinstall_request());
    }

    #[test]
    fn wndproc_does_not_request_reinstall_on_lock_or_suspend() {
        let _ = take_reinstall_request();
        send_to_wndproc(WM_WTSSESSION_CHANGE, WTS_SESSION_LOCK);
        send_to_wndproc(WM_POWERBROADCAST, 0x4); // PBT_APMSUSPEND
        assert!(!take_reinstall_request());
    }

    // stale_modifiers / release_events themselves are covered in
    // crate::platform::state, where they now live.

    #[test]
    fn adoption_picks_up_missed_presses() {
        let adopt = adoptable_modifiers(
            Modifiers::CTRL_LEFT,
            Modifiers::CTRL_LEFT | Modifiers::SHIFT_LEFT,
            false,
        );
        assert_eq!(adopt, Modifiers::SHIFT_LEFT);
    }

    #[test]
    fn adoption_skips_ctrl_left_while_altgr_phantom_held() {
        // AltGr held: GetAsyncKeyState reports LCtrl+RAlt down, but only
        // OptRight reflects a user keypress. CTRL_LEFT must not be adopted.
        let adopt = adoptable_modifiers(
            Modifiers::OPT_RIGHT,
            Modifiers::CTRL_LEFT | Modifiers::OPT_RIGHT,
            true,
        );
        assert_eq!(adopt, Modifiers::empty());
    }

    #[test]
    fn adoption_keeps_other_modifiers_while_altgr_phantom_held() {
        // A genuinely-held Shift missed during a secure desktop transition
        // is still adopted while the phantom flag is set.
        let adopt = adoptable_modifiers(
            Modifiers::OPT_RIGHT,
            Modifiers::CTRL_LEFT | Modifiers::OPT_RIGHT | Modifiers::SHIFT_LEFT,
            true,
        );
        assert_eq!(adopt, Modifiers::SHIFT_LEFT);
    }

    #[test]
    fn menu_mask_fires_for_blocked_key_under_win() {
        assert!(needs_menu_mask(true, Modifiers::CMD_LEFT, false));
    }

    #[test]
    fn menu_mask_fires_under_alt() {
        // Alt has the sibling heuristic: a lone Alt tap focuses the menu bar.
        assert!(needs_menu_mask(
            true,
            Modifiers::OPT_LEFT | Modifiers::SHIFT_LEFT,
            false
        ));
    }

    #[test]
    fn menu_mask_only_when_blocking() {
        assert!(!needs_menu_mask(false, Modifiers::CMD_LEFT, false));
    }

    #[test]
    fn menu_mask_once_per_hold() {
        // Covers auto-repeat and the release edge of an already-masked press.
        assert!(!needs_menu_mask(true, Modifiers::CMD_LEFT, true));
    }

    #[test]
    fn menu_mask_not_for_ctrl_shift_combos() {
        // Ctrl/Shift releases trigger no shell menu; no mask needed.
        assert!(!needs_menu_mask(
            true,
            Modifiers::CTRL_LEFT | Modifiers::SHIFT_LEFT,
            false
        ));
    }

    #[test]
    fn menu_mask_vk_is_inert_to_our_own_mapping() {
        // Load-bearing: the injected mask must fall through the hook to
        // reach the shell. The dwExtraInfo marker guarantees that for our
        // own injections; this pins the fallback property that the VK maps
        // to nothing, so even an unmarked vkE8 press stays a no-op.
        assert!(vk_to_modifier(MENU_MASK_VK).is_none());
        assert!(map_key(MENU_MASK_VK, 0, false).is_none());
    }

    #[test]
    fn reconcile_clears_mask_flag_when_hold_ends_off_desktop() {
        // Win+L: the Win-up happens on the secure desktop and never reaches
        // the hook. Reconciliation emits the stale release and must also
        // clear the mask flag so the next hold gets its own mask. (No keys
        // are physically held while tests run, so GetAsyncKeyState reports
        // everything up and CMD_LEFT reads as stale.)
        let (tx, rx) = mpsc::channel();
        let mut ctx = HookContext {
            event_sender: tx,
            current_modifiers: Modifiers::CMD_LEFT,
            blocked_modifiers: Modifiers::empty(),
            blocked_keys: Default::default(),
            interrupted_keys: Default::default(),
            blocking_hotkeys: None,
            conditional: None,
            altgr_phantom_ctrl: false,
            menu_mask_sent: true,
        };
        reconcile_modifiers(&mut ctx, None);
        assert_eq!(ctx.current_modifiers, Modifiers::empty());
        assert!(!ctx.menu_mask_sent);
        // The stale CMD_LEFT was cleared via a synthetic release event.
        let release = rx.try_recv().expect("expected a synthetic release");
        assert_eq!(release.changed_modifier, Some(Modifiers::CMD_LEFT));
        assert!(!release.is_key_down);
    }

    #[test]
    fn phantom_flag_never_releases_a_tracked_ctrl() {
        // User really holds LCtrl, then AltGr: CTRL_LEFT is tracked from its
        // own event and physically down, so it must be neither stale nor
        // re-adopted.
        let tracked = Modifiers::CTRL_LEFT | Modifiers::OPT_RIGHT;
        let physical = Modifiers::CTRL_LEFT | Modifiers::OPT_RIGHT;
        assert_eq!(stale_modifiers(tracked, physical), Modifiers::empty());
        assert_eq!(
            adoptable_modifiers(tracked, physical, true),
            Modifiers::empty()
        );
    }
}
