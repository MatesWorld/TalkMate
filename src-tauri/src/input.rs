use enigo::{Direction, Enigo, Key, Keyboard, Settings};
use std::sync::Mutex;
use tauri::AppHandle;
#[cfg(not(target_os = "macos"))]
use tauri::Manager;
#[cfg(windows)]
use windows::Win32::UI::Input::KeyboardAndMouse::{INPUT, VIRTUAL_KEY};
// macOS reads the cursor without enigo (macos::cursor_position).
#[cfg(not(target_os = "macos"))]
use enigo::Mouse;

#[cfg(target_os = "macos")]
mod macos {
    use log::{debug, warn};
    use std::ffi::c_void;

    type TisInputSourceRef = *const c_void;
    type CfDataRef = *const c_void;
    type CfStringRef = *const c_void;

    // kVK_ANSI_V. This is the behavior TalkMate used before layout-aware
    // resolution and remains the safest fallback if macOS cannot expose the
    // active layout.
    const ANSI_V_KEYCODE: u16 = 9;
    const KEYCODE_COUNT: u16 = 128;
    const UC_KEY_ACTION_DISPLAY: u16 = 3;
    const UC_KEY_TRANSLATE_NO_DEAD_KEYS_MASK: u32 = 1;
    // Carbon's cmdKey is bit 8. UCKeyTranslate expects Carbon modifiers shifted
    // right by 8, so Command is represented by bit 0 here.
    const COMMAND_MODIFIER_STATE: u32 = 1;

    #[link(name = "Carbon", kind = "framework")]
    unsafe extern "C" {
        fn TISCopyCurrentKeyboardLayoutInputSource() -> TisInputSourceRef;
        fn TISGetInputSourceProperty(
            input_source: TisInputSourceRef,
            property_key: CfStringRef,
        ) -> CfDataRef;
        static kTISPropertyUnicodeKeyLayoutData: CfStringRef;
        fn UCKeyTranslate(
            key_layout: *const u8,
            virtual_key_code: u16,
            key_action: u16,
            modifier_key_state: u32,
            keyboard_type: u32,
            key_translate_options: u32,
            dead_key_state: *mut u32,
            max_string_length: usize,
            actual_string_length: *mut usize,
            unicode_string: *mut u16,
        ) -> i32;
        fn LMGetKbdType() -> u8;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFDataGetBytePtr(data: CfDataRef) -> *const u8;
        fn CFRelease(value: *const c_void);
    }

    struct InputSource(TisInputSourceRef);

    impl Drop for InputSource {
        fn drop(&mut self) {
            if !self.0.is_null() {
                // SAFETY: TISCopyCurrentKeyboardLayoutInputSource returned this
                // retained reference, so this balances that ownership.
                unsafe { CFRelease(self.0) };
            }
        }
    }

