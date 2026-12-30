//! What the window in front shows, for Context Awareness. It is read once,
//! when a dictation starts, for spelling hints and a short conversation
//! excerpt. The focused field must match the dictation's own snapshot.
//!
//! Two reads:
//! - Accessibility text, fast: what the focused field holds and what the
//!   window shows. Live recognition takes an early snapshot and final
//!   recognition gets any more that arrived during recording.
//! - Screen text, when asked for: a picture of that one window, read with
//!   the system's own text recognition, in memory. It arrives later, while
//!   the user speaks. In `OcrOnly` mode, neither the picture nor its pixels
//!   leave this module; only filtered lines of text do. In `OcrAndImage`
//!   mode (`GPT-Realtime-2.1` with Screenshot recognition on), an in-memory
//!   PNG is also returned only after a completed accessibility scan finds no
//!   password fields and neither the window text nor the OCR text contains
//!   detected secrets.
//!
//! Nothing is read from TalkMate, a password field, a banking, payment or
//! password app or website, or a line that is mostly numbers or an address.
//! No picture is taken if a password field was detected, on a website
//! whose name is unknown, or a window that is no longer in front.

#![cfg_attr(not(any(target_os = "macos", target_os = "windows")), allow(dead_code))]

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use super::FocusedTextTargetIdentifier;
use talkmate_core::recognition::RecognitionTerm;
use talkmate_core::styling::Destination;
use talkmate_core::vocabulary::screen::{context_terms, conversation_excerpt};

/// Live recognition gets a head start without waiting for a slow window.
const START_WAIT: Duration = Duration::from_millis(150);
/// The accessibility reader can keep working while the user speaks.
const READ_BUDGET: Duration = Duration::from_millis(500);
/// How long the screen text may take, from the moment the read starts. Text
/// that comes later is dropped.
const PICTURE_PATIENCE: Duration = Duration::from_secs(5);
/// As much text as is read, in bytes: the terms of a longer page are the
/// first it shows.
const TEXT_LIMIT: usize = 20_000;
/// As much of that as the interface's labels may take.
const LABEL_LIMIT: usize = 4_000;

/// An app that answered late is still being read: it is not asked again.
static READING: AtomicBool = AtomicBool::new(false);
/// A picture is still being read: the next dictation takes none.
static PICTURING: AtomicBool = AtomicBool::new(false);

/// The text of the window in front, while it is read.
pub struct WindowText {
    shown: Shown,
    done: mpsc::Receiver<()>,
    until: Instant,
    picture: Option<(mpsc::Sender<Permission>, OcrRead)>,
}

/// The screen text of the window in front, while it is read.
struct OcrRead(Arc<PictureSlot>);

struct Permission {
    target: FocusedTextTargetIdentifier,
    draft: String,
    allow_image: bool,
}

/// Kept with the recording until release or cancellation.
pub struct PendingRead {
    accessibility: Option<Shown>,
    ocr: Option<OcrRead>,
}

impl PendingRead {
    /// Return the complete window only if more lines arrived. Never wait
    /// for either reader after release.
    pub fn try_text(&self, target: &FocusedTextTargetIdentifier) -> Option<String> {
        let lines = self.accessibility.as_ref()?.0.try_lock().ok()?;
        (lines.changed && lines.target.as_ref() == Some(target)).then(|| lines.text())
    }

    pub fn try_ocr(self) -> Option<Recognized> {
        self.ocr?.try_take()
    }
}

#[derive(Default)]
struct PictureSlot {
    result: Mutex<Option<Recognized>>,
    dropped: AtomicBool,
}

/// Whether a picture of the active window should be taken, and what to keep
/// from it:
/// - `None`: accessibility text only.
/// - `OcrOnly`: local OS text recognition only; pixels never leave this module.
/// - `OcrAndImage`: local OS OCR (mandatory so pixels are scanned for secrets)
///   plus an in-memory PNG for an opt-in visual speech model (`GPT-Realtime-2.1`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PictureMode {
    None,
    OcrOnly,
    OcrAndImage,
}

impl PictureMode {
    pub fn needs_picture(self) -> bool {
        self != Self::None
    }

    pub fn needs_image(self) -> bool {
        matches!(self, Self::OcrAndImage)
    }
}

/// Starts reading the window in front. `mode` decides whether a picture of
/// that one window is taken for local text recognition and/or in-memory PNG
/// visual context. None when nothing may be read, or while an earlier read
/// still waits for its app.
pub fn start(mode: PictureMode) -> Option<WindowText> {
    let foreground = platform::foreground()?;
    start_with(mode, move |job| platform::read(foreground, job))
}

/// Whether nothing may be read where `destination` is: a banking, payment,
/// tax or password app or website. Also for the text around the cursor.
fn sensitive_destination(destination: &Destination) -> bool {
    destination
        .places()
        .any(|place| match place.id.split_once(':') {
            Some(("site", host)) => sensitive_host(host),
            Some(("app", app)) => sensitive_app(app),
            _ => false,
        })
}

