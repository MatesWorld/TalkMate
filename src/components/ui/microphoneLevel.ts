/** Average the bins, boost speech and smooth between microphone updates. */
export function microphoneLevel(previous: number, levels: number[]) {
  const mean = levels.length
    ? levels.reduce(
        (sum, value) =>
          sum + (Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0),
        0,
      ) / levels.length
    : 0;
  const target = Math.min(1, mean * 4);
  return previous * 0.6 + target * 0.4;
}
