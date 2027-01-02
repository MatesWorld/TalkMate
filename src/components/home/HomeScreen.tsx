import React, {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
} from "react";
import { listen } from "@tauri-apps/api/event";
import { useTranslation } from "react-i18next";
import {
  commands,
  events,
  type ClipboardEntry,
  type HistoryEntry,
  type HistoryUpdatePayload,
} from "@/bindings";
import { useSettings } from "@/hooks/useSettings";
import { useOsType } from "@/hooks/useOsType";
import { useDictationReadiness } from "@/hooks/useDictationReadiness";
import { usePaused } from "@/hooks/usePaused";
import { primaryShortcut } from "@/lib/shortcuts";
import { formatKeyCombination } from "@/lib/utils/keyboard";
import AccessibilityPermissions from "../AccessibilityPermissions";
import {
  TranscriptList,
  recentTime,
  type RecentEntry,
  type RecentFilter,
} from "./TranscriptList";
import {
  deleteKey,
  deleteWithUndo,
  useDeleted,
  useHiddenDeletes,
} from "@/lib/undoDelete";
import { HomeStatsColumn } from "./StatsColumn";
import backdropHome from "@/assets/backdrops/backdrop-home.png";

const PAGE_SIZE = 30;
// The backend's largest page: a refresh reloads what was on screen, up to this.
const REFRESH_LIMIT = 100;
const SEARCH_DEBOUNCE_MS = 250;
const SEARCH_LIMIT = 50;
const EMPTY_ENTRIES: HistoryEntry[] = [];

/** Keycap glyphs for modifier keys on macOS; other keys use their name. */
const MAC_KEY_GLYPHS: Record<string, string> = {
  option: "⌥",
  alt: "⌥",
  command: "⌘",
  cmd: "⌘",
  super: "⌘",
  shift: "⇧",
  ctrl: "⌃",
  control: "⌃",
  fn: "fn",
};

/** Keycap chip on the night band: the shared KeyCap's shape in white. */
const KeyCap: React.FC<{ children: React.ReactNode }> = ({ children }) => (
  <kbd className="inline-flex min-w-6 h-6 items-center justify-center rounded-xs border border-white/[0.22] bg-white/[0.12] px-1.5 font-sans text-xs font-medium text-text-on-ink">
    {children}
  </kbd>
);

/** The one action of a hero that can't listen: Resume or Retry. */
const HeroButton: React.FC<{
  onClick: () => Promise<void>;
  children: React.ReactNode;
}> = ({ onClick, children }) => (
  <button
    type="button"
    onClick={() => void onClick()}
    className="self-start cursor-pointer rounded-md border border-white/60 px-5 py-1.5 text-button text-text-on-ink transition-[background-color,scale] duration-100 hover:bg-white/10 active:scale-[0.97]"
  >
    {children}
  </button>
);

