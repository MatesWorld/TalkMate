import { useCanWrite } from "@/stores/aiModelsStore";
import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { InfoSmallIcon, PencilIcon, PlusIcon, TrashIcon } from "../icons/sf";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";

import { commands, type ShortcutBinding } from "@/bindings";
import { useSettings } from "@/hooks/useSettings";
import { useOsType } from "@/hooks/useOsType";
import { type OSType } from "@/lib/utils/keyboard";
import {
  HANDS_FREE_SLOTS,
  PUSH_TO_TALK_SLOTS,
  actionOf,
  doubleTapsToLatch,
  keyParts,
  keycapLabels,
  setShortcuts,
  slotsOf,
} from "@/lib/shortcuts";
import { SecondaryButton, fieldChrome } from "../shared/dialogChrome";
import { SettingsGroup } from "../ui/SettingsGroup";
import { offerUndo } from "@/lib/undoDelete";
import { useSettingsStore } from "@/stores/settingsStore";
import { SettingContainer } from "../ui/SettingContainer";
import { Switch } from "../ui/ToggleSwitch";

interface HandyKeysEvent {
  modifiers: string[];
  key: string | null;
  is_key_down: boolean;
  hotkey_string: string;
}

const DOUBLE_TAP_MS = 350;
const HOLD_COMMIT_MS = DOUBLE_TAP_MS + 100;

/** Actions whose default is a bare Escape, so Escape must be recordable. */
const ESCAPE_ACTIONS = new Set(["cancel", "copy_fallback_close"]);

/** Actions that always keep one key, as they have no other way to work. */
const KEEP_ONE = new Set([
  "cancel",
  "copy_fallback",
  "copy_fallback_save",
  "copy_fallback_close",
]);

/** How often the shortcuts were reset to their defaults, in this window. */
let resets = 0;