    /// Resolves the physical key that macOS interprets as `v` while Command is
    /// held. Including Command is important: non-Latin layouts commonly map
    /// Cmd shortcuts to their ANSI equivalents, while standard Dvorak does not.
    ///
    /// TIS APIs must run on the main thread. TalkMate's paste path already enters
    /// through `AppHandle::run_on_main_thread` before reaching this function.
    fn resolve_command_v_keycode() -> Result<u16, String> {
        // SAFETY: This function is called on the macOS main thread. The returned
        // source follows the Create Rule and is released by InputSource::drop.
        let source = InputSource(unsafe { TISCopyCurrentKeyboardLayoutInputSource() });
        if source.0.is_null() {
            return Err("macOS returned no current keyboard layout input source".into());
        }

        // SAFETY: The source remains retained for the duration of the scan and
        // the property constant is provided by Carbon.
        let layout_data =
            unsafe { TISGetInputSourceProperty(source.0, kTISPropertyUnicodeKeyLayoutData) };
        if layout_data.is_null() {
            return Err("current macOS keyboard layout has no Unicode layout data".into());
        }

        // SAFETY: layout_data is a CFData owned by the retained input source and
        // remains valid until source is dropped after the scan.
        let layout = unsafe { CFDataGetBytePtr(layout_data) };
        if layout.is_null() {
            return Err("current macOS keyboard layout data is empty".into());
        }

        // SAFETY: LMGetKbdType has no arguments and returns the current physical
        // keyboard type used by UCKeyTranslate.
        let keyboard_type = unsafe { LMGetKbdType() } as u32;
        let keycode = (0..KEYCODE_COUNT)
            .find(|&keycode| {
                let mut dead_key_state = 0;
                let mut chars = [0_u16; 4];
                let mut length = 0_usize;

                // SAFETY: layout points to valid UCKeyboardLayout bytes while source
                // is retained. All output pointers reference initialized local
                // storage of the declared sizes.
                let status = unsafe {
                    UCKeyTranslate(
                        layout,
                        keycode,
                        UC_KEY_ACTION_DISPLAY,
                        COMMAND_MODIFIER_STATE,
                        keyboard_type,
                        UC_KEY_TRANSLATE_NO_DEAD_KEYS_MASK,
                        &mut dead_key_state,
                        chars.len(),
                        &mut length,
                        chars.as_mut_ptr(),
                    )
                };

                status == 0 && length == 1 && chars[0] == u16::from(b'v')
            })
            .ok_or_else(|| {
                "could not map Cmd+V in the current macOS keyboard layout".to_string()
            })?;

        Ok(keycode)
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    unsafe extern "C" {
        fn CGMainDisplayID() -> u32;
        fn CGDisplayPixelsHigh(display: u32) -> usize;
    }

    /// The cursor in global points from the top-left, as enigo reports it.
    /// Enigo flips AppKit's bottom-left origin by the height of whichever
    /// display was main when it was created, which goes wrong once a display
    /// is plugged in or the menu bar moves; this flips by today's main display.
    pub(super) fn cursor_position() -> (i32, i32) {
        let point = objc2_app_kit::NSEvent::mouseLocation();
        // SAFETY: argument-free CoreGraphics queries.
        let height = unsafe { CGDisplayPixelsHigh(CGMainDisplayID()) };
        // Floored, so a cursor on a display's last row or column stays on it.
        (
            point.x.floor() as i32,
            (height as f64 - point.y).floor() as i32,
        )
    }

    pub(super) fn command_v_keycode() -> u16 {
        match resolve_command_v_keycode() {
            Ok(keycode) => {
                debug!("Resolved Cmd+V for the active macOS layout to keycode {keycode}");
                keycode
            }
            Err(error) => {
                warn!(
                    "Could not resolve Cmd+V for the active macOS layout ({error}); using ANSI V keycode {ANSI_V_KEYCODE}"
                );
                ANSI_V_KEYCODE
            }
        }
    }
}

/// Wrapper for Enigo to store in Tauri's managed state.
/// Enigo is wrapped in a Mutex since it requires mutable access.
pub struct EnigoState(pub Mutex<Enigo>);

impl EnigoState {
    pub fn new() -> Result<Self, String> {
        let settings = Settings {
            // Our generated Ctrl+V must bypass modifier-only dictation hotkeys
            // in every listener, including the hold-interruption listener.
            #[cfg(target_os = "windows")]
            windows_dw_extra_info: Some(handy_keys::WINDOWS_IGNORED_INPUT_MARKER),
            ..Settings::default()
        };
        let enigo =
            Enigo::new(&settings).map_err(|e| format!("Failed to initialize Enigo: {}", e))?;
        Ok(Self(Mutex::new(enigo)))
    }
}

/// Get the current mouse cursor position: logical points on macOS and Linux,
/// physical pixels on Windows. Elsewhere than macOS it comes from the managed
/// Enigo instance, so it is None if that is not available or if getting the
/// location fails.
pub fn get_cursor_position(app_handle: &AppHandle) -> Option<(i32, i32)> {
    #[cfg(target_os = "macos")]
    {
        let _ = app_handle;
        Some(macos::cursor_position())
    }
    #[cfg(not(target_os = "macos"))]
    {
        let enigo_state = app_handle.try_state::<EnigoState>()?;
        let enigo = enigo_state.0.lock().ok()?;
        enigo.location().ok()
    }
}

/// A shortcut's letter can come up before its modifiers. A held Alt would
/// turn our injected Ctrl+V into another Ctrl+Alt+V.
pub fn paste_modifiers_held() -> bool {
    #[cfg(target_os = "windows")]
    {
        use windows::Win32::UI::Input::KeyboardAndMouse::{
            GetAsyncKeyState, VK_CONTROL, VK_LWIN, VK_MENU, VK_RWIN, VK_SHIFT,
        };
        [VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN]
            .iter()
            .any(|key| unsafe { GetAsyncKeyState(key.0.into()) < 0 })
    }
    #[cfg(target_os = "macos")]
    {
        use objc2_app_kit::{NSEvent, NSEventModifierFlags as Flags};
        NSEvent::modifierFlags_class()
            .intersects(Flags::Shift | Flags::Option | Flags::Control | Flags::Command)
    }
    #[cfg(target_os = "linux")]
    {
        false
    }
}

// Release every successfully pressed key in reverse order, even if a later
// press, click or release failed. Report the first error to the caller.
fn chord(
    held: &[Key],
    click: Option<(Key, u64)>,
    mut send: impl FnMut(Key, Direction) -> Result<(), String>,
) -> Result<(), String> {
    let mut pressed = 0;
    let result = held.iter().try_for_each(|&key| {
        send(key, Direction::Press)?;
        pressed += 1;
        Ok(())
    });
    let mut result = result.and_then(|()| {
        if let Some((key, hold_ms)) = click {
            send(key, Direction::Click)?;
            std::thread::sleep(std::time::Duration::from_millis(hold_ms));
        }
        Ok(())
    });
    for &key in held[..pressed].iter().rev() {
        result = result.and(send(key, Direction::Release));
    }
    result
}

pub(crate) fn send_chord(
    enigo: &mut Enigo,
    held: &[Key],
    click: Option<(Key, u64)>,
) -> Result<(), String> {
    chord(held, click, |key, direction| {
        enigo
            .key(key, direction)
            .map_err(|e| format!("Failed to {direction:?} {key:?} key: {e}"))
    })
}

fn paste_keys() -> (Key, Key) {
    #[cfg(target_os = "macos")]
    return (Key::Meta, Key::Other(macos::command_v_keycode().into()));
    #[cfg(target_os = "windows")]
    return (Key::Control, Key::Other(0x56)); // VK_V
    #[cfg(target_os = "linux")]
    return (Key::Control, Key::Unicode('v'));
}

/// Send each half of the shortcut as a batch. In particular, a user's
/// release of the dictation key cannot land between Ctrl-down and V-down.
#[cfg(windows)]
pub(crate) fn send_paste(method: &crate::settings::PasteMethod) -> Result<(), String> {
    use crate::settings::PasteMethod;
    use windows::Win32::UI::Input::KeyboardAndMouse::*;
    let keys: &[VIRTUAL_KEY] = match method {
        PasteMethod::CtrlV => &[VK_CONTROL, VK_V],
        PasteMethod::CtrlShiftV => &[VK_CONTROL, VK_SHIFT, VK_V],
        PasteMethod::ShiftInsert => &[VK_SHIFT, VK_INSERT],
        _ => return Err("Invalid clipboard paste method".into()),
    };
    if paste_modifiers_held() {
        return Err("A hotkey is still held".into());
    }
    send_windows_paste(keys, |events| unsafe {
        SendInput(events, std::mem::size_of::<INPUT>() as i32) as usize
    })
}

#[cfg(windows)]
fn send_windows_paste(
    keys: &[VIRTUAL_KEY],
    mut send: impl FnMut(&[INPUT]) -> usize,
) -> Result<(), String> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;
    let mut events: Vec<_> = keys
        .iter()
        .map(|&key| INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: key,
                    dwFlags: if key == VK_INSERT {
                        KEYEVENTF_EXTENDEDKEY
                    } else {
                        KEYBD_EVENT_FLAGS(0)
                    },
                    dwExtraInfo: handy_keys::WINDOWS_IGNORED_INPUT_MARKER,
                    ..Default::default()
                },
            },
        })
        .collect();
    let pressed = send(&events);
    if pressed == keys.len() {
        // Some apps poll keyboard state while handling the key-down.
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    events.truncate(pressed);
    events.reverse();
    for event in &mut events {
        // SAFETY: Every event above is an INPUT_KEYBOARD.
        unsafe { event.Anonymous.ki.dwFlags |= KEYEVENTF_KEYUP };
    }
    if !events.is_empty() {
        let released = send(&events);
        if released < pressed && send(&events[released..]) != pressed - released {
            log::warn!("Could not release all paste keys");
        }
    }
    // Only key-ups may be retried. Once V went down the app may already
    // have pasted. Let the clipboard read decide the result.
    if pressed != keys.len() {
        return Err("Could not send the paste shortcut".into());
    }
    Ok(())
}

