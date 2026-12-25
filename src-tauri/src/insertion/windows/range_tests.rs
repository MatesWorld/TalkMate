//! Exercise the adapter through real COM interfaces, with editor ranges that
//! can escape into surrounding page text just like Chromium's provider.

use std::cell::Cell;
use std::sync::Arc;

use windows::core::{implement, Interface, Ref, BOOL, BSTR};
use windows::Win32::Foundation::E_NOTIMPL;
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Accessibility::{
    IUIAutomationElementArray, IUIAutomationTextRange_Impl, TextPatternRangeEndpoint, TextUnit,
    UIA_TEXTATTRIBUTE_ID,
};

use super::*;

// Model structural positions that have no corresponding character in GetText.
const VIRTUAL_BOUNDARY: u16 = 0xffff;

#[implement(IUIAutomationTextRange)]
struct TestRange {
    text: Arc<Vec<u16>>,
    start: Cell<usize>,
    end: Cell<usize>,
    line: (usize, usize),
}

impl TestRange {
    fn create(
        text: Arc<Vec<u16>>,
        start: usize,
        end: usize,
        line: (usize, usize),
    ) -> IUIAutomationTextRange {
        Self {
            text,
            start: Cell::new(start),
            end: Cell::new(end),
            line,
        }
        .into()
    }

    fn position(&self, endpoint: TextPatternRangeEndpoint) -> usize {
        if endpoint == TextPatternRangeEndpoint_Start {
            self.start.get()
        } else {
            self.end.get()
        }
    }

    fn set_position(&self, endpoint: TextPatternRangeEndpoint, position: usize) {
        if endpoint == TextPatternRangeEndpoint_Start {
            self.start.set(position);
            self.end.set(self.end.get().max(position));
        } else {
            self.end.set(position);
            self.start.set(self.start.get().min(position));
        }
    }
}

#[allow(non_snake_case)]
impl IUIAutomationTextRange_Impl for TestRange_Impl {
    fn Clone(&self) -> windows::core::Result<IUIAutomationTextRange> {
        Ok(TestRange::create(
            self.text.clone(),
            self.start.get(),
            self.end.get(),
            self.line,
        ))
    }

    fn CompareEndpoints(
        &self,
        source: TextPatternRangeEndpoint,
        range: Ref<'_, IUIAutomationTextRange>,
        target: TextPatternRangeEndpoint,
    ) -> windows::core::Result<i32> {
        let other = range.ok()?.cast_object_ref::<TestRange>()?;
        Ok(self.position(source) as i32 - other.position(target) as i32)
    }

    fn MoveEndpointByRange(
        &self,
        source: TextPatternRangeEndpoint,
        range: Ref<'_, IUIAutomationTextRange>,
        target: TextPatternRangeEndpoint,
    ) -> windows::core::Result<()> {
        let other = range.ok()?.cast_object_ref::<TestRange>()?;
        self.set_position(source, other.position(target));
        Ok(())
    }

    fn MoveEndpointByUnit(
        &self,
        endpoint: TextPatternRangeEndpoint,
        unit: TextUnit,
        count: i32,
    ) -> windows::core::Result<i32> {
        if unit != TextUnit_Character {
            return Err(E_NOTIMPL.into());
        }
        let previous = self.position(endpoint);
        let position = (previous as i64 + count as i64).clamp(0, self.text.len() as i64) as usize;
        self.set_position(endpoint, position);
        Ok(position as i32 - previous as i32)
    }

    fn ExpandToEnclosingUnit(&self, unit: TextUnit) -> windows::core::Result<()> {
        if unit != TextUnit_Line {
            return Err(E_NOTIMPL.into());
        }
        self.start.set(self.line.0);
        self.end.set(self.line.1);
        Ok(())
    }

    fn GetText(&self, max_length: i32) -> windows::core::Result<BSTR> {
        let limit = if max_length < 0 {
            usize::MAX
        } else {
            max_length as usize
        };
        let text: Vec<u16> = self.text[self.start.get()..self.end.get()]
            .iter()
            .copied()
            .filter(|unit| *unit != VIRTUAL_BOUNDARY)
            .take(limit)
            .collect();
        Ok(BSTR::from_wide(&text))
    }