// Show the speaking instruction whenever TalkMate can listen.
const HeroCard = memo(function HeroCard({
  paused,
  onResume,
}: {
  paused: boolean;
  onResume: () => Promise<void>;
}) {
  const { t } = useTranslation();
  const { settings } = useSettings();
  const osType = useOsType();
  const { status, retry } = useDictationReadiness();
  // The user can speak while the models get ready: a dictation waits for
  // them once it stops. Only a failure, or a pause, keeps TalkMate from
  // listening. Home has no pause banner, so the hero says so and offers Resume.
  const listening = status !== "failed" && !paused;

  const primary = primaryShortcut(settings);
  const binding = primary?.binding.current_binding ?? "";

  const parts = binding
    ? binding.split("+").map((part) => {
        // Keep the side shown in setup. Right Alt isn't the Windows default.
        const name = formatKeyCombination(part, osType);
        const base = part
          .trim()
          .toLowerCase()
          .replace(/_(left|right)$/, "");
        return {
          name,
          glyph: (osType === "macos" && MAC_KEY_GLYPHS[base]) || name,
        };
      })
    : [];
  const single = parts.length === 1 ? parts[0] : null;

  // The words name the key only when its keycap shows a symbol: "Hold the
  // Option ⌥ key and speak", but "Hold the Alt key and speak". Multi-key combos
  // let the keycaps carry the names: "Press ⌘ ⇧ Space and speak".
  const key =
    single && single.glyph.toLowerCase() !== single.name.toLowerCase()
      ? single.name
      : "";
  const prefix = (
    single
      ? primary?.binding.double_tap
        ? t("home.hero.doubleTap", { key })
        : primary?.holds
          ? t("home.hero.hold", { key })
          : t("home.hero.press", { key })
      : t("home.hero.pressCombo")
  ).trim();
  const suffix = single
    ? t("home.hero.andSpeak")
    : t("home.hero.comboAndSpeak");

  return (
    <div className="on-ink relative overflow-hidden rounded-xl min-h-[230px] flex items-center bg-night">
      <img
        src={backdropHome}
        alt=""
        className="absolute inset-0 w-full h-full object-cover"
      />
      <div className="absolute inset-0 backdrop-scrim" />
      <div className="relative flex flex-col gap-5 px-[38px] py-[34px]">
        <h2 aria-live="polite" className="text-heading-1 text-text-on-ink">
          {listening ? (
            <>
              {/* The product's name is never translated. */}
              {/* eslint-disable-next-line i18next/no-literal-string */}
              <span>TalkMate</span>
              <span>{t("home.hero.readyToListen")}</span>
            </>
          ) : paused ? (
            <span>{t("pause.title")}</span>
          ) : (
            <span>{t("modelReadiness.failed")}</span>
          )}
        </h2>
        {paused && (
          <HeroButton onClick={onResume}>{t("pause.resume")}</HeroButton>
        )}
        {!listening && !paused && (
          <HeroButton onClick={retry}>{t("modelReadiness.retry")}</HeroButton>
        )}
        {listening && parts.length > 0 && (
          <p className="flex items-center gap-2 text-body-sm text-text-on-ink/[0.72]">
            <span>{prefix}</span>
            {parts.map((part) => (
              <KeyCap key={part.name}>{part.glyph}</KeyCap>
            ))}
            <span>{suffix}</span>
          </p>
        )}
      </div>
    </div>
  );
});

function useClipboardEntries() {
  const os = useOsType();
  const [copies, setCopies] = useState<ClipboardEntry[]>([]);
  useEffect(() => {
    if (os === "linux") return;
    let revision = 0;
    let active = true;
    const refresh = async () => {
      if (!active) return;
      const request = ++revision;
      const items = await commands.getClipboardEntries().catch(() => null);
      if (active && request === revision && Array.isArray(items))
        setCopies(items);
    };
    const unlisten = listen("clipboard-changed", refresh);
    void unlisten.then(refresh);
    return () => {
      active = false;
      void unlisten.then((stop) => stop());
    };
  }, [os]);
  useDeleted("clipboard", (id) =>
    setCopies((list) => list.filter((copy) => copy.id !== id)),
  );
  return copies;
}