fn start_with(mode: PictureMode, read: impl FnOnce(Job) + Send + 'static) -> Option<WindowText> {
    if READING.swap(true, Ordering::AcqRel) {
        return None;
    }
    let reading = Flag(&READING);
    let started = Instant::now();
    let until = started + START_WAIT;
    let shown = Shown::default();
    let (finished, done) = mpsc::sync_channel(1);
    let picture = (mode.needs_picture() && !PICTURING.swap(true, Ordering::AcqRel)).then(|| {
        let slot = Arc::new(PictureSlot::default());
        let (authorize, permission) = mpsc::channel();
        let job = Picture {
            mode,
            draft: String::new(),
            slot: slot.clone(),
            until: started + PICTURE_PATIENCE,
            _picturing: Flag(&PICTURING),
        };
        ((authorize, OcrRead(slot)), (permission, job))
    });
    let (picture, picture_job) = picture.unzip();
    let job = Job {
        until: started + READ_BUDGET,
        shown: shown.clone(),
        finished: Some((reading, finished)),
        picture: picture_job,
    };
    std::thread::Builder::new()
        .name("talkmate-window-text".into())
        .spawn(move || read(job))
        .ok()?;
    Some(WindowText {
        shown,
        done,
        until,
        picture,
    })
}

impl WindowText {
    pub fn finish_for(
        self,
        target: &FocusedTextTargetIdentifier,
        draft: &str,
        allow_image: bool,
    ) -> Option<(String, PendingRead)> {
        let pending = self.wait();
        let mut lines = self.shown.0.lock().ok()?;
        let text = match &lines.target {
            Some(found) if found == target => lines.text(),
            None if pending => String::new(), // The worker must still verify this field.
            _ => return None,
        };
        lines.changed = false;
        drop(lines);
        let ocr = self.picture.and_then(|(authorize, read)| {
            authorize
                .send(Permission {
                    target: target.clone(),
                    draft: draft.to_owned(),
                    allow_image,
                })
                .ok()?;
            Some(read)
        });
        Some((
            text,
            PendingRead {
                accessibility: pending.then_some(self.shown),
                ocr,
            },
        ))
    }

    /// True if the worker is still reading at the start deadline.
    fn wait(&self) -> bool {
        matches!(
            self.done
                .recv_timeout(self.until.saturating_duration_since(Instant::now())),
            Err(mpsc::RecvTimeoutError::Timeout)
        )
    }

    /// What the window showed, waiting no longer than the read's patience.
    #[cfg(test)]
    pub fn finish(self) -> Option<String> {
        self.wait();
        let text = self.shown.0.lock().ok()?.text();
        (!text.is_empty()).then_some(text)
    }
}

pub struct Recognized {
    pub terms: Vec<RecognitionTerm>,
    pub excerpt: String,
    /// In-memory PNG data URI (`data:image/png;base64,...`) of the active
    /// window alone, populated only when `PictureMode::needs_image()` was asked.
    pub image: Option<String>,
}

impl OcrRead {
    /// The screen text, once it is read. None while it is still being read,
    /// and when no picture was taken. Never waits.
    pub fn try_take(self) -> Option<Recognized> {
        self.0.result.try_lock().ok()?.take()
    }
}

impl Drop for OcrRead {
    fn drop(&mut self) {
        self.0.dropped.store(true, Ordering::Release);
    }
}

