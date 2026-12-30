use crate::input::{self, EnigoState};
#[cfg(target_os = "linux")]
use crate::settings::TypingTool;
use crate::settings::{get_settings, AutoSubmitKey, ClipboardHandling, PasteMethod};
use enigo::{Direction, Enigo, Key, Keyboard};
use log::info;
use std::process::Command;
#[cfg(target_os = "linux")]
use std::sync::OnceLock;
use std::time::Duration;
use tauri::{AppHandle, Manager};
#[cfg(target_os = "linux")]
use tauri_plugin_clipboard_manager::ClipboardExt;

#[cfg(target_os = "linux")]
use crate::utils::{is_kde_wayland, is_wayland};

/// The Linux webview must be free to serve its own clipboard contents.
/// Keep insertions in order without ever making the UI wait on the reader.
pub(crate) fn dispatch_insertion(
    app: &AppHandle,
    work: impl FnOnce() + Send + 'static,
) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        let _ = app;
        queue_insertion(work)
    }
    #[cfg(not(target_os = "linux"))]
    app.run_on_main_thread(work)
        .map_err(|error| error.to_string())
}

#[cfg(target_os = "linux")]
fn queue_insertion(work: impl FnOnce() + Send + 'static) -> Result<(), String> {
    use std::sync::{mpsc, LazyLock};
    type Task = Box<dyn FnOnce() + Send>;
    static QUEUE: LazyLock<Result<mpsc::Sender<Task>, String>> = LazyLock::new(|| {
        let (tx, rx) = mpsc::channel::<Task>();
        std::thread::Builder::new()
            .name("text-insertion".into())
            .spawn(move || {
                for task in rx {
                    task();
                }
            })
            .map_err(|error| error.to_string())?;
        Ok(tx)
    });
    QUEUE
        .as_ref()
        .map_err(Clone::clone)?
        .send(Box::new(work))
        .map_err(|_| "The insertion thread stopped".to_string())
}

fn with_enigo<T>(
    app_handle: &AppHandle,
    f: impl FnOnce(&mut Enigo) -> Result<T, String>,
) -> Result<T, String> {
    let enigo_state = app_handle
        .try_state::<EnigoState>()
        .ok_or("Enigo state not initialized")?;
    let mut enigo = enigo_state
        .0
        .lock()
        .map_err(|e| format!("Failed to lock Enigo: {}", e))?;
    f(&mut enigo)
}

#[cfg(target_os = "linux")]
struct SavedClipboard {
    text: Option<String>,
    image: Option<tauri::image::Image<'static>>,
}

#[cfg(target_os = "linux")]
impl SavedClipboard {
    fn read(app: &AppHandle) -> Result<Self, String> {
        let board = app.clipboard();
        let text = board.read_text().ok();
        let image = if text.as_deref().is_none_or(str::is_empty) {
            board.read_image().ok().map(|image| image.to_owned())
        } else {
            None
        };
        Self::from_reads(text, image, || linux_clipboard_empty(app))
    }

    fn from_reads(
        text: Option<String>,
        image: Option<tauri::image::Image<'static>>,
        empty: impl FnOnce() -> bool,
    ) -> Result<Self, String> {
        // Two failed reads can also mean a busy owner or unsupported formats.
        if text.as_deref().is_none_or(str::is_empty) && image.is_none() && !empty() {
            return Err("Could not save the clipboard contents".into());
        }
        Ok(Self { text, image })
    }

    // Linux exposes no sequence number. Check both restorable formats,
    // reading text last in case decoding an image took some time.
    fn unchanged(&self, app: &AppHandle) -> bool {
        if self.text.as_deref().is_none_or(str::is_empty) && self.image.is_none() {
            return linux_clipboard_empty(app);
        }
        let board = app.clipboard();
        let image = if self.text.as_deref().is_none_or(str::is_empty) {
            board.read_image().ok()
        } else {
            None
        };
        self.matches(board.read_text().ok().as_deref(), image.as_ref())
    }

    fn matches(&self, text: Option<&str>, image: Option<&tauri::image::Image<'_>>) -> bool {
        self.text.as_deref() == text
            && match (&self.image, image) {
                (Some(old), Some(now)) => {
                    old.width() == now.width()
                        && old.height() == now.height()
                        && old.rgba() == now.rgba()
                }
                (None, None) => true,
                _ => false,
            }
    }
}

/// A missing X11 selection owner proves the clipboard is empty. Otherwise
/// require an explicit empty format list. Wait only on the insertion worker.
#[cfg(target_os = "linux")]
fn linux_clipboard_empty(app: &AppHandle) -> bool {
    use gtk::{gdk, glib::prelude::ObjectExt};
    let (tx, rx) = std::sync::mpsc::channel();
    let queued = app.run_on_main_thread(move || {
        let board = gtk::Clipboard::get(&gdk::SELECTION_CLIPBOARD);
        if board.display().is_some_and(|display| {
            display.type_().name() == "GdkX11Display"
                && gdk::selection_owner_get_for_display(&display, &gdk::SELECTION_CLIPBOARD)
                    .is_none()
        }) {
            let _ = tx.send(true);
            return;
        }
        board.request_contents(&gdk::Atom::intern("TARGETS"), move |_, data| {
            let _ = tx.send(data.targets().is_some_and(|targets| targets.is_empty()));
        });
    });
    queued.is_ok() && rx.recv_timeout(Duration::from_millis(250)).unwrap_or(false)
}

/// Finish potentially expensive conversion on the insertion worker before
/// we replace anything. GTK can then serve the saved bytes directly.
#[cfg(target_os = "linux")]
enum LinuxRestore {
    Text(String),
    Png(Vec<u8>),
    Empty,
}

#[cfg(target_os = "linux")]
impl LinuxRestore {
    fn prepare(saved: &SavedClipboard, unchanged: impl FnOnce() -> bool) -> Result<Self, String> {
        let prepared = Self::encode(saved)?;
        if !unchanged() {
            return Err("The clipboard changed while preparing to paste".into());
        }
        Ok(prepared)
    }

    fn encode(saved: &SavedClipboard) -> Result<Self, String> {
        use gtk::gdk_pixbuf::{Colorspace, Pixbuf};
        if let Some(image) = &saved.image {
            let width = i32::try_from(image.width()).map_err(|_| "Image too wide")?;
            let height = i32::try_from(image.height()).map_err(|_| "Image too tall")?;
            let stride = width.checked_mul(4).ok_or("Image too wide")?;
            if width == 0
                || height == 0
                || (stride as usize).checked_mul(height as usize) != Some(image.rgba().len())
            {
                return Err("Invalid clipboard image".into());
            }
            let pixels = Pixbuf::from_mut_slice(
                image.rgba().to_vec(),
                Colorspace::Rgb,
                true,
                8,
                width,
                height,
                stride,
            );
            return pixels
                .save_to_bufferv("png", &[])
                .map(Self::Png)
                .map_err(|e| e.to_string());
        }
        Ok(saved.text.clone().map_or(Self::Empty, Self::Text))
    }

    fn restore(self, app: &AppHandle, owner: std::sync::Weak<str>) -> Result<(), String> {
        on_main_thread(app, move |_| {
            let board = gtk::Clipboard::get(&gtk::gdk::SELECTION_CLIPBOARD);
            let png = gtk::TargetEntry::new("image/png", gtk::TargetFlags::empty(), 0);
            // Check on the GTK thread after any queued ownership changes.
            if owner.strong_count() == 0 {
                return Ok(());
            }
            match self {
                Self::Text(text) => board.set_text(&text),
                Self::Empty => board.clear(),
                Self::Png(bytes) => {
                    if !board.set_with_data(&[png], move |_, selection, _| {
                        selection.set(&selection.target(), 8, &bytes);
                    }) {
                        return Err("Could not restore clipboard image".into());
                    }
                }
            }
            Ok(())
        })?
    }
}

/// GTK drops the provider when another application takes the clipboard.
/// Keep only a weak reference on the worker: even an identical text copy
/// with different rich formats must invalidate this paste.
#[cfg(target_os = "linux")]
fn offer_text(
    contents: std::sync::Arc<str>,
    before: u64,
    change_count: impl FnOnce() -> u64,
    publish: impl FnOnce(std::sync::Arc<str>) -> bool,
) -> Result<std::sync::Weak<str>, String> {
    let owner = std::sync::Arc::downgrade(&contents);
    // Check on the GTK thread after preparation and immediately before
    // claiming the clipboard, for both temporary and final copies.
    if change_count() != before {
        return Err("Clipboard changed before copying".into());
    }
    if !publish(contents) || owner.strong_count() == 0 {
        return Err("Could not take clipboard ownership".into());
    }
    Ok(owner)
}

/// Count changes without reading clipboard data on the GTK thread. This
/// also catches a newer copy while a publication is queued for that thread.
#[cfg(target_os = "linux")]
fn linux_change_count() -> u64 {
    use gtk::glib::prelude::ObjectExt;
    use std::sync::atomic::{AtomicU64, Ordering};
    static CHANGES: AtomicU64 = AtomicU64::new(0);
    static WATCH: std::sync::Once = std::sync::Once::new();
    WATCH.call_once(|| {
        let board = gtk::Clipboard::get(&gtk::gdk::SELECTION_CLIPBOARD);
        board.connect_local("owner-change", false, |_| {
            CHANGES.fetch_add(1, Ordering::SeqCst);
            None
        });
    });
    CHANGES.load(Ordering::SeqCst)
}

