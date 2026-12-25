//! Windows reliable paste.
//!
//! Publishes the transcript as a *delayed-render* clipboard format
//! (`SetClipboardData(CF_UNICODETEXT, NULL)`) owned by a hidden message-only
//! window. Windows sends the owner `WM_RENDERFORMAT` when a consumer actually
//! requests the data — that message is the read receipt. The previous
//! clipboard contents (snapshotted with full format fidelity) are restored
//! once receipts go quiet (see `paste_tx::evaluate`), guarded by the clipboard
//! sequence number so we never clobber a newer user copy.
//!
//! Threading: clipboard ownership and delayed rendering are per-thread and
//! need a message pump, so the whole transaction lives on a dedicated worker
//! thread. The calling thread only sends the paste chord once the worker
//! signals the transcript is published, then returns; the wait, guarded
//! restore and auto-submit all finish on the worker.

use std::sync::{mpsc::Sender, Arc, Mutex, Once};
use std::thread;
use std::time::Instant;

use log::{info, warn};
use tauri::Manager;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{
    SetLastError, ERROR_SUCCESS, HANDLE, HGLOBAL, HINSTANCE, HWND, LPARAM, LRESULT, WPARAM,
};

use super::{
    evaluate, inject_published_paste, read_report, send_chord, Payload, PublishedPaste, TxState,
    WaitDecision,
};
use crate::clipboard::send_return_key;
use crate::input::EnigoState;
use crate::settings::{AutoSubmitKey, ClipboardHandling, PasteMethod};
use windows::Win32::Foundation::GlobalFree;
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, EnumClipboardFormats, GetClipboardData, GetClipboardOwner,
    GetClipboardSequenceNumber, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Memory::{
    GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE,
};
use windows::Win32::System::Ole::{
    CF_BITMAP, CF_DIB, CF_DSPBITMAP, CF_DSPENHMETAFILE, CF_DSPMETAFILEPICT, CF_DSPTEXT,
    CF_ENHMETAFILE, CF_OWNERDISPLAY, CF_PALETTE, CF_UNICODETEXT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CopyImage, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GetForegroundWindow, GetMessageW, GetWindowLongPtrW, GetWindowThreadProcessId, KillTimer,
    PostQuitMessage, RegisterClassW, SetTimer, SetWindowLongPtrW, GDI_IMAGE_TYPE, GWLP_USERDATA,
    HWND_MESSAGE, IMAGE_FLAGS, MSG, WINDOW_EX_STYLE, WINDOW_STYLE, WM_DESTROYCLIPBOARD,
    WM_RENDERALLFORMATS, WM_RENDERFORMAT, WM_TIMER, WNDCLASSW,
};

const CLASS_NAME: PCWSTR = w!("TalkMatePasteTxWindow");
const TIMER_ID: usize = 1;
const TIMER_INTERVAL_MS: u32 = 25;
/// Skip clipboard formats larger than this when snapshotting.
const MAX_FORMAT_BYTES: usize = 64 * 1024 * 1024;

const IMAGE_BITMAP_TYPE: GDI_IMAGE_TYPE = GDI_IMAGE_TYPE(0);
const LR_CREATEDIBSECTION_FLAG: IMAGE_FLAGS = IMAGE_FLAGS(0x2000);

struct SavedFormat {
    format: u32,
    data: Vec<u8>,
}

pub(super) struct WinTxShared {
    state: Arc<Mutex<TxState>>,
    payload: Payload,
    snapshot: Mutex<Vec<SavedFormat>>,
    /// Copied HBITMAP (as raw usize), restored via SetClipboardData.
    saved_bitmap: Mutex<Option<usize>>,
    sequence: Mutex<u32>,
    app_handle: tauri::AppHandle,
    auto_submit: bool,
    auto_submit_key: AutoSubmitKey,
    /// ClipboardHandling::CopyToClipboard — settle by leaving the transcript
    /// on the clipboard as plain text instead of restoring the snapshot.
    preserve_transcript: bool,
}