/** The shortcut editor saves each binding as soon as it is recorded. */
export function ShortcutsSetting() {
  const { t } = useTranslation();
  const os = useOsType();
  const canWrite = useCanWrite();
  const { settings, refreshSettings, updateSetting, isUpdating } =
    useSettings();
  // The slot being recorded, which may be a still-empty slot.
  const [recording, setRecording] = useState<string | null>(null);
  const bindings = { ...settings?.bindings, ...settings?.modal_bindings };
  const isSet = (id: string) => Boolean(bindings[id]?.current_binding.trim());
  // Cancel and the Copy Fallback Modal shortcuts are registered on demand,
  // which Linux doesn't support; there they would do nothing.
  const onDemand = os !== "linux";
  // At least one dictation shortcut must stay, so the last can't be removed.
  const dictationCount = [...PUSH_TO_TALK_SLOTS, ...HANDS_FREE_SLOTS].filter(
    isSet,
  ).length;

  // Undo of a removed shortcut is offered until its slot is set again.
  const undoToast = (id: string) => `hotkey:${id}`;

  const run = async (result: Promise<{ status: string; error?: string }>) => {
    const outcome = await result;
    if (outcome.status === "error") {
      toast.error(
        t("settings.general.shortcut.errors.set", { error: outcome.error }),
      );
    }
    await refreshSettings();
    return outcome.status !== "error";
  };

  // A removed shortcut can be put back as it was, so it goes at once and
  // Undo sets it again.
  const remove = async (id: string) => {
    const old = bindings[id];
    const before = resets;
    if (!(await run(commands.clearShortcut(id))) || !old) return;
    // Reset came meanwhile: it set every slot, so nothing is offered back.
    if (resets !== before) return;
    offerUndo({
      id: undoToast(id),
      title: t("settings.shortcuts.removed"),
      undo: t("talkmateUi.common.undo"),
      onUndo: () => {
        // Only into the slot it left: a shortcut set there since stays.
        // Asked of the settings as they are now: this page may be gone.
        const now = useSettingsStore.getState().settings;
        const set = { ...now?.bindings, ...now?.modal_bindings }[id];
        if (set?.current_binding.trim()) return;
        void run(
          commands.setShortcut(
            id,
            old.current_binding,
            old.double_tap ?? false,
          ),
        );
      },
    });
  };

  const field = (id: string, removable: boolean) => (
    <ShortcutField
      key={id}
      binding={bindings[id] ?? null}
      recording={recording === id}
      allowDoubleTap={(HANDS_FREE_SLOTS as readonly string[]).includes(id)}
      allowEscape={ESCAPE_ACTIONS.has(actionOf(id))}
      onEdit={() => setRecording(id)}
      // A recorder finishes after the native stop, by which time another
      // field may be recording: only end this field's own recording.
      onCancel={() => setRecording((slot) => (slot === id ? null : slot))}
      onCapture={(binding, doubleTap) => {
        setRecording((slot) => (slot === id ? null : slot));
        // Undo of the shortcut removed from this slot ends once the slot is
        // set: a shortcut that is refused leaves it on offer.
        void run(commands.setShortcut(id, binding, doubleTap)).then(
          (set) => set && toast.dismiss(undoToast(id)),
        );
      }}
      onRemove={removable ? () => void remove(id) : undefined}
    />
  );

  /**
   * An action's shortcuts: each set one, the one being recorded, or an empty
   * field to record the first. Add records into the next free slot.
   */
  const family = (action: string, extra: React.ReactNode = null) => {
    const slots = slotsOf(action).filter((id) => id in bindings);
    const dictation = (
      [...PUSH_TO_TALK_SLOTS, ...HANDS_FREE_SLOTS] as readonly string[]
    ).includes(action);
    const setCount = slots.filter(isSet).length;
    const removable = dictation
      ? dictationCount > 1
      : !KEEP_ONE.has(action) || setCount > 1;
    const shown = slots.filter((id) => isSet(id) || id === recording);
    const fields = shown.length
      ? shown.map((id) => field(id, removable))
      : [field(action, false)];
    // With nothing set, Add records into the empty field already shown.
    const free = shown.length
      ? slots.find((id) => !isSet(id) && id !== recording)
      : action;
    return (
      <ShortcutStack
        add={
          free
            ? () => {
                setRecording(free);
              }
            : undefined
        }
      >
        {extra}
        {fields}
      </ShortcutStack>
    );
  };

  const implicitDoubleTaps = setShortcuts(settings, PUSH_TO_TALK_SLOTS).filter(
    (binding) => doubleTapsToLatch(binding.current_binding),
  );

  const usesFn =
    os === "macos" &&
    Object.values(bindings).some((binding) =>
      keyParts(binding?.current_binding ?? "").includes("fn"),
    );

  return (
    <>
      {usesFn && (
        <div className="flex items-start gap-2 text-[13px] text-text-secondary">
          <InfoSmallIcon className="mt-0.5 text-text-muted" />
          <span>{t("settings.general.hotkey.fnHint")}</span>
        </div>
      )}
      <SettingsGroup title={t("sidebar.dictation")}>
        <ShortcutRow title={t("settings.shortcuts.pushToTalk.title")}>
          {family("push_to_talk")}
        </ShortcutRow>
        <ShortcutRow title={t("settings.shortcuts.handsFree.title")}>
          {family(
            "hands_free",
            // Read-only: it follows Push to talk.
            implicitDoubleTaps.map((binding) => (
              <ShortcutField
                key={`implicit-${binding.id}`}
                binding={{ ...binding, double_tap: true }}
              />
            )),
          )}
        </ShortcutRow>
        {/* Draw: hold it while dictating to mark the screen. Mac and Windows
          only, where a screenshot can be taken. */}
        {(os === "macos" || os === "windows") && (
          <ShortcutRow title={t("settings.shortcuts.draw.title")}>
            {family("draw")}
          </ShortcutRow>
        )}
        {canWrite && (
          <ShortcutRow
            title={t("write.name")}
            description={
              slotsOf("write_for_me").some(
                (id) =>
                  bindings[id]?.current_binding.trim().toLowerCase() === "w",
              )
                ? t("write.duringDictation")
                : undefined
            }
          >
            {family("write_for_me")}
          </ShortcutRow>
        )}
        {onDemand && (
          <ShortcutRow title={t("settings.shortcuts.cancel.title")}>
            {family("cancel")}
          </ShortcutRow>
        )}
        <StopPhraseRow />
        {settings?.overlay_style !== "none" && (
          <ShortcutRow title={t("settings.shortcuts.toggleTalkmateBar")}>
            <div className="flex items-center gap-3">
              <Switch
                checked={settings?.show_talkmate_bar ?? true}
                onChange={(on) => updateSetting("show_talkmate_bar", on)}
                disabled={isUpdating("show_talkmate_bar")}
                aria-label={t("settings.shortcuts.toggleTalkmateBar")}
              />
              {family("toggle_talkmate_bar")}
            </div>
          </ShortcutRow>
        )}
      </SettingsGroup>
      <SettingsGroup title={t("settings.general.groups.pasting")}>
        <ShortcutRow title={t("settings.shortcuts.pasteAndSend.title")}>
          {family("paste_and_send")}
        </ShortcutRow>
        <AlwaysPasteAndSendRow />
        <ShortcutRow title={t("settings.shortcuts.pasteLastDictation")}>
          {family("paste_last_dictation")}
        </ShortcutRow>
        {os !== "linux" && (
          <ShortcutRow title={t("settings.shortcuts.pasteLastClipboard")}>
            {family("paste_last_clipboard")}
          </ShortcutRow>
        )}
      </SettingsGroup>
      {onDemand && (
        <SettingsGroup title={t("talkmateUi.fallback.title")}>
          <ShortcutRow title={t("settings.shortcuts.copy")}>
            {family("copy_fallback")}
          </ShortcutRow>
          <ShortcutRow title={t("talkmateUi.fallback.saveToNotes")}>
            {family("copy_fallback_save")}
          </ShortcutRow>
          <ShortcutRow title={t("settings.shortcuts.close")}>
            {family("copy_fallback_close")}
          </ShortcutRow>
        </SettingsGroup>
      )}
      <SecondaryButton
        size="compact"
        onClick={() => {
          setRecording(null);
          // Reset sets every slot: no removed shortcut comes back over it.
          resets++;
          toast
            .toasts()
            .filter((one) => one.id.startsWith(undoToast("")))
            .forEach((one) => toast.dismiss(one.id));
          void run(commands.resetShortcuts());
        }}
      >
        {t("settings.shortcuts.reset")}
      </SecondaryButton>
    </>
  );
}

