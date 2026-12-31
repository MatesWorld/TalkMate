use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender, SyncSender};
use std::sync::Mutex;
use std::thread;
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use log::debug;
use windows::core::{Error as WindowsError, HRESULT};
use windows::Win32::Foundation::{
    RPC_E_CALL_REJECTED, RPC_E_DISCONNECTED, RPC_E_SERVERCALL_RETRYLATER, RPC_S_CALLPENDING,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
    SAFEARRAY,
};
use windows::Win32::System::Ole::{
    SafeArrayDestroy, SafeArrayGetDim, SafeArrayGetElement, SafeArrayGetLBound, SafeArrayGetUBound,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation8, IUIAutomation, IUIAutomationElement, IUIAutomationTextEditPattern,
    IUIAutomationTextPattern, IUIAutomationTextRange, IUIAutomationValuePattern,
    TextPatternRangeEndpoint_End, TextPatternRangeEndpoint_Start, TextUnit_Character,
    TextUnit_Line, UIA_ButtonControlTypeId, UIA_CheckBoxControlTypeId, UIA_ComboBoxControlTypeId,
    UIA_CustomControlTypeId, UIA_DocumentControlTypeId, UIA_EditControlTypeId,
    UIA_GroupControlTypeId, UIA_HyperlinkControlTypeId, UIA_IsReadOnlyAttributeId,
    UIA_ListControlTypeId, UIA_ListItemControlTypeId, UIA_MenuBarControlTypeId,
    UIA_MenuControlTypeId, UIA_MenuItemControlTypeId, UIA_PaneControlTypeId,
    UIA_RadioButtonControlTypeId, UIA_ScrollBarControlTypeId, UIA_SliderControlTypeId,
    UIA_SpinnerControlTypeId, UIA_SplitButtonControlTypeId, UIA_TabControlTypeId,
    UIA_TabItemControlTypeId, UIA_TextControlTypeId, UIA_TextEditPatternId, UIA_TextPatternId,
    UIA_TitleBarControlTypeId, UIA_ToolBarControlTypeId, UIA_TreeControlTypeId,
    UIA_TreeItemControlTypeId, UIA_ValuePatternId, UIA_E_ELEMENTNOTAVAILABLE,
};

use super::{
    CorrectionObservationValue, FocusedInsertionSnapshot, FocusedTextContext, FocusedTextSelection,
    FocusedTextTargetIdentifier, ReadOnlySelection, READ_ONLY_SELECTION_LIMIT,
};

const CONTEXT_SIDE_LIMIT: i32 = crate::cleanup::ContextualCleanup::CONTEXT_CHARS_PER_SIDE as i32;
const SELECTION_CONTEXT_LIMIT: usize = 700;
const UIA_RETRY_ATTEMPTS: usize = 3;
const UIA_RETRY_INTERVAL: Duration = Duration::from_millis(40);
const UIA_RESPONSE_TIMEOUT: Duration = Duration::from_millis(1_500);
const EDITABLE_ANCESTOR_LIMIT: usize = 8;
/// How far above the focused element a selection outside a field may be.
const READ_ONLY_ANCESTOR_LIMIT: usize = 8;

#[path = "windows_destination.rs"]
mod destination;
mod draft;
#[path = "windows_window_text.rs"]
pub(super) mod window_text;

pub struct WindowsAutomationWorker {
    state: Mutex<WorkerState>,
}

struct WorkerState {
    generation: u64,
    requests: Sender<WorkerRequest>,
}

impl WindowsAutomationWorker {
    pub fn new() -> Result<Self> {
        Ok(Self {
            state: Mutex::new(WorkerState {
                generation: 0,
                requests: spawn_worker()?,
            }),
        })
    }

    fn replace_unresponsive_worker(&self, generation: u64) {
        let Ok(mut state) = self.state.lock() else {
            return;
        };
        if state.generation != generation {
            return;
        }
        match spawn_worker() {
            Ok(requests) => {
                state.generation = state.generation.wrapping_add(1);
                state.requests = requests;
            }
            Err(error) => debug!("Failed to replace Windows UI Automation worker: {error:#}"),
        }
    }

    pub fn capture(
        &self,
        with_destination: bool,
        with_text: bool,
    ) -> Result<Option<FocusedInsertionSnapshot>> {
        self.request(|reply| WorkerRequest::Capture {
            with_destination,
            with_text,
            reply,
        })?
        .into_snapshot()
    }

    pub(super) fn draft_editor(
        &self,
        snapshot: &FocusedInsertionSnapshot,
    ) -> Option<Box<dyn super::draft::Editor>> {
        let target = snapshot.target_identifier.clone();
        let handle = self
            .request(|reply| WorkerRequest::DraftHandle { target, reply })
            .ok()??;
        Some(Box::new(draft::EditControl {
            handle,
            pid: snapshot.target_identifier.process_identifier,
        }))
    }

    pub fn observation_value(
        &self,
        expected: &FocusedInsertionSnapshot,
    ) -> Result<Option<CorrectionObservationValue>> {
        self.request(|reply| WorkerRequest::ObservationValue {
            expected: expected.clone(),
            reply,
        })
    }

    /// Text selected where nothing can be typed, for Write for me.
    pub fn read_only_selection(&self) -> Result<Option<ReadOnlySelection>> {
        self.request(|reply| WorkerRequest::ReadOnlySelection { reply })
    }

    fn request<T>(
        &self,
        make_request: impl FnOnce(SyncSender<Result<T>>) -> WorkerRequest,
    ) -> Result<T> {
        let (generation, requests) = {
            let state = self
                .state
                .lock()
                .map_err(|_| anyhow!("Windows UI Automation worker state was poisoned"))?;
            (state.generation, state.requests.clone())
        };
        let (reply, response) = mpsc::sync_channel(1);
        if requests.send(make_request(reply)).is_err() {
            self.replace_unresponsive_worker(generation);
            return Err(anyhow!("Windows UI Automation worker stopped"));
        }
        match response.recv_timeout(UIA_RESPONSE_TIMEOUT) {
            Ok(result) => result,
            Err(RecvTimeoutError::Timeout) => {
                self.replace_unresponsive_worker(generation);
                Err(anyhow!("Windows UI Automation worker timed out"))
            }
            Err(RecvTimeoutError::Disconnected) => {
                self.replace_unresponsive_worker(generation);
                Err(anyhow!("Windows UI Automation worker did not respond"))
            }
        }
    }
}

fn spawn_worker() -> Result<Sender<WorkerRequest>> {
    let (requests, receiver) = mpsc::channel();
    thread::Builder::new()
        .name("talkmate-uia".into())
        .spawn(move || run_worker(receiver))
        .context("start Windows UI Automation worker")?;
    Ok(requests)
}

enum WorkerRequest {
    DraftHandle {
        target: FocusedTextTargetIdentifier,
        reply: SyncSender<Result<Option<isize>>>,
    },
    Capture {
        with_destination: bool,
        with_text: bool,
        reply: SyncSender<Result<CaptureOutcome>>,
    },
    ObservationValue {
        expected: FocusedInsertionSnapshot,
        reply: SyncSender<Result<Option<CorrectionObservationValue>>>,
    },
    ReadOnlySelection {
        reply: SyncSender<Result<Option<ReadOnlySelection>>>,
    },
}

