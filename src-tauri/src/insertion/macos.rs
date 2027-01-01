use std::collections::HashSet;
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use block2::RcBlock;
use dispatch2::DispatchQueue;
use log::debug;
use objc2::MainThreadMarker;
use objc2_app_kit::{
    NSRunningApplication, NSWorkspace, NSWorkspaceApplicationKey,
    NSWorkspaceDidActivateApplicationNotification,
};
use objc2_application_services::{
    AXError, AXIsProcessTrusted, AXObserver, AXTextMarkerRange, AXUIElement, AXValue, AXValueType,
};
use objc2_core_foundation::{
    kCFRunLoopDefaultMode, CFArray, CFBoolean, CFHash, CFNumber, CFRange, CFRetained, CFRunLoop,
    CFString, CFType, Type, CFURL,
};
use objc2_foundation::{NSNotification, NSOperationQueue};
use talkmate_core::styling::{Destination, Place};

use super::service::Capture;
use super::{
    CorrectionObservationValue, FocusedInsertionSnapshot, FocusedTextContext, FocusedTextSelection,
    FocusedTextTargetIdentifier, ReadOnlySelection, READ_ONLY_SELECTION_LIMIT,
};

const CONTEXT_SIDE_LIMIT: usize = crate::cleanup::ContextualCleanup::CONTEXT_CHARS_PER_SIDE;
const SELECTION_CONTEXT_LIMIT: usize = 700;
const OBSERVATION_LIMIT: usize = 20_000;
const PARAGRAPH_CAPTURE_LIMIT: usize = 64;
/// How long the page's address may take to find, and each of its questions
/// to the browser: it is optional, and must not hold up the dictation.
const PAGE_SEARCH: Duration = Duration::from_millis(100);
const PAGE_QUESTION_SECONDS: f32 = 0.05;
/// How far above the focused field the page may be.
const PAGE_ANCESTOR_LIMIT: usize = 32;
/// How far above the focused element a selection outside a field may be.
const READ_ONLY_ANCESTOR_LIMIT: usize = 8;

#[path = "macos_window_text.rs"]
pub(super) mod window_text;

/// Whether the app currently holds macOS Accessibility permission.
///
/// Synchronous and cheap (a single `AXIsProcessTrusted()` call), so it is safe
/// to call on the tray-menu build path.
pub fn has_accessibility_permission() -> bool {
    unsafe { AXIsProcessTrusted() }
}

/// Announce assistive access to third-party apps as they activate, so Chromium
/// and Electron build their accessibility trees before the first dictation.
pub fn start_assistive_access_prewarm() {
    static STARTED: AtomicBool = AtomicBool::new(false);
    if STARTED.swap(true, Ordering::SeqCst) {
        return;
    }
    let announced = Arc::new(Mutex::new(HashSet::<i32>::new()));
    let workspace = NSWorkspace::sharedWorkspace();
    let block = {
        let announced = Arc::clone(&announced);
        RcBlock::new(move |notification: NonNull<NSNotification>| {
            let pid = unsafe { notification.as_ref().userInfo() }
                .and_then(|info| info.objectForKey(unsafe { NSWorkspaceApplicationKey }))
                .and_then(|application| application.downcast::<NSRunningApplication>().ok())
                .map(|application| application.processIdentifier());
            if let Some(pid) = pid {
                announce_assistive_access(pid, &announced);
            }
        })
    };
    let observer = unsafe {
        workspace
            .notificationCenter()
            .addObserverForName_object_queue_usingBlock(
                Some(NSWorkspaceDidActivateApplicationNotification),
                None,
                Some(&NSOperationQueue::mainQueue()),
                &block,
            )
    };
    // The observer lives for the whole app; there is nothing to unregister.
    std::mem::forget(observer);
    if let Some(frontmost) = workspace.frontmostApplication() {
        announce_assistive_access(frontmost.processIdentifier(), &announced);
    }
}

fn announce_assistive_access(pid: i32, announced: &Arc<Mutex<HashSet<i32>>>) {
    // Local AX requests invoke AppKit/WebKit directly on the calling thread.
    // TalkMate needs no third-party accessibility announcement.
    if pid == std::process::id() as i32 {
        return;
    }
    // An untrusted announcement is skipped without caching the pid, so the app
    // that was frontmost while permission was still pending is announced later.
    if !unsafe { AXIsProcessTrusted() } {
        return;
    }
    if !announced
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(pid)
    {
        return;
    }
    // Off the notification queue so a hung app cannot stall the main thread.
    std::thread::spawn(move || {
        let _ = application_element(pid);
    });
}

pub(super) fn capture(capture: Capture) -> Result<Option<FocusedInsertionSnapshot>> {
    with_frontmost_application(move |pid| capture_in_application(pid, capture))
        .ok_or_else(|| anyhow::anyhow!("No frontmost application"))?
}

fn capture_in_application(pid: i32, capture: Capture) -> Result<Option<FocusedInsertionSnapshot>> {
    let Some(element) = checked_text_input(pid)? else {
        return Ok(None);
    };
    let secure = field_security(&element)?;
    super::while_focused(
        || capture_field(&element, pid, capture, secure),
        || Ok(secure || still_focused(&element, pid)?),
    )
}

/// A terminal that accepted the original manual copy may disable its Paste
/// command for an image alone. Distinguish that from a focus or privacy
/// failure so the original copy can be tried after restoration.
pub(crate) fn image_paste_enabled(expected: &FocusedTextTargetIdentifier) -> Result<bool> {
    with_frontmost_application(|pid| {
        let field =
            checked_text_input(pid)?.ok_or_else(|| anyhow::anyhow!("Lost the original field"))?;
        anyhow::ensure!(
            target_identifier(&field)? == *expected && !field_security(&field)?,
            "The paste destination changed"
        );
        super::while_focused(
            || Ok(accepts_paste(&field, pid)),
            || still_focused(&field, pid),
        )
    })
    .ok_or_else(|| anyhow::anyhow!("No frontmost application"))?
}

