//! Receipt-sequenced clipboard paste ("reliable paste", default on).
//!
//! The legacy clipboard paste (`clipboard::paste_via_clipboard`) restores the
//! previous clipboard after a fixed delay. The paste keystroke is only
//! *enqueued* at that point — the target application reads the clipboard
//! whenever its event loop gets to it, so any fixed delay can lose the race
//! and the user gets their old clipboard pasted back.
//!
//! This module instead publishes the transcript as a *lazy promise* and waits
//! for the operating system to tell us that a consumer actually read the
//! clipboard — a "receipt" — before restoring:
//!
//! - Windows: delayed rendering (`SetClipboardData(CF_UNICODETEXT, NULL)`),
//!   the owner window receives `WM_RENDERFORMAT` on read.
//! - macOS: `declareTypes:owner:` with an owner object, the pasteboard calls
//!   `pasteboard:provideDataForType:` on read.
//!
//! Two rules make the receipt trustworthy:
//!
//! 1. Only reads *after* the paste chord can authorize Enter. A clipboard
//!    manager may request the data earlier, leaving no second notification
//!    when the editor reads it. In that case we also avoid offering a duplicate.
//! 2. Restoration only happens while we still own the clipboard
//!    (sequence number / changeCount unchanged, no ownership-lost event). If
//!    the user copied something else in the meantime, their action wins.
//!
//! The restore is additionally gated on a short quiet period after the *last*
//! receipt, because some applications read the clipboard several times per
//! paste (Chromium probes, then reads). A bounded timeout, counted from the
//! paste chord, caps the wait for a receipt; the failure mode is always "the
//! transcript stays on the clipboard a bit longer", never "stale content gets
//! pasted".

// The shared transaction state is compiled on all platforms (for the unit
// tests), but only the macOS/Windows platform modules consume all of it.
#![cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]

#[cfg(any(windows, target_os = "macos"))]
use crate::insertion::FocusedTextTargetIdentifier;
use std::sync::Mutex;
use std::time::{Duration, Instant};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "windows")]
mod windows;

#[cfg(target_os = "macos")]
use macos as platform;
#[cfg(target_os = "windows")]
use windows as platform;

#[cfg(any(windows, target_os = "macos"))]
pub(crate) use platform::{copy_dictation, copy_if_current, prepare_legacy};

/// Minimum quiet time between screenshot steps and before auto-submit.
pub(crate) const QUIET_PERIOD: Duration = Duration::from_millis(200);

/// An app can leave the paste shortcut queued past the read deadline.
/// Keep serving the transcript until the read settles or this backstop.
pub(crate) const RESTORE_TIMEOUT: Duration = Duration::from_secs(8);

/// When the chord could not be injected at all, no legitimate receipt can
/// arrive, so restore quickly instead of waiting out the full timeout.
pub(crate) const FAILED_INJECTION_TIMEOUT: Duration = Duration::from_millis(500);

/// How long to trust a first read for auto-submit and keeping a transcript.
const READ_WAIT: Duration = Duration::from_secs(1);
/// Many editors probe the clipboard and come back for the content.
const TEXT_RESTORE_DELAY: Duration = Duration::from_millis(500);
/// The same for programs that read the clipboard late: Word, Outlook,
/// WhatsApp, and remote desktops, which pass the paste to another computer.
#[cfg(any(target_os = "windows", test))]
const SLOW_READ_WAIT: Duration = Duration::from_secs(3);
#[cfg(any(target_os = "windows", test))]
const REMOTE_READERS: &[&str] = &[
    "mstsc",
    "msrdc",
    "msrdcw",
    "windowsapp",
    "windows365",
    "vmconnect",
    "rdcman",
    "wfica32",
    "cdviewer",
    "vmware-view",
    "vmware-remotemks",
    "anydesk",
    "teamviewer",
    "vncviewer",
    "tvnviewer",
    "parsecd",
];

/// A remote desktop can read promptly here but take longer to transfer
/// the clipboard to the computer where the editor runs.
#[cfg(any(target_os = "windows", test))]
fn text_timing_for(program_file: Option<&str>) -> (Duration, Duration) {
    let file = program_file.unwrap_or_default().to_ascii_lowercase();
    match file.strip_suffix(".exe").unwrap_or(&file) {
        "winword" | "outlook" | "olk" | "whatsapp" | "whatsapp.root" => {
            (SLOW_READ_WAIT, Duration::from_secs(3))
        }
        remote if REMOTE_READERS.contains(&remote) => (SLOW_READ_WAIT, Duration::from_secs(5)),
        _ => (READ_WAIT, TEXT_RESTORE_DELAY),
    }
}

/// A text paste reports once. Dropping the sender supersedes the paste.
pub(crate) type ReadReceipt = tokio::sync::oneshot::Receiver<bool>;

/// An unread image may still have a queued shortcut, just like text.
const IMAGE_READ_WAIT: Duration = RESTORE_TIMEOUT;

/// What a paste transaction promises on the clipboard.
pub(crate) enum Payload {
    Text(String),
    /// One screenshot of a Draw paste.
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    Image(Image),
}

/// A screenshot in the forms programs read from the clipboard.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) struct Image {
    pub(crate) png: Vec<u8>,
    /// For Windows programs that read a bitmap and no PNG.
    #[cfg(target_os = "windows")]
    dib: Vec<u8>,
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
impl Image {
    pub(crate) fn from_rgba(image: &image::RgbaImage) -> Result<Self, String> {
        use image::ImageEncoder;
        let mut png = Vec::new();
        image::codecs::png::PngEncoder::new(&mut png)
            .write_image(
                image.as_raw(),
                image.width(),
                image.height(),
                image::ExtendedColorType::Rgba8,
            )
            .map_err(|e| e.to_string())?;
        Ok(Self {
            png,
            #[cfg(windows)]
            dib: dib(image),
        })
    }

