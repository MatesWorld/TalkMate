// The note editor shown in the app's Notes screen. It is the desktop's editor (Tiptap, with the
// same extensions and settings), so a note's HTML reads the same on both. The app drives it through
// `window.noteEditor` and hears from it through the `note` message handler; see NoteEditorView.swift.
import { Editor } from "@tiptap/core";
import StarterKit from "@tiptap/starter-kit";
import { TaskItem, TaskList } from "@tiptap/extension-list";
import { Placeholder } from "@tiptap/extensions";

const post = (message) => window.webkit?.messageHandlers?.note?.postMessage(message);

/** The formats of the app's formatting bar, each a mark or node name and how to toggle it. */
const FORMATS = {
  bold: (chain) => chain.toggleBold(),
  italic: (chain) => chain.toggleItalic(),
  underline: (chain) => chain.toggleUnderline(),
  strike: (chain) => chain.toggleStrike(),
  code: (chain) => chain.toggleCode(),
  bulletList: (chain) => chain.toggleBulletList(),
  orderedList: (chain) => chain.toggleOrderedList(),
  taskList: (chain) => chain.toggleTaskList(),
  blockquote: (chain) => chain.toggleBlockquote(),
  link: (chain) => chain.extendMarkRange("link").unsetLink(),
};

/** Links typed without a scheme ("example.com") would otherwise be relative. */
const withScheme = (href) => (/^[a-z][a-z\d+.-]*:/i.test(href) ? href : `https://${href}`);

let editor;
let reported = "";

/** Tells the app which formats apply at the cursor, when that changes. */
const reportFormats = () => {
  const active = Object.keys(FORMATS).filter((name) => editor.isActive(name));
  if (active.join() === reported) return;
  reported = active.join();
  post({ type: "formats", active });
};

window.noteEditor = {
  /** Shows `html` for editing. With `focus`, the keyboard opens at the end of the text. */
  open(html, placeholder, focus) {
    editor = new Editor({
      element: document.getElementById("note"),
      extensions: [
        StarterKit.configure({
          // Following a link would navigate the editor's own page away.
          link: { openOnClick: false, autolink: true, defaultProtocol: "https" },
        }),
        TaskList,
        TaskItem.configure({ nested: true }),
        Placeholder.configure({ placeholder }),
      ],
      content: html,
      autofocus: focus ? "end" : false,
      onUpdate: ({ editor }) => post({ type: "update", html: editor.getHTML() }),
      onTransaction: reportFormats,
    });
  },

  /** Replaces the text with another device's copy, without reporting it as an edit. */
  setContent(html) {
    editor.commands.setContent(html, { emitUpdate: false });
  },

  /** Turns a format on or off at the cursor. A link is only ever turned off here. */
  toggle(name) {
    FORMATS[name](editor.chain().focus()).run();
  },

  /** Links the selected text to `href`, or inserts `href` as a link when nothing is selected. */
  setLink(href) {
    href = withScheme(href.trim());
    const chain = editor.chain().focus();
    if (editor.state.selection.empty) {
      chain.insertContent({ type: "text", text: href, marks: [{ type: "link", attrs: { href } }] }).run();
    } else {
      chain.extendMarkRange("link").setLink({ href }).run();
    }
  },
};

// Tapping the empty space below the text keeps typing in the note.
document.addEventListener("click", (event) => {
  if (event.target === document.body || event.target === document.documentElement) editor?.commands.focus("end");
});

post({ type: "ready" });
