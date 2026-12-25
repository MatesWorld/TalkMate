import { Fragment, type CSSProperties } from "react";
import { Butterfly } from "./Butterfly";
import { diffWords, type WordChange } from "./diffWords";

/** Punctuation on its own, such as a bullet, isn't a word to show. */
const isWord = (change: WordChange) => /[\p{L}\p{N}]/u.test(change.text);
/** Longer than any real word: a language written without spaces. */
const LONGEST_WORD = 12;
/** The most removed words that read as one marked phrase. */
const PHRASE_MAX = 3;
/** How far each butterfly leans on its word, in degrees. */
const TILTS = [-18, 14, -9];
/** A line that starts with one of these is a list item. */
const BULLET = /^[•·\-–*]$/;

/** One word of what was said. A filler is a word the cleanup takes out. */
export interface SaidWord {
  text: string;
  filler: boolean;
}

/** A practice example's words. `<0>…</0>` in its text marks the fillers. */
export function sampleWords(speech: string): SaidWord[] {
  return speech.split(/<0>(.*?)<\/0>/).flatMap((part, index) =>
    part
      .split(/\s+/)
      .filter(Boolean)
      .map((text) => ({ text, filler: index % 2 === 1 })),
  );
}

/**
 * Line up the spoken words and their written destinations in one pass.
 * Long passages are shown directly. This also bounds the word comparison
 * (a table with one row and column per word) for unrestricted dictation.
 */
export function cleanupChanges(said: string, text: string) {
  if (said.length > 240 || text.length > 240) return undefined;
  const changes = diffWords(said, text);
  const meaningful = changes.filter(isWord);
  if (
    !meaningful.some((change) => change.kind === "keep") ||
    meaningful.every((change) => change.kind === "keep") ||
    meaningful.some((change) => Array.from(change.text).length > LONGEST_WORD)
  )
    return undefined;

  const words: SaidWord[] = [];
  const from: (number | undefined)[] = [];
  for (const change of changes) {
    if (change.kind !== "drop")
      from.push(change.kind === "keep" ? words.length : undefined);
    if (change.kind !== "add")
      words.push({
        text: change.spoken ?? change.text,
        filler: change.kind === "drop" && isWord(change),
      });
  }
  return { words, from };
}

/** A marked phrase. The first three carry a butterfly. */
export function Filler({ n, text }: { n: number; text: string }) {
  return (
    <span
      className="setup-filler"
      style={
        {
          "--tilt": `${TILTS[n % TILTS.length]}deg`,
          "--delay": `${-(2 * n + 1) * 0.7}s`,
        } as CSSProperties
      }
    >
      {n < TILTS.length && <Butterfly variant={n} />}
      {text}
    </span>
  );
}

/** What was said, in the order it was said. Fillers side by side read as one
    marked phrase, and the first three carry a butterfly. */
export function Spoken({ words }: { words: SaidWord[] }) {
  const parts: { text: string; filler: boolean; at: number; size: number }[] =
    [];
  words.forEach((word, at) => {
    const last = parts[parts.length - 1];
    if (word.filler && last?.filler && last.size < PHRASE_MAX) {
      last.text += ` ${word.text}`;
      last.size++;
    } else parts.push({ ...word, at, size: 1 });
  });
  let phrase = 0;
  return (
    <div className="setup-sentence">
      {parts.map((part, index) => {
        const n = part.filler ? phrase++ : -1;
        return (
          <Fragment key={index}>
            {index > 0 && " "}
            {part.filler ? (
              <Filler n={n} text={part.text} />
            ) : (
              <span className="setup-kept" data-said={part.at}>
                {part.text}
              </span>
            )}
          </Fragment>
        );
      })}
    </div>
  );
}

interface WrittenLine {
  bullet: boolean;
  /** Each word, with its place in the whole text. */
  words: { text: string; at: number }[];
}

/** The text as paragraphs (split at blank lines) of lines; a line that
    starts with a bullet is a list item, and its bullet is not a word. */
