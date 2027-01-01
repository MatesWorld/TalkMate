import React, { useEffect, useRef, useState } from "react";
import {
  Command,
  CommandEmpty,
  CommandInput,
  CommandItem,
  CommandList,
} from "@ui-sdk/react/command";
import { useTranslation } from "react-i18next";
import { platform } from "@tauri-apps/plugin-os";
import {
  dictationLanguageOptions,
  useCanWrite,
  useAiModelsStore,
  usesRealtimeSpeech,
} from "../../stores/aiModelsStore";
import { useSettingsStore } from "../../stores/settingsStore";
import { fieldChrome } from "../shared/dialogChrome";
import {
  type IconComponent,
  MagnifyingGlassIcon,
  XmarkIcon,
} from "../icons/sf";
import type { SettingsCategory } from "./SettingsModal";
import { type SettingsSearchItem, searchSettings } from "./settingsSearchItems";

/** True while an input method (Japanese, Chinese, Korean…) is composing.
    WebKit sends the Enter that confirms a composition with keyCode 229. */
const isComposing = (event: KeyboardEvent) =>
  event.isComposing || event.keyCode === 229;

/**
 * The search field at the top of the Settings sidebar. While it holds a
 * query, the matching rows replace the category list (`children`); picking
 * one calls `onPick`, which opens its category and reveals the row. "/" or
 * Ctrl/Cmd+F focuses the field while Settings is the top dialog.
 *
 * The UI SDK's command list gives the behaviour: the arrow keys move the
 * highlight, Enter picks, and Escape clears the query before it reaches
 * Settings. Which rows match, and in what order, is `searchSettings`.
 */
export const SettingsSearch: React.FC<{
  categories: Record<
    SettingsCategory,
    { labelKey: string; icon: IconComponent }
  >;
  onPick: (item: SettingsSearchItem) => void;
  children: React.ReactNode;
}> = ({ categories, onPick, children }) => {
  const { t } = useTranslation();
  const [query, setQuery] = useState("");
  const inputRef = useRef<HTMLInputElement>(null);
  const settings = useSettingsStore((state) => state.settings);
  const modelsElsewhere = useAiModelsStore(
    ({ status }) => !!(status?.linked || status?.unreachable),
  );
  const canPickLanguages = useAiModelsStore(
    ({ status }) => !!dictationLanguageOptions(status, settings?.cloud_speech),
  );
  const canWrite = useCanWrite();
  const realtimeSpeech = useAiModelsStore(({ status }) =>
    usesRealtimeSpeech(status, settings?.cloud_speech),
  );
  const searching = query.trim().length > 0;
  const results = searching
    ? searchSettings(query, {
        translate: t,
        categoryLabelKey: (category) => categories[category].labelKey,
        platform: platform(),
        settings,
        modelsElsewhere,
        canPickLanguages,
        canWrite,
        realtimeSpeech,
      })
    : [];

  useEffect(() => {
    const focusSearch = (event: KeyboardEvent) => {
      if (event.defaultPrevented || isComposing(event)) return;
      const plain = !event.metaKey && !event.ctrlKey && !event.altKey;
      const slash = event.key === "/" && plain;
      // `code` too: on a Cyrillic layout the F key types another letter.
      const find =
        (event.key.toLowerCase() === "f" || event.code === "KeyF") &&
        (event.metaKey || event.ctrlKey) &&
        !event.altKey &&
        !event.shiftKey;
      if (!slash && !find) return;
      // "/" is a character to type in any other field.
      const target = event.target;
      if (
        slash &&
        target instanceof HTMLElement &&
        (target.matches("input, textarea") || target.isContentEditable)
      )
        return;
      // A dialog opened from Settings owns the keyboard.
      const dialogs = document.querySelectorAll("[role=dialog]");
      if (!dialogs[dialogs.length - 1]?.contains(inputRef.current)) return;
      event.preventDefault();
      inputRef.current?.focus();
      inputRef.current?.select();
    };
    window.addEventListener("keydown", focusSearch);
    return () => window.removeEventListener("keydown", focusSearch);
  }, []);

  return (
    <Command
      query={query}
      // A query of spaces alone is no query, so Escape goes on to Settings.
      onQueryChange={(next) => setQuery(next.trim() ? next : "")}
      // `searchSettings` already chose the rows and their order.
      filter={false}
      onAction={(labelKey) => {
        const item = results.find((result) => result.labelKey === labelKey);
        if (!item) return;
        setQuery("");
        onPick(item);
      }}
      className="contents"
    >
      <label
        className={`mb-3 flex h-8 shrink-0 items-center gap-2 ps-3 pe-1.5 text-text-muted ${fieldChrome}`}
      >
        <MagnifyingGlassIcon />
        <CommandInput
          ref={inputRef}
          // The SDK's list is always open. Ours shows only with results.
          render={<input aria-expanded={results.length > 0} />}
          aria-label={t("settings.search.label")}
          placeholder={t("settings.search.placeholder")}
          spellCheck={false}
          autoComplete="off"
          className="min-w-0 flex-1 bg-transparent text-caption text-text-primary outline-none placeholder:text-text-muted"
        />
        {searching && (
          <button
            type="button"
            onClick={() => {
              setQuery("");
              inputRef.current?.focus();
            }}
            aria-label={t("settings.search.clear")}
            className="flex h-6 w-6 shrink-0 cursor-pointer items-center justify-center rounded-md hover:bg-overlay-hover hover:text-text-secondary"
          >
            <XmarkIcon className="scale-[0.8]" />
          </button>
        )}
      </label>
      <CommandEmpty
        className={
          searching && results.length === 0
            ? "px-3 py-6 text-center text-small text-text-muted"
            : "sr-only"
        }
      >
        {searching ? t("settings.search.noResults") : ""}
      </CommandEmpty>
      {!searching && children}
      <CommandList
        aria-label={t("settings.search.label")}
        className={
          results.length > 0
            ? "-mx-1 flex min-h-0 flex-col gap-0.5 overflow-y-auto px-1"
            : "hidden"
        }
      >
        {results.map((item) => {
          const { labelKey, icon: Icon } = categories[item.category];
          return (
            <CommandItem
              key={item.labelKey}
              value={item.labelKey}
              className="flex w-full cursor-pointer items-center gap-2.5 rounded-sm py-1.5 ps-2.5 pe-3 text-start transition-colors data-highlighted:bg-nav-selection"
            >
              <span className="flex w-5 shrink-0 justify-center text-text-muted">
                <Icon />
              </span>
              <span className="min-w-0 flex-1">
                <span className="block break-words text-caption font-medium text-text-primary">
                  {t(item.labelKey)}
                </span>
                <span className="block truncate text-small text-text-muted">
                  {t(labelKey)}
                </span>
              </span>
            </CommandItem>
          );
        })}
      </CommandList>
    </Command>
  );
};

