import { EmptyState } from "../shared/pageChrome";
import { fieldChrome } from "../shared/dialogChrome";
import React, { memo, useEffect, useMemo, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import {
  ClipboardIcon,
  HistoryIcon,
  DocOnDocIcon,
  FilterIcon,
  MagnifyingGlassIcon,
  MicNavIcon,
  MoreVerticalIcon,
  NotesIcon,
  PlayIcon,
  RetryIcon,
  SparklesIcon,
  SpinnerIcon,
  StopIcon,
  TrashIcon,
  UndoIcon,
} from "../icons/sf";
import { toast } from "@ui-sdk/react/toast";
import { commands, type ClipboardEntry, type HistoryEntry } from "@/bindings";
import { convertFileSrc } from "@tauri-apps/api/core";
import {
  Menu,
  MenuDivider,
  MenuItem,
  MenuPanel,
  MenuRadioGroup,
  MenuRadioItem,
  MenuTrigger,
} from "../ui/Menu";
import { copyDictation } from "@/lib/screenshots";
import { copyWithToast } from "@/lib/copyToast";
import {
  MarkedText,
  ScreenshotStack,
  ScreenshotViewer,
} from "./ScreenshotViewer";

export type RecentEntry = HistoryEntry | ClipboardEntry;
const recentFilters = ["all", "clipboard", "dictation"] as const;
export type RecentFilter = (typeof recentFilters)[number];

export const recentTime = (entry: RecentEntry) =>
  "copiedAt" in entry ? entry.copiedAt : entry.timestamp * 1000;

interface TranscriptListProps {
  paused: boolean;
  entries: RecentEntry[];
  filter: RecentFilter;
  onFilter?: (filter: RecentFilter) => void;
  searchQuery: string;
  /** Query that produced the displayed results, which may lag behind typing. */
  highlightQuery?: string;
  onSearchChange: (query: string) => void;
  isSearching: boolean;
  onDelete: (id: number | string) => Promise<void>;
  /** Sentinel rendered after the list for infinite scroll (hidden in search). */
  sentinelRef: React.RefObject<HTMLDivElement | null>;
}

/** Local YYYY-MM-DD key for grouping entries by day. */
const dayKey = (timestamp: number) => {
  const d = new Date(timestamp);
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

/** An entry has a raw transcript worth toggling to when AI cleanup ran. */
const hasRawTranscript = (entry: HistoryEntry) =>
  entry.post_process_requested &&
  entry.post_processed_text !== null &&
  entry.transcription_text.trim().length > 0;

const FilterMenu: React.FC<{
  filter: RecentFilter;
  onChange: (value: RecentFilter) => void;
}> = ({ filter, onChange }) => {
  const { t } = useTranslation();
  const titles = {
    all: t("home.all"),
    clipboard: t("talkmateBar.clipboard"),
    dictation: t("home.dictationFilter"),
  };
  const label = t("home.filter");
  return (
    <Menu>
      <MenuTrigger
        aria-label={label}
        aria-description={titles[filter]}
        data-tip={filter === "all" ? label : titles[filter]}
        className={`flex size-8 shrink-0 cursor-pointer items-center justify-center rounded-md transition-[color,background-color,scale] duration-100 active:scale-[0.94] ${filter === "all" ? "text-text-muted hover:bg-overlay-hover hover:text-text-primary data-open:bg-surface-hover-tile" : "bg-action text-action-text hover:bg-action-pressed"}`}
      >
        <FilterIcon />
      </MenuTrigger>
      <MenuPanel label={label}>
        <MenuRadioGroup value={filter} onValueChange={onChange}>
          {recentFilters.map((kind) => (
            <MenuRadioItem key={kind} value={kind}>
              {titles[kind]}
            </MenuRadioItem>
          ))}
        </MenuRadioGroup>
      </MenuPanel>
    </Menu>
  );
};

const SearchInput: React.FC<{
  value: string;
  onChange: (value: string) => void;
}> = ({ value, onChange }) => {
  const { t } = useTranslation();
  return (
    <label
      className={`flex h-8 items-center gap-2 px-2.5 text-text-muted ${fieldChrome}`}
    >
      <MagnifyingGlassIcon />
      <input
        type="text"
        value={value}
        onChange={(e) => onChange(e.target.value)}
        placeholder={t("home.searchPlaceholder")}
        aria-label={t("home.searchPlaceholder")}
        className="bg-transparent text-body-sm text-text-primary outline-none placeholder:text-text-muted w-[142px]"
      />
    </label>
  );
};

/** The quiet 32pt icon tile from the native app's row chrome. */
const QuietIconButton: React.FC<{
  title: string;
  destructive?: boolean;
  disabled?: boolean;
  onClick: () => void;
  children: React.ReactNode;
}> = ({ title, destructive, disabled, onClick, children }) => (
  <button
    onClick={onClick}
    disabled={disabled}
    data-tip={title}
    aria-label={title}
    className={`w-8 h-8 flex items-center justify-center rounded-md cursor-pointer transition-[color,background-color,scale] duration-100 active:scale-[0.94] disabled:cursor-not-allowed disabled:opacity-40 disabled:active:scale-100 ${
      destructive
        ? "text-text-muted hover:text-error hover:bg-error-soft"
        : "text-text-muted hover:text-accent hover:bg-surface-hover-tile"
    }`}
  >
    {children}
  </button>
);

/** The row's "more" menu. Its popup sits on the page's root, outside the
    transcript rows' paint containment. */
const TranscriptActionsMenu: React.FC<{ children: React.ReactNode }> = ({
  children,
}) => {
  const { t } = useTranslation();
  return (
    <Menu>
      <MenuTrigger
        data-tip={t("home.moreActions")}
        aria-label={t("home.moreActions")}
        className="w-8 h-8 flex items-center justify-center rounded-md cursor-pointer text-text-muted hover:text-accent hover:bg-surface-hover-tile transition-[color,background-color,scale] duration-100 active:scale-[0.94] data-open:bg-surface-hover-tile"
      >
        <MoreVerticalIcon />
      </MenuTrigger>
      <MenuPanel
        label={t("home.moreActions")}
        width="max-content"
        tall
        container={document.body}
      >
        {children}
      </MenuPanel>
    </Menu>
  );
};

const MenuAction: React.FC<{
  label: string;
  destructive?: boolean;
  disabled?: boolean;
  keepOpen?: boolean;
  onClick: () => void;
  children: React.ReactNode;
}> = ({ label, destructive, disabled, keepOpen, onClick, children }) => (
  <MenuItem
    disabled={disabled}
    closeOnSelect={!keepOpen}
    onSelect={onClick}
    className={`justify-start ${destructive ? "text-error data-highlighted:bg-error-soft" : ""}`}
  >
    {children}
    <span>{label}</span>
  </MenuItem>
);

interface RowActions {
  toggleRaw: (id: number, currentlyRaw: boolean) => void;
  remove: (id: number | string) => Promise<void>;
  play: (id: number) => Promise<void>;
  retry: (id: number) => Promise<void>;
}

// A new dictation or page leaves the other rows as they are, so every prop
// stays the same until its own row changes.
const TranscriptRow = memo(function TranscriptRow({
  entry,
  searchPattern,
  timeFormatter,
  rawShown,
  playing,
  retrying,
  retryDisabled,
  actions,
}: {
  entry: RecentEntry;
  searchPattern: RegExp | null;
  timeFormatter: Intl.DateTimeFormat;
  rawShown: boolean;
  playing: boolean;
  retrying: boolean;
  retryDisabled: boolean;
  /** The list's latest actions, read when one is used. */
  actions: React.RefObject<RowActions>;
}) {
  const { t, i18n } = useTranslation();
  // The screenshot shown large, while the viewer is open.
  const [viewing, setViewing] = useState<number | null>(null);
  const clipboard = "copiedAt" in entry;
  const shots = clipboard ? [] : (entry.screenshots ?? []);
  const hasAudio = !clipboard && !!entry.file_name;

  // The cleaned text is the entry's final text; "Undo AI Edit" swaps the raw
  // transcript into view without touching the stored entry.
  const text = clipboard
    ? entry.text
    : rawShown
      ? entry.transcription_text
      : (entry.post_processed_text ?? entry.transcription_text);
  const time = timeFormatter.format(new Date(recentTime(entry)));

  const copy = () => void copyWithToast(() => copyDictation(text, shots));

  const saveToNotes = async () => {
    const result = await commands
      .saveDictationToNotes(
        text,
        shots.map((shot) => shot.id),
      )
      .catch(() => null);
    if (result?.status === "ok") toast.success(t("home.savedToNotes"));
    else toast.error(t("talkmateUi.fallback.saveFailed"));
  };

  const highlight = (part: string) =>
    searchPattern
      ? part.split(searchPattern).map((piece, index) =>
          index % 2 === 1 ? (
            <mark
              key={index}
              className="bg-highlight text-text-on-highlight font-semibold rounded-sm"
            >
              {piece}
            </mark>
          ) : (
            piece
          ),
        )
      : part;

  const remove = async () => {
    try {
      await actions.current.remove(entry.id);
    } catch (error) {
      console.error("Failed to delete entry:", error);
      toast.error(t("settings.history.deleteError"));
    }
  };

  return (
    <div className="group flex items-start gap-4 ps-4 pe-2 py-[18px] min-h-[60px] hover:bg-surface-hover transition-colors first:rounded-t-[11px] last:rounded-b-[11px] [content-visibility:auto] [contain-intrinsic-size:auto_60px]">
      <span className="flex items-center gap-1.5 w-[84px] shrink-0 pt-0.5 text-small font-medium tabular-nums text-text-muted">
        <span
          role="img"
          aria-label={
            clipboard ? t("talkmateBar.clipboard") : t("sidebar.dictation")
          }
        >
          {clipboard ? <ClipboardIcon size={14} /> : <MicNavIcon size={14} />}
        </span>
        {time}
      </span>
      <p className="flex-1 min-w-0 text-body-md text-text-primary select-text cursor-text whitespace-pre-wrap break-words">
        {clipboard ? (
          highlight(text)
        ) : text ? (
          <MarkedText
            text={text}
            shots={shots}
            onOpen={setViewing}
            renderText={highlight}
            chipClassName="text-supporting"
          />
        ) : (
          t("settings.history.noTranscript")
        )}
      </p>
      {shots.length > 0 && (
        <ScreenshotStack shots={shots} onOpen={() => setViewing(0)} />
      )}
      {viewing !== null && shots.length > 0 && (
        <ScreenshotViewer
          text={text}
          shots={shots}
          when={new Intl.DateTimeFormat(i18n.language, {
            dateStyle: "medium",
            timeStyle: "short",
          }).format(new Date(recentTime(entry)))}
          index={Math.min(viewing, shots.length - 1)}
          onIndexChange={setViewing}
          onClose={() => setViewing(null)}
        />
      )}
      <div className="flex items-center shrink-0 -my-1">
        {!clipboard && hasRawTranscript(entry) && (
          <QuietIconButton
            title={rawShown ? t("home.redoAiEdit") : t("home.undoAiEdit")}
            onClick={() => actions.current.toggleRaw(entry.id, rawShown)}
          >
            {rawShown ? <SparklesIcon /> : <UndoIcon />}
          </QuietIconButton>
        )}
        <QuietIconButton
          title={
            clipboard
              ? t("talkmateUi.common.copy")
              : t("settings.history.copyToClipboard")
          }
          disabled={!text.trim() && !shots.length}
          onClick={copy}
        >
          <DocOnDocIcon />
        </QuietIconButton>
        <TranscriptActionsMenu>
          {hasAudio && (
            <>
              <MenuAction
                label={t("settings.history.retranscribe")}
                keepOpen
                onClick={() => void actions.current.retry(entry.id)}
                disabled={retryDisabled}
              >
                {retrying ? (
                  <SpinnerIcon className="animate-spin" />
                ) : (
                  <RetryIcon />
                )}
              </MenuAction>
              <MenuAction
                label={t(
                  playing
                    ? "settings.history.stopAudio"
                    : "settings.history.playAudio",
                )}
                keepOpen
                onClick={() => void actions.current.play(entry.id)}
              >
                {playing ? <StopIcon /> : <PlayIcon />}
              </MenuAction>
            </>
          )}
          {(text.trim() || shots.length > 0) && (
            <MenuAction
              label={t("talkmateUi.fallback.saveToNotes")}
              onClick={() => void saveToNotes()}
            >
              <NotesIcon size={16} />
            </MenuAction>
          )}
          {(hasAudio || text.trim() || shots.length > 0) && <MenuDivider />}
          <MenuAction
            label={
              clipboard
                ? t("talkmateUi.common.delete")
                : t("settings.history.delete")
            }
            destructive
            disabled={retrying}
            onClick={remove}
          >
            <TrashIcon size={16} />
          </MenuAction>
        </TranscriptActionsMenu>
      </div>
    </div>
  );
});

/** Shared by the fixed search header and the remaining day groups. */
const TranscriptHeading: React.FC<{
  timestamp?: number;
  isSearching: boolean;
}> = ({ timestamp, isSearching }) => {
  const { t, i18n } = useTranslation();
  const today = dayKey(Date.now());
  const yesterday = new Date();
  yesterday.setDate(yesterday.getDate() - 1);
  const key = timestamp === undefined ? today : dayKey(timestamp);
  const label = isSearching
    ? t("home.results")
    : key === today
      ? t("home.today")
      : key === dayKey(yesterday.getTime())
        ? t("home.yesterday")
        : new Intl.DateTimeFormat(i18n.language, {
            month: "long",
            day: "numeric",
            year: "numeric",
          }).format(new Date(timestamp!));
  return <h2 className="text-eyebrow text-text-muted">{label}</h2>;
};

export const TranscriptList: React.FC<TranscriptListProps> = ({
  searchQuery,
  highlightQuery = searchQuery.trim(),
  onSearchChange,
  onFilter,
  ...resultsProps
}) => (
  <div className="flex flex-col pt-8">
    {/* Shown once there's history. A search keeps it, whatever it finds. */}
    {(resultsProps.entries.length > 0 ||
      searchQuery !== "" ||
      resultsProps.filter !== "all") && (
      <div className="flex items-center justify-between min-h-[26px] mb-3">
        <TranscriptHeading
          timestamp={
            resultsProps.entries.length
              ? recentTime(resultsProps.entries[0])
              : undefined
          }
          isSearching={resultsProps.isSearching}
        />
        <div className="flex items-center gap-2 ms-auto">
          {onFilter && (
            <FilterMenu filter={resultsProps.filter} onChange={onFilter} />
          )}
          <SearchInput value={searchQuery} onChange={onSearchChange} />
        </div>
      </div>
    )}
    <TranscriptResults {...resultsProps} highlightQuery={highlightQuery} />
  </div>
);

// Typing updates only the input; rows update when a search response arrives.
const TranscriptResults = memo(function TranscriptResults({
  paused,
  entries,
  highlightQuery,
  isSearching,
  filter,
  onDelete,
  sentinelRef,
}: Omit<
  TranscriptListProps,
  "searchQuery" | "onSearchChange" | "highlightQuery" | "onFilter"
> & { highlightQuery: string }) {
  const { t, i18n } = useTranslation();
  const [rawShownOverrides, setRawShownOverrides] = useState(
    new Map<number, { query: string; shown: boolean }>(),
  );
  const timeFormatter = useMemo(
    () =>
      new Intl.DateTimeFormat(i18n.language, {
        hour: "numeric",
        minute: "2-digit",
      }),
    [i18n.language],
  );
  const searchPattern = useMemo(
    () =>
      highlightQuery
        ? new RegExp(
            `(${highlightQuery.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")})`,
            "gi",
          )
        : null,
    [highlightQuery],
  );
  const matches = (text: string) =>
    searchPattern !== null && text.search(searchPattern) !== -1;

  const audioRef = useRef<HTMLAudioElement | null>(null);
  const playbackGeneration = useRef(0);
  const [playingId, setPlayingId] = useState<number | null>(null);
  const [retryingId, setRetryingId] = useState<number | null>(null);
  const retryActive = useRef(false);

  const stopPlayback = () => {
    playbackGeneration.current += 1;
    audioRef.current?.pause();
    audioRef.current = null;
    setPlayingId(null);
  };

  useEffect(
    () => () => {
      playbackGeneration.current += 1;
      audioRef.current?.pause();
      audioRef.current = null;
    },
    [],
  );

  useEffect(() => {
    if (
      playingId !== null &&
      !entries.some(
        (entry) =>
          "file_name" in entry && entry.id === playingId && entry.file_name,
      )
    )
      stopPlayback();
  }, [entries, playingId]);

  const play = async (id: number) => {
    const wasPlaying = playingId === id;
    stopPlayback();
    if (wasPlaying) return;
    const generation = playbackGeneration.current;
    setPlayingId(id);
    try {
      const audio = new Audio(convertFileSrc(`${id}.wav`, "talkmate-media"));
      audioRef.current = audio;
      audio.onended = () => {
        if (generation === playbackGeneration.current) stopPlayback();
      };
      audio.onerror = () => {
        if (generation !== playbackGeneration.current) return;
        stopPlayback();
        toast.error(t("settings.history.audioError"));
      };
      await audio.play();
    } catch (error) {
      if (generation !== playbackGeneration.current) return;
      stopPlayback();
      console.error("Recording playback failed:", error);
      toast.error(t("settings.history.audioError"));
    }
  };

  const retry = async (id: number) => {
    if (retryActive.current) return;
    retryActive.current = true;
    setRetryingId(id);
    try {
      const result = await commands.retryHistoryTranscription(id);
      if (result.status === "error") {
        const reason =
          result.error === "No speech detected"
            ? t("settings.history.noSpeech")
            : result.error;
        toast.error(t("settings.history.retryError", { reason }));
        return;
      }
      setRawShownOverrides((previous) => {
        const next = new Map(previous);
        next.delete(id);
        return next;
      });
    } catch (error) {
      toast.error(t("settings.history.retryError", { reason: String(error) }));
    } finally {
      retryActive.current = false;
      setRetryingId(null);
    }
  };

  const toggleRaw = (id: number, currentlyRaw: boolean) => {
    setRawShownOverrides((previous) =>
      new Map(previous).set(id, {
        query: highlightQuery,
        shown: !currentlyRaw,
      }),
    );
  };

  const remove = async (id: number | string) => {
    if (playingId === id) stopPlayback();
    await onDelete(id);
  };

  const actions = useRef<RowActions>({ toggleRaw, remove, play, retry });
  actions.current = { toggleRaw, remove, play, retry };

  // Group consecutive entries (already newest-first) by local day.
  const groups: { key: string; items: RecentEntry[] }[] = [];
  for (const entry of entries) {
    const key = isSearching ? "results" : dayKey(recentTime(entry));
    const last = groups[groups.length - 1];
    if (last && last.key === key) {
      last.items.push(entry);
    } else {
      groups.push({
        key,
        items: [entry],
      });
    }
  }

  return (
    <div className="flex flex-col">
      {groups.length === 0 && (
        <EmptyState
          title={
            isSearching
              ? t("home.noResults")
              : filter === "dictation"
                ? t("settings.history.empty")
                : filter === "clipboard"
                  ? t("home.noClipboard")
                  : t("talkmateBar.noRecent")
          }
          icon={
            isSearching
              ? undefined
              : filter === "clipboard"
                ? ClipboardIcon
                : filter === "dictation"
                  ? MicNavIcon
                  : HistoryIcon
          }
        />
      )}
      {groups.map((group, i) => (
        <div key={group.key} className={i === 0 ? undefined : "pt-[26px]"}>
          {i > 0 && (
            <div className="flex items-center min-h-[26px] mb-3">
              <TranscriptHeading
                timestamp={recentTime(group.items[0])}
                isSearching={isSearching}
              />
            </div>
          )}
          {/* Rows round their own end corners. Menus render in a portal. */}
          <div className="rounded-lg border border-border bg-surface divide-y divide-border">
            {group.items.map((entry) => {
              // Search covers both versions. Reveal a raw-only match by default.
              const override =
                "copiedAt" in entry
                  ? undefined
                  : rawShownOverrides.get(entry.id);
              const rawShown =
                (override?.query === highlightQuery
                  ? override.shown
                  : undefined) ??
                (!("copiedAt" in entry) &&
                  hasRawTranscript(entry) &&
                  !matches(entry.post_processed_text ?? "") &&
                  matches(entry.transcription_text));
              return (
                <TranscriptRow
                  key={`${typeof entry.id === "string" ? "clipboard" : "dictation"}:${entry.id}`}
                  entry={entry}
                  searchPattern={searchPattern}
                  timeFormatter={timeFormatter}
                  rawShown={rawShown}
                  playing={playingId === entry.id}
                  retrying={retryingId === entry.id}
                  retryDisabled={paused || retryingId !== null}
                  actions={actions}
                />
              );
            })}
          </div>
        </div>
      ))}
      {!isSearching && filter !== "clipboard" && (
        <div ref={sentinelRef} className="h-1" />
      )}
    </div>
  );
});
