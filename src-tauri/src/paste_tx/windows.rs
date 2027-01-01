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
use std::time::{Duration, Instant};

use log::{info, warn};
use tauri::Manager;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{
    GetLastError, SetLastError, ERROR_SUCCESS, HANDLE, HGLOBAL, HINSTANCE, HWND, LPARAM, LRESULT,
    WPARAM,
};

use super::{evaluate, inject_published_paste, Payload, PublishedPaste, TxState, WaitDecision};
use crate::clipboard::submit_at_target;
use crate::input::EnigoState;
use crate::settings::{AutoSubmitKey, ClipboardHandling, PasteMethod};
use windows::Win32::Foundation::GlobalFree;
use windows::Win32::Graphics::Gdi::{DeleteObject, HGDIOBJ};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, EnumClipboardFormats, GetClipboardData, GetClipboardOwner,
    GetClipboardSequenceNumber, GetOpenClipboardWindow, OpenClipboard, RegisterClipboardFormatW,
    SetClipboardData,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Memory::{
    GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE,
};
use windows::Win32::System::Ole::{
    CF_BITMAP, CF_DIB, CF_DSPBITMAP, CF_DSPENHMETAFILE, CF_DSPMETAFILEPICT, CF_DSPTEXT,
    CF_ENHMETAFILE, CF_GDIOBJLAST, CF_METAFILEPICT, CF_OWNERDISPLAY, CF_PALETTE, CF_PRIVATEFIRST,
    CF_UNICODETEXT,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CopyImage, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GetForegroundWindow, GetMessageW, GetWindowLongPtrW, GetWindowThreadProcessId, KillTimer,
    PeekMessageW, PostQuitMessage, RegisterClassW, SetTimer, SetWindowLongPtrW, GDI_IMAGE_TYPE,
    GWLP_USERDATA, HWND_MESSAGE, IMAGE_FLAGS, MSG, PM_QS_SENDMESSAGE, WINDOW_EX_STYLE,
    WINDOW_STYLE, WM_DESTROYCLIPBOARD, WM_RENDERALLFORMATS, WM_RENDERFORMAT, WM_TIMER, WNDCLASSW,
};

const CLASS_NAME: PCWSTR = w!("TalkMatePasteTxWindow");
const TIMER_ID: usize = 1;
const TIMER_INTERVAL_MS: u32 = 25;
/// Leave the original clipboard untouched if a format exceeds this limit.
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
    submit: Option<(
        tauri::AppHandle,
        super::FocusedTextTargetIdentifier,
        AutoSubmitKey,
        u64,
    )>,
    /// ClipboardHandling::CopyToClipboard — settle by leaving the transcript
    /// on the clipboard as plain text instead of restoring the snapshot.
    preserve_transcript: bool,
}

/// The transaction currently holding the clipboard, if any. A new
/// transaction settles it before snapshotting (see `flush_pending`).
struct Pending {
    shared: Arc<WinTxShared>,
    finished: std::sync::mpsc::Receiver<()>,
}

static PENDING: Mutex<Option<Pending>> = Mutex::new(None);

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

unsafe fn shared_ptr(hwnd: HWND) -> *const WinTxShared {
    GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const WinTxShared
}

/// Sends the auto-submit Enter. Uses `try_lock` because the paste caller may
/// currently hold the enigo lock while waiting for this worker.
fn send_auto_submit(shared: &WinTxShared) {
    let Some((app, target, key, generation)) = &shared.submit else {
        return;
    };
    if let Some(enigo_state) = app.try_state::<EnigoState>() {
        match enigo_state.0.try_lock() {
            Ok(mut enigo) => {
                let _ = submit_at_target(app, &mut enigo, *key, target, *generation, || true);
            }
            Err(_) => warn!("[reliable-paste] skipping auto-submit: input state busy"),
        }
    }
}

/// Renders the promised transcript into the clipboard, which must already be
/// open: the system opens it on our behalf for WM_RENDERFORMAT; every other
/// caller has to wrap this in OpenClipboard/CloseClipboard itself.
unsafe fn render_text(text: &str) -> bool {
    let wide_text = wide(text);
    render_bytes(
        CF_UNICODETEXT.0 as u32,
        std::slice::from_raw_parts(wide_text.as_ptr().cast(), wide_text.len() * 2),
    )
}

/// Windows owns the allocation only after a successful transfer.
unsafe fn render_bytes(format: u32, bytes: &[u8]) -> bool {
    let Ok(hg) = GlobalAlloc(GMEM_MOVEABLE, bytes.len()) else {
        return false;
    };
    let ptr = GlobalLock(hg) as *mut u8;
    if !ptr.is_null() {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, bytes.len());
        let _ = GlobalUnlock(hg);
        if SetClipboardData(format, Some(HANDLE(hg.0))).is_ok() {
            return true;
        }
    }
    let _ = GlobalFree(Some(hg));
    false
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
    let owner = unsafe { Owner::new()? };
    let clipboard = clipboard_win::Clipboard::new_attempts_for(owner.0 .0.cast(), 10)
        .map_err(|e| e.to_string())?;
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
unsafe fn render(payload: &Payload, format: u32) -> bool {
    match payload {
        Payload::Text(text) if format == CF_UNICODETEXT.0 as u32 => render_text(text),
        Payload::Image(image) if format == CF_DIB.0 as u32 => render_bytes(format, &image.dib),
        Payload::Image(image) if format != 0 && format == png_format() => {
            render_bytes(format, &image.png)
        }
        _ => false,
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
                super::deliver(&shared.state, || render(&shared.payload, wparam.0 as u32));
            }
            LRESULT(0)
        }
        // The same window owns both the temporary promise and the restored
        // copy. Rendering the promise at teardown can overwrite that copy.
        // Only WM_RENDERFORMAT serves a reader. Settlement writes any text
        // the user actually asked to keep as immediate data.
        WM_RENDERALLFORMATS => LRESULT(0),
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