/** How long a reveal waits for its row to render, such as a model row that
    loads its models first. */
const REVEAL_WAIT_MS = 1500;

/** Stops the reveal still waiting for its row, if any. */
let cancelPendingReveal: (() => void) | undefined;

/**
 * Scrolls the Settings row titled `label` into view and flashes it so the
 * eye finds it. Rows mark themselves with
 * `data-setting-row` (see SettingContainer). Call it as the row's category
 * opens: it waits a moment for the row to render.
 */
export function revealSettingRow(container: HTMLElement | null, label: string) {
  cancelPendingReveal?.();
  if (!container) return;
  const find = () =>
    Array.from(
      container.querySelectorAll<HTMLElement>("[data-setting-row]"),
    ).find((element) => element.querySelector("h3, h4")?.textContent === label);

  const row = find();
  if (row) return flashRow(row);
  const observer = new MutationObserver(() => {
    const row = find();
    if (!row) return;
    stop();
    flashRow(row);
  });
  const timer = window.setTimeout(() => stop(), REVEAL_WAIT_MS);
  const stop = () => {
    observer.disconnect();
    window.clearTimeout(timer);
    cancelPendingReveal = undefined;
  };
  observer.observe(container, { childList: true, subtree: true });
  cancelPendingReveal = stop;
}

function flashRow(row: HTMLElement) {
  const reduceMotion = window.matchMedia(
    "(prefers-reduced-motion: reduce)",
  ).matches;
  row.scrollIntoView({
    block: "center",
    behavior: reduceMotion ? "auto" : "smooth",
  });
  row.classList.remove("setting-row-flash");
  void row.offsetWidth; // Restarts the flash when the same row is picked again.
  row.classList.add("setting-row-flash");
  row.addEventListener(
    "animationend",
    () => row.classList.remove("setting-row-flash"),
    { once: true },
  );
}