/// Clears its flag when dropped, even when a read panicked.
struct Flag(&'static AtomicBool);

impl Drop for Flag {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// One read of the window in front, for the platform's reader.
pub(super) struct Job {
    pub(super) until: Instant,
    pub(super) shown: Shown,
    /// `Flag` comes first so an early drop clears `READING` before waking `done`.
    finished: Option<(Flag, mpsc::SyncSender<()>)>,
    picture: Option<(mpsc::Receiver<Permission>, Picture)>,
}

impl Job {
    /// The accessibility text is read: the dictation stops waiting for it,
    /// and the next dictation may read again. Returns the picture to take,
    /// when one was asked for. Sending raw window pixels (`image`) fails
    /// closed unless the password-field scan completed cleanly, the focused
    /// field was verified, and no detected secrets appeared in accessibility
    /// text or the draft.
    pub(super) fn text_read(
        &mut self,
        password_shown: bool,
        scan_complete: bool,
    ) -> Option<Picture> {
        if let Some((reading, finished)) = self.finished.take() {
            drop(reading);
            let _ = finished.send(());
        }
        if password_shown {
            return None;
        }
        // Only the background reader waits. The caller can already use
        // the accessibility text and never waits for OCR.
        let (permission, mut picture) = self.picture.take()?;
        let permission = permission.recv_timeout(picture.left()).ok()?;
        let (matches_target, a11y_text, a11y_secret) = {
            let lines = self.shown.0.lock().ok()?;
            (
                lines.target.as_ref() == Some(&permission.target),
                lines.text(),
                lines.secret_seen,
            )
        };
        if !matches_target {
            return None;
        }
        let image_safe = scan_complete
            && permission.allow_image
            && !a11y_secret
            && !talkmate_core::vocabulary::screen::holds_secret(&a11y_text)
            && !talkmate_core::vocabulary::screen::holds_secret(&permission.draft);
        if !image_safe {
            picture.mode = match picture.mode {
                PictureMode::OcrAndImage => PictureMode::OcrOnly,
                other => other,
            };
        }
        picture.draft = permission.draft;
        picture.wanted().then_some(picture)
    }
}

/// A picture to take and read, for the screen text and/or visual context.
pub(super) struct Picture {
    mode: PictureMode,
    draft: String,
    slot: Arc<PictureSlot>,
    until: Instant,
    _picturing: Flag,
}

impl Picture {
    pub(super) fn wants_image(&self) -> bool {
        self.mode.needs_image()
    }

    /// Whether the screen text is still wanted: the dictation still waits
    /// for it, and has time to.
    pub(super) fn wanted(&self) -> bool {
        !self.slot.dropped.load(Ordering::Acquire) && Instant::now() < self.until
    }

    /// The time left to take and read the picture.
    pub(super) fn left(&self) -> Duration {
        self.until.saturating_duration_since(Instant::now())
    }

    /// Hands over the lines read from the picture, top to bottom, and any
    /// encoded in-memory PNG data URI when requested and free of detected
    /// secrets.
    pub(super) fn deliver<'a>(
        self,
        lines: impl IntoIterator<Item = &'a str>,
        image: Option<String>,
    ) {
        if !self.wanted() {
            return;
        }
        let raw_lines: Vec<&str> = lines.into_iter().collect();
        let has_readable_line = raw_lines.iter().any(|line| !line.trim().is_empty());
        let all_lines = raw_lines.join("\n");
        // Check and redact secrets across the entire joined OCR text (uncapped
        // by TEXT_LIMIT) BEFORE filtering lines so secrets split across lines
        // (e.g. "Password:\nExampleValue") never leak into either the image or
        // the text excerpt/vocabulary hints.
        let secret_in_picture = talkmate_core::vocabulary::screen::holds_secret(&all_lines);
        let redacted_all = talkmate_core::vocabulary::screen::hide_secrets(&all_lines);
        let mut text = String::new();
        let mut seen = HashSet::new();
        let mut text_full = false;
        for (raw, redacted) in all_lines.lines().zip(redacted_all.lines()) {
            let trimmed = redacted.trim();
            if !text_full
                && kept(raw)
                && !matches!(trimmed, "" | "[redacted]" | "[link]")
                && seen.insert(trimmed)
            {
                text_full = !add(&mut text, redacted, TEXT_LIMIT);
            }
        }
        // Never permit raw pixels if OCR produced zero readable text or found a secret.
        let image = image.filter(|_| self.wants_image() && has_readable_line && !secret_in_picture);
        if !text.is_empty() || image.is_some() {
            // Selection and redaction also run while the user speaks.
            let result = Recognized {
                terms: if text.is_empty() {
                    Vec::new()
                } else {
                    context_terms("", &text, &[])
                },
                excerpt: if text.is_empty() {
                    String::new()
                } else {
                    conversation_excerpt(&self.draft, &text)
                },
                image,
            };
            if self.wanted() {
                *self.slot.result.lock().unwrap_or_else(|e| e.into_inner()) = Some(result);
            }
        }
    }
}

/// Longest side in pixels for an active-window image sent to a multimodal
/// speech model (`GPT-Realtime-2.1`): sharp enough for UI text and code while
/// keeping upload size small and fast.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(super) const MODEL_IMAGE_MAX_SIDE: u32 = 1280;
/// Fallback side limit if a dense screenshot still exceeds the PNG size cap.
#[cfg(any(target_os = "macos", target_os = "windows"))]
const MODEL_IMAGE_FALLBACK_SIDE: u32 = 800;
/// Raw PNG byte cap (~2.93 MB base64, comfortably below ServeMate's 4 MB socket
/// limit and OpenAI Realtime frame limits).
#[cfg(any(target_os = "macos", target_os = "windows"))]
const MODEL_IMAGE_MAX_PNG_BYTES: usize = 2_200_000;

/// Downscales `rgb` (row-major 8-bit RGB) to fit within `MODEL_IMAGE_MAX_SIDE`
/// and encodes it in memory as a `data:image/png;base64,...` URI. Returns
/// `None` if the dimensions are invalid or even the fallback PNG exceeds the
/// size budget.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(super) fn encode_window_png(rgb: Vec<u8>, width: u32, height: u32) -> Option<String> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    if width < 8 || height < 8 {
        return None;
    }
    let img = image::RgbImage::from_raw(width, height, rgb)?;
    let resized = fit_within(img, MODEL_IMAGE_MAX_SIDE);
    let bytes = encode_rgb_png(resized.as_raw(), resized.width(), resized.height())?;
    let bytes = if bytes.len() <= MODEL_IMAGE_MAX_PNG_BYTES {
        bytes
    } else {
        let smaller = fit_within(resized, MODEL_IMAGE_FALLBACK_SIDE);
        let bytes = encode_rgb_png(smaller.as_raw(), smaller.width(), smaller.height())?;
        if bytes.len() > MODEL_IMAGE_MAX_PNG_BYTES {
            return None;
        }
        bytes
    };
    Some(format!("data:image/png;base64,{}", STANDARD.encode(bytes)))
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
fn fit_within(img: image::RgbImage, max_side: u32) -> image::RgbImage {
    let longest = img.width().max(img.height());
    if longest <= max_side {
        return img;
    }
    let scale = f64::from(max_side) / f64::from(longest);
    let new_w = ((f64::from(img.width()) * scale).round() as u32).max(1);
    let new_h = ((f64::from(img.height()) * scale).round() as u32).max(1);
    image::imageops::resize(&img, new_w, new_h, image::imageops::FilterType::Triangle)
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
fn encode_rgb_png(rgb: &[u8], width: u32, height: u32) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgb);
        encoder.set_depth(png::BitDepth::Eight);
        encoder.set_compression(png::Compression::Fast);
        let mut writer = encoder.write_header().ok()?;
        writer.write_image_data(rgb).ok()?;
    }
    Some(out)
}

