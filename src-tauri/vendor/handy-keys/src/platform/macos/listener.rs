//! macOS keyboard listener using CGEventTap

use std::cell::Cell;
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::atomic::AtomicBool;
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

use objc2_core_foundation::{CFMachPort, CFRetained, CFRunLoop, CFRunLoopSource};
use objc2_core_graphics::{
    CGEvent, CGEventField, CGEventFlags, CGEventMask, CGEventSource, CGEventSourceStateID,
    CGEventTapCallBack, CGEventTapLocation, CGEventTapOptions, CGEventTapPlacement,
    CGEventTapProxy, CGEventType,
};

use crate::error::{Error, Result};
use crate::platform::state::{BlockingHotkeys, ConditionalHotkey, ListenerState};
use crate::types::{Key, KeyEvent, Modifiers};

use super::keycode::{flags_have_alpha_shift, flags_have_fn, keycode_to_key, keycode_to_modifier};
use super::permissions::check_accessibility;

/// The tap thread's run loop, handed back to the public listener so Drop can
/// stop it. CFRunLoop is one of the documented thread-safe CF types; objc2
/// doesn't mark it Send, hence the wrapper.
pub(crate) struct TapRunLoop(CFRetained<CFRunLoop>);

unsafe impl Send for TapRunLoop {}

impl TapRunLoop {
    /// Stop the tap thread's run loop. Callable from any thread.
    ///
    /// A bare CFRunLoopStop only affects a loop that is currently between
    /// entry and exit — the stop flag lives in per-run data that is reset on
    /// every entry — so a stop landing in the gap between the `running`
    /// check and CFRunLoopRun entering would be silently lost and the tap
    /// thread would park forever. Enqueue the stop as a run-loop block
    /// instead: the block queue persists across entries, so the request
    /// executes either right away (after the wake-up) or at the next entry.
    /// Both behaviors verified empirically on macOS 26.5: a pre-entry
    /// CFRunLoopStop is a no-op, a pre-entry enqueued block stops the loop
    /// the moment it is entered.
    pub(crate) fn stop(&self) {
        let block = block2::StackBlock::new(|| {
            if let Some(rl) = CFRunLoop::current() {
                rl.stop();
            }
        });
        unsafe {
            self.0.perform_block(
                objc2_core_foundation::kCFRunLoopCommonModes.map(|m| m.as_ref()),
                Some(&block),
            );
        }
        self.0.wake_up();
    }
}

/// Internal listener state returned to KeyboardListener
pub(crate) struct MacOSListenerState {
    pub event_receiver: Receiver<KeyEvent>,
    pub thread_handle: Option<JoinHandle<()>>,
    pub running: Arc<AtomicBool>,
    pub blocking_hotkeys: Option<BlockingHotkeys>,
    pub run_loop: TapRunLoop,
}

/// Spawn a macOS keyboard listener using CGEventTap
pub(crate) fn spawn(
    blocking_hotkeys: Option<BlockingHotkeys>,
    conditional: Option<ConditionalHotkey>,
) -> Result<MacOSListenerState> {
    if !check_accessibility() {
        return Err(Error::AccessibilityNotGranted);
    }

    let (tx, rx) = mpsc::channel();
    let mut state = ListenerState::new(tx, blocking_hotkeys.clone());
    state.conditional = conditional;
    let state = Arc::new(Mutex::new(state));
    let running = Arc::new(AtomicBool::new(true));

    // Channel reporting event tap creation: the tap thread's run loop on
    // success (needed to stop it later), or an error message.
    let (init_tx, init_rx) = mpsc::channel::<std::result::Result<TapRunLoop, String>>();

    let thread_state = Arc::clone(&state);
    let thread_running = Arc::clone(&running);

    let handle = thread::spawn(move || {
        run_event_tap(thread_state, thread_running, init_tx);
    });

    // Wait for the event tap to be created
    let run_loop = match init_rx.recv() {
        Ok(Ok(run_loop)) => run_loop,
        Ok(Err(msg)) => {
            return Err(Error::EventTapCreationFailed(msg));
        }
        Err(_) => {
            return Err(Error::EventTapCreationFailed(
                "Event tap thread terminated unexpectedly".to_string(),
            ));
        }
    };

    Ok(MacOSListenerState {
        event_receiver: rx,
        thread_handle: Some(handle),
        running,
        blocking_hotkeys,
        run_loop,
    })
}