/// Put Command on the V events themselves. A separate Command press can
/// trigger a modifier-only hotkey or combine with a still-held Option key.
#[cfg(target_os = "macos")]
pub(crate) fn send_paste(method: &crate::settings::PasteMethod) -> Result<(), String> {
    use objc2_core_graphics::{CGEvent, CGEventTapLocation};
    let [down, up] = paste_events(macos::command_v_keycode(), method)?;
    CGEvent::post(CGEventTapLocation::SessionEventTap, Some(&down));
    std::thread::sleep(std::time::Duration::from_millis(5));
    CGEvent::post(CGEventTapLocation::SessionEventTap, Some(&up));
    Ok(())
}

#[cfg(target_os = "macos")]
fn paste_events(
    key: u16,
    method: &crate::settings::PasteMethod,
) -> Result<[objc2_core_foundation::CFRetained<objc2_core_graphics::CGEvent>; 2], String> {
    use crate::settings::PasteMethod;
    use objc2_core_graphics::{CGEvent, CGEventFlags};
    let flags = match method {
        PasteMethod::CtrlV | PasteMethod::ShiftInsert => CGEventFlags::MaskCommand,
        PasteMethod::CtrlShiftV => CGEventFlags::MaskCommand | CGEventFlags::MaskShift,
        _ => return Err("Invalid clipboard paste method".into()),
    };
    let event = |down| {
        let event = CGEvent::new_keyboard_event(None, key, down)
            .ok_or("Could not create the paste event")?;
        CGEvent::set_flags(Some(&event), flags);
        Ok::<_, String>(event)
    };
    Ok([event(true)?, event(false)?])
}