/// What the window showed so far. The reader adds to it line by line: what
/// the user reads first, the interface's labels after.
#[derive(Clone, Default)]
pub(super) struct Shown(Arc<Mutex<Lines>>);

#[derive(Default)]
struct Lines {
    changed: bool,
    secret_seen: bool,
    last_line: String,
    target: Option<FocusedTextTargetIdentifier>,
    content: String,
    labels: String,
    seen: HashSet<String>,
}

impl Shown {
    pub(super) fn bind(&self, target: FocusedTextTargetIdentifier) {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).target = Some(target);
    }

    /// Adds what `part` says, each line on a line of its own. False once
    /// the text is full.
    pub(super) fn add(&self, part: &str) -> bool {
        self.add_to(part, false)
    }

    /// Adds an interface label, which comes after what the window says.
    /// False once the labels are full.
    pub(super) fn add_label(&self, part: &str) -> bool {
        self.add_to(part, true)
    }

    fn add_to(&self, part: &str, label: bool) -> bool {
        let mut guard = self
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        let lines = &mut *guard;
        let (text, limit) = if label {
            (&mut lines.labels, LABEL_LIMIT)
        } else {
            (&mut lines.content, TEXT_LIMIT)
        };
        let redacted_part = talkmate_core::vocabulary::screen::hide_secrets(part);
        if redacted_part != part {
            lines.secret_seen = true;
        }
        let mut full = false;
        for (raw, redacted) in part
            .lines()
            .map(str::trim)
            .zip(redacted_part.lines().map(str::trim))
        {
            let final_line: std::borrow::Cow<'_, str> =
                if !raw.is_empty() && !lines.last_line.is_empty() {
                    let pair = format!("{}\n{raw}", lines.last_line);
                    let redacted_pair = talkmate_core::vocabulary::screen::hide_secrets(&pair);
                    if redacted_pair != pair {
                        lines.secret_seen = true;
                        std::borrow::Cow::Owned(
                            redacted_pair
                                .split_once('\n')
                                .map(|(_, second)| second.trim().to_string())
                                .unwrap_or_default(),
                        )
                    } else {
                        std::borrow::Cow::Borrowed(redacted)
                    }
                } else {
                    std::borrow::Cow::Borrowed(redacted)
                };
            if !raw.is_empty() {
                lines.last_line.clear();
                lines.last_line.push_str(raw);
            }
            if !full
                && kept(raw)
                && !matches!(final_line.as_ref(), "" | "[redacted]" | "[link]")
                && lines.seen.insert(final_line.to_string())
            {
                lines.changed = true;
                if !add(text, &final_line, limit) {
                    full = true;
                }
            }
        }
        !full && text.len() + 1 < limit
    }
}

impl Lines {
    fn text(&self) -> String {
        let mut text = self.content.clone();
        for label in self.labels.lines() {
            if !add(&mut text, label, TEXT_LIMIT) {
                break;
            }
        }
        text
    }
}

#[cfg(target_os = "macos")]
mod platform {
    pub(super) use super::super::macos::window_text::{foreground, read};
}

#[cfg(target_os = "windows")]
mod platform {
    pub(super) use super::super::windows::window_text::{foreground, read};
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
mod platform {
    pub(super) fn foreground() -> Option<()> {
        None
    }