#[cfg(target_os = "linux")]
fn offer_linux_text(
    app: &AppHandle,
    before: u64,
    text: &str,
) -> Result<std::sync::Weak<str>, String> {
    let text = std::sync::Arc::<str>::from(text);
    on_main_thread(app, move |_| {
        let board = gtk::Clipboard::get(&gtk::gdk::SELECTION_CLIPBOARD);
        let types = [
            "UTF8_STRING",
            "text/plain;charset=utf-8",
            "text/plain",
            "STRING",
            "TEXT",
            "COMPOUND_TEXT",
        ]
        .map(|name| gtk::TargetEntry::new(name, gtk::TargetFlags::empty(), 0));
        offer_text(text, before, linux_change_count, |contents| {
            board.set_with_data(&types, move |_, selection, _| {
                let _ = selection.set_text(&contents);
            })
        })
    })?
}

/// Capture before typing or sending. A newer user copy wins even when
/// the settings normally leave the transcript on the clipboard.
fn final_copy(app: &AppHandle) -> impl FnOnce(&str) -> Result<(), String> + '_ {
    #[cfg(not(target_os = "linux"))]
    let _ = app;
    #[cfg(any(windows, target_os = "macos"))]
    let before = crate::clipboard_watch::change_count();
    #[cfg(target_os = "linux")]
    let generation = on_main_thread(app, |_| linux_change_count());
    #[cfg(target_os = "linux")]
    let before = SavedClipboard::read(app);
    move |text| {
        #[cfg(target_os = "linux")]
        {
            if !before?.unchanged(app) {
                return Err("Clipboard changed before copying".into());
            }
            offer_linux_text(app, generation?, text)?;
        }
        #[cfg(any(windows, target_os = "macos"))]
        crate::paste_tx::copy_if_current(before, text)?;
        Ok(())
    }
}

