// Plain-text views of a note's HTML for titles, previews, search, and the
// plain half of a copy. Parsing uses DOMParser, which never runs scripts.

// Every Tiptap block that carries text ends up in one of these (list items
// and quotes wrap paragraphs), so they are the note's lines in order.
const LINE_SELECTOR = "p, h1, h2, h3, h4, h5, h6, pre";

/** The note's non-empty lines, in order. */
export const noteLines = (html: string): string[] => {
  const doc = new DOMParser().parseFromString(html, "text/html");
  doc.querySelectorAll("br").forEach((br) => br.replaceWith("\n"));
  return Array.from(doc.querySelectorAll(LINE_SELECTOR))
    .flatMap((element) => {
      const text = element.textContent ?? "";
      return element.matches("pre") ? [text] : text.split("\n");
    })
    .map((line) => line.trim())
    .filter(Boolean);
};

/** More than one line of a list row can show. Laying out a whole long note
    there is slow. */
const ROW_CHARACTERS = 1000;

/** The title is the first line; the preview is what comes after it, both as
    long as a row can show. The search text is every line, lowercased. */
export const noteSummary = (html: string) => {
  const lines = noteLines(html);
  const [title = "", ...rest] = lines;
  return {
    title: title.slice(0, ROW_CHARACTERS),
    preview: rest.join(" · ").slice(0, ROW_CHARACTERS),
    searchText: lines.join(" ").toLowerCase(),
  };
};

export const notePlainText = (html: string) => noteLines(html).join("\n");