fn run_worker(receiver: Receiver<WorkerRequest>) {
    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let com_result = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }
        .ok()
        .context("initialize Windows UI Automation MTA");
    let _guard = ComGuard(com_result.is_ok());
    let automation = match com_result {
        Ok(()) => unsafe { CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER) }
            .context("create Windows UI Automation client"),
        Err(error) => Err(error),
    }
    .map_err(|error| format!("{error:#}"));

    for request in receiver {
        match request {
            WorkerRequest::DraftHandle { target, reply } => {
                let result = worker_automation(&automation).and_then(|uia| unsafe {
                    let field = uia.GetFocusedElement()?;
                    if target_identifier(&field)? != target
                        || field.CurrentIsPassword()?.as_bool()
                        || !field.CurrentHasKeyboardFocus()?.as_bool()
                    {
                        return Ok(None);
                    }
                    Ok(Some(field.CurrentNativeWindowHandle()?.0 as isize))
                });
                let _ = reply.send(result);
            }
            WorkerRequest::Capture {
                with_destination,
                with_text,
                reply,
            } => {
                let result = worker_automation(&automation).and_then(|uia| {
                    with_capture_retry(|| capture_with(uia, with_destination, with_text))
                });
                let _ = reply.send(result);
            }
            WorkerRequest::ObservationValue { expected, reply } => {
                let result = worker_automation(&automation)
                    .and_then(|uia| with_error_retry(|| observation_value_with(uia, &expected)));
                let _ = reply.send(result);
            }
            WorkerRequest::ReadOnlySelection { reply } => {
                let result = worker_automation(&automation)
                    .and_then(|uia| with_error_retry(|| read_only_selection_with(uia)));
                let _ = reply.send(result);
            }
        }
    }
}

fn worker_automation(
    automation: &std::result::Result<IUIAutomation, String>,
) -> Result<&IUIAutomation> {
    automation
        .as_ref()
        .map_err(|error| anyhow!(error.to_owned()))
}

fn with_error_retry<T>(mut operation: impl FnMut() -> Result<T>) -> Result<T> {
    for attempt in 0..UIA_RETRY_ATTEMPTS {
        match operation() {
            Ok(value) => return Ok(value),
            Err(error) => {
                if attempt + 1 == UIA_RETRY_ATTEMPTS || !is_retryable_uia_error(&error) {
                    return Err(error);
                }
                thread::sleep(UIA_RETRY_INTERVAL);
            }
        }
    }
    unreachable!("UI Automation retry loop runs at least once")
}

fn with_capture_retry(
    mut operation: impl FnMut() -> Result<CaptureOutcome>,
) -> Result<CaptureOutcome> {
    for attempt in 0..UIA_RETRY_ATTEMPTS {
        match operation() {
            Ok(CaptureOutcome::Unavailable(reason)) if attempt + 1 < UIA_RETRY_ATTEMPTS => {
                let _ = reason;
                thread::sleep(UIA_RETRY_INTERVAL);
            }
            Ok(outcome) => return Ok(outcome),
            Err(error) if attempt + 1 < UIA_RETRY_ATTEMPTS && is_retryable_uia_error(&error) => {
                thread::sleep(UIA_RETRY_INTERVAL);
            }
            Err(error) => return Err(error),
        }
    }
    unreachable!("UI Automation retry loop runs at least once")
}

fn is_retryable_uia_error(error: &anyhow::Error) -> bool {
    let Some(error) = error.downcast_ref::<WindowsError>() else {
        return false;
    };
    let code = error.code();
    code == RPC_E_CALL_REJECTED
        || code == RPC_E_SERVERCALL_RETRYLATER
        || code == RPC_E_DISCONNECTED
        || code == RPC_S_CALLPENDING
        || code == HRESULT(UIA_E_ELEMENTNOTAVAILABLE as i32)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum CaptureUnavailableReason {
    NoKeyboardFocus,
    Disabled,
    NoEditableTextInput,
    SecurityStateUnavailable,
}

impl CaptureUnavailableReason {
    fn as_str(self) -> &'static str {
        match self {
            Self::NoKeyboardFocus => "no_keyboard_focus",
            Self::Disabled => "disabled_target",
            Self::NoEditableTextInput => "no_editable_text_input",
            Self::SecurityStateUnavailable => "security_state_unavailable",
        }
    }
}

#[derive(Debug)]
enum CaptureOutcome {
    Captured(FocusedInsertionSnapshot),
    Unavailable(CaptureUnavailableReason),
}

impl CaptureOutcome {
    fn into_snapshot(self) -> Result<Option<FocusedInsertionSnapshot>> {
        match self {
            Self::Captured(snapshot) => Ok(Some(snapshot)),
            // Only a known non-editor may use the canvas/file-manager paste.
            // Missing focus or protection information must never enable it.
            Self::Unavailable(CaptureUnavailableReason::NoEditableTextInput) => Ok(None),
            Self::Unavailable(reason) => Err(anyhow!(
                "Focused insertion snapshot unavailable: {}",
                reason.as_str()
            )),
        }
    }
}

fn capture_with(
    automation: &IUIAutomation,
    with_destination: bool,
    with_text: bool,
) -> Result<CaptureOutcome> {
    unsafe {
        let focused = automation
            .GetFocusedElement()
            .context("read focused UI Automation element")?;
        if !focused
            .CurrentHasKeyboardFocus()
            .is_ok_and(|value| value.as_bool())
        {
            return Ok(CaptureOutcome::Unavailable(
                CaptureUnavailableReason::NoKeyboardFocus,
            ));
        }
        if !focused.CurrentIsEnabled()?.as_bool() {
            return Ok(CaptureOutcome::Unavailable(
                CaptureUnavailableReason::Disabled,
            ));
        }
        let CaptureOutcome::Captured(snapshot) = capture_element(&focused)? else {
            return Ok(CaptureOutcome::Unavailable(
                CaptureUnavailableReason::SecurityStateUnavailable,
            ));
        };
        if snapshot.secure {
            return Ok(CaptureOutcome::Captured(snapshot));
        }
        let target = resolve_paste_target(automation, focused.clone())?;
        super::while_focused(
            || {
                capture_focused(
                    automation,
                    &focused,
                    &target,
                    snapshot,
                    with_destination,
                    with_text,
                )
            },
            || {
                let now = automation.GetFocusedElement()?;
                Ok(still_public(&target, &now, |element| {
                    Ok(element.CurrentIsEnabled()?.as_bool()
                        && !element.CurrentIsPassword()?.as_bool())
                })? && automation.CompareElements(&focused, &now)?.as_bool()
                    && now.CurrentHasKeyboardFocus()?.as_bool())
            },
        )
    }
}

/// Password mode can change without changing a control's runtime ID.
/// After reading context, verify both the enclosing editor and its child.
fn still_public<T>(
    target: &PasteTarget<T>,
    focused: &T,
    mut check: impl FnMut(&T) -> Result<bool>,
) -> Result<bool> {
    if let PasteTarget::Editable(editor) = target {
        if !check(editor)? {
            return Ok(false);
        }
    }
    check(focused)
}