fn check_before_paste(
    still_ours: impl Fn() -> bool,
    check_focus: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    if !still_ours() {
        return Err("The clipboard changed before pasting".into());
    }
    check_focus()?;
    if !still_ours() {
        return Err("The clipboard changed while checking focus".into());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
fn check_linux_paste<E>(
    text: &str,
    read: impl FnOnce() -> Result<String, E>,
    still_ours: impl Fn() -> bool,
    check_focus: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    // The read can block. Do it before checking focus and never use a
    // read failure to decide whether GTK still owns the clipboard.
    if !still_ours() || !read().is_ok_and(|current| current == text) {
        return Err("Could not confirm the clipboard text".into());
    }
    check_before_paste(still_ours, check_focus)
}

fn finish_clipboard_paste(
    paste_result: Result<(), String>,
    paste_delay_after_ms: u64,
    handling: ClipboardHandling,
    still_ours: impl FnOnce() -> bool,
    settle: impl FnOnce(bool),
) -> Result<(), String> {
    std::thread::sleep(Duration::from_millis(paste_delay_after_ms));
    // CopyToClipboard already has the transcript. Never write it a second
    // time: a user copy during either delay must win.
    if still_ours() {
        let restore = paste_result.is_err() || handling == ClipboardHandling::DontModify;
        settle(restore);
    }
    paste_result
}

/// Pastes text using the clipboard: saves current content, writes text, sends paste keystroke, restores clipboard.
fn paste_via_clipboard(
    text: &str,
    app_handle: &AppHandle,
    settings: &crate::settings::AppSettings,
    target: &crate::insertion::FocusedTextTargetIdentifier,
) -> Result<(), String> {
    let paste_method = &settings.paste_method;
    // The previous reliable paste may still be serving a temporary image.
    // Settle it before the fixed-delay path backs up the original copy.
    #[cfg(target_os = "macos")]
    with_enigo(app_handle, |enigo| {
        crate::paste_tx::flush(app_handle, enigo);
        Ok(())
    })?;
    #[cfg(any(windows, target_os = "macos"))]
    let (still_ours, settle) = crate::paste_tx::prepare_legacy(text)?;
    #[cfg(target_os = "linux")]
    let (still_ours, settle) = prepare_legacy(app_handle, text)?;
    std::thread::sleep(Duration::from_millis(settings.paste_delay_ms));
    #[cfg(target_os = "linux")]
    let check = || {
        check_linux_paste(
            text,
            || app_handle.clipboard().read_text(),
            &still_ours,
            || check_target(app_handle, target),
        )
    };
    #[cfg(not(target_os = "linux"))]
    let check = || check_before_paste(&still_ours, || check_target(app_handle, target));

    // Capture key injection errors so the original clipboard is restored before
    // propagating them to the caller.
    let paste_result = (|| -> Result<(), String> {
        // Send paste key combo
        #[cfg(target_os = "linux")]
        let key_combo_sent = try_send_key_combo_linux(paste_method, check)?;

        #[cfg(not(target_os = "linux"))]
        let key_combo_sent = false;

        // Fall back to enigo if no native tool handled it
        if !key_combo_sent {
            with_enigo(app_handle, |enigo| {
                check()?;
                match paste_method {
                    // The legacy path cannot detect a mistimed chord, so it keeps the
                    // conservative 100ms modifier hold.
                    PasteMethod::CtrlV => input::send_paste_ctrl_v(enigo, 100),
                    PasteMethod::CtrlShiftV => input::send_paste_ctrl_shift_v(enigo, 100),
                    PasteMethod::ShiftInsert => input::send_paste_shift_insert(enigo, 100),
                    _ => Err("Invalid paste method for clipboard paste".into()),
                }
            })?;
        }

        Ok(())
    })();

    finish_clipboard_paste(
        paste_result,
        settings.paste_delay_after_ms,
        settings.clipboard_handling,
        still_ours,
        settle,
    )
}

#[cfg(target_os = "linux")]
fn prepare_legacy<'a>(
    app_handle: &'a AppHandle,
    text: &str,
) -> Result<(impl Fn() -> bool, impl FnOnce(bool) + 'a), String> {
    let before = on_main_thread(app_handle, |_| linux_change_count())?;
    let saved = SavedClipboard::read(app_handle)?;
    let prepared = LinuxRestore::prepare(&saved, || saved.unchanged(app_handle))?;
    let owner = offer_linux_text(app_handle, before, text)?;
    let restore_owner = owner.clone();
    let still_ours = move || owner.strong_count() != 0;
    let settle = move |restore| {
        if restore {
            if let Err(error) = prepared.restore(app_handle, restore_owner) {
                log::warn!("Could not restore clipboard: {error}");
            }
        }
    };
    Ok((still_ours, settle))
}

/// Attempts to send a key combination using Linux-native tools.
/// Returns `Ok(true)` if a native tool handled it, `Ok(false)` to fall back to enigo.
#[cfg(target_os = "linux")]
fn try_send_key_combo_linux(
    paste_method: &PasteMethod,
    check: impl FnOnce() -> Result<(), String>,
) -> Result<bool, String> {
    if is_wayland() {
        // Wayland: prefer wtype (but not on KDE), then dotool, then ydotool
        // Note: wtype doesn't work on KDE (no zwp_virtual_keyboard_manager_v1 support)
        if !is_kde_wayland() && is_wtype_available() {
            info!("Using wtype for key combo");
            check()?;
            send_key_combo_via_wtype(paste_method)?;
            return Ok(true);
        }
        if is_dotool_available() {
            info!("Using dotool for key combo");
            check()?;
            send_key_combo_via_dotool(paste_method)?;
            return Ok(true);
        }
    } else if is_xdotool_available() {
        info!("Using xdotool for key combo");
        check()?;
        send_key_combo_via_xdotool(paste_method)?;
        return Ok(true);
    }
    if is_ydotool_available() {
        info!("Using ydotool for key combo");
        let syntax = detect_ydotool_key_syntax();
        check()?;
        send_key_combo_via_ydotool(paste_method, syntax)?;
        return Ok(true);
    }

    Ok(false)
}

/// Resolve all potentially slow tool probes before the final focus check.
#[cfg(target_os = "linux")]
type DirectTyper = fn(&str) -> Result<(), String>;

#[cfg(target_os = "linux")]
fn direct_typer(preferred: TypingTool) -> Result<Option<DirectTyper>, String> {
    use TypingTool::*;
    let candidates: &[TypingTool] = match preferred {
        Auto if is_kde_wayland() => &[Kwtype, Dotool, Ydotool],
        Auto if is_wayland() => &[Wtype, Dotool, Ydotool],
        Auto => &[Xdotool, Ydotool],
        _ => std::slice::from_ref(&preferred),
    };
    for tool in candidates {
        let type_text: DirectTyper = match tool {
            Wtype if is_wtype_available() => type_text_via_wtype,
            Kwtype if is_kwtype_available() => type_text_via_kwtype,
            Dotool if is_dotool_available() => type_text_via_dotool,
            Ydotool if is_ydotool_available() => type_text_via_ydotool,
            Xdotool if is_xdotool_available() => type_text_via_xdotool,
            _ => continue,
        };
        info!("Using {tool:?} for direct text input");
        return Ok(Some(type_text));
    }
    if preferred != Auto {
        return Err(format!(
            "Typing tool {preferred:?} is not available on this system"
        ));
    }
    Ok(None)
}

/// Returns the list of available typing tools on this system.
/// Always includes "auto" as the first entry.
#[cfg(target_os = "linux")]
pub fn get_available_typing_tools() -> Vec<String> {
    let mut tools = vec!["auto".to_string()];
    if is_wtype_available() {
        tools.push("wtype".to_string());
    }
    if is_kwtype_available() {
        tools.push("kwtype".to_string());
    }
    if is_dotool_available() {
        tools.push("dotool".to_string());
    }
    if is_ydotool_available() {
        tools.push("ydotool".to_string());
    }
    if is_xdotool_available() {
        tools.push("xdotool".to_string());
    }
    tools
}

/// Check if wtype is available (Wayland text input tool)
#[cfg(target_os = "linux")]
fn is_wtype_available() -> bool {
    Command::new("which")
        .arg("wtype")
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

/// Check if dotool is available (another Wayland text input tool)
#[cfg(target_os = "linux")]
fn is_dotool_available() -> bool {
    Command::new("which")
        .arg("dotool")
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

#[cfg(target_os = "linux")]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum YdotoolKeySyntax {
    Symbolic,
    RawKeycodes,
}

#[cfg(target_os = "linux")]
static YDOTOOL_KEY_SYNTAX: OnceLock<YdotoolKeySyntax> = OnceLock::new();

/// Classifies `ydotool key --help` output without relying on version or distro metadata.
#[cfg(target_os = "linux")]
fn classify_ydotool_key_syntax(help: &str) -> Option<YdotoolKeySyntax> {
    let help = help.to_ascii_lowercase();

    // Check modern markers first in case a future help message mentions the legacy syntax.
    if help.contains("syntax: <keycode>:<pressed>")
        || help.contains("[keycodes]")
        || help.contains("using raw keycodes")
    {
        Some(YdotoolKeySyntax::RawKeycodes)
    } else if help.contains("separated by plus (+)")
        || (help.contains("<key sequence>") && help.contains("alt+r"))
    {
        Some(YdotoolKeySyntax::Symbolic)
    } else {
        None
    }
}

/// Detects and caches a recognized ydotool key syntax. Unknown or failed probes are not cached,
/// allowing a transient daemon or PATH problem to recover on a later paste attempt.
#[cfg(target_os = "linux")]
fn detect_ydotool_key_syntax() -> YdotoolKeySyntax {
    ydotool_key_syntax(&YDOTOOL_KEY_SYNTAX, || {
        Command::new("ydotool").args(["key", "--help"]).output()
    })
}

#[cfg(target_os = "linux")]
fn ydotool_key_syntax(
    cache: &OnceLock<YdotoolKeySyntax>,
    probe: impl FnOnce() -> std::io::Result<std::process::Output>,
) -> YdotoolKeySyntax {
    if let Some(syntax) = cache.get() {
        return *syntax;
    }

    match probe() {
        Ok(output) => {
            // ydotool 0.x writes help to stderr and its exit status varies by build.
            let mut help = String::from_utf8_lossy(&output.stdout).into_owned();
            if !help.is_empty() && !output.stderr.is_empty() {
                help.push('\n');
            }
            help.push_str(&String::from_utf8_lossy(&output.stderr));

            if let Some(syntax) = classify_ydotool_key_syntax(&help) {
                *cache.get_or_init(|| {
                    info!("Detected ydotool key syntax: {:?}", syntax);
                    syntax
                })
            } else {
                // Preserve TalkMate's existing behavior and compatibility with current ydotool.
                log::warn!(
                    "Could not recognize ydotool key --help output (exit status {:?}); using raw-keycode syntax",
                    output.status.code()
                );
                YdotoolKeySyntax::RawKeycodes
            }
        }
        Err(error) => {
            log::warn!(
                "Could not query ydotool key syntax: {}; using raw-keycode syntax",
                error
            );
            YdotoolKeySyntax::RawKeycodes
        }
    }
}

/// Check if ydotool is available (uinput-based, works on both Wayland and X11)
#[cfg(target_os = "linux")]
fn is_ydotool_available() -> bool {
    Command::new("which")
        .arg("ydotool")
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

#[cfg(target_os = "linux")]
fn is_xdotool_available() -> bool {
    Command::new("which")
        .arg("xdotool")
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

/// Check if kwtype is available (KDE Wayland virtual keyboard input tool)
#[cfg(target_os = "linux")]
fn is_kwtype_available() -> bool {
    Command::new("which")
        .arg("kwtype")
        .output()
        .map(|output| output.status.success())
        .unwrap_or(false)
}

/// Type text directly via wtype on Wayland.
#[cfg(target_os = "linux")]
fn type_text_via_wtype(text: &str) -> Result<(), String> {
    let output = Command::new("wtype")
        .arg("--") // Protect against text starting with -
        .arg(text)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|e| format!("Failed to execute wtype: {}", e))?;

    if !output.status.success() {
        return Err(format!("wtype typing failed with {}", output.status));
    }

    Ok(())
}

/// Type text directly via xdotool on X11.
#[cfg(target_os = "linux")]
fn type_text_via_xdotool(text: &str) -> Result<(), String> {
    let output = Command::new("xdotool")
        .arg("type")
        .arg("--clearmodifiers")
        .arg("--")
        .arg(text)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|e| format!("Failed to execute xdotool: {}", e))?;

    // `--clearmodifiers` restores the modifiers that were held when xdotool
    // started. If the user releases one while xdotool is typing, that synthetic
    // restore can leave the modifier latched on the XTEST keyboard.
    // Release both sides of TalkMate's supported push-style modifiers to clear any
    // stale restore. Lock keys are intentionally excluded because key events
    // toggle them.
    //
    // The release is unconditional, so it can make a modifier that is still
    // physically held appear released until the next physical event. This is
    // preferable to leaving a synthetic modifier latched system-wide.
    //
    // Clean up before checking the typing status because xdotool may have
    // changed modifier state before returning an error. Cleanup remains
    // best-effort because the text may already have been partially or fully
    // typed, but failures are logged so they can be diagnosed.
    match Command::new("xdotool")
        .arg("keyup")
        .args([
            "Control_L",
            "Control_R",
            "Shift_L",
            "Shift_R",
            "Alt_L",
            "Alt_R",
            "Super_L",
            "Super_R",
        ])
        .output()
    {
        Ok(cleanup_output) if !cleanup_output.status.success() => {
            let stderr = String::from_utf8_lossy(&cleanup_output.stderr);
            log::warn!(
                "xdotool modifier cleanup failed with status {:?}: {}",
                cleanup_output.status.code(),
                stderr.trim()
            );
        }
        Err(error) => log::warn!("Failed to execute xdotool modifier cleanup: {}", error),
        _ => {}
    }

    if !output.status.success() {
        return Err(format!("xdotool typing failed with {}", output.status));
    }

    Ok(())
}

/// dotool reads one command per line. Reject the entire entry before
/// spawning it so Copy fallback never follows a partially typed first line.
#[cfg(target_os = "linux")]
fn dotool_text_command(text: &str) -> Result<String, String> {
    if text.contains(['\r', '\n', '\0']) {
        return Err("dotool requires a single line of text".into());
    }
    Ok(format!("type {text}\n"))
}

/// Type text directly via dotool (works on both Wayland and X11 via uinput).
#[cfg(target_os = "linux")]
fn type_text_via_dotool(text: &str) -> Result<(), String> {
    use std::io::Write;
    use std::process::Stdio;

    let command = dotool_text_command(text)?;
    let mut child = Command::new("dotool")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Failed to spawn dotool: {}", e))?;

    let written = child
        .stdin
        .take()
        .ok_or_else(|| "No dotool input pipe".to_string())
        .and_then(|mut stdin| {
            stdin
                .write_all(command.as_bytes())
                .map_err(|e| format!("Failed to write to dotool stdin: {e}"))
        });
    let output = child
        .wait_with_output()
        .map_err(|e| format!("Failed to wait for dotool: {}", e))?;
    written?;

    if !output.status.success() {
        return Err(format!("dotool typing failed with {}", output.status));
    }

    Ok(())
}

/// Type text directly via ydotool (uinput-based, requires ydotoold daemon).
#[cfg(target_os = "linux")]
fn type_text_via_ydotool(text: &str) -> Result<(), String> {
    let output = Command::new("ydotool")
        .arg("type")
        .arg("--")
        .arg(text)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|e| format!("Failed to execute ydotool: {}", e))?;

    if !output.status.success() {
        return Err(format!("ydotool typing failed with {}", output.status));
    }

    Ok(())
}

/// Type text directly via kwtype (KDE Wayland virtual keyboard, uses KDE Fake Input protocol).
#[cfg(target_os = "linux")]
fn type_text_via_kwtype(text: &str) -> Result<(), String> {
    let output = Command::new("kwtype")
        .arg("--")
        .arg(text)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .output()
        .map_err(|e| format!("Failed to execute kwtype: {}", e))?;

    if !output.status.success() {
        return Err(format!("kwtype typing failed with {}", output.status));
    }

    Ok(())
}

/// Send a key combination (e.g., Ctrl+V) via wtype on Wayland.
#[cfg(target_os = "linux")]
fn send_key_combo_via_wtype(paste_method: &PasteMethod) -> Result<(), String> {
    let args: Vec<&str> = match paste_method {
        PasteMethod::CtrlV => vec!["-M", "ctrl", "-k", "v", "-m", "ctrl"],
        PasteMethod::ShiftInsert => vec!["-M", "shift", "-k", "Insert", "-m", "shift"],
        PasteMethod::CtrlShiftV => vec![
            "-M", "ctrl", "-M", "shift", "-k", "v", "-m", "shift", "-m", "ctrl",
        ],
        _ => return Err("Unsupported paste method".into()),
    };

    let output = Command::new("wtype")
        .args(&args)
        .output()
        .map_err(|e| format!("Failed to execute wtype: {}", e))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("wtype failed: {}", stderr));
    }

    Ok(())
}