/// Let the owning worker restore and release its own resources before a
/// subsequent paste takes a snapshot. It wakes on the next timer tick.
pub(super) fn flush_pending(expected: Option<&Arc<Mutex<TxState>>>) {
    let previous = PENDING
        .lock()
        .unwrap()
        .take_if(|pending| expected.is_none_or(|state| Arc::ptr_eq(state, &pending.shared.state)));
    if let Some(previous) = previous {
        {
            let mut st = previous.shared.state.lock().unwrap();
            if !st.receipts.is_empty() {
                st.report_read(Instant::now());
            }
            st.cancelled = true;
        }
        let _ = previous.finished.recv();
    }
}

struct Bitmap(HANDLE);

impl Drop for Bitmap {
    fn drop(&mut self) {
        unsafe {
            let _ = DeleteObject(HGDIOBJ(self.0 .0));
        }
    }
}

impl Bitmap {
    fn transfer(self, set: impl FnOnce(HANDLE) -> bool) -> bool {
        if !set(self.0) {
            return false;
        }
        std::mem::forget(self);
        true
    }
}

#[derive(Default)]
struct Snapshot {
    formats: Vec<SavedFormat>,
    bitmap: Option<Bitmap>,
}

impl Snapshot {
    /// Called only with the clipboard open on the owner's thread.
    unsafe fn restore(&mut self) -> Result<(), String> {
        EmptyClipboard().map_err(|e| format!("Could not clear clipboard for restore: {e}"))?;
        let mut restored = true;
        for saved in &self.formats {
            restored &= render_bytes(saved.format, &saved.data);
        }
        if let Some(bitmap) = self.bitmap.take() {
            restored &= bitmap
                .transfer(|handle| SetClipboardData(CF_BITMAP.0 as u32, Some(handle)).is_ok());
        }
        if !restored {
            return Err("Could not restore all clipboard formats".into());
        }
        Ok(())
    }
}

unsafe fn snapshot_clipboard() -> Result<Snapshot, String> {
    let mut snapshot = Snapshot::default();
    let mut format = 0u32;
    loop {
        SetLastError(ERROR_SUCCESS);
        format = EnumClipboardFormats(format);
        if format == 0 {
            if GetLastError() != ERROR_SUCCESS {
                return Err("Could not enumerate the clipboard".into());
            }
            break;
        }
        let unavailable = || format!("Could not safely save clipboard format {format}");
        if format == CF_BITMAP.0 as u32 {
            // GDI object, not global memory: duplicate the handle instead.
            let handle = GetClipboardData(format).map_err(|_| unavailable())?;
            let copy = CopyImage(handle, IMAGE_BITMAP_TYPE, 0, 0, LR_CREATEDIBSECTION_FLAG)
                .map_err(|_| unavailable())?;
            snapshot.bitmap = Some(Bitmap(copy));
            continue;
        }
        // These formats can contain object handles or private resources.
        // A partial snapshot would silently discard them on restoration.
        if format == CF_ENHMETAFILE.0 as u32
            || format == CF_METAFILEPICT.0 as u32
            || (CF_PRIVATEFIRST.0 as u32..=CF_GDIOBJLAST.0 as u32).contains(&format)
            || format == CF_DSPENHMETAFILE.0 as u32
            || format == CF_DSPBITMAP.0 as u32
            || format == CF_DSPMETAFILEPICT.0 as u32
            || format == CF_DSPTEXT.0 as u32
            || format == CF_OWNERDISPLAY.0 as u32
            || format == CF_PALETTE.0 as u32
        {
            return Err(unavailable());
        }
        let handle = GetClipboardData(format).map_err(|_| unavailable())?;
        let hg = HGLOBAL(handle.0);
        let size = GlobalSize(hg);
        if size == 0 || size > MAX_FORMAT_BYTES {
            return Err(unavailable());
        }
        let mut data = Vec::new();
        data.try_reserve_exact(size).map_err(|_| unavailable())?;
        let ptr = GlobalLock(hg) as *const u8;
        if ptr.is_null() {
            return Err(unavailable());
        }
        data.extend_from_slice(std::slice::from_raw_parts(ptr, size));
        let _ = GlobalUnlock(hg);
        snapshot.formats.push(SavedFormat { format, data });
    }
    Ok(snapshot)
}

