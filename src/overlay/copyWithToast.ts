import { commands, type Screenshot } from "@/bindings";
import { copyDictation } from "@/lib/screenshots";

/** A copy that fails is tried again this often before a toast says so. */
const COPY_ATTEMPTS = 3;
const COPY_RETRY_MS = 120;

const wait = (ms: number) => new Promise((done) => setTimeout(done, ms));

/**
 * Copies with Tauri's clipboard command, then says how it went: a toast takes
 * the place of the card or the TalkMate Bar. The overlay is never the key
 * window, so the browser's clipboard refuses, and another app may hold the
 * system clipboard for a moment, so a plain copy is tried a few times.
 *
 * `current` is asked before the toast shows: something else may have taken
 * the surface's place by then. With `again`, a failure's own toast is on
 * screen already and stays.
 */
export async function copyWithToast(
  text: string,
  screenshots: Screenshot[] = [],
  html?: Promise<string>,
  current: () => boolean = () => true,
  again = false,
): Promise<void> {
  for (let attempt = 1; ; attempt++) {
    try {
      // A retry reads the screenshots again.
      await copyDictation(text, screenshots, attempt === 1 ? html : undefined);
      break;
    } catch (error) {
      if (attempt < COPY_ATTEMPTS) {
        await wait(COPY_RETRY_MS);
        continue;
      }
      console.error("Could not copy:", error);
      if (current() && !again)
        await commands.showResultToast({
          kind: "copy_failed",
          text,
          screenshots,
        });
      return;
    }
  }
  if (current()) await commands.showResultToast({ kind: "copied" });
}