fn still_focused(element: &AXUIElement, pid: i32) -> Result<bool> {
    if frontmost_process_identifier() != Some(pid) {
        return Ok(false);
    }
    let app = unsafe { AXUIElement::new_application(pid) };
    unsafe { app.set_messaging_timeout(0.5) };
    let (root, via_focus) = match focused_root(&app, "AXFocusedUIElement")? {
        Some(root) => (root, true),
        None => (
            focused_root(&app, "AXFocusedWindow")?
                .ok_or_else(|| anyhow::anyhow!("No focused window"))?,
            false,
        ),
    };
    // The application's focused container can stay the same while focus
    // moves to a password input inside it. Resolve its current child first.
    let nested = resolve_input(&root, pid, via_focus)?;
    if !same_public_input(
        element,
        via_focus.then_some(&*root),
        nested.as_deref(),
        field_security,
    )? {
        return Ok(false);
    }
    let latest = focused_root(&app, "AXFocusedUIElement")?;
    let same_root = if via_focus {
        latest.as_ref() == Some(&root)
    } else {
        latest.is_none()
            && checked_flag(element, "AXFocused")?
            && focused_root(&app, "AXFocusedWindow")?.as_ref() == Some(&root)
    };
    Ok(same_root && frontmost_process_identifier() == Some(pid))
}

fn same_public_input<T: PartialEq>(
    expected: &T,
    root: Option<&T>,
    nested: Option<&T>,
    protected: impl FnOnce(&T) -> Result<bool>,
) -> Result<bool> {
    let Some(current) = nested.or(root) else {
        return Ok(false);
    };
    Ok(current == expected && !protected(current)?)
}

fn capture_field(
    element: &CFRetained<AXUIElement>,
    pid: i32,
    capture: Capture,
    secure: bool,
) -> Result<Option<FocusedInsertionSnapshot>> {
    let unverified = !secure && !accepts_paste(element, pid);
    if unverified {
        let role = string_attribute(element, "AXRole");
        confirm_non_text_role(role.as_deref())?;
        // A focused web page may route Cmd+V to its own editor. Only
        // try a watched paste there, without treating the page as text.
        if !page_handles_paste(
            role.as_deref(),
            bool_attribute(element, "AXEditable"),
            || paste_command_enabled(pid),
        ) {
            return Ok(None);
        }
    }
    let readable = !secure && !unverified;
    let target_identifier = target_identifier(element)?;
    // Selection and nearby text are best effort: a focused text input that
    // does not expose them is still a paste target.
    let mut selection = (readable && capture != Capture::Target)
        .then(|| selected_range(element))
        .flatten();
    let value = selection
        .is_some()
        .then(|| string_attribute(element, "AXValue"))
        .flatten();
    if let (Some(current), Some(value)) = (selection, value.as_deref()) {
        selection = Some(align_empty_paragraph(element, current, value).unwrap_or(current));
    }
    let context = selection
        .zip(value.as_deref())
        .and_then(|(selection, value)| context(value, selection));
    let destination = (capture == Capture::TextAndDestination && readable)
        .then(|| read_destination(element, pid))
        .flatten();
    Ok(Some(FocusedInsertionSnapshot {
        target_identifier,
        selection,
        context,
        secure,
        destination,
        numeric: (readable && numeric_input(element)).then(|| {
            super::NumericField::Decimal(
                objc2_foundation::NSLocale::currentLocale()
                    .decimalSeparator()
                    .to_string(),
            )
        }),
        unverified,
    }))
}

/// Where a dictation into `element` goes: the app `pid` runs, and in a
/// browser, the host name of the page that holds the field. Only the field's
/// own page is read, never another tab, a window title or what it shows.
fn read_destination(element: &CFRetained<AXUIElement>, pid: i32) -> Option<Destination> {
    let application = NSRunningApplication::runningApplicationWithProcessIdentifier(pid)?;
    let identifier = application.bundleIdentifier()?.to_string();
    let name = application
        .localizedName()
        .map(|name| name.to_string())
        .unwrap_or_else(|| identifier.clone());
    let destination = Destination::new(Place::app(&identifier, &name));
    if !destination.is_browser() {
        return Some(destination);
    }
    Some(match page_host(element.clone()) {
        Some(host) => destination.with_website(&host),
        None => destination,
    })
}

/// The host name of the web area above `element`, which browsers give its
/// page's address (`AXURL`).
fn page_host(mut current: CFRetained<AXUIElement>) -> Option<String> {
    let deadline = Instant::now() + PAGE_SEARCH;
    for _ in 0..PAGE_ANCESTOR_LIMIT {
        if Instant::now() >= deadline {
            break;
        }
        unsafe { current.set_messaging_timeout(PAGE_QUESTION_SECONDS) };
        if string_attribute(&current, "AXRole").as_deref() == Some("AXWebArea") {
            let address = attribute(&current, "AXURL").and_then(|value| {
                value
                    .downcast_ref::<CFURL>()
                    .map(|url| url.string().to_string())
                    .or_else(|| {
                        value
                            .downcast_ref::<CFString>()
                            .map(|text| text.to_string())
                    })
            });
            if let Some(host) = address.as_deref().and_then(super::web_host) {
                return Some(host);
            }
        }
        current = element_attribute(&current, "AXParent")?;
    }
    None
}

pub fn observation_value(
    expected: &FocusedInsertionSnapshot,
) -> Result<Option<CorrectionObservationValue>> {
    if expected.secure || expected.unverified {
        return Ok(None);
    }
    with_frontmost_application(|pid| observation_value_in_application(expected, pid))
        .unwrap_or(Ok(None))
}

fn observation_value_in_application(
    expected: &FocusedInsertionSnapshot,
    pid: i32,
) -> Result<Option<CorrectionObservationValue>> {
    if pid as u32 != expected.target_identifier.process_identifier {
        return Ok(None);
    }
    let Some(element) = focused_text_input(pid) else {
        return Ok(None);
    };
    if target_identifier(&element)? != expected.target_identifier || is_secure(&element) {
        return Ok(None);
    }
    let Some(selection) = selected_range(&element) else {
        return Ok(None);
    };
    let Some(value) = string_attribute(&element, "AXValue") else {
        return Ok(None);
    };
    if value.encode_utf16().count() > OBSERVATION_LIMIT {
        return Ok(None);
    }
    let selection = align_empty_paragraph(&element, selection, &value).unwrap_or(selection);
    Ok(Some(CorrectionObservationValue {
        value,
        selection_location: selection.location,
        selection_length: selection.length,
    }))
}

