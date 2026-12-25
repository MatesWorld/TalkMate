import React, { useEffect, useLayoutEffect, useRef, useState } from "react";
import ReactDOM from "react-dom/client";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { useTranslation } from "react-i18next";
import {
  commands,
  type DictationIndicator,
  type Theme,
  type WriteEditor,
} from "@/bindings";
import { useAudioWaveform } from "@/components/ui/AudioWaveform";
import { useDictationOrb } from "@/components/ui/DictationOrb";
import { getLanguageDirection } from "@/lib/utils/rtl";
import { applyTheme, getStoredTheme } from "@/lib/utils/theme";
import i18n, { syncLanguageFromSettings } from "@/i18n";
import { DictationCapsule, LiveTranscriptCard } from "./Capsule";
import "./RecordingOverlay.css";

// The Write for me editor (write_editor in write.rs): the Dictation Capsule
// in its own place, with the request typed in the card beneath it. A
// card's pencil opens it, and so does a click on the request's card while
// it listens. Unlike the overlay, it takes the keyboard. Enter or ✓ sends
// the request, the indicator says it instead, and Escape, cancel or a
// click elsewhere closes it. A dictation shortcut dictates into it, at the
// caret, so the backend is told where that is as well as what is typed.

/** The longest request (LONGEST_REQUEST in core/src/write.rs). */
const LONGEST_REQUEST = 1000;

/** Counts what the editor reports, so a report that arrives late changes
    nothing (`revision` in write_editor_text). */
let reports = 0;

// setSelectionRange doesn't scroll a reused textarea. Measure the lines
// up to the caret at the same width, without changing the editable value.
function showCaret(input: HTMLTextAreaElement) {
  if (input.scrollHeight <= input.clientHeight) return;
  if (input.selectionEnd === input.value.length) {
    input.scrollTop = input.scrollHeight;
    return;
  }
  const measure = input.cloneNode(false) as HTMLTextAreaElement;
  measure.style.visibility = "hidden";
  measure.style.height = "0";
  measure.value = input.value.slice(0, input.selectionEnd);
  input.after(measure);
  const bottom = measure.scrollHeight;
  measure.remove();
  const top = bottom - parseFloat(getComputedStyle(input).lineHeight);
  if (top < input.scrollTop) input.scrollTop = top;
  else if (bottom > input.scrollTop + input.clientHeight)
    input.scrollTop = bottom - input.clientHeight;
}

applyTheme(getStoredTheme());
listen<Theme>("theme-changed", (event) => applyTheme(event.payload));