    fn Compare(&self, _: Ref<'_, IUIAutomationTextRange>) -> windows::core::Result<BOOL> {
        Err(E_NOTIMPL.into())
    }
    fn FindAttribute(
        &self,
        _: UIA_TEXTATTRIBUTE_ID,
        _: &VARIANT,
        _: BOOL,
    ) -> windows::core::Result<IUIAutomationTextRange> {
        Err(E_NOTIMPL.into())
    }
    fn FindText(
        &self,
        _: &BSTR,
        _: BOOL,
        _: BOOL,
    ) -> windows::core::Result<IUIAutomationTextRange> {
        Err(E_NOTIMPL.into())
    }
    fn GetAttributeValue(&self, _: UIA_TEXTATTRIBUTE_ID) -> windows::core::Result<VARIANT> {
        Err(E_NOTIMPL.into())
    }
    fn GetBoundingRectangles(&self) -> windows::core::Result<*mut SAFEARRAY> {
        Err(E_NOTIMPL.into())
    }
    fn GetEnclosingElement(&self) -> windows::core::Result<IUIAutomationElement> {
        Err(E_NOTIMPL.into())
    }
    fn Move(&self, _: TextUnit, _: i32) -> windows::core::Result<i32> {
        Err(E_NOTIMPL.into())
    }
    fn Select(&self) -> windows::core::Result<()> {
        Err(E_NOTIMPL.into())
    }
    fn AddToSelection(&self) -> windows::core::Result<()> {
        Err(E_NOTIMPL.into())
    }
    fn RemoveFromSelection(&self) -> windows::core::Result<()> {
        Err(E_NOTIMPL.into())
    }
    fn ScrollIntoView(&self, _: BOOL) -> windows::core::Result<()> {
        Err(E_NOTIMPL.into())
    }
    fn GetChildren(&self) -> windows::core::Result<IUIAutomationElementArray> {
        Err(E_NOTIMPL.into())
    }
}

fn ranges(
    value: &str,
    selection: (usize, usize),
    line: (usize, usize),
) -> (IUIAutomationTextRange, IUIAutomationTextRange) {
    let preceding = "Outside the editor";
    let start = preceding.encode_utf16().count();
    let text: Arc<Vec<u16>> = Arc::new(
        format!("{preceding}{value}Outside after the editor")
            .encode_utf16()
            .collect(),
    );
    let line = (start + line.0, start + line.1);
    (
        TestRange::create(
            text.clone(),
            start,
            start + value.encode_utf16().count(),
            line,
        ),
        TestRange::create(text, start + selection.0, start + selection.1, line),
    )
}

fn capture(
    value: &str,
    selection: (usize, usize),
    line: (usize, usize),
) -> (FocusedTextSelection, FocusedTextContext) {
    let (document, range) = ranges(value, selection, line);
    let (selection, context) = unsafe { capture_text_range(&document, &range, false) }.unwrap();
    (selection.unwrap(), context.unwrap())
}

#[test]
fn empty_editor_does_not_read_surrounding_page_text() {
    let (selection, context) = capture("", (0, 0), (0, 0));
    assert_eq!(
        selection,
        FocusedTextSelection {
            location: 0,
            length: 0
        }
    );
    assert_eq!(context.text_before_cursor, "");
    assert_eq!(context.text_after_cursor, "");
    assert_eq!(
        super::super::TextInsertionFormatter::prepare("Hello.", Some(&context)),
        "Hello. "
    );
}

#[test]
fn empty_editor_placeholder_does_not_become_adjacent_text() {
    let (selection, context) = capture("\nDo anything", (0, 0), (0, 1));
    assert_eq!(selection.location, 0);
    assert_eq!(context.text_before_cursor, "");
    assert_eq!(context.text_after_cursor, "\nDo anything");
    assert_eq!(
        super::super::TextInsertionFormatter::prepare("Hello.", Some(&context)),
        "Hello. "
    );
}

