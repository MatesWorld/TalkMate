//! UI Automation ValuePattern rewrites the whole document. Only a native
//! Unicode Edit control exposes the range operations needed here.
use super::super::{
    draft::{Buffer, Editor},
    FocusedTextSelection,
};
use windows::Win32::{
    Foundation::{HWND, LPARAM, WPARAM},
    UI::{
        Controls::{EM_GETPASSWORDCHAR, EM_GETSEL, EM_REPLACESEL, EM_SETSEL},
        Input::{
            Ime::ImmIsIME,
            KeyboardAndMouse::{GetKeyboardLayout, IsWindowEnabled},
        },
        WindowsAndMessaging::{
            GetClassNameW, GetGUIThreadInfo, GetWindowLongW, GetWindowThreadProcessId,
            IsWindowUnicode, SendMessageTimeoutW, ES_MULTILINE, ES_NUMBER, ES_PASSWORD,
            ES_READONLY, GUITHREADINFO, GWL_STYLE, SMTO_ABORTIFHUNG, WM_GETTEXT, WM_GETTEXTLENGTH,
        },
    },
};

pub(super) struct EditControl {
    pub handle: isize,
    pub pid: u32,
}

impl EditControl {
    fn focused(&self) -> Option<HWND> {
        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        let mut pid = 0;
        let mut class = [0; 32];
        unsafe {
            GetGUIThreadInfo(0, &mut info).ok()?;
            let hwnd = info.hwndFocus;
            let thread = GetWindowThreadProcessId(hwnd, Some(&mut pid));
            if hwnd.0.is_null()
                || hwnd.0 as isize != self.handle
                || self.pid == std::process::id()
                || thread == 0
                // Cross-process IME composition ranges cannot be verified.
                || ImmIsIME(GetKeyboardLayout(thread)).as_bool()
                || pid != self.pid
                || !IsWindowUnicode(hwnd).as_bool()
                || !IsWindowEnabled(hwnd).as_bool()
                || GetWindowLongW(hwnd, GWL_STYLE) & (ES_PASSWORD | ES_READONLY | ES_NUMBER) != 0
                || GetClassNameW(hwnd, &mut class) != 4
                || !String::from_utf16(&class[..4])
                    .ok()?
                    .eq_ignore_ascii_case("Edit")
            {
                return None;
            }
            Some(hwnd)
        }
    }

    fn message(&self, message: u32, w: usize, l: isize) -> Option<usize> {
        self.checked_message(message, w, l, &|| true)
    }

    fn checked_message(
        &self,
        message: u32,
        w: usize,
        l: isize,
        permit: &dyn Fn() -> bool,
    ) -> Option<usize> {
        let hwnd = self.focused()?;
        let mut result = 0;
        if !permit() {
            return None;
        }
        // These system messages are marshalled by Windows across processes.
        let sent = unsafe {
            SendMessageTimeoutW(
                hwnd,
                message,
                WPARAM(w),
                LPARAM(l),
                SMTO_ABORTIFHUNG,
                200,
                Some(&mut result),
            )
        };
        (sent.0 != 0).then_some(result)
    }
}

impl Editor for EditControl {
    fn native_text(&self, text: String) -> Option<String> {
        if !text.contains(['\r', '\n']) {
            return Some(text);
        }
        let style = unsafe { GetWindowLongW(self.focused()?, GWL_STYLE) };
        (style & ES_MULTILINE != 0).then(|| {
            text.replace("\r\n", "\n")
                .replace('\r', "\n")
                .replace('\n', "\r\n")
        })
    }

    fn read(&self) -> Option<Buffer> {
        if self.message(EM_GETPASSWORDCHAR, 0, 0)? != 0 {
            return None;
        }
        let len = self.message(WM_GETTEXTLENGTH, 0, 0)?;
        if len > 20_000 {
            return None;
        }
        let mut value = vec![0u16; len + 2];
        if self.message(WM_GETTEXT, value.len(), value.as_mut_ptr() as isize)? != len {
            return None;
        }
        value.truncate(len);
        let sel = self.message(EM_GETSEL, 0, 0)?;
        let location = sel & 0xffff;
        let end = (sel >> 16) & 0xffff;
        if end > len || location > end {
            return None;
        }
        Some(Buffer {
            value,
            selection: FocusedTextSelection {
                location,
                length: end - location,
            },
        })
    }

    fn select(&self, range: FocusedTextSelection, permit: &dyn Fn() -> bool) -> bool {
        self.checked_message(
            EM_SETSEL,
            range.location,
            (range.location + range.length) as isize,
            permit,
        )
        .is_some()
    }

    fn replace(&self, expected: &Buffer, text: &str, permit: &dyn Fn() -> bool) -> bool {
        if text.contains('\0') {
            return false;
        }
        let value: Vec<_> = text.encode_utf16().chain([0]).collect();
        if self.read().as_ref() != Some(expected) {
            return false;
        }
        self.checked_message(EM_REPLACESEL, 1, value.as_ptr() as isize, permit)
            .is_some()
    }
}