/// Reconcile internally tracked modifiers against the actual CGEventFlags from the OS.
///
/// This corrects drift caused by missed events (e.g., tap disabled by timeout, system
/// interruptions like Mission Control or screen lock). On FlagsChanged, apply
/// the side-specific change first: the flags describe the state after it.
fn reconcile_modifiers(current: &mut Modifiers, flags: CGEventFlags) {
    // If OS says a modifier group is NOT held, clear our tracked bits.
    // This fixes "stuck modifier" from missed release events.
    if !flags.contains(CGEventFlags::MaskControl) {
        current.remove(Modifiers::CTRL_LEFT | Modifiers::CTRL_RIGHT);
    }
    if !flags.contains(CGEventFlags::MaskShift) {
        current.remove(Modifiers::SHIFT_LEFT | Modifiers::SHIFT_RIGHT);
    }
    if !flags.contains(CGEventFlags::MaskCommand) {
        current.remove(Modifiers::CMD_LEFT | Modifiers::CMD_RIGHT);
    }
    if !flags.contains(CGEventFlags::MaskAlternate) {
        current.remove(Modifiers::OPT_LEFT | Modifiers::OPT_RIGHT);
    }

    // If OS says a modifier group IS held but we have no bits for it,
    // we missed a press event. Default to left side as fallback.
    if flags.contains(CGEventFlags::MaskControl) && !current.intersects(Modifiers::CTRL) {
        current.insert(Modifiers::CTRL_LEFT);
    }
    if flags.contains(CGEventFlags::MaskShift) && !current.intersects(Modifiers::SHIFT) {
        current.insert(Modifiers::SHIFT_LEFT);
    }
    if flags.contains(CGEventFlags::MaskCommand) && !current.intersects(Modifiers::CMD) {
        current.insert(Modifiers::CMD_LEFT);
    }
    if flags.contains(CGEventFlags::MaskAlternate) && !current.intersects(Modifiers::OPT) {
        current.insert(Modifiers::OPT_LEFT);
    }
}

/// Context handed to the event tap callback through the refcon pointer.
///
/// `tap` is filled in right after `CGEventTapCreate` returns. The callback and
/// `run_event_tap` execute on the same thread (callbacks only fire while that
/// thread runs its run loop), so a plain `Cell` is sound.
struct CallbackCtx {
    state: Arc<Mutex<ListenerState>>,
    tap: Cell<Option<NonNull<CFMachPort>>>,
}

/// Command shortcuts follow the active layout, which may move letters
/// away from their ANSI positions. Leave ordinary physical key events intact.
fn shortcut_key(event: &CGEvent, physical: Option<Key>) -> Option<Key> {
    let mut chars = [0u16; 2];
    let mut len = 0;
    // SAFETY: both output pointers are valid for the supplied capacity.
    unsafe { CGEvent::keyboard_get_unicode_string(Some(event), 2, &mut len, chars.as_mut_ptr()) };
    if len == 1 && chars[0] <= 127 {
        let letter = chars[0] as u8;
        if letter.is_ascii_alphabetic() {
            return (letter as char)
                .to_ascii_lowercase()
                .to_string()
                .parse()
                .ok();
        }
        if letter.is_ascii_graphic() {
            return None;
        }
    }
    physical
}