#[test]
fn shift_enter_empty_line_uses_the_real_insertion_boundary() {
    for newline in ["\n", "\r\n"] {
        let value = format!("Hey.{newline}");
        let (selection, context) = capture(&value, (4, 4), (4, value.len()));
        assert_eq!(selection.location, value.encode_utf16().count());
        assert_eq!(context.text_before_cursor, value);
        assert_eq!(context.text_after_cursor, "");
        assert_eq!(
            super::super::TextInsertionFormatter::prepare("What's going on?", Some(&context)),
            "What's going on? "
        );
    }
}

#[test]
fn caret_before_a_line_break_keeps_needed_word_spacing() {
    let (selection, context) = capture("Hey.\n", (4, 4), (0, 5));
    assert_eq!(selection.location, 4);
    assert_eq!(context.text_before_cursor, "Hey.");
    assert_eq!(context.text_after_cursor, "\n");
    assert_eq!(
        super::super::TextInsertionFormatter::prepare("What's going on?", Some(&context)),
        " What's going on? "
    );
}

#[test]
fn ordinary_middle_blank_line_does_not_consume_the_next_break() {
    let (selection, context) = capture("Hey.\n\nFollowing", (5, 5), (5, 6));
    assert_eq!(selection.location, 5);
    assert_eq!(context.text_before_cursor, "Hey.\n");
    assert_eq!(context.text_after_cursor, "\nFollowing");
    assert_eq!(
        super::super::TextInsertionFormatter::prepare("What's going on?", Some(&context)),
        "What's going on? "
    );
}

#[test]
fn selected_line_break_is_not_treated_as_an_empty_caret() {
    let (selection, context) = capture("Hey.\nFollowing", (4, 5), (4, 5));
    assert_eq!(
        selection,
        FocusedTextSelection {
            location: 4,
            length: 1
        }
    );
    assert_eq!(context.text_before_cursor, "Hey.");
    assert_eq!(context.selected_text, "\n");
    assert_eq!(context.text_after_cursor, "Following");
}

#[test]
fn selection_outside_editor_does_not_supply_context() {
    let (document, range) = ranges("Hey.", (5, 5), (0, 4));
    assert_eq!(
        unsafe { capture_text_range(&document, &range, false) }.unwrap(),
        (None, None)
    );
}

#[test]
fn offsets_are_editor_relative_utf16_positions() {
    let (selection, context) = capture("😀Hello", (2, 7), (0, 7));
    assert_eq!(
        selection,
        FocusedTextSelection {
            location: 2,
            length: 5
        }
    );
    assert_eq!(context.text_before_cursor, "😀");
    assert_eq!(context.selected_text, "Hello");
    assert_eq!(context.text_after_cursor, "");
}

#[test]
fn equivalent_structural_caret_after_editor_end_keeps_context() {
    let value = "Hey.\nWhat's going on?";
    let mut text: Vec<u16> = value.encode_utf16().collect();
    let end = text.len();
    text.push(VIRTUAL_BOUNDARY);
    text.extend("Outside".encode_utf16());
    let text = Arc::new(text);
    let document = TestRange::create(text.clone(), 0, end, (5, end));
    let range = TestRange::create(text, end + 1, end + 1, (5, end));
    let (selection, context) = unsafe { capture_text_range(&document, &range, false) }.unwrap();
    assert_eq!(
        selection.unwrap(),
        FocusedTextSelection {
            location: end,
            length: 0
        }
    );
    let context = context.unwrap();
    assert_eq!(context.text_before_cursor, value);
    assert_eq!(context.text_after_cursor, "");
}

#[test]
fn structural_gap_with_real_outside_text_is_still_rejected() {
    let value = "Hey.";
    let mut text: Vec<u16> = value.encode_utf16().collect();
    let end = text.len();
    text.push(VIRTUAL_BOUNDARY);
    text.extend("Outside".encode_utf16());
    let text = Arc::new(text);
    let document = TestRange::create(text.clone(), 0, end, (0, end));
    let range = TestRange::create(text, end + 2, end + 2, (0, end));
    assert_eq!(
        unsafe { capture_text_range(&document, &range, false) }.unwrap(),
        (None, None)
    );
}
