//! All UIA objects belong to the worker's COM apartment. Re-read the
//! selection before accepting or undoing; never edit a different target.
use super::{current, Config, Edit, Insertion};
use windows::Win32::{
    Foundation::RECT,
    System::Ole::{
        SafeArrayDestroy, SafeArrayGetDim, SafeArrayGetElement, SafeArrayGetLBound,
        SafeArrayGetUBound,
    },
    UI::Accessibility::{
        IUIAutomation, IUIAutomationElement, IUIAutomationTextPattern, IUIAutomationTextRange,
        TextPatternRangeEndpoint_End as END, TextPatternRangeEndpoint_Start as START,
        TextUnit_Character, UIA_EditControlTypeId, UIA_IsReadOnlyAttributeId, UIA_TextPatternId,
    },
};

pub(super) struct Candidate {
    pub ticket: u64,
    owner: isize,
    element: IUIAutomationElement,
    original: IUIAutomationTextRange,
    pub anchor: RECT,
    typed: String,
    pub text: String,
    inserted: Option<String>,
}

impl Candidate {
    pub(super) fn read(
        ui: &IUIAutomation,
        ticket: u64,
        owner: isize,
        config: &Config,
    ) -> Option<Self> {
        unsafe {
            let (element, caret, document) = focused(ui)?;
            let mut left = caret.Clone().ok()?;
            let n = i32::try_from(config.rules.limit().checked_add(2)?).ok()?;
            left.MoveEndpointByUnit(START, TextUnit_Character, -n)
                .ok()?;
            if left.CompareEndpoints(START, &document, START).ok()? < 0 {
                left.MoveEndpointByRange(START, &document, START).ok()?;
            }
            let right = caret.Clone().ok()?;
            right.MoveEndpointByUnit(END, TextUnit_Character, 1).ok()?;
            if right.CompareEndpoints(END, &document, END).ok()? > 0 {
                right.MoveEndpointByRange(END, &document, END).ok()?;
            }
            let before = left.GetText(-1).ok()?.to_string();
            let after = right.GetText(-1).ok()?.to_string();
            let hit = config.rules.find(&before, &after)?;
            left = preceding(&caret, hit.typed)?.0;
            let anchor = rect(&left)?;
            Some(Self {
                ticket,
                owner,
                element,
                original: left,
                anchor,
                typed: hit.typed.to_owned(),
                text: hit.shortcut.replacement.clone(),
                inserted: None,
            })
        }
    }

    fn validated(&self, ui: &IUIAutomation) -> Option<u32> {
        if !current(self.ticket, self.owner) {
            return None;
        }
        unsafe {
            let (element, caret, document) = focused(ui)?;
            if !ui.CompareElements(&self.element, &element).ok()?.as_bool() {
                return None;
            }
            if self.inserted.is_none()
                && self.original.CompareEndpoints(END, &caret, END).ok()? != 0
            {
                return None;
            }
            let (range, units) = replacement_at(
                &self.original,
                &caret,
                self.inserted.as_ref().unwrap_or(&self.typed),
            )?;
            if range.CompareEndpoints(START, &document, START).ok()? < 0 {
                return None;
            }
            if self.inserted.is_none() && rect(&range)? != self.anchor {
                return None;
            }
            current(self.ticket, self.owner).then_some(units)
        }
    }

    pub(super) fn still_current(&self, ui: &IUIAutomation) -> bool {
        self.validated(ui).is_some()
    }

    pub(super) fn prepare(&mut self, ui: &IUIAutomation, edit: Edit) -> Option<Insertion> {
        let remove = self.validated(ui)?;
        if edit == Edit::Undo {
            self.inserted.as_ref()?;
            return Some(Insertion {
                remove,
                text: self.typed.clone(),
            });
        }
        if self.inserted.is_some() {
            return None;
        }
        let mut text = self.text.clone();
        if edit == Edit::Space {
            text.push(' ');
        }
        self.inserted = Some(text.clone());
        Some(Insertion { remove, text })
    }
}

unsafe fn focused(
    ui: &IUIAutomation,
) -> Option<(
    IUIAutomationElement,
    IUIAutomationTextRange,
    IUIAutomationTextRange,
)> {
    let element = ui.GetFocusedElement().ok()?;
    if !element.CurrentHasKeyboardFocus().ok()?.as_bool()
        || element.CurrentProcessId().ok()? as u32 == std::process::id()
    {
        return None;
    }
    let (caret, document) = editable_caret(&element)?;
    Some((element, caret, document))
}

