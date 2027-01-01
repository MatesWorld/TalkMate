import React, { useCallback, useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { listen } from "@tauri-apps/api/event";
import { toast } from "@ui-sdk/react/toast";
import { commands, type Note } from "@/bindings";
import {
  ArrowLeftIcon,
  ComposeIcon,
  MagnifyingGlassIcon,
  NotesIcon,
} from "../icons/sf";
import {
  deleteKey,
  deleteWithUndo,
  useDeleted,
  useHiddenDeletes,
} from "../../lib/undoDelete";
import { fieldChrome } from "../shared/dialogChrome";
import {
  CollectionPage,
  CollectionRow,
  EmptyState,
  GrowingRows,
  PageHeader,
  RowCard,
  SearchRow,
  sortCollection,
  type SortOrder,
} from "../shared/pageChrome";
import { PromoReopenChip } from "../shared/PromoSlab";
import { NoteEditor } from "./NoteEditor";
import {
  forget,
  listenStored,
  loadNotes,
  newNoteKey,
  noteKey,
  storedId,
  useUnsaved,
  writesDone,
} from "./noteDrafts";
import { NotesPromoBanner } from "./NotesPromoBanner";
import { formatNoteDay, formatNoteTime } from "./noteDates";
import { noteSummary } from "./noteText";

/** Backend event after the overlay saves a dictation to Notes. Edits made on
    this page update the list directly. */
const NOTES_CHANGED_EVENT = "notes-changed";

/**
 * The open note. `key` names the editor instance and stays put when a new
 * note gets its id on first save, so the editor is not remounted mid-typing.
 * `starter` is what a new note opened from the promo starts with.
 */
type OpenNote = { key: string; id: string | null; starter?: string };

const PROMO_DISMISSED_KEY = "talkmate.notes.promoDismissed";

/** A row: a stored note, or a new note whose first save has not
    succeeded yet, which has no id and opens by its editor's key. */
interface NoteView {
  key: string;
  id: string | null;
  updatedAt: string;
  title: string;
  preview: string;
  searchText: string;
}

const summaries = new WeakMap<Note, ReturnType<typeof noteSummary>>();

/** A stored note's summary, read once: a save changes one note, not all. */
const storedSummary = (note: Note) => {
  const summary = summaries.get(note) ?? noteSummary(note.html);
  summaries.set(note, summary);
  return summary;
};

/** Notes: the saved dictations, as a searchable list or open in the editor. */
export function NotesScreen() {
  const { t } = useTranslation();
  const [stored, setNotes] = useState<Note[]>([]);
  // A note that waits to be deleted is not shown, in the list or open.
  const hidden = useHiddenDeletes();
  useDeleted("note", (id) =>
    setNotes((all) => all.filter((note) => note.id !== id)),
  );
  const notes = useMemo(
    () => stored.filter((note) => !hidden.has(deleteKey("note", note.id))),
    [stored, hidden],
  );
  const [search, setSearch] = useState("");
  const [order, setOrder] = useState<SortOrder>("newest");
  const [open, setOpen] = useState<OpenNote | null>(null);
  const [isPromoDismissed, setIsPromoDismissed] = useState(
    () => localStorage.getItem(PROMO_DISMISSED_KEY) === "true",
  );
  const dismissPromo = (dismissed: boolean) => {
    setIsPromoDismissed(dismissed);
    localStorage.setItem(PROMO_DISMISSED_KEY, String(dismissed));
  };

  const load = useCallback(async () => {
    setNotes(await loadNotes());
  }, []);

  useEffect(() => {
    load().catch((error) => toast.error(String(error)));
    const unlisten = listen(NOTES_CHANGED_EVENT, () => {
      load().catch(() => {});
    });
    return () => {
      void unlisten.then((stop) => stop());
    };
  }, [load]);

  // Sync removed the open note on another computer: nothing is left to edit.
  const openId = open?.id;
  useEffect(() => {
    if (openId && !notes.some((note) => note.id === openId)) setOpen(null);
  }, [notes, openId]);

  const storedViews = useMemo(
    () =>
      notes.map((note) => ({
        key: note.id,
        id: note.id,
        updatedAt: note.updatedAt,
        ...storedSummary(note),
      })),
    [notes],
  );
  // Text typed and not stored yet shows in its row, from when its editor
  // closes. A new note gets its stored row in the same draw that its own
  // row leaves.
  const unsaved = useUnsaved();
  const views = useMemo<NoteView[]>(() => {
    const typed = new Map(unsaved.map((draft) => [draft.id, draft.html]));
    return [
      ...unsaved
        .filter((draft) => !draft.id)
        .map(({ key, startedAt, html }) => ({
          key,
          id: null,
          updatedAt: startedAt,
          ...noteSummary(html),
        })),
      ...storedViews.map((view) => {
        const html = typed.get(view.id);
        return html === undefined ? view : { ...view, ...noteSummary(html) };
      }),
    ];
  }, [storedViews, unsaved]);

  const visible = useMemo(() => {
    const query = search.trim().toLowerCase();
    const matches = query
      ? views.filter((note) => note.searchText.includes(query))
      : views;
    return sortCollection(
      matches,
      order,
      (item) => item.updatedAt,
      (item) => item.title,
    );
  }, [views, search, order]);

  // Another note (or the list) opens at once. The editor that closes goes
  // on writing what was typed, and shows it again when it opens again.
  const openNote = ({ key, id }: NoteView) => {
    const next = id ? noteKey(id) : key;
    if (open?.key !== next) setOpen({ key: next, id });
  };
  const startNewNote = (starter?: string) =>
    setOpen({ key: newNoteKey(), id: null, starter });

  // Saves land in the list right away. A new note records its id only on its
  // own editor's entry, even when the write finishes after leaving it.
  useEffect(
    () =>
      listenStored((key, saved) => {
        setNotes((current) => [
          saved,
          ...current.filter((note) => note.id !== saved.id),
        ]);
        setOpen((current) =>
          current?.key === key && current.id === null
            ? { ...current, id: saved.id }
            : current,
        );
      }),
    [],
  );

  // The note leaves the list at once, and is deleted when its toast ends.
  const remove = (id: string, title: string) =>
    deleteWithUndo({
      key: deleteKey("note", id),
      title: t("talkmateUi.collection.toast.deleted", {
        name: title || t("talkmateUi.notes.untitled"),
      }),
      undo: t("talkmateUi.common.undo"),
      run: async () => {
        // A write still running would land after the delete.
        await writesDone(id);
        const result = await commands.deleteNote(id);
        if (result.status !== "ok") return String(result.error);
        // Undo can expire after the user has left the Notes page.
        forget(id);
        return null;
      },
    });

  // A new note is stored first, so Undo can bring it back. When that
  // fails it stays, under the failed save's toast.
  const removeView = async (view: NoteView) => {
    const id = view.id ?? (await storedId(view.key));
    if (id) remove(id, view.title);
  };

  // A null id is an empty new note discarded, which never reached the list.
  // The editor closes only if it is still open: its save may end late.
  const handleDeleted = (key: string, id: string | null, title: string) => {
    if (id) remove(id, title);
    setOpen((current) => (current?.key === key ? null : current));
  };

  if (open) {
    const note = notes.find((candidate) => candidate.id === open.id) ?? null;
    return (
      <div className="flex h-full min-h-[480px]">
        <NoteSidebar
          notes={visible}
          open={open}
          search={search}
          onSearchChange={setSearch}
          onBack={() => setOpen(null)}
          onNewNote={() => startNewNote()}
          onOpen={openNote}
        />
        <NoteEditor
          key={open.key}
          draftKey={open.key}
          note={note}
          starter={open.starter}
          onDeleted={(id, title) => handleDeleted(open.key, id, title)}
        />
      </div>
    );
  }

  return (
    <CollectionPage>
      <PageHeader
        title={t("talkmateUi.notes.title")}
        addLabel={t("talkmateUi.notes.newNote")}
        onAdd={() => startNewNote()}
      />
      <div className="mt-[26px]">
        {isPromoDismissed ? (
          <PromoReopenChip
            label={t("talkmateUi.notes.promo.reopen")}
            onShow={() => dismissPromo(false)}
          />
        ) : (
          <NotesPromoBanner
            onUseStarter={startNewNote}
            onHide={() => {
              dismissPromo(true);
              toast.success(t("talkmateUi.collection.promoHidden"));
            }}
          />
        )}
      </div>
      {views.length > 0 && (
        <SearchRow
          value={search}
          onChange={setSearch}
          placeholder={t("talkmateUi.notes.searchPlaceholder")}
          count={t("talkmateUi.notes.count", { count: visible.length })}
          order={order}
          onOrderChange={setOrder}
        />
      )}
      <div className="mt-5">
        {views.length === 0 ? (
          // While the promo shows, it is the empty state.
          isPromoDismissed && (
            <EmptyState
              title={t("talkmateUi.notes.emptyTitle")}
              icon={NotesIcon}
            />
          )
        ) : visible.length === 0 ? (
          <EmptyState title={t("talkmateUi.notes.noMatchesTitle")} />
        ) : (
          <RowCard>
            <GrowingRows items={visible}>
              {(note) => (
                <NoteRow
                  key={note.key}
                  note={note}
                  onOpen={() => openNote(note)}
                  onDelete={() => void removeView(note)}
                />
              )}
            </GrowingRows>
          </RowCard>
        )}
      </div>
    </CollectionPage>
  );
}

/** A note in the list: title and preview, then when it was last edited. */
const NoteRow: React.FC<{
  note: NoteView;
  onOpen: () => void;
  onDelete: () => void;
}> = ({ note, onOpen, onDelete }) => {
  const { t, i18n } = useTranslation();
  return (
    <CollectionRow onOpen={onOpen} onDelete={onDelete}>
      <div className="flex min-w-0 flex-1 flex-col py-2.5">
        <span className="truncate text-caption font-medium text-text-primary">
          {note.title || t("talkmateUi.notes.untitled")}
        </span>
        {note.preview && (
          <span className="truncate text-[13px] text-text-muted">
            {note.preview}
          </span>
        )}
      </div>
      <span className="shrink-0 text-[13px] tabular-nums text-text-muted">
        {formatNoteDay(note.updatedAt, i18n.language, {
          today: t("home.today"),
          yesterday: t("home.yesterday"),
        })}
        {", "}
        {formatNoteTime(note.updatedAt, i18n.language)}
      </span>
    </CollectionRow>
  );
};

/** The open-note column: back to all notes, a new note, search, the list. */
const NoteSidebar: React.FC<{
  notes: NoteView[];
  open: OpenNote;
  search: string;
  onSearchChange: (value: string) => void;
  onBack: () => void;
  onNewNote: () => void;
  onOpen: (note: NoteView) => void;
}> = ({ notes, open, search, onSearchChange, onBack, onNewNote, onOpen }) => {
  const { t, i18n } = useTranslation();
  const isOpen = (note: NoteView) =>
    note.key === open.key || (note.id !== null && note.id === open.id);
  return (
    <aside className="flex w-[216px] shrink-0 flex-col gap-2 border-e border-border p-3">
      <div className="flex items-center gap-1">
        <button
          type="button"
          onClick={onBack}
          className="flex h-8 min-w-0 flex-1 cursor-pointer active:scale-[0.97] items-center gap-2 rounded-sm px-2 text-caption text-text-secondary transition-[color,background-color,border-color,scale] duration-100 hover:bg-overlay-hover"
        >
          <ArrowLeftIcon className="rtl:-scale-x-100" />
          <span className="truncate">{t("talkmateUi.notes.allNotes")}</span>
        </button>
        <button
          type="button"
          onClick={onNewNote}
          aria-label={t("talkmateUi.notes.newNote")}
          data-tip={t("talkmateUi.notes.newNote")}
          className="flex h-8 w-8 shrink-0 cursor-pointer active:scale-[0.94] items-center justify-center rounded-md text-text-secondary transition-[color,background-color,border-color,scale] duration-100 hover:bg-overlay-hover"
        >
          <ComposeIcon />
        </button>
      </div>
      <label
        className={`flex h-8 items-center gap-2 px-2.5 text-text-muted ${fieldChrome}`}
      >
        <MagnifyingGlassIcon />
        <input
          value={search}
          onChange={(event) => onSearchChange(event.target.value)}
          placeholder={t("talkmateUi.notes.searchPlaceholder")}
          aria-label={t("talkmateUi.notes.searchPlaceholder")}
          className="min-w-0 flex-1 bg-transparent text-[13px] text-text-primary outline-none placeholder:text-text-muted"
        />
      </label>
      <div className="-mx-1 flex flex-1 flex-col gap-0.5 overflow-y-auto px-1">
        <GrowingRows items={notes}>
          {(note) => (
            <button
              key={note.key}
              type="button"
              onClick={() => onOpen(note)}
              aria-current={isOpen(note)}
              className={`flex w-full cursor-pointer flex-col rounded-sm px-2.5 py-1.5 text-start transition-colors ${
                isOpen(note) ? "bg-nav-selection" : "hover:bg-overlay-hover"
              }`}
            >
              <span className="w-full truncate text-caption text-text-primary">
                {note.title || t("talkmateUi.notes.untitled")}
              </span>
              <span className="text-[13px] text-text-muted">
                {formatNoteDay(note.updatedAt, i18n.language, {
                  today: t("home.today"),
                  yesterday: t("home.yesterday"),
                })}
              </span>
            </button>
          )}
        </GrowingRows>
      </div>
    </aside>
  );
};