    pub(super) fn read(_foreground: (), _job: super::Job) {}
}

/// Whether to use context from a window at `destination`: one whose
/// app is known and, in a browser, whose website is known.
pub(crate) fn context_allowed(destination: Option<&Destination>) -> bool {
    destination.is_some_and(|destination| {
        !sensitive_destination(destination)
            && (!destination.is_browser() || destination.website.is_some())
    })
}

/// Whether a line is worth reading: it has words, it is not mostly numbers
/// (a card, an account, a code or a balance), and it is not an address.
fn kept(line: &str) -> bool {
    let line = line.trim();
    let letters = line.chars().filter(|c| c.is_alphabetic()).count();
    let digits = line.chars().filter(|c| c.is_numeric()).count();
    let address = line.contains("://")
        || line.starts_with("www.")
        || (!line.contains(char::is_whitespace) && line.contains('/') && line.contains('.'));
    letters >= 2 && digits <= letters && !address
}

/// Words in the app identifiers (a macOS bundle id, a Windows program) of
/// apps that hold money or passwords: a word that holds one of these, and
/// one that is one of `SENSITIVE_APP_NAMES`.
const SENSITIVE_APP_WORDS: &[&str] = &[
    "1password",
    "agilebits",
    "bank",
    "binance",
    "bitwarden",
    "coinbase",
    "dashlane",
    "enpass",
    "keepass",
    "keychainaccess",
    "lastpass",
    "nordpass",
    "onepassword",
    "paypal",
    "quicken",
    "revolut",
    "robinhood",
    "turbotax",
    "venmo",
];
const SENSITIVE_APP_NAMES: &[&str] = &["amex", "chase", "ledger", "passwords", "wallet"];

/// Websites of the same kinds, matched with every website under them.
const SENSITIVE_SITES: &[&str] = &[
    "1password.com",
    "americanexpress.com",
    "anz.com",
    "anz.com.au",
    "nab.com.au",
    "westpac.com.au",
    "macquarie.com.au",
    "commbank.com.au",
    "ing.com.au",
    "hsbc.com",
    "hsbc.com.au",
    "hsbc.co.uk",
    "ally.com",
    "binance.com",
    "bitwarden.com",
    "capitalone.com",
    "chase.com",
    "chime.com",
    "citi.com",
    "coinbase.com",
    "dashlane.com",
    "discover.com",
    "etrade.com",
    "fidelity.com",
    "hmrc.gov.uk",
    "irs.gov",
    "kraken.com",
    "lastpass.com",
    "mint.intuit.com",
    "monzo.com",
    "pay.google.com",
    "paypal.com",
    "paytm.com",
    "phonepe.com",
    "revolut.com",
    "robinhood.com",
    "schwab.com",
    "sofi.com",
    "stripe.com",
    "turbotax.intuit.com",
    "vanguard.com",
    "venmo.com",
    "wellsfargo.com",
    "wise.com",
    "zerodha.com",
];

/// Words in a website's name that mark a bank, or a page to sign in on.
const SENSITIVE_SITE_WORDS: &[&str] = &["bank", "banking", "login", "signin", "auth", "wallet"];

fn sensitive_app(identifier: &str) -> bool {
    identifier
        .to_ascii_lowercase()
        .split(['.', '-', '_', ' ', '\\', '/'])
        .any(|word| {
            SENSITIVE_APP_NAMES.contains(&word)
                || SENSITIVE_APP_WORDS.iter().any(|part| word.contains(part))
        })
}

fn sensitive_host(host: &str) -> bool {
    let host = host.trim_end_matches('.').to_ascii_lowercase();
    let listed = SENSITIVE_SITES.iter().any(|site| {
        host == *site
            || host
                .strip_suffix(site)
                .is_some_and(|above| above.ends_with('.'))
    });
    let worded = host
        .split(['.', '-'])
        .any(|word| word.contains("bank") || SENSITIVE_SITE_WORDS.contains(&word));
    let sign_in = ["accounts.", "login.", "signin.", "auth.", "secure.", "id."]
        .iter()
        .any(|start| host.starts_with(start));
    listed || worded || sign_in
}

/// Adds `part` to `text` on a line of its own, up to `limit` bytes. False
/// once `text` is full.
fn add(text: &mut String, part: &str, limit: usize) -> bool {
    let part = part.trim();
    let room = limit.saturating_sub(text.len() + 1);
    if !part.is_empty() && room > 0 {
        let mut end = part.len().min(room);
        while !part.is_char_boundary(end) {
            end -= 1;
        }
        text.push_str(&part[..end]);
        text.push('\n');
    }
    text.len() + 1 < limit
}

/// A window whose reader is still active when the initial wait ends.
#[cfg(test)]
pub(crate) fn unfinished(target: FocusedTextTargetIdentifier) -> (WindowText, impl Fn(&str)) {
    let shown = Shown::default();
    shown.bind(target);
    let (sender, done) = mpsc::channel();
    let read = WindowText {
        shown: shown.clone(),
        done,
        until: Instant::now(),
        picture: None,
    };
    (read, move |line| {
        let _keep_open = &sender;
        shown.add(line);
    })
}

/// A slow window whose reader has not yet bound its target when the start
/// wait expires. Returns callbacks to bind the target and add lines later.
#[cfg(test)]
pub(crate) fn unfinished_unbound() -> (WindowText, impl Fn(FocusedTextTargetIdentifier, &str)) {
    let shown = Shown::default();
    let (sender, done) = mpsc::channel();
    let read = WindowText {
        shown: shown.clone(),
        done,
        until: Instant::now(),
        picture: None,
    };
    (read, move |target, line| {
        let _keep_open = &sender;
        shown.bind(target);
        shown.add(line);
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use talkmate_core::styling::Place;

    #[test]
    fn text_is_added_line_by_line_up_to_the_limit() {
        let mut text = String::new();
        assert!(add(&mut text, " Priyanka ", 12));
        assert!(add(&mut text, "", 12));
        // Cut between characters, never inside one, and never past the limit.
        assert!(!add(&mut text, "éééé", 12));
        assert_eq!(text, "Priyanka\né\n");
        assert!(!add(&mut text, "more", 12));
        assert_eq!(text.len(), 12);
    }

    #[test]
    fn numbers_addresses_and_empty_lines_are_not_read() {
        for line in [
            "Priyanka Shah",
            "Meeting with Okta at 10:30",
            "Node.js",
            "Al",
        ] {
            assert!(kept(line), "{line}");
        }
        for line in [
            "",
            "4111 1111 1111 1111",
            "Card 4111 1111 1111 1111",
            "OTP 482913",
            "$12,400.00",
            "https://mail.google.com/mail/u/0",
            "www.example.com",
            "github.com/talkmate/app",
            "x",
        ] {
            assert!(!kept(line), "{line}");
        }
    }

    #[test]
    fn what_the_window_says_comes_before_its_labels() {
        let shown = Shown::default();
        shown.add_label("Send");
        shown.add("Priyanka: see you at Okta\nPriyanka: see you at Okta");
        shown.add_label("Send");
        shown.add("4111 1111 1111 1111");
        assert_eq!(
            shown.0.lock().unwrap().text(),
            "Priyanka: see you at Okta\nSend\n"
        );
    }

    #[test]
    fn money_and_password_places_are_sensitive() {
        let app = |id: &str| Destination::new(Place::app(id, id));
        let site =
            |host: &str| Destination::new(Place::app("chrome.exe", "Chrome")).with_website(host);
        for destination in [
            app("com.agilebits.onepassword7"),
            app("com.1password.1password"),
            app("KeePassXC.exe"),
            app("com.apple.keychainaccess"),
            app("com.apple.Passwords"),
            app("com.chase.sig.android"),
            app("HSBCBanking.exe"),
            site("www.chase.com"),
            site("secure.bankofamerica.com"),
            site("onlinebanking.example.co.uk"),
            site("www.paypal.com"),
            site("accounts.google.com"),
            site("login.microsoftonline.com"),
            site("vault.bitwarden.com"),
        ] {
            assert!(sensitive_destination(&destination), "{destination:?}");
        }
        for destination in [
            app("com.tinyspeck.slackmacgap"),
            app("outlook.exe"),
            site("mail.google.com"),
            site("app.slack.com"),
            site("notchase.com"),
            site("github.com"),
        ] {
            assert!(!sensitive_destination(&destination), "{destination:?}");
        }
    }

    #[test]
    fn focus_change_drops_the_original_windows_text() {
        let target = |id| FocusedTextTargetIdentifier {
            process_identifier: 10,
            element_identifier: vec![id],
        };
        let shown = Shown::default();
        shown.bind(target(1));
        shown.add("A separate chat");
        let (_sender, done) = mpsc::channel();
        let read = WindowText {
            shown,
            done,
            until: Instant::now(),
            picture: None,
        };
        assert!(read.finish_for(&target(2), "", true).is_none());
    }

    #[test]
    fn a_picture_needs_a_known_place() {
        let browser = Destination::new(Place::app("chrome.exe", "Chrome"));
        assert!(!context_allowed(None));
        assert!(!context_allowed(Some(&browser)));
        assert!(context_allowed(Some(
            &browser.clone().with_website("app.slack.com")
        )));
        assert!(!context_allowed(Some(
            &browser.with_website("www.chase.com")
        )));
        assert!(context_allowed(Some(&Destination::new(Place::app(
            "slack.exe",
            "Slack"
        )))));
    }

    // One test, as only one window is read at a time.
    #[test]
    fn a_slow_window_gives_what_it_showed_in_time() {
        let started = Instant::now();
        let (release, held) = mpsc::channel::<()>();
        let slow = start_with(PictureMode::None, move |job| {
            job.shown.add("Priyanka");
            let _ = held.recv_timeout(Duration::from_secs(5));
            job.shown.add("too late");
        })
        .unwrap();
        // The slow window is still being read: it is not asked again.
        assert!(start_with(PictureMode::None, |_| {}).is_none());
        assert_eq!(slow.finish().as_deref(), Some("Priyanka\n"));
        // Well short of the 5 s the window holds, with room for a busy machine.
        assert!(started.elapsed() < START_WAIT + Duration::from_secs(1));
        release.send(()).unwrap();
        // Once it answers, the next window is read, and at once.
        let next = loop {
            if let Some(next) = start_with(PictureMode::None, |job| {
                job.shown.add("Okta");
            }) {
                break next;
            }
            std::thread::yield_now();
        };
        assert_eq!(next.finish().as_deref(), Some("Okta\n"));
        // A read that panics does not stop the reads after it.
        let failed = loop {
            if let Some(failed) = start_with(PictureMode::None, |_| panic!("window reader failed"))
            {
                break failed;
            }
            std::thread::yield_now();
        };
        assert_eq!(failed.finish(), None);
        while READING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }

        // The screen text comes later, and the next dictation reads its
        // window while the picture is still being read.
        let (release, held) = mpsc::channel::<()>();
        let target = || FocusedTextTargetIdentifier {
            process_identifier: 3,
            element_identifier: vec![12],
        };
        let pictured = start_with(PictureMode::OcrOnly, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Priyanka");
            let picture = job.text_read(false, true).unwrap();
            let _ = held.recv_timeout(Duration::from_secs(5));
            picture.deliver(
                [
                    "Okta standup",
                    "4111 1111 1111 1111",
                    "Okta standup",
                    "My own draft",
                ],
                Some("data:image/png;base64,SHOULD_BE_DROPPED_FOR_OCR_ONLY".into()),
            );
        })
        .unwrap();
        let (shown, pending) = pictured
            .finish_for(&target(), "My own draft", true)
            .unwrap();
        assert_eq!(shown, "Priyanka\n");
        let ocr = pending.ocr.unwrap();
        assert!(ocr.0.result.try_lock().unwrap().is_none());
        let next = loop {
            if let Some(next) = start_with(PictureMode::OcrOnly, |_| {}) {
                break next;
            }
            std::thread::yield_now();
        };
        assert!(next.picture.is_none(), "one picture at a time");
        next.finish();
        release.send(()).unwrap();
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        let delivered = ocr.try_take().unwrap();
        assert_eq!(delivered.excerpt, "Okta standup");
        // OcrOnly never lets an image escape.
        assert!(delivered.image.is_none());

        // OcrAndImage delivers the in-memory image when scan is complete,
        // field is verified, and no secrets are detected.
        let imaged = start_with(PictureMode::OcrAndImage, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Priyanka: hello");
            let picture = job.text_read(false, true).unwrap();
            assert!(picture.wants_image());
            picture.deliver(
                ["Priyanka: hello"],
                Some("data:image/png;base64,AAAA".into()),
            );
        })
        .unwrap();
        let (_, pending) = imaged.finish_for(&target(), "", true).unwrap();
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        let delivered = pending.try_ocr().unwrap();
        assert_eq!(
            delivered.image.as_deref(),
            Some("data:image/png;base64,AAAA")
        );

        // Incomplete scan, unverified field, or secrets in window/OCR text
        // all suppress raw pixels while keeping filtered OCR text working.
        for (scan_complete, allow_image, a11y_line, ocr_line) in [
            (false, true, "Priyanka", "Okta standup"),
            (true, false, "Priyanka", "Okta standup"),
            (true, true, "token=sk-1234567890abcdefghij", "Okta standup"),
            (true, true, "Priyanka", "4111 1111 1111 1111"),
        ] {
            let gated = start_with(PictureMode::OcrAndImage, move |mut job| {
                job.shown.bind(target());
                job.shown.add(a11y_line);
                let picture = job.text_read(false, scan_complete).unwrap();
                picture.deliver(
                    [ocr_line, "Okta standup"],
                    Some("data:image/png;base64,SECRET".into()),
                );
            })
            .unwrap();
            let (_, pending) = gated.finish_for(&target(), "", allow_image).unwrap();
            while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            let delivered = pending.try_ocr().unwrap();
            assert!(
                delivered.image.is_none(),
                "image must be suppressed for scan_complete={scan_complete} allow_image={allow_image}"
            );
        }

        // A secret appearing after the 20 KB OCR text cap must still suppress the PNG.
        let overflow = start_with(PictureMode::OcrAndImage, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Priyanka");
            let picture = job.text_read(false, true).unwrap();
            let filler: Vec<String> = (0..500)
                .map(|i| format!("Ordinary meeting note line number {i:04} with plenty of words"))
                .collect();
            let mut lines: Vec<&str> = filler.iter().map(String::as_str).collect();
            lines.push("Authorization: Bearer sk-1234567890abcdefghijklmnop");
            picture.deliver(lines, Some("data:image/png;base64,AFTER_LIMIT".into()));
        })
        .unwrap();
        let (_, pending) = overflow.finish_for(&target(), "", true).unwrap();
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        let delivered = pending.try_ocr().unwrap();
        assert!(
            delivered.image.is_none(),
            "secret after TEXT_LIMIT must still suppress raw window image"
        );