function ShortcutRow({
  title,
  description = "",
  children,
}: {
  title: string;
  description?: string;
  children: React.ReactNode;
}) {
  return (
    <SettingContainer grouped tall title={title} description={description}>
      <div role="group" aria-label={title}>
        {children}
      </div>
    </SettingContainer>
  );
}

/**
 * An action's fields, stacked, with Add 8px after the last one. The space
 * for Add stays when it hides, so every field lines up.
 */
function ShortcutStack({
  add,
  children,
}: {
  add?: () => void;
  children: React.ReactNode;
}) {
  const { t } = useTranslation();
  const label = t("settings.shortcuts.add");
  return (
    <div className="flex items-end gap-3">
      <div className="flex w-[188px] flex-col gap-1.5">{children}</div>
      {add ? (
        <button
          type="button"
          onClick={add}
          aria-label={label}
          data-tip={label}
          className="flex size-[34px] shrink-0 cursor-pointer items-center justify-center rounded-md border border-border-strong bg-surface-raised text-text-primary transition-[background-color,scale] duration-100 hover:bg-overlay-hover active:scale-[0.97]"
        >
          <PlusIcon size={14} />
        </button>
      ) : (
        <span aria-hidden className="size-[34px] shrink-0" />
      )}
    </div>
  );
}

/** Always paste and send: Enter after every dictation. Off by default. */
function AlwaysPasteAndSendRow() {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  return (
    <ShortcutRow title={t("settings.shortcuts.alwaysPasteAndSend.title")}>
      <div className="flex h-[34px] w-[234px] items-center justify-end">
        <Switch
          checked={getSetting("auto_submit") ?? false}
          onChange={(on) => updateSetting("auto_submit", on)}
          disabled={isUpdating("auto_submit")}
          aria-label={t("settings.shortcuts.alwaysPasteAndSend.title")}
        />
      </div>
    </ShortcutRow>
  );
}

/**
 * The Stop Phrase, under Cancel. Off by default. On, saying the phrase
 * ends a hands-free dictation, and the phrase is left out of the pasted
 * text. Its field shows beside the switch while it is on. An emptied field
 * puts the last phrase back; Escape drops the edit.
 */
