import type { Page } from "@playwright/test";

// A stand-in for Write for me and its error toasts: it holds one
// card or one editor, as write.rs does, and records what the page asks of it.

export type Card = Record<string, unknown> & { kind: string };

export interface Native {
  calls: { command: string; args: Record<string, unknown> }[];
  show(card: Card): void;
  /** Opens the editor again, as `editor`. */
  openEditor(editor: Record<string, unknown>): void;
  emit(event: string, payload: unknown): void;
}

export async function mockNative(
  page: Page,
  options: {
    window: "recording_overlay" | "write_editor" | "bar_toast";
    card?: Card;
    editor?: Record<string, unknown>;
    language?: string;
    theme?: string;
    indicator?: "orb" | "capsule";
    live?: boolean;
    /** How many copies fail before one works. */
    failedCopies?: number;
    /** How long the editor takes to say what it shows. */
    editorDelayMs?: number;
  },
) {
  await page.addInitScript((options) => {
    let nextId = 1;
    let failedCopies = options.failedCopies ?? 0;
    const callbacks = new Map<number, (event: unknown) => void>();
    const listeners = new Map<number, { event: string; handler: number }>();
    let presentation = 0;
    const emit = (event: string, payload: unknown) => {
      if (event === "show-overlay") {
        payload = {
          visible: true,
          presentation: ++presentation,
          ...(typeof payload === "string"
            ? { state: payload }
            : (payload as object)),
        };
      }
      if (event === "hide-overlay") payload = ++presentation;
      for (const [id, listener] of listeners) {
        if (listener.event === event)
          callbacks.get(listener.handler)?.({ id, event, payload });
      }
    };
    const native = {
      card: options.card ?? null,
      editor: options.editor ?? null,
      calls: [] as { command: string; args: unknown }[],
      emit,
      show(card: unknown) {
        native.card = card as typeof native.card;
        emit("write-card", card);
        emit("show-overlay", "write");
      },
      openEditor(editor: unknown) {
        native.editor = editor as typeof native.editor;
        emit("write-editor", null);
      },
    };
    Object.assign(window, {
      native,
      __TAURI_OS_PLUGIN_INTERNALS__: { os_type: "windows" },
      __TAURI_EVENT_PLUGIN_INTERNALS__: { unregisterListener() {} },
      __TAURI_INTERNALS__: {
        metadata: {
          currentWindow: { label: options.window },
          currentWebview: { label: options.window },
        },
        transformCallback(callback: (event: unknown) => void) {
          const id = nextId++;
          callbacks.set(id, callback);
          return id;
        },
        async invoke(command: string, args: any) {
          if (command === "plugin:event|listen") {
            const id = nextId++;
            listeners.set(id, args);
            return id;
          }
          if (command === "plugin:event|unlisten") {
            listeners.delete(args.eventId);
            return null;
          }
          native.calls.push({ command, args });
          if (command === "get_app_settings")
            return {
              app_language: options.language ?? "en",
              theme: options.theme ?? "light",
              overlay_position: "bottom",
              dictation_indicator: options.indicator ?? "orb",
              live_transcription: options.live ?? false,
            };
          if (command === "get_overlay_state")
            return {
              visible: native.card !== null,
              presentation,
              state: "write",
              latched: false,
              parked: false,
              bar: false,
            };
          if (command === "get_write_card") return native.card;
          if (command === "get_write_editor") {
            const editor = native.editor;
            if (options.editorDelayMs)
              await new Promise((done) =>
                setTimeout(done, options.editorDelayMs),
              );
            return editor;
          }
          if (command === "plugin:clipboard-manager|write_text") {
            if (failedCopies > 0) {
              failedCopies--;
              throw "The clipboard is busy";
            }
            return null;
          }
          if (command === "cancel_operation") {
            native.card = null;
            emit("hide-overlay", null);
          }
          return null;
        },
      },
    });
  }, options);
}
