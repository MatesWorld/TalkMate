import { useSyncExternalStore } from "react";
import { toast } from "@ui-sdk/react/toast";
import { commands, type Note, type NoteVersion } from "@/bindings";
import i18n from "@/i18n";
import { notePlainText } from "./noteText";

/**
 * A note's text as typed, and the writes that store it. It lives outside
 * the editor, so leaving a note never waits for its write, and a note
 * opened again shows what was typed while that write still runs, or after
 * it failed. A closed draft is kept only while it has text to write.
 */
export type Draft = {
  /** The key of the editor it was opened in; a new note keeps it. */
  key: string;
  /** Null for a new note until its first write creates it. */
  id: string | null;
  /** The text last loaded or stored. */
  saved: string;
  /** What was typed and is not stored yet: null once all of it is. A failed
      write keeps it, for the next try. */
  html: string | null;
  /** A new note with no text, or only its starter's, has nothing to keep. */
  starterText: string;
  /** The writes, one after another: a new note is created exactly once and
      later edits always land on it, in order. */
  chain: Promise<void>;
  /** The text the running write sends, if any. */
  writing: string | null;
  /** When it was opened: where a new note sorts until it is stored. */
  startedAt: string;
  /** Whether its editor is open. */
  isOpen: boolean;
};

/** Typed text that the lists show in place of what is stored. A new note
    shows only once it has text of its own. */
export type Unsaved = Pick<Draft, "key" | "id" | "startedAt"> & {
  html: string;
};

const drafts = new Map<string, Draft>();
let newNotes = 0;
let onStored: (key: string, note: Note) => void = () => {};
let unsaved: Unsaved[] = [];
const watchers = new Set<() => void>();

const isBlank = (draft: Draft, html: string) => {
  const text = notePlainText(html);
  return text === "" || text === draft.starterText;
};

// Told when an editor closes and when a write stores a note: the lists do
// not change on every key typed.
function publish() {
  unsaved = [...drafts.values()].flatMap((draft) => {
    const { key, id, html, startedAt } = draft;
    return html !== null && (id || !isBlank(draft, html))
      ? [{ key, id, html, startedAt }]
      : [];
  });
  watchers.forEach((watcher) => watcher());
}

/** The typed text of every note that has some not stored yet. */
export const useUnsaved = () =>
  useSyncExternalStore(
    (watcher) => {
      watchers.add(watcher);
      return () => void watchers.delete(watcher);
    },
    () => unsaved,
  );

/** The key of a new note's editor. */
export const newNoteKey = () => `new-${++newNotes}`;

/** The key to open a note under: a new note's own, once it has an id. */
export const noteKey = (id: string) =>
  [...drafts.values()].find((draft) => draft.id === id)?.key ?? id;

/** Tells the Notes page of every note stored, wherever its editor is. */
export const listenStored = (listener: typeof onStored) => {
  onStored = listener;
  return () => void (onStored = () => {});
};

/** The draft of the editor with `key`. */
export function draftFor(key: string, note: Note | null, starter?: string) {
  const draft = drafts.get(key);
  if (!draft) {
    const made: Draft = {
      key,
      id: note?.id ?? null,
      saved: note?.html ?? "",
      html: null,
      starterText: notePlainText(starter ?? ""),
      chain: Promise.resolve(),
      writing: null,
      startedAt: new Date().toISOString(),
      isOpen: false,
    };
    drafts.set(key, made);
    return made;
  }
  // Sync may have changed it while it was closed.
  if (draft.html === null && note) draft.saved = note.html;
  return draft;
}

/** Its editor opened. */
export const opened = (draft: Draft) => void (draft.isOpen = true);

/** Its editor closed: what is typed is written, and the draft is let go
    once all of it is stored. */
export function closed(draft: Draft) {
  draft.isOpen = false;
  publish();
  void save(draft).then(() => release(draft));
}

function release(draft: Draft) {
  if (!draft.isOpen && draft.html === null && drafts.get(draft.key) === draft)
    drafts.delete(draft.key);
}