/// Send a key combination (e.g., Ctrl+V) via dotool.
#[cfg(target_os = "linux")]
fn send_key_combo_via_dotool(paste_method: &PasteMethod) -> Result<(), String> {
    let command;
    match paste_method {
        PasteMethod::CtrlV => command = "echo key ctrl+v | dotool",
        PasteMethod::ShiftInsert => command = "echo key shift+insert | dotool",
        PasteMethod::CtrlShiftV => command = "echo key ctrl+shift+v | dotool",
        _ => return Err("Unsupported paste method".into()),
    }
    use std::process::Stdio;
    let status = Command::new("sh")
        .arg("-c")
        .arg(command)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| format!("Failed to execute dotool: {}", e))?;
    if !status.success() {
        return Err("dotool failed".into());
    }

    Ok(())
}

#[cfg(target_os = "linux")]
fn ydotool_key_args(
    paste_method: &PasteMethod,
    syntax: YdotoolKeySyntax,
) -> Result<&'static [&'static str], String> {
    let args = match (paste_method, syntax) {
        (PasteMethod::CtrlV, YdotoolKeySyntax::Symbolic) => &["key", "ctrl+v"][..],
        (PasteMethod::CtrlShiftV, YdotoolKeySyntax::Symbolic) => &["key", "ctrl+shift+v"][..],
        (PasteMethod::ShiftInsert, YdotoolKeySyntax::Symbolic) => &["key", "shift+insert"][..],
        (PasteMethod::CtrlV, YdotoolKeySyntax::RawKeycodes) => {
            &["key", "29:1", "47:1", "47:0", "29:0"][..]
        }
        (PasteMethod::CtrlShiftV, YdotoolKeySyntax::RawKeycodes) => {
            &["key", "29:1", "42:1", "47:1", "47:0", "42:0", "29:0"][..]
        }
        (PasteMethod::ShiftInsert, YdotoolKeySyntax::RawKeycodes) => {
            &["key", "42:1", "110:1", "110:0", "42:0"][..]
        }
        _ => return Err("Unsupported paste method".into()),
    };

    Ok(args)
}

/// Send a key combination (e.g., Ctrl+V) via ydotool (requires ydotoold daemon).
#[cfg(target_os = "linux")]
fn send_key_combo_via_ydotool(
    paste_method: &PasteMethod,
    syntax: YdotoolKeySyntax,
) -> Result<(), String> {
    let args = ydotool_key_args(paste_method, syntax)?;

    let output = Command::new("ydotool")
        .args(args)
        .output()
        .map_err(|e| format!("Failed to execute ydotool: {}", e))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("ydotool failed: {}", stderr));
    }

    Ok(())
}

/// Send a key combination (e.g., Ctrl+V) via xdotool on X11.
#[cfg(target_os = "linux")]
fn send_key_combo_via_xdotool(paste_method: &PasteMethod) -> Result<(), String> {
    let key_combo = match paste_method {
        PasteMethod::CtrlV => "ctrl+v",
        PasteMethod::CtrlShiftV => "ctrl+shift+v",
        PasteMethod::ShiftInsert => "shift+Insert",
        _ => return Err("Unsupported paste method".into()),
    };

    let output = Command::new("xdotool")
        .arg("key")
        .arg("--clearmodifiers")
        .arg(key_combo)
        .output()
        .map_err(|e| format!("Failed to execute xdotool: {}", e))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("xdotool failed: {}", stderr));
    }

    Ok(())
}

/// Pastes text by invoking an external script.
/// The script receives the text to paste as a single argument.
fn paste_via_external_script(text: &str, script_path: &str) -> Result<(), String> {
    info!("Pasting via external script: {}", script_path);

    // Scripts may echo the dictated text on either stream. Keep only the exit
    // status so their output cannot be copied into a paste-failure log.
    let status = Command::new(script_path)
        .arg(text)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map_err(|e| format!("Failed to execute external script '{}': {}", script_path, e))?;

    if !status.success() {
        return Err(format!(
            "External script '{}' failed with {}",
            script_path, status
        ));
    }

    Ok(())
}

/// Types text directly by simulating individual key presses.
fn paste_direct(
    text: &str,
    app_handle: &AppHandle,
    target: &crate::insertion::FocusedTextTargetIdentifier,
    #[cfg(target_os = "linux")] typing_tool: TypingTool,
) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    if let Some(type_text) = direct_typer(typing_tool)? {
        check_target(app_handle, target)?;
        return type_text(text);
    }
    with_enigo(app_handle, |enigo| {
        check_target(app_handle, target)?;
        input::paste_text_direct(enigo, text)
    })
}

fn send_return_key(enigo: &mut Enigo, key_type: AutoSubmitKey) -> Result<(), String> {
    match key_type {
        AutoSubmitKey::Enter => {
            enigo
                .key(Key::Return, Direction::Press)
                .map_err(|e| format!("Failed to press Return key: {}", e))?;
            enigo
                .key(Key::Return, Direction::Release)
                .map_err(|e| format!("Failed to release Return key: {}", e))?;
        }
        AutoSubmitKey::CtrlEnter => {
            enigo
                .key(Key::Control, Direction::Press)
                .map_err(|e| format!("Failed to press Control key: {}", e))?;
            enigo
                .key(Key::Return, Direction::Press)
                .map_err(|e| format!("Failed to press Return key: {}", e))?;
            enigo
                .key(Key::Return, Direction::Release)
                .map_err(|e| format!("Failed to release Return key: {}", e))?;
            enigo
                .key(Key::Control, Direction::Release)
                .map_err(|e| format!("Failed to release Control key: {}", e))?;
        }
        AutoSubmitKey::CmdEnter => {
            enigo
                .key(Key::Meta, Direction::Press)
                .map_err(|e| format!("Failed to press Meta/Cmd key: {}", e))?;
            enigo
                .key(Key::Return, Direction::Press)
                .map_err(|e| format!("Failed to press Return key: {}", e))?;
            enigo
                .key(Key::Return, Direction::Release)
                .map_err(|e| format!("Failed to release Return key: {}", e))?;
            enigo
                .key(Key::Meta, Direction::Release)
                .map_err(|e| format!("Failed to release Meta/Cmd key: {}", e))?;
        }
    }

    Ok(())
}

fn should_send_auto_submit(auto_submit: bool, paste_method: PasteMethod) -> bool {
    auto_submit && paste_method != PasteMethod::None
}

/// A native draft already contains the verified final text. Only apply
/// the user's post-insertion choices, never a second paste.
pub(crate) fn after_draft(
    app: &AppHandle,
    text: &str,
    send: bool,
    original: &crate::insertion::FocusedTextTargetIdentifier,
    confirmed: impl FnOnce() -> bool,
) -> Result<(), String> {
    let settings = get_settings(app);
    let copy = (settings.clipboard_handling == ClipboardHandling::CopyToClipboard)
        .then(|| final_copy(app));
    if should_send_auto_submit(send, settings.paste_method) {
        if let Err(error) = with_enigo(app, |enigo| {
            submit_at_target(app, enigo, settings.auto_submit_key, original, confirmed)
        }) {
            log::warn!("Draft inserted, but auto-submit was skipped: {error}");
        }
    }
    if let Some(copy) = copy {
        copy(text)?;
    }
    Ok(())
}

/// Pastes `text` at the cursor. `send` presses the send key after it, which
/// only a dictation asks for. Windows reliable pastes return a receipt
/// for the caller to await without blocking the main thread.
pub fn paste(
    text: String,
    app_handle: AppHandle,
    send: bool,
    target: &crate::insertion::FocusedInsertionSnapshot,
) -> Result<Option<crate::paste_tx::ReadReceipt>, String> {
    let settings = get_settings(&app_handle);
    paste_with_settings(text, app_handle, send, target, settings)
}

fn needs_final_copy(method: PasteMethod, handling: ClipboardHandling) -> bool {
    handling == ClipboardHandling::CopyToClipboard
        && matches!(
            method,
            PasteMethod::Direct | PasteMethod::ExternalScript | PasteMethod::None
        )
}

/// A recovery prompt after successful typing could insert or send twice.
/// When paste is off, copying is the only delivery and its error matters.
fn final_copy_result(method: PasteMethod, result: Result<(), String>) -> Result<(), String> {
    if method == PasteMethod::None {
        return result;
    }
    if let Err(error) = result {
        log::warn!("Text delivered, but the optional clipboard copy failed: {error}");
    }
    Ok(())
}