function StopPhraseRow() {
  const { t } = useTranslation();
  const { getSetting, updateSetting, isUpdating } = useSettings();
  const label = t("settings.shortcuts.stopPhrase.title");
  const enabled = getSetting("stop_phrase_enabled") ?? false;
  const saved = getSetting("stop_phrase") ?? "over and out";
  const [phrase, setPhrase] = useState(saved);
  const phraseRef = useRef(phrase);
  phraseRef.current = phrase;
  const savedRef = useRef(saved);
  savedRef.current = saved;

  const save = () => {
    const next = phraseRef.current.trim().replace(/\s+/g, " ");
    if (!next) return setPhrase(savedRef.current);
    setPhrase(next);
    if (next !== savedRef.current) void updateSetting("stop_phrase", next);
  };
  // Leaving Hotkeys while typing never fires blur, so save on the way out.
  useEffect(() => save, []);

  return (
    <ShortcutRow title={label}>
      <div className="flex h-[34px] w-[234px] items-center justify-end gap-2">
        {enabled && (
          <input
            value={phrase}
            aria-label={label}
            onChange={(event) => setPhrase(event.target.value)}
            onBlur={save}
            onKeyDown={(event) => {
              if (event.key === "Enter") event.currentTarget.blur();
              if (event.key === "Escape") {
                phraseRef.current = savedRef.current;
                event.currentTarget.blur();
              }
            }}
            spellCheck={false}
            className={`h-[34px] min-w-0 flex-1 px-3 text-caption text-text-primary outline-none ${fieldChrome}`}
          />
        )}
        <Switch
          checked={enabled}
          onChange={(on) => updateSetting("stop_phrase_enabled", on)}
          disabled={isUpdating("stop_phrase_enabled")}
          aria-label={label}
        />
      </div>
    </ShortcutRow>
  );
}

/** A key as a 24px keycap. */
function Keycap({ label, os }: { label: string; os: OSType }) {
  return (
    <kbd className="inline-flex h-6 min-w-6 shrink-0 items-center justify-center gap-1 rounded-xs border border-border bg-surface-raised px-[7px] font-sans text-supporting font-medium text-text-primary">
      {keycap(label, os)}
    </kbd>
  );
}

const fieldClass = `flex h-[34px] w-full items-center ps-[5px] pe-1 ${fieldChrome}`;