const Editor: React.FC = () => {
  const { t } = useTranslation();
  const [editor, setEditor] = useState<WriteEditor | null>(null);
  const [request, setRequest] = useState("");
  const [indicator, setIndicator] = useState<DictationIndicator>("orb");
  const field = useRef<HTMLTextAreaElement>(null);
  // Which opening of the editor is shown: each one starts with its own
  // text, and a second read of the same one leaves what was typed since.
  const opened = editor?.opened ?? 0;
  const shown = useRef(0);
  // The opening the window has had the keyboard for. Only losing the
  // keyboard after that is a click elsewhere: a blur while the editor is
  // still loading, or from an earlier opening, closes nothing.
  const focusedFor = useRef(0);
  // What the backend was last told, so a caret that has not moved, however
  // many events say so, is reported once.
  const reported = useRef("");
  // Tells the backend the request and where its caret or selection is. A
  // click or an arrow key moves the caret without changing the text.
  const report = () => {
    const input = field.current;
    const id = shown.current;
    if (!input || !id) return;
    const caret = { start: input.selectionStart, end: input.selectionEnd };
    const key = `${id}:${caret.start}:${caret.end}:${input.value}`;
    if (key === reported.current) return;
    reported.current = key;
    void commands.writeEditorText(id, ++reports, input.value, caret);
  };
  // The indicator rests: nothing is recorded until it is pressed.
  const waveform = useAudioWaveform(false, "resting");
  const orb = useDictationOrb(false);

  useEffect(() => {
    let disposed = false;
    let latestLoad = 0;
    const load = async () => {
      const id = ++latestLoad;
      const [next, settings] = await Promise.all([
        commands.getWriteEditor(),
        commands.getAppSettings().catch(() => null),
        syncLanguageFromSettings(),
      ]);
      if (disposed || id !== latestLoad || !next) return;
      if (settings?.status === "ok") {
        setIndicator(settings.data.dictation_indicator ?? "orb");
        applyTheme(settings.data.theme ?? "system");
      }
      if (next.opened === shown.current) return;
      shown.current = next.opened;
      focusedFor.current = document.hasFocus() ? next.opened : 0;
      setEditor(next);
      setRequest(next.request);
    };
    const opening = listen("write-editor", () => void load());
    // The window can be created or restored while the webview is loading.
    // Subscribe first, then fetch the current opening to cover missed events.
    void opening.then(() => {
      if (!disposed) void load();
    });
    // A click elsewhere gave the keyboard to another window: the request
    // is dropped, as a menu's would be.
    const blurred = getCurrentWindow().onFocusChanged(({ payload }) => {
      if (disposed) return;
      const had = focusedFor.current;
      focusedFor.current = payload ? shown.current : 0;
      if (payload) void load();
      if (!payload && had && had === shown.current)
        void commands.writeEditorClose(false, had);
    });
    return () => {
      disposed = true;
      void opening.then((unlisten) => unlisten());
      void blurred.then((unlisten) => unlisten());
    };
  }, []);

  // The caret goes to the end of the request, so typing adds to it. A
  // request that comes back from a dictation keeps the caret it had.
  useLayoutEffect(() => {
    const input = field.current;
    if (!opened || !input) return;
    input.focus();
    const end = input.value.length;
    const caret = editor?.caret;
    const from = Math.min(caret?.start ?? end, end);
    const to = Math.min(Math.max(caret?.end ?? end, from), end);
    input.setSelectionRange(from, to);
    showCaret(input);
    report();
  }, [opened]);

  // The caret moves with the mouse and the keyboard, with no change to the
  // text: every move is reported, whichever event the webview sends for it.
  useEffect(() => {
    const moved = () => {
      if (document.activeElement === field.current) report();
    };
    document.addEventListener("selectionchange", moved);
    return () => document.removeEventListener("selectionchange", moved);
  }, []);

  if (!editor) return null;

  const close = () => void commands.writeEditorClose(true, opened);
  const canSubmit =
    request.trim().length > 0 &&
    Array.from(request.trim()).length <= LONGEST_REQUEST;
  const send = () => {
    if (canSubmit) void commands.writeSubmit(request.trim());
  };
  const placeholder = t(
    editor.selection ? "write.placeholder.change" : "write.placeholder.write",
  );

  return (
    <div
      dir={getLanguageDirection(i18n.language)}
      className="ov-stage"
      role="dialog"
      aria-label={t("write.name")}
      onKeyDown={(event) => {
        if (event.key === "Escape" && !event.nativeEvent.isComposing) {
          event.preventDefault();
          close();
        }
      }}
    >
      <div className="cap-stack">
        <DictationCapsule
          indicator={indicator}
          orb={orb}
          waveform={waveform}
          controls={{
            cancel: {
              label: t("common.close"),
              keys: "Escape",
              onPress: close,
            },
            accept: {
              label: t("write.send"),
              keys: "Enter",
              disabled: !canSubmit,
              onPress: send,
            },
          }}
          say={{
            label: t("write.sayInstead"),
            onPress: () => void commands.writeSpeakInstead(),
          }}
        />
        <LiveTranscriptCard transcript={null} listening={false}>
          <textarea
            ref={field}
            className="we-field"
            dir="auto"
            value={request}
            rows={2}
            maxLength={LONGEST_REQUEST}
            aria-label={placeholder}
            placeholder={placeholder}
            onChange={(event) => {
              setRequest(event.target.value);
              // A dictation shortcut pressed now goes in at the caret.
              report();
            }}
            onSelect={report}
            onKeyUp={report}
            onPointerUp={report}
            onKeyDown={(event) => {
              // A held Enter repeats: one that pressed a card's pencil
              // must not send the request it opens.
              if (
                event.key === "Enter" &&
                !event.shiftKey &&
                !event.nativeEvent.isComposing
              ) {
                event.preventDefault();
                if (!event.repeat) send();
              }
            }}
          />
        </LiveTranscriptCard>
      </div>
    </div>
  );
};

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    <Editor />
  </React.StrictMode>,
);