pub(crate) fn paste_with_settings(
    text: String,
    app_handle: AppHandle,
    send: bool,
    target: &crate::insertion::FocusedInsertionSnapshot,
    settings: crate::settings::AppSettings,
) -> Result<Option<crate::paste_tx::ReadReceipt>, String> {
    let paste_method = settings.paste_method;
    let paste_delay_ms = settings.paste_delay_ms;
    let paste_delay_after_ms = settings.paste_delay_after_ms;

    info!(
        "Using paste method: {:?}, delay before: {}ms, delay after: {}ms",
        paste_method, paste_delay_ms, paste_delay_after_ms
    );

    // Only the receipt-sequenced paste can tell whether the target read it.
    let receipts = cfg!(target_os = "windows")
        && settings.reliable_paste
        && matches!(
            paste_method,
            PasteMethod::CtrlV | PasteMethod::CtrlShiftV | PasteMethod::ShiftInsert
        );
    if target.unverified && !receipts {
        return Err("This paste method cannot confirm an unverified text field".into());
    }

    // Only methods that didn't already publish the transcript need a final copy.
    let copy_after = needs_final_copy(paste_method, settings.clipboard_handling)
        .then(|| final_copy(&app_handle));

    // Perform the paste operation
    match paste_method {
        PasteMethod::None => {
            info!("PasteMethod::None selected - skipping paste action");
        }
        PasteMethod::Direct => {
            paste_direct(
                &text,
                &app_handle,
                &target.target_identifier,
                #[cfg(target_os = "linux")]
                settings.typing_tool,
            )?;
        }
        PasteMethod::CtrlV | PasteMethod::CtrlShiftV | PasteMethod::ShiftInsert => {
            // A timer can expire before the target reads the transcript.
            // Wait for the read before restoring the clipboard.
            // Only setup failures fall through to legacy paste. Once published,
            // return the injection result so a failed chord reaches copy fallback
            // without risking a duplicate paste. Clipboard settlement stays async.
            #[cfg(any(target_os = "macos", target_os = "windows"))]
            if settings.reliable_paste {
                let reliable_result = with_enigo(&app_handle, |enigo| {
                    crate::paste_tx::try_reliable_paste(
                        &text,
                        &app_handle,
                        &paste_method,
                        enigo,
                        send,
                        settings.auto_submit_key,
                        settings.clipboard_handling,
                        target,
                    )
                });
                match reliable_result {
                    Ok(paste) => return paste.injection_result.map(|()| paste.receipt),
                    // Legacy paste cannot tell whether the target read it.
                    Err(e) if target.unverified => {
                        return Err(format!("Reliable paste unavailable: {e}"))
                    }
                    Err(e) => {
                        log::warn!("Reliable paste unavailable ({e}); falling back to legacy paste")
                    }
                }
            }
            paste_via_clipboard(&text, &app_handle, &settings, &target.target_identifier)?
        }
        PasteMethod::ExternalScript => {
            let script_path = settings
                .external_script_path
                .as_ref()
                .filter(|p| !p.is_empty())
                .ok_or("External script path is not configured")?;
            check_target(&app_handle, &target.target_identifier)?;
            paste_via_external_script(&text, script_path)?;
        }
    }

    if should_send_auto_submit(send, paste_method) {
        std::thread::sleep(Duration::from_millis(50));
        if let Err(error) = with_enigo(&app_handle, |enigo| {
            submit_at_target(
                &app_handle,
                enigo,
                settings.auto_submit_key,
                &target.target_identifier,
                || true,
            )
        }) {
            log::warn!("Paste succeeded, but auto-submit failed: {error}");
        }
    }

    if let Some(copy) = copy_after {
        final_copy_result(paste_method, copy(&text))?;
    }

    Ok(None)
}

/// Direct typing can turn a newline into a real Return key in a chat.
/// Paste the text as one clipboard item instead, without changing settings.
#[cfg(any(target_os = "macos", windows))]
fn draw_text_method(method: PasteMethod) -> PasteMethod {
    match method {
        PasteMethod::Direct => PasteMethod::CtrlV,
        other => other,
    }
}

/// The paste keys for a screenshot. Ctrl+Shift+V pastes plain text only, and
/// neither typing nor a script carries a screenshot.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn image_paste_method(paste_method: PasteMethod) -> Result<PasteMethod, &'static str> {
    match paste_method {
        PasteMethod::CtrlV | PasteMethod::CtrlShiftV | PasteMethod::Direct => {
            Ok(PasteMethod::CtrlV)
        }
        // macOS has no Insert key.
        PasteMethod::ShiftInsert if cfg!(target_os = "macos") => Ok(PasteMethod::CtrlV),
        PasteMethod::ShiftInsert => Ok(PasteMethod::ShiftInsert),
        PasteMethod::None => Err("Paste is turned off"),
        PasteMethod::ExternalScript => Err("A paste script cannot paste screenshots"),
    }
}

/// Check the actual field each time. Two chats or browser tabs can share
/// a process, and a screenshot can contain private information.
fn verified_target(
    focused: Option<crate::insertion::FocusedInsertionSnapshot>,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
) -> Result<crate::insertion::FocusedInsertionSnapshot, &'static str> {
    focused
        .filter(|s| !s.secure && !s.unverified && &s.target_identifier == expected)
        .ok_or("The original text field is not focused")
}

fn check_target(
    app: &AppHandle,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
) -> Result<(), String> {
    check_paste_target(app, expected, false)
}

pub(crate) fn check_paste_target(
    app: &AppHandle,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
    allow_unverified: bool,
) -> Result<(), String> {
    let focused = app
        .state::<std::sync::Arc<crate::insertion::FocusedInsertionService>>()
        .capture(false)
        .map_err(|error| error.to_string())?;
    // Only ordinary Windows text paste can use an initially unverified
    // editor. It still requires the same non-private target and a receipt.
    if allow_unverified
        && focused
            .as_ref()
            .is_some_and(|s| !s.secure && &s.target_identifier == expected)
    {
        return Ok(());
    }
    verified_target(focused, expected)?;
    Ok(())
}

pub(crate) fn submit_at_target(
    app: &AppHandle,
    enigo: &mut Enigo,
    key: AutoSubmitKey,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
    confirmed: impl FnOnce() -> bool,
) -> Result<(), String> {
    submit_if_current(
        expected,
        confirmed,
        || {
            app.state::<std::sync::Arc<crate::insertion::FocusedInsertionService>>()
                .capture(false)
                .map_err(|error| error.to_string())
        },
        || {
            if input::paste_modifiers_held() {
                return Err("A hotkey is still held".into());
            }
            send_return_key(enigo, key)
        },
    )
}

fn submit_if_current(
    expected: &crate::insertion::FocusedTextTargetIdentifier,
    confirmed: impl FnOnce() -> bool,
    capture: impl FnOnce() -> Result<Option<crate::insertion::FocusedInsertionSnapshot>, String>,
    send: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    // The final draft read can return matching text after focus has moved.
    // Capture the keyboard destination only once that read is complete.
    if !confirmed() {
        return Ok(());
    }
    verified_target(capture()?, expected)?;
    send()
}

#[cfg(any(target_os = "macos", windows))]
fn capture_draw_target(
    app: &AppHandle,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
    current: &Current,
) -> Result<crate::insertion::FocusedInsertionSnapshot, String> {
    let focused = app
        .state::<std::sync::Arc<crate::insertion::FocusedInsertionService>>()
        .capture(false)
        .ok()
        .flatten();
    if !current.valid(app) {
        return Err("The paste was cancelled".into());
    }
    verified_target(focused, expected).map_err(Into::into)
}

/// Whether the paste is still wanted: the dictation was not cancelled and
/// nothing newer started.
#[cfg(any(target_os = "macos", windows))]
#[derive(Clone)]
pub(crate) struct Current {
    pub generation: u64,
    pub copy: Option<std::sync::Arc<crate::draw::copied::Paste>>,
}

#[cfg(any(target_os = "macos", windows))]
impl Current {
    pub fn new(generation: u64) -> Self {
        Self {
            generation,
            copy: None,
        }
    }

    pub fn valid(&self, app: &AppHandle) -> bool {
        if self
            .copy
            .as_ref()
            .is_some_and(|paste| !paste.current() || !paste.same_foreground())
        {
            return false;
        }
        !app.state::<std::sync::Arc<crate::managers::audio::AudioRecordingManager>>()
            .was_cancelled_since(self.generation)
    }
}

/// A key still held from a shortcut would turn the paste keys into another
/// shortcut. Waits a moment for the keys to come up. Call off the main thread.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn wait_for_paste_modifiers() -> Result<(), String> {
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while input::paste_modifiers_held() {
        if std::time::Instant::now() >= deadline {
            return Err("A hotkey is still held".into());
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    Ok(())
}

/// Runs `f` on the main thread and waits for it. GTK publishes there,
/// while Linux clipboard reads remain on the insertion worker.
fn on_main_thread<T: Send + 'static>(
    app_handle: &AppHandle,
    f: impl FnOnce(&AppHandle) -> T + Send + 'static,
) -> Result<T, String> {
    let (sender, receiver) = std::sync::mpsc::channel();
    let handle = app_handle.clone();
    app_handle
        .run_on_main_thread(move || {
            let _ = sender.send(f(&handle));
        })
        .map_err(|error| format!("Failed to run paste on main thread: {error}"))?;
    receiver
        .recv()
        .map_err(|_| "The paste did not run on the main thread".to_string())
}

/// Waits for a Windows paste to report whether the target read it.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn wait_for_read(mut receipt: crate::paste_tx::ReadReceipt) -> Result<(), String> {
    use tokio::sync::oneshot::error::TryRecvError;
    loop {
        match receipt.try_recv() {
            Ok(true) => return Ok(()),
            Ok(false) => return Err("The app did not read the clipboard".into()),
            // A newer paste replaced this one. Its own result is reported
            // there, so this one asks for no recovery.
            Err(TryRecvError::Closed) => return Ok(()),
            Err(TryRecvError::Empty) => std::thread::sleep(Duration::from_millis(15)),
        }
    }
}

/// Publish an image on the main thread. Wait for the read off that thread.
#[cfg(any(target_os = "macos", windows))]
fn paste_screenshot(
    app_handle: &AppHandle,
    image: crate::paste_tx::Image,
    paste_method: PasteMethod,
    expected: &crate::insertion::FocusedTextTargetIdentifier,
    current: &Current,
) -> Result<
    (
        std::sync::Arc<std::sync::Mutex<crate::paste_tx::TxState>>,
        bool,
    ),
    String,
