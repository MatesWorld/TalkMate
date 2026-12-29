import React, {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { useTranslation } from "react-i18next";
import { writeText } from "@tauri-apps/plugin-clipboard-manager";
import { emit, listen } from "@tauri-apps/api/event";
import {
  BoltIcon,
  CheckmarkIcon,
  ClipboardIcon,
  DocOnDocIcon,
  HistoryIcon,
  MicIcon,
  PhotoIcon,
  PlusIcon,
  TrashIcon,
} from "../components/icons/sf";
import {
  commands,
  type AppSettings,
  type BarLayout,
  type ClipboardEntry,
  type HistoryEntry,
  events,
  type Screenshot,
  type VoiceShortcut,
} from "@/bindings";
import {
  copyDictation,
  screenshotSrc,
  useScreenshotDrag,
} from "@/lib/screenshots";
import { FadingScroll } from "./FadingScroll";
import { MarkedText } from "./FallbackScreenshots";
import { BrandMark } from "@/components/icons/TalkMateLogo";
import { formatRelativeTime } from "@/components/notes/noteDates";
import { microphoneNames } from "@/lib/microphoneName";
import { primaryShortcut } from "@/lib/shortcuts";
import { formatKeyCombination, type OSType } from "@/lib/utils/keyboard";
import { useOsType } from "@/hooks/useOsType";
import { unwrapCommand } from "@/lib/commandResult";
import { deleteKey } from "@/lib/undoDelete";

type Menu = "mic" | "recent" | "clipboard" | "shortcuts";

/** The cursor over the bar's window, in CSS pixels. */
export type BarPoint = { x: number; y: number };

const LAYOUT_ORDER: Record<BarLayout, number> = {
  idle: 0,
  open: 1,
  menu: 2,
  recent: 3,
};
/** Leaving the bar briefly, on the way into its menu, keeps it open. */
const COLLAPSE_DELAY_MS = 300;
/** How long the bar's closing transitions run (RecordingOverlay.css), by the
    layout closed to, so its window only shrinks once they have finished. */
const CLOSE_MS: Record<Exclude<BarLayout, "recent">, number> = {
  idle: 280,
  open: 160,
  menu: 160,
};
/** A row's whole text shows once the cursor rests on it, so
    passing over the rows doesn't flicker, and stays a moment after, so the
    cursor can cross the gap into it. */
const PREVIEW_SHOW_MS = 250;
const PREVIEW_HIDE_MS = 200;
/** How many recent dictations their menu lists, like the Clipboard list's
    limit. Every list menu shows four rows and a half; the rest scroll
    (RecordingOverlay.css). */
const RECENT_COUNT = 50;
/** What the cursor highlights (`data-hover`, which React leaves alone) and
    the preview follows. */
const HOVER_TARGETS = ".bar-btn, .bar-menu-icon, .bar-menu-item, .bar-preview";
/** How long a row's Copy button shows its checkmark. */
const COPIED_MS = 1200;

const nextFrame = () =>
  new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
const wait = (ms: number) =>
  new Promise<void>((resolve) => setTimeout(resolve, ms));

/**
 * The TalkMate Bar: the Dictation Capsule at rest between dictations. A
 * small pill that opens while hovered into five buttons: the Clipboard menu,
 * the recent dictations menu, dictation, the Shortcuts menu, and the
 * microphone menu. Linux has no Clipboard, so four.
 * Every part stays drawn and moves by CSS transition, so opening and closing
 * ease rather than jump. Its window is sized to the layout shown
 * (set_bar_layout): grown before a bigger layout animates in, shrunk once a
 * smaller one has animated out.
 *
 * `pointer` comes from the backend's cursor watcher (macOS, Windows), since
 * the macOS panel gets no hover events: null while the cursor is elsewhere,
 * undefined where none runs (Linux). Only then do the page's own pointer
 * events count: on macOS a click can enter the bar without ever leaving it.
 */
export const TalkMateBar: React.FC<{
  pointer: BarPoint | null | undefined;
}> = ({ pointer }) => {
  const { t } = useTranslation();
  const os = useOsType();
  const [layout, setLayout] = useState<BarLayout>("idle");
  const [menu, setMenu] = useState<Menu | null>(null);
  const [pagePointer, setPagePointer] = useState<BarPoint | null>(null);
  const [hovered, setHovered] = useState<Element | null>(null);
  const [overDrawn, setOverDrawn] = useState(false);
  const rootRef = useRef<HTMLDivElement>(null);
  const [settings, setSettings] = useState<AppSettings | null>(null);
  // What is drawn, and the size last sent to the native window: a grow
  // overtaken by a newer request leaves the window bigger than the drawing.
  const layoutRef = useRef<BarLayout>("idle");
  const menuRef = useRef<Menu | null>(null);
  const windowRef = useRef<BarLayout>("idle");
  const request = useRef(0);
  const point = pointer === undefined ? pagePointer : pointer;
  // Only a drawn part holds the bar (at rest, the idle window's spot), so
  // its window's empty space, wide with the recent menu or still shrinking
  // after a close, never keeps or reopens it. Linux keeps the whole window:
  // its page pointer goes stale when the window resizes under a still
  // cursor, which would close the bar it just opened.
  const inside = point !== null && (pointer === undefined || overDrawn);

  const changeLayout = async (next: BarLayout, nextMenu: Menu | null) => {
    const id = ++request.current;
    const grows = LAYOUT_ORDER[next] > LAYOUT_ORDER[windowRef.current];
    if (grows) {
      // The resize is queued natively; two frames let it land first.
      windowRef.current = next;
      await commands.setBarLayout(next);
      await nextFrame();
      await nextFrame();
      if (id !== request.current) return;
    }
    layoutRef.current = next;
    menuRef.current = nextMenu;
    setLayout(next);
    setMenu(nextMenu);
    if (!grows && next !== windowRef.current && next !== "recent") {
      await wait(CLOSE_MS[next]);
      if (id !== request.current) return;
      windowRef.current = next;
      void commands.setBarLayout(next);
    }
  };

  useEffect(() => {
    if (inside) {
      if (layoutRef.current === "idle") void changeLayout("open", null);
      return;
    }
    const timer = setTimeout(
      () => void changeLayout("idle", null),
      COLLAPSE_DELAY_MS,
    );
    return () => clearTimeout(timer);
  }, [inside]);

  // What the cursor is over, found again as it moves, as parts appear, as
  // a deleted row leaves, and as the window resizes. Empty space hits the
  // bar itself.
  const waiting = useWaitingDeletes();
  const [resizes, setResizes] = useState(0);
  useEffect(() => {
    const resized = () => setResizes((count) => count + 1);
    window.addEventListener("resize", resized);
    return () => window.removeEventListener("resize", resized);
  }, []);
  useEffect(() => {
    const target = point ? document.elementFromPoint(point.x, point.y) : null;
    setHovered(target?.closest(HOVER_TARGETS) ?? null);
    setOverDrawn(
      !!target &&
        target !== rootRef.current &&
        !!rootRef.current?.contains(target),
    );
  }, [point?.x, point?.y, layout, menu, waiting, resizes]);
  useEffect(() => {
    hovered?.setAttribute("data-hover", "");
    return () => hovered?.removeAttribute("data-hover");
  }, [hovered]);

  // Read at rest and again on every open for the hint’s shortcut.
  const open = layout !== "idle";
  useEffect(() => {
    void commands.getAppSettings().then((result) => {
      if (result.status === "ok") setSettings(result.data);
    });
  }, [open]);

  // The two menus with a preview beside them take the wide window.
  const toggleMenu = (which: Menu) =>
    void (menuRef.current === which
      ? changeLayout("open", null)
      : changeLayout(
          which === "recent" || which === "clipboard" ? "recent" : "menu",
          which,
        ));
  // Closes `which` if still shown: a slow microphone switch must not reopen
  // a bar that closed meanwhile, or close the menu opened since.
  const closeMenu = (which: Menu) => {
    if (menuRef.current === which) void changeLayout("open", null);
  };
  // Over the microphone or a menu button, the hint names that button;
  // anywhere else it names the dictation shortcut.
  const hoveredLabel =
    hovered?.matches(".bar-btn:not(.bar-dictate)") &&
    hovered.getAttribute("aria-label");
  const hintText = hoveredLabel || hint(t, settings, os);
  const pointAt = (event: React.PointerEvent) =>
    setPagePointer({ x: event.clientX, y: event.clientY });

  const menuButton = (which: Menu, label: string, icon: React.ReactNode) => (
    <button
      type="button"
      className={`bar-btn bar-${which}${menu === which ? " on" : ""}`}
      aria-label={label}
      aria-expanded={menu === which}
      tabIndex={open ? 0 : -1}
      onClick={() => toggleMenu(which)}
    >
      {icon}
    </button>
  );

  return (
    <div
      ref={rootRef}
      className={`bar${open ? " open" : ""}${menu ? " menu-on" : ""}`}
      onPointerEnter={pointAt}
      onPointerMove={pointAt}
      onPointerLeave={() => setPagePointer(null)}
    >
      <div className="bar-zone" />
      <MicrophoneMenu
        shown={menu === "mic"}
        os={os}
        onPicked={() => closeMenu("mic")}
      />
      <RecentDictationsMenu
        shown={menu === "recent"}
        hovered={hovered}
        onDone={() => closeMenu("recent")}
      />
      {os !== "linux" && (
        <ClipboardMenu
          shown={menu === "clipboard"}
          hovered={hovered}
          onDone={() => closeMenu("clipboard")}
        />
      )}
      <VoiceShortcutsMenu
        shown={menu === "shortcuts"}
        onDone={() => closeMenu("shortcuts")}
      />
      {hintText && (
        <div className="bar-hint" aria-hidden={!open}>
          {hintText}
        </div>
      )}
      <div className="bar-row" aria-hidden={!open}>
        {/* Linux records no copies, so it has no Clipboard. */}
        {os !== "linux" &&
          menuButton(
            "clipboard",
            t("talkmateBar.clipboard"),
            <ClipboardIcon size={14} />,
          )}
        {menuButton(
          "recent",
          t("talkmateBar.recentDictations"),
          <HistoryIcon size={14} />,
        )}
        <button
          type="button"
          className="bar-btn bar-dictate"
          aria-label={t("talkmateBar.dictate")}
          tabIndex={open ? 0 : -1}
          onClick={() => void commands.toggleTranscription()}
        >
          <BrandMark size={18} fill="currentColor" />
        </button>
        {menuButton(
          "shortcuts",
          t("talkmateBar.voiceShortcuts"),
          <BoltIcon size={14} />,
        )}
        {menuButton(
          "mic",
          t("settings.sound.microphone.title"),
          <MicIcon size={14} />,
        )}
      </div>
      <div className="bar-idle" />
    </div>
  );
};

/** "Hold fn to dictate", naming the gesture the user's main dictation
    shortcut takes, as Wispr Flow does. None without a shortcut. */
const hint = (
  t: ReturnType<typeof useTranslation>["t"],
  settings: AppSettings | null,
  os: OSType,
) => {
  const primary = primaryShortcut(settings);
  if (!primary) return null;
  const key = formatKeyCombination(primary.binding.current_binding, os);
  if (primary.binding.double_tap) return t("talkmateBar.doubleTap", { key });
  return t(primary.holds ? "talkmateBar.hold" : "talkmateBar.press", { key });
};

/** The microphones, the chosen one checked. Picking one switches to it. */
const MicrophoneMenu: React.FC<{
  shown: boolean;
  os: OSType;
  onPicked: () => void;
}> = ({ shown, os, onPicked }) => {
  const { t } = useTranslation();
  const [devices, setDevices] = useState<string[]>([]);
  const [chosen, setChosen] = useState<string | null>(null);

  // Settings can switch the microphone while the Bar stays mounted.
  useEffect(() => {
    if (!shown) return;
    let current = true;
    void commands.getAppSettings().then((result) => {
      if (current && result.status === "ok")
        setChosen(result.data.selected_microphone ?? null);
    });
    void commands.getAvailableMicrophones().then((result) => {
      if (current && result.status === "ok")
        setDevices(
          result.data
            .filter((device) => !device.is_default)
            .map((device) => device.name),
        );
    });
    return () => {
      current = false;
    };
  }, [shown]);

  // The backend's system-default sentinel, like MicrophoneSelector.
  const selected =
    chosen && chosen.toLowerCase() !== "default" && devices.includes(chosen)
      ? chosen
      : "default";
  const names = microphoneNames(devices, os);
  const pick = async (value: string) => {
    const result = await commands.setSelectedMicrophone(value);
    if (result.status === "ok") onPicked();
  };

  return (
    <div
      className={`bar-menu bar-menu-mic${shown ? " shown" : ""}`}
      role="menu"
      aria-hidden={!shown}
    >
      <FadingScroll className="bar-menu-scroll">
        {[
          {
            value: "default",
            label: t("settings.sound.microphone.systemDefault"),
          },
          ...devices.map((value, index) => ({ value, label: names[index] })),
        ].map(({ value, label }) => (
          <button
            key={value}
            type="button"
            role="menuitemradio"
            aria-checked={selected === value}
            tabIndex={shown ? 0 : -1}
            className="bar-menu-item"
            onClick={() => void pick(value)}
          >
            <span className="bar-menu-check">
              {selected === value && <CheckmarkIcon size={14} filled />}
            </span>
            <span className="bar-menu-label">{label}</span>
          </button>
        ))}
      </FadingScroll>
    </div>
  );
};

/** A dictation's final text: the cleaned text when cleanup ran. */
const finalText = (entry: HistoryEntry) =>
  entry.post_processed_text ?? entry.transcription_text;

/** The last few dictations, newest first, in the same rows as the
    Clipboard menu. Resting on one shows its whole text beside the menu. */
const RecentDictationsMenu: React.FC<{
  shown: boolean;
  hovered: Element | null;
  onDone: () => void;
}> = ({ shown, hovered, onDone }) => {
  const { t, i18n } = useTranslation();
  const [entries, setEntries] = useState<HistoryEntry[] | null>(null);
  const [copied, markCopied] = useCopiedMark();
  const waiting = useWaitingDeletes();
  const menuRef = useRef<HTMLDivElement>(null);
  const rows = entries?.filter(
    (entry) => !waiting.has(deleteKey("dictation", entry.id)),
  );

  // Fresh on every open. A few extra, as an empty dictation has no text.
  useEffect(() => {
    if (!shown) return;
    const removed = new Set<number>();
    const unlisten = events.historyUpdatePayload.listen(({ payload }) => {
      if (payload.action !== "deleted") return;
      removed.add(payload.id);
      setEntries(
        (list) => list?.filter((entry) => entry.id !== payload.id) ?? null,
      );
    });
    let current = true;
    void commands.getHistoryEntries(null, RECENT_COUNT + 5).then((result) => {
      if (!current) return;
      setEntries(
        result.status === "ok"
          ? result.data.entries
              .filter((entry) => !removed.has(entry.id))
              .filter(
                (entry) => finalText(entry).trim() || entry.screenshots?.length,
              )
              .slice(0, RECENT_COUNT)
          : [],
      );
    });
    return () => {
      current = false;
      void unlisten.then((stop) => stop());
    };
  }, [shown]);

  return (
    <>
      <div
        ref={menuRef}
        className={`bar-menu bar-menu-recent${shown ? " shown" : ""}`}
        role="menu"
        aria-hidden={!shown}
      >
        <FadingScroll className="bar-menu-scroll">
          {rows?.map((entry) => (
            <TextRow
              key={entry.id}
              rowKey={String(entry.id)}
              text={finalText(entry)}
              detail={
                entry.screenshots?.length ? (
                  <>
                    {timeAgo(entry.timestamp * 1000, i18n.language)}
                    <span aria-hidden>·</span>
                    <span
                      className="bar-menu-shots"
                      aria-label={t("talkmateUi.screenshots.count", {
                        count: entry.screenshots.length,
                      })}
                    >
                      <PhotoIcon size={12} />
                      {entry.screenshots.length}
                    </span>
                  </>
                ) : (
                  timeAgo(entry.timestamp * 1000, i18n.language)
                )
              }
              shown={shown}
              copied={copied === String(entry.id)}
              onPaste={() =>
                commands
                  .insertHistoryEntry(entry.id)
                  .then(unwrapCommand)
                  .then(onDone)
              }
              onCopy={() =>
                copyDictation(finalText(entry), entry.screenshots ?? []).then(
                  () => markCopied(String(entry.id)),
                )
              }
              onDelete={() =>
                deleteWithToast({
                  kind: "dictation",
                  id: String(entry.id),
                  title: t("settings.history.deleted"),
                })
              }
            />
          ))}
          {rows?.length === 0 && (
            <div className="bar-menu-empty">
              {t("talkmateBar.noRecentDictations")}
            </div>
          )}
        </FadingScroll>
      </div>
      <MenuPreview
        shown={shown}
        hovered={hovered}
        menuRef={menuRef}
        text={(key) => {
          const entry = entries?.find((entry) => String(entry.id) === key);
          return entry && finalText(entry);
        }}
        shots={(key) =>
          entries?.find((entry) => String(entry.id) === key)?.screenshots ?? []
        }
      />
    </>
  );
};

/** The texts the user copied while the TalkMate Bar was on, newest first.
    Resting on one shows its whole text beside the menu. */
const ClipboardMenu: React.FC<{
  shown: boolean;
  hovered: Element | null;
  onDone: () => void;
}> = ({ shown, hovered, onDone }) => {
  const { t, i18n } = useTranslation();
  const [entries, setEntries] = useState<ClipboardEntry[] | null>(null);
  const [copied, markCopied] = useCopiedMark();
  const waiting = useWaitingDeletes();
  const menuRef = useRef<HTMLDivElement>(null);
  const rows = entries?.filter(
    (entry) => !waiting.has(deleteKey("clipboard", entry.id)),
  );

  // Fresh on every open: the user copies while the bar rests.
  useEffect(() => {
    if (!shown) return;
    void commands
      .getClipboardEntries()
      .then(setEntries)
      .catch(() => setEntries([]));
  }, [shown]);

  return (
    <>
      <div
        ref={menuRef}
        className={`bar-menu bar-menu-clipboard${shown ? " shown" : ""}`}
        role="menu"
        aria-hidden={!shown}
      >
        <FadingScroll className="bar-menu-scroll">
          {rows?.map((entry) => (
            <TextRow
              key={entry.id}
              rowKey={entry.id}
              text={entry.text}
              detail={timeAgo(entry.copiedAt, i18n.language)}
              shown={shown}
              copied={copied === entry.id}
              onPaste={() =>
                commands
                  .insertClipboardEntry(entry.id)
                  .then(unwrapCommand)
                  .then(onDone)
              }
              onCopy={() =>
                writeText(entry.text).then(() => markCopied(entry.id))
              }
              onDelete={() =>
                deleteWithToast({
                  kind: "clipboard",
                  id: entry.id,
                  title: t("talkmateBar.clipboardDeleted"),
                })
              }
            />
          ))}
          {rows?.length === 0 && (
            <div className="bar-menu-empty">{t("talkmateBar.noClipboard")}</div>
          )}
        </FadingScroll>
      </div>
      <MenuPreview
        shown={shown}
        hovered={hovered}
        menuRef={menuRef}
        text={(key) => entries?.find((entry) => entry.id === key)?.text}
      />
    </>
  );
};

/** A row deleted from a bar menu: a dictation, a Clipboard entry, or a
    Shortcut. Sent to the toast window (toast.tsx) as "bar-delete". */
export type BarDelete = {
  kind: "dictation" | "clipboard" | "shortcut";
  id: string;
  /** What its Undo toast says. */
  title: string;
};

// The rows whose delete waits for its Undo toast, by `deleteKey`. Kept
// outside the bar, which is drawn anew each time it rests.
let waitingDeletes: ReadonlySet<string> = new Set();
const deleteWatchers = new Set<() => void>();
const setWaitingDeletes = (next: ReadonlySet<string>) => {
  waitingDeletes = next;
  deleteWatchers.forEach((watcher) => watcher());
};
const useWaitingDeletes = () =>
  useSyncExternalStore(
    (watcher) => {
      deleteWatchers.add(watcher);
      return () => void deleteWatchers.delete(watcher);
    },
    () => waitingDeletes,
  );

/**
 * Delete with Undo, as everywhere in the app: the row leaves the bar at
 * once, and the app's own Undo toast shows at the screen's bottom-right
 * corner, as every toast does. The toast's window deletes the item for real
 * when Undo's time is over (`deleteWithUndo`), and says "bar-delete-kept"
 * when Undo, or a failed delete, puts the row back. A deleted row stays
 * hidden; the menus load their lists fresh on every open.
 */
const deleteWithToast = (item: BarDelete) => {
  const key = deleteKey(item.kind, item.id);
  setWaitingDeletes(new Set(waitingDeletes).add(key));
  void emit("bar-delete", item);
};
void listen<{ key: string }>("bar-delete-kept", ({ payload }) => {
  const next = new Set(waitingDeletes);
  next.delete(payload.key);
  setWaitingDeletes(next);
});

/** When something was made, such as "2 min. ago", from milliseconds. */
const timeAgo = (time: number, language: string) =>
  formatRelativeTime(new Date(time).toISOString(), language, "short");

/** Which row's Copy button shows its checkmark, and a way to set it. The
    mark clears itself after a moment. */
const useCopiedMark = () => {
  const [copied, setCopied] = useState<string | null>(null);
  useEffect(() => {
    if (copied === null) return;
    const timer = setTimeout(() => setCopied(null), COPIED_MS);
    return () => clearTimeout(timer);
  }, [copied]);
  return [copied, setCopied] as const;
};

/** A row of the Recent Dictations, Clipboard and Shortcuts menus: its main
    line and one beneath it. A click pastes it where the user is typing. Copy and Delete
    wait at its end, shown while the cursor is on the row. `rowKey` ties it
    to its preview. */
const TextRow: React.FC<{
  rowKey: string;
  text: string;
  /** The line beneath: when it was made, or the text a Shortcut
      inserts. */
  detail: React.ReactNode;
  shown: boolean;
  copied: boolean;
  onPaste: () => Promise<void>;
  onCopy: () => Promise<void>;
  onDelete: () => void;
}> = ({ rowKey, text, detail, shown, copied, onPaste, onCopy, onDelete }) => {
  const { t } = useTranslation();
  return (
    <div
      role="none"
      className="bar-menu-item bar-menu-row"
      data-preview={rowKey}
    >
      <button
        type="button"
        role="menuitem"
        tabIndex={shown ? 0 : -1}
        className="bar-menu-paste"
        onClick={() =>
          void onPaste().catch(() => emit("bar-action-failed", "paste"))
        }
      >
        <span className="bar-menu-label" dir="auto">
          {text}
        </span>
        <span className="bar-menu-detail">{detail}</span>
      </button>
      <button
        type="button"
        tabIndex={shown ? 0 : -1}
        className="bar-menu-icon"
        aria-label={t("talkmateUi.common.copy")}
        onClick={() =>
          void onCopy().catch(() => emit("bar-action-failed", "copy"))
        }
      >
        {copied ? <CheckmarkIcon size={14} /> : <DocOnDocIcon size={14} />}
      </button>
      <button
        type="button"
        tabIndex={shown ? 0 : -1}
        className="bar-menu-icon"
        aria-label={t("talkmateUi.common.delete")}
        onClick={onDelete}
      >
        <TrashIcon size={14} />
      </button>
    </div>
  );
};

/** A row's whole text beside its menu, once the cursor rests on the row
    (marked `data-preview` with its key). Moving between rows while one
    shows switches at once; the preview stays a moment after the cursor
    leaves, so it can cross the gap into it, where a long text scrolls. */
const MenuPreview: React.FC<{
  shown: boolean;
  hovered: Element | null;
  menuRef: React.RefObject<HTMLDivElement | null>;
  text: (key: string) => string | undefined;
  /** A dictation's screenshots, shown under its text to drag out. */
  shots?: (key: string) => Screenshot[];
}> = ({ shown, hovered, menuRef, text, shots }) => {
  const drag = useScreenshotDrag();
  const [previewKey, setPreviewKey] = useState<string | null>(null);
  const [previewShown, setPreviewShown] = useState(false);
  const [place, setPlace] = useState({ top: 0, tail: 0 });
  const previewRef = useRef<HTMLDivElement>(null);

  // Only this menu's rows: another menu's preview has its own.
  const row = hovered?.closest("[data-preview]");
  const hoveredKey =
    row && menuRef.current?.contains(row)
      ? row.getAttribute("data-preview")
      : null;
  const onPreviewNow = hovered === previewRef.current;
  useEffect(() => {
    if (!shown) {
      setPreviewShown(false);
      return;
    }
    if (onPreviewNow) return;
    if (hoveredKey !== null) {
      if (previewShown) {
        setPreviewKey(hoveredKey);
        return;
      }
      const timer = setTimeout(() => {
        setPreviewKey(hoveredKey);
        setPreviewShown(true);
      }, PREVIEW_SHOW_MS);
      return () => clearTimeout(timer);
    }
    if (!previewShown) return;
    const timer = setTimeout(() => setPreviewShown(false), PREVIEW_HIDE_MS);
    return () => clearTimeout(timer);
  }, [shown, hoveredKey, onPreviewNow, previewShown]);

  const shownText = previewKey === null ? undefined : text(previewKey);
  const shownShots = (previewKey !== null && shots?.(previewKey)) || [];

  // Beside its row, centered on it where the window allows, the tail on the
  // row's middle.
  useLayoutEffect(() => {
    const target = menuRef.current?.querySelector(
      `[data-preview="${previewKey}"]`,
    );
    const preview = previewRef.current;
    if (!previewShown || !target || !preview) return;
    const { top, height } = target.getBoundingClientRect();
    const middle = top + height / 2;
    const size = preview.offsetHeight;
    const placed = Math.max(
      8,
      Math.min(middle - size / 2, window.innerHeight - 8 - size),
    );
    setPlace({
      top: placed,
      tail: Math.max(14, Math.min(middle - placed, size - 14)),
    });
  }, [previewShown, previewKey, shownText, shownShots.length]);

  return (
    <div
      ref={previewRef}
      className={`bar-preview${previewShown && (shownText || shownShots.length) ? " shown" : ""}${shownShots.length ? " with-shots" : ""}`}
      style={
        {
          top: place.top,
          "--tail": `${place.tail}px`,
        } as React.CSSProperties
      }
      aria-hidden="true"
    >
      <div className="bar-preview-text">
        {shownShots.length && shownText ? (
          <MarkedText text={shownText} />
        ) : (
          shownText
        )}
      </div>
      {shownShots.length > 0 && (
        <div className="bar-preview-shots">
          {shownShots.map((shot) => (
            <div
              key={shot.id}
              className="bar-preview-shot"
              {...drag([shot.id])}
            >
              <img src={screenshotSrc(shot)} alt="" draggable={false} />
              <span className="fb-badge">{shot.number}</span>
            </div>
          ))}
        </div>
      )}
    </div>
  );
};

/** The user's Shortcuts, newest first, in the same rows as the
    Clipboard menu: the phrase to say, then the text it inserts, pasted where they are typing when clicked. Without any, a way into TalkMate to add the first. */
const VoiceShortcutsMenu: React.FC<{ shown: boolean; onDone: () => void }> = ({
  shown,
  onDone,
}) => {
  const { t } = useTranslation();
  const [shortcuts, setShortcuts] = useState<VoiceShortcut[] | null>(null);
  const [copied, markCopied] = useCopiedMark();
  const waiting = useWaitingDeletes();
  const rows = shortcuts?.filter(
    (shortcut) => !waiting.has(deleteKey("shortcut", shortcut.id)),
  );

  useEffect(() => {
    if (!shown) return;
    const removed = new Set<string>();
    let current = true;
    const unlisten = listen<string>(
      "voice-shortcut-removed",
      ({ payload: id }) => {
        removed.add(id);
        setShortcuts(
          (list) => list?.filter((shortcut) => shortcut.id !== id) ?? null,
        );
      },
    );
    void commands
      .getVoiceShortcuts()
      .then(
        (list) =>
          current &&
          setShortcuts(
            list
              .filter((shortcut) => !removed.has(shortcut.id))
              .sort((left, right) =>
                right.createdAt.localeCompare(left.createdAt),
              ),
          ),
      )
      .catch(() => {
        if (current) setShortcuts([]);
      });
    return () => {
      current = false;
      void unlisten.then((stop) => stop());
    };
  }, [shown]);

  return (
    <div
      className={`bar-menu bar-menu-shortcuts${shown ? " shown" : ""}`}
      role="menu"
      aria-hidden={!shown}
    >
      <FadingScroll className="bar-menu-scroll">
        {rows?.map((shortcut) => (
          <TextRow
            key={shortcut.id}
            rowKey={shortcut.id}
            text={shortcut.abbreviation}
            detail={
              <span className="bar-menu-label" dir="auto">
                {shortcut.replacement.trim().replace(/\s*\n\s*/g, " ↵ ")}
              </span>
            }
            shown={shown}
            copied={copied === shortcut.id}
            onPaste={() =>
              commands
                .insertVoiceShortcut(shortcut.id)
                .then(unwrapCommand)
                .then(onDone)
            }
            onCopy={() =>
              writeText(shortcut.replacement).then(() =>
                markCopied(shortcut.id),
              )
            }
            onDelete={() =>
              deleteWithToast({
                kind: "shortcut",
                id: shortcut.id,
                title: t("talkmateUi.collection.toast.deleted", {
                  name: shortcut.abbreviation,
                }),
              })
            }
          />
        ))}
        {rows?.length === 0 && (
          <button
            type="button"
            role="menuitem"
            tabIndex={shown ? 0 : -1}
            className="bar-menu-item bar-menu-add"
            onClick={() => {
              void commands.openNewVoiceShortcut();
              onDone();
            }}
          >
            <PlusIcon size={14} />
            {t("talkmateBar.addVoiceShortcut")}
          </button>
        )}
      </FadingScroll>
    </div>
  );
};
