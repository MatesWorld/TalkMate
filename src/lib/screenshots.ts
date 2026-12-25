import { useRef, type PointerEvent } from "react";
import { convertFileSrc, invoke } from "@tauri-apps/api/core";
import { type as osType } from "@tauri-apps/plugin-os";
import { writeHtml, writeText } from "@tauri-apps/plugin-clipboard-manager";
import { commands, type Screenshot } from "@/bindings";

/** Older dictations have only the number. Keep the literal marker so a
 * deleted screenshot never changes the letter on another screenshot. */
const MARKER = /\[image (\d+)(?:: [A-Z])?\]/g;
type Marker = { number: number; text: string };

export function splitMarkers(text: string): (string | Marker)[] {
  const parts: (string | Marker)[] = [];
  let last = 0;
  for (const match of text.matchAll(MARKER)) {
    if (match.index > last) parts.push(text.slice(last, match.index));
    parts.push({ number: Number(match[1]), text: match[0] });
    last = match.index + match[0].length;
  }
  if (last < text.length) parts.push(text.slice(last));
  return parts;
}

/** A screenshot's PNG file as the page can load it. */
export const screenshotSrc = (shot: Screenshot) =>
  convertFileSrc(`${shot.id}.png`, "talkmate-media");

async function dataUrl(shot: Screenshot): Promise<string> {
  const response = await fetch(screenshotSrc(shot));
  if (!response.ok) throw new Error(`screenshot ${shot.number} is missing`);
  const blob = await response.blob();
  return await new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result as string);
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

const escape = (text: string) =>
  text
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/\n/g, "<br>");

/**
 * A dictation as rich text: each screenshot where its marker is, and any
 * without a marker after the text. Markers of screenshots left out stay as
 * text. Apps that take only text get `text`, markers and all.
 */
export async function dictationHtml(
  text: string,
  shots: Screenshot[],
): Promise<string> {
  const urls = new Map(
    await Promise.all(
      shots.map(async (shot) => [shot.number, await dataUrl(shot)] as const),
    ),
  );
  const image = (number: number, label = `[image ${number}]`) =>
    `<img src="${urls.get(number)}" alt="${escape(label)}" style="max-width:100%">`;
  const placed = new Set<number>();
  const body = splitMarkers(text)
    .map((part) => {
      if (typeof part === "string") return escape(part);
      if (!urls.has(part.number) || placed.has(part.number))
        return escape(part.text);
      placed.add(part.number);
      return image(part.number, part.text);
    })
    .join("");
  const rest = shots
    .filter((shot) => !placed.has(shot.number))
    .map((shot) => `<p>${image(shot.number)}</p>`)
    .join("");
  return `<p>${body}</p>${rest}`;
}

/** Drags screenshots out as PNG files once the pointer moves a little. */
export function useScreenshotDrag() {
  const down = useRef<{ ids: string[]; x: number; y: number } | null>(null);
  return (ids: string[]) => ({
    onPointerDown: (e: PointerEvent) => {
      if (e.button === 0) down.current = { ids, x: e.clientX, y: e.clientY };
    },
    onPointerMove: (e: PointerEvent) => {
      const start = down.current;
      if (
        start &&
        e.buttons & 1 &&
        Math.hypot(e.clientX - start.x, e.clientY - start.y) > 4
      ) {
        down.current = null;
        void commands.dragScreenshots(start.ids).catch(() => null);
      }
    },
    onPointerUp: () => (down.current = null),
    onPointerCancel: () => (down.current = null),
    draggable: false,
  });
}

/** Copies a dictation: its text, and its screenshots with it. */
export async function copyDictation(
  text: string,
  shots: Screenshot[],
  html?: Promise<string>,
): Promise<void> {
  if (!shots.length) return writeText(text);
  const richText = await (html ?? dictationHtml(text, shots));
  if (osType() === "windows" || osType() === "macos") {
    return invoke("draw_copy", {
      text,
      html: richText,
      ids: shots.map((shot) => shot.id),
    });
  }
  await writeHtml(richText, text);
}