> {
    #[cfg(target_os = "macos")]
    let mut disabled = false;
    let (paste, state) = with_enigo(app_handle, |enigo| {
        capture_draw_target(app_handle, expected, current)?;
        crate::paste_tx::paste_image(image, app_handle, &paste_method, enigo, expected, || {
            #[cfg(target_os = "macos")]
            if current.copy.is_some() {
                let enabled =
                    crate::insertion::image_paste_enabled(expected).map_err(|e| e.to_string())?;
                if !current.valid(app_handle) {
                    return Err("The paste was cancelled".into());
                }
                if !enabled {
                    disabled = true;
                    return Err("Paste is disabled for an image".into());
                }
                return Ok(());
            }
            capture_draw_target(app_handle, expected, current).map(drop)
        })
    })?;
    #[cfg(target_os = "macos")]
    if disabled {
        return Ok((state, false));
    }
    paste.injection_result?;
    Ok((state, true))
}

/// How far a paste with screenshots got before it stopped.
#[cfg(any(target_os = "macos", windows))]
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct PartialPaste {
    /// The screenshots that are in the app, from the first.
    pub pasted: usize,
    pub reason: String,
}

/// Only a verified non-private field receives a sequence of pictures.
/// A manual paste into a canvas or file manager can use its native formats.
#[cfg(any(target_os = "macos", windows))]
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum DrawTarget {
    Field(crate::insertion::FocusedTextTargetIdentifier),
    Unverified(crate::insertion::FocusedTextTargetIdentifier),
    Private(crate::insertion::FocusedTextTargetIdentifier),
    NoField,
    Unavailable,
}

#[cfg(any(target_os = "macos", windows))]
impl DrawTarget {
    fn allows_native_paste(&self) -> bool {
        matches!(self, Self::NoField | Self::Field(_))
    }

    pub fn capture(app: &AppHandle) -> Self {
        Self::from_capture(
            app.state::<std::sync::Arc<crate::insertion::FocusedInsertionService>>()
                .capture(false),
        )
    }

    pub(crate) fn from_capture(
        result: anyhow::Result<Option<crate::insertion::FocusedInsertionSnapshot>>,
    ) -> Self {
        match result {
            Ok(Some(field)) if field.secure => Self::Private(field.target_identifier),
            Ok(Some(field)) if field.unverified => Self::Unverified(field.target_identifier),
            Ok(Some(field)) => Self::Field(field.target_identifier),
            Ok(None) => Self::NoField,
            Err(_) => Self::Unavailable,
        }
    }
}

/// The user explicitly pressed Paste. If the app is not a text editor,
/// or ignored the first picture, let it choose from the original formats.
/// Never replay after a partial paste or a change of destination.
#[cfg(any(target_os = "macos", windows))]
fn paste_original_copy(
    app: &AppHandle,
    current: Current,
    target: DrawTarget,
    unread: Option<std::sync::Arc<std::sync::Mutex<crate::paste_tx::TxState>>>,
) -> Result<(), String> {
    if !target.allows_native_paste() {
        return Err("The paste destination could not be verified".into());
    }
    wait_for_paste_modifiers()?;
    on_main_thread(app, move |app| {
        if !current.valid(app) {
            return Err("The paste was cancelled".into());
        }
        with_enigo(app, |enigo| {
            if let Some(state) = unread {
                crate::paste_tx::confirm_unread_after_flush(&state, || {
                    crate::paste_tx::flush(app, enigo);
                })?;
            }
            if DrawTarget::capture(app) != target || !current.valid(app) {
                return Err("The paste destination changed".into());
            }
            crate::paste_tx::send_chord(enigo, &PasteMethod::CtrlV)
        })
    })?
}

/// Pastes a dictation with screenshots into the field it was meant for:
/// each screenshot in order, then the text, which refers to them by number.
/// Blocks until the app read every paste, so call it off the main thread.
///
/// Before each paste that field must still have focus. The next paste waits
/// until the app read the one before, and each paste puts back what was on
/// the clipboard, unless something newer was copied. The first paste that
/// fails stops the rest, so nothing is pasted twice or out of order.
///
/// `send` presses the send key once everything is in, never after a
/// partial paste.
#[cfg(any(target_os = "macos", target_os = "windows"))]
pub(crate) fn paste_with_screenshots(
    app: &AppHandle,
    text: String,
    images: &[std::path::PathBuf],
    target: DrawTarget,
    send: bool,
    current: Current,
) -> Result<(), PartialPaste> {
    let stopped = |reason: String| PartialPaste { pasted: 0, reason };
    let DrawTarget::Field(target) = target else {
        return if current.copy.is_some() {
            paste_original_copy(app, current, target, None).map_err(stopped)
        } else {
            Err(stopped("No text field is focused".into()))
        };
    };
    let text = text.trim().to_string();
    let mut settings = get_settings(app);
    settings.paste_method = draw_text_method(settings.paste_method);
    if current.copy.is_some() {
        // A manual Ctrl+V should leave the whole copy ready to paste again,
        // even when automatic dictation normally leaves just the transcript.
        settings.paste_method = PasteMethod::CtrlV;
        settings.reliable_paste = true;
        settings.clipboard_handling = ClipboardHandling::DontModify;
    }
    let paste_method = settings.paste_method;
    if images.is_empty() && text.is_empty() {
        return Err(stopped("Nothing to paste".into()));
    }
    let image_method = if images.is_empty() {
        PasteMethod::CtrlV
    } else {
        image_paste_method(paste_method).map_err(|reason| stopped(reason.into()))?
    };
    let mut first_unread = None;
    let paste_image = |index: usize| -> Result<(), String> {
        let number = index + 1;
        let image = std::fs::read(&images[index])
            .map_err(|error| error.to_string())
            .and_then(crate::paste_tx::Image::from_png)?;
        wait_for_paste_modifiers()?;
        let expected = target.clone();
        let check = current.clone();
        let (state, sent) = on_main_thread(app, move |app| {
            paste_screenshot(app, image, image_method, &expected, &check)
        })
        .and_then(|pasted| pasted)?;
        // A plain text field ignores images.
        if !sent || !crate::paste_tx::wait_for_step(&state, crate::paste_tx::IMAGE_READ_WAIT)? {
            if index == 0 {
                first_unread = Some(state);
            }
            return Err(format!("Screenshot {number} was not read"));
        }
        info!("Pasted screenshot {number} of {}", images.len());
        Ok(())
    };
    let paste_text = |send: bool| -> Result<(), String> {
        wait_for_paste_modifiers()?;
        let after_screenshot = !images.is_empty();
        let check = current.clone();
        let expected = target.clone();
        let receipt = on_main_thread(app, move |app| {
            if after_screenshot {
                if !check.valid(app) {
                    return Err("The paste was cancelled".into());
                }
                // An image-only clipboard can disable Paste in a Mac terminal.
                // Restore before checking whether the field accepts text.
                with_enigo(app, |enigo| {
                    crate::paste_tx::flush(app, enigo);
                    Ok(())
                })?;
            }
            let target = capture_draw_target(app, &expected, &check)?;
            if text.is_empty() {
                // Only the screenshots: send once they are all in.
                if send && paste_method != PasteMethod::None {
                    with_enigo(app, |enigo| {
                        submit_at_target(app, enigo, settings.auto_submit_key, &expected, || true)
                    })?;
                }
                return Ok(None);
            }
            let text =
                crate::insertion::TextInsertionFormatter::prepare(&text, target.context.as_ref());
            paste_with_settings(text, app.clone(), send, &target, settings)
        })
        .and_then(|pasted| pasted)?;
        match receipt {
            Some(receipt) => wait_for_read(receipt),
            None => Ok(()),
        }
    };
    let result = paste_in_order(images.len(), send, paste_image, paste_text);
    if first_unread.is_some() && current.copy.is_some() {
        return paste_original_copy(app, current, DrawTarget::Field(target), first_unread)
            .map_err(stopped);
    }
    result
}