/// The transaction currently holding the clipboard, if any. A new
/// transaction settles it before snapshotting (see `flush_pending`).
static PENDING: Mutex<Option<Arc<WinTxShared>>> = Mutex::new(None);

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

unsafe fn shared_ptr(hwnd: HWND) -> *const WinTxShared {
    GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const WinTxShared
}

/// Sends the auto-submit Enter. Uses `try_lock` because the paste caller may
/// currently hold the enigo lock while waiting for this worker.
fn send_auto_submit(shared: &WinTxShared) {
    {
        let mut st = match shared.state.lock() {
            Ok(st) => st,
            Err(_) => return,
        };
        if st.auto_submit_sent || !st.can_auto_submit() {
            return;
        }
        st.auto_submit_sent = true;
    }
    if let Some(enigo_state) = shared.app_handle.try_state::<EnigoState>() {
        match enigo_state.0.try_lock() {
            Ok(mut enigo) => {
                let _ = send_return_key(&mut enigo, shared.auto_submit_key);
            }
            Err(_) => warn!("[reliable-paste] skipping auto-submit: input state busy"),
        }
    }
}

/// Renders the promised transcript into the clipboard, which must already be
/// open: the system opens it on our behalf for WM_RENDERFORMAT; every other
/// caller has to wrap this in OpenClipboard/CloseClipboard itself.
unsafe fn render_text(text: &str) {
    let wide_text: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let Ok(hg) = GlobalAlloc(GMEM_MOVEABLE, wide_text.len() * 2) else {
        return;
    };
    let ptr = GlobalLock(hg) as *mut u16;
    if ptr.is_null() {
        let _ = GlobalFree(Some(hg));
        return;
    }
    std::ptr::copy_nonoverlapping(wide_text.as_ptr(), ptr, wide_text.len());
    let _ = GlobalUnlock(hg);
    if SetClipboardData(CF_UNICODETEXT.0 as u32, Some(HANDLE(hg.0))).is_err() {
        let _ = GlobalFree(Some(hg));
    }
}

