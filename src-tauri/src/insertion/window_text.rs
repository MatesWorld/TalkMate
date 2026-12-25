//! What the window in front shows, for Context Awareness. It is read once,
//! when a dictation starts, for spelling hints and a short conversation
//! excerpt. The focused field must match the dictation's own snapshot.
//!
//! Two reads:
//! - Accessibility text, fast: what the focused field holds and what the
//!   window shows, the conversation before the interface's labels. A
//!   dictation waits for it no longer than `PATIENCE`.
//! - Screen text, when asked for: a picture of that one window, read with
//!   the system's own text recognition, in memory. It arrives later, while
//!   the user speaks. Neither the picture nor its pixels leave this module;
//!   only the lines of text read from it do.
//!
//! Nothing is read from TalkMate, a password field, a banking, payment or
//! password app or website, or a line that is mostly numbers or an address.
//! No picture is taken of a window that shows a password field, a website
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

/// How long a dictation gives the window to show its text, from the moment
/// the read starts. The read runs beside the rest of the start, and what a
/// slower window showed by then is what the dictation takes.
const PATIENCE: Duration = Duration::from_millis(150);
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
    picture: Option<(mpsc::Sender<String>, OcrRead)>,
}

/// The screen text of the window in front, while it is read.
pub struct OcrRead(Arc<PictureSlot>);

#[derive(Default)]
struct PictureSlot {
    result: Mutex<Option<Recognized>>,
    dropped: AtomicBool,
}

/// Starts reading the window in front. `screenshot` also reads the text of
/// a picture of it. None when nothing may be read, or while an earlier read
/// still waits for its app.
pub fn start(screenshot: bool) -> Option<WindowText> {
    let foreground = platform::foreground()?;
    start_with(screenshot, move |job| platform::read(foreground, job))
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

fn start_with(screenshot: bool, read: impl FnOnce(Job) + Send + 'static) -> Option<WindowText> {
    if READING.swap(true, Ordering::AcqRel) {
        return None;
    }
    let reading = Flag(&READING);
    let started = Instant::now();
    let until = started + PATIENCE;
    let shown = Shown::default();
    let (finished, done) = mpsc::sync_channel(1);
    let picture = (screenshot && !PICTURING.swap(true, Ordering::AcqRel)).then(|| {
        let slot = Arc::new(PictureSlot::default());
        let (authorize, permission) = mpsc::channel();
        let job = Picture {
            draft: String::new(),
            slot: slot.clone(),
            until: started + PICTURE_PATIENCE,
            _picturing: Flag(&PICTURING),
        };
        ((authorize, OcrRead(slot)), (permission, job))
    });
    let (picture, picture_job) = picture.unzip();
    let job = Job {
        until,
        shown: shown.clone(),
        finished: Some((finished, reading)),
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
        mut self,
        target: &FocusedTextTargetIdentifier,
        draft: &str,
    ) -> Option<(String, Option<OcrRead>)> {
        self.wait();
        if self.shown.0.lock().ok()?.target.as_ref() != Some(target) {
            return None;
        }
        // Only the recording that validated this exact field can start
        // a screenshot. Dropping WindowText instead closes the channel.
        let ocr = self
            .picture
            .take()
            .and_then(|(authorize, read)| authorize.send(draft.to_owned()).ok().map(|_| read));
        Some((self.shown.take(), ocr))
    }

    fn wait(&self) {
        let _ = self
            .done
            .recv_timeout(self.until.saturating_duration_since(Instant::now()));
    }

    /// What the window showed, waiting no longer than the read's patience.
    #[cfg(test)]
    pub fn finish(self) -> Option<String> {
        self.wait();
        let text = self.shown.take();
        (!text.is_empty()).then_some(text)
    }
}

pub struct Recognized {
    pub terms: Vec<RecognitionTerm>,
    pub excerpt: String,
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
    finished: Option<(mpsc::SyncSender<()>, Flag)>,
    picture: Option<(mpsc::Receiver<String>, Picture)>,
}

impl Job {
    /// The accessibility text is read: the dictation stops waiting for it,
    /// and the next dictation may read again. Returns the picture to take,
    /// when one was asked for.
    pub(super) fn text_read(&mut self) -> Option<Picture> {
        if let Some((finished, _reading)) = self.finished.take() {
            let _ = finished.send(());
        }
        // Only the background reader waits. The caller can already use
        // the accessibility text and never waits for OCR.
        let (permission, mut picture) = self.picture.take()?;
        picture.draft = permission.recv_timeout(picture.left()).ok()?;
        picture.wanted().then_some(picture)
    }
}

/// A picture to take and read, for the screen text.
pub(super) struct Picture {
    draft: String,
    slot: Arc<PictureSlot>,
    until: Instant,
    _picturing: Flag,
}

impl Picture {
    /// Whether the screen text is still wanted: the dictation still waits
    /// for it, and has time to.
    pub(super) fn wanted(&self) -> bool {
        !self.slot.dropped.load(Ordering::Acquire) && Instant::now() < self.until
    }

    /// The time left to take and read the picture.
    pub(super) fn left(&self) -> Duration {
        self.until.saturating_duration_since(Instant::now())
    }

    /// Hands over the lines read from the picture, top to bottom.
    pub(super) fn deliver<'a>(self, lines: impl IntoIterator<Item = &'a str>) {
        if !self.wanted() {
            return;
        }
        let mut text = String::new();
        let mut seen = HashSet::new();
        for line in lines {
            if kept(line) && seen.insert(line.trim()) && !add(&mut text, line, TEXT_LIMIT) {
                break;
            }
        }
        if !text.is_empty() {
            // Selection and redaction also run while the user speaks.
            let result = Recognized {
                terms: context_terms("", &text, &[]),
                excerpt: conversation_excerpt(&self.draft, &text),
            };
            if self.wanted() {
                *self.slot.result.lock().unwrap_or_else(|e| e.into_inner()) = Some(result);
            }
        }
    }
}