const failedToast = (draft: Draft) => `note-save:${draft.key}`;

function stored(draft: Draft, note: Note) {
  draft.id = note.id;
  draft.saved = note.html;
  toast.dismiss(failedToast(draft));
  publish();
  onStored(draft.key, note);
}

/** Queue the restore between the preceding save and any later typing.
    Like sync, the result reaches the current editor through the Notes page,
    where it can only replace text that has already been saved. */
export function restore(draft: Draft, version: NoteVersion) {
  draft.chain = save(draft).then(async () => {
    if (!draft.id || draft.html !== null || drafts.get(draft.key) !== draft)
      return;
    try {
      const result = await commands.restoreNoteVersion(draft.id, version);
      if (drafts.get(draft.key) !== draft) return;
      if (result.status !== "ok") throw new Error(result.error);
      onStored(draft.key, result.data);
      toast.success(i18n.t("talkmateUi.notes.restored"));
    } catch (error) {
      toast.error(String(error));
    }
  });
  return draft.chain;
}

/** Writes what is typed after the writes before it. Settles when they are
    done; `draft.html` is not null then only when one failed. Text that the
    running write sends is not sent again: a failure is tried again only
    when asked, or with newer text. */
export function save(draft: Draft) {
  if (draft.html !== draft.writing)
    draft.chain = draft.chain.then(() => write(draft));
  return draft.chain;
}

async function write(draft: Draft) {
  const html = draft.html;
  if (html === null || drafts.get(draft.key) !== draft) return;
  if (!draft.id && isBlank(draft, html)) {
    draft.html = null;
    return;
  }
  draft.writing = html;
  try {
    const result = draft.id
      ? await commands.updateNote(draft.id, html)
      : await commands.createNote(html);
    // A sync deletion can arrive while the write is in flight.
    if (drafts.get(draft.key) !== draft) return;
    if (result.status !== "ok") throw new Error(String(result.error));
    // Text typed meanwhile is written next.
    if (draft.html === html) draft.html = null;
    stored(draft, result.data);
  } catch {
    if (drafts.get(draft.key) !== draft) return;
    // One toast per note, until it is tried again or stored.
    toast.error(i18n.t("talkmateUi.notes.saveFailed"), {
      id: failedToast(draft),
      duration: Infinity,
      action: {
        label: i18n.t("modelReadiness.retry"),
        onAction: () => void save(draft),
      },
    });
  } finally {
    draft.writing = null;
    release(draft);
  }
}

/** Stores what is typed in the draft with `key`, as before deleting it.
    Its id, or null when that failed. */
export async function storedId(key: string) {
  const draft = drafts.get(key);
  if (!draft) return null;
  await save(draft);
  return draft.html === null ? draft.id : null;
}

/** Settles once the writes of note `id` are done, as before deleting it. */
export const writesDone = (id: string) =>
  [...drafts.values()].find((draft) => draft.id === id)?.chain;

/** Note `id` is deleted: nothing of it is left to write. */
export function forget(id: string) {
  const draft = [...drafts.values()].find((each) => each.id === id);
  if (!draft) return;
  toast.dismiss(failedToast(draft));
  drafts.delete(draft.key);
  publish();
}

/** A fresh list from disk includes notes still waiting for Undo. Only
    retire drafts that already had an id when the read started. */
export async function loadNotes() {
  const existing = [...drafts.values()].filter((draft) => draft.id !== null);
  const notes = await commands.getNotes();
  for (const draft of existing) {
    if (!draft.id || drafts.get(draft.key) !== draft) continue;
    if (notes.some((note) => note.id === draft.id)) continue;
    forget(draft.id);
    // Keep any local typing in the list as an unsaved draft. Nothing
    // writes it back to disk on behalf of the deleted note.
    if (draft.html && notePlainText(draft.html)) {
      const copy = draftFor(newNoteKey(), null);
      copy.html = draft.html;
      publish();
    }
  }
  return notes;
}