fn capture_focused(
    automation: &IUIAutomation,
    focused: &IUIAutomationElement,
    target: &PasteTarget<IUIAutomationElement>,
    mut snapshot: FocusedInsertionSnapshot,
    with_destination: bool,
    with_text: bool,
) -> Result<CaptureOutcome> {
    unsafe {
        // Keep the actual focused element's identity for correction tracking.
        // An editor UI Automation cannot confirm (Word, an Excel cell, a
        // remote desktop) is still a paste target: the paste then has to be
        // read to count. Only a target that refuses text blocks the paste.
        let (editor, unverified) = match target {
            PasteTarget::Editable(editor) => (editor, false),
            PasteTarget::Unrecognized(focused) => (focused, true),
            PasteTarget::Document => {
                // The window can route Ctrl+V to its own editor. Require a
                // clipboard read without using the page as a field for context.
                snapshot.unverified = true;
                return Ok(CaptureOutcome::Captured(snapshot));
            }
            PasteTarget::Blocked => {
                return Ok(CaptureOutcome::Unavailable(
                    CaptureUnavailableReason::NoEditableTextInput,
                ));
            }
        };
        snapshot.unverified = unverified;
        // A focused child may belong to a protected editor. Check this outside
        // optional text capture so a provider error cannot permit a paste.
        snapshot.secure |= editor.CurrentIsPassword()?.as_bool();
        if with_destination && !snapshot.secure {
            let process = snapshot.target_identifier.process_identifier;
            snapshot.destination = destination::read(automation, focused, process);
        }
        // Permission to try Ctrl+V does not imply permission to read the
        // surrounding document for cleanup, formatting or correction.
        if !snapshot.secure && !snapshot.unverified {
            snapshot.numeric = numeric_input(editor);
            if with_text {
                let text = (|| {
                    let pattern = editor
                        .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)?;
                    capture_text(&pattern, snapshot.secure)
                })();
                apply_optional_text(&mut snapshot, text);
            }
        }
        debug!(
            "Focused insertion snapshot captured: selection={} context={} secure={} unverified={}",
            snapshot.selection.is_some(),
            snapshot.context.is_some(),
            snapshot.secure,
            snapshot.unverified
        );
        Ok(CaptureOutcome::Captured(snapshot))
    }
}

unsafe fn numeric_input(editor: &IUIAutomationElement) -> Option<super::NumericField> {
    use windows::Win32::Globalization::{GetLocaleInfoW, LOCALE_SDECIMAL, LOCALE_USER_DEFAULT};
    use windows::Win32::UI::WindowsAndMessaging::{
        GetClassNameW, GetWindowLongW, ES_NUMBER, GWL_STYLE,
    };

    let kind = editor.CurrentControlType().ok()?;
    // ES_NUMBER is meaningful only on a native Edit, never on a browser window.
    if kind == UIA_EditControlTypeId {
        if let Ok(hwnd) = editor.CurrentNativeWindowHandle() {
            let mut class = [0; 32];
            if !hwnd.0.is_null()
                && GetClassNameW(hwnd, &mut class) == 4
                && String::from_utf16_lossy(&class[..4]).eq_ignore_ascii_case("Edit")
                && GetWindowLongW(hwnd, GWL_STYLE) & ES_NUMBER != 0
            {
                return Some(super::NumericField::Digits);
            }
        }
    }
    if kind == UIA_SpinnerControlTypeId
        || editor
            .CurrentAriaRole()
            .is_ok_and(|role| role.to_string() == "spinbutton")
    {
        let mut buffer = [0; 8];
        let count = GetLocaleInfoW(LOCALE_USER_DEFAULT, LOCALE_SDECIMAL, Some(&mut buffer));
        let separator = if count > 1 {
            String::from_utf16_lossy(&buffer[..count as usize - 1])
        } else {
            ".".into()
        };
        return Some(super::NumericField::Decimal(separator));
    }
    None
}

unsafe fn capture_element(element: &IUIAutomationElement) -> Result<CaptureOutcome> {
    let target_identifier = target_identifier(element)?;
    let secure = match element.CurrentIsPassword() {
        Ok(value) => value.as_bool(),
        Err(_) => {
            return Ok(CaptureOutcome::Unavailable(
                CaptureUnavailableReason::SecurityStateUnavailable,
            ));
        }
    };
    Ok(CaptureOutcome::Captured(FocusedInsertionSnapshot {
        target_identifier,
        selection: None,
        context: None,
        secure,
        destination: None,
        numeric: None,
        unverified: false,
    }))
}

fn apply_optional_text(
    snapshot: &mut FocusedInsertionSnapshot,
    text: Result<(Option<FocusedTextSelection>, Option<FocusedTextContext>)>,
) {
    match text {
        Ok((selection, context)) => {
            snapshot.selection = selection;
            snapshot.context = context;
        }
        Err(error) => {
            debug!("Focused text details unavailable; retaining target identity: {error:#}")
        }
    }
}

fn observation_value_with(
    automation: &IUIAutomation,
    expected: &FocusedInsertionSnapshot,
) -> Result<Option<CorrectionObservationValue>> {
    if expected.secure || expected.unverified {
        return Ok(None);
    }
    unsafe {
        let focused = automation
            .GetFocusedElement()
            .context("read focused UI Automation element")?;
        if !focused
            .CurrentHasKeyboardFocus()
            .is_ok_and(|value| value.as_bool())
        {
            return Ok(None);
        }
        if target_identifier(&focused)? != expected.target_identifier
            || focused.CurrentIsPassword()?.as_bool()
        {
            return Ok(None);
        }
        let PasteTarget::Editable(element) = resolve_paste_target(automation, focused)? else {
            return Ok(None);
        };
        let secure = element
            .CurrentIsPassword()
            .context("read focused password state")?
            .as_bool();
        if secure {
            return Ok(None);
        }
        let pattern =
            match element.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) {
                Ok(pattern) => pattern,
                Err(_) => return Ok(None),
            };
        let selections = pattern.GetSelection()?;
        if selections.Length()? != 1 {
            return Ok(None);
        }
        let selection = selections.GetElement(0)?;
        let document = pattern.DocumentRange()?;
        let value = document.GetText(20_001)?.to_string();
        if value.encode_utf16().count() > 20_000 {
            return Ok(None);
        }
        let (Some(selection), _) = capture_text_range(&document, &selection, false)? else {
            return Ok(None);
        };
        Ok(Some(CorrectionObservationValue {
            value,
            selection_location: selection.location,
            selection_length: selection.length,
        }))
    }
}

/// Text selected where nothing can be typed, for Write for me: the focused
/// element's own selection, or the nearest one above it that has one. The app
/// is checked before anything is read, and a password field is never read.
fn read_only_selection_with(automation: &IUIAutomation) -> Result<Option<ReadOnlySelection>> {
    unsafe {
        let focused = automation
            .GetFocusedElement()
            .context("read focused UI Automation element")?;
        let process = focused.CurrentProcessId().context("read focused process")? as u32;
        if process == std::process::id() {
            return Ok(None);
        }
        let found = |secure, destination, text| {
            Ok(Some(ReadOnlySelection {
                process_identifier: process,
                secure,
                destination,
                text,
            }))
        };
        if focused.CurrentIsPassword()?.as_bool() {
            return found(true, None, None);
        }
        let destination = destination::read(automation, &focused, process);
        if !crate::insertion::window_text::context_allowed(destination.as_ref()) {
            return found(false, destination, None);
        }
        let walker = automation
            .ControlViewWalker()
            .context("create UI Automation control walker")?;
        let mut current = focused;
        for _ in 0..READ_ONLY_ANCESTOR_LIMIT {
            if current.CurrentProcessId()? as u32 != process {
                break;
            }
            if current.CurrentIsPassword()?.as_bool() {
                return found(true, None, None);
            }
            if let Ok(pattern) =
                current.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
            {
                // Some child elements expose a text pattern but selection
                // is supported only by the containing editor.
                if let Ok(Some(text)) = selected_text(&pattern) {
                    return found(false, destination, Some(text));
                }
            }
            let Ok(parent) = walker.GetParentElement(&current) else {
                break;
            };
            current = parent;
        }
        Ok(None)
    }
}