    /// A screenshot kept as a PNG file. The PNG goes on the clipboard as it
    /// is.
    pub(crate) fn from_png(png: Vec<u8>) -> Result<Self, String> {
        #[cfg(target_os = "windows")]
        let dib = dib(
            &image::load_from_memory_with_format(&png, image::ImageFormat::Png)
                .map_err(|error| format!("Failed to read the screenshot: {error}"))?
                .into_rgba8(),
        );
        #[cfg(not(target_os = "windows"))]
        image::ImageReader::with_format(std::io::Cursor::new(&png), image::ImageFormat::Png)
            .into_dimensions()
            .map_err(|error| format!("Failed to read the screenshot: {error}"))?;
        Ok(Self {
            png,
            #[cfg(target_os = "windows")]
            dib,
        })
    }
}

/// `image` as a PNG to keep. It is synced, so size matters, but paste waits
/// for it. Without the unused opacity, level 3 makes files no larger than
/// level 9 did with it, in a fraction of the time.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) fn encode_png(image: &image::RgbaImage, letter: char) -> Result<Vec<u8>, String> {
    use image::buffer::ConvertBuffer;
    let rgb: image::RgbImage;
    let (color, pixels) = if image.pixels().all(|pixel| pixel[3] == u8::MAX) {
        rgb = image.convert();
        (png::ColorType::Rgb, rgb.as_raw())
    } else {
        (png::ColorType::Rgba, image.as_raw())
    };
    let mut bytes = Vec::new();
    let mut encoder = png::Encoder::new(&mut bytes, image.width(), image.height());
    encoder.set_color(color);
    encoder.set_deflate_compression(png::DeflateCompression::Level(3));
    // Keep the original letter across deletion, sync and retranscription.
    encoder
        .add_text_chunk("Draw".into(), letter.to_string())
        .map_err(|e| e.to_string())?;
    encoder
        .write_header()
        .and_then(|mut w| w.write_image_data(pixels))
        .map_err(|e| e.to_string())?;
    Ok(bytes)
}

#[cfg(any(target_os = "macos", windows))]
pub(crate) fn draw_letter(path: &std::path::Path) -> Option<char> {
    let file = std::io::BufReader::new(std::fs::File::open(path).ok()?);
    let reader = png::Decoder::new(file).read_info().ok()?;
    let tag = reader
        .info()
        .uncompressed_latin1_text
        .iter()
        .find(|t| t.keyword == "Draw")?;
    tag.text.chars().next().filter(char::is_ascii_uppercase)
}

/// `image` as a packed device-independent bitmap (`CF_DIB`): a
/// `BITMAPINFOHEADER`, then 32-bit BGR rows from the bottom up. Windows makes
/// the other bitmap formats from it. The spare byte of each pixel is filled,
/// because some programs read it as opacity.
#[cfg(all(
    any(target_os = "macos", target_os = "windows"),
    any(target_os = "windows", test)
))]
fn dib(image: &image::RgbaImage) -> Vec<u8> {
    const HEADER_BYTES: u32 = 40;
    let (width, height) = image.dimensions();
    let row = width as usize * 4;
    let pixels = row * height as usize;
    let mut dib = Vec::with_capacity(HEADER_BYTES as usize + pixels);
    dib.extend_from_slice(&HEADER_BYTES.to_le_bytes());
    dib.extend_from_slice(&(width as i32).to_le_bytes());
    // A positive height stores the bottom row first.
    dib.extend_from_slice(&(height as i32).to_le_bytes());
    dib.extend_from_slice(&1u16.to_le_bytes()); // planes
    dib.extend_from_slice(&32u16.to_le_bytes()); // bits per pixel
    dib.extend_from_slice(&0u32.to_le_bytes()); // BI_RGB
    dib.extend_from_slice(&(pixels as u32).to_le_bytes());
    // Resolution and palette: not used.
    dib.extend_from_slice(&[0; 16]);
    for line in image.as_raw().chunks_exact(row).rev() {
        for pixel in line.as_chunks::<4>().0 {
            dib.extend_from_slice(&[pixel[2], pixel[1], pixel[0], 0xFF]);
        }
    }
    dib
}

/// Shared, cross-thread record of one paste transaction.
#[derive(Debug, Default)]
pub(crate) struct TxState {
    /// When the paste chord was injected. Only receipts *after* this count as
    /// evidence the target read the transcript — earlier reads are eager third
    /// parties reacting to the clipboard change itself.
    pub injected_at: Option<Instant>,
    /// When the chord finished sending, successfully or not. The restore
    /// timeout runs from here, so a stall before or during the chord cannot
    /// use it up and restore before the target reads.
    pub sent_at: Option<Instant>,
    /// Set only after every key event succeeded. A read during injection is
    /// insufficient to allow auto-submit while the chord can still fail.
    pub injection_succeeded: bool,
    /// The chord could not be sent; short-circuit the wait.
    pub injection_failed: bool,
    /// Requests that successfully received the promised data.
    pub receipts: Vec<Instant>,
    /// Someone else took clipboard ownership (user copied elsewhere, ...).
    pub ownership_lost: bool,
    /// The original formats are back and no delayed read can still arrive.
    pub restored: bool,
    /// A newer paste transaction settled this one early (see flush logic in
    /// the platform modules).
    pub cancelled: bool,
    /// First post-injection receipt has been logged.
    pub logged_receipt: bool,
    /// Set for a watched paste: how long the target may take to read it.
    pub read_wait: Option<Duration>,
    /// How long to keep text available once requested.
    restore_delay: Option<Duration>,
    /// After the read deadline passes, even a late read during restoration
    /// must not be followed by auto-submit.
    pub read_reported: Option<bool>,
    read_sender: Option<tokio::sync::oneshot::Sender<bool>>,
}

