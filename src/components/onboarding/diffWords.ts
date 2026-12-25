export interface WordChange {
  text: string;
  /** How a kept word was said, before the cleanup restyled it. */
  spoken?: string;
  kind: "keep" | "drop" | "add";
}

const NUMBERS = [
  "zero",
  "one",
  "two",
  "three",
  "four",
  "five",
  "six",
  "seven",
  "eight",
  "nine",
  "ten",
  "eleven",
  "twelve",
];

/** Case, punctuation and "two" for "2" don't make two words different. */
const comparable = (word: string) => {
  const bare = word
    .toLowerCase()
    .replace(/['’]/g, "")
    .replace(/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$/gu, "");
  const number = NUMBERS.indexOf(bare);
  return number >= 0 ? String(number) : bare;
};

const words = (text: string) => text.trim().split(/\s+/).filter(Boolean);

/** Lines up what was said with what was written, word by word, using the
    longest common subsequence. Kept words take the written spelling. */
export function diffWords(said: string, wrote: string): WordChange[] {
  const before = words(said);
  const after = words(wrote);
  const a = before.map(comparable);
  const b = after.map(comparable);
  // Two bits of bare punctuation are not the same word.
  const same = (i: number, j: number) => a[i] !== "" && a[i] === b[j];
  const lengths = Array.from({ length: a.length + 1 }, () =>
    new Array<number>(b.length + 1).fill(0),
  );
  for (let i = a.length - 1; i >= 0; i--) {
    for (let j = b.length - 1; j >= 0; j--) {
      lengths[i][j] = same(i, j)
        ? lengths[i + 1][j + 1] + 1
        : Math.max(lengths[i + 1][j], lengths[i][j + 1]);
    }
  }
  const changes: WordChange[] = [];
  let i = 0;
  let j = 0;
  while (i < a.length || j < b.length) {
    if (i < a.length && j < b.length && same(i, j)) {
      changes.push({ text: after[j], spoken: before[i], kind: "keep" });
      i++;
      j++;
    } else if (
      i < a.length &&
      (j === b.length || lengths[i + 1][j] >= lengths[i][j + 1])
    ) {
      changes.push({ text: before[i], kind: "drop" });
      i++;
    } else {
      changes.push({ text: after[j], kind: "add" });
      j++;
    }
  }
  return changes;
}