export const HomeScreen: React.FC = () => {
  const { t } = useTranslation();
  const { paused, resume } = usePaused();
  const [entries, setEntries] = useState<HistoryEntry[]>([]);
  const [searchResults, setSearchResults] = useState<{
    query: string;
    entries: HistoryEntry[];
  } | null>(null);
  const [searchQuery, setSearchQuery] = useState("");
  const [filter, setFilter] = useState<RecentFilter>("all");
  const clipboardOnly = filter === "clipboard";
  const supportsClipboard = useOsType() !== "linux";
  // Bumped to run an open search again: after a sync, or a local change that
  // its reply on the way would undo.
  const [searchRun, setSearchRun] = useState(0);
  const [hasMore, setHasMore] = useState(true);
  // Only the first load hides the list. A refresh keeps it on screen.
  const [loading, setLoading] = useState(true);
  const sentinelRef = useRef<HTMLDivElement>(null);
  const entriesRef = useRef<HistoryEntry[]>([]);
  // Each refresh starts a new list. Replies for an older list are dropped.
  const listRequest = useRef(0);
  const pageLoading = useRef(false);
  const refreshing = useRef(false);
  // Requests started before cleanup can finish after its event. Expiration is
  // permanent for an ID, so apply it to every incoming row as well.
  const expiredRecordingIds = useRef(new Set<number>());
  const clearExpiredAudio = useCallback(
    (list: HistoryEntry[]) =>
      list.map((entry) =>
        expiredRecordingIds.current.has(entry.id)
          ? { ...entry, file_name: "" }
          : entry,
      ),
    [],
  );

  useEffect(() => {
    entriesRef.current = entries;
  }, [entries]);

  // With no cursor, (re)loads the list from the top; a refresh always starts.
  // With a cursor, adds the next page, one at a time and never during a refresh.
  const loadPage = useCallback(
    async (cursor?: number) => {
      const isFirstPage = cursor === undefined;
      if (!isFirstPage && pageLoading.current) return;
      const request = isFirstPage ? ++listRequest.current : listRequest.current;
      pageLoading.current = true;
      refreshing.current = isFirstPage;
      // Reload as many rows as are on screen, so the reader keeps their place.
      const limit = isFirstPage
        ? Math.min(
            Math.max(PAGE_SIZE, entriesRef.current.length),
            REFRESH_LIMIT,
          )
        : PAGE_SIZE;

      try {
        const result = await commands.getHistoryEntries(cursor ?? null, limit);
        if (request !== listRequest.current) return;
        if (result.status === "ok") {
          const { has_more } = result.data;
          const newEntries = clearExpiredAudio(result.data.entries);
          setEntries((prev) =>
            isFirstPage ? newEntries : [...prev, ...newEntries],
          );
          setHasMore(has_more);
        } else {
          console.error("Failed to load history entries:", result.error);
        }
      } catch (error) {
        console.error("Failed to load history entries:", error);
      } finally {
        if (request === listRequest.current) {
          pageLoading.current = false;
          refreshing.current = false;
          setLoading(false);
        }
      }
    },
    [clearExpiredAudio],
  );

  useEffect(() => {
    loadPage();
  }, [loadPage]);

  // Debounced backend search while a query is present.
  useEffect(() => {
    const query = searchQuery.trim();
    if (!query || clipboardOnly) {
      setSearchResults(null);
      return;
    }
    // A newer query or sync cancels this one. The old results stay until then.
    let cancelled = false;
    const timer = setTimeout(async () => {
      try {
        const result = await commands.searchHistoryEntries(query, SEARCH_LIMIT);
        if (result.status === "error") throw new Error(result.error);
        if (!cancelled)
          setSearchResults({ query, entries: clearExpiredAudio(result.data) });
      } catch (error) {
        if (cancelled) return;
        setSearchResults(null);
        console.error("Failed to search history:", error);
      }
    }, SEARCH_DEBOUNCE_MS);
    return () => {
      cancelled = true;
      clearTimeout(timer);
    };
  }, [searchQuery, searchRun, clearExpiredAudio, clipboardOnly]);

  // A dictation added, changed or deleted here is newer than a list or search
  // reply still on its way. Drop that reply and ask again, so it cannot undo
  // the change or bring a deleted dictation back.
  const askAgain = useCallback(() => {
    if (refreshing.current) void loadPage();
    else if (pageLoading.current) {
      // The next page: the sentinel asks for it again once `entries` changes.
      listRequest.current += 1;
      pageLoading.current = false;
    }
    setSearchRun((run) => run + 1);
  }, [loadPage]);

  const isSearching = searchQuery.trim().length > 0;

  // Infinite scroll via IntersectionObserver
  useEffect(() => {
    if (loading || clipboardOnly) return;
    const sentinel = sentinelRef.current;
    if (!sentinel || !hasMore) return;

    const observer = new IntersectionObserver(
      (observerEntries) => {
        if (observerEntries[0].isIntersecting) {
          const lastEntry = entriesRef.current[entriesRef.current.length - 1];
          if (lastEntry) loadPage(lastEntry.id);
        }
      },
      { threshold: 0 },
    );
    observer.observe(sentinel);
    return () => observer.disconnect();
    // `isSearching` unmounts the sentinel and mounts a fresh node when it
    // clears; without it here the observer would keep watching the detached
    // one and infinite scroll would stop after a search. `entries` observes
    // again after each change, so a sentinel still in view loads the next page,
    // including one skipped while a refresh was running.
  }, [loading, hasMore, loadPage, isSearching, entries, clipboardOnly]);

  const removeEntry = useCallback(
    (id: string) => {
      askAgain();
      const gone = (list: HistoryEntry[]) =>
        list.filter((entry) => String(entry.id) !== id);
      setEntries(gone);
      setSearchResults((prev) =>
        prev ? { ...prev, entries: gone(prev.entries) } : prev,
      );
    },
    [askAgain],
  );

  // Live updates from the transcription pipeline.
  useEffect(() => {
    const unlisten = events.historyUpdatePayload.listen((event) => {
      const payload: HistoryUpdatePayload = event.payload;
      if (payload.action === "added" || payload.action === "updated")
        askAgain();
      if (payload.action === "added") {
        setEntries((prev) => [
          payload.entry,
          ...prev.filter((entry) => entry.id !== payload.entry.id),
        ]);
      } else if (payload.action === "updated") {
        const apply = (list: HistoryEntry[]) =>
          list.map((e) => (e.id === payload.entry.id ? payload.entry : e));
        setEntries(apply);
        setSearchResults((prev) =>
          prev ? { ...prev, entries: apply(prev.entries) } : prev,
        );
      }
      if (payload.action === "recordings_expired") {
        payload.ids.forEach((id) => expiredRecordingIds.current.add(id));
        setEntries(clearExpiredAudio);
        setSearchResults((prev) =>
          prev ? { ...prev, entries: clearExpiredAudio(prev.entries) } : prev,
        );
      }
      // Sync can add, change and remove rows anywhere in the list.
      if (payload.action === "synced") {
        void loadPage();
        setSearchRun((run) => run + 1);
      }
      // A delete can commit in the Bar’s separate Undo window.
      if (payload.action === "deleted") removeEntry(String(payload.id));
    });
    return () => {
      unlisten.then((fn) => fn());
    };
  }, [clearExpiredAudio, loadPage, askAgain, removeEntry]);

  // The dictation leaves the list at once, and is deleted, with its
  // recording, when its toast ends.
  const hidden = useHiddenDeletes();
  useDeleted("dictation", removeEntry);
  const listed = isSearching
    ? (searchResults?.entries ?? EMPTY_ENTRIES)
    : entries;
  const copies = useClipboardEntries();
  const query = clipboardOnly
    ? searchQuery.trim()
    : isSearching
      ? (searchResults?.query ?? searchQuery.trim())
      : "";
  const shown = useMemo(() => {
    const items: RecentEntry[] =
      filter === "clipboard"
        ? []
        : listed.filter(
            (entry) => !hidden.has(deleteKey("dictation", entry.id)),
          );
    if (filter === "dictation") return items;
    // Older copies belong among the dictations on later pages. Keep the
    // pagination cursor tied to dictations even when every row is a copy.
    const oldest =
      filter === "all" && !isSearching && hasMore && listed.length
        ? recentTime(listed[listed.length - 1])
        : -Infinity;
    const needle = query.toLocaleLowerCase();
    for (const copy of copies) {
      if (copy.copiedAt < oldest || hidden.has(deleteKey("clipboard", copy.id)))
        continue;
      if (needle && !copy.text.toLocaleLowerCase().includes(needle)) continue;
      items.push(copy);
    }
    return items.sort((a, b) => recentTime(b) - recentTime(a));
  }, [listed, copies, hidden, hasMore, isSearching, query, filter]);
  const deleteEntry = useCallback(
    async (id: number | string) =>
      deleteWithUndo({
        key: deleteKey(typeof id === "string" ? "clipboard" : "dictation", id),
        title:
          typeof id === "string"
            ? t("talkmateBar.clipboardDeleted")
            : t("settings.history.deleted"),
        undo: t("talkmateUi.common.undo"),
        run: async () => {
          if (typeof id === "string") {
            const result = await commands.deleteClipboardEntry(id);
            return result.status === "ok"
              ? null
              : t("settings.history.deleteError");
          }
          const result = await commands
            .deleteHistoryEntry(id)
            .catch(() => null);
          if (result?.status === "ok") return null;
          loadPage();
          return t("settings.history.deleteError");
        },
      }),
    [loadPage, t],
  );

  return (
    <div className="flex flex-col pt-[38px] px-11 max-[1099px]:px-6 pb-12 text-start">
      <div className="empty:hidden pb-4">
        <AccessibilityPermissions />
      </div>
      <div className="flex items-start gap-6">
        <div className="flex-1 min-w-0">
          <HeroCard paused={paused} onResume={resume} />
          {!loading && (
            <TranscriptList
              paused={paused}
              entries={shown}
              filter={filter}
              onFilter={supportsClipboard ? setFilter : undefined}
              highlightQuery={query}
              searchQuery={searchQuery}
              onSearchChange={setSearchQuery}
              isSearching={isSearching}
              onDelete={deleteEntry}
              sentinelRef={sentinelRef}
            />
          )}
        </div>
        <HomeStatsColumn />
      </div>
    </div>
  );
};