unsafe fn editable_caret(
    element: &IUIAutomationElement,
) -> Option<(IUIAutomationTextRange, IUIAutomationTextRange)> {
    // Unknown protection is a refusal. Do this before fetching any text.
    if element.CurrentIsPassword().ok()?.as_bool() || !element.CurrentIsEnabled().ok()?.as_bool() {
        return None;
    }
    let pattern = element
        .GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId)
        .ok()?;
    let selection = pattern.GetSelection().ok()?;
    if selection.Length().ok()? != 1 {
        return None;
    }
    let caret = selection.GetElement(0).ok()?;
    if caret.CompareEndpoints(START, &caret, END).ok()? != 0 {
        return None;
    }
    let readonly = caret
        .GetAttributeValue(UIA_IsReadOnlyAttributeId)
        .ok()
        .and_then(|v| bool::try_from(&v).ok());
    if readonly == Some(true)
        || (readonly.is_none() && element.CurrentControlType().ok()? != UIA_EditControlTypeId)
    {
        return None;
    }
    let document = pattern.DocumentRange().ok()?;
    if caret.CompareEndpoints(START, &document, START).ok()? < 0
        || caret.CompareEndpoints(END, &document, END).ok()? > 0
    {
        return None;
    }
    Some((caret, document))
}

/// The end moves when expanding. The start of the replaced shortcut must
/// still match, even when another occurrence has an identical suffix.
unsafe fn replacement_at(
    original: &IUIAutomationTextRange,
    caret: &IUIAutomationTextRange,
    expected: &str,
) -> Option<(IUIAutomationTextRange, u32)> {
    let (range, units) = preceding(caret, expected)?;
    (original.CompareEndpoints(START, &range, START).ok()? == 0).then_some((range, units))
}

/// A Windows text unit may cover an entire emoji or CRLF. Ask the provider
/// for the actual unit count, and verify the exact suffix before deleting.
unsafe fn preceding(
    caret: &IUIAutomationTextRange,
    expected: &str,
) -> Option<(IUIAutomationTextRange, u32)> {
    let range = caret.Clone().ok()?;
    let mut count = i32::try_from(expected.chars().count()).ok()?;
    if count == 0 {
        return None;
    }
    let expected = expected.replace("\r\n", "\n").replace('\r', "\n");
    let mut moved = -range
        .MoveEndpointByUnit(START, TextUnit_Character, -count)
        .ok()?;
    while moved > 0 {
        let actual = range
            .GetText(-1)
            .ok()?
            .to_string()
            .replace("\r\n", "\n")
            .replace('\r', "\n");
        if actual == expected {
            return Some((range, moved as u32));
        }
        if !actual.ends_with(&expected) || count == 0 {
            return None;
        }
        if range
            .MoveEndpointByUnit(START, TextUnit_Character, 1)
            .ok()?
            != 1
        {
            return None;
        }
        moved -= 1;
        count -= 1;
    }
    None
}