/// Renders `bytes` as `format` into the clipboard, which must already be open.
unsafe fn render_bytes(format: u32, bytes: &[u8]) {
    let Ok(hg) = GlobalAlloc(GMEM_MOVEABLE, bytes.len()) else {
        return;
    };
    let ptr = GlobalLock(hg) as *mut u8;
    if ptr.is_null() {
        let _ = GlobalFree(Some(hg));
        return;
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
    let _ = GlobalUnlock(hg);
    if SetClipboardData(format, Some(HANDLE(hg.0))).is_err() {
        let _ = GlobalFree(Some(hg));
    }
}

/// The format programs name `PNG`. Zero if Windows cannot register it.
fn png_format() -> u32 {
    unsafe { RegisterClipboardFormatW(w!("PNG")) }
}

/// Rich editors use the inline images. Chromium chat editors look for
/// a native image alongside the HTML and plain text in the same paste.
pub(crate) fn copy_dictation(
    text: String,
    html: &str,
    image: &super::Image,
    shots: Vec<crate::managers::history::Screenshot>,
) -> Result<(), String> {
    let clipboard = clipboard_win::Clipboard::new_attempts(10).map_err(|e| e.to_string())?;
    write_dictation(&clipboard, &text, html, image)?;
    // Windows synthesizes extra text and bitmap formats at CloseClipboard,
    // advancing the sequence again. Verify our copy after closing so we
    // never attach screenshots to a newer copy that won the race.
    let format = clipboard_win::register_format("TalkMate.Draw")
        .ok_or("Could not register Draw clipboard format")?
        .get();
    let token = uuid::Uuid::new_v4();
    clipboard_win::raw::set_without_clear(format, token.as_bytes()).map_err(|e| e.to_string())?;
    drop(clipboard);
    let _read = clipboard_win::Clipboard::new_attempts(10).map_err(|e| e.to_string())?;
    let mut actual = [0; 16];
    if clipboard_win::raw::get(format, &mut actual).ok() != Some(actual.len())
        || actual != *token.as_bytes()
    {
        return Err("The clipboard changed during Copy".into());
    }
    crate::draw::copied::remember(crate::clipboard_watch::change_count(), text, shots);
    Ok(())
}

fn write_dictation(
    _clipboard: &clipboard_win::Clipboard,
    text: &str,
    html: &str,
    image: &super::Image,
) -> Result<(), String> {
    use clipboard_win::{formats::Html, raw};
    let html_format = Html::new().ok_or("Could not register HTML clipboard format")?;
    let png = png_format();
    if png == 0 {
        return Err("Could not register PNG clipboard format".into());
    }
    raw::set_string(text)
        .and_then(|()| raw::set_html(html_format.code(), html))
        .and_then(|()| raw::set_without_clear(png, &image.png))
        .and_then(|()| raw::set_without_clear(CF_DIB.0 as u32, &image.dib))
        .map_err(|e| e.to_string())
}

/// The formats a payload promises, the one programs should prefer first.
fn promised_formats(payload: &Payload) -> Vec<u32> {
    match payload {
        Payload::Text(_) => vec![CF_UNICODETEXT.0 as u32],
        // Windows makes the other bitmap formats from CF_DIB when asked.
        Payload::Image(_) => [png_format(), CF_DIB.0 as u32]
            .into_iter()
            .filter(|format| *format != 0)
            .collect(),
    }
}

/// Renders one promised format into the clipboard, which must already be
/// open. Any other format is left unrendered.
unsafe fn render(payload: &Payload, format: u32) {
    match payload {
        Payload::Text(text) if format == CF_UNICODETEXT.0 as u32 => render_text(text),
        Payload::Image(image) if format == CF_DIB.0 as u32 => render_bytes(format, &image.dib),
        Payload::Image(image) if format != 0 && format == png_format() => {
            render_bytes(format, &image.png)
        }
        _ => {}
    }
}

unsafe extern "system" fn paste_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let shared = shared_ptr(hwnd);
    match msg {
        WM_RENDERFORMAT => {
            if !shared.is_null() {
                let shared = &*shared;
                if let Ok(mut st) = shared.state.lock() {
                    st.record_receipt(Instant::now());
                }
                render(&shared.payload, wparam.0 as u32);
            }
            LRESULT(0)
        }
        WM_RENDERALLFORMATS => {
            // Sent when the window is destroyed while an unrendered promise is
            // still on the clipboard — not a consumer read, so no receipt.
            // Unlike WM_RENDERFORMAT the system does not open the clipboard on
            // our behalf here: open it and confirm we still own it first.
            if !shared.is_null() {
                let shared = &*shared;
                if OpenClipboard(Some(hwnd)).is_ok() {
                    if GetClipboardOwner()
                        .map(|owner| owner == hwnd)
                        .unwrap_or(false)
                    {
                        for format in promised_formats(&shared.payload) {
                            render(&shared.payload, format);
                        }
                    }
                    let _ = CloseClipboard();
                }
            }
            LRESULT(0)
        }
        WM_DESTROYCLIPBOARD => {
            if !shared.is_null() {
                if let Ok(mut st) = (&*shared).state.lock() {
                    st.ownership_lost = true;
                }
            }
            LRESULT(0)
        }
        WM_TIMER => {
            if !shared.is_null() {
                on_timer(hwnd, &*shared);
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn ensure_window_class(hinstance: HINSTANCE) {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let wc = WNDCLASSW {
            lpfnWndProc: Some(paste_wnd_proc),
            hInstance: hinstance,
            lpszClassName: CLASS_NAME,
            ..Default::default()
        };
        unsafe {
            RegisterClassW(&wc);
        }
    });
}

/// If a previous transaction is still holding the clipboard, settle it now so
/// the snapshot below captures the user's original clipboard content. The
/// previous worker observes `cancelled` on its next timer tick and tears down
/// without restoring.
pub(super) fn flush_pending() {
    let previous = match PENDING.lock() {
        Ok(mut slot) => slot.take(),
        Err(_) => None,
    };
    let Some(previous) = previous else {
        return;
    };
    let receipt = {
        let mut st = match previous.state.lock() {
            Ok(st) => st,
            Err(_) => return,
        };
        // A fast next paste may arrive before the previous timer tick.
        // Deliver an observed read, but supersede any pending failure.
        if !st.receipts.is_empty() {
            report_read(&mut st, Instant::now());
        }
        st.cancelled = true;
        st.any_receipt_after_injection()
    };
    if previous.auto_submit && receipt {
        send_auto_submit(&previous);
    }
    let sequence = *previous.sequence.lock().unwrap();
    let still_ours = unsafe { GetClipboardSequenceNumber() } == sequence;
    if still_ours {
        unsafe { settle_clipboard(&previous) };
    }
}

/// Settle-time clipboard handling once we know we still own the clipboard:
/// restore the snapshot, or — for ClipboardHandling::CopyToClipboard — replace
/// the concealed promise with plain transcript text, so clipboard history and
/// managers record it and it survives this transaction's window going away.
unsafe fn settle_clipboard(shared: &WinTxShared) {
    let _own = crate::clipboard_watch::own_write();
    // Only a transcript stays; a screenshot never does.
    let transcript = match &shared.payload {
        Payload::Text(text)
            if shared.preserve_transcript
                && shared.state.lock().is_ok_and(|st| st.injection_succeeded) =>
        {
            text
        }
        _ => {
            restore_snapshot(shared);
            return;
        }
    };
    if OpenClipboard(None).is_err() {
        warn!("[reliable-paste] could not open clipboard to leave transcript");
        return;
    }
    let _ = EmptyClipboard();
    render_text(transcript);
    let _ = CloseClipboard();
    info!("[reliable-paste] left transcript on clipboard as plain text");
}

/// Restores the snapshotted clipboard contents. Safe to call from any thread.
unsafe fn restore_snapshot(shared: &WinTxShared) {
    if OpenClipboard(None).is_err() {
        warn!("[reliable-paste] could not open clipboard to restore");
        return;
    }
    let previous = GetClipboardSequenceNumber();
    let published = *shared.sequence.lock().unwrap();
    if published != 0 && published != previous {
        let _ = CloseClipboard();
        return;
    }
    let tracking = crate::draw::copied::track_write(previous);
    let _ = EmptyClipboard();
    if let Ok(formats) = shared.snapshot.lock() {
        for saved in formats.iter() {
            if saved.data.is_empty() {
                continue;
            }
            let Ok(hg) = GlobalAlloc(GMEM_MOVEABLE, saved.data.len()) else {
                continue;
            };
            let ptr = GlobalLock(hg) as *mut u8;
            if ptr.is_null() {
                let _ = GlobalFree(Some(hg));
                continue;
            }
            std::ptr::copy_nonoverlapping(saved.data.as_ptr(), ptr, saved.data.len());
            let _ = GlobalUnlock(hg);
            // SetClipboardData takes ownership of the handle on success.
            if SetClipboardData(saved.format, Some(HANDLE(hg.0))).is_err() {
                let _ = GlobalFree(Some(hg));
            }
        }
    }
    if let Ok(mut bitmap) = shared.saved_bitmap.lock() {
        if let Some(raw) = bitmap.take() {
            let _ = SetClipboardData(CF_BITMAP.0 as u32, Some(HANDLE(raw as *mut _)));
        }
    }
    if CloseClipboard().is_ok() {
        tracking(GetClipboardSequenceNumber());
    }
    info!("[reliable-paste] restored previous clipboard");
}

unsafe fn snapshot_clipboard(hwnd: HWND, shared: &WinTxShared) -> Result<(), String> {
    OpenClipboard(Some(hwnd)).map_err(|e| format!("OpenClipboard failed: {e}"))?;
    let mut formats = Vec::new();
    let mut format = 0u32;
    loop {
        format = EnumClipboardFormats(format);
        if format == 0 {
            break;
        }
        if format == CF_BITMAP.0 as u32 {
            // GDI object, not global memory: duplicate the handle instead.
            if let Ok(handle) = GetClipboardData(CF_BITMAP.0 as u32) {
                if let Ok(copy) =
                    CopyImage(handle, IMAGE_BITMAP_TYPE, 0, 0, LR_CREATEDIBSECTION_FLAG)
                {
                    if let Ok(mut slot) = shared.saved_bitmap.lock() {
                        *slot = Some(copy.0 as usize);
                    }
                }
            }
            continue;
        }
        // Formats whose handles are not plain global memory cannot be
        // byte-copied; skipping them matches what the legacy path restored.
        if format == CF_ENHMETAFILE.0 as u32
            || format == CF_DSPENHMETAFILE.0 as u32
            || format == CF_DSPBITMAP.0 as u32
            || format == CF_DSPMETAFILEPICT.0 as u32
            || format == CF_DSPTEXT.0 as u32
            || format == CF_OWNERDISPLAY.0 as u32
            || format == CF_PALETTE.0 as u32
        {
            continue;
        }
        if let Ok(handle) = GetClipboardData(format) {
            let hg = HGLOBAL(handle.0);
            let size = GlobalSize(hg);
            if size == 0 || size > MAX_FORMAT_BYTES {
                continue;
            }
            let ptr = GlobalLock(hg) as *const u8;
            if ptr.is_null() {
                continue;
            }
            let data = std::slice::from_raw_parts(ptr, size).to_vec();
            let _ = GlobalUnlock(hg);
            formats.push(SavedFormat { format, data });
        }
    }
    let _ = CloseClipboard();
    if let Ok(mut slot) = shared.snapshot.lock() {
        *slot = formats;
    }
    Ok(())
}

/// Publishes the payload as a delayed-render promise plus clipboard
/// history / cloud / monitoring opt-out markers (the same formats Chrome uses
/// for Incognito copies). Returns the new clipboard sequence number.
unsafe fn publish(hwnd: HWND, payload: &Payload) -> Result<u32, String> {
    OpenClipboard(Some(hwnd)).map_err(|e| format!("OpenClipboard failed: {e}"))?;
    let tracking = crate::draw::copied::track_write(GetClipboardSequenceNumber());
    let published = publish_formats(payload);
    let closed = CloseClipboard();
    closed.map_err(|e| format!("CloseClipboard failed: {e}"))?;
    let sequence = GetClipboardSequenceNumber();
    tracking(sequence);
    published?;
    Ok(sequence)
}

/// Everything `publish` does while the clipboard is open, split out so
/// `publish` closes the clipboard on every path — bailing out while holding it
/// open (and possibly already emptied) would strand the clipboard and leave
/// the legacy fallback snapshotting nothing.
unsafe fn publish_formats(payload: &Payload) -> Result<(), String> {
    EmptyClipboard().map_err(|e| format!("EmptyClipboard failed: {e}"))?;

    for (name, value) in [
        ("ExcludeClipboardContentFromMonitorProcessing", 1u32),
        ("CanIncludeInClipboardHistory", 0u32),
        ("CanUploadToCloudClipboard", 0u32),
    ] {
        let name_wide = wide(name);
        let format = RegisterClipboardFormatW(PCWSTR(name_wide.as_ptr()));
        if format == 0 {
            continue;
        }
        if let Ok(hg) = GlobalAlloc(GMEM_MOVEABLE, std::mem::size_of::<u32>()) {
            let ptr = GlobalLock(hg) as *mut u32;
            if !ptr.is_null() {
                *ptr = value;
                let _ = GlobalUnlock(hg);
                if SetClipboardData(format, Some(HANDLE(hg.0))).is_err() {
                    let _ = GlobalFree(Some(hg));
                }
            } else {
                let _ = GlobalFree(Some(hg));
            }
        }
    }

    // NULL handle = delayed rendering: we are only asked for the data (via
    // WM_RENDERFORMAT) when a consumer actually reads it. SetClipboardData
    // returns the handle it was given, so for delayed rendering success is
    // also NULL and the windows crate reports it as an Err carrying
    // GetLastError(). Only a nonzero thread error is a real failure, and the
    // thread error must be cleared first so a stale value from an earlier
    // call can't masquerade as one.
    for format in promised_formats(payload) {
        SetLastError(ERROR_SUCCESS);
        if let Err(e) = SetClipboardData(format, None) {
            if e.code().is_err() {
                return Err(format!("SetClipboardData failed: {e}"));
            }
        }
    }
    Ok(())
}

/// Decide and consume the sender under the same lock as cancellation.
fn report_read(state: &mut TxState, now: Instant) {
    if let Some(read) = read_report(state, now) {
        state.read_reported = Some(read);
        if let Some(sender) = state.read_sender.take() {
            let _ = sender.send(read);
        }
    }
}

fn on_timer(_hwnd: HWND, shared: &WinTxShared) {
    let now = Instant::now();
    let finish = {
        let mut st = match shared.state.lock() {
            Ok(st) => st,
            Err(_) => return,
        };
        // Ownership can change while the shortcut is still being sent.
        // Wait for its result before deciding which failure path owns it.
        if !st.cancelled && st.sent_at.is_none() {
            return;
        }
        report_read(&mut st, now);
        if st.cancelled {
            true
        } else {
            match evaluate(&st, now) {
                WaitDecision::KeepWaiting => false,
                WaitDecision::Finish => {
                    st.cancelled = true;
                    true
                }
            }
        }
    };
    if !finish {
        return;
    }

    let (receipt, ownership_lost, injection_failed) = {
        let st = match shared.state.lock() {
            Ok(st) => st,
            Err(_) => return,
        };
        (
            st.any_receipt_after_injection(),
            st.ownership_lost,
            st.injection_failed,
        )
    };
    if ownership_lost {
        info!("[reliable-paste] settling: clipboard ownership lost");
    } else if receipt {
        info!("[reliable-paste] settling: reads went quiet");
    } else if injection_failed {
        info!("[reliable-paste] settling: chord injection failed, restoring quickly");
    } else {
        info!("[reliable-paste] settling: no read within timeout, restoring anyway");
    }

    // Auto-submit only once the target demonstrably read the transcript;
    // pressing Enter after an unconfirmed paste could submit stale content.
    if shared.auto_submit && receipt {
        send_auto_submit(shared);
    }

    let sequence = *shared.sequence.lock().unwrap();
    let still_ours = !ownership_lost && unsafe { GetClipboardSequenceNumber() } == sequence;
    if still_ours {
        unsafe { settle_clipboard(shared) };
    } else {
        info!("[reliable-paste] clipboard changed externally; leaving it untouched");
    }

    if let Ok(mut slot) = PENDING.lock() {
        let is_us = slot
            .as_ref()
            .map(|pending| Arc::as_ptr(pending) as *const WinTxShared == shared as *const _)
            .unwrap_or(false);
        if is_us {
            *slot = None;
        }
    }

    unsafe {
        PostQuitMessage(0);
    }
}

unsafe fn destroy_window_and_shared(hwnd: HWND) {
    let ptr = shared_ptr(hwnd);
    let _ = DestroyWindow(hwnd);
    if !ptr.is_null() {
        drop(Arc::from_raw(ptr));
    }
}

fn pump_thread(shared: Arc<WinTxShared>, ready: Sender<Result<(), String>>) {
    // paste() guards publication and settle_clipboard guards restoration.
    // A user copy between them must still reach Clipboard history.
    unsafe {
        // Settle any previous transaction first so the snapshot captures the
        // user's original clipboard, not the previous transcript.
        flush_pending();

        let hinstance = match GetModuleHandleW(PCWSTR::null()) {
            Ok(hmodule) => HINSTANCE(hmodule.0),
            Err(e) => {
                let _ = ready.send(Err(format!("GetModuleHandle failed: {e}")));
                return;
            }
        };
        ensure_window_class(hinstance);

        let hwnd = match CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            CLASS_NAME,
            w!("TalkMatePasteTx"),
            WINDOW_STYLE::default(),
            0,
            0,
            0,
            0,
            Some(HWND_MESSAGE),
            None,
            Some(hinstance),
            None,
        ) {
            Ok(hwnd) => hwnd,
            Err(e) => {
                let _ = ready.send(Err(format!("CreateWindowEx failed: {e}")));
                return;
            }
        };
        SetWindowLongPtrW(
            hwnd,
            GWLP_USERDATA,
            Arc::into_raw(shared.clone()) as *const _ as isize,
        );

        let published = match snapshot_clipboard(hwnd, &shared) {
            Ok(()) => match publish(hwnd, &shared.payload) {
                Ok(sequence) => Ok(sequence),
                Err(e) => {
                    // publish may have emptied the clipboard before failing;
                    // put the snapshot back so the legacy fallback's own
                    // snapshot captures the user's clipboard, not an empty one.
                    restore_snapshot(&shared);
                    Err(e)
                }
            },
            Err(e) => Err(e),
        };
        let sequence = match published {
            Ok(sequence) => sequence,
            Err(e) => {
                destroy_window_and_shared(hwnd);
                let _ = ready.send(Err(e));
                return;
            }
        };
        *shared.sequence.lock().unwrap() = sequence;
        if let Ok(mut slot) = PENDING.lock() {
            *slot = Some(shared.clone());
        }
        let _ = SetTimer(Some(hwnd), TIMER_ID, TIMER_INTERVAL_MS, None);
        let _ = ready.send(Ok(()));

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).as_bool() {
            let _ = DispatchMessageW(&msg);
        }

        let _ = KillTimer(Some(hwnd), TIMER_ID);
        destroy_window_and_shared(hwnd);
    }
}