/// Wait for the focused field to report a text-value change. Accessibility
/// notifications wake this thread immediately without repeatedly reading the
/// entire field. Callers retain a portable timed fallback for apps that do not
/// expose this notification.
pub fn wait_for_observation_change(
    expected: &FocusedInsertionSnapshot,
    timeout: Duration,
) -> Result<bool> {
    if expected.secure || expected.unverified || timeout.is_zero() {
        return Ok(false);
    }
    let Some(pid) = frontmost_process_identifier() else {
        anyhow::bail!("focused application is unavailable");
    };
    if pid as u32 != expected.target_identifier.process_identifier {
        anyhow::bail!("focused application changed");
    }
    // A local observer would require running its wait loop on the UI thread.
    // Use the caller's timed fallback instead; local value reads still run there.
    if pid == std::process::id() as i32 {
        anyhow::bail!("local accessibility observation uses timed polling");
    }
    let Some(element) = focused_text_input(pid) else {
        anyhow::bail!("focused text input is unavailable");
    };
    if target_identifier(&element)? != expected.target_identifier || is_secure(&element) {
        anyhow::bail!("focused text input changed");
    }

    unsafe extern "C-unwind" fn callback(
        _observer: NonNull<AXObserver>,
        _element: NonNull<AXUIElement>,
        _notification: NonNull<CFString>,
        refcon: *mut c_void,
    ) {
        if let Some(changed) = (refcon as *const AtomicBool).as_ref() {
            changed.store(true, Ordering::Release);
        }
    }

    let mut observer_ptr: *mut AXObserver = std::ptr::null_mut();
    let out = NonNull::from(&mut observer_ptr);
    let created = unsafe {
        AXObserver::create(
            expected.target_identifier.process_identifier as i32,
            Some(callback),
            out,
        )
    };
    if created != AXError::Success {
        anyhow::bail!("failed to create accessibility observer: {created:?}");
    }
    let Some(observer_ptr) = NonNull::new(observer_ptr) else {
        anyhow::bail!("accessibility observer was empty");
    };
    let observer = unsafe { CFRetained::from_raw(observer_ptr) };
    let changed = AtomicBool::new(false);
    let notification = CFString::from_static_str("AXValueChanged");
    let refcon = (&changed as *const AtomicBool).cast_mut().cast();
    let registered = unsafe { observer.add_notification(&element, &notification, refcon) };
    if registered != AXError::Success && registered != AXError::NotificationAlreadyRegistered {
        anyhow::bail!("text-value notifications are unavailable: {registered:?}");
    }
    // A correction followed immediately by moving to another field should be
    // evaluated from the last value we saw, not silently discarded.
    let application = unsafe {
        AXUIElement::new_application(expected.target_identifier.process_identifier as i32)
    };
    let focus_changed = CFString::from_static_str("AXFocusedUIElementChanged");
    let _ = unsafe { observer.add_notification(&application, &focus_changed, refcon) };

    let Some(run_loop) = CFRunLoop::current() else {
        anyhow::bail!("accessibility observer run loop is unavailable");
    };
    let source = unsafe { observer.run_loop_source() };
    let mode = unsafe { kCFRunLoopDefaultMode };
    run_loop.add_source(Some(&source), mode);
    let deadline = Instant::now() + timeout;
    while !changed.load(Ordering::Acquire) && Instant::now() < deadline {
        let remaining = deadline.saturating_duration_since(Instant::now());
        CFRunLoop::run_in_mode(mode, remaining.as_secs_f64().min(0.5), true);
    }
    run_loop.remove_source(Some(&source), mode);
    Ok(changed.load(Ordering::Acquire))
}

/// Text selected where nothing can be typed, for Write for me: the focused
/// element's own selection, or the nearest one above it that has one. The
/// app is checked before anything is read, and a password field is never
/// read.
pub fn read_only_selection() -> Result<Option<ReadOnlySelection>> {
    Ok(with_frontmost_application(read_only_selection_in_application).flatten())
}

fn read_only_selection_in_application(pid: i32) -> Option<ReadOnlySelection> {
    if pid == std::process::id() as i32 {
        return None;
    }
    let application = application_element(pid);
    let focused = element_attribute(&application, "AXFocusedUIElement")?;
    unsafe { focused.set_messaging_timeout(0.5) };
    let found = |secure, destination, text| {
        Some(ReadOnlySelection {
            process_identifier: pid as u32,
            secure,
            destination,
            text,
        })
    };
    if is_secure(&focused) {
        return found(true, None, None);
    }
    let destination = read_destination(&focused, pid);
    if !super::window_text::context_allowed(destination.as_ref()) {
        return found(false, destination, None);
    }
    let mut current = focused;
    for _ in 0..READ_ONLY_ANCESTOR_LIMIT {
        unsafe { current.set_messaging_timeout(0.5) };
        if is_secure(&current) {
            return found(true, None, None);
        }
        if let Some(text) =
            string_attribute(&current, "AXSelectedText").filter(|text| !text.trim().is_empty())
        {
            let text = text.chars().take(READ_ONLY_SELECTION_LIMIT).collect();
            return found(false, destination, Some(text));
        }
        current = element_attribute(&current, "AXParent")?;
    }
    None
}

pub(super) fn frontmost_process_identifier() -> Option<i32> {
    Some(
        NSWorkspace::sharedWorkspace()
            .frontmostApplication()?
            .processIdentifier(),
    )
}

pub(super) fn foreground_window() -> Option<super::ForegroundWindow> {
    with_frontmost_application(|pid| {
        let app = unsafe { AXUIElement::new_application(pid) };
        // This lookup runs at Stop. Use the same short timeout as window
        // context capture and never inspect the window's text.
        unsafe { app.set_messaging_timeout(0.05) };
        let window = element_attribute(&app, "AXFocusedWindow")?;
        (frontmost_process_identifier() == Some(pid)).then(|| super::ForegroundWindow {
            process: pid as u32,
            window: CFHash(Some(&window)),
        })
    })?
}

pub(super) fn stop_field() -> Option<FocusedTextTargetIdentifier> {
    with_frontmost_application(|pid| {
        let field = focused_text_input(pid)?;
        if is_secure(&field) {
            return None;
        }
        target_identifier(&field).ok()
    })?
}

/// Dispatch local AX queries to the UI thread; leave foreign queries on the caller:
/// AppKit calls TalkMate's WKWebView directly rather than sending remote IPC.
/// Pin the query to one process so a focus change cannot enter local WebKit
/// halfway through a background traversal. Only plain values cross threads.
fn with_frontmost_application<T: Send>(query: impl FnOnce(i32) -> T + Send) -> Option<T> {
    let pid = frontmost_process_identifier()?;
    if pid != std::process::id() as i32 || MainThreadMarker::new().is_some() {
        return Some(query(pid));
    }

    let mut result = None;
    DispatchQueue::main().exec_sync(|| result = Some(query(pid)));
    result
}

fn focused_text_input(pid: i32) -> Option<CFRetained<AXUIElement>> {
    checked_text_input(pid).ok().flatten()
}