/** Whether an element's content is wider than the element. */
function useCutShort<T extends HTMLElement>(content: string) {
  const ref = useRef<T>(null);
  const [cutShort, setCutShort] = useState(false);
  useLayoutEffect(() => {
    const element = ref.current;
    if (!element) return;
    const measure = () =>
      setCutShort(element.scrollWidth > element.clientWidth + 1);
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [content]);
  return [ref, cutShort] as const;
}

/**
 * One shortcut: its keycaps across the whole field, with Change and Remove
 * over its end on hover or keyboard focus. While recording it captures the
 * next keys pressed. An unset slot invites a click anywhere on it to record
 * one. A shortcut too long to show in full names itself in a tip.
 */
function ShortcutField({
  binding,
  recording = false,
  allowDoubleTap = false,
  allowEscape = false,
  onEdit,
  onCancel,
  onCapture,
  onRemove,
}: {
  binding: ShortcutBinding | null;
  recording?: boolean;
  allowDoubleTap?: boolean;
  allowEscape?: boolean;
  onEdit?: () => void;
  onCancel?: () => void;
  onCapture?: (binding: string, doubleTap: boolean) => void;
  onRemove?: () => void;
}) {
  const { t } = useTranslation();
  const os = useOsType();
  const keys = binding?.current_binding.trim()
    ? keycapLabels(binding.current_binding, os)
    : [];
  const spoken = [
    ...(binding?.double_tap ? [t("settings.shortcuts.doubleTap")] : []),
    ...keys,
  ].join(" + ");
  const [keysRef, cutShort] = useCutShort<HTMLElement>(spoken);

  if (recording && onCancel && onCapture) {
    return (
      <ShortcutRecorder
        allowDoubleTap={allowDoubleTap}
        allowEscape={allowEscape}
        onCapture={onCapture}
        onCancel={onCancel}
      />
    );
  }

  const keycaps = (
    <>
      {binding?.double_tap && (
        <span className="shrink-0 ps-[3px] pe-1 text-supporting text-text-muted">
          {t("settings.shortcuts.doubleTap")}
        </span>
      )}
      {keys.map((key, index) => (
        <Keycap key={index} label={key} os={os} />
      ))}
    </>
  );
  const tip = cutShort ? spoken : undefined;
  // Read-only: a Double-tap that follows Push to talk.
  if (!onEdit)
    return (
      <div
        ref={keysRef as React.RefObject<HTMLDivElement>}
        data-readonly
        data-tip={tip}
        className={`${fieldClass} gap-1 overflow-hidden`}
      >
        {keycaps}
      </div>
    );
  if (!keys.length)
    return (
      <button
        type="button"
        onClick={onEdit}
        className={`${fieldClass} cursor-pointer ps-3 text-start text-supporting text-text-muted transition-colors hover:text-text-secondary`}
      >
        {t("settings.shortcuts.notSet")}
      </button>
    );
  const change = t("settings.shortcuts.changeShortcut");
  const remove = t("settings.shortcuts.remove");
  const iconButton =
    "flex size-[26px] shrink-0 cursor-pointer items-center justify-center rounded-md text-text-muted transition-[background-color,scale] duration-100 hover:bg-overlay-hover hover:text-text-primary active:scale-[0.94]";
  return (
    <div className={`group relative ${fieldClass}`}>
      <button
        ref={keysRef as React.RefObject<HTMLButtonElement>}
        type="button"
        onClick={onEdit}
        data-tip={tip}
        className="flex h-full min-w-0 flex-1 cursor-pointer items-center gap-1 overflow-hidden"
      >
        <span className="sr-only">{change}</span>
        {keycaps}
      </button>
      {/* Over the end of the keys, in the field's own fill, so they don't show through. */}
      <div className="pointer-events-none absolute inset-y-px end-px flex items-center gap-0.5 rounded-e-md bg-[linear-gradient(to_right,transparent,var(--field-fill)_10px)] ps-3 pe-[3px] opacity-0 transition-opacity duration-100 group-focus-within:pointer-events-auto group-focus-within:opacity-100 group-hover:pointer-events-auto group-hover:opacity-100 pointer-coarse:pointer-events-auto pointer-coarse:opacity-100 rtl:bg-[linear-gradient(to_left,transparent,var(--field-fill)_10px)]">
        <button
          type="button"
          onClick={onEdit}
          aria-label={change}
          data-tip={change}
          className={iconButton}
        >
          <PencilIcon size={14} />
        </button>
        {onRemove && (
          <button
            type="button"
            onClick={onRemove}
            aria-label={remove}
            data-tip={remove}
            className={iconButton}
          >
            <TrashIcon />
          </button>
        )}
      </div>
    </div>
  );
}

/** A keycap's content: on Windows the logo key shows the Windows logo. */
function keycap(label: string, os: OSType): React.ReactNode {
  const logo = os === "windows" && label.match(/^(?:(Left|Right) )?Win$/);
  if (!logo) return label;
  return (
    <>
      {logo[1]}
      <WindowsKeyIcon />
    </>
  );
}

/** The Windows logo key: four squares. */
function WindowsKeyIcon() {
  return (
    <svg
      width="11"
      height="11"
      viewBox="0 0 11 11"
      fill="currentColor"
      role="img"
      aria-label="Windows"
    >
      <rect x="0" y="0" width="5" height="5" />
      <rect x="6" y="0" width="5" height="5" />
      <rect x="0" y="6" width="5" height="5" />
      <rect x="6" y="6" width="5" height="5" />
    </svg>
  );
}

/**
 * Captures one shortcut through handy-keys while mounted. A key combination
 * commits on key release; modifiers alone commit shortly after release, so a
 * second tap can still make it a double-tap where that is allowed. A bare
 * Escape cancels, unless Escape is a valid answer (Cancel, Close): there a
 * bare Tab cancels instead. So does a primary click outside the field.
 */
function ShortcutRecorder({
  allowDoubleTap,
  allowEscape,
  onCapture,
  onCancel,
}: {
  allowDoubleTap: boolean;
  allowEscape: boolean;
  onCapture: (binding: string, doubleTap: boolean) => void;
  onCancel: () => void;
}) {
  const { t } = useTranslation();
  const os = useOsType();
  const [display, setDisplay] = useState("");
  const field = useRef<HTMLDivElement>(null);
  // Latest callbacks without restarting the recorder when they change.
  const callbacks = useRef({ onCapture, onCancel });
  callbacks.current = { onCapture, onCancel };

  useEffect(() => {
    let disposed = false;
    let unlisten: (() => void) | null = null;
    let holdTimer: ReturnType<typeof setTimeout> | null = null;
    let heldModifiers: string[] = [];
    let keyedBinding = "";
    let lastTap: { modifier: string; time: number } | null = null;
    // Stopping re-registers every saved shortcut, so it must finish before a
    // new one is saved, and must not run a second time after that save.
    let stop: Promise<unknown> | null = null;
    // Even a field left before it starts must wait for the earlier stop.
    let started: Promise<unknown> = previousStop;
    const stopRecording = () =>
      (stop ??= previousStop =
        started
          .then(() => invoke<void>("stop_handy_keys_recording"))
          .catch(() => undefined));

    const finish = (binding: string | null, doubleTap = false) => {
      if (disposed) return;
      disposed = true;
      if (holdTimer) clearTimeout(holdTimer);
      void stopRecording().then(() => {
        if (binding) callbacks.current.onCapture(binding, doubleTap);
        else callbacks.current.onCancel();
      });
    };

    // Keys pressed while recording belong to the recorder, not the page: an
    // Escape must not close the dialog, and nothing should type or click.
    const swallow = (event: KeyboardEvent) => {
      event.preventDefault();
      event.stopPropagation();
      if (allowEscape && isBareTab(event.key, modifiersOf(event))) finish(null);
    };
    window.addEventListener("keydown", swallow, true);
    // A press anywhere else stops recording, as Escape does.
    // Other buttons, such as a mouse's side buttons, may be the shortcut.
    const outside = (event: PointerEvent) => {
      if (event.button !== 0) return;
      if (!field.current?.contains(event.target as Node)) finish(null);
    };
    window.addEventListener("pointerdown", outside, true);

    void (async () => {
      unlisten = await listen<HandyKeysEvent>(
        "handy-keys-event",
        ({ payload }) => {
          if (disposed) return;
          const { modifiers, key, is_key_down, hotkey_string } = payload;
          const bareEscape =
            (key === "escape" || key === "esc") && modifiers.length === 0;

          // Escape cancels, or Tab where Escape is the answer. Never saved.
          if (allowEscape ? isBareTab(key ?? "", modifiers) : bareEscape) {
            if (is_key_down) finish(null);
            return;
          }

          if (is_key_down && key) {
            keyedBinding = hotkey_string;
            setDisplay(hotkey_string);
            return;
          }

          if (!is_key_down && key) {
            const binding = keyedBinding || hotkey_string;
            if (binding) finish(binding);
            return;
          }

          if (is_key_down && !key) {
            if (holdTimer) clearTimeout(holdTimer);
            const now = Date.now();
            const newlyPressed = modifiers.filter(
              (modifier) => !heldModifiers.includes(modifier),
            );
            if (
              allowDoubleTap &&
              lastTap &&
              modifiers.length === 1 &&
              newlyPressed.includes(lastTap.modifier) &&
              now - lastTap.time <= DOUBLE_TAP_MS
            ) {
              finish(lastTap.modifier, true);
              return;
            }
            heldModifiers = Array.from(
              new Set([...heldModifiers, ...modifiers]),
            );
            setDisplay(heldModifiers.join("+"));
            return;
          }

          if (!is_key_down && !key && modifiers.length === 0) {
            const chord = heldModifiers.join("+");
            if (!chord) return;
            lastTap =
              heldModifiers.length === 1
                ? { modifier: heldModifiers[0], time: Date.now() }
                : null;
            heldModifiers = [];
            // Only a double-tap needs to wait for a second press.
            if (allowDoubleTap) {
              holdTimer = setTimeout(() => finish(chord), HOLD_COMMIT_MS);
            } else {
              finish(chord);
            }
          }
        },
      );
      // A previous field's stop re-registers shortcuts: let it finish first.
      await previousStop;
      if (disposed) {
        unlisten();
        return;
      }
      started = invoke<void>("start_handy_keys_recording", {
        bindingId: "shortcuts",
      });
      await started;
    })().catch((error) => {
      if (disposed) return;
      toast.error(
        t("settings.general.shortcut.errors.set", { error: String(error) }),
      );
      finish(null);
    });

    return () => {
      disposed = true;
      if (holdTimer) clearTimeout(holdTimer);
      window.removeEventListener("keydown", swallow, true);
      window.removeEventListener("pointerdown", outside, true);
      unlisten?.();
      void stopRecording();
    };
  }, [allowDoubleTap, allowEscape, t]);

  return (
    <div ref={field} className={fieldClass} data-recording>
      <span
        role="status"
        className="flex h-full min-w-0 flex-1 items-center gap-1 overflow-hidden"
      >
        {display ? (
          keycapLabels(display, os).map((key, index) => (
            <Keycap key={index} label={key} os={os} />
          ))
        ) : (
          <span className="ps-[7px] text-supporting text-text-muted">
            {t("settings.shortcuts.pressShortcut")}
          </span>
        )}
      </span>
    </div>
  );
}

/** The last recorder's native stop, which the next recorder waits for. */
let previousStop: Promise<unknown> = Promise.resolve();

function modifiersOf(event: KeyboardEvent) {
  return [event.ctrlKey, event.altKey, event.shiftKey, event.metaKey].filter(
    Boolean,
  );
}

function isBareTab(key: string, modifiers: readonly unknown[]) {
  return key.toLowerCase() === "tab" && modifiers.length === 0;
}