/// A WebView editor may belong to msedgewebview2.exe even though its
/// top-level window belongs to Outlook or WhatsApp.
fn target_program(field_process: u32) -> Option<String> {
    let mut owner = 0;
    unsafe {
        GetWindowThreadProcessId(GetForegroundWindow(), Some(&mut owner));
    }
    if owner != 0 && owner != field_process {
        if let Some(file) = crate::insertion::program_file(owner) {
            return Some(file);
        }
    }
    crate::insertion::program_file(field_process)
}

#[allow(clippy::too_many_arguments)]
pub(super) fn run(
    payload: Payload,
    app_handle: &tauri::AppHandle,
    paste_method: &PasteMethod,
    enigo: &mut enigo::Enigo,
    auto_submit: bool,
    auto_submit_key: AutoSubmitKey,
    clipboard_handling: ClipboardHandling,
    process: u32,
) -> Result<(PublishedPaste, Arc<Mutex<TxState>>), String> {
    let program = target_program(process);
    let (sender, receipt) = tokio::sync::oneshot::channel();
    let mut state = TxState::new();
    state.read_wait = Some(super::read_wait_for(program.as_deref()));
    state.read_sender = Some(sender);
    let shared = Arc::new(WinTxShared {
        state: Arc::new(Mutex::new(state)),
        payload,
        snapshot: Mutex::new(Vec::new()),
        saved_bitmap: Mutex::new(None),
        sequence: Mutex::new(0),
        app_handle: app_handle.clone(),
        auto_submit,
        auto_submit_key,
        preserve_transcript: clipboard_handling == ClipboardHandling::CopyToClipboard,
    });

    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let shared_for_pump = shared.clone();
    thread::spawn(move || pump_thread(shared_for_pump, ready_tx));

    // Wait until the transcript is actually published (or the worker reports
    // why it could not) before injecting the chord.
    match ready_rx.recv() {
        Ok(Ok(())) => {}
        Ok(Err(e)) => return Err(e),
        Err(_) => return Err("reliable paste worker died before publishing".to_string()),
    }
    info!("[reliable-paste] published (delayed render)");

    let mut paste = inject_published_paste(&shared.state, || send_chord(enigo, paste_method));
    paste.receipt = Some(receipt);
    Ok((paste, shared.state.clone()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    #[ignore = "run alone: switches the test process to a noninteractive Windows clipboard"]
    fn copied_dictation_has_text_html_and_a_native_image_together() {
        use crate::draw::copied;
        use clipboard_win::{formats::Html, raw, Clipboard};
        // The interactive clipboard must stay untouched. Holding it open
        // across the whole test used to hide Windows' extra format writes.
        windows::core::link!("user32.dll" "system" fn CreateWindowStationW(name: *const u16, flags: u32, access: u32, security: *const std::ffi::c_void) -> isize);
        windows::core::link!("user32.dll" "system" fn GetProcessWindowStation() -> isize);
        windows::core::link!("user32.dll" "system" fn SetProcessWindowStation(station: isize) -> i32);
        unsafe {
            let station = CreateWindowStationW(std::ptr::null(), 0, 0x02000000, std::ptr::null());
            assert_ne!(station, 0);
            assert_ne!(station, GetProcessWindowStation());
            assert_ne!(SetProcessWindowStation(station), 0);
            assert_eq!(GetProcessWindowStation(), station);
        }
        let text = "Look here [image 1] [image 2] [image 3]";
        let html = "<p>Look here <img><img><img></p>";
        let image = crate::paste_tx::Image::from_rgba(&image::RgbaImage::new(2, 3)).unwrap();
        let shots = (1..=3)
            .map(|number| crate::managers::history::Screenshot {
                id: format!("s{number}"),
                number,
                path: format!("{number}.png"),
            })
            .collect();
        copy_dictation(text.into(), html, &image, shots).unwrap();
        let clipboard = Clipboard::new_attempts(10).unwrap();
        let mut data = Vec::new();
        raw::get_string(&mut data).unwrap();
        assert_eq!(data, text.as_bytes());
        data.clear();
        raw::get_html(Html::new().unwrap().code(), &mut data).unwrap();
        assert_eq!(data, html.as_bytes());
        data.clear();
        raw::get_vec(png_format(), &mut data).unwrap();
        assert!(data.starts_with(&image.png));
        data.clear();
        raw::get_vec(CF_DIB.0 as u32, &mut data).unwrap();
        assert!(data.starts_with(&image.dib));

        let (queue, pastes) = std::sync::mpsc::sync_channel(1);
        assert!(copied::claim(&queue));
        let first = pastes.try_recv().unwrap();
        drop(clipboard);
        for _ in 0..3 {
            let clipboard = Clipboard::new_attempts(10).unwrap();
            let published = copied::track_write(unsafe { GetClipboardSequenceNumber() });
            raw::set(CF_DIB.0 as u32, &image.dib).unwrap();
            drop(clipboard);
            published(unsafe { GetClipboardSequenceNumber() });
            assert!(first.current());
            let clipboard = Clipboard::new_attempts(10).unwrap();
            let restored = copied::track_write(unsafe { GetClipboardSequenceNumber() });
            write_dictation(&clipboard, text, html, &image).unwrap();
            drop(clipboard);
            restored(unsafe { GetClipboardSequenceNumber() });
            assert!(first.current());
        }
        drop(first);
        assert!(copied::claim(&queue));
        let second = pastes.try_recv().unwrap();
        assert!(second.current());
        let _clipboard = Clipboard::new_attempts(10).unwrap();
        raw::set_string(text).unwrap();
        assert!(!second.current());
        assert!(!copied::claim(&queue));
    }

    #[test]
    fn reports_one_result_to_the_caller_for_each_paste() {
        for read in [true, false] {
            let (tx, mut rx) = tokio::sync::oneshot::channel();
            let mut state = TxState::new();
            state.read_sender = Some(tx);
            state.read_wait = Some(Duration::from_secs(1));
            let state = Mutex::new(state);
            let result = inject_published_paste(&state, || Ok(()));
            assert!(result.injection_result.is_ok());
            let mut state = state.lock().unwrap();
            let sent = state.sent_at.unwrap();
            report_read(&mut state, sent);
            assert!(rx.try_recv().is_err());
            if read {
                state.record_receipt(sent);
            }
            report_read(&mut state, sent + Duration::from_secs(1));
            assert_eq!(rx.try_recv(), Ok(read));
            assert!(state.read_sender.is_none());
            assert_eq!(state.can_auto_submit(), read);
        }
    }
}