unsafe fn rect(range: &IUIAutomationTextRange) -> Option<RECT> {
    let array = range.GetBoundingRectangles().ok()?;
    if array.is_null() {
        return None;
    }
    let result = (|| {
        if SafeArrayGetDim(array) != 1 {
            return None;
        }
        let first = SafeArrayGetLBound(array, 1).ok()?;
        if SafeArrayGetUBound(array, 1).ok()?.checked_sub(first)? < 3 {
            return None;
        }
        let mut values = [0.0f64; 4];
        for (i, v) in values.iter_mut().enumerate() {
            SafeArrayGetElement(array, &(first + i as i32), (v as *mut f64).cast()).ok()?;
            if !v.is_finite() {
                return None;
            }
        }
        let [x, y, w, h] = values;
        if h <= 0.0 || w < 0.0 {
            return None;
        }
        Some(RECT {
            left: x.round() as i32,
            top: y.round() as i32,
            right: (x + w).round() as i32,
            bottom: (y + h).round() as i32,
        })
    })();
    let _ = SafeArrayDestroy(array);
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::core::w;
    use windows::Win32::{
        Foundation::{HWND, LPARAM, WPARAM},
        System::Com::{
            CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
            COINIT_MULTITHREADED,
        },
        UI::{Accessibility::CUIAutomation8, WindowsAndMessaging::*},
    };

    // Run the real Windows provider on its own UI thread, with no desktop
    // focus, global hooks, injected input or dependency on a running editor.
    #[test]
    fn windows_edit_provider_checks_password_selection_and_exact_suffix() {
        unsafe {
            let (tx, rx) = std::sync::mpsc::channel();
            let host = std::thread::spawn(move || {
                let mut handles = Vec::new();
                for (style, start) in [
                    (0, 8),
                    (ES_PASSWORD, 8),
                    (0, 5),
                    (ES_READONLY, 8),
                    (ES_MULTILINE, 8),
                ] {
                    let window = CreateWindowExW(
                        WS_EX_NOACTIVATE,
                        w!("EDIT"),
                        w!("Send Mag sam@example.com "),
                        WS_POPUP | WINDOW_STYLE(style as u32),
                        0,
                        0,
                        900,
                        40,
                        None,
                        None,
                        None,
                        None,
                    )
                    .unwrap();
                    const EM_SETSEL: u32 = 0xB1;
                    SendMessageW(window, EM_SETSEL, Some(WPARAM(start)), Some(LPARAM(8)));
                    handles.push(window.0 as isize);
                }
                tx.send(handles.clone()).unwrap();
                let mut msg = MSG::default();
                while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
                    if msg.message == WM_APP {
                        break;
                    }
                    DispatchMessageW(&msg);
                }
                for h in handles {
                    let _ = DestroyWindow(HWND(h as _));
                }
            });
            let windows = rx.recv().unwrap();
            CoInitializeEx(None, COINIT_MULTITHREADED).ok().unwrap();
            let automation: IUIAutomation =
                CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER).unwrap();
            let caret = |i: usize| {
                let field = automation.ElementFromHandle(HWND(windows[i] as _)).unwrap();
                editable_caret(&field)
            };
            // Deliver characters only to these two private controls. Verify what
            // the provider actually reports before, after and on undo.
            let exercise = |i: usize, space: bool| -> Option<()> {
                let change = |expected: &str, text: &str| -> Option<()> {
                    let (range, _) = caret(i)?;
                    let (_, remove) = preceding(&range, expected)?;
                    for event in super::super::events(Insertion {
                        remove,
                        text: text.into(),
                    })
                    .chunks_exact(2)
                    {
                        let key = event[0].Anonymous.ki;
                        let ch = if key.wVk.0 == 8 { 8 } else { key.wScan };
                        SendMessageW(
                            HWND(windows[i] as _),
                            WM_CHAR,
                            Some(WPARAM(ch as usize)),
                            Some(LPARAM(1)),
                        );
                    }
                    Some(())
                };
                let (original, _) = caret(i)?;
                if preceding(&original, "mag").is_some() {
                    return None;
                }
                let expansion = if space {
                    "sam@example.com "
                } else {
                    "sam@example.com"
                };
                let shortcut = preceding(&original, "Mag").expect("original shortcut").0;
                change("Mag", expansion).expect("expand");
                let expanded = caret(i).expect("expanded caret").0;
                preceding(&expanded, expansion).expect("first suffix");
                replacement_at(&shortcut, &expanded, expansion).expect("first location");
                let window = HWND(windows[i] as _);
                let select = |pos: usize| {
                    SendMessageW(window, 0xB1, Some(WPARAM(pos)), Some(LPARAM(pos as isize)));
                };
                select(5 + expansion.len() + 1 + expansion.len());
                let other = caret(i).expect("moved caret").0;
                preceding(&other, expansion).expect("identical suffix");
                assert!(replacement_at(&shortcut, &other, expansion).is_none());
                select(5 + expansion.len());
                replacement_at(&shortcut, &caret(i)?.0, expansion).expect("restored location");
                change(expansion, "Mag").expect("undo");
                preceding(&caret(i)?.0, "Send Mag").expect("original text");
                Some(())
            };
            let single = exercise(0, false);
            let multi = exercise(4, true);
            let protected = [1, 2, 3].map(|i| caret(i).is_none());
            drop(automation);
            CoUninitialize();
            PostMessageW(Some(HWND(windows[0] as _)), WM_APP, WPARAM(0), LPARAM(0)).unwrap();
            host.join().unwrap();
            assert_eq!(single, Some(()));
            assert_eq!(multi, Some(()));
            assert_eq!(protected, [true; 3]);
        }
    }
}
