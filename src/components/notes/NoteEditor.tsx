import React, { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { EditorContent, useEditor, useEditorState } from "@tiptap/react";
import type { Editor } from "@tiptap/react";
import StarterKit from "@tiptap/starter-kit";
import { TaskItem, TaskList } from "@tiptap/extension-list";
import { Placeholder } from "@tiptap/extensions";
import { writeHtml } from "@tauri-apps/plugin-clipboard-manager";
import { toast } from "@ui-sdk/react/toast";
import {
  commands,
  type Note,
  type NoteVersion,
  type Screenshot,
} from "@/bindings";
import { windowCloses } from "@/lib/undoDelete";
import {
  BoldIcon,
  BulletListIcon,
  CodeIcon,
  DocOnDocIcon,
  HistoryIcon,
  type IconComponent,
  ItalicIcon,
  LinkIcon,
  NumberListIcon,
  QuoteIcon,
  StrikethroughIcon,
  TaskListIcon,
  TextFormatIcon,
  TrashIcon,
  UnderlineIcon,
} from "../icons/sf";
import { PrimaryButton } from "../shared/dialogChrome";
import { Menu, MenuItem, MenuPanel, MenuTrigger } from "../ui/Menu";
import { closed, draftFor, opened, save, stored } from "./noteDrafts";
import { notePlainText, noteSummary } from "./noteText";
import { formatRelativeTime } from "./noteDates";
import {
  dictationHtml,
  screenshotSrc,
  useScreenshotDrag,
} from "@/lib/screenshots";
import "./notes.css";

/** Typing pause after which the note is written to disk. */
const SAVE_DELAY_MS = 600;
const FORMATTING_VISIBLE_KEY = "talkmate.notes.formattingVisible";

interface NoteEditorProps {
  /** The key it is mounted with, which names its draft. */
  draftKey: string;
  /** The note to edit, or null for a new note that is created on first text. */
  note: Note | null;
  /** What a new note starts with, such as a title. It is saved with the
      first text typed, so a starter left untouched creates no note. */
  starter?: string;
  /** The id and the title of the note to delete; no id for a new note with
      nothing in it, which is only left. */
  onDeleted: (id: string | null, title: string) => void;
}

/** Links typed without a scheme ("example.com") would otherwise be relative. */
const withScheme = (href: string) =>
  /^[a-z][a-z\d+.-]*:/i.test(href) ? href : `https://${href}`;

/**
 * The Notes editor: rich text that saves itself a moment after typing stops,
 * with a formatting bar, version history, delete, and copy. Mount it with a
 * key per open note; a new note keeps its key after it is first saved, so the
 * editor and its cursor survive that save. Its writes go on after it closes.
 */
export function NoteEditor({
  draftKey,
  note,
  starter,
  onDeleted,
}: NoteEditorProps) {
  const { t } = useTranslation();
  const [draft] = useState(() => draftFor(draftKey, note, starter));
  const saveTimer = useRef<ReturnType<typeof setTimeout>>(undefined);
  // Whether Delete was asked for and saves the note first. The note and
  // its buttons take nothing meanwhile.
  const deleting = useRef(false);
  const [isDeleting, setIsDeleting] = useState(false);
  const [isFormattingVisible, setIsFormattingVisible] = useState(() => {
    try {
      return localStorage.getItem(FORMATTING_VISIBLE_KEY) === "true";
    } catch {
      return false;
    }
  });

  // Attachments belong to the note, outside its editable HTML. Editors
  // without screenshot support can change the text without losing images.
  const [screenshots, setScreenshots] = useState<Screenshot[]>([]);
  const drag = useScreenshotDrag();
  useEffect(() => {
    if (!note) return;
    let current = true;
    void commands
      .getNoteScreenshots(note.id)
      .then((shots) => {
        if (current) setScreenshots(shots ?? []);
      })
      .catch((error) => {
        if (current) toast.error(String(error));
      });
    return () => {
      current = false;
    };
  }, [note]);

  const flush = () => {
    clearTimeout(saveTimer.current);
    return save(draft);
  };

  const editor = useEditor({
    extensions: [
      StarterKit.configure({
        // Following a link would navigate the app's own window away.
        link: {
          openOnClick: false,
          autolink: true,
          defaultProtocol: "https",
        },
      }),
      TaskList,
      TaskItem.configure({ nested: true }),
      Placeholder.configure({
        placeholder: t("talkmateUi.notes.placeholder"),
      }),
    ],
    // Text typed and not stored yet comes back with the note.
    content: draft.html ?? note?.html ?? starter ?? "",
    autofocus: "end",
    shouldRerenderOnTransaction: false,
    onUpdate: ({ editor }) => {
      // Delete saves the note as it was when asked: nothing after counts.
      if (deleting.current) return;
      draft.html = editor.getHTML();
      clearTimeout(saveTimer.current);
      saveTimer.current = setTimeout(() => void flush(), SAVE_DELAY_MS);
    },
  });

  // Leaving the note (or the page) starts writing whatever is still
  // pending, without waiting for it.
  useEffect(() => {
    opened(draft);
    return () => {
      clearTimeout(saveTimer.current);
      closed(draft);
    };
  }, [draft]);

  // Sync changed this note on another computer: show its text. Typing that
  // is still to be saved stays; it is written next and replaces that text.
  const incomingHtml = note?.html;
  useEffect(() => {
    if (!editor || incomingHtml === undefined) return;
    if (incomingHtml === draft.saved || draft.html !== null) return;
    draft.saved = incomingHtml;
    editor.commands.setContent(incomingHtml, { emitUpdate: false });
  }, [editor, incomingHtml, draft]);

  const toggleFormatting = () => {
    setIsFormattingVisible((visible) => {
      try {
        localStorage.setItem(FORMATTING_VISIBLE_KEY, String(!visible));
      } catch {
        /* the preference is a convenience */
      }
      return !visible;
    });
  };

  const copy = async () => {
    if (!editor) return;
    const html = editor.getHTML();
    try {
      // Rich apps take the formatting; plain-text fields take the text.
      const attachments = screenshots.length
        ? await dictationHtml("", screenshots)
        : "";
      await writeHtml(html + attachments, notePlainText(html));
      toast.success(t("talkmateUi.notes.copied"));
    } catch (error) {
      toast.error(String(error));
    }
  };

  const restore = async (index: number) => {
    const id = draft.id;
    if (!editor || !id) return;
    await flush();
    const result = await commands.restoreNoteVersion(id, index);
    if (result.status !== "ok") {
      toast.error(String(result.error));
      return;
    }
    // The version replaces what was typed, stored or not.
    draft.html = null;
    editor.commands.setContent(result.data.html, { emitUpdate: false });
    stored(draft, result.data);
    toast.success(t("talkmateUi.notes.restored"));
  };

  // What was typed is saved first, so Undo brings all of it back. When
  // that fails the note stays open as it is, for another try. A new note
  // with nothing in it has no id: it is only left.
  const requestDelete = async () => {
    if (!editor || deleting.current) return;
    // Nothing is typed while the save runs: all of the text is in it.
    deleting.current = true;
    setIsDeleting(true);
    editor.setEditable(false);
    const closes = windowCloses();
    await flush();
    // The save failed, and its text waits for another try. Or the window
    // closed during the save: the note stays, as Undo was out of reach.
    if (draft.html !== null || closes !== windowCloses()) {
      // The note may have been left meanwhile.
      if (!editor.isDestroyed) editor.setEditable(true);
      deleting.current = false;
      setIsDeleting(false);
      return;
    }
    // What is stored now is all of the text, even if the note was left.
    onDeleted(draft.id, noteSummary(draft.saved).title);
  };

  return (
    <div className="flex h-full min-w-0 flex-1 flex-col" inert={isDeleting}>
      <div
        className="flex-1 overflow-y-auto px-10 pt-8 pb-6"
        // Clicking the empty space below the text keeps typing in the note.
        onMouseDown={(event) => {
          if (event.target === event.currentTarget) {
            event.preventDefault();
            editor?.commands.focus("end");
          }
        }}
      >
        <EditorContent
          editor={editor}
          className="note-content mx-auto max-w-[680px]"
        />
        {screenshots.length > 0 && (
          <div className="mx-auto grid max-w-[680px] gap-3 py-3">
            {screenshots.map((shot) => (
              <img
                key={shot.id}
                src={screenshotSrc(shot)}
                className="max-h-[360px] max-w-full cursor-grab rounded-md border border-border object-contain active:cursor-grabbing"
                alt={t("talkmateUi.screenshots.number", {
                  number: shot.number,
                })}
                {...drag([shot.id])}
              />
            ))}
          </div>
        )}
      </div>
      {editor && isFormattingVisible && <FormattingBar editor={editor} />}
      <div className="mx-auto flex w-full max-w-[760px] items-center gap-1 px-10 pt-2 pb-7">
        <QuietButton
          label={t("talkmateUi.notes.formatting")}
          isActive={isFormattingVisible}
          onClick={toggleFormatting}
        >
          <TextFormatIcon />
        </QuietButton>
        <div className="flex-1" />
        <HistoryMenu
          noteId={draft.id}
          beforeOpen={flush}
          onRestore={(index) => void restore(index)}
        />
        <QuietButton
          label={t("talkmateUi.common.delete")}
          isDestructive
          onClick={() => void requestDelete()}
        >
          <TrashIcon size={16} />
        </QuietButton>
        <PrimaryButton
          size="compact"
          className="ms-2"
          onClick={() => void copy()}
        >
          <DocOnDocIcon />
          {t("talkmateUi.common.copy")}
        </PrimaryButton>
      </div>
    </div>
  );
}

const quietButtonClass =
  "flex h-8 w-8 shrink-0 cursor-pointer items-center justify-center rounded-md transition-[color,background-color,scale] duration-100 active:scale-[0.94]";

/** The 32pt icon tile used across the editor's chrome. */
const QuietButton: React.FC<{
  label: string;
  isActive?: boolean;
  isDestructive?: boolean;
  onClick: () => void;
  children: React.ReactNode;
}> = ({ label, isActive, isDestructive, onClick, children }) => (
  <button
    type="button"
    data-tip={label}
    aria-label={label}
    aria-pressed={isActive}
    // Keep the editor's selection while formatting it.
    onMouseDown={(event) => event.preventDefault()}
    onClick={onClick}
    className={`${quietButtonClass} ${
      isActive
        ? "bg-nav-selection text-nav-selection-text"
        : isDestructive
          ? "text-text-muted hover:bg-error-soft hover:text-error"
          : "text-text-muted hover:bg-overlay-hover hover:text-text-primary"
    }`}
  >
    {children}
  </button>
);

const MARK_BUTTONS = [
  {
    name: "bold",
    icon: BoldIcon,
    run: (e: Editor) => e.chain().focus().toggleBold().run(),
  },
  {
    name: "italic",
    icon: ItalicIcon,
    run: (e: Editor) => e.chain().focus().toggleItalic().run(),
  },
  {
    name: "underline",
    icon: UnderlineIcon,
    run: (e: Editor) => e.chain().focus().toggleUnderline().run(),
  },
  {
    name: "strike",
    icon: StrikethroughIcon,
    run: (e: Editor) => e.chain().focus().toggleStrike().run(),
  },
  {
    name: "code",
    icon: CodeIcon,
    run: (e: Editor) => e.chain().focus().toggleCode().run(),
  },
] as const;

const BLOCK_BUTTONS = [
  {
    name: "bulletList",
    icon: BulletListIcon,
    run: (e: Editor) => e.chain().focus().toggleBulletList().run(),
  },
  {
    name: "orderedList",
    icon: NumberListIcon,
    run: (e: Editor) => e.chain().focus().toggleOrderedList().run(),
  },
  {
    name: "taskList",
    icon: TaskListIcon,
    run: (e: Editor) => e.chain().focus().toggleTaskList().run(),
  },
  {
    name: "blockquote",
    icon: QuoteIcon,
    run: (e: Editor) => e.chain().focus().toggleBlockquote().run(),
  },
] as const;

const FORMAT_NAMES = [
  ...MARK_BUTTONS.map((button) => button.name),
  ...BLOCK_BUTTONS.map((button) => button.name),
  "link",
] as const;

/** Marks, lists, quote, and link, each showing whether it applies here. */
const FormattingBar: React.FC<{ editor: Editor }> = ({ editor }) => {
  const { t } = useTranslation();
  const [linkDraft, setLinkDraft] = useState<string | null>(null);
  const active = useEditorState({
    editor,
    selector: ({ editor }) =>
      Object.fromEntries(
        FORMAT_NAMES.map((name) => [name, editor.isActive(name)]),
      ) as Record<(typeof FORMAT_NAMES)[number], boolean>,
  });

  const applyLink = () => {
    const draft = linkDraft?.trim();
    setLinkDraft(null);
    const href = draft && withScheme(draft);
    if (!href) {
      editor.commands.focus();
      return;
    }
    const chain = editor.chain().focus();
    if (editor.state.selection.empty) {
      chain
        .insertContent({
          type: "text",
          text: href,
          marks: [{ type: "link", attrs: { href } }],
        })
        .run();
    } else {
      chain.extendMarkRange("link").setLink({ href }).run();
    }
  };

  const toggleLink = () => {
    if (active.link) {
      editor.chain().focus().extendMarkRange("link").unsetLink().run();
    } else {
      setLinkDraft("");
    }
  };

  const button = ({
    name,
    icon: Icon,
    run,
  }: {
    name: (typeof FORMAT_NAMES)[number];
    icon: IconComponent;
    run: (editor: Editor) => void;
  }) => (
    <QuietButton
      key={name}
      label={t(`talkmateUi.notes.format.${name}`)}
      isActive={active[name]}
      onClick={() => run(editor)}
    >
      <Icon />
    </QuietButton>
  );

  return (
    <div className="mx-auto flex h-10 w-[calc(100%-3rem)] max-w-[680px] items-center gap-0.5 rounded-md border border-border bg-surface-raised px-1 shadow-soft">
      {linkDraft === null ? (
        <>
          {MARK_BUTTONS.map(button)}
          <div className="mx-1.5 h-5 w-px bg-border" />
          {BLOCK_BUTTONS.map(button)}
          <div className="mx-1.5 h-5 w-px bg-border" />
          {button({ name: "link", icon: LinkIcon, run: toggleLink })}
        </>
      ) : (
        <input
          autoFocus
          value={linkDraft}
          onChange={(event) => setLinkDraft(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter") {
              event.preventDefault();
              applyLink();
            } else if (event.key === "Escape") {
              event.preventDefault();
              setLinkDraft(null);
              editor.commands.focus();
            }
          }}
          onBlur={() => setLinkDraft(null)}
          placeholder={t("talkmateUi.notes.format.linkPlaceholder")}
          aria-label={t("talkmateUi.notes.format.link")}
          className="min-w-0 flex-1 bg-transparent px-2 text-caption text-text-primary outline-none placeholder:text-text-muted"
        />
      )}
    </div>
  );
};