/// The text of a pattern's one selection, when it has one that is not empty.
unsafe fn selected_text(pattern: &IUIAutomationTextPattern) -> Result<Option<String>> {
    let selections = pattern.GetSelection().context("read selection")?;
    if selections.Length()? != 1 {
        return Ok(None);
    }
    let text = selections
        .GetElement(0)?
        .GetText(READ_ONLY_SELECTION_LIMIT as i32)?
        .to_string();
    Ok(Some(text).filter(|text| !text.trim().is_empty()))
}

/// The program file (`WINWORD.EXE`) of `process`.
pub(super) fn program_file(process: u32) -> Option<String> {
    let path = unsafe { destination::program_path(process) }?;
    path.rsplit('\\').next().map(str::to_string)
}

enum PasteTarget<T> {
    /// UI Automation confirms this element takes text.
    Editable(T),
    /// Nothing confirms or refuses text: the focused element.
    Unrecognized(T),
    /// The document itself has focus and may handle paste for the window.
    Document,
    /// Read-only or a control that is not for text.
    Blocked,
}

unsafe fn resolve_paste_target(
    automation: &IUIAutomation,
    focused: IUIAutomationElement,
) -> Result<PasteTarget<IUIAutomationElement>> {
    // Create the walker only if the focused provider needs an ancestor.
    let mut walker = None;
    let resolved = resolve_text_input_ancestor(
        focused.clone(),
        |element| text_input_eligibility(element),
        |element| {
            if walker.is_none() {
                walker = Some(
                    automation
                        .ControlViewWalker()
                        .context("create UI Automation control walker")?,
                );
            }
            parent_result(walker.as_ref().unwrap().GetParentElement(element))
        },
    )?;
    Ok(match resolved {
        PasteTarget::Unrecognized(_) => PasteTarget::Unrecognized(focused),
        other => other,
    })
}