/// Pastes each screenshot, then the text. The first step that fails stops
/// the rest, and only the last step, after every screenshot is in, may send.
#[cfg(any(target_os = "macos", target_os = "windows"))]
fn paste_in_order(
    images: usize,
    send: bool,
    mut image: impl FnMut(usize) -> Result<(), String>,
    text: impl FnOnce(bool) -> Result<(), String>,
) -> Result<(), PartialPaste> {
    for index in 0..images {
        image(index).map_err(|reason| PartialPaste {
            pasted: index,
            reason,
        })?;
    }
    text(send).map_err(|reason| PartialPaste {
        pasted: images,
        reason,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[cfg(unix)]
    #[test]
    fn external_script_receives_text_but_failure_does_not_echo_it() {
        use std::os::unix::fs::PermissionsExt;

        let directory = tempfile::tempdir().unwrap();
        let script = directory.path().join("paste.sh");
        std::fs::write(
            &script,
            "#!/bin/sh\nprintf '%s' \"$1\"\nprintf '%s' \"$1\" >&2\n[ \"$1\" = 'private dictated text' ] && exit 7\nexit 9\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o700)).unwrap();

        let error = paste_via_external_script("private dictated text", script.to_str().unwrap())
            .unwrap_err();
        assert!(error.contains("exit status: 7"), "{error}");
        assert!(!error.contains("private dictated text"));
    }

    #[cfg(target_os = "linux")]
    const YDOTOOL_0_1_8_HELP: &str = r#"
Usage: key [--delay <ms>] [--key-delay <ms>] [--repeat <times>] [--repeat-delay <ms>] <key sequence> ...
Each key sequence can be any number of modifiers and keys, separated by plus (+)
For example: alt+r Alt+F4 CTRL+alt+f3 aLT+1+2+3 ctrl+Backspace
"#;

    #[cfg(target_os = "linux")]
    const YDOTOOL_1_0_4_HELP: &str = r#"
Usage: key [OPTION]... [KEYCODES]...
Since there's no way to know how many keyboard layouts are there in the world,
we're using raw keycodes now.
Syntax: <keycode>:<pressed>
e.g. 28:1 28:0 means pressing on the Enter button on a standard US keyboard.
"#;

    #[cfg(target_os = "linux")]
    #[test]
    fn classifies_ydotool_0_1_8_symbolic_help() {
        assert_eq!(
            classify_ydotool_key_syntax(YDOTOOL_0_1_8_HELP),
            Some(YdotoolKeySyntax::Symbolic)
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn classifies_ydotool_1_0_4_raw_keycode_help() {
        assert_eq!(
            classify_ydotool_key_syntax(YDOTOOL_1_0_4_HELP),
            Some(YdotoolKeySyntax::RawKeycodes)
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn unknown_ydotool_help_falls_back_to_raw_keycodes() {
        use std::os::unix::process::ExitStatusExt;
        let cache = OnceLock::new();
        let probe = |stderr: &str| {
            ydotool_key_syntax(&cache, || {
                Ok(std::process::Output {
                    status: std::process::ExitStatus::from_raw(256),
                    stdout: Vec::new(),
                    stderr: stderr.as_bytes().to_vec(),
                })
            })
        };
        assert_eq!(
            probe("unrecognized help output"),
            YdotoolKeySyntax::RawKeycodes
        );
        assert_eq!(
            ydotool_key_syntax(&cache, || Err(std::io::ErrorKind::NotFound.into())),
            YdotoolKeySyntax::RawKeycodes
        );
        assert_eq!(probe(YDOTOOL_0_1_8_HELP), YdotoolKeySyntax::Symbolic);
        assert_eq!(probe(""), YdotoolKeySyntax::Symbolic);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn generates_symbolic_ydotool_arguments_for_all_paste_methods() {
        assert_eq!(
            ydotool_key_args(&PasteMethod::CtrlV, YdotoolKeySyntax::Symbolic).unwrap(),
            ["key", "ctrl+v"]
        );
        assert_eq!(
            ydotool_key_args(&PasteMethod::CtrlShiftV, YdotoolKeySyntax::Symbolic).unwrap(),
            ["key", "ctrl+shift+v"]
        );
        assert_eq!(
            ydotool_key_args(&PasteMethod::ShiftInsert, YdotoolKeySyntax::Symbolic).unwrap(),
            ["key", "shift+insert"]
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn generates_raw_ydotool_arguments_for_all_paste_methods() {
        assert_eq!(
            ydotool_key_args(&PasteMethod::CtrlV, YdotoolKeySyntax::RawKeycodes).unwrap(),
            ["key", "29:1", "47:1", "47:0", "29:0"]
        );
        assert_eq!(
            ydotool_key_args(&PasteMethod::CtrlShiftV, YdotoolKeySyntax::RawKeycodes).unwrap(),
            ["key", "29:1", "42:1", "47:1", "47:0", "42:0", "29:0"]
        );
        assert_eq!(
            ydotool_key_args(&PasteMethod::ShiftInsert, YdotoolKeySyntax::RawKeycodes).unwrap(),
            ["key", "42:1", "110:1", "110:0", "42:0"]
        );
    }

    #[test]
    fn auto_submit_requires_setting_enabled() {
        assert!(!should_send_auto_submit(false, PasteMethod::CtrlV));
        assert!(!should_send_auto_submit(false, PasteMethod::Direct));
    }

    #[test]
    fn auto_submit_skips_none_paste_method() {
        assert!(!should_send_auto_submit(true, PasteMethod::None));
    }

    #[test]
    fn auto_submit_runs_for_active_paste_methods() {
        assert!(should_send_auto_submit(true, PasteMethod::CtrlV));
        assert!(should_send_auto_submit(true, PasteMethod::Direct));
        assert!(should_send_auto_submit(true, PasteMethod::CtrlShiftV));
        assert!(should_send_auto_submit(true, PasteMethod::ShiftInsert));
    }

    fn focused(process: u32) -> crate::insertion::FocusedInsertionSnapshot {
        crate::insertion::FocusedInsertionSnapshot {
            target_identifier: crate::insertion::FocusedTextTargetIdentifier {
                process_identifier: process,
                element_identifier: vec![1],
            },
            selection: None,
            context: None,
            secure: false,
            destination: None,
            unverified: false,
        }
    }

    #[test]
    fn matching_draft_text_cannot_send_enter_if_focus_moves_during_the_read() {
        let original = focused(7).target_identifier;
        for moved in [false, true] {
            let field = Cell::new(1);
            let sent = Cell::new(false);
            let result = submit_if_current(
                &original,
                || {
                    if moved {
                        field.set(2);
                    }
                    true
                },
                || {
                    let mut now = focused(7);
                    now.target_identifier.element_identifier = vec![field.get()];
                    Ok(Some(now))
                },
                || {
                    sent.set(true);
                    Ok(())
                },
            );
            assert_eq!(sent.get(), !moved);
            assert_eq!(result.is_ok(), !moved);
        }
        submit_if_current(
            &original,
            || false,
            || panic!("draft changed"),
            || panic!("sent Enter"),
        )
        .unwrap();
    }

    #[test]
    fn delayed_paste_screenshots_and_submit_require_the_original_verified_nonsecure_field() {
        let original = focused(7).target_identifier;
        let mut other = focused(7);
        other.target_identifier.element_identifier = vec![2];
        let mut secure = focused(7);
        secure.secure = true;
        let mut unknown = focused(7);
        unknown.unverified = true;
        #[cfg(any(target_os = "macos", windows))]
        assert_eq!(
            DrawTarget::from_capture(Ok(Some(unknown.clone()))),
            DrawTarget::Unverified(original.clone())
        );
        assert_eq!(verified_target(Some(focused(7)), &original), Ok(focused(7)));
        for invalid in [
            Some(other),
            Some(focused(8)),
            Some(secure),
            Some(unknown),
            None,
        ] {
            assert!(verified_target(invalid, &original).is_err());
        }
    }

    #[cfg(any(target_os = "macos", windows))]
    #[test]
    fn native_copy_fallback_cannot_cross_into_another_field() {
        let capture = |field| DrawTarget::from_capture(Ok(field));
        let original = capture(Some(focused(7)));
        assert!(original.allows_native_paste());
        assert!(capture(None).allows_native_paste());
        let mut private = focused(7);
        private.secure = true;
        assert!(!capture(Some(private.clone())).allows_native_paste());
        let mut unverified = focused(7);
        unverified.unverified = true;
        assert!(!capture(Some(unverified)).allows_native_paste());
        assert_eq!(capture(None), DrawTarget::NoField);
        assert_eq!(capture(Some(focused(7))), original);
        assert_ne!(capture(None), original);
        assert_ne!(capture(Some(focused(8))), original);
        assert_ne!(capture(Some(private.clone())), original);
        assert_eq!(
            capture(Some(private)),
            DrawTarget::Private(focused(7).target_identifier)
        );
        let unavailable = DrawTarget::from_capture(Err(anyhow::anyhow!("timeout")));
        assert_eq!(unavailable, DrawTarget::Unavailable);
        assert!(!unavailable.allows_native_paste());
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn multiline_draw_never_types_a_return_key() {
        assert_eq!(draw_text_method(PasteMethod::Direct), PasteMethod::CtrlV);
        for method in [
            PasteMethod::None,
            PasteMethod::ExternalScript,
            PasteMethod::CtrlShiftV,
        ] {
            assert_eq!(draw_text_method(method), method);
        }
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn screenshots_paste_with_keys_that_carry_a_picture() {
        for method in [
            PasteMethod::CtrlV,
            PasteMethod::CtrlShiftV,
            PasteMethod::Direct,
        ] {
            assert_eq!(image_paste_method(method), Ok(PasteMethod::CtrlV));
        }
        let shift_insert = if cfg!(target_os = "macos") {
            PasteMethod::CtrlV
        } else {
            PasteMethod::ShiftInsert
        };
        assert_eq!(
            image_paste_method(PasteMethod::ShiftInsert),
            Ok(shift_insert)
        );
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn screenshots_are_not_pasted_when_paste_is_off_or_a_script() {
        assert!(image_paste_method(PasteMethod::None).is_err());
        assert!(image_paste_method(PasteMethod::ExternalScript).is_err());
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn draw_text_waits_for_the_read_report() {
        for (read, delivered) in [(true, true), (false, false)] {
            let (sender, receipt) = tokio::sync::oneshot::channel();
            sender.send(read).unwrap();
            assert_eq!(wait_for_read(receipt).is_ok(), delivered);
        }
        // A newer paste replaced this one: no recovery for the old one.
        let (sender, receipt) = tokio::sync::oneshot::channel::<bool>();
        drop(sender);
        assert!(wait_for_read(receipt).is_ok());
    }

    #[cfg(any(target_os = "macos", target_os = "windows"))]
    #[test]
    fn a_partial_screenshot_paste_stops_and_never_sends() {
        let sent = Cell::new(None);
        let result = paste_in_order(
            3,
            true,
            |index| match index {
                1 => Err("Screenshot 2 was not read".into()),
                _ => Ok(()),
            },
            |send| {
                sent.set(Some(send));
                Ok(())
            },
        );
        assert_eq!(
            result,
            Err(PartialPaste {
                pasted: 1,
                reason: "Screenshot 2 was not read".into()
            })
        );
        assert_eq!(sent.get(), None);

        let result = paste_in_order(2, true, |_| Ok(()), |_| Err("No field".into()));
        assert_eq!(result.unwrap_err().pasted, 2);

        assert_eq!(
            paste_in_order(
                2,
                true,
                |_| Ok(()),
                |send| {
                    sent.set(Some(send));
                    Ok(())
                }
            ),
            Ok(())
        );
        assert_eq!(sent.get(), Some(true));
    }

    #[test]
    fn optional_copy_failure_does_not_request_a_second_insertion() {
        for method in [PasteMethod::Direct, PasteMethod::ExternalScript] {
            assert!(needs_final_copy(method, ClipboardHandling::CopyToClipboard));
            assert_eq!(
                final_copy_result(method, Err("snapshot failed".into())),
                Ok(())
            );
        }
        assert_eq!(
            final_copy_result(PasteMethod::None, Err("snapshot failed".into())),
            Err("snapshot failed".into())
        );
        assert!(final_copy_result(PasteMethod::None, Ok(())).is_ok());
    }

    #[test]
    fn clipboard_is_restored_before_key_injection_error_is_returned() {
        let restored = Cell::new(false);
        let result = finish_clipboard_paste(
            Err("input failed".into()),
            0,
            ClipboardHandling::CopyToClipboard,
            || true,
            |restore| restored.set(restore),
        );

        assert_eq!(result.unwrap_err(), "input failed");
        assert!(restored.get());
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn failed_reads_never_authorize_clearing_an_unconfirmed_clipboard() {
        for _ in 0..2 {
            assert!(SavedClipboard::from_reads(None, None, || false).is_err());
            assert!(SavedClipboard::from_reads(Some(String::new()), None, || false).is_err());
        }
        let empty = SavedClipboard::from_reads(None, None, || true).unwrap();
        assert!(matches!(
            LinuxRestore::encode(&empty),
            Ok(LinuxRestore::Empty)
        ));
        let image = tauri::image::Image::new_owned(vec![1, 2, 3, 255], 1, 1);
        let saved = SavedClipboard::from_reads(Some(String::new()), Some(image), || {
            panic!("image already saved")
        })
        .unwrap();
        assert!(matches!(
            LinuxRestore::encode(&saved),
            Ok(LinuxRestore::Png(_))
        ));
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn newer_copy_during_image_preparation_stops_publication() {
        let pixel = tauri::image::Image::new_owned(vec![1, 2, 3, 255], 1, 1);
        let saved = SavedClipboard {
            text: None,
            image: Some(pixel),
        };
        let prepared =
            LinuxRestore::prepare(&saved, || saved.matches(None, saved.image.as_ref())).unwrap();
        let LinuxRestore::Png(bytes) = prepared else {
            panic!("missing PNG")
        };
        assert!(bytes.starts_with(b"\x89PNG\r\n\x1a\n"));
        // The clipboard now has text instead of the image we just encoded.
        assert!(LinuxRestore::prepare(&saved, || saved.matches(Some("new copy"), None)).is_err());
        let invalid = SavedClipboard {
            text: None,
            image: Some(tauri::image::Image::new_owned(Vec::new(), 1, 1)),
        };
        assert!(LinuxRestore::prepare(&invalid, || panic!("checked before encoding")).is_err());
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn a_copy_while_the_final_write_is_queued_prevents_publication() {
        let generation = Cell::new(7);
        let before = generation.get();
        let queued = || {
            offer_text(
                "dictation".into(),
                before,
                || generation.get(),
                |_| panic!("overwrote a newer copy"),
            )
        };
        generation.set(8);
        assert!(queued().is_err());
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn another_copy_with_identical_words_disowns_the_temporary_text() {
        let mut provider = None;
        let owner = offer_text(
            "same".into(),
            7,
            || 7,
            |value| {
                provider = Some(value);
                true
            },
        )
        .unwrap();
        assert_eq!(owner.strong_count(), 1);
        provider = Some(std::sync::Arc::<str>::from("same"));
        assert_eq!(provider.as_deref(), Some("same"));
        assert_eq!(owner.strong_count(), 0);
        assert!(offer_text("failed".into(), 7, || 7, |_| false).is_err());
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn final_copy_requires_unchanged_linux_text_or_image() {
        let text = SavedClipboard {
            text: Some("original".into()),
            image: None,
        };
        let pixel = |v| tauri::image::Image::new_owned(vec![v, 0, 0, 255], 1, 1);
        assert!(text.matches(Some("original"), None));
        assert!(!text.matches(Some("user copy"), None));
        assert!(!text.matches(None, Some(&pixel(1))));
        let image = SavedClipboard {
            text: None,
            image: Some(pixel(1)),
        };
        assert!(image.matches(None, Some(&pixel(1))));
        assert!(!image.matches(None, Some(&pixel(2))));
        assert!(!image.matches(Some("user copy"), None));
        assert!(!image.matches(None, None));
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn linux_insertion_leaves_the_caller_free_to_serve_the_clipboard() {
        use std::sync::mpsc;
        let caller = std::thread::current().id();
        let (serve, request) = mpsc::channel();
        let (respond, contents) = mpsc::channel();
        let (done, result) = mpsc::channel();
        let first = done.clone();
        queue_insertion(move || {
            serve.send(std::thread::current().id()).unwrap();
            first
                .send(contents.recv_timeout(Duration::from_secs(2)).unwrap())
                .unwrap();
        })
        .unwrap();
        queue_insertion(move || done.send("second").unwrap()).unwrap();
        assert_ne!(
            request.recv_timeout(Duration::from_secs(2)).unwrap(),
            caller
        );
        respond.send("first").unwrap();
        for expected in ["first", "second"] {
            assert_eq!(
                result.recv_timeout(Duration::from_secs(2)).unwrap(),
                expected
            );
        }
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn a_failed_text_read_still_restores_only_an_owned_clipboard() {
        for changed in [false, true] {
            let mut provider = None;
            let owner = offer_text(
                "draft".into(),
                1,
                || 1,
                |data| {
                    provider = Some(data);
                    true
                },
            )
            .unwrap();
            let ours = || owner.strong_count() != 0;
            let paste = check_linux_paste("draft", || Err(()), ours, || panic!("unreadable text"));
            if changed {
                drop(provider.take());
            }
            let restored = Cell::new(false);
            let result =
                finish_clipboard_paste(paste, 0, ClipboardHandling::DontModify, ours, |restore| {
                    restored.set(restore)
                });
            assert!(result.is_err());
            assert_eq!(restored.get(), !changed);
        }
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn dotool_never_turns_multiline_history_into_more_commands() {
        for entry in [
            "first\nsecond",
            "first\r\nkey enter",
            "first\rsecond",
            "first\n",
            "\nsecond",
            "first\0second",
        ] {
            assert!(dotool_text_command(entry).is_err());
        }
        assert_eq!(
            dotool_text_command("  Héllo 🙂  ").unwrap(),
            "type   Héllo 🙂  \n"
        );
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn linux_checks_focus_after_the_last_blocking_read() {
        assert!(check_linux_paste::<()>(
            "draft",
            || panic!("read another application's copy"),
            || false,
            || panic!("lost ownership"),
        )
        .is_err());
        let focused = Cell::new(true);
        let result = check_linux_paste(
            "draft",
            || {
                focused.set(false);
                Ok::<_, ()>("draft".into())
            },
            || true,
            || {
                focused
                    .get()
                    .then_some(())
                    .ok_or_else(|| "focus changed".to_string())
            },
        );
        assert_eq!(result, Err("focus changed".into()));
    }

    #[test]
    fn copy_during_focus_verification_cancels_paste() {
        let ours = Cell::new(true);
        let check = || ours.get();
        assert!(check_before_paste(check, || Ok(())).is_ok());
        assert!(check_before_paste(check, || {
            ours.set(false);
            Ok(())
        })
        .is_err());
        assert!(check_before_paste(check, || panic!("already lost ownership")).is_err());
    }

    #[test]
    fn a_new_copy_during_the_post_paste_delay_wins_with_either_setting() {
        for handling in [
            ClipboardHandling::DontModify,
            ClipboardHandling::CopyToClipboard,
        ] {
            for method in [
                PasteMethod::CtrlV,
                PasteMethod::ShiftInsert,
                PasteMethod::CtrlShiftV,
            ] {
                assert!(!needs_final_copy(method, handling));
            }
            assert_eq!(
                needs_final_copy(PasteMethod::Direct, handling),
                handling == ClipboardHandling::CopyToClipboard
            );
            for changed in [false, true] {
                let clipboard = Cell::new(if changed { "user copy" } else { "transcript" });
                finish_clipboard_paste(
                    Ok(()),
                    0,
                    handling,
                    || clipboard.get() == "transcript",
                    |restore| {
                        if restore {
                            clipboard.set("original")
                        }
                    },
                )
                .unwrap();
                let expected = if changed {
                    "user copy"
                } else if handling == ClipboardHandling::CopyToClipboard {
                    "transcript"
                } else {
                    "original"
                };
                assert_eq!(clipboard.get(), expected);
            }
        }
    }
}