/** The clock button: the note's versions, newest first; picking one restores it. */
const HistoryMenu: React.FC<{
  noteId: string | null;
  beforeOpen: () => Promise<void>;
  onRestore: (index: number) => void;
}> = ({ noteId, beforeOpen, onRestore }) => {
  const { t, i18n } = useTranslation();
  const [versions, setVersions] = useState<NoteVersion[] | null>(null);

  const open = async () => {
    if (!noteId) {
      setVersions([]);
      return;
    }
    // Include the edit still waiting on the typing pause.
    await beforeOpen();
    setVersions(await commands.getNoteVersions(noteId));
  };

  // The newest version is what the editor already shows.
  const restorable = (versions ?? [])
    .map((version, index) => ({ version, index }))
    .reverse();

  return (
    <Menu
      open={versions !== null}
      onOpenChange={(next) => (next ? void open() : setVersions(null))}
    >
      <MenuTrigger
        data-tip={t("talkmateUi.notes.history")}
        aria-label={t("talkmateUi.notes.history")}
        className={`${quietButtonClass} text-text-muted hover:bg-overlay-hover hover:text-text-primary data-open:bg-nav-selection data-open:text-nav-selection-text`}
      >
        <HistoryIcon />
      </MenuTrigger>
      <MenuPanel label={t("talkmateUi.notes.history")} width={220}>
        {restorable.length <= 1 ? (
          <p className="px-2.5 py-2 text-caption text-text-muted">
            {t("talkmateUi.notes.noHistory")}
          </p>
        ) : (
          restorable.map(({ version, index }, position) => (
            <MenuItem
              key={`${version.savedAt}-${index}`}
              disabled={position === 0}
              onSelect={() => onRestore(index)}
            >
              {t(`talkmateUi.notes.version.${version.kind}`)}
              <span className="text-small font-medium text-text-muted">
                {formatRelativeTime(version.savedAt, i18n.language)}
              </span>
            </MenuItem>
          ))
        )}
      </MenuPanel>
    </Menu>
  );
};