impl TxState {
    pub fn new() -> Self {
        Self::default()
    }

    fn watch_read(
        &mut self,
        wait: Duration,
        restore_delay: Duration,
        auto_submit: bool,
    ) -> ReadReceipt {
        let (sender, receipt) = tokio::sync::oneshot::channel();
        self.read_wait = Some(wait);
        // Settlement also presses Enter. Never hold that key back for
        // seconds while the user can already be writing the next message.
        self.restore_delay = Some(if auto_submit {
            QUIET_PERIOD
        } else {
            restore_delay
        });
        self.read_sender = Some(sender);
        receipt
    }

    /// Success can be reported immediately. On a miss, restore the previous
    /// clipboard before the Copy button becomes available.
    fn report_read(&mut self, now: Instant) {
        if let Some(read) = read_report(self, now) {
            self.read_reported = Some(read);
            if read {
                self.finish_read();
            }
        }
    }

    fn finish_read(&mut self) {
        if let (Some(sender), Some(_)) = (self.read_sender.take(), self.read_reported) {
            // A late reader can still get the text while we reacquire the
            // clipboard. Do not offer a second paste if that happened.
            let _ = sender.send(self.injection_succeeded && !self.receipts.is_empty());
        }
    }

    /// Records a read receipt, logging the first one that counts as evidence.
    pub fn record_receipt(&mut self, at: Instant) {
        self.receipts.push(at);
        if !self.logged_receipt {
            if let Some(injected) = self.injected_at {
                if at >= injected {
                    self.logged_receipt = true;
                    log::info!(
                        "[reliable-paste] clipboard read {}ms after chord",
                        at.duration_since(injected).as_millis()
                    );
                }
            }
        }
    }

    pub fn last_receipt_after_injection(&self) -> Option<Instant> {
        let injected = self.injected_at?;
        self.receipts.iter().copied().rev().find(|t| *t >= injected)
    }

    #[cfg(any(target_os = "macos", test))]
    pub fn any_receipt_after_injection(&self) -> bool {
        self.last_receipt_after_injection().is_some()
    }

    /// A pre-rendered promise can suppress a duplicate recovery prompt,
    /// but cannot authorize Enter or replacing the user's clipboard.
    pub fn confirmed_delivery(&self) -> bool {
        let (Some(injected), Some(sent)) = (self.injected_at, self.sent_at) else {
            return false;
        };
        self.injection_succeeded
            && self.read_reported != Some(false)
            && self
                .receipts
                .iter()
                .any(|&at| at >= injected && self.read_wait.is_none_or(|wait| at <= sent + wait))
    }
}

/// A failed write isn't a read. Keep the request time so a slow, eager
/// reader can't turn into evidence for Enter while we render its data.
fn deliver(state: &Mutex<TxState>, write: impl FnOnce() -> bool) {
    let requested = Instant::now();
    if write() {
        if let Ok(mut state) = state.lock() {
            state.record_receipt(requested);
        }
    }
}

/// Pure decision for a watched paste: report it read (`true`), unread
/// (`false`), or not yet. Call before a finishing transaction is marked
/// cancelled: `cancelled` here means a newer paste replaced this one.
fn read_report(state: &TxState, now: Instant) -> Option<bool> {
    let wait = state.read_wait?;
    if state.read_reported.is_some() || state.cancelled || !state.injection_succeeded {
        return None;
    }
    // The OS may render a promised format only once. If a clipboard manager
    // requested it before Paste, the editor can read it without another
    // message. Suppress a speculative failure, but never infer Enter is safe.
    if !state.receipts.is_empty() {
        return Some(true);
    }
    let sent = state.sent_at?;
    // Once another program owns the clipboard, the target cannot read ours.
    (state.ownership_lost || now.duration_since(sent) >= wait).then_some(false)
}

/// True after a confirmed image read. An unread image stops the sequence,
/// since a timeout cannot prove an injected shortcut was discarded.
pub(crate) fn step_result(
    state: &TxState,
    now: Instant,
    wait: Duration,
) -> Option<Result<bool, &'static str>> {
    let sent = state.sent_at?;
    if state.injection_failed {
        return Some(Err("The paste keys could not be sent"));
    }
    let settled = state.ownership_lost || state.cancelled;
    if let Some(last) = state.last_receipt_after_injection() {
        // Some programs read one paste several times. Replacing it between
        // two reads would hand them the next one early.
        return (settled || now.duration_since(last) >= QUIET_PERIOD).then_some(Ok(true));
    }
    if settled {
        return Some(Err("The clipboard changed before the app read it"));
    }
    if now.duration_since(sent) < wait {
        return None;
    }
    // An eager reader can consume the only render notification. We cannot
    // tell whether the editor then used the image, so neither advance nor
    // replay the original copy, which could paste the same image twice.
    if !state.receipts.is_empty() {
        return Some(Err("Could not confirm the screenshot was pasted"));
    }
    Some(Ok(false))
}

/// Only a disabled image paste, before any shortcut went out, can fall
/// back to a manual paste of the original formats.
pub(crate) fn confirm_unread_after_flush(
    state: &Mutex<TxState>,
    flush: impl FnOnce(),
) -> Result<(), String> {
    flush();
    let state = state.lock().map_err(|_| "The paste stopped unexpectedly")?;
    // If Paste was disabled for an image, no keys were attempted. Even
    // an eager clipboard read cannot mean we pasted it. A partially sent
    // chord is never safe to repeat.
    let no_keys = state.injected_at.is_none() && state.injection_failed && state.sent_at.is_some();
    if !state.restored || !no_keys {
        return Err("Cannot safely replay the original copy".into());
    }
    Ok(())
}