/// Sends a Ctrl+V or Cmd+V paste command using platform-specific virtual key codes.
/// This ensures the paste works regardless of keyboard layout (e.g., Russian, AZERTY, DVORAK).
/// Note: On Wayland, this may not work - callers should check for Wayland and use alternative methods.
///
/// `hold_ms` is how long the modifier stays held after the V click before being
/// released. Most applications read the modifier from the V event's flags and
/// need no hold at all, but applications that poll global keyboard state when
/// handling the key need the modifier to still be down — the hold insures
/// against those. Reliable paste uses the native events above instead.
pub fn send_paste_ctrl_v(enigo: &mut Enigo, hold_ms: u64) -> Result<(), String> {
    let (modifier, v) = paste_keys();
    send_chord(enigo, &[modifier], Some((v, hold_ms)))
}

/// Sends a Ctrl+Shift+V paste command.
/// This is commonly used in terminal applications on Linux to paste without formatting.
/// Note: On Wayland, this may not work - callers should check for Wayland and use alternative methods.
pub fn send_paste_ctrl_shift_v(enigo: &mut Enigo, hold_ms: u64) -> Result<(), String> {
    let (modifier, v) = paste_keys();
    send_chord(enigo, &[modifier, Key::Shift], Some((v, hold_ms)))
}

/// Sends a Shift+Insert paste command (Windows and Linux only).
/// This is more universal for terminal applications and legacy software.
/// Note: On Wayland, this may not work - callers should check for Wayland and use alternative methods.
pub fn send_paste_shift_insert(enigo: &mut Enigo, hold_ms: u64) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    let insert_key_code = Key::Other(0x2D); // VK_INSERT
    #[cfg(not(target_os = "windows"))]
    let insert_key_code = Key::Other(0x76); // XK_Insert (keycode 118 / 0x76, also used as fallback)

    send_chord(enigo, &[Key::Shift], Some((insert_key_code, hold_ms)))
}

/// Pastes text directly using the enigo text method.
/// This tries to use system input methods if possible, otherwise simulates keystrokes one by one.
pub fn paste_text_direct(enigo: &mut Enigo, text: &str) -> Result<(), String> {
    enigo.text(text).map_err(direct_typing_error)?;

    Ok(())
}

// Mapping errors may contain the character being typed. Retain the failure
// category without allowing that input to reach callers' diagnostic logs.
fn direct_typing_error(error: enigo::InputError) -> String {
    match error {
        enigo::InputError::Mapping(_) => "Failed to send text directly: key mapping failed".into(),
        enigo::InputError::Unmapping(_) => {
            "Failed to send text directly: key unmapping failed".into()
        }
        other => format!("Failed to send text directly: {other}"),
    }
}