/// Windows may synthesize formats on close. Only attribute the resulting
/// sequence to our write if this transaction's window still owns it.
unsafe fn close_write(
    hwnd: HWND,
    own: crate::clipboard_watch::OwnWrite,
    track: impl FnOnce(u32),
    closed: windows::core::Result<()>,
) -> Result<u32, String> {
    let sequence = GetClipboardSequenceNumber();
    let ours = closed.is_ok() && sequence != 0 && GetClipboardOwner().ok() == Some(hwnd);
    if ours {
        track(sequence);
    }
    own.finish_at(ours.then_some(sequence.into()));
    closed.map_err(|e| format!("CloseClipboard failed: {e}"))?;
    if !ours {
        return Err("Clipboard ownership changed during paste".into());
    }
    Ok(sequence)
}

#[derive(Debug)]
enum StartError {
    // No clipboard change. The legacy method may still work.
    Setup(String),
    // Retrying could lose an unsaved format or overwrite a competing copy.
    Aborted(String),
}

/// Snapshot, publish and, if necessary, roll back under one OpenClipboard.
/// Never restore a snapshot if the initial EmptyClipboard failed.
unsafe fn publish(
    hwnd: HWND,
    track_draw: bool,
    write: impl FnOnce() -> Result<(), String>,
    close: impl FnOnce() -> windows::core::Result<()>,
) -> Result<(Snapshot, u32), StartError> {
    open_for_publish(hwnd, thread::sleep)?;
    publish_open(hwnd, track_draw, write, close)
}

/// Clipboard viewers often hold the lock briefly. Retry only opening it,
/// before publishing anything, and never overwrite a copy made in the gap.
unsafe fn open_for_publish(hwnd: HWND, mut wait: impl FnMut(Duration)) -> Result<(), StartError> {
    let before = GetClipboardSequenceNumber();
    let mut remaining = Duration::from_millis(250);
    let mut delay = Duration::from_millis(5);
    while let Err(error) = OpenClipboard(Some(hwnd)) {
        if remaining.is_zero() {
            // An immediate write needs the same lock. A second attempt
            // would outlive the original deadline and could follow Escape.
            return Err(StartError::Aborted(format!(
                "OpenClipboard failed: {error}"
            )));
        }
        wait(delay);
        remaining -= delay;
        delay = (delay * 2).min(remaining);
    }
    if GetClipboardSequenceNumber() != before {
        let _ = CloseClipboard();
        return Err(StartError::Aborted("Clipboard changed before paste".into()));
    }
    Ok(())
}

/// Takes over the caller's open clipboard, including closing it on error.
unsafe fn publish_open(
    hwnd: HWND,
    track_draw: bool,
    write: impl FnOnce() -> Result<(), String>,
    close: impl FnOnce() -> windows::core::Result<()>,
) -> Result<(Snapshot, u32), StartError> {
    let mut snapshot = snapshot_clipboard().map_err(|error| {
        let _ = CloseClipboard();
        StartError::Aborted(error)
    })?;
    let tracking = crate::draw::copied::track_write(GetClipboardSequenceNumber());
    let own = crate::clipboard_watch::own_write();
    if let Err(e) = EmptyClipboard() {
        let _ = CloseClipboard();
        own.finish_at(None);
        return Err(StartError::Setup(format!("EmptyClipboard failed: {e}")));
    }
    let published = write();
    if published.is_err() {
        if let Err(e) = snapshot.restore() {
            warn!("[reliable-paste] rollback failed: {e}");
        }
    }
    let closed = close();
    // A failed close may leave the clipboard open, or it may already have
    // been released. Recover only while holding it with our unique owner.
    if closed.is_err() || GetClipboardSequenceNumber() == 0 {
        if GetOpenClipboardWindow().ok() == Some(hwnd) || OpenClipboard(Some(hwnd)).is_ok() {
            if published.is_ok() && GetClipboardOwner().ok() == Some(hwnd) {
                if let Err(e) = snapshot.restore() {
                    warn!("[reliable-paste] rollback after close failure failed: {e}");
                }
            }
            close_write(hwnd, own, tracking, CloseClipboard()).map_err(StartError::Aborted)?;
        } else {
            own.finish_at(None);
        }
        return Err(StartError::Aborted(
            "Could not confirm clipboard publication".into(),
        ));
    }
    let sequence = close_write(
        hwnd,
        own,
        |next| {
            if track_draw || published.is_err() {
                tracking(next);
            }
        },
        closed,
    )
    .map_err(StartError::Aborted)?;
    published.map_err(StartError::Aborted)?;
    Ok((snapshot, sequence))
}

/// Optional copy after typing. Check the sequence under the same lock as
/// publication, so a user copy during typing or while opening always wins.
pub(crate) fn copy_if_current(expected: i64, text: &str) -> Result<(), String> {
    unsafe {
        let owner = Owner::new()?;
        OpenClipboard(Some(owner.0)).map_err(|e| format!("OpenClipboard failed: {e}"))?;
        if expected <= 0 || i64::from(GetClipboardSequenceNumber()) != expected {
            CloseClipboard().map_err(|e| e.to_string())?;
            return Err("Clipboard changed before copying".into());
        }
        publish_open(
            owner.0,
            false,
            || {
                render_text(text)
                    .then_some(())
                    .ok_or_else(|| "Failed to copy text".to_string())
            },
            || CloseClipboard(),
        )
        .map_err(|e| match e {
            StartError::Setup(message) | StartError::Aborted(message) => message,
        })?;
        Ok(())
    }
}