/// The callback function for the event tap
///
/// Returns NULL to block the event, or the event pointer to pass it through.
unsafe extern "C-unwind" fn event_tap_callback(
    _proxy: CGEventTapProxy,
    event_type: CGEventType,
    event: NonNull<CGEvent>,
    user_info: *mut c_void,
) -> *mut CGEvent {
    // Safety: user_info is the CallbackCtx owned by run_event_tap
    let ctx = &*(user_info as *const CallbackCtx);

    // Handle tap-disable pseudo-events before touching the state lock: macOS
    // stops delivering real events until the tap is re-enabled, so recovery
    // must not depend on the mutex being healthy. Re-enabling from the
    // callback (rather than polling CGEventTapIsEnabled from the run loop) is
    // the Apple-documented pattern and avoids recurring WindowServer RPCs —
    // those leak kernel IPC vouchers and eventually panic the whole machine
    // (cjpais/Handy#1827).
    if matches!(
        event_type,
        CGEventType::TapDisabledByTimeout | CGEventType::TapDisabledByUserInput
    ) {
        if let Some(tap) = ctx.tap.get() {
            CGEvent::tap_enable(tap.as_ref(), true);
        }
        // Reconcile modifiers: we may have missed events while disabled.
        if let Ok(mut state) = ctx.state.lock() {
            state.blocked_keys.clear();
            state.held.clear();
            reconcile_modifiers(
                &mut state.current_modifiers,
                CGEventSource::flags_state(CGEventSourceStateID::CombinedSessionState),
            );
        }
        return event.as_ptr();
    }

    let cg_event = event.as_ref();
    // Our injected paste and Return must not release a physical press the
    // tap is still swallowing, or trigger another shortcut.
    if CGEvent::integer_value_field(Some(cg_event), CGEventField::EventSourceUnixProcessID)
        == i64::from(std::process::id())
    {
        return event.as_ptr();
    }
    let flags = CGEvent::flags(Some(cg_event));

    let mut should_block = false;

    if let Ok(mut state) = ctx.state.lock() {
        // FlagsChanged is reconciled after applying the keycode below.
        if event_type != CGEventType::FlagsChanged {
            reconcile_modifiers(&mut state.current_modifiers, flags);
        }

        // Build side-specific modifiers from internally tracked state + FN from flags
        let modifiers = if flags_have_fn(flags) {
            state.current_modifiers | Modifiers::FN
        } else {
            state.current_modifiers & !Modifiers::FN
        };

        match event_type {
            CGEventType::KeyDown => {
                let keycode = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::KeyboardEventKeycode,
                ) as u16;

                let key = keycode_to_key(keycode);

                // Skip keycodes we can't map (e.g. special function keys like
                // Mission Control's 0xA0, or the Globe key's configured action).
                // A key-less KeyEvent carries no usable information, and the
                // Windows/Linux backends already emit mapped keys only.
                if key.is_none() {
                    return event.as_ptr();
                }

                // Autorepeat carries no new edge, and unlike Windows and Linux,
                // macOS keeps repeating the held key across modifier changes.
                // Forwarding it would make a repeat look like a fresh press of a
                // combo whose modifiers were touched mid-hold. Repeats follow
                // the original press even if it unregistered the shortcut.
                let is_autorepeat = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::KeyboardEventAutorepeat,
                ) != 0;
                if is_autorepeat {
                    should_block = state.blocked_keys.contains(&keycode);
                } else {
                    should_block = state.should_block(modifiers, key)
                        || state.conditional.as_ref().is_some_and(|(hotkey, claim)| {
                            hotkey.modifiers.matches(modifiers)
                                && hotkey.key == shortcut_key(cg_event, key)
                                && claim()
                        });
                    if should_block {
                        if let Some(key) = key {
                            state.held.insert(key);
                        }
                        state.blocked_keys.insert(keycode);
                    } else {
                        state.blocked_keys.remove(&keycode);
                    }
                    let _ = state.event_sender.send(KeyEvent {
                        modifiers,
                        key,
                        is_key_down: true,
                        changed_modifier: None,
                    });
                }
            }
            CGEventType::KeyUp => {
                let keycode = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::KeyboardEventKeycode,
                ) as u16;

                let key = keycode_to_key(keycode);

                // Skip unmapped keycodes (same as KeyDown)
                if key.is_none() {
                    return event.as_ptr();
                }

                // Block key up if we blocked key down (to be consistent)
                should_block = state.blocked_keys.remove(&keycode);
                if let Some(key) = key {
                    state.held.remove(&key);
                }

                let _ = state.event_sender.send(KeyEvent {
                    modifiers,
                    key,
                    is_key_down: false,
                    changed_modifier: None,
                });
            }
            CGEventType::FlagsChanged => {
                let keycode = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::KeyboardEventKeycode,
                ) as u16;

                let changed_modifier = keycode_to_modifier(keycode);

                // Check if this is a lock key (e.g., Caps Lock) which comes through
                // as FlagsChanged but isn't a traditional modifier
                let lock_key = keycode_to_key(keycode);

                // Handle lock keys specially - they come through FlagsChanged
                // but don't change our tracked modifier state
                if let Some(key) = lock_key {
                    let is_key_down = flags_have_alpha_shift(flags);

                    should_block = if is_key_down {
                        let block = state.should_block(modifiers, Some(key));
                        if block {
                            state.held.insert(key);
                        }
                        block
                    } else {
                        state.held.remove(&key)
                    };

                    let _ = state.event_sender.send(KeyEvent {
                        modifiers,
                        key: Some(key),
                        is_key_down,
                        changed_modifier: None,
                    });
                } else if let Some(modifier_bit) = changed_modifier {
                    // Another tap can swallow Option down but pass its release.
                    // Keep the keycode's side, then clear any group macOS says
                    // is up so the release cannot become a phantom press.
                    state.current_modifiers.toggle(modifier_bit);
                    reconcile_modifiers(&mut state.current_modifiers, flags);
                    let is_key_down = state.current_modifiers.contains(modifier_bit);

                    // Re-derive modifiers after update (include FN from flags)
                    let new_modifiers = if flags_have_fn(flags) {
                        state.current_modifiers | Modifiers::FN
                    } else {
                        state.current_modifiers & !Modifiers::FN
                    };

                    // Check if this modifier-only combo should be blocked
                    if is_key_down {
                        should_block = state.should_block(new_modifiers, None);
                    }

                    let _ = state.event_sender.send(KeyEvent {
                        modifiers: new_modifiers,
                        key: None,
                        is_key_down,
                        changed_modifier,
                    });
                } else if keycode == 0x3F {
                    // FN key itself — tracked via flags, not keycode state
                    let had_fn = modifiers.contains(Modifiers::FN);
                    let has_fn = flags_have_fn(flags);
                    if had_fn != has_fn {
                        let new_modifiers = if has_fn {
                            state.current_modifiers | Modifiers::FN
                        } else {
                            state.current_modifiers & !Modifiers::FN
                        };

                        if has_fn {
                            should_block = state.should_block(new_modifiers, None);
                        }

                        let _ = state.event_sender.send(KeyEvent {
                            modifiers: new_modifiers,
                            key: None,
                            is_key_down: has_fn,
                            changed_modifier: Some(Modifiers::FN),
                        });
                    }
                }
            }
            // As with side buttons, track registered clicks for chords.
            // A button-up can arrive after the last modifier was released.
            CGEventType::LeftMouseDown
            | CGEventType::RightMouseDown
            | CGEventType::LeftMouseUp
            | CGEventType::RightMouseUp => {
                let key = if matches!(
                    event_type,
                    CGEventType::LeftMouseDown | CGEventType::LeftMouseUp
                ) {
                    Key::MouseLeft
                } else {
                    Key::MouseRight
                };
                let is_key_down = matches!(
                    event_type,
                    CGEventType::LeftMouseDown | CGEventType::RightMouseDown
                );
                let released = !is_key_down && state.held.remove(&key);
                if !modifiers.is_empty() || released {
                    if is_key_down && state.should_block(modifiers, Some(key)) {
                        state.held.insert(key);
                    }
                    let _ = state.event_sender.send(KeyEvent {
                        modifiers,
                        key: Some(key),
                        is_key_down,
                        changed_modifier: None,
                    });
                }
            }
            CGEventType::OtherMouseDown => {
                let button_number = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::MouseEventButtonNumber,
                );
                let key = match button_number {
                    2 => Some(Key::MouseMiddle),
                    3 => Some(Key::MouseX1),
                    4 => Some(Key::MouseX2),
                    _ => None, // Unknown button
                };
                if let Some(key) = key {
                    if state.should_block(modifiers, Some(key)) {
                        state.held.insert(key);
                    }
                    let _ = state.event_sender.send(KeyEvent {
                        modifiers,
                        key: Some(key),
                        is_key_down: true,
                        changed_modifier: None,
                    });
                }
            }
            CGEventType::OtherMouseUp => {
                let button_number = CGEvent::integer_value_field(
                    Some(cg_event),
                    CGEventField::MouseEventButtonNumber,
                );
                let key = match button_number {
                    2 => Some(Key::MouseMiddle),
                    3 => Some(Key::MouseX1),
                    4 => Some(Key::MouseX2),
                    _ => None,
                };
                if let Some(key) = key {
                    state.held.remove(&key);
                    let _ = state.event_sender.send(KeyEvent {
                        modifiers,
                        key: Some(key),
                        is_key_down: false,
                        changed_modifier: None,
                    });
                }
            }
            // TapDisabledByTimeout/TapDisabledByUserInput are handled (and
            // returned from) before the state lock above.
            _ => {}
        }
    }

    if should_block {
        // Block the event from reaching other applications
        std::ptr::null_mut()
    } else {
        // Pass the event through unchanged
        event.as_ptr()
    }
}