function writtenBlocks(text: string): WrittenLine[][] {
  let at = 0;
  return text
    .trim()
    .split(/\n\s*\n/)
    .map((block) =>
      block
        .split("\n")
        .map((line) => {
          const words = line
            .split(/\s+/)
            .filter(Boolean)
            .map((word) => ({ text: word, at: at++ }));
          const bullet = words.length > 1 && BULLET.test(words[0].text);
          return { bullet, words: bullet ? words.slice(1) : words };
        })
        .filter((line) => line.words.length > 0),
    )
    .filter((block) => block.length > 0);
}

/** Text on one line reads as a sentence; more is paragraphs and lists. */
export const isSentence = (text: string) => !text.trim().includes("\n");

/**
 * The cleaned text. One line stays a sentence; more become paragraphs and
 * lists. `from` says which said word each written word was kept from.
 */
export function Written({
  text,
  from,
}: {
  text: string;
  from?: (number | undefined)[];
}) {
  const blocks = writtenBlocks(text);
  const line = (written: WrittenLine) =>
    written.words.map((word, index) => (
      <Fragment key={word.at}>
        {index > 0 && " "}
        <span className="setup-kept" data-from={from?.[word.at]}>
          {word.text}
        </span>
      </Fragment>
    ));
  if (isSentence(text))
    return <div className="setup-sentence">{blocks.flat().map(line)}</div>;
  return (
    <div className="setup-solution">
      {blocks.flatMap((block, n) => {
        // Lines side by side that are all items, or all plain, go together.
        const runs: WrittenLine[][] = [];
        for (const written of block) {
          const last = runs[runs.length - 1];
          if (last?.[0].bullet === written.bullet) last.push(written);
          else runs.push([written]);
        }
        return runs.map((run, m) =>
          run[0].bullet ? (
            <ul key={`${n}-${m}`}>
              {run.map((written) => (
                <li key={written.words[0].at}>{line(written)}</li>
              ))}
            </ul>
          ) : (
            <div key={`${n}-${m}`} className="setup-paragraph">
              {run.map((written, index) => (
                <Fragment key={written.words[0].at}>
                  {index > 0 && <br />}
                  {line(written)}
                </Fragment>
              ))}
            </div>
          ),
        );
      })}
    </div>
  );
}

/** The cleanup's timing, in milliseconds after the cleaned text shows. */
export const REVEAL = {
  /** Each butterfly's flight, and the wait before the next one leaves. */
  fly: 1800,
  stagger: 140,
  /** The wings keep beating a moment after landing. */
  settle: 350,
  /** Kept words close up into the cleaned text. */
  keptDelay: 380,
  keptDuration: 760,
};

/** A removed phrase on its butterfly, measured in the frame before it leaves. */
export interface Flight {
  id: number;
  /** Which phrase: its butterfly, tilt and wing rhythm. */
  n: number;
  text: string;
  x: number;
  y: number;
  width: number;
  height: number;
  fontSize: number;
  /** On the sentence's first line, so it hops up to leave. */
  up: boolean;
}

/** Where the phrases may rest: the frame, the controls' lower edge and the
    clearing between the flowers and grass. */
export interface Clearing {
  width: number;
  height: number;
  floor: number;
  left: number;
  right: number;
}

/** Each phrase's resting place: its centre, scale and side of the row. The
    phrases sit side by side at the bottom of the clearing, below the
    controls. They shrink only when a small frame has no room for them. */
export function landings(flights: Flight[], area: Clearing) {
  const { width: W, height: H } = area;
  const size = Math.max(...flights.map((flight) => flight.fontSize));
  const gap = 0.9 * size;
  const spread = Math.max(0.21 * W, 4.35 * size);
  const row = (apart: number) => {
    const centres = [0];
    for (let i = 1; i < flights.length; i++)
      centres.push(
        centres[i - 1] +
          Math.max(apart, (flights[i - 1].width + flights[i].width) / 2 + gap),
      );
    const span =
      centres[centres.length - 1] +
      (flights[0].width + flights[flights.length - 1].width) / 2;
    return { centres, span };
  };
  const room = area.right - area.left;
  let { centres, span } = row(spread);
  if (span > room) ({ centres, span } = row(0));
  // The phrase sits ~1.16em under its butterfly's top and ~0.62em above its
  // text's foot, so it needs about 1.8em of height.
  const scale = Math.max(
    0.6,
    Math.min(1, room / span, (H - area.floor - 6) / (1.8 * size)),
  );
  // Centre the row on the frame, then keep it inside the clearing.
  const first = flights[0].width / 2;
  let start = W / 2 - (span * scale) / 2 + first * scale;
  start += Math.max(0, area.left - (start - first * scale));
  start -= Math.max(0, start - first * scale + span * scale - area.right);
  return flights.map((flight, i) => {
    const y = H - Math.max(0.081 * H, 1.48 * size) + (i % 2) * 0.15 * size;
    const low = area.floor + 1.16 * size * scale + 6;
    const high = H - 0.62 * size * scale;
    return {
      x: start + (centres[i] - centres[0]) * scale,
      y: Math.min(Math.max(y, low), high),
      scale,
      side: Math.sign(i - (flights.length - 1) / 2),
    };
  });
}