fn focused_root(
    app: &AXUIElement,
    attribute: &'static str,
) -> Result<Option<CFRetained<AXUIElement>>> {
    checked_attribute(app, attribute)?
        .map(|value| {
            value
                .downcast::<AXUIElement>()
                .map_err(|_| anyhow::anyhow!("Invalid focused element"))
        })
        .transpose()
}

fn resolve_input(
    root: &CFRetained<AXUIElement>,
    pid: i32,
    via_focus: bool,
) -> Result<Option<CFRetained<AXUIElement>>> {
    // On the UI thread, follow only the focus chain. Walking all of
    // TalkMate's own WebKit children can freeze a large History page.
    let search = if pid == std::process::id() as i32 {
        &FOCUS_SEARCH_ATTRIBUTES[..1]
    } else {
        &FOCUS_SEARCH_ATTRIBUTES[..]
    };
    find_focused_text_input(root.clone(), via_focus, 8, &mut HashSet::new(), search)
}

/// Ok(None) permits a manual paste into a canvas. A missing focused
/// element or an accessibility error cannot establish that destination.
fn checked_text_input(pid: i32) -> Result<Option<CFRetained<AXUIElement>>> {
    let local = pid == std::process::id() as i32;
    // Also guard direct callers, including the background correction observer.
    if local && MainThreadMarker::new().is_none() {
        anyhow::bail!("Local accessibility requires the main thread");
    }
    let application = application_element(pid);
    let mut direct_focus = None;
    for attribute in ["AXFocusedUIElement", "AXFocusedWindow"] {
        let Some(root) = focused_root(&application, attribute)? else {
            continue;
        };
        let focused = attribute == "AXFocusedUIElement";
        if focused {
            direct_focus = Some(root.clone());
        }
        if let Some(found) = resolve_input(&root, pid, focused)? {
            return Ok(Some(found));
        }
        // Some web and office editors expose only their focused container.
        // capture_field checks whether it accepts or routes a paste.
        // A focused window alone is not evidence of a keyboard destination.
        if focused && is_paste_container(&root) {
            return Ok(Some(root));
        }
    }
    let root = direct_focus.ok_or_else(|| anyhow::anyhow!("No focused element"))?;
    confirm_non_text_role(string_attribute(&root, "AXRole").as_deref())?;
    anyhow::ensure!(still_focused(&root, pid)?, "Focus changed during lookup");
    Ok(None)
}

fn confirm_non_text_role(role: Option<&str>) -> Result<()> {
    match role {
        Some(
            "AXCanvas" | "AXGroup" | "AXImage" | "AXScrollArea" | "AXWebArea" | "AXBrowser"
            | "AXList" | "AXTable" | "AXOutline" | "AXRow" | "AXCell",
        ) => Ok(()),
        _ => anyhow::bail!("Could not confirm a non-text paste destination"),
    }
}

fn application_element(pid: i32) -> CFRetained<AXUIElement> {
    let application = unsafe { AXUIElement::new_application(pid) };
    unsafe {
        application.set_messaging_timeout(0.5);
        if pid != std::process::id() as i32 {
            let enabled = CFBoolean::new(true).as_ref();
            for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
                let _ =
                    application.set_attribute_value(&CFString::from_static_str(attribute), enabled);
            }
        }
    }
    application
}

/// Where `find_focused_text_input` looks below an element: its focus first,
/// then its children.
const FOCUS_SEARCH_ATTRIBUTES: [&str; 4] = [
    "AXFocusedUIElement",
    "AXChildren",
    "AXVisibleChildren",
    "AXSelectedChildren",
];

