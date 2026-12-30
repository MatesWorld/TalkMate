import type { Update } from "@tauri-apps/plugin-updater";
import { commands, type Result } from "../../bindings";
import { logInternalError } from "@/lib/internalLog";
import { retryDownload } from "./retryDownload";

/** A downloaded, verified update. `apply` restarts the app into it. */
export type PreparedUpdate = {
  version: string;
  /** Marked urgent by the update feed: its prompt comes back sooner. */
  urgent: boolean;
  apply: () => Promise<void>;
  /** Drops this version's download when it must not be installed. */
  discard: () => void;
};

/**
 * The update downloaded but its installer failed. Unlike a download error it
 * is never retried, and the user is always told.
 */
export class UpdateInstallError extends Error {}

function unwrap<T>(result: Result<T, string>): T {
  if (result.status === "error") throw result.error;
  return result.data;
}

export const releaseUpdate = (update: Update) =>
  void update
    .close()
    .catch((error) =>
      logInternalError("Could not release update download", error),
    );

const logRetry = (error: unknown, attempt: number) =>
  logInternalError(
    `Update download attempt ${attempt} failed; retrying`,
    error,
  );

/**
 * Downloads and verifies an update in the background without touching the
 * running app, and takes ownership of `update`. The backend keeps the
 * download: `apply` installs it and restarts, and so does a quit while
 * automatic updates are on. Pass the code used for the check, even if the
 * user has since left preview, so Rust never selects a preview early.
 */
export async function prepareUpdate(
  update: Update,
  previewCode: string | null,
): Promise<PreparedUpdate> {
  const { version } = update;
  // The feed's own answer. A missing mark is not urgent.
  const urgent = update.rawJson?.urgent === true;
  try {
    // Only download errors reach retryDownload; an installer failure is
    // returned out of the retry loop and thrown below.
    const failed = await retryDownload(async () => {
      const result = await commands.stageUpdate(update.rid, previewCode);
      if (result.status === "ok") return null;
      if (result.error.kind === "install") return result.error;
      throw result.error.message;
    }, logRetry);
    if (failed) throw new UpdateInstallError(failed.message);
  } finally {
    // The backend has its own copy by now.
    releaseUpdate(update);
  }
  return {
    version,
    urgent,
    // Returns only when the install failed (on Linux a cancelled password
    // prompt for deb and rpm, or an AppImage that could not be replaced,
    // which keeps the old file). The download is kept, so apply can run
    // again. Windows flat installs exit here and their installer restarts
    // the app.
    apply: async () => {
      unwrap(await commands.restartToUpdate(version));
    },
    discard: () =>
      void commands
        .discardUpdate(version)
        .catch((error) =>
          logInternalError("Could not drop the downloaded update", error),
        ),
  };
}