const clamp = (value: number, low = 0, high = 1) =>
  Math.min(high, Math.max(low, value));
const lerp = (a: number, b: number, t: number) => a + (b - a) * t;
const smooth = (a: number, b: number, t: number) => {
  const x = clamp((t - a) / (b - a));
  return x * x * (3 - 2 * x);
};
const bezier = (p: number[], t: number) => {
  const u = 1 - t;
  return (
    u * u * u * p[0] +
    3 * u * u * t * p[1] +
    3 * u * t * t * p[2] +
    t ** 3 * p[3]
  );
};
const slope = (p: number[], t: number) => {
  const u = 1 - t;
  return (
    3 * u * u * (p[1] - p[0]) +
    6 * u * t * (p[2] - p[1]) +
    3 * t * t * (p[3] - p[2])
  );
};

/** One phrase's flight as transforms, one every 25 ms. The phrase sweeps
    out around the text, then turns in to land, with its butterfly leaning
    into each turn. */
export function flightFrames(
  flight: Flight,
  to: { x: number; y: number; scale: number; side: number },
  frame: { width: number; height: number },
) {
  const { width: W, height: H } = frame;
  const size = flight.fontSize;
  const x0 = flight.x + flight.width / 2;
  const y0 = flight.y + flight.height / 2;
  const tilt = TILTS[flight.n % TILTS.length];
  // The left half of the row sweeps out left, the right half right, and a
  // phrase in the middle on the side it starts.
  const side = to.side || (x0 > W / 2 ? 1 : -1);
  const edge = W / 2 + side * Math.min(0.39 * W, W / 2 - flight.width / 2 - 12);
  const dir = flight.up ? -1 : 1;
  const px = [x0, edge, lerp(edge, to.x, 0.36), to.x];
  const py = [y0, y0 + dir * 0.19 * H, to.y - 0.03 * H, to.y];
  const word: string[] = [];
  const butterfly: string[] = [];
  const steps = 72;
  for (let k = 0; k <= steps; k++) {
    const p = k / steps;
    const e = 1 - (1 - p) ** 1.65;
    const air = k > 0 && k < steps ? Math.sin(Math.PI * p) : 0;
    const vx = slope(px, e);
    const vy = slope(py, e);
    const length = Math.hypot(vx, vy) || 1;
    // A gentle wobble across the path, and a hop as it lifts off.
    const wobble = Math.min(6, 0.01 * W) * air * Math.sin(5 * Math.PI * p);
    const hop = dir * 1.2 * size * Math.sin(Math.PI * Math.min(p / 0.5, 1));
    const x = bezier(px, e) - (vy / length) * wobble;
    const y = bezier(py, e) + hop + (vx / length) * wobble;
    // The phrase swings a little under its butterfly, never enough to hide it.
    const swing = clamp((-vx / length) * 7, -7, 7) * air;
    const scale = lerp(1, to.scale, smooth(0.25, 0.95, p));
    word.push(
      `translate(${x - flight.width / 2}px, ${y - flight.height / 2}px) rotate(${swing}deg) scale(${scale})`,
    );
    const lean = clamp((vx / length) * 26, -26, 26);
    const bob = -2 * air * Math.sin((2 * Math.PI * p * REVEAL.fly) / 320);
    butterfly.push(
      `rotate(${lerp(tilt, lean, air ** 0.6) - tilt}deg) translateY(${bob}px) scale(${lerp(1, 0.92, smooth(0.25, 0.95, p))})`,
    );
  }
  return { word, butterfly };
}