/// Blocks until `step_result` decides. Call off the main thread: macOS
/// records the receipts there.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) fn wait_for_step(state: &Mutex<TxState>) -> Result<bool, String> {
    loop {
        let result = match state.lock() {
            Ok(state) => step_result(&state, Instant::now(), IMAGE_READ_WAIT),
            Err(_) => Some(Err("The paste stopped unexpectedly")),
        };
        if let Some(result) = result {
            return result.map_err(str::to_string);
        }
        std::thread::sleep(Duration::from_millis(15));
    }
}

/// The clipboard was published, so a failed chord must reach copy fallback
/// instead of retrying through legacy paste and potentially inserting twice.
pub(crate) struct PublishedPaste {
    pub injection_result: Result<(), String>,
    pub receipt: Option<ReadReceipt>,
}

/// Keep failure reporting and auto-submit eligibility identical on both platforms.
fn inject_published_paste(
    state: &Mutex<TxState>,
    check: impl FnOnce() -> Result<(), String>,
    send: impl FnOnce() -> Result<(), String>,
) -> PublishedPaste {
    // Clipboard preparation can be slow. Recheck after publication and
    // exclude eager reads during the check from the injection interval.
    let mut injection_result = check().and_then(|()| {
        state.lock().unwrap().injected_at = Some(Instant::now());
        send()
    });
    {
        let mut state = state.lock().unwrap();
        if state.injection_failed && injection_result.is_ok() {
            // The worker can fail while the chord is in flight.
            injection_result = Err("The paste worker stopped unexpectedly".into());
        }
        state.sent_at = Some(Instant::now());
        state.injection_failed = injection_result.is_err();
        state.injection_succeeded = injection_result.is_ok();
    }
    if let Err(error) = &injection_result {
        log::error!("[reliable-paste] failed to send paste chord: {error}");
    } else {
        log::info!("[reliable-paste] paste chord sent");
    }
    PublishedPaste {
        injection_result,
        receipt: None,
    }
}

pub(crate) enum WaitDecision {
    KeepWaiting,
    /// Stop waiting; settle the transaction (auto-submit + guarded restore).
    Finish,
}

/// Pure decision: given the current transaction state, keep waiting for the
/// target to read, or finish now. Both platform event loops call this.
pub(crate) fn evaluate(state: &TxState, now: Instant) -> WaitDecision {
    if state.ownership_lost || state.cancelled {
        return WaitDecision::Finish;
    }
    // Restoring before the chord is sent would hand the target the old
    // clipboard. Every publish is followed by a chord, so this wait ends.
    let Some(sent) = state.sent_at else {
        return WaitDecision::KeepWaiting;
    };
    if state.injection_failed && state.injected_at.is_none() {
        // Focus changed before any keys went out. Restore immediately.
        return WaitDecision::Finish;
    }
    if let Some(last) = state.last_receipt_after_injection() {
        if now.duration_since(last) >= state.restore_delay.unwrap_or(QUIET_PERIOD) {
            return WaitDecision::Finish;
        }
    }
    let deadline = if state.injection_failed {
        FAILED_INJECTION_TIMEOUT
    } else {
        RESTORE_TIMEOUT
    };
    if now.duration_since(sent) >= deadline {
        return WaitDecision::Finish;
    }
    WaitDecision::KeepWaiting
}

/// Attempts the receipt-sequenced paste. Returns `Err` before anything has
/// been published when the platform transaction cannot start, in which case
/// the caller should fall back to the legacy paste path. On `Ok`, restoration
/// is handled here and the caller must never attempt a second paste.
#[cfg(any(target_os = "macos", target_os = "windows"))]
#[allow(clippy::too_many_arguments)]
pub(crate) fn try_reliable_paste(
    text: &str,
    app_handle: &tauri::AppHandle,
    paste_method: &crate::settings::PasteMethod,
    enigo: &mut enigo::Enigo,
    auto_submit: bool,
    generation: u64,
    auto_submit_key: crate::settings::AutoSubmitKey,
    clipboard_handling: crate::settings::ClipboardHandling,
    target: &crate::insertion::FocusedInsertionSnapshot,
) -> Result<PublishedPaste, String> {
    let (paste, state) = platform::run(
        Payload::Text(text.to_string()),
        app_handle,
        paste_method,
        enigo,
        auto_submit.then_some(generation),
        auto_submit_key,
        clipboard_handling,
        &target.target_identifier,
        || crate::clipboard::check_paste_target(app_handle, target, generation),
    )?;
    if paste.injection_result.is_err() {
        // An immediate error opens recovery without waiting for a receipt.
        flush(app_handle, enigo, Some(&state));
    }
    Ok(paste)
}

/// Pastes one screenshot of a Draw paste the same way, and never sends. The
/// state is for `wait_for_step`: the next paste must wait for this one to be
/// read. The screenshot does not stay on the clipboard.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) fn paste_image(
    image: Image,
    app_handle: &tauri::AppHandle,
    paste_method: &crate::settings::PasteMethod,
    enigo: &mut enigo::Enigo,
    target: &FocusedTextTargetIdentifier,
    check: impl FnOnce() -> Result<(), String>,
) -> Result<(PublishedPaste, std::sync::Arc<Mutex<TxState>>), String> {
    let (paste, state) = platform::run(
        Payload::Image(image),
        app_handle,
        paste_method,
        enigo,
        None,
        crate::settings::AutoSubmitKey::Enter,
        crate::settings::ClipboardHandling::DontModify,
        target,
        check,
    )?;
    if paste.injection_result.is_err() {
        flush(app_handle, enigo, Some(&state));
    }
    Ok((paste, state))
}