#[cfg(test)]
mod privacy_tests {
    use super::*;

    #[cfg(target_os = "macos")]
    #[test]
    fn paste_sets_only_the_requested_flags_on_both_layout_specific_key_events() {
        use crate::settings::PasteMethod;
        use objc2_core_graphics::{CGEvent, CGEventField, CGEventFlags as Flags, CGEventType};
        for (method, flags) in [
            (PasteMethod::CtrlV, Flags::MaskCommand),
            (
                PasteMethod::CtrlShiftV,
                Flags::MaskCommand | Flags::MaskShift,
            ),
        ] {
            let [down, up] = paste_events(17, &method).unwrap();
            assert_eq!(CGEvent::r#type(Some(&down)), CGEventType::KeyDown);
            assert_eq!(CGEvent::r#type(Some(&up)), CGEventType::KeyUp);
            for event in [&down, &up] {
                assert_eq!(CGEvent::flags(Some(event)), flags);
                assert_eq!(
                    CGEvent::integer_value_field(Some(event), CGEventField::KeyboardEventKeycode),
                    17
                );
            }
        }
    }

    #[cfg(windows)]
    #[test]
    fn paste_presses_the_keys_together_and_only_retries_missing_releases() {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        for pressed in 0..=2 {
            let mut batches = Vec::new();
            let sent = send_windows_paste(&[VK_CONTROL, VK_V], |input| {
                let keys = input
                    .iter()
                    .map(|event| {
                        assert_eq!(event.r#type, INPUT_KEYBOARD);
                        let key = unsafe { event.Anonymous.ki };
                        assert_eq!(key.dwExtraInfo, handy_keys::WINDOWS_IGNORED_INPUT_MARKER);
                        (key.wVk, key.dwFlags.contains(KEYEVENTF_KEYUP))
                    })
                    .collect::<Vec<_>>();
                batches.push(keys);
                if batches.len() == 1 {
                    pressed
                } else {
                    1
                }
            });
            assert_eq!(sent.is_ok(), pressed == 2);
            let mut expected = vec![vec![(VK_CONTROL, false), (VK_V, false)]];
            if pressed == 2 {
                expected.push(vec![(VK_V, true), (VK_CONTROL, true)]);
            }
            if pressed > 0 {
                expected.push(vec![(VK_CONTROL, true)]);
            }
            assert_eq!(batches, expected);
        }
    }

    #[test]
    fn a_failed_chord_releases_every_pressed_key_and_keeps_the_first_error() {
        use Direction::{Click, Press, Release};
        use Key::{Control, Return, Shift};
        for failed in [1, 2, 3] {
            let mut events = Vec::new();
            let result = chord(
                &[Control, Shift],
                Some((Key::Other(0x56), 0)),
                |key, direction| {
                    events.push((key, direction));
                    let index = events.len() - 1;
                    if index >= failed {
                        Err(index.to_string())
                    } else {
                        Ok(())
                    }
                },
            );
            assert_eq!(result, Err(failed.to_string()));
            let mut expected = vec![(Control, Press), (Shift, Press)];
            if failed > 1 {
                expected.extend([(Key::Other(0x56), Click), (Shift, Release)]);
            }
            expected.push((Control, Release));
            assert_eq!(events, expected);
        }
        let mut events = Vec::new();
        chord(&[Control, Return], None, |key, direction| {
            events.push((key, direction));
            Ok(())
        })
        .unwrap();
        assert_eq!(
            events,
            [
                (Control, Press),
                (Return, Press),
                (Return, Release),
                (Control, Release)
            ]
        );
    }

    #[test]
    fn direct_typing_errors_keep_categories_without_input() {
        let error = direct_typing_error(enigo::InputError::Mapping("private dictated text".into()));
        assert_eq!(error, "Failed to send text directly: key mapping failed");
        let error =
            direct_typing_error(enigo::InputError::Unmapping("private dictated text".into()));
        assert_eq!(error, "Failed to send text directly: key unmapping failed");
        assert!(direct_typing_error(enigo::InputError::InvalidInput(
            "the text contained a null byte"
        ))
        .contains("null byte"));
    }
}