fn find_focused_text_input(
    element: CFRetained<AXUIElement>,
    via_focus: bool,
    depth: usize,
    visited: &mut HashSet<usize>,
    search: &[&'static str],
) -> Result<Option<CFRetained<AXUIElement>>> {
    let identifier = CFHash(Some(&element));
    if !visited.insert(identifier) {
        return Ok(None);
    }
    unsafe {
        element.set_messaging_timeout(0.5);
    }
    let focused = via_focus || checked_flag(&element, "AXFocused")?;
    if focused {
        // A password field may have no AXEditable attribute. Keep that
        // field as the target so no enclosing group can receive its paste.
        if field_security(&element)? || (is_text_input(&element) && !is_paste_container(&element)) {
            return Ok(Some(element));
        }
    }
    for &attribute in search {
        for child in checked_element_attributes(&element, attribute)? {
            if let Some(found) = find_focused_text_input(
                child,
                attribute == "AXFocusedUIElement",
                next_focus_depth(depth)?,
                visited,
                search,
            )? {
                return Ok(Some(found));
            }
        }
    }
    Ok((focused && is_text_input(&element)).then_some(element))
}

/// A leaf at the limit is fine. An uninspected child must not let its
/// parent qualify as the destination.
fn next_focus_depth(depth: usize) -> Result<usize> {
    depth
        .checked_sub(1)
        .ok_or_else(|| anyhow::anyhow!("Focused element search exceeded its limit"))
}

fn is_text_input(element: &AXUIElement) -> bool {
    if bool_attribute(element, "AXEnabled") == Some(false)
        || bool_attribute(element, "AXEditable") == Some(false)
    {
        return false;
    }
    has_text_input_role(element) || bool_attribute(element, "AXEditable") == Some(true)
}

fn has_text_input_role(element: &AXUIElement) -> bool {
    text_input_role(string_attribute(element, "AXRole").as_deref(), || {
        selected_range(element).is_some()
    })
}

fn text_input_role(role: Option<&str>, has_selection: impl FnOnce() -> bool) -> bool {
    match role {
        Some("AXTextArea" | "AXTextField" | "AXComboBox" | "AXSearchField") => true,
        // Browsers can expose an editable number input as a spin button.
        // A standalone stepper with no text selection is not an editor.
        Some("AXIncrementor") => has_selection(),
        _ => false,
    }
}

fn numeric_input(element: &AXUIElement) -> bool {
    match string_attribute(element, "AXRole").as_deref() {
        Some("AXIncrementor") => true,
        Some("AXTextField") => {
            element_attribute(element, "AXIncrementor").is_some()
                || element_attributes(element, "AXChildren")
                    .iter()
                    .any(|child| {
                        string_attribute(child, "AXRole").as_deref() == Some("AXIncrementor")
                    })
        }
        _ => false,
    }
}

fn is_paste_container(element: &AXUIElement) -> bool {
    matches!(
        string_attribute(element, "AXRole").as_deref(),
        Some("AXGroup" | "AXWebArea" | "AXScrollArea")
    ) && bool_attribute(element, "AXEnabled") != Some(false)
        && bool_attribute(element, "AXEditable") != Some(false)
}

fn is_secure(element: &AXUIElement) -> bool {
    field_security(element).unwrap_or(true)
}

fn protected_subrole(attribute: Result<Option<CFRetained<CFType>>>) -> Result<bool> {
    let Some(value) = attribute? else {
        return Ok(false);
    };
    let subrole = value
        .downcast::<CFString>()
        .map_err(|_| anyhow::anyhow!("Invalid AXSubrole"))?
        .to_string()
        .to_ascii_lowercase();
    Ok(subrole.contains("secure") || subrole.contains("password"))
}

fn field_security(element: &AXUIElement) -> Result<bool> {
    let role =
        string_attribute(element, "AXRole").ok_or_else(|| anyhow::anyhow!("Missing AXRole"))?;
    protected_field(
        &role,
        || protected_subrole(checked_attribute(element, "AXSubrole")),
        |name| checked_flag(element, name),
    )
}

fn protected_field(
    role: &str,
    subrole: impl FnOnce() -> Result<bool>,
    flag: impl Fn(&'static str) -> Result<bool>,
) -> Result<bool> {
    Ok(role == "AXSecureTextField"
        || subrole()?
        || flag("AXContainsProtectedContent")?
        || flag("AXSecure")?)
}

fn checked_flag(element: &AXUIElement, name: &'static str) -> Result<bool> {
    let Some(value) = checked_attribute(element, name)? else {
        return Ok(false);
    };
    let flag = value
        .downcast::<CFBoolean>()
        .map_err(|_| anyhow::anyhow!("Invalid {name}"))?;
    Ok(flag.value())
}

fn accepts_paste(element: &AXUIElement, pid: i32) -> bool {
    let editable = bool_attribute(element, "AXEditable");
    let value_settable = attribute_settable(element, "AXValue");
    let selected_text_settable = attribute_settable(element, "AXSelectedText");
    accepts_text_changes(
        has_text_input_role(element),
        editable,
        value_settable,
        selected_text_settable,
        || paste_command_enabled(pid),
    )
}

fn paste_command_enabled(pid: i32) -> bool {
    element_attribute(&application_element(pid), "AXMenuBar")
        .is_some_and(|menu| has_enabled_paste_command(&menu, 3))
}

fn page_handles_paste(
    role: Option<&str>,
    editable: Option<bool>,
    paste_enabled: impl FnOnce() -> bool,
) -> bool {
    role == Some("AXWebArea") && editable.is_none() && paste_enabled()
}

fn accepts_text_changes(
    text_input_role: bool,
    editable: Option<bool>,
    value_settable: Option<bool>,
    selected_text_settable: Option<bool>,
    paste_enabled: impl FnOnce() -> bool,
) -> bool {
    if let Some(editable) = editable {
        return editable;
    }
    // A container's value or Paste command can represent files and objects.
    // Require a text-specific setter as well as keyboard Paste support.
    if !text_input_role {
        return selected_text_settable == Some(true) && paste_enabled();
    }
    if value_settable == Some(true) || selected_text_settable == Some(true) {
        return true;
    }
    if value_settable == Some(false) || selected_text_settable == Some(false) {
        // Native read-only text areas and terminals both lack text setters.
        // An enabled Paste command distinguishes keyboard-based input.
        return paste_enabled();
    }
    // Providers that expose neither setter retain the text-input role check.
    true
}

fn has_enabled_paste_command(element: &AXUIElement, depth: usize) -> bool {
    if string_attribute(element, "AXMenuItemCmdChar")
        .is_some_and(|key| key.eq_ignore_ascii_case("v"))
    {
        let modifiers = attribute(element, "AXMenuItemCmdModifiers")
            .and_then(|value| value.downcast::<CFNumber>().ok())
            .and_then(|value| value.as_i64());
        // AX menu modifiers omit Command unless the NoCommand bit is set.
        return modifiers == Some(0) && bool_attribute(element, "AXEnabled") == Some(true);
    }
    depth > 0
        && element_attributes(element, "AXChildren")
            .iter()
            .any(|child| has_enabled_paste_command(child, depth - 1))
}

fn attribute_settable(element: &AXUIElement, name: &'static str) -> Option<bool> {
    let mut settable = 0;
    let result = unsafe {
        element.is_attribute_settable(
            &CFString::from_static_str(name),
            NonNull::from(&mut settable),
        )
    };
    (result == AXError::Success).then_some(settable != 0)
}

fn target_identifier(element: &AXUIElement) -> Result<FocusedTextTargetIdentifier> {
    let mut pid: i32 = 0;
    let result = unsafe { element.pid(NonNull::from(&mut pid)) };
    if result != AXError::Success {
        anyhow::bail!("read focused process: AX error {}", result.0);
    }
    let element_hash = CFHash(Some(element)) as u64;
    Ok(FocusedTextTargetIdentifier {
        process_identifier: pid as u32,
        element_identifier: vec![(element_hash >> 32) as i32, element_hash as i32],
    })
}

fn selected_range(element: &AXUIElement) -> Option<FocusedTextSelection> {
    let value = attribute(element, "AXSelectedTextRange")?
        .downcast::<AXValue>()
        .ok()?;
    if unsafe { value.r#type() } != AXValueType::CFRange {
        return None;
    }
    let mut range = CFRange {
        location: 0,
        length: 0,
    };
    if !unsafe {
        value.value(
            AXValueType::CFRange,
            NonNull::from(&mut range).cast::<c_void>(),
        )
    } || range.location < 0
        || range.length < 0
    {
        return None;
    }
    Some(FocusedTextSelection {
        location: range.location as usize,
        length: range.length as usize,
    })
}

fn context(value: &str, selection: FocusedTextSelection) -> Option<FocusedTextContext> {
    let utf16 = value.encode_utf16().collect::<Vec<_>>();
    if selection.location > utf16.len()
        || selection.length > utf16.len() - selection.location
        || selection.length > SELECTION_CONTEXT_LIMIT
    {
        return None;
    }
    let end = selection.location + selection.length;
    let before_start = selection.location.saturating_sub(CONTEXT_SIDE_LIMIT);
    let after_end = (end + CONTEXT_SIDE_LIMIT).min(utf16.len());
    Some(FocusedTextContext {
        text_before_cursor: String::from_utf16_lossy(&utf16[before_start..selection.location]),
        selected_text: String::from_utf16_lossy(&utf16[selection.location..end]),
        text_after_cursor: String::from_utf16_lossy(&utf16[end..after_end]),
    })
}

fn attribute(element: &AXUIElement, name: &'static str) -> Option<CFRetained<CFType>> {
    checked_attribute(element, name).ok().flatten()
}

fn checked_attribute(
    element: &AXUIElement,
    name: &'static str,
) -> Result<Option<CFRetained<CFType>>> {
    let mut value: *const CFType = std::ptr::null();
    let result = unsafe {
        element.copy_attribute_value(&CFString::from_static_str(name), NonNull::from(&mut value))
    };
    let value = optional_ax_value(result, NonNull::new(value.cast_mut()))?;
    Ok(value.map(|ptr| unsafe { CFRetained::from_raw(ptr) }))
}

/// Native controls often omit optional attributes. A timeout or denied
/// access is different: the attribute may exist and indicate protection.
fn optional_ax_value<T>(status: AXError, value: Option<T>) -> Result<Option<T>> {
    match status {
        AXError::AttributeUnsupported | AXError::NoValue => Ok(None),
        AXError::Success if value.is_some() => Ok(value),
        _ => anyhow::bail!("Accessibility read failed: {}", status.0),
    }
}

/// Chromium can report an empty paragraph's caret before its preceding newline.
/// Marker ownership identifies the paragraph; an exact reconstruction of AXValue
/// gives its UTF-16 offset without confusing it with the previous line's end.
fn align_empty_paragraph(
    element: &AXUIElement,
    selection: FocusedTextSelection,
    value: &str,
) -> Option<FocusedTextSelection> {
    if selection.length != 0
        || !value.contains('\n')
        || value.encode_utf16().count() > OBSERVATION_LIMIT
    {
        return None;
    }
    let markers = attribute(element, "AXSelectedTextMarkerRange")?
        .downcast::<AXTextMarkerRange>()
        .ok()?;
    let caret = unsafe { markers.start_marker() };
    if caret != unsafe { markers.end_marker() } {
        return None;
    }
    let owner = parameter(element, "AXUIElementForTextMarker", &caret)?
        .downcast::<AXUIElement>()
        .ok()?;
    if string_attribute(&owner, "AXRole").as_deref() != Some("AXGroup")
        || &*element_attribute(&owner, "AXParent")? != element
        || parameter(element, "AXIndexForTextMarker", &caret)?
            .downcast::<CFNumber>()
            .ok()?
            .as_isize()?
            != 0
    {
        return None;
    }
    let children = element_attributes(element, "AXChildren");
    if children.len() > PARAGRAPH_CAPTURE_LIMIT {
        return None;
    }
    let owner_index = children.iter().position(|child| child == &owner)?;
    let mut paragraphs = Vec::with_capacity(children.len());
    for child in &children {
        if string_attribute(child, "AXRole").as_deref() != Some("AXGroup") {
            return None;
        }
        let range = parameter(element, "AXTextMarkerRangeForUIElement", child)?
            .downcast::<AXTextMarkerRange>()
            .ok()?;
        let text = parameter(element, "AXStringForTextMarkerRange", &range)?
            .downcast::<CFString>()
            .ok()?
            .to_string();
        // Each child must fit in the field whose text it claims to represent.
        if text.len() > value.len() {
            return None;
        }
        paragraphs.push(text);
    }
    let corrected = empty_paragraph_selection(value, &paragraphs, owner_index)?;
    debug!(
        "Aligned empty paragraph cursor: {} -> {}",
        selection.location, corrected.location
    );
    Some(corrected)
}

fn empty_paragraph_selection(
    value: &str,
    paragraphs: &[String],
    owner_index: usize,
) -> Option<FocusedTextSelection> {
    // An empty Chromium paragraph can expose a placeholder BR as "\n".
    // Treat only that exact value as empty; retain indentation and real breaks.
    let paragraphs: Vec<&str> = paragraphs
        .iter()
        .map(|paragraph| {
            if paragraph == "\n" {
                ""
            } else {
                paragraph.as_str()
            }
        })
        .collect();
    if !paragraphs.get(owner_index)?.is_empty() || paragraphs.join("\n") != value {
        return None;
    }
    Some(FocusedTextSelection {
        location: paragraphs[..owner_index]
            .iter()
            .map(|paragraph| paragraph.encode_utf16().count() + 1)
            .sum(),
        length: 0,
    })
}

fn parameter(
    element: &AXUIElement,
    name: &'static str,
    input: &CFType,
) -> Option<CFRetained<CFType>> {
    let mut value: *const CFType = std::ptr::null();
    let result = unsafe {
        element.copy_parameterized_attribute_value(
            &CFString::from_static_str(name),
            input,
            NonNull::from(&mut value),
        )
    };
    if result != AXError::Success {
        return None;
    }
    Some(unsafe { CFRetained::from_raw(NonNull::new(value.cast_mut())?) })
}

fn element_attribute(element: &AXUIElement, name: &'static str) -> Option<CFRetained<AXUIElement>> {
    attribute(element, name)?.downcast().ok()
}

fn element_attributes(element: &AXUIElement, name: &'static str) -> Vec<CFRetained<AXUIElement>> {
    checked_element_attributes(element, name).unwrap_or_default()
}

fn checked_element_attributes(
    element: &AXUIElement,
    name: &'static str,
) -> Result<Vec<CFRetained<AXUIElement>>> {
    let Some(value) = checked_attribute(element, name)? else {
        return Ok(Vec::new());
    };
    if let Some(single) = value.downcast_ref::<AXUIElement>() {
        return Ok(vec![single.retain()]);
    }
    let Ok(array) = value.downcast::<CFArray>() else {
        anyhow::bail!("Invalid {name} elements");
    };
    let array = unsafe { CFRetained::cast_unchecked::<CFArray<CFType>>(array) };
    array
        .iter()
        .map(|value| {
            value
                .retain()
                .downcast::<AXUIElement>()
                .map_err(|_| anyhow::anyhow!("Invalid {name} child"))
        })
        .collect()
}

fn string_attribute(element: &AXUIElement, name: &'static str) -> Option<String> {
    attribute(element, name)?
        .downcast::<CFString>()
        .ok()
        .map(|value| value.to_string())
}

fn bool_attribute(element: &AXUIElement, name: &'static str) -> Option<bool> {
    use objc2_core_foundation::CFBoolean;
    attribute(element, name)?
        .downcast::<CFBoolean>()
        .ok()
        .map(|value| value.value())
}

struct DraftEditor {
    target: FocusedTextTargetIdentifier,
    window: usize,
    document: Option<String>,
}

fn draft_field(target: &FocusedTextTargetIdentifier) -> Option<CFRetained<AXUIElement>> {
    unsafe extern "C" {
        fn tm_copy_draft_field(pid: i32) -> *mut AXUIElement;
    }
    let ptr = unsafe { tm_copy_draft_field(target.process_identifier as i32) };
    let field = unsafe { CFRetained::from_raw(NonNull::new(ptr)?) };
    (target_identifier(&field).ok()?.eq(target)).then_some(field)
}

pub(super) fn draft_editor(
    snapshot: &FocusedInsertionSnapshot,
) -> Option<Box<dyn super::draft::Editor>> {
    let field = draft_field(&snapshot.target_identifier)?;
    let window = element_attribute(&field, "AXWindow")?;
    unsafe {
        window.set_messaging_timeout(0.2);
    }
    Some(Box::new(DraftEditor {
        target: snapshot.target_identifier.clone(),
        window: CFHash(Some(&window)),
        document: string_attribute(&window, "AXDocument"),
    }))
}

impl DraftEditor {
    fn field(&self) -> Option<CFRetained<AXUIElement>> {
        let field = draft_field(&self.target)?;
        let window = element_attribute(&field, "AXWindow")?;
        unsafe {
            window.set_messaging_timeout(0.2);
        }
        (CFHash(Some(&window)) == self.window
            && string_attribute(&window, "AXDocument") == self.document)
            .then_some(field)
    }

    fn buffer(field: &AXUIElement) -> Option<super::draft::Buffer> {
        let value = attribute(field, "AXValue")?.downcast::<CFString>().ok()?;
        if value.length() > OBSERVATION_LIMIT as isize {
            return None;
        }
        Some(super::draft::Buffer {
            value: value.to_string().encode_utf16().collect(),
            selection: selected_range(field)?,
        })
    }
}

impl super::draft::Editor for DraftEditor {
    fn read(&self) -> Option<super::draft::Buffer> {
        let field = self.field()?;
        Self::buffer(&field)
    }

    fn select(&self, selection: FocusedTextSelection, permit: &dyn Fn() -> bool) -> bool {
        let Some(field) = self.field() else {
            return false;
        };
        let mut range = CFRange {
            location: selection.location as isize,
            length: selection.length as isize,
        };
        unsafe {
            let Some(value) = AXValue::new(AXValueType::CFRange, NonNull::from(&mut range).cast())
            else {
                return false;
            };
            if !permit() {
                return false;
            }
            field.set_attribute_value(&CFString::from_static_str("AXSelectedTextRange"), &value)
                == AXError::Success
        }
    }

    fn replace(
        &self,
        expected: &super::draft::Buffer,
        text: &str,
        permit: &dyn Fn() -> bool,
    ) -> bool {
        let Some(field) = self.field() else {
            return false;
        };
        if numeric_input(&field) || Self::buffer(&field).as_ref() != Some(expected) {
            return false;
        }
        let value = CFString::from_str(text);
        if !permit() {
            return false;
        }
        unsafe {
            field.set_attribute_value(&CFString::from_static_str("AXSelectedText"), &value)
                == AXError::Success
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::insertion::TextInsertionFormatter;

    #[test]
    fn an_unresolved_focus_chain_cannot_fall_back_to_its_container() {
        use crate::clipboard::DrawTarget;
        let last = next_focus_depth(1).unwrap();
        assert_eq!(last, 0);
        let unresolved = next_focus_depth(last).map(|_| None);
        assert_eq!(
            DrawTarget::from_capture(unresolved),
            DrawTarget::Unavailable
        );
    }

    #[test]
    fn a_nested_password_field_invalidates_an_unchanged_container() {
        let container = 1;
        let password = 2;
        let nested = std::cell::Cell::new(None);
        let check = || {
            same_public_input(&container, Some(&container), nested.get().as_ref(), |id| {
                Ok(*id == password)
            })
        };
        assert!(check().unwrap());
        let result = super::super::while_focused(
            || {
                nested.set(Some(password));
                Ok(container)
            },
            check,
        );
        assert!(result.is_err());
        assert!(!same_public_input(&container, Some(&container), None, |_| Ok(true)).unwrap());
        assert!(
            !same_public_input(&password, Some(&container), Some(&password), |_| Ok(true)).unwrap()
        );
        assert!(
            same_public_input(&container, Some(&container), None, |_| anyhow::bail!(
                "timeout"
            ))
            .is_err()
        );
    }

    #[test]
    fn a_secure_role_or_either_protection_flag_alone_blocks_field_reads() {
        assert!(protected_field(
            "AXSecureTextField",
            || panic!("role alone is sufficient"),
            |_| panic!()
        )
        .unwrap());
        for flag in ["AXSecure", "AXContainsProtectedContent"] {
            assert!(protected_field("AXGroup", || Ok(false), |name| Ok(name == flag)).unwrap());
            assert!(protected_field(
                "AXTextField",
                || Ok(false),
                |name| {
                    if name == flag {
                        anyhow::bail!("timeout");
                    }
                    Ok(false)
                }
            )
            .is_err());
        }
        assert!(!protected_field("AXTextArea", || Ok(false), |_| Ok(false)).unwrap());
    }

    #[test]
    fn an_unavailable_password_check_is_not_an_absent_subrole() {
        for status in [
            AXError::CannotComplete,
            AXError::APIDisabled,
            AXError::InvalidUIElement,
            AXError::Success,
        ] {
            assert!(protected_subrole(optional_ax_value(status, None)).is_err());
        }
        for status in [AXError::NoValue, AXError::AttributeUnsupported] {
            assert!(!protected_subrole(optional_ax_value(status, None)).unwrap());
        }
        for (subrole, secure) in [
            ("AXSecureTextField", true),
            ("AXPasswordField", true),
            ("AXSearchField", false),
        ] {
            let value = CFString::from_static_str(subrole).into();
            assert_eq!(protected_subrole(Ok(Some(value))).unwrap(), secure);
        }
    }

    #[test]
    fn missing_focus_cannot_be_used_for_a_canvas_paste() {
        use crate::clipboard::DrawTarget;
        let capture = |role| DrawTarget::from_capture(confirm_non_text_role(role).map(|()| None));
        for role in [
            None,
            Some("AXWindow"),
            Some("AXUnknown"),
            Some("AXTextField"),
            Some("AXSecureTextField"),
        ] {
            assert_eq!(capture(role), DrawTarget::Unavailable);
        }
        assert_eq!(capture(Some("AXCanvas")), DrawTarget::NoField);
        assert_eq!(capture(Some("AXList")), DrawTarget::NoField);
    }

    #[test]
    fn native_read_only_text_area_requires_an_enabled_paste_command() {
        // AppKit NSTextView omits AXEditable in both editable and read-only
        // states; its text setters distinguish those states.
        assert!(accepts_text_changes(
            true,
            None,
            Some(true),
            Some(true),
            || { panic!("editable fields should not query menus") }
        ));
        assert!(!accepts_text_changes(
            true,
            None,
            Some(false),
            Some(false),
            || false
        ));
        assert!(accepts_text_changes(
            true,
            None,
            Some(false),
            Some(false),
            || { true }
        ));
        assert!(!accepts_text_changes(
            true,
            Some(false),
            Some(true),
            None,
            || { true }
        ));
    }

    #[test]
    fn a_focused_web_page_can_route_paste_but_cannot_override_read_only() {
        assert!(page_handles_paste(Some("AXWebArea"), None, || true));
        assert!(!page_handles_paste(Some("AXWebArea"), None, || false));
        assert!(!page_handles_paste(
            Some("AXWebArea"),
            Some(false),
            || panic!()
        ));
        for role in [Some("AXGroup"), Some("AXTextArea"), Some("AXWindow"), None] {
            assert!(!page_handles_paste(role, None, || panic!()));
        }
    }

    #[test]
    fn focused_container_requires_writable_text_and_keyboard_paste() {
        assert!(!text_input_role(Some("AXGroup"), || true));
        for (value, selection) in [(None, None), (Some(true), None), (None, Some(false))] {
            assert!(!accepts_text_changes(false, None, value, selection, || {
                false
            }));
            assert!(!accepts_text_changes(false, None, value, selection, || {
                true
            }));
        }
        assert!(accepts_text_changes(false, None, None, Some(true), || true));
        assert!(!accepts_text_changes(false, None, None, Some(true), || {
            false
        }));
    }

    #[test]
    fn numeric_field_requires_a_text_selection_on_a_stepper() {
        assert!(text_input_role(Some("AXIncrementor"), || true));
        assert!(!text_input_role(Some("AXIncrementor"), || false));
        assert!(text_input_role(Some("AXTextField"), || false));
    }

    #[test]
    fn explicitly_read_only_container_does_not_query_paste() {
        assert!(!accepts_text_changes(
            false,
            Some(false),
            Some(true),
            None,
            || { panic!("an explicitly read-only target must be rejected") }
        ));
    }

    #[test]
    fn background_lookup_refuses_local_accessibility_before_entering_webkit() {
        std::thread::spawn(|| {
            assert!(MainThreadMarker::new().is_none());
            assert!(focused_text_input(std::process::id() as i32).is_none());
        })
        .join()
        .unwrap();
    }

    fn paragraphs(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| (*value).to_string()).collect()
    }

    #[test]
    fn empty_paragraph_uses_the_new_line_insertion_boundary() {
        let value = "Hey.\n";
        // Captured from ChatGPT: the empty paragraph contains a placeholder
        // newline, while AXValue has only the separator after "Hey.".
        let selection = empty_paragraph_selection(value, &paragraphs(&["Hey.", "\n"]), 1).unwrap();
        assert_eq!(
            selection,
            FocusedTextSelection {
                location: 5,
                length: 0
            }
        );
        let context = context(value, selection).unwrap();
        assert_eq!(context.text_before_cursor, value);
        assert_eq!(context.text_after_cursor, "");
        assert_eq!(
            TextInsertionFormatter::prepare("What's going on?", Some(&context)),
            "What's going on? "
        );
    }

    #[test]
    fn cursor_before_the_newline_keeps_same_line_spacing() {
        assert!(empty_paragraph_selection("Hey.\n", &paragraphs(&["Hey.", ""]), 0).is_none());
        let context = context(
            "Hey.\n",
            FocusedTextSelection {
                location: 4,
                length: 0,
            },
        )
        .unwrap();
        assert_eq!(
            TextInsertionFormatter::prepare("What's going on?", Some(&context)),
            " What's going on? "
        );
    }

    #[test]
    fn earlier_paragraphs_and_emoji_use_the_full_utf16_offset() {
        let value = "😀\nHey.\n\nFollowing";
        let selection =
            empty_paragraph_selection(value, &paragraphs(&["😀", "Hey.", "\n", "Following"]), 2)
                .unwrap();
        assert_eq!(selection.location, 8);
        let context = context(value, selection).unwrap();
        assert_eq!(context.text_before_cursor, "😀\nHey.\n");
        assert_eq!(context.text_after_cursor, "\nFollowing");
        assert_eq!(
            TextInsertionFormatter::prepare("What's going on?", Some(&context)),
            "What's going on? "
        );
    }

    #[test]
    fn consecutive_empty_paragraphs_keep_distinct_cursor_positions() {
        let value = "Hey.\n\n";
        let paragraphs = paragraphs(&["Hey.", "", "\n"]);
        let first = empty_paragraph_selection(value, &paragraphs, 1).unwrap();
        let second = empty_paragraph_selection(value, &paragraphs, 2).unwrap();
        assert_eq!(first.location, 5);
        assert_eq!(second.location, 6);
        assert_ne!(context(value, first), context(value, second));
    }

    #[test]
    fn inconsistent_paragraph_text_does_not_reposition_the_cursor() {
        let paragraphs = paragraphs(&["Hey.", ""]);
        for value in ["Hey.", "Hey.\r\n", "Hey.\n\n", "Hey.\nOutside the editor"] {
            assert!(empty_paragraph_selection(value, &paragraphs, 1).is_none());
        }
    }

    #[test]
    fn indentation_is_not_treated_as_an_empty_paragraph() {
        for indentation in [" ", "    ", "\t"] {
            let value = format!("Hey.\n{indentation}");
            assert!(
                empty_paragraph_selection(&value, &paragraphs(&["Hey.", indentation]), 1).is_none()
            );
            let context = context(
                &value,
                FocusedTextSelection {
                    location: value.encode_utf16().count(),
                    length: 0,
                },
            )
            .unwrap();
            assert_eq!(context.text_before_cursor, value);
            assert_eq!(
                TextInsertionFormatter::prepare("What's going on?", Some(&context)),
                "What's going on? "
            );
        }
    }
}