/// What the window showed so far. The reader adds to it line by line: what
/// the user reads first, the interface's labels after.
#[derive(Clone, Default)]
pub(super) struct Shown(Arc<Mutex<Lines>>);

#[derive(Default)]
struct Lines {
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
        for line in part.lines().map(str::trim).filter(|line| kept(line)) {
            if lines.seen.insert(line.to_string()) && !add(text, line, limit) {
                return false;
            }
        }
        text.len() + 1 < limit
    }

    fn take(&self) -> String {
        let lines = std::mem::take(
            &mut *self
                .0
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner()),
        );
        let mut text = lines.content;
        for label in lines.labels.lines() {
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
        assert_eq!(shown.take(), "Priyanka: see you at Okta\nSend\n");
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
        assert!(read.finish_for(&target(2), "").is_none());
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
        let slow = start_with(false, move |job| {
            job.shown.add("Priyanka");
            let _ = held.recv_timeout(Duration::from_secs(5));
            job.shown.add("too late");
        })
        .unwrap();
        // The slow window is still being read: it is not asked again.
        assert!(start_with(false, |_| {}).is_none());
        assert_eq!(slow.finish().as_deref(), Some("Priyanka\n"));
        // Well short of the 5 s the window holds, with room for a busy machine.
        assert!(started.elapsed() < PATIENCE + Duration::from_secs(1));
        release.send(()).unwrap();
        // Once it answers, the next window is read, and at once.
        let next = loop {
            if let Some(next) = start_with(false, |job| {
                job.shown.add("Okta");
            }) {
                break next;
            }
            std::thread::yield_now();
        };
        assert_eq!(next.finish().as_deref(), Some("Okta\n"));
        // A read that panics does not stop the reads after it.
        let failed = loop {
            if let Some(failed) = start_with(false, |_| panic!("window reader failed")) {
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
        let pictured = start_with(true, move |mut job| {
            job.shown.bind(target());
            job.shown.add("Priyanka");
            let picture = job.text_read().unwrap();
            let _ = held.recv_timeout(Duration::from_secs(5));
            picture.deliver([
                "Okta standup",
                "4111 1111 1111 1111",
                "Okta standup",
                "My own draft",
            ]);
        })
        .unwrap();
        let (shown, ocr) = pictured.finish_for(&target(), "My own draft").unwrap();
        assert_eq!(shown, "Priyanka\n");
        let ocr = ocr.unwrap();
        assert!(ocr.0.result.try_lock().unwrap().is_none());
        let next = loop {
            if let Some(next) = start_with(true, |_| {}) {
                break next;
            }
            std::thread::yield_now();
        };
        assert!(next.picture.is_none(), "one picture at a time");
        next.finish();
        release.send(()).unwrap();
        while PICTURING.load(Ordering::Acquire) {
            std::thread::yield_now();
        }
        assert_eq!(ocr.try_take().unwrap().excerpt, "Okta standup");

        // An unstarted recording and a changed focus must not even
        // begin taking the picture, regardless of how fast the worker is.
        for mismatch in [false, true] {
            let (sent, delivered) = mpsc::channel();
            let read = start_with(true, move |mut job| {
                job.shown.bind(target());
                let authorized = job.text_read().is_some();
                sent.send(authorized).unwrap();
            })
            .unwrap();
            read.wait();
            assert!(delivered.try_recv().is_err());
            if mismatch {
                let mut other = target();
                other.element_identifier = vec![99];
                assert!(read.finish_for(&other, "").is_none());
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