/// Run the event tap in a dedicated thread
fn run_event_tap(
    state: Arc<Mutex<ListenerState>>,
    running: Arc<AtomicBool>,
    init_tx: Sender<std::result::Result<TapRunLoop, String>>,
) {
    // Event types we want to monitor
    let event_mask: CGEventMask = (1 << CGEventType::KeyDown.0)
        | (1 << CGEventType::KeyUp.0)
        | (1 << CGEventType::FlagsChanged.0)
        // Mouse buttons
        | (1 << CGEventType::LeftMouseDown.0)
        | (1 << CGEventType::LeftMouseUp.0)
        | (1 << CGEventType::RightMouseDown.0)
        | (1 << CGEventType::RightMouseUp.0)
        | (1 << CGEventType::OtherMouseDown.0)
        | (1 << CGEventType::OtherMouseUp.0);

    // Callback context, handed to the tap as a raw refcon pointer
    let ctx_ptr = Box::into_raw(Box::new(CallbackCtx {
        state: Arc::clone(&state),
        tap: Cell::new(None),
    }));

    let callback: CGEventTapCallBack = Some(event_tap_callback);

    // Use Default mode (not ListenOnly) to enable optional event blocking
    let tap: Option<CFRetained<CFMachPort>> = unsafe {
        CGEvent::tap_create(
            CGEventTapLocation::SessionEventTap,
            CGEventTapPlacement::HeadInsertEventTap,
            CGEventTapOptions::Default,
            event_mask,
            callback,
            ctx_ptr as *mut c_void,
        )
    };

    let tap = match tap {
        Some(t) => t,
        None => {
            // Cleanup
            unsafe {
                drop(Box::from_raw(ctx_ptr));
            }
            let _ = init_tx.send(Err(
                "Failed to create event tap. Your terminal app may need accessibility permission in System Settings > Privacy & Security > Accessibility".to_string()
            ));
            return;
        }
    };

    // Give the callback the tap port so it can re-enable on TapDisabledBy*
    // pseudo-events. No race: callbacks only run on this thread's run loop,
    // which hasn't started yet.
    unsafe { (*ctx_ptr).tap.set(Some(NonNull::from(&*tap))) };

    // Create run loop source
    let source: Option<CFRetained<CFRunLoopSource>> =
        CFMachPort::new_run_loop_source(None, Some(&tap), 0);

    let source = match source {
        Some(s) => s,
        None => {
            unsafe {
                CFMachPort::invalidate(&tap);
                drop(Box::from_raw(ctx_ptr));
            }
            let _ = init_tx.send(Err("Failed to create run loop source".to_string()));
            return;
        }
    };

    // Get the current run loop and add the source
    let run_loop = CFRunLoop::current();

    // Unwrap the Option<CFRetained<CFRunLoop>> - current() should always succeed on a valid thread
    let run_loop = match run_loop {
        Some(rl) => rl,
        None => {
            unsafe {
                CFMachPort::invalidate(&tap);
                drop(Box::from_raw(ctx_ptr));
            }
            let _ = init_tx.send(Err("Failed to get current run loop".to_string()));
            return;
        }
    };

    run_loop.add_source(Some(&source), unsafe {
        objc2_core_foundation::kCFRunLoopCommonModes
    });
    CGEvent::tap_enable(&tap, true);

    // Signal successful initialization, handing back this thread's run loop
    // so KeyboardListener::drop can stop it.
    let _ = init_tx.send(Ok(TapRunLoop(run_loop.clone())));

    // Park in the run loop: no periodic wakeups, no watchdog. v0.3.2 cycled
    // CFRunLoopRunInMode every 100ms and polled CGEventTapIsEnabled each
    // pass; that RPC leaked kernel IPC vouchers until macOS panicked with
    // "Cannot grow ipc space beyond IVAC_ENTRIES_MAX" (cjpais/Handy#1827),
    // and even the bare 100ms cycling cost ~10 mach messages/sec. Tap
    // recovery is event-driven in event_tap_callback; shutdown goes through
    // TapRunLoop::stop. Guarded by `running` in case the loop returns
    // without a stop request; bail out if the tap's port died (e.g. the
    // accessibility permission was revoked) so we don't spin on a dead
    // source.
    while running.load(std::sync::atomic::Ordering::SeqCst) {
        CFRunLoop::run();

        if !CFMachPort::is_valid(&tap) {
            break;
        }
    }

    // Cleanup
    run_loop.remove_source(Some(&source), unsafe {
        objc2_core_foundation::kCFRunLoopCommonModes
    });
    CGEvent::tap_enable(&tap, false);
    CFMachPort::invalidate(&tap);
    unsafe {
        drop(Box::from_raw(ctx_ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    use objc2_core_foundation::CFRunLoopTimer;

    // Feed the callback directly. No event is posted to the user's desktop.
    fn modifier_events(events: &[(u16, CGEventFlags)]) -> Vec<KeyEvent> {
        let (tx, rx) = mpsc::channel();
        let ctx = CallbackCtx {
            state: Arc::new(Mutex::new(ListenerState::new(tx, None))),
            tap: Cell::new(None),
        };
        for &(code, flags) in events {
            let event = CGEvent::new_keyboard_event(None, code, true).unwrap();
            CGEvent::set_type(Some(&event), CGEventType::FlagsChanged);
            CGEvent::set_integer_value_field(
                Some(&event),
                CGEventField::EventSourceUnixProcessID,
                0,
            );
            CGEvent::set_flags(Some(&event), flags);
            unsafe {
                event_tap_callback(
                    std::ptr::null_mut(),
                    CGEventType::FlagsChanged,
                    NonNull::from(&*event),
                    &ctx as *const CallbackCtx as *mut c_void,
                );
            }
        }
        rx.try_iter().collect()
    }

    fn callback(
        ctx: &CallbackCtx,
        kind: CGEventType,
        code: u16,
        flags: CGEventFlags,
        pid: i64,
    ) -> bool {
        let event = CGEvent::new_keyboard_event(None, code, kind != CGEventType::KeyUp).unwrap();
        CGEvent::set_type(Some(&event), kind);
        CGEvent::set_flags(Some(&event), flags);
        CGEvent::set_integer_value_field(Some(&event), CGEventField::EventSourceUnixProcessID, pid);
        unsafe {
            event_tap_callback(
                std::ptr::null_mut(),
                kind,
                NonNull::from(&*event),
                ctx as *const CallbackCtx as *mut c_void,
            )
            .is_null()
        }
    }

    #[test]
    fn our_own_f20_is_ignored_but_external_edges_reach_the_listener() {
        let (tx, rx) = mpsc::channel();
        let ctx = CallbackCtx {
            state: Arc::new(Mutex::new(ListenerState::new(tx, None))),
            tap: Cell::new(None),
        };
        for kind in [CGEventType::KeyDown, CGEventType::KeyUp] {
            assert!(!callback(
                &ctx,
                kind,
                0x5a,
                CGEventFlags::empty(),
                i64::from(std::process::id())
            ));
            assert!(rx.try_recv().is_err());
            assert!(!callback(&ctx, kind, 0x5a, CGEventFlags::empty(), 0));
            let event = rx.try_recv().unwrap();
            assert_eq!(event.key, Some(Key::F20));
            assert_eq!(event.is_key_down, kind == CGEventType::KeyDown);
        }
    }

    #[test]
    fn write_blocks_w_during_a_modified_click_or_caps_lock_only() {
        let ctrl = CGEventFlags::MaskControl;
        let none = CGEventFlags::empty();
        for (key, down, up, code, flags) in [
            (
                Key::MouseLeft,
                CGEventType::LeftMouseDown,
                CGEventType::LeftMouseUp,
                0,
                ctrl,
            ),
            (
                Key::MouseRight,
                CGEventType::RightMouseDown,
                CGEventType::RightMouseUp,
                0,
                ctrl,
            ),
            (
                Key::CapsLock,
                CGEventType::FlagsChanged,
                CGEventType::FlagsChanged,
                0x39,
                ctrl | CGEventFlags::MaskAlphaShift,
            ),
        ] {
            let (tx, _rx) = mpsc::channel();
            let hold = crate::Hotkey::new(Modifiers::CTRL, key).unwrap();
            let mut chord = crate::Hotkey::new(Modifiers::CTRL, Key::W).unwrap();
            chord.held_key = Some(key);
            let blocking = Arc::new(Mutex::new(std::collections::HashSet::from([hold])));
            let ctx = CallbackCtx {
                state: Arc::new(Mutex::new(ListenerState::new(tx, Some(blocking.clone())))),
                tap: Cell::new(None),
            };
            callback(&ctx, CGEventType::FlagsChanged, 0x3b, ctrl, 0);
            callback(&ctx, down, code, flags, 0);
            blocking.lock().unwrap().insert(chord);
            assert!(callback(&ctx, CGEventType::KeyDown, 0x0d, ctrl, 0));
            assert!(callback(&ctx, CGEventType::KeyUp, 0x0d, ctrl, 0));
            callback(&ctx, CGEventType::FlagsChanged, 0x3b, none, 0);
            callback(&ctx, up, code, none, 0);
            callback(&ctx, CGEventType::FlagsChanged, 0x3b, ctrl, 0);
            assert!(!callback(&ctx, CGEventType::KeyDown, 0x0d, ctrl, 0));
        }
    }

    #[test]
    fn command_v_follows_the_layout_and_ignores_our_own_paste() {
        let (tx, _rx) = mpsc::channel();
        let mut state = ListenerState::new(tx, None);
        state.conditional = Some((
            crate::Hotkey::new(Modifiers::CMD, Key::V).unwrap(),
            Box::new(|| true),
        ));
        let ctx = CallbackCtx {
            state: Arc::new(Mutex::new(state)),
            tap: Cell::new(None),
        };
        let blocked = |code, letter: u8, flags, pid| {
            let event = CGEvent::new_keyboard_event(None, code, true).unwrap();
            CGEvent::set_flags(Some(&event), flags);
            CGEvent::set_integer_value_field(
                Some(&event),
                CGEventField::EventSourceUnixProcessID,
                pid,
            );
            unsafe {
                CGEvent::keyboard_set_unicode_string(Some(&event), 1, &u16::from(letter));
                event_tap_callback(
                    std::ptr::null_mut(),
                    CGEventType::KeyDown,
                    NonNull::from(&*event),
                    &ctx as *const CallbackCtx as *mut c_void,
                )
                .is_null()
            }
        };
        let cmd = CGEventFlags::MaskCommand;
        assert!(!blocked(9, b'v', cmd, i64::from(std::process::id())));
        assert!(!blocked(9, b'v', cmd | CGEventFlags::MaskShift, 0));
        assert!(!blocked(9, b'k', cmd, 0));
        assert!(blocked(9, b'v', cmd, 0));
        assert!(blocked(47, b'v', cmd, 0));
    }

    #[test]
    fn option_release_without_its_press_does_not_mask_draw() {
        // The push-to-talk tap consumed Option down. Draw sees only its release
        // followed by two left Shift taps, with no intervening key or click.
        let events = modifier_events(&[
            (0x3a, CGEventFlags::empty()),
            (0x38, CGEventFlags::MaskShift),
            (0x38, CGEventFlags::empty()),
            (0x38, CGEventFlags::MaskShift),
            (0x38, CGEventFlags::empty()),
        ]);
        let downs: Vec<_> = events
            .iter()
            .filter(|event| event.is_key_down)
            .map(|event| event.modifiers)
            .collect();
        assert_eq!(downs, [Modifiers::SHIFT_LEFT, Modifiers::SHIFT_LEFT]);
        assert!(events.last().unwrap().modifiers.is_empty());
    }

    #[test]
    fn releasing_one_shift_keeps_the_other_side_held() {
        let events = modifier_events(&[
            (0x3c, CGEventFlags::MaskShift),
            (0x38, CGEventFlags::MaskShift),
            (0x38, CGEventFlags::MaskShift),
            (0x3c, CGEventFlags::empty()),
        ]);
        let held: Vec<_> = events.iter().map(|event| event.modifiers).collect();
        assert_eq!(
            held,
            [
                Modifiers::SHIFT_RIGHT,
                Modifiers::SHIFT,
                Modifiers::SHIFT_RIGHT,
                Modifiers::empty()
            ]
        );
    }

    unsafe extern "C-unwind" fn noop_timer(_timer: *mut CFRunLoopTimer, _info: *mut c_void) {}

    /// The stop request must survive being issued before the run loop has
    /// been entered. A bare CFRunLoopStop is lost in that window (the stop
    /// flag lives in per-run data reset on entry), which would park the tap
    /// thread forever and hang KeyboardListener::drop. Needs no
    /// accessibility permission, so it runs everywhere including CI.
    #[test]
    fn stop_requested_before_run_entry_is_not_lost() {
        let (tx, rx) = mpsc::channel();
        let handle = thread::spawn(move || {
            let rl = CFRunLoop::current().expect("thread has a run loop");

            // A far-future timer keeps the mode non-empty so run_in_mode
            // actually blocks instead of returning Finished immediately.
            let timer = unsafe {
                CFRunLoopTimer::new(
                    None,
                    objc2_core_foundation::CFAbsoluteTimeGetCurrent() + 3600.0,
                    0.0,
                    0,
                    0,
                    Some(noop_timer),
                    std::ptr::null_mut(),
                )
            }
            .expect("create timer");
            rl.add_timer(Some(&timer), unsafe {
                objc2_core_foundation::kCFRunLoopDefaultMode
            });

            tx.send(TapRunLoop(rl.clone())).unwrap();

            // Guarantee the main thread's stop lands while this thread is
            // provably outside the run loop.
            thread::sleep(Duration::from_millis(200));

            let started = Instant::now();
            // Bounded run: if the stop request was lost this returns at the
            // 5s timeout and the elapsed assertion below fails, instead of
            // hanging the test.
            CFRunLoop::run_in_mode(
                unsafe { objc2_core_foundation::kCFRunLoopDefaultMode },
                5.0,
                false,
            );
            started.elapsed()
        });

        let run_loop = rx.recv().expect("run loop handle");
        run_loop.stop(); // lands before the thread enters the run loop

        let elapsed = handle.join().expect("tap thread panicked");
        assert!(
            elapsed < Duration::from_secs(2),
            "stop issued before run-loop entry was lost; loop ran for {elapsed:?}"
        );
    }

    unsafe extern "C-unwind" fn noop_callback(
        _proxy: CGEventTapProxy,
        _event_type: CGEventType,
        event: NonNull<CGEvent>,
        _user_info: *mut c_void,
    ) -> *mut CGEvent {
        event.as_ptr()
    }

    /// A real (listen-only) event tap, or None when the test runner has no
    /// accessibility permission (CI, unprivileged terminals) — tests skip.
    fn create_test_tap() -> Option<CFRetained<CFMachPort>> {
        if !check_accessibility() {
            eprintln!("SKIPPED: accessibility permission not granted to the test runner");
            return None;
        }
        unsafe {
            CGEvent::tap_create(
                CGEventTapLocation::SessionEventTap,
                CGEventTapPlacement::HeadInsertEventTap,
                CGEventTapOptions::ListenOnly,
                1 << CGEventType::KeyDown.0,
                Some(noop_callback),
                std::ptr::null_mut(),
            )
        }
    }

    fn make_ctx(tap: &CFRetained<CFMachPort>) -> CallbackCtx {
        let (tx, _rx) = mpsc::channel();
        CallbackCtx {
            state: Arc::new(Mutex::new(ListenerState::new(tx, None))),
            tap: Cell::new(Some(NonNull::from(&**tap))),
        }
    }

    fn deliver_tap_disabled(ctx: &CallbackCtx, event_type: CGEventType) {
        let event = CGEvent::new(None).expect("failed to create CGEvent");
        let returned = unsafe {
            event_tap_callback(
                std::ptr::null_mut(),
                event_type,
                NonNull::from(&*event),
                ctx as *const CallbackCtx as *mut c_void,
            )
        };
        assert_eq!(
            returned,
            NonNull::from(&*event).as_ptr(),
            "pseudo-events must be passed through, not blocked"
        );
    }

    /// Recovery is event-driven now (no polling watchdog): receiving a
    /// TapDisabledBy* pseudo-event must re-enable the tap from the callback.
    #[test]
    fn tap_disabled_pseudo_event_reenables_tap() {
        let Some(tap) = create_test_tap() else { return };

        for event_type in [
            CGEventType::TapDisabledByTimeout,
            CGEventType::TapDisabledByUserInput,
        ] {
            let ctx = make_ctx(&tap);
            CGEvent::tap_enable(&tap, false);
            assert!(!CGEvent::tap_is_enabled(&tap));

            deliver_tap_disabled(&ctx, event_type);

            assert!(
                CGEvent::tap_is_enabled(&tap),
                "callback must re-enable the tap after {event_type:?}"
            );
        }
    }

    /// Re-enabling must not depend on the state mutex being healthy: a
    /// poisoned mutex (a panic on some other thread holding it) must not
    /// leave the tap permanently dead.
    #[test]
    fn tap_reenabled_even_with_poisoned_state_mutex() {
        let Some(tap) = create_test_tap() else { return };

        let ctx = make_ctx(&tap);
        let state = Arc::clone(&ctx.state);
        let _ = thread::spawn(move || {
            let _guard = state.lock().unwrap();
            panic!("poison the listener state mutex");
        })
        .join();
        assert!(ctx.state.lock().is_err(), "mutex should be poisoned");

        CGEvent::tap_enable(&tap, false);
        assert!(!CGEvent::tap_is_enabled(&tap));

        deliver_tap_disabled(&ctx, CGEventType::TapDisabledByTimeout);

        assert!(
            CGEvent::tap_is_enabled(&tap),
            "re-enable must happen even when the state lock is unusable"
        );
    }

    /// The pseudo-event handler must reconcile modifier state (the original
    /// purpose of PR #4): stale tracked modifiers with no physically-held
    /// keys must be cleared.
    #[test]
    fn tap_disabled_pseudo_event_reconciles_modifiers() {
        let Some(tap) = create_test_tap() else { return };

        let ctx = make_ctx(&tap);
        ctx.state.lock().unwrap().current_modifiers = Modifiers::CTRL_LEFT | Modifiers::SHIFT_RIGHT;

        deliver_tap_disabled(&ctx, CGEventType::TapDisabledByTimeout);

        // No modifier keys are physically held while tests run, so
        // reconciliation against OS flags must clear the stale state.
        assert_eq!(
            ctx.state.lock().unwrap().current_modifiers,
            Modifiers::empty(),
            "stale modifiers must be reconciled away on tap-disable"
        );
    }
}
