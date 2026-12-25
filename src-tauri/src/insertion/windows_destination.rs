//! Where a dictation goes on Windows, for Automatic styling: the program
//! that owns the focused field, and in a browser, the host name of the page
//! that holds it. Only the focused field's own page is read, never another
//! tab, a window title or what the page shows.

use std::collections::HashMap;
use std::ffi::c_void;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use talkmate_core::styling::{Destination, Place};
use windows::core::{Interface, PCWSTR, PWSTR};
use windows::Win32::Foundation::CloseHandle;
use windows::Win32::Storage::FileSystem::{
    GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW,
};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::{
    IUIAutomation, IUIAutomation2, IUIAutomationElement, IUIAutomationValuePattern,
    UIA_DocumentControlTypeId, UIA_ValuePatternId,
};

/// How long the page's address may take to find, and how long each of its
/// questions to the browser may take: it is optional, and must not use up
/// the capture's own time.
const PAGE_SEARCH: Duration = Duration::from_millis(100);
const PAGE_QUESTION_MS: u32 = 50;
/// How far above the focused field the page may be.
const PAGE_ANCESTOR_LIMIT: usize = 32;

/// The destination of a dictation into `focused`, owned by `process`.
pub(super) unsafe fn read(
    automation: &IUIAutomation,
    focused: &IUIAutomationElement,
    process: u32,
) -> Option<Destination> {
    let path = program_path(process)?;
    let file = path.rsplit('\\').next()?;
    let name = program_name(&path).unwrap_or_else(|| {
        std::path::Path::new(file)
            .file_stem()
            .map_or_else(|| file.to_string(), |stem| stem.to_string_lossy().into())
    });
    let destination = Destination::new(Place::app(file, &name));
    if !destination.is_browser() {
        return Some(destination);
    }
    Some(match page_host(automation, focused) {
        Some(host) => destination.with_website(&host),
        None => destination,
    })
}

/// The full path of the program `process` runs.
pub(super) unsafe fn program_path(process: u32) -> Option<String> {
    let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, process).ok()?;
    let mut path = vec![0u16; 32_768];
    let mut length = path.len() as u32;
    let read = QueryFullProcessImageNameW(
        handle,
        PROCESS_NAME_WIN32,
        PWSTR(path.as_mut_ptr()),
        &mut length,
    );
    let _ = CloseHandle(handle);
    read.ok()?;
    Some(String::from_utf16_lossy(&path[..length as usize]))
}

/// The program's name as it calls itself ("Google Chrome", "Slack"), from
/// its file's description. Kept per program: it does not change while the
/// program runs.
fn program_name(path: &str) -> Option<String> {
    static NAMES: OnceLock<Mutex<HashMap<String, Option<String>>>> = OnceLock::new();
    let names = NAMES.get_or_init(Default::default);
    if let Some(name) = names.lock().ok()?.get(path) {
        return name.clone();
    }
    let name = unsafe { file_description(path) };
    names.lock().ok()?.insert(path.to_string(), name.clone());
    name
}

unsafe fn file_description(path: &str) -> Option<String> {
    let wide: Vec<u16> = path.encode_utf16().chain([0]).collect();
    let file = PCWSTR(wide.as_ptr());
    let size = GetFileVersionInfoSizeW(file, None);
    if size == 0 {
        return None;
    }
    let mut data = vec![0u8; size as usize];
    GetFileVersionInfoW(file, None, size, data.as_mut_ptr().cast()).ok()?;
    let query = |block: &str| -> Option<(*const u16, usize)> {
        let block: Vec<u16> = block.encode_utf16().chain([0]).collect();
        let mut value: *mut c_void = std::ptr::null_mut();
        let mut length = 0u32;
        let found = VerQueryValueW(
            data.as_ptr().cast(),
            PCWSTR(block.as_ptr()),
            &mut value,
            &mut length,
        );
        (found.as_bool() && !value.is_null())
            .then_some((value.cast_const().cast(), length as usize))
    };
    // Each translation is a language and a code page.
    let (translations, bytes) = query("\\VarFileInfo\\Translation")?;
    let translations = std::slice::from_raw_parts(translations, bytes / 2);
    translations.chunks_exact(2).find_map(|pair| {
        let block = format!(
            "\\StringFileInfo\\{:04x}{:04x}\\FileDescription",
            pair[0], pair[1]
        );
        let (text, characters) = query(&block)?;
        let text = std::slice::from_raw_parts(text, characters);
        let name = String::from_utf16_lossy(text);
        let name = name.trim_end_matches('\0').trim();
        (!name.is_empty()).then(|| name.to_string())
    })
}

/// The host name of the page that holds `focused`: browsers give a page's
/// address as the value of its document, an ancestor of the field.
unsafe fn page_host(automation: &IUIAutomation, focused: &IUIAutomationElement) -> Option<String> {
    // Short limits while the page is looked for, and the worker's own after.
    struct Limits(IUIAutomation2, u32, u32);
    impl Drop for Limits {
        fn drop(&mut self) {
            unsafe {
                let _ = self.0.SetConnectionTimeout(self.1);
                let _ = self.0.SetTransactionTimeout(self.2);
            }
        }
    }
    let client = automation.cast::<IUIAutomation2>().ok()?;
    let limits = Limits(
        client.clone(),
        client.ConnectionTimeout().ok()?,
        client.TransactionTimeout().ok()?,
    );
    limits.0.SetConnectionTimeout(PAGE_QUESTION_MS).ok()?;
    limits.0.SetTransactionTimeout(PAGE_QUESTION_MS).ok()?;

    let walker = automation.ControlViewWalker().ok()?;
    let deadline = Instant::now() + PAGE_SEARCH;
    let mut current = focused.clone();
    for _ in 0..PAGE_ANCESTOR_LIMIT {
        if Instant::now() >= deadline {
            break;
        }
        let document = current
            .CurrentControlType()
            .is_ok_and(|kind| kind.0 == UIA_DocumentControlTypeId.0);
        if document {
            let address = current
                .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                .and_then(|pattern| pattern.CurrentValue())
                .map(|value| value.to_string());
            if let Some(host) = address.ok().as_deref().and_then(super::super::web_host) {
                return Some(host);
            }
        }
        let Ok(parent) = walker.GetParentElement(&current) else {
            break;
        };
        current = parent;
    }
    None
}