        // Secrets split across OCR lines or accessibility elements must suppress
        // both the PNG and any leaked text/hints in the outgoing prompt.
        let split_ocr = start_with(PictureMode::OcrAndImage, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Priyanka");
            let picture = job.text_read(false, true).unwrap();
            picture.deliver(
                ["Password:", "ExampleValue"],
                Some("data:image/png;base64,SPLIT_OCR".into()),
            );
        })
        .unwrap();
        let (_, pending) = split_ocr.finish_for(&target(), "", true).unwrap();
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        let delivered = pending.try_ocr().unwrap();
        assert!(
            delivered.image.is_none(),
            "secret split across OCR lines must suppress raw window image"
        );
        assert!(
            !delivered.excerpt.contains("ExampleValue"),
            "split-line OCR secret must be redacted from excerpt: {:?}",
            delivered.excerpt
        );
        assert!(
            delivered.terms.iter().all(|t| t.text != "ExampleValue"),
            "split-line OCR secret must not appear in terms: {:?}",
            delivered.terms
        );
        let prompt = talkmate_core::cleanup::chat::audio_instructions_with_options(
            talkmate_core::CleanupStyle::SemiFormal,
            talkmate_core::WritingFormat::General,
            &delivered
                .terms
                .iter()
                .map(|t| t.text.clone())
                .collect::<Vec<_>>(),
            None,
            &delivered.excerpt,
            false,
            &[],
        );
        assert!(
            !prompt.contains("ExampleValue"),
            "split-line OCR secret must never reach outgoing Realtime prompt"
        );

        let split_a11y = start_with(PictureMode::OcrAndImage, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Password:");
            job.shown.add("ExampleValue");
            let picture = job.text_read(false, true).unwrap();
            picture.deliver(
                ["Okta standup"],
                Some("data:image/png;base64,SPLIT_A11Y".into()),
            );
        })
        .unwrap();
        let (a11y_shown, pending) = split_a11y.finish_for(&target(), "", true).unwrap();
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        assert!(
            !a11y_shown.contains("ExampleValue"),
            "split-line accessibility secret must be redacted from shown text: {a11y_shown:?}"
        );
        assert!(
            pending.try_ocr().unwrap().image.is_none(),
            "secret split across accessibility nodes must suppress raw window image"
        );

        // Zero readable OCR lines must never permit uploading raw pixels.
        for empty_lines in [vec![], vec!["   "]] {
            let unreadable = start_with(PictureMode::OcrAndImage, move |mut job| {
                job.shown.bind(target());
                job.shown.add("Priyanka");
                let picture = job.text_read(false, true).unwrap();
                picture.deliver(
                    empty_lines.iter().copied(),
                    Some("data:image/png;base64,EMPTY_OCR".into()),
                );
            })
            .unwrap();
            let (_, pending) = unreadable.finish_for(&target(), "", true).unwrap();
            while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            assert!(
                pending.try_ocr().and_then(|r| r.image).is_none(),
                "zero readable OCR lines must suppress raw window image"
            );
        }

        // The start deadline can pass before even the field is known.
        // Only the matching field can supply late text or authorize OCR.
        for (enabled, matches, password) in [
            (false, true, false),
            (true, false, false),
            (true, true, true),
            (true, true, false),
        ] {
            let (release, held) = mpsc::channel();
            let (sent, result) = mpsc::channel();
            let mode = if enabled {
                PictureMode::OcrOnly
            } else {
                PictureMode::None
            };
            let mut read = start_with(mode, move |mut job| {
                held.recv_timeout(Duration::from_secs(5)).unwrap();
                let mut actual = target();
                if !matches {
                    actual.element_identifier = vec![99];
                }
                job.shown.bind(actual);
                job.shown.add("TalkMate");
                let authorized = job.text_read(password, true).is_some();
                drop(job);
                sent.send(authorized).unwrap();
            })
            .unwrap();
            read.until = Instant::now();
            let (early, pending) = read.finish_for(&target(), "", true).unwrap();
            assert!(early.is_empty());
            assert!(pending.try_text(&target()).is_none());
            release.send(()).unwrap();
            assert_eq!(
                result.recv_timeout(Duration::from_secs(1)).unwrap(),
                enabled && matches && !password
            );
            assert_eq!(
                pending.try_text(&target()).as_deref(),
                matches.then_some("TalkMate\n")
            );
        }

        // An unstarted recording and a changed focus must not even
        // begin taking the picture, regardless of how fast the worker is.
        for mismatch in [false, true] {
            let (sent, delivered) = mpsc::channel();
            let read = start_with(PictureMode::OcrOnly, move |mut job| {
                job.shown.bind(target());
                let authorized = job.text_read(false, true).is_some();
                sent.send(authorized).unwrap();
            })
            .unwrap();
            read.wait();
            assert!(delivered.try_recv().is_err());
            if mismatch {
                let mut other = target();
                other.element_identifier = vec![99];
                assert!(read.finish_for(&other, "", true).is_none());
            } else {
                drop(read);
            }
            assert_eq!(
                delivered.recv_timeout(Duration::from_secs(1)).ok(),
                Some(false)
            );
        }
        while READING.load(Ordering::Acquire) || PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
    }
}
