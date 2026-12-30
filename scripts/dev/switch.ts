import {
  existsSync,
  readFileSync,
  readdirSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { exclusive, tryLock } from "./shared";

// Each launcher owns its own window and web server. Ask it to close through
// its mailbox; never stop a process by name or by a saved PID.
async function closeOtherWindows(sessions: string, keep: string[]) {
  await Promise.all(
    readdirSync(sessions).map(async (other) => {
      if (!/^[0-9a-f]{16}$/.test(other) || keep.includes(other)) return;
      const folder = join(sessions, other);
      if (!existsSync(join(folder, "ready"))) return;
      const lock = join(folder, "desktop.sqlite");
      let release = tryLock(lock);
      if (!release) {
        writeFileSync(join(folder, "close"), String(Date.now()));
        const deadline = Date.now() + 60_000;
        while (!(release = tryLock(lock))) {
          if (Date.now() > deadline)
            throw new Error(
              "The previous preview is still busy. Finish your dictation and try again.",
            );
          await Bun.sleep(50);
        }
      }
      release();
    }),
  );
}

export async function requestDesktop(
  cache: string,
  checkout: string,
  compare: boolean,
) {
  const sessions = join(cache, "sessions");
  const session = join(sessions, checkout);
  const gate = join(cache, "desktop-switch.sqlite");
  const requested = join(cache, "desktop-requests.json");
  const ready = join(session, "ready");
  const wanted = (): Record<string, "single" | "compare"> =>
    existsSync(requested) ? JSON.parse(readFileSync(requested, "utf8")) : {};
  return exclusive(gate, async () => {
    const next = compare ? { ...wanted() } : {};
    next[checkout] = compare ? "compare" : "single";
    writeFileSync(requested + ".next", JSON.stringify(next));
    renameSync(requested + ".next", requested);
    const release = tryLock(join(session, "desktop.sqlite"));
    if (!release) {
      if (existsSync(ready)) {
        if (!compare) await closeOtherWindows(sessions, [checkout]);
        writeFileSync(join(session, "focus"), String(Date.now()));
      }
      return;
    }
    rmSync(ready, { force: true });
    return {
      session,
      // Keep the old window through a failed build. A slow build must not
      // replace a more recent choice made in a different thread.
      activate: () =>
        exclusive(gate, async () => {
          const latest = wanted();
          if (!latest[checkout]) return false;
          if (latest[checkout] === "single")
            await closeOtherWindows(sessions, Object.keys(latest));
          writeFileSync(ready, "");
          return true;
        }),
      release: () => {
        rmSync(ready, { force: true });
        release();
      },
    };
  });
}