/// The fixed-delay path uses the same exclusive snapshot and guarded
/// restoration as reliable paste, but writes the text immediately.
pub(crate) fn prepare_legacy(text: &str) -> Result<(impl Fn() -> bool, impl FnOnce(bool)), String> {
    flush_pending(None);
    let owner = unsafe { Owner::new()? };
    let hwnd = owner.0;
    let (snapshot, sequence) = unsafe {
        publish(
            hwnd,
            true,
            || {
                render_text(text)
                    .then_some(())
                    .ok_or_else(|| "Failed to copy text".to_string())
            },
            || CloseClipboard(),
        )
    }
    .map_err(|e| match e {
        StartError::Setup(message) | StartError::Aborted(message) => message,
    })?;
    let still_ours = move || unsafe {
        GetClipboardSequenceNumber() == sequence && GetClipboardOwner().ok() == Some(hwnd)
    };
    let settle = move |restore: bool| {
        if !restore {
            crate::draw::copied::kept_text(sequence.into());
        } else if let Err(error) = unsafe { settle_clipboard(hwnd, sequence, snapshot, None) } {
            warn!("Could not restore clipboard: {error}");
        }
        drop(owner);
    };
    Ok((still_ours, settle))
}

/// Retain the snapshot while another app holds the clipboard. A competing
/// copy ends the wait, and ownership must still match inside the lock.
unsafe fn open_for_restore(hwnd: HWND, sequence: u32, mut wait: impl FnMut()) -> bool {
    let ours = || {
        sequence != 0
            && GetClipboardSequenceNumber() == sequence
            && GetClipboardOwner().ok() == Some(hwnd)
    };
    while ours() {
        if OpenClipboard(Some(hwnd)).is_ok() {
            if ours() {
                return true;
            }
            let _ = CloseClipboard();
            break;
        }
        wait();
    }
    false
}

unsafe fn settle_clipboard(
    hwnd: HWND,
    sequence: u32,
    mut snapshot: Snapshot,
    transcript: Option<&str>,
) -> Result<bool, String> {
    let mut delay = Duration::from_millis(10);
    if !open_for_restore(hwnd, sequence, || {
        // A late reader holding the clipboard can be waiting for this
        // worker to handle WM_RENDERFORMAT. Service sent messages only.
        if !shared_ptr(hwnd).is_null() {
            let _ = PeekMessageW(&mut MSG::default(), Some(hwnd), 0, 0, PM_QS_SENDMESSAGE);
        }
        thread::sleep(delay);
        delay = (delay * 2).min(Duration::from_millis(100));
    }) {
        return Ok(false);
    }
    let own = crate::clipboard_watch::own_write();
    let tracking = crate::draw::copied::track_write(sequence);
    let mut rolled_back = false;
    let result = if let Some(text) = transcript {
        match EmptyClipboard() {
            Err(e) => Err(format!("Could not clear clipboard for transcript: {e}")),
            Ok(()) if render_text(text) => Ok(()),
            Ok(()) => {
                match snapshot.restore() {
                    Ok(()) => rolled_back = true,
                    Err(e) => warn!("[reliable-paste] rollback failed: {e}"),
                }
                Err("Could not leave transcript on clipboard".into())
            }
        }
    } else {
        snapshot.restore()
    };
    close_write(
        hwnd,
        own,
        |next| {
            if rolled_back || (transcript.is_none() && result.is_ok()) {
                tracking(next);
            }
        },
        CloseClipboard(),
    )?;
    result.map(|()| transcript.is_none())
}

unsafe fn publish_formats(payload: &Payload) -> Result<(), String> {
    for (name, value) in [
        ("ExcludeClipboardContentFromMonitorProcessing", 1u32),
        ("CanIncludeInClipboardHistory", 0u32),
        ("CanUploadToCloudClipboard", 0u32),
    ] {
        let name_wide = wide(name);
        let format = RegisterClipboardFormatW(PCWSTR(name_wide.as_ptr()));
        if format == 0 || !render_bytes(format, &value.to_ne_bytes()) {
            return Err(format!("Could not publish clipboard marker {name}"));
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
        st.report_read(now);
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

    unsafe {
        PostQuitMessage(0);
    }
}

fn start_paste(
    timer: usize,
    publish: impl FnOnce() -> Result<(Snapshot, u32), StartError>,
) -> Result<(Snapshot, u32), StartError> {
    if timer == 0 {
        return Err(StartError::Setup("Could not start paste timer".into()));
    }
    publish()
}

fn pump_messages(mut next: impl FnMut(&mut MSG) -> i32) -> bool {
    let mut msg = MSG::default();
    loop {
        match next(&mut msg) {
            -1 => return false,
            0 => return true,
            _ => unsafe {
                let _ = DispatchMessageW(&msg);
            },
        }
    }
}

fn worker_failed(st: &mut TxState) {
    st.cancelled = true;
    st.injection_failed = true;
    st.injection_succeeded = false;
    if st.read_sender.is_some() {
        st.read_reported = Some(false);
    }
}

/// An owner is required for both immediate and delayed clipboard writes.
struct Owner(HWND);

impl Owner {
    unsafe fn new() -> Result<Self, String> {
        let module = GetModuleHandleW(PCWSTR::null()).map_err(|e| e.to_string())?;
        let instance = HINSTANCE(module.0);
        ensure_window_class(instance);
        CreateWindowExW(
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
            Some(instance),
            None,
        )
        .map(Self)
        .map_err(|e| format!("CreateWindowEx failed: {e}"))
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.0);
        }
    }
}

