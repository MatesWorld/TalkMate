// Plain-text views of a note's HTML for titles, previews, search, and the
// plain half of a copy. Parsing uses DOMParser, which never runs scripts.

// Every Tiptap block that carries text ends up in one of these (list items
// and quotes wrap paragraphs), so they are the note's lines in order.
const LINE_SELECTOR = "p, h1, h2, h3, h4, h5, h6, pre";

/** The note's non-empty lines, in order. */
export const noteLines = (html: string): string[] =>
  Array.from(
    new DOMParser()
      .parseFromString(html, "text/html")
      .querySelectorAll(LINE_SELECTOR),
    (element) => element.textContent?.trim() ?? "",
  ).filter(Boolean);

/** The title is the first line; the preview is everything after it. The
    search text is every line, lowercased. */
export const noteSummary = (html: string) => {
  const lines = noteLines(html);
  const [title = "", ...rest] = lines;
  return {
    title,
    preview: rest.join(" · "),
    searchText: lines.join(" ").toLowerCase(),
  };
};

export const notePlainText = (html: string) => noteLines(html).join("\n");