/// Restore before continuing. A completed step may only settle its own
/// transaction. A new paste settles any predecessor. Call on the main
/// thread on macOS.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) fn flush(
    app_handle: &tauri::AppHandle,
    enigo: &mut enigo::Enigo,
    expected: Option<&std::sync::Arc<Mutex<TxState>>>,
) {
    #[cfg(target_os = "macos")]
    platform::flush_pending(app_handle, enigo, expected);
    #[cfg(target_os = "windows")]
    {
        let _ = (app_handle, enigo);
        platform::flush_pending(expected);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state_after_chord(chord_ago: Duration) -> TxState {
        let mut s = TxState::new();
        s.injected_at = Some(Instant::now() - chord_ago);
        s.sent_at = s.injected_at;
        s
    }

    #[test]
    fn keeps_waiting_without_receipt_within_timeout() {
        let s = state_after_chord(Duration::from_millis(100));
        assert!(matches!(
            evaluate(&s, Instant::now()),
            WaitDecision::KeepWaiting
        ));
    }

    #[test]
    fn timeout_starts_once_the_chord_is_sent() {
        // The app stalled past the timeout before or during the chord:
        // restoring now would beat the target's read and paste the old clipboard.
        let mut s = TxState::new();
        let after_stall = Instant::now() + RESTORE_TIMEOUT * 2;
        assert!(matches!(
            evaluate(&s, after_stall),
            WaitDecision::KeepWaiting
        ));
        s.injected_at = Some(Instant::now());
        s.sent_at = Some(after_stall);
        assert!(matches!(
            evaluate(&s, after_stall),
            WaitDecision::KeepWaiting
        ));
    }

    #[test]
    fn finishes_after_quiet_period_once_read() {
        let mut s = state_after_chord(Duration::from_millis(250));
        s.receipts.push(Instant::now() - QUIET_PERIOD);
        assert!(matches!(evaluate(&s, Instant::now()), WaitDecision::Finish));
    }

    #[test]
    fn waits_through_quiet_period_after_recent_read() {
        let mut s = state_after_chord(Duration::from_millis(100));
        s.receipts.push(Instant::now() - Duration::from_millis(50));
        assert!(matches!(
            evaluate(&s, Instant::now()),
            WaitDecision::KeepWaiting
        ));
    }

    #[test]
    fn pre_injection_receipt_does_not_count() {
        let mut s = state_after_chord(Duration::from_millis(100));
        s.receipts.push(Instant::now() - Duration::from_millis(200));
        assert!(!s.any_receipt_after_injection());
        assert!(matches!(
            evaluate(&s, Instant::now()),
            WaitDecision::KeepWaiting
        ));
    }

    #[test]
    fn finishes_on_timeout_without_receipt() {
        let s = state_after_chord(RESTORE_TIMEOUT);
        assert!(matches!(evaluate(&s, Instant::now()), WaitDecision::Finish));
    }

    #[test]
    fn failed_injection_uses_short_timeout() {
        let mut s = state_after_chord(FAILED_INJECTION_TIMEOUT);
        s.injection_failed = true;
        assert!(matches!(evaluate(&s, Instant::now()), WaitDecision::Finish));
    }

    #[test]
    fn ownership_loss_finishes_immediately() {
        let mut s = TxState::new();
        s.ownership_lost = true;
        assert!(matches!(evaluate(&s, Instant::now()), WaitDecision::Finish));
    }

    #[test]
    fn changed_focus_after_publication_restores_without_sending_keys() {
        let state = Mutex::new(TxState::new());
        let paste = inject_published_paste(
            &state,
            || {
                // A clipboard manager can read while we recheck the field.
                deliver(&state, || true);
                Err("focus changed".into())
            },
            || panic!("sent paste after focus changed"),
        );
        assert_eq!(paste.injection_result, Err("focus changed".into()));
        let state = state.lock().unwrap();
        assert!(state.injected_at.is_none());
        assert!(!state.confirmed_delivery());
        let now = Instant::now();
        assert!(matches!(evaluate(&state, now), WaitDecision::Finish));
        assert!(matches!(
            step_result(&state, now, IMAGE_READ_WAIT),
            Some(Err(_))
        ));
    }

    #[test]
    fn published_paste_reports_injection_failure_and_never_submits() {
        let state = Mutex::new(TxState::new());
        let paste = inject_published_paste(
            &state,
            || Ok(()),
            || {
                // A clipboard manager can read even though the paste chord fails.
                let mut state = state.lock().unwrap();
                state.record_receipt(Instant::now());
                assert!(!state.confirmed_delivery());
                Err("paste key could not be sent".into())
            },
        );

        assert_eq!(
            paste.injection_result,
            Err("paste key could not be sent".into())
        );
        let state = state.lock().unwrap();
        assert!(state.injection_failed);
        assert!(!state.injection_succeeded);
        assert!(state.any_receipt_after_injection());
        assert!(!state.confirmed_delivery());
        assert!(matches!(
            evaluate(&state, state.sent_at.unwrap() + FAILED_INJECTION_TIMEOUT),
            WaitDecision::Finish
        ));
    }

    fn watched_after_chord(chord_ago: Duration, wait: Duration) -> TxState {
        let mut s = state_after_chord(chord_ago);
        s.injection_succeeded = true;
        s.read_wait = Some(wait);
        s
    }

    #[test]
    fn reports_one_result_to_the_caller_for_each_text_paste() {
        for read in [true, false] {
            let mut state = TxState::new();
            let mut receipt = state.watch_read(READ_WAIT, TEXT_RESTORE_DELAY, false);
            let state = Mutex::new(state);
            let result = inject_published_paste(&state, || Ok(()), || Ok(()));
            assert!(result.injection_result.is_ok());
            let mut state = state.lock().unwrap();
            let sent = state.sent_at.unwrap();
            state.report_read(sent);
            assert!(receipt.try_recv().is_err());
            if read {
                state.record_receipt(sent);
                state.report_read(sent);
            }
            state.report_read(sent + READ_WAIT);
            if !read {
                assert!(receipt.try_recv().is_err());
                assert!(matches!(
                    evaluate(&state, sent + READ_WAIT),
                    WaitDecision::KeepWaiting
                ));
                assert!(matches!(
                    evaluate(&state, sent + RESTORE_TIMEOUT),
                    WaitDecision::Finish
                ));
                state.finish_read();
            }
            assert_eq!(receipt.try_recv(), Ok(read));
            assert!(state.read_sender.is_none());
            assert_eq!(state.confirmed_delivery(), read);
        }
    }

    #[test]
    fn a_slow_editor_still_gets_the_transcript_after_the_submit_deadline() {
        for timer_ran in [false, true] {
            let mut state = state_after_chord(Duration::ZERO);
            let sent = state.sent_at.unwrap();
            state.injection_succeeded = true;
            let mut receipt = state.watch_read(READ_WAIT, TEXT_RESTORE_DELAY, true);
            if timer_ran {
                state.report_read(sent + READ_WAIT);
            }
            let late = sent + Duration::from_millis(1200);
            assert!(matches!(evaluate(&state, late), WaitDecision::KeepWaiting));
            state.record_receipt(late);
            state.report_read(late);
            assert!(!state.confirmed_delivery());
            assert!(matches!(
                evaluate(&state, late + QUIET_PERIOD),
                WaitDecision::Finish
            ));
            state.finish_read();
            assert_eq!(receipt.try_recv(), Ok(true));
        }
    }

    #[test]
    fn a_read_during_restore_suppresses_recovery_but_never_sends() {
        let mut state = state_after_chord(READ_WAIT);
        state.injection_succeeded = true;
        let mut receipt = state.watch_read(READ_WAIT, TEXT_RESTORE_DELAY, true);
        state.report_read(Instant::now());
        assert_eq!(state.read_reported, Some(false));
        assert!(receipt.try_recv().is_err());
        state.record_receipt(Instant::now());
        state.finish_read();
        assert_eq!(receipt.try_recv(), Ok(true));
        assert!(!state.confirmed_delivery());
    }

    #[test]
    fn a_text_read_confirms_immediately_but_leaves_time_for_a_second_read() {
        for early in [false, true] {
            let mut state = state_after_chord(Duration::ZERO);
            let mut receipt = state.watch_read(READ_WAIT, TEXT_RESTORE_DELAY, false);
            state.injection_succeeded = true;
            let sent = state.sent_at.unwrap();
            let read = if early {
                sent - Duration::from_millis(50)
            } else {
                sent + Duration::from_millis(50)
            };
            state.record_receipt(read);
            let available = sent.max(read);
            state.report_read(available);
            assert_eq!(receipt.try_recv(), Ok(true));
            assert_eq!(state.confirmed_delivery(), !early);
            assert!(matches!(
                evaluate(&state, available + QUIET_PERIOD),
                WaitDecision::KeepWaiting
            ));
            let quiet = evaluate(&state, available + TEXT_RESTORE_DELAY);
            if early {
                assert!(matches!(quiet, WaitDecision::KeepWaiting));
                assert!(matches!(
                    evaluate(&state, sent + RESTORE_TIMEOUT),
                    WaitDecision::Finish
                ));
            } else {
                assert!(matches!(quiet, WaitDecision::Finish));
            }
        }
    }

    #[test]
    fn failed_delivery_cannot_confirm_a_paste_advance_a_step_or_submit() {
        let state = Mutex::new(watched_after_chord(Duration::ZERO, READ_WAIT));
        deliver(&state, || false);
        {
            let st = state.lock().unwrap();
            let deadline = st.sent_at.unwrap() + IMAGE_READ_WAIT;
            assert!(!st.confirmed_delivery());
            assert_eq!(read_report(&st, deadline), Some(false));
            assert_eq!(step_result(&st, deadline, IMAGE_READ_WAIT), Some(Ok(false)));
        }
        deliver(&state, || true);
        let st = state.lock().unwrap();
        let now = Instant::now() + QUIET_PERIOD;
        assert!(st.confirmed_delivery());
        assert_eq!(read_report(&st, now), Some(true));
        assert_eq!(step_result(&st, now, IMAGE_READ_WAIT), Some(Ok(true)));
    }

    #[test]
    fn unwatched_paste_never_reports() {
        let mut s = state_after_chord(SLOW_READ_WAIT * 2);
        s.injection_succeeded = true;
        assert_eq!(read_report(&s, Instant::now()), None);
    }

    #[test]
    fn watched_paste_reports_a_read_after_the_chord() {
        let mut s = watched_after_chord(Duration::from_millis(100), READ_WAIT);
        assert_eq!(read_report(&s, Instant::now()), None);
        s.receipts.push(Instant::now());
        assert_eq!(read_report(&s, Instant::now()), Some(true));
    }

    #[test]
    fn pre_rendered_text_suppresses_false_fallback_without_allowing_enter() {
        let mut s = watched_after_chord(READ_WAIT, READ_WAIT);
        s.receipts
            .push(s.injected_at.unwrap() - Duration::from_millis(1));
        assert_eq!(read_report(&s, Instant::now()), Some(true));
        assert!(!s.confirmed_delivery());
    }

    #[test]
    fn watched_paste_reports_unread_only_after_its_wait() {
        let s = watched_after_chord(Duration::ZERO, SLOW_READ_WAIT);
        let sent = s.sent_at.unwrap();
        assert_eq!(read_report(&s, sent + READ_WAIT), None);
        assert_eq!(read_report(&s, sent + SLOW_READ_WAIT), Some(false));
        // The recovery decision comes before the overall backstop.
        assert!(SLOW_READ_WAIT < RESTORE_TIMEOUT);
    }

    #[test]
    fn watched_paste_reports_once() {
        let mut s = watched_after_chord(READ_WAIT, READ_WAIT);
        s.read_reported = read_report(&s, Instant::now());
        assert_eq!(s.read_reported, Some(false));
        s.receipts.push(Instant::now());
        assert_eq!(read_report(&s, Instant::now()), None);
    }

    #[test]
    fn late_read_after_unread_report_never_submits() {
        let mut s = watched_after_chord(READ_WAIT, READ_WAIT);
        s.read_reported = read_report(&s, Instant::now());
        s.receipts.push(Instant::now());
        assert!(!s.confirmed_delivery());
    }

    #[test]
    fn failed_or_replaced_watched_paste_never_reports() {
        // A failed chord returns its error, which shows the modal already.
        let mut failed = watched_after_chord(SLOW_READ_WAIT, READ_WAIT);
        failed.injection_succeeded = false;
        failed.injection_failed = true;
        assert_eq!(read_report(&failed, Instant::now()), None);
        // A newer paste or dictation replaced it: no stale modal.
        let mut replaced = watched_after_chord(SLOW_READ_WAIT, READ_WAIT);
        replaced.cancelled = true;
        assert_eq!(read_report(&replaced, Instant::now()), None);
        // Still sending the chord: too early to say.
        let mut sending = watched_after_chord(SLOW_READ_WAIT, READ_WAIT);
        sending.injection_succeeded = false;
        assert_eq!(read_report(&sending, Instant::now()), None);
    }

    #[test]
    fn watched_paste_is_unread_once_another_program_owns_the_clipboard() {
        let mut s = watched_after_chord(Duration::ZERO, SLOW_READ_WAIT);
        s.ownership_lost = true;
        assert_eq!(read_report(&s, s.sent_at.unwrap()), Some(false));
    }

    #[test]
    fn step_waits_for_reads_to_go_quiet_before_the_next_paste() {
        let mut s = state_after_chord(Duration::from_millis(100));
        let now = Instant::now();
        assert_eq!(step_result(&s, now, IMAGE_READ_WAIT), None);
        s.receipts.push(now);
        assert_eq!(step_result(&s, now, IMAGE_READ_WAIT), None);
        assert_eq!(
            step_result(&s, now + QUIET_PERIOD, IMAGE_READ_WAIT),
            Some(Ok(true))
        );
    }

    #[test]
    fn unread_image_waits_for_the_restore_backstop() {
        let s = state_after_chord(Duration::ZERO);
        let sent = s.sent_at.unwrap();
        assert_eq!(
            step_result(&s, sent + Duration::from_secs(3), IMAGE_READ_WAIT),
            None
        );
        assert_eq!(
            step_result(
                &s,
                sent + RESTORE_TIMEOUT - Duration::from_millis(1),
                IMAGE_READ_WAIT
            ),
            None
        );
        assert!(matches!(
            step_result(&s, sent + RESTORE_TIMEOUT, IMAGE_READ_WAIT),
            Some(Ok(false))
        ));
    }

    #[test]
    fn step_waits_for_the_chord_and_fails_with_it() {
        let mut s = TxState::new();
        let late = Instant::now() + IMAGE_READ_WAIT * 2;
        assert_eq!(step_result(&s, late, IMAGE_READ_WAIT), None);
        s.injected_at = Some(Instant::now());
        s.sent_at = s.injected_at;
        s.injection_failed = true;
        // A clipboard manager's read does not make a failed chord a paste.
        s.receipts.push(Instant::now());
        assert!(matches!(
            step_result(&s, Instant::now(), IMAGE_READ_WAIT),
            Some(Err(_))
        ));
    }

    #[test]
    fn step_fails_when_the_clipboard_changes_before_the_read() {
        let mut s = state_after_chord(Duration::from_millis(50));
        s.ownership_lost = true;
        assert!(matches!(
            step_result(&s, Instant::now(), IMAGE_READ_WAIT),
            Some(Err(_))
        ));
        // A copy made after the read cannot undo the paste.
        s.receipts.push(Instant::now());
        assert_eq!(
            step_result(&s, Instant::now(), IMAGE_READ_WAIT),
            Some(Ok(true))
        );
    }

    #[test]
    fn manual_terminal_paste_can_use_the_restored_copy_only_before_any_keys_were_attempted() {
        let state = Mutex::new(TxState::new());
        let paste = inject_published_paste(
            &state,
            || {
                deliver(&state, || true);
                Err("Paste is disabled for an image".into())
            },
            || panic!("sent keys to a disabled command"),
        );
        assert!(paste.injection_result.is_err());
        assert!(confirm_unread_after_flush(&state, || {}).is_err());
        assert!(
            confirm_unread_after_flush(&state, || state.lock().unwrap().restored = true).is_ok()
        );
        let failed = Mutex::new(TxState::new());
        let _ = inject_published_paste(&failed, || Ok(()), || Err("partial chord".into()));
        assert!(
            confirm_unread_after_flush(&failed, || failed.lock().unwrap().restored = true).is_err()
        );
    }

    #[test]
    fn an_injected_image_is_never_replayed_even_after_restoration() {
        for (restored, late_read) in [(true, false), (true, true), (false, false)] {
            let s = watched_after_chord(IMAGE_READ_WAIT, IMAGE_READ_WAIT);
            assert_eq!(
                step_result(&s, Instant::now(), IMAGE_READ_WAIT),
                Some(Ok(false))
            );
            let state = Mutex::new(s);
            let result = confirm_unread_after_flush(&state, || {
                if late_read {
                    deliver(&state, || true);
                }
                state.lock().unwrap().restored = restored;
            });
            assert!(result.is_err());
        }
    }

    #[test]
    fn an_early_image_read_cannot_authorize_advancement_or_replay() {
        let mut s = watched_after_chord(Duration::ZERO, IMAGE_READ_WAIT);
        let sent = s.sent_at.unwrap();
        s.record_receipt(sent - Duration::from_millis(1));
        assert_eq!(step_result(&s, sent + QUIET_PERIOD, IMAGE_READ_WAIT), None);
        assert!(matches!(
            step_result(&s, sent + IMAGE_READ_WAIT, IMAGE_READ_WAIT),
            Some(Err(_))
        ));
        assert!(!s.confirmed_delivery());
    }

    #[test]
    fn an_early_image_read_does_not_hide_a_later_successful_delivery() {
        let mut s = watched_after_chord(Duration::ZERO, IMAGE_READ_WAIT);
        let sent = s.sent_at.unwrap();
        s.record_receipt(sent - Duration::from_millis(1));
        let read = sent + Duration::from_millis(10);
        s.record_receipt(read);
        assert_eq!(step_result(&s, read, IMAGE_READ_WAIT), None);
        assert_eq!(
            step_result(&s, read + QUIET_PERIOD, IMAGE_READ_WAIT),
            Some(Ok(true))
        );
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    fn screenshot() -> image::RgbaImage {
        // Two columns, three rows, every pixel different and partly clear.
        image::RgbaImage::from_fn(2, 3, |x, y| {
            let n = (y * 2 + x) as u8 * 10;
            image::Rgba([n + 1, n + 2, n + 3, 128])
        })
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn screenshot_is_promised_as_the_same_picture() {
        let png = encode_png(&screenshot(), 'A').unwrap();
        let image = Image::from_png(png.clone()).unwrap();
        assert_eq!(image.png, png);
        let decoded = image::load_from_memory(&image.png).unwrap().to_rgba8();
        assert_eq!(decoded, screenshot());
        #[cfg(target_os = "windows")]
        assert_eq!(image.dib, dib(&screenshot()));
        assert!(encode_png(&image::RgbaImage::new(0, 3), 'A').is_err());
        assert!(encode_png(&image::RgbaImage::new(2, 0), 'A').is_err());
        assert!(Image::from_png(b"not a picture".to_vec()).is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn kept_screenshot_drops_only_unused_opacity() {
        let mut picture = image::RgbaImage::from_fn(64, 48, |x, y| {
            image::Rgba([(x * 4) as u8, (y * 5) as u8, (x ^ y) as u8, 255])
        });
        let color = |png: &[u8]| {
            let reader = png::Decoder::new(std::io::Cursor::new(png));
            reader.read_info().unwrap().info().color_type
        };
        let opaque = encode_png(&picture, 'C').unwrap();
        assert_eq!(color(&opaque), png::ColorType::Rgb);
        let decoded = image::load_from_memory(&opaque).unwrap().into_rgba8();
        assert_eq!(decoded, picture);
        // One see-through pixel, the last, is enough to keep opacity.
        picture[(63, 47)][3] = 254;
        let clear = encode_png(&picture, 'C').unwrap();
        assert_eq!(color(&clear), png::ColorType::Rgba);
        let decoded = image::load_from_memory(&clear).unwrap().into_rgba8();
        assert_eq!(decoded, picture);
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn bitmap_is_a_bottom_up_opaque_bgr_dib() {
        let dib = dib(&screenshot());
        assert_eq!(dib.len(), 40 + 2 * 3 * 4);
        let field = |at: usize| u32::from_le_bytes(dib[at..at + 4].try_into().unwrap());
        assert_eq!(field(0), 40); // header size
        assert_eq!(field(4), 2); // width
        assert_eq!(field(8), 3); // height, positive: bottom row first
        assert_eq!(&dib[12..16], &[1, 0, 32, 0]); // one plane, 32 bits
        assert_eq!(field(16), 0); // BI_RGB
        assert_eq!(field(20), 24); // pixel bytes

        // The first stored pixel is the bottom-left one (x 0, y 2).
        assert_eq!(&dib[40..44], &[43, 42, 41, 0xFF]);
        // The last stored pixel is the top-right one (x 1, y 0).
        assert_eq!(&dib[60..64], &[13, 12, 11, 0xFF]);
    }

    #[test]
    fn slow_readers_get_the_longer_wait() {
        for file in [
            "WINWORD.EXE",
            "OUTLOOK.EXE",
            "olk.exe",
            "WhatsApp.Root.exe",
            "WhatsApp.exe",
            "mstsc.exe",
            "msrdc.exe",
        ] {
            assert_eq!(text_timing_for(Some(file)).0, SLOW_READ_WAIT, "{file}");
        }
        for file in [
            Some("EXCEL.EXE"),
            Some("notepad.exe"),
            Some("winword2.exe"),
            None,
        ] {
            assert_eq!(
                text_timing_for(file),
                (READ_WAIT, TEXT_RESTORE_DELAY),
                "{file:?}"
            );
        }
        assert_eq!(
            text_timing_for(Some("WINWORD.EXE")).1,
            Duration::from_secs(3)
        );
        assert_eq!(text_timing_for(Some("mstsc.exe")).1, Duration::from_secs(5));
    }

    #[test]
    fn published_paste_requires_a_post_injection_read_to_submit() {
        let state = Mutex::new(TxState::new());
        state.lock().unwrap().record_receipt(Instant::now());
        let paste = inject_published_paste(&state, || Ok(()), || Ok(()));

        assert!(paste.injection_result.is_ok());
        let mut state = state.lock().unwrap();
        assert!(!state.injection_failed);
        assert!(!state.confirmed_delivery());
        state.record_receipt(Instant::now());
        assert!(state.confirmed_delivery());
    }
}