fn pump_thread(shared: Arc<WinTxShared>, ready: Sender<Result<usize, StartError>>) {
    unsafe {
        flush_pending(None);
        let owner = match Owner::new() {
            Ok(owner) => owner,
            Err(e) => {
                let _ = ready.send(Err(StartError::Setup(e)));
                return;
            }
        };
        let hwnd = owner.0;
        // The owner is destroyed before the worker's Arc drops.
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, Arc::as_ptr(&shared) as isize);
        if shared_ptr(hwnd) != Arc::as_ptr(&shared) {
            let _ = ready.send(Err(StartError::Setup(
                "Could not attach paste worker".into(),
            )));
            return;
        }

        let timer = SetTimer(Some(hwnd), TIMER_ID, TIMER_INTERVAL_MS, None);
        let (snapshot, sequence) = match start_paste(timer, || {
            publish(
                hwnd,
                true,
                || publish_formats(&shared.payload),
                || CloseClipboard(),
            )
        }) {
            Ok(published) => published,
            Err(e) => {
                let _ = ready.send(Err(e));
                return;
            }
        };
        let (done, finished) = std::sync::mpsc::channel();
        *PENDING.lock().unwrap() = Some(Pending {
            shared: shared.clone(),
            finished,
        });
        let normal = ready.send(Ok(hwnd.0 as usize)).is_ok()
            && pump_messages(|msg| GetMessageW(msg, None, 0, 0).0);
        let _ = KillTimer(Some(hwnd), TIMER_ID);
        let delivered = {
            let mut st = shared.state.lock().unwrap();
            if !normal || !st.cancelled {
                warn!("[reliable-paste] paste worker stopped unexpectedly");
                worker_failed(&mut st);
            }
            st.confirmed_delivery()
        };
        if delivered {
            send_auto_submit(&shared);
        }
        let transcript = match &shared.payload {
            Payload::Text(text) if shared.preserve_transcript && delivered => Some(text.as_str()),
            _ => None,
        };
        match settle_clipboard(hwnd, sequence, snapshot, transcript) {
            Ok(restored) => shared.state.lock().unwrap().restored = restored,
            Err(e) => warn!("[reliable-paste] {e}"),
        }
        drop(owner);
        shared.state.lock().unwrap().finish_read();
        {
            let mut pending = PENDING.lock().unwrap();
            if pending
                .as_ref()
                .is_some_and(|p| Arc::ptr_eq(&p.shared, &shared))
            {
                *pending = None;
            }
        }
        drop(done);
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

/// These editors also host terminals where Ctrl+V can be a command.
/// Match the executable exactly so e.g. T3 Code keeps its normal Ctrl+V.
fn text_method(program: Option<&str>, configured: PasteMethod) -> PasteMethod {
    if configured == PasteMethod::CtrlV
        && program.is_some_and(|file| {
            ["Code.exe", "Cursor.exe", "Windsurf.exe", "Devin.exe"]
                .iter()
                .any(|name| file.eq_ignore_ascii_case(name))
        })
    {
        PasteMethod::ShiftInsert
    } else {
        configured
    }
}

#[allow(clippy::too_many_arguments)]
pub(super) fn run(
    payload: Payload,
    app_handle: &tauri::AppHandle,
    paste_method: &PasteMethod,
    _enigo: &mut enigo::Enigo,
    submit_generation: Option<u64>,
    auto_submit_key: AutoSubmitKey,
    clipboard_handling: ClipboardHandling,
    target: &super::FocusedTextTargetIdentifier,
    check: impl FnOnce() -> Result<(), String>,
) -> Result<(PublishedPaste, Arc<Mutex<TxState>>), String> {
    let mut state = TxState::new();
    let mut method = *paste_method;
    let receipt = matches!(payload, Payload::Text(_)).then(|| {
        let program = target_program(target.process_identifier);
        method = text_method(program.as_deref(), method);
        let (wait, restore) = super::text_timing_for(program.as_deref());
        state.watch_read(wait, restore, submit_generation.is_some())
    });
    let shared = Arc::new(WinTxShared {
        state: Arc::new(Mutex::new(state)),
        payload,
        submit: submit_generation.map(|generation| {
            (
                app_handle.clone(),
                target.clone(),
                auto_submit_key,
                generation,
            )
        }),
        preserve_transcript: clipboard_handling == ClipboardHandling::CopyToClipboard,
    });

    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let shared_for_pump = shared.clone();
    thread::spawn(move || pump_thread(shared_for_pump, ready_tx));

    // Wait until the transcript is actually published (or the worker reports
    // why it could not) before injecting the chord.
    let owner = match ready_rx.recv() {
        Ok(Ok(raw)) => HWND(raw as _),
        Ok(Err(StartError::Setup(e))) => return Err(e),
        Ok(Err(StartError::Aborted(e))) => {
            return Ok((
                PublishedPaste {
                    injection_result: Err(e),
                    receipt: None,
                },
                shared.state.clone(),
            ));
        }
        Err(_) => return Err("reliable paste worker died before publishing".to_string()),
    };
    info!("[reliable-paste] published (delayed render)");

    if receipt.is_some() {
        // Give the target time to notice the new clipboard formats before
        // the final focus check. Reads here must never authorize Enter.
        thread::sleep(Duration::from_millis(50));
    }
    let mut paste = inject_published_paste(&shared.state, check, || {
        if unsafe { GetClipboardOwner() }.ok() != Some(owner)
            || shared.state.lock().unwrap().cancelled
        {
            return Err("Clipboard changed before pasting".into());
        }
        crate::input::send_paste(&method)
    });
    paste.receipt = receipt;
    Ok((paste, shared.state.clone()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_default_text_shortcut_changes_for_code_editors() {
        for name in ["code.EXE", "Cursor.exe", "Windsurf.exe", "Devin.exe"] {
            assert_eq!(
                text_method(Some(name), PasteMethod::CtrlV),
                PasteMethod::ShiftInsert
            );
            assert_eq!(
                text_method(Some(name), PasteMethod::CtrlShiftV),
                PasteMethod::CtrlShiftV
            );
        }
        for name in [Some("T3 Code (Beta).exe"), Some("T3 Code.exe"), None] {
            assert_eq!(text_method(name, PasteMethod::CtrlV), PasteMethod::CtrlV);
        }
    }

    fn isolate_clipboard() {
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
    }

    #[test]
    #[ignore = "run alone: switches the test process to a noninteractive Windows clipboard"]
    fn only_an_edit_that_reads_the_text_confirms_a_windows_paste() {
        use clipboard_win::{raw, Clipboard};
        use windows::Win32::UI::WindowsAndMessaging::{
            GetWindowTextW, SendMessageW, WM_PASTE, WS_POPUP,
        };

        isolate_clipboard();
        let edit = Owner(unsafe {
            CreateWindowExW(
                WINDOW_EX_STYLE::default(),
                w!("EDIT"),
                w!(""),
                WS_POPUP,
                0,
                0,
                200,
                40,
                None,
                None,
                None,
                None,
            )
            .unwrap()
        });
        for handled in [false, true] {
            {
                let _clipboard = Clipboard::new_attempts(10).unwrap();
                raw::set_string("Original copy").unwrap();
            }
            let mut state = TxState::new();
            let receipt = state.watch_read(
                super::super::READ_WAIT,
                super::super::TEXT_RESTORE_DELAY,
                false,
            );
            let state = Arc::new(Mutex::new(state));
            let shared = Arc::new(WinTxShared {
                state: state.clone(),
                payload: Payload::Text("One dictation".into()),
                submit: None,
                // Even when successful dictations are kept, a failure
                // should put the original copy back before reporting it.
                preserve_transcript: !handled,
            });
            let (ready, published) = std::sync::mpsc::channel();
            let worker = thread::spawn(move || pump_thread(shared, ready));
            published
                .recv_timeout(Duration::from_secs(3))
                .unwrap()
                .unwrap();
            // A delayed cleanup from a different attempt cannot retire this paste.
            flush_pending(Some(&Arc::new(Mutex::new(TxState::new()))));
            assert!(!state.lock().unwrap().cancelled);
            let paste = inject_published_paste(
                &state,
                || Ok(()),
                || {
                    if handled {
                        // Target the private control directly. No keys go to the user's desktop.
                        unsafe {
                            SendMessageW(edit.0, WM_PASTE, None, None);
                        }
                    }
                    Ok(())
                },
            );
            assert!(paste.injection_result.is_ok());
            let read = tauri::async_runtime::block_on(async {
                tokio::time::timeout(
                    super::super::RESTORE_TIMEOUT + Duration::from_secs(2),
                    receipt,
                )
                .await
                .unwrap()
                .unwrap()
            });
            assert_eq!(read, handled);
            if !read {
                assert!(state.lock().unwrap().restored);
                let _clipboard = Clipboard::new_attempts(10).unwrap();
                let mut original = Vec::new();
                raw::get_string(&mut original).unwrap();
                assert_eq!(original, b"Original copy");
            }
            let mut buffer = [0; 64];
            let len = unsafe { GetWindowTextW(edit.0, &mut buffer) };
            assert_eq!(
                String::from_utf16_lossy(&buffer[..len as usize]),
                if handled { "One dictation" } else { "" }
            );
            flush_pending(Some(&state));
            worker.join().unwrap();
            assert!(state.lock().unwrap().restored);
        }
    }

    #[test]
    #[ignore = "run alone: switches the test process to a noninteractive Windows clipboard"]
    fn copied_dictation_has_text_html_and_a_native_image_together() {
        use crate::draw::copied;
        use clipboard_win::{formats::Html, raw, Clipboard};
        isolate_clipboard();
        // On this isolated station, verify the real Windows write contract,
        // rollback, and both settlement modes against a competing owner.
        unsafe {
            let shared = WinTxShared {
                state: Arc::new(Mutex::new(TxState::new())),
                payload: Payload::Text("temporary".into()),
                submit: None,
                preserve_transcript: false,
            };
            let owner = Owner::new().unwrap();
            SetWindowLongPtrW(owner.0, GWLP_USERDATA, &shared as *const _ as isize);
            let other = Owner::new().unwrap();
            let write = |hwnd, text: &str| {
                OpenClipboard(Some(hwnd)).unwrap();
                EmptyClipboard().unwrap();
                assert!(render_text(text));
                CloseClipboard().unwrap();
            };
            let read = || {
                let _read = Clipboard::new_attempts(10).unwrap();
                let mut bytes = Vec::new();
                raw::get_string(&mut bytes).unwrap();
                String::from_utf8(bytes).unwrap()
            };
            // A single oversized format must survive both paste methods,
            // even alongside a format we could have restored successfully.
            let large = RegisterClipboardFormatW(w!("TalkMate.Test.Large"));
            assert_ne!(large, 0);
            for with_text in [false, true] {
                OpenClipboard(Some(other.0)).unwrap();
                EmptyClipboard().unwrap();
                if with_text {
                    assert!(render_text("keep both"));
                }
                let memory = GlobalAlloc(GMEM_MOVEABLE, MAX_FORMAT_BYTES + 1).unwrap();
                SetClipboardData(large, Some(HANDLE(memory.0))).unwrap();
                CloseClipboard().unwrap();
                let before = GetClipboardSequenceNumber();
                assert!(matches!(
                    publish(
                        owner.0,
                        true,
                        || panic!("published over an incomplete backup"),
                        || CloseClipboard()
                    ),
                    Err(StartError::Aborted(_))
                ));
                assert!(prepare_legacy("legacy").is_err());
                assert_eq!(GetClipboardSequenceNumber(), before);
                OpenClipboard(Some(other.0)).unwrap();
                let saved = GetClipboardData(large).unwrap();
                assert!(GlobalSize(HGLOBAL(saved.0)) > MAX_FORMAT_BYTES);
                CloseClipboard().unwrap();
                if with_text {
                    assert_eq!(read(), "keep both");
                }
            }
            write(other.0, "original");
            let before = i64::from(GetClipboardSequenceNumber());
            write(other.0, "newer");
            assert!(copy_if_current(before, "must not replace newer").is_err());
            assert_eq!(read(), "newer");
            copy_if_current(i64::from(GetClipboardSequenceNumber()), "original").unwrap();
            assert_eq!(read(), "original");
            for newer in [false, true] {
                write(other.0, "original");
                OpenClipboard(Some(other.0)).unwrap();
                let mut delays = Vec::new();
                let opened = open_for_publish(owner.0, |delay| {
                    delays.push(delay.as_millis());
                    if delays.len() == 2 {
                        if newer {
                            EmptyClipboard().unwrap();
                            assert!(render_text("new copy"));
                        }
                        CloseClipboard().unwrap();
                    }
                });
                assert_eq!(delays, [5, 10]);
                if newer {
                    assert!(matches!(opened, Err(StartError::Aborted(_))));
                    assert_eq!(read(), "new copy");
                } else {
                    opened.unwrap();
                    CloseClipboard().unwrap();
                    assert_eq!(read(), "original");
                }
            }
            OpenClipboard(Some(other.0)).unwrap();
            let mut total = Duration::ZERO;
            assert!(matches!(
                open_for_publish(owner.0, |delay| total += delay),
                Err(StartError::Aborted(_))
            ));
            assert_eq!(total, Duration::from_millis(250));
            CloseClipboard().unwrap();
            // Outlast the former retry limit, but never overwrite a new copy.
            for newer in [false, true] {
                write(owner.0, "temporary");
                let sequence = GetClipboardSequenceNumber();
                OpenClipboard(Some(other.0)).unwrap();
                let mut retries = 0;
                let opened = open_for_restore(owner.0, sequence, || {
                    retries += 1;
                    if retries < 25 {
                        return;
                    }
                    if newer {
                        EmptyClipboard().unwrap();
                        assert!(render_text("new copy"));
                    }
                    CloseClipboard().unwrap();
                });
                assert_eq!(retries, 25);
                assert_eq!(opened, !newer);
                if opened {
                    CloseClipboard().unwrap();
                }
                assert_eq!(read(), if newer { "new copy" } else { "temporary" });
            }
            write(other.0, "original");
            assert!(publish(
                owner.0,
                true,
                || {
                    // Even a competing window cannot write between saving
                    // the old formats and publishing our replacement.
                    assert!(OpenClipboard(Some(other.0)).is_err());
                    assert!(render_text("partial"));
                    Err("failed to publish".into())
                },
                || CloseClipboard()
            )
            .is_err());
            assert_eq!(read(), "original");
            for newer in [false, true] {
                let (ours, settle) = prepare_legacy("legacy").unwrap();
                assert!(ours());
                assert_eq!(read(), "legacy");
                if newer {
                    write(other.0, "new copy");
                    assert!(!ours());
                }
                settle(true);
                assert_eq!(read(), if newer { "new copy" } else { "original" });
            }
            write(other.0, "original");
            for newer in [false, true] {
                let result = publish(
                    owner.0,
                    true,
                    || publish_formats(&shared.payload),
                    || {
                        if newer {
                            CloseClipboard().unwrap();
                            write(other.0, "user copy");
                        }
                        Err(windows::core::Error::from_hresult(
                            windows::Win32::Foundation::E_FAIL,
                        ))
                    },
                );
                assert!(matches!(result, Err(StartError::Aborted(_))));
                assert_eq!(read(), if newer { "user copy" } else { "original" });
            }
            for keep in [None, Some("transcript")] {
                for newer in [false, true] {
                    write(other.0, "original");
                    let receipts = shared.state.lock().unwrap().receipts.len();
                    let (saved, sequence) = publish(
                        owner.0,
                        true,
                        || publish_formats(&shared.payload),
                        || CloseClipboard(),
                    )
                    .unwrap();
                    assert_eq!(shared.state.lock().unwrap().receipts.len(), receipts);
                    assert_eq!(read(), "temporary");
                    assert_eq!(shared.state.lock().unwrap().receipts.len(), receipts + 1);
                    if newer {
                        write(other.0, "user copy");
                    }
                    settle_clipboard(owner.0, sequence, saved, keep).unwrap();
                    // Windows can request all remaining formats while
                    // destroying the owner, even after we restored a copy.
                    paste_wnd_proc(owner.0, WM_RENDERALLFORMATS, WPARAM(0), LPARAM(0));
                    assert_eq!(
                        read(),
                        if newer {
                            "user copy"
                        } else {
                            keep.unwrap_or("original")
                        }
                    );
                }
            }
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
        // Even CopyToClipboard has to restore the complete Draw copy when
        // focus changes after publication and no paste keys are sent.
        let (ours, settle) = prepare_legacy("temporary").unwrap();
        assert!(ours() && first.current());
        settle(true);
        assert!(first.current());
        {
            let _clipboard = Clipboard::new_attempts(10).unwrap();
            data.clear();
            raw::get_html(Html::new().unwrap().code(), &mut data).unwrap();
            assert_eq!(data, html.as_bytes());
            data.clear();
            raw::get_vec(png_format(), &mut data).unwrap();
            assert!(data.starts_with(&image.png));
        }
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
        drop(_clipboard);
        copy_dictation(text.into(), html, &image, Vec::new()).unwrap();
        assert!(copied::claim(&queue));
        let last = pastes.try_recv().unwrap();
        let (ours, settle) = prepare_legacy("kept text").unwrap();
        assert!(ours() && last.current());
        settle(false);
        assert!(!last.current());
        assert!(!copied::claim(&queue));
    }

    #[test]
    fn bitmap_is_released_unless_ownership_transfers() {
        use windows::Win32::Graphics::Gdi::{CreateBitmap, GdiFlush, GetObjectW, BITMAP};
        unsafe {
            for transfer in [None, Some(false), Some(true)] {
                let handle = CreateBitmap(2, 2, 1, 1, None);
                assert!(!handle.is_invalid());
                let bitmap = Bitmap(HANDLE(handle.0));
                if let Some(ok) = transfer {
                    assert_eq!(bitmap.transfer(|_| ok), ok);
                } else {
                    drop(bitmap);
                }
                let object = HGDIOBJ(handle.0);
                // GetObjectType can return the bits encoded in a stale handle.
                let _ = GdiFlush();
                let mut info = BITMAP::default();
                let read = GetObjectW(
                    object,
                    std::mem::size_of::<BITMAP>() as i32,
                    Some((&mut info as *mut BITMAP).cast()),
                );
                assert_eq!(read != 0, transfer == Some(true), "{transfer:?}");
                if transfer == Some(true) {
                    assert!(DeleteObject(object).as_bool());
                }
            }
        }
    }

    #[test]
    fn worker_failure_cannot_leave_a_ready_or_unsettled_paste() {
        assert!(start_paste(0, || panic!("published without a timer")).is_err());
        assert!(start_paste(1, || Ok((Snapshot::default(), 5))).is_ok());
        assert!(pump_messages(|_| 0));
        assert!(!pump_messages(|_| -1));
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        let mut state = TxState::new();
        state.read_sender = Some(tx);
        state.injection_succeeded = true;
        let now = Instant::now();
        state.sent_at = Some(now);
        state.injected_at = Some(now);
        state.record_receipt(now);
        worker_failed(&mut state);
        assert!(rx.try_recv().is_err());
        state.finish_read();
        assert_eq!(rx.try_recv(), Ok(false));
        assert!(!state.confirmed_delivery());
        assert!(matches!(
            super::super::step_result(&state, now, Duration::ZERO),
            Some(Err(_))
        ));
    }
}