/// UI Automation returns S_OK and a null interface at the root. The
/// Windows binding represents that as Error::empty() with a success code.
/// A failed call cannot rule out a password field higher in the tree.
fn parent_result<T>(result: windows::core::Result<T>) -> Result<Option<T>> {
    match result {
        Ok(parent) => Ok(Some(parent)),
        Err(error) if error.code() == HRESULT(0) => Ok(None),
        Err(error) => Err(error).context("read UI Automation parent"),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum TextInputEligibility {
    Editable,
    SearchParent,
    Document,
    /// Stop searching; nothing here refuses text either.
    Unrecognized,
    Blocked,
}

fn resolve_text_input_ancestor<T>(
    mut element: T,
    mut eligibility: impl FnMut(&T) -> Result<TextInputEligibility>,
    mut parent: impl FnMut(&T) -> Result<Option<T>>,
) -> Result<PasteTarget<T>> {
    for depth in 0..=EDITABLE_ANCESTOR_LIMIT {
        match eligibility(&element)? {
            TextInputEligibility::Editable => return Ok(PasteTarget::Editable(element)),
            TextInputEligibility::Document if depth == 0 => return Ok(PasteTarget::Document),
            TextInputEligibility::Document | TextInputEligibility::Blocked => {
                return Ok(PasteTarget::Blocked);
            }
            TextInputEligibility::Unrecognized => break,
            TextInputEligibility::SearchParent => {}
        }
        if depth == EDITABLE_ANCESTOR_LIMIT {
            anyhow::bail!("Could not verify the editor within the ancestor limit");
        }
        let Some(next) = parent(&element)? else { break };
        element = next;
    }
    Ok(PasteTarget::Unrecognized(element))
}

unsafe fn text_input_eligibility(element: &IUIAutomationElement) -> Result<TextInputEligibility> {
    // Blocked allows native canvas paste. An inaccessible, disabled or
    // protected candidate (including an ancestor) must stop all insertion.
    if !element.CurrentIsEnabled()?.as_bool() || element.CurrentIsPassword()?.as_bool() {
        anyhow::bail!("Disabled or protected paste target");
    }
    let control_type = Some(element.CurrentControlType()?.0);
    // A TextPattern is optional: controls reached through the MSAA proxy
    // (for example Chromium without its UI Automation provider) only expose a
    // ValuePattern, and that is enough to know they accept text.
    let supports_text_edit = element
        .GetCurrentPatternAs::<IUIAutomationTextEditPattern>(UIA_TextEditPatternId)
        .is_ok();
    let text_is_read_only = element
        .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
        .ok()
        .and_then(|pattern| pattern.DocumentRange().ok())
        .and_then(|range| range.GetAttributeValue(UIA_IsReadOnlyAttributeId).ok())
        .and_then(|value| bool::try_from(&value).ok());
    let value_is_read_only = element
        .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
        .ok()
        .and_then(|pattern| pattern.CurrentIsReadOnly().ok())
        .map(|value| value.as_bool());
    let eligibility = classify_text_input(
        control_type,
        supports_text_edit,
        text_is_read_only,
        value_is_read_only,
    );
    // Metadata only: never log the field's name, value, selection or page text.
    debug!(
        "Focused target candidate: control_type={control_type:?} enabled=true \
         text_edit={supports_text_edit} text_read_only={text_is_read_only:?} \
         value_read_only={value_is_read_only:?} eligibility={eligibility:?}"
    );
    Ok(eligibility)
}

/// Whether an enabled element takes text, refuses it, or says neither.
fn classify_text_input(
    control_type: Option<i32>,
    supports_text_edit: bool,
    text_is_read_only: Option<bool>,
    value_is_read_only: Option<bool>,
) -> TextInputEligibility {
    if text_is_read_only == Some(true) {
        return TextInputEligibility::Blocked;
    }
    // Chromium reports the document's address as a read-only value. That
    // says nothing about a page-level paste handler (e.g. T3 Code's chat).
    if value_is_read_only == Some(true) {
        return if control_type == Some(UIA_DocumentControlTypeId.0)
            && (supports_text_edit || text_is_read_only == Some(false))
        {
            TextInputEligibility::Document
        } else {
            TextInputEligibility::Blocked
        };
    }
    if editable_descriptor(
        control_type,
        supports_text_edit,
        text_is_read_only,
        value_is_read_only,
    ) {
        TextInputEligibility::Editable
    } else if control_type == Some(UIA_DocumentControlTypeId.0) && text_is_read_only == Some(false)
    {
        // Word's writable document can sit inside a disabled top-level
        // window. Its own text range is a better signal than that window.
        TextInputEligibility::Unrecognized
    } else if control_type.is_some_and(is_non_text_control) {
        TextInputEligibility::Blocked
    } else if allows_editable_ancestor(control_type) {
        TextInputEligibility::SearchParent
    } else {
        TextInputEligibility::Unrecognized
    }
}

/// Controls whose paste key is not for typing: a button, a menu, a list of
/// files. A focused one, or one around the focus, blocks the paste.
fn is_non_text_control(control_type: i32) -> bool {
    [
        UIA_ButtonControlTypeId,
        UIA_CheckBoxControlTypeId,
        UIA_ComboBoxControlTypeId,
        UIA_HyperlinkControlTypeId,
        UIA_ListControlTypeId,
        UIA_ListItemControlTypeId,
        UIA_MenuBarControlTypeId,
        UIA_MenuControlTypeId,
        UIA_MenuItemControlTypeId,
        UIA_RadioButtonControlTypeId,
        UIA_ScrollBarControlTypeId,
        UIA_SliderControlTypeId,
        UIA_SpinnerControlTypeId,
        UIA_SplitButtonControlTypeId,
        UIA_TabControlTypeId,
        UIA_TabItemControlTypeId,
        UIA_TitleBarControlTypeId,
        UIA_ToolBarControlTypeId,
        UIA_TreeControlTypeId,
        UIA_TreeItemControlTypeId,
    ]
    .iter()
    .any(|kind| control_type == kind.0)
}

fn allows_editable_ancestor(control_type: Option<i32>) -> bool {
    // A focused button or other non-text control must not borrow its parent's
    // editability. Only editor containers and text children can use this path.
    control_type.is_some_and(|value| {
        [
            UIA_EditControlTypeId,
            UIA_GroupControlTypeId,
            UIA_DocumentControlTypeId,
            UIA_CustomControlTypeId,
            UIA_PaneControlTypeId,
            UIA_TextControlTypeId,
        ]
        .iter()
        .any(|kind| value == kind.0)
    })
}

fn editable_descriptor(
    control_type: Option<i32>,
    supports_text_edit: bool,
    text_is_read_only: Option<bool>,
    value_is_read_only: Option<bool>,
) -> bool {
    if text_is_read_only == Some(true) || value_is_read_only == Some(true) {
        return false;
    }
    match control_type {
        // Browser contenteditable regions can be Groups rather than Edits.
        // Require an editable pattern; the Group role alone proves nothing.
        Some(value)
            if value == UIA_EditControlTypeId.0
                || value == UIA_GroupControlTypeId.0
                || value == UIA_SpinnerControlTypeId.0 =>
        {
            supports_text_edit
                || text_is_read_only == Some(false)
                || value_is_read_only == Some(false)
        }
        Some(value) if value == UIA_DocumentControlTypeId.0 => {
            supports_text_edit || value_is_read_only == Some(false)
        }
        // Custom editors can expose their text through a containing pane.
        // A writable value alone could be a non-text widget, so require text.
        Some(value) if value == UIA_CustomControlTypeId.0 || value == UIA_PaneControlTypeId.0 => {
            supports_text_edit || text_is_read_only == Some(false)
        }
        _ => supports_text_edit,
    }
}

unsafe fn target_identifier(element: &IUIAutomationElement) -> Result<FocusedTextTargetIdentifier> {
    let process_identifier = element.CurrentProcessId().context("read focused process")? as u32;
    let element_identifier = runtime_identifier(element)?;
    Ok(FocusedTextTargetIdentifier {
        process_identifier,
        element_identifier,
    })
}

unsafe fn runtime_identifier(element: &IUIAutomationElement) -> Result<Vec<i32>> {
    struct SafeArrayGuard(*mut SAFEARRAY);
    impl Drop for SafeArrayGuard {
        fn drop(&mut self) {
            let _ = unsafe { SafeArrayDestroy(self.0) };
        }
    }

    let array = element.GetRuntimeId().context("read focused runtime ID")?;
    if array.is_null() {
        anyhow::bail!("focused runtime ID was empty");
    }
    let _guard = SafeArrayGuard(array);
    if SafeArrayGetDim(array) != 1 {
        anyhow::bail!("focused runtime ID was not one-dimensional");
    }
    let lower = SafeArrayGetLBound(array, 1).context("read runtime ID lower bound")?;
    let upper = SafeArrayGetUBound(array, 1).context("read runtime ID upper bound")?;
    if upper < lower || upper.saturating_sub(lower) > 255 {
        anyhow::bail!("focused runtime ID had invalid bounds");
    }
    let mut runtime_id = Vec::with_capacity((upper - lower + 1) as usize);
    for index in lower..=upper {
        let mut value = 0i32;
        SafeArrayGetElement(
            array,
            &index,
            (&mut value as *mut i32).cast::<core::ffi::c_void>(),
        )
        .context("read runtime ID element")?;
        runtime_id.push(value);
    }
    Ok(runtime_id)
}

unsafe fn capture_text(
    pattern: &IUIAutomationTextPattern,
    secure: bool,
) -> Result<(Option<FocusedTextSelection>, Option<FocusedTextContext>)> {
    let selections = pattern.GetSelection().context("read focused selection")?;
    if selections.Length()? != 1 {
        return Ok((None, None));
    }
    let range = selections.GetElement(0)?;
    capture_text_range(&pattern.DocumentRange()?, &range, secure)
}

unsafe fn capture_text_range(
    document: &IUIAutomationTextRange,
    range: &IUIAutomationTextRange,
    secure: bool,
) -> Result<(Option<FocusedTextSelection>, Option<FocusedTextContext>)> {
    // Chromium ranges can move through the entire page, even when obtained
    // from an editor's TextPattern. Keep surrounding context inside that editor.
    let bounded = range.Clone()?;
    let range = &bounded;
    if range.CompareEndpoints(
        TextPatternRangeEndpoint_Start,
        document,
        TextPatternRangeEndpoint_Start,
    )? < 0
    {
        return Ok((None, None));
    }
    if range.CompareEndpoints(
        TextPatternRangeEndpoint_End,
        document,
        TextPatternRangeEndpoint_End,
    )? > 0
    {
        // A caret after the final text node can sort beyond the editor's end
        // despite having no intervening text. Canonicalize that equivalent
        // position, but reject selections or carets spanning outside content.
        if range.CompareEndpoints(
            TextPatternRangeEndpoint_Start,
            range,
            TextPatternRangeEndpoint_End,
        )? != 0
        {
            return Ok((None, None));
        }
        let gap = document.Clone()?;
        gap.MoveEndpointByRange(
            TextPatternRangeEndpoint_Start,
            document,
            TextPatternRangeEndpoint_End,
        )?;
        gap.MoveEndpointByRange(
            TextPatternRangeEndpoint_End,
            range,
            TextPatternRangeEndpoint_End,
        )?;
        if !gap.GetText(1)?.is_empty() {
            return Ok((None, None));
        }
        range.MoveEndpointByRange(
            TextPatternRangeEndpoint_Start,
            document,
            TextPatternRangeEndpoint_End,
        )?;
        range.MoveEndpointByRange(
            TextPatternRangeEndpoint_End,
            document,
            TextPatternRangeEndpoint_End,
        )?;
    }
    let location = endpoint_position(document, range, TextPatternRangeEndpoint_Start)?;
    let end = endpoint_position(document, range, TextPatternRangeEndpoint_End)?;
    let mut selection = FocusedTextSelection {
        location,
        length: end.saturating_sub(location),
    };
    if secure || selection.length > SELECTION_CONTEXT_LIMIT {
        return Ok((Some(selection), None));
    }

    let before = range.Clone()?;
    before.MoveEndpointByRange(
        TextPatternRangeEndpoint_End,
        range,
        TextPatternRangeEndpoint_Start,
    )?;
    before.MoveEndpointByUnit(
        TextPatternRangeEndpoint_Start,
        TextUnit_Character,
        -CONTEXT_SIDE_LIMIT,
    )?;
    if before.CompareEndpoints(
        TextPatternRangeEndpoint_Start,
        document,
        TextPatternRangeEndpoint_Start,
    )? < 0
    {
        before.MoveEndpointByRange(
            TextPatternRangeEndpoint_Start,
            document,
            TextPatternRangeEndpoint_Start,
        )?;
    }

    let after = range.Clone()?;
    after.MoveEndpointByRange(
        TextPatternRangeEndpoint_Start,
        range,
        TextPatternRangeEndpoint_End,
    )?;
    after.MoveEndpointByUnit(
        TextPatternRangeEndpoint_End,
        TextUnit_Character,
        CONTEXT_SIDE_LIMIT,
    )?;
    if after.CompareEndpoints(
        TextPatternRangeEndpoint_End,
        document,
        TextPatternRangeEndpoint_End,
    )? > 0
    {
        after.MoveEndpointByRange(
            TextPatternRangeEndpoint_End,
            document,
            TextPatternRangeEndpoint_End,
        )?;
    }

    // Read the complete bounded range before limiting strings: UIA character
    // units and returned UTF-16 text lengths need not match (e.g. line breaks).
    let before_text = before.GetText(-1)?.to_string();
    let mut context = FocusedTextContext {
        text_before_cursor: before_text
            .chars()
            .rev()
            .take(CONTEXT_SIDE_LIMIT as usize)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect(),
        selected_text: range.GetText(SELECTION_CONTEXT_LIMIT as i32)?.to_string(),
        text_after_cursor: after.GetText(CONTEXT_SIDE_LIMIT)?.to_string(),
    };
    if range.CompareEndpoints(
        TextPatternRangeEndpoint_Start,
        range,
        TextPatternRangeEndpoint_End,
    )? == 0
    {
        if let Ok(line) = range.Clone() {
            if line.ExpandToEnclosingUnit(TextUnit_Line).is_ok()
                && range
                    .CompareEndpoints(
                        TextPatternRangeEndpoint_Start,
                        &line,
                        TextPatternRangeEndpoint_Start,
                    )
                    .is_ok_and(|position| position == 0)
                && line
                    .CompareEndpoints(
                        TextPatternRangeEndpoint_End,
                        document,
                        TextPatternRangeEndpoint_End,
                    )
                    .is_ok_and(|position| position <= 0)
            {
                if let Ok(line_text) = line.GetText(3) {
                    align_empty_line_context(&mut selection, &mut context, &line_text.to_string());
                }
            }
        }
    }
    Ok((Some(selection), Some(context)))
}

fn align_empty_line_context(
    selection: &mut FocusedTextSelection,
    context: &mut FocusedTextContext,
    line: &str,
) {
    // On Chromium's empty line after Shift+Enter, the caret is at the line's
    // start but GetText assigns its newline to the following range. Restore
    // the actual insertion boundary using the provider's line information.
    if matches!(line, "\n" | "\r" | "\r\n")
        && context
            .text_before_cursor
            .chars()
            .next_back()
            .is_some_and(|last| !last.is_whitespace())
        && context.text_after_cursor.starts_with(line)
    {
        context.text_before_cursor.push_str(line);
        context.text_after_cursor.drain(..line.len());
        selection.location += line.encode_utf16().count();
    }
}

unsafe fn endpoint_position(
    document: &IUIAutomationTextRange,
    range: &IUIAutomationTextRange,
    endpoint: windows::Win32::UI::Accessibility::TextPatternRangeEndpoint,
) -> Result<usize> {
    let prefix = document.Clone()?;
    prefix.MoveEndpointByRange(TextPatternRangeEndpoint_End, range, endpoint)?;
    Ok(prefix.GetText(-1)?.len())
}

#[cfg(test)]
#[path = "windows/range_tests.rs"]
mod range_tests;

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use windows::Win32::UI::Accessibility::UIA_DataItemControlTypeId;

    use super::*;

    fn snapshot(runtime_id: &[i32]) -> FocusedInsertionSnapshot {
        FocusedInsertionSnapshot {
            target_identifier: FocusedTextTargetIdentifier {
                process_identifier: 7,
                element_identifier: runtime_id.to_vec(),
            },
            selection: Some(FocusedTextSelection {
                location: 5,
                length: 0,
            }),
            context: Some(FocusedTextContext {
                text_before_cursor: "hello".into(),
                selected_text: String::new(),
                text_after_cursor: " world".into(),
            }),
            secure: false,
            destination: None,
            numeric: None,
            unverified: false,
        }
    }

    fn resolved<T>(target: PasteTarget<T>) -> (&'static str, Option<T>) {
        match target {
            PasteTarget::Editable(element) => ("editable", Some(element)),
            PasteTarget::Unrecognized(element) => ("unrecognized", Some(element)),
            PasteTarget::Document => ("document", None),
            PasteTarget::Blocked => ("blocked", None),
        }
    }

    #[test]
    fn read_only_document_text_is_not_editable() {
        assert!(!editable_descriptor(
            Some(UIA_DocumentControlTypeId.0),
            false,
            Some(true),
            None,
        ));
        assert!(editable_descriptor(
            Some(UIA_DocumentControlTypeId.0),
            true,
            None,
            None,
        ));
        assert!(!editable_descriptor(
            Some(UIA_DocumentControlTypeId.0),
            false,
            Some(false),
            None,
        ));
        assert!(editable_descriptor(
            Some(UIA_EditControlTypeId.0),
            false,
            Some(false),
            None,
        ));
        assert!(!editable_descriptor(
            Some(UIA_EditControlTypeId.0),
            false,
            None,
            None,
        ));
    }

    #[test]
    fn a_document_can_handle_paste_without_an_editor_having_focus() {
        // T3 Code's chat with focus on the page. ValuePattern describes the
        // page address, while the text range has mixed editability.
        for (edit, text) in [(true, None), (true, Some(false)), (false, Some(false))] {
            let target = resolve_text_input_ancestor(
                0,
                |_| {
                    Ok(classify_text_input(
                        Some(UIA_DocumentControlTypeId.0),
                        edit,
                        text,
                        Some(true),
                    ))
                },
                |_| -> Result<Option<i32>> { panic!("the page handles paste itself") },
            )
            .unwrap();
            assert!(matches!(target, PasteTarget::Document));
        }

        // A focused child cannot borrow the page's paste handler.
        let child = resolve_text_input_ancestor(
            0,
            |depth| {
                Ok(match *depth {
                    0 => TextInputEligibility::SearchParent,
                    _ => TextInputEligibility::Document,
                })
            },
            |depth| Ok(Some(depth + 1)),
        )
        .unwrap();
        assert!(matches!(child, PasteTarget::Blocked));
    }

    #[test]
    fn document_paste_does_not_override_read_only_text_or_fields() {
        for (kind, edit, text) in [
            (UIA_DocumentControlTypeId, true, Some(true)),
            (UIA_DocumentControlTypeId, false, None),
            (UIA_EditControlTypeId, true, None),
            (UIA_GroupControlTypeId, true, Some(false)),
        ] {
            assert_eq!(
                classify_text_input(Some(kind.0), edit, text, Some(true)),
                TextInputEligibility::Blocked
            );
        }
    }

    #[test]
    fn numeric_field_requires_an_editable_spinner() {
        let spinner = Some(UIA_SpinnerControlTypeId.0);
        assert_eq!(
            classify_text_input(spinner, false, Some(false), None),
            TextInputEligibility::Editable
        );
        assert_eq!(
            classify_text_input(spinner, false, None, None),
            TextInputEligibility::Blocked
        );
        assert_eq!(
            classify_text_input(spinner, true, Some(true), None),
            TextInputEligibility::Blocked
        );
    }

    #[test]
    fn writable_value_pattern_is_editable_without_text_pattern() {
        assert!(editable_descriptor(
            Some(UIA_EditControlTypeId.0),
            false,
            None,
            Some(false),
        ));
        assert!(editable_descriptor(
            Some(UIA_DocumentControlTypeId.0),
            false,
            None,
            Some(false),
        ));
    }

    #[test]
    fn browser_editor_groups_with_writable_patterns_are_editable() {
        // Chromium exposes a contenteditable div as a Group. Providers can
        // expose TextPattern or ValuePattern without TextEditPattern.
        for (text, value) in [(Some(false), None), (None, Some(false))] {
            assert!(editable_descriptor(
                Some(UIA_GroupControlTypeId.0),
                false,
                text,
                value,
            ));
        }
    }

    #[test]
    fn browser_editor_groups_need_explicit_editability() {
        assert!(!editable_descriptor(
            Some(UIA_GroupControlTypeId.0),
            false,
            None,
            None,
        ));
        // A read-only signal must win even if another pattern says editable.
        for (text, value) in [(Some(true), Some(false)), (None, Some(true))] {
            assert!(!editable_descriptor(
                Some(UIA_GroupControlTypeId.0),
                true,
                text,
                value,
            ));
        }
    }

    #[test]
    fn custom_editor_containers_require_writable_text() {
        for control_type in [UIA_CustomControlTypeId, UIA_PaneControlTypeId] {
            assert!(editable_descriptor(
                Some(control_type.0),
                false,
                Some(false),
                None
            ));
            assert!(!editable_descriptor(
                Some(control_type.0),
                false,
                None,
                Some(false)
            ));
            assert!(!editable_descriptor(
                Some(control_type.0),
                false,
                None,
                None
            ));
            assert!(!editable_descriptor(
                Some(control_type.0),
                true,
                Some(true),
                Some(false)
            ));
        }
    }

    #[test]
    fn focused_non_text_and_read_only_children_cannot_borrow_an_editable_parent() {
        for (control_type, text, value) in [
            (UIA_ButtonControlTypeId, None, None),
            (UIA_SliderControlTypeId, None, Some(false)),
            (UIA_TextControlTypeId, Some(true), None),
            (UIA_CustomControlTypeId, None, Some(true)),
        ] {
            let result = resolve_text_input_ancestor(
                0,
                |_| {
                    Ok(classify_text_input(
                        Some(control_type.0),
                        false,
                        text,
                        value,
                    ))
                },
                |_| -> Result<Option<i32>> { panic!("must not search an editable parent") },
            )
            .unwrap();
            assert_eq!(resolved(result), ("blocked", None));
        }
    }

    #[test]
    fn unsupported_editor_child_can_resolve_to_a_writable_container() {
        let result = resolve_text_input_ancestor(
            0,
            |element| {
                Ok(if *element == 1 {
                    classify_text_input(Some(UIA_PaneControlTypeId.0), false, Some(false), None)
                } else {
                    classify_text_input(Some(UIA_TextControlTypeId.0), false, None, None)
                })
            },
            |_| Ok(Some(1)),
        )
        .unwrap();
        assert_eq!(resolved(result), ("editable", Some(1)));
    }

    #[test]
    fn writable_word_document_stops_before_disabled_window() {
        // Word on Windows: focused document, two panes, disabled window.
        let result = resolve_text_input_ancestor(
            0,
            |depth| {
                Ok(match *depth {
                    0 => classify_text_input(
                        Some(UIA_DocumentControlTypeId.0),
                        false,
                        Some(false),
                        None,
                    ),
                    1 | 2 => classify_text_input(Some(UIA_PaneControlTypeId.0), false, None, None),
                    _ => TextInputEligibility::Blocked,
                })
            },
            |depth| Ok(Some(depth + 1)),
        )
        .unwrap();
        assert!(matches!(result, PasteTarget::Unrecognized(0)));
    }

    #[test]
    fn editors_ui_automation_cannot_confirm_are_unrecognized_not_blocked() {
        // An Excel cell: a DataItem with a writable ValuePattern.
        // A remote desktop: a pane with no text patterns at all.
        for (control_type, text, value) in [
            (UIA_DataItemControlTypeId, None, Some(false)),
            (UIA_PaneControlTypeId, None, None),
        ] {
            let result = resolve_text_input_ancestor(
                0,
                |element| {
                    Ok(if *element == 0 {
                        classify_text_input(Some(control_type.0), false, text, value)
                    } else {
                        // The window around the editor says nothing either.
                        TextInputEligibility::Unrecognized
                    })
                },
                |element| Ok((*element < 3).then_some(element + 1)),
            )
            .unwrap();
            assert!(
                matches!(result, PasteTarget::Unrecognized(_)),
                "{control_type:?}"
            );
        }
    }

    #[test]
    fn explicit_refusals_block_an_unrecognized_editor() {
        // Read-only text or value, and controls that are not for typing.
        for (control_type, text, value) in [
            (UIA_DocumentControlTypeId, Some(true), None),
            (UIA_DataItemControlTypeId, None, Some(true)),
            (UIA_ListItemControlTypeId, None, None),
            (UIA_MenuItemControlTypeId, None, None),
            (UIA_HyperlinkControlTypeId, None, None),
        ] {
            assert_eq!(
                classify_text_input(Some(control_type.0), false, text, value),
                TextInputEligibility::Blocked,
                "{control_type:?}"
            );
        }
        // A text child whose container refuses text is blocked too.
        let result = resolve_text_input_ancestor(
            0,
            |element| {
                Ok(if *element == 0 {
                    classify_text_input(Some(UIA_TextControlTypeId.0), false, None, None)
                } else {
                    classify_text_input(Some(UIA_DocumentControlTypeId.0), false, Some(true), None)
                })
            },
            |_| Ok(Some(1)),
        )
        .unwrap();
        assert_eq!(resolved(result), ("blocked", None));
    }

    #[test]
    fn editable_search_running_out_of_ancestors_is_unrecognized() {
        let result = resolve_text_input_ancestor(
            0,
            |_| {
                Ok(classify_text_input(
                    Some(UIA_GroupControlTypeId.0),
                    false,
                    None,
                    None,
                ))
            },
            |_| parent_result(Err(WindowsError::empty())),
        )
        .unwrap();
        assert_eq!(resolved(result), ("unrecognized", Some(0)));
    }

    /// Real edit controls in a window that is never shown or focused.
    #[test]
    fn leaving_out_the_text_keeps_every_other_field_detail() {
        use windows::core::w;
        use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
        use windows::Win32::UI::WindowsAndMessaging::{
            CreateWindowExW, DispatchMessageW, GetMessageW, PostMessageW, ES_NUMBER, ES_PASSWORD,
            MSG, WINDOW_STYLE, WM_QUIT, WS_CHILD, WS_POPUP,
        };
        let (send, receive) = mpsc::channel();
        // Its own thread answers UI Automation while this one asks.
        let windows = thread::spawn(move || unsafe {
            let create = |style, parent| {
                CreateWindowExW(
                    Default::default(),
                    w!("EDIT"),
                    w!("123"),
                    style,
                    0,
                    0,
                    100,
                    30,
                    parent,
                    None,
                    None,
                    None,
                )
                .unwrap()
            };
            let parent = create(WS_POPUP, None);
            let fields = [0, ES_NUMBER, ES_PASSWORD]
                .map(|style| create(WS_CHILD | WINDOW_STYLE(style as u32), Some(parent)));
            send.send(fields.map(|field| field.0 as isize)).unwrap();
            let mut message = MSG::default();
            while GetMessageW(&mut message, None, 0, 0).0 > 0 {
                DispatchMessageW(&message);
            }
        });
        let fields = receive.recv().unwrap();
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).ok().unwrap();
            {
                let automation: IUIAutomation =
                    CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER).unwrap();
                for (index, field) in fields.into_iter().enumerate() {
                    let element = automation.ElementFromHandle(HWND(field as _)).unwrap();
                    let target = PasteTarget::Editable(element.clone());
                    let read = |with_text| {
                        let CaptureOutcome::Captured(start) = capture_element(&element).unwrap()
                        else {
                            panic!("field unavailable")
                        };
                        capture_focused(&automation, &element, &target, start, false, with_text)
                            .unwrap()
                            .into_snapshot()
                            .unwrap()
                            .unwrap()
                    };
                    let mut full = read(true);
                    let bare = read(false);
                    assert_eq!(full.context.is_some(), index != 2);
                    assert_eq!(full.numeric.is_some(), index == 1);
                    assert_eq!(full.secure, index == 2);
                    full.selection = None;
                    full.context = None;
                    assert_eq!(bare, full);
                }
            }
            CoUninitialize();
            PostMessageW(Some(HWND(fields[0] as _)), WM_QUIT, WPARAM(0), LPARAM(0)).unwrap();
        }
        windows.join().unwrap();
    }

    #[test]
    fn password_mode_can_change_on_the_same_field_or_its_editor_during_capture() {
        let target = PasteTarget::Editable(1);
        for private in [None, Some(1), Some(2)] {
            let protected = Cell::new(None);
            let result = super::super::while_focused(
                || {
                    protected.set(private);
                    Ok(snapshot(&[2]))
                },
                || still_public(&target, &2, |id| Ok(protected.get() != Some(*id))),
            );
            assert_eq!(result.is_ok(), private.is_none());
        }
        assert!(still_public(&target, &2, |_| Err(anyhow!("access denied"))).is_err());
        assert!(!still_public(&PasteTarget::Document, &2, |_| Ok(false)).unwrap());
    }

    #[test]
    fn failed_parent_lookup_stops_insertion_instead_of_allowing_unverified_paste() {
        for code in [
            RPC_E_CALL_REJECTED,
            windows::Win32::Foundation::E_ACCESSDENIED,
        ] {
            let result = resolve_text_input_ancestor(
                0,
                |_| Ok(TextInputEligibility::SearchParent),
                |depth| {
                    if *depth == 0 {
                        parent_result(Ok(1))
                    } else {
                        parent_result(Err(WindowsError::from_hresult(code)))
                    }
                },
            );
            let Err(error) = result else {
                panic!("failed lookup allowed a paste")
            };
            assert_eq!(error.downcast_ref::<WindowsError>().unwrap().code(), code);
            assert_eq!(is_retryable_uia_error(&error), code == RPC_E_CALL_REJECTED);
        }
        let too_deep = resolve_text_input_ancestor(
            0,
            |_| Ok(TextInputEligibility::SearchParent),
            |depth| parent_result(Ok(depth + 1)),
        );
        assert!(too_deep.is_err());
    }

    #[test]
    fn missing_text_provider_retains_the_editable_target() {
        let expected = snapshot(&[42]);
        let mut empty = expected.clone();
        empty.selection = None;
        empty.context = None;
        let mut populated = empty.clone();
        apply_optional_text(
            &mut populated,
            Ok((expected.selection, expected.context.clone())),
        );
        assert_eq!(populated, expected);
        apply_optional_text(&mut populated, Ok((None, None)));
        assert_eq!(populated, empty);
        for details in [
            Err(anyhow!("TextPattern is unsupported")),
            Err(WindowsError::from_hresult(RPC_E_CALL_REJECTED).into()),
        ] {
            let mut current = empty.clone();
            apply_optional_text(&mut current, details);
            assert_eq!(current, empty);
        }
    }

    #[test]
    fn unavailable_candidate_cannot_enable_native_paste_or_borrow_a_parent() {
        for failed_depth in [0, 1] {
            let result = resolve_text_input_ancestor(
                0,
                |depth| {
                    if *depth == failed_depth {
                        return Err(WindowsError::from_hresult(RPC_E_CALL_REJECTED).into());
                    }
                    Ok(TextInputEligibility::SearchParent)
                },
                |depth| {
                    assert!(*depth < failed_depth);
                    Ok(Some(depth + 1))
                },
            );
            assert!(result.is_err());
        }
    }

    #[test]
    fn failed_password_checks_never_become_native_canvas_pastes() {
        use crate::clipboard::DrawTarget;
        use CaptureUnavailableReason::*;
        let target =
            |reason| DrawTarget::from_capture(CaptureOutcome::Unavailable(reason).into_snapshot());
        for reason in [SecurityStateUnavailable, NoKeyboardFocus, Disabled] {
            assert_eq!(target(reason), DrawTarget::Unavailable);
        }
        assert_eq!(target(NoEditableTextInput), DrawTarget::NoField);
        let mut private = snapshot(&[42]);
        private.secure = true;
        let id = private.target_identifier.clone();
        assert_eq!(
            DrawTarget::from_capture(CaptureOutcome::Captured(private).into_snapshot()),
            DrawTarget::Private(id)
        );
    }

    #[test]
    fn transient_unavailability_is_retried() {
        let attempts = Cell::new(0);
        let result = with_capture_retry(|| {
            let attempt = attempts.get() + 1;
            attempts.set(attempt);
            if attempt == 1 {
                return Ok(CaptureOutcome::Unavailable(
                    CaptureUnavailableReason::NoKeyboardFocus,
                ));
            }
            Ok(CaptureOutcome::Captured(snapshot(&[42])))
        })
        .unwrap();

        assert!(matches!(result, CaptureOutcome::Captured(_)));
        assert_eq!(attempts.get(), 2);
    }

    #[test]
    fn transient_hresult_is_retried_but_permanent_error_is_not() {
        let transient_attempts = Cell::new(0);
        let result = with_error_retry(|| {
            let attempt = transient_attempts.get() + 1;
            transient_attempts.set(attempt);
            if attempt == 1 {
                return Err(WindowsError::from_hresult(RPC_E_CALL_REJECTED).into());
            }
            Ok(17)
        })
        .unwrap();
        assert_eq!(result, 17);
        assert_eq!(transient_attempts.get(), 2);

        let permanent_attempts = Cell::new(0);
        let error = with_error_retry(|| -> Result<()> {
            permanent_attempts.set(permanent_attempts.get() + 1);
            anyhow::bail!("permanent validation error")
        })
        .unwrap_err();
        assert_eq!(error.to_string(), "permanent validation error");
        assert_eq!(permanent_attempts.get(), 1);
    }
}
