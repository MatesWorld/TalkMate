use super::{enabled, TypedShortcutsMode};
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::OnceLock;
use tauri::AppHandle;

static APP: OnceLock<AppHandle> = OnceLock::new();

extern "C" {
    fn tm_shortcuts_start();
    fn tm_shortcuts_refresh();
}

pub(super) fn start(app: &AppHandle) {
    let _ = APP.set(app.clone());
    let _ = app.run_on_main_thread(|| unsafe { tm_shortcuts_start() });
}

pub(super) fn refresh() {
    if let Some(app) = APP.get() {
        let _ = app.run_on_main_thread(|| unsafe { tm_shortcuts_refresh() });
    }
}

#[no_mangle]
extern "C" fn tm_shortcuts_limit() -> usize {
    enabled().map_or(0, |c| c.rules.limit())
}

type OnMatch =
    extern "C" fn(*mut c_void, *const c_char, *const c_char, *const c_char, *const c_char);

/// The adapter borrows the strings for the duration of the synchronous callback.
#[no_mangle]
unsafe extern "C" fn tm_shortcuts_match(
    before: *const c_char,
    after: *const c_char,
    context: *mut c_void,
    callback: OnMatch,
) -> i32 {
    let Some(config) = enabled() else { return 0 };
    if before.is_null() || after.is_null() {
        return 0;
    }
    let (Ok(before), Ok(after)) = (
        CStr::from_ptr(before).to_str(),
        CStr::from_ptr(after).to_str(),
    ) else {
        return 0;
    };
    let Some(hit) = config.rules.find(before, after) else {
        return 0;
    };
    let [Ok(typed), Ok(text), Ok(space), Ok(close)] = [
        hit.typed,
        &hit.shortcut.replacement,
        &config.space,
        &config.close,
    ]
    .map(CString::new) else {
        return 0;
    };
    callback(
        context,
        typed.as_ptr(),
        text.as_ptr(),
        space.as_ptr(),
        close.as_ptr(),
    );
    if config.mode == TypedShortcutsMode::ExpandOnSpace {
        2
    } else {
        1
    }
}
