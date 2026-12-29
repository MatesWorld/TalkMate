import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { check, type Update } from "@tauri-apps/plugin-updater";
import { getVersion } from "@tauri-apps/api/app";
import { listen } from "@tauri-apps/api/event";
import { toast } from "@ui-sdk/react/toast";
import { useSettings } from "../../hooks/useSettings";
import { commands } from "../../bindings";
import { UpdateDialog } from "./UpdateDialog";
import { UpdatePrompt } from "./UpdatePrompt";
import { isUpdateSnoozed, snoozeUpdate } from "./updateSnooze";
import { retryDownload } from "./retryDownload";
import {
  prepareUpdate,
  UpdateInstallError,
  type PreparedUpdate,
} from "./updateInstaller";
import {
  forgetPendingUpdate,
  rememberPendingUpdate,
  takePendingUpdate,
} from "./pendingUpdate";
import { logInternalError } from "@/lib/internalLog";
import { setUpdateStatus, useUpdateStatus } from "./updateStatus";

const TOAST_ID = "update-notifier";

/**
 * Who asked for a check. "dialog" (the tray menu) shows every outcome in the
 * dialog. "button" (Settings) shows progress on the button itself, and
 * "automatic" shows nothing; both open the prompt only for a ready update.
 * An automatic check's prompt waits for a quiet moment and for "Not now" to
 * run out (see `offer`).
 */
type CheckSource = "automatic" | "dialog" | "button";

/** What the update dialog is currently showing. */
type ModalState =
  | { kind: "checking" }
  | { kind: "upToDate" }
  | { kind: "failed" }
  | { kind: "installFailed" }
  | { kind: "downloading" }
  /** `failed`: the last "Update & restart" did not install it. */
  | { kind: "ready"; version: string; failed?: boolean };

/** How often a waiting prompt looks for a quiet moment. */
const QUIET_CHECK_MS = 5_000;

/** Whether something else has the user's attention: a dictation, or
    another dialog, prompt or menu in this window. */
async function isBusy() {
  if (document.querySelector("[role=dialog], [role=alertdialog], [role=menu]"))
    return true;
  try {
    return (await commands.isRecording()) === true;
  } catch {
    return false;
  }
}

/**
 * Checks on launch, on the backend's schedule (every hour, after the
 * computer wakes, and at midnight in Brisbane), on request, and when
 * the tester's preview code changes. A found update downloads in the
 * background with no prompt; the prompt appears once it is ready, and
 * installing is then just a restart. Quitting installs it too, where that
 * needs no password (see `staged_update.rs`). With automatic updates off
 * only a check by hand runs, and nothing installs until "Update & restart".
 * A check from the tray menu shows every outcome in one dialog (checking, up
 * to date, failed, downloading, ready); one from the Settings update button
 * shows on that button, through `updateStatus`. Only one check runs at a
 * time, so a request during a pending check is dropped.
 */
const UpdateNotifier: React.FC = () => {
  const { t } = useTranslation();
  const { settings, isLoading } = useSettings();
  const settingsLoaded = !isLoading && settings !== null;
  const updateChecksEnabled = settings?.update_checks_enabled ?? false;
  const automaticRef = useRef(updateChecksEnabled);
  automaticRef.current = updateChecksEnabled;
  const previewCode = settings?.preview_code ?? null;
  const previewCodeRef = useRef(previewCode);
  previewCodeRef.current = previewCode;
  const busyRef = useRef(false);
  /** A check by hand waits for the check under way to end. */
  const queuedRef = useRef(false);
  const preparingRef = useRef(false);
  const downloadDismissedRef = useRef(false);
  const preparedRef = useRef<PreparedUpdate | null>(null);
  const applyingRef = useRef(false);
  const [modal, setModal] = useState<ModalState | null>(null);
  const modalRef = useRef(modal);
  modalRef.current = modal;
  const [currentVersion, setCurrentVersion] = useState("");
  const dismissedRef = useRef(false);
  /** The timer of a prompt waiting for a quiet moment. */
  const waitingRef = useRef<number | undefined>(undefined);

  /** Frees the Rust-side handle of an update that will not install. */
  const release = (update: Update) =>
    void update
      .close()
      .catch((error) =>
        logInternalError("Could not release update download", error),
      );

  // After "Update & restart": show the window again, which the user had open
  // (a start at login would otherwise stay in the tray), or report an update
  // that the restart did not install.
  useEffect(() => {
    getVersion()
      .then((version) => {
        setCurrentVersion(version);
        const outcome = takePendingUpdate(version);
        if (outcome === "installed") {
          commands
            .showMainWindowCommand()
            .catch((error) =>
              logInternalError("Could not show the window", error),
            );
        } else if (outcome === "failed") {
          toast.error(t("footer.updateFailed"), { id: TOAST_ID });
        }
      })
      .catch((error) => logInternalError("Could not read app version", error));
    // Runs once per launch.
  }, []);

  /**
   * Shows the prompt for the ready update. One the user `asked` for shows at
   * once. Otherwise it stays hidden while "Not now" lasts, and never
   * interrupts a dictation or covers another dialog: it waits for both to
   * end.
   */
  const offer = useCallback((asked: boolean) => {
    window.clearTimeout(waitingRef.current);
    waitingRef.current = undefined;
    const ready = preparedRef.current;
    if (!ready) return;
    const show = () => setModal({ kind: "ready", version: ready.version });
    if (asked) return show();
    const attempt = async () => {
      waitingRef.current = undefined;
      // This dialog may be showing a manual check's result meanwhile. With
      // automatic updates off the prompt never comes by itself.
      if (modalRef.current || !automaticRef.current) return;
      if (isUpdateSnoozed(ready.version, ready.urgent, Date.now())) return;
      const busy = await isBusy();
      if (
        waitingRef.current !== undefined ||
        modalRef.current ||
        preparingRef.current ||
        preparedRef.current !== ready ||
        !automaticRef.current
      )
        return;
      if (busy) waitingRef.current = window.setTimeout(attempt, QUIET_CHECK_MS);
      else show();
    };
    void attempt();
  }, []);
  useEffect(() => () => window.clearTimeout(waitingRef.current), []);

  /** Runs `runCheck` from callbacks defined before it. */
  const runCheckRef = useRef<(source: CheckSource) => Promise<void>>(
    async () => {},
  );
  /** True once the preview code differs from `code`, the one a check used. */
  const isStale = (code: string | null) => code !== previewCodeRef.current;

  /**
   * Downloads in the background, then offers the restart. A download for a
   * preview code that has since changed is dropped and checked again, so
   * leaving preview never installs a preview.
   */
  const prepare = useCallback(
    async (update: Update, source: CheckSource, code: string | null) => {
      const manual = source === "dialog";
      // A prompt waiting for quiet belongs to the previous download.
      window.clearTimeout(waitingRef.current);
      waitingRef.current = undefined;
      preparingRef.current = true;
      downloadDismissedRef.current = false;
      setUpdateStatus({ kind: "downloading" });
      if (manual) setModal({ kind: "downloading" });
      try {
        const prepared = await prepareUpdate(update, code);
        if (isStale(code)) {
          prepared.discard();
          setUpdateStatus({ kind: "idle", upToDate: false });
          if (modalRef.current?.kind === "downloading") setModal(null);
          return;
        }
        // The backend keeps one download: this one took the last one's place.
        preparedRef.current = prepared;
        setUpdateStatus({ kind: "ready", version: prepared.version });
        if (downloadDismissedRef.current) return;
        // A newer version than the one declined asks at once. So does one
        // the dialog is waiting for (a check by hand during this download),
        // or whose older version's prompt is open.
        const watched =
          modalRef.current?.kind === "downloading" ||
          modalRef.current?.kind === "ready";
        offer(manual || source === "button" || watched);
      } catch (error) {
        logInternalError("Failed to prepare update", error);
        const ready = preparedRef.current;
        setUpdateStatus(
          ready
            ? { kind: "ready", version: ready.version }
            : { kind: "idle", upToDate: false },
        );
        if (modalRef.current?.kind === "downloading") {
          setModal({ kind: "installFailed" });
        } else if (error instanceof UpdateInstallError || source === "button") {
          // A failed installer is always reported; a failed download on an
          // automatic check stays silent and is retried at the next check.
          toast.error(t("footer.updateFailed"), { id: TOAST_ID });
        }
      } finally {
        preparingRef.current = false;
        if (isStale(code)) void runCheckRef.current("automatic");
      }
    },
    [t, offer],
  );

  const runCheck = useCallback(
    async (source: CheckSource) => {
      if (source === "automatic" && !automaticRef.current) return;
      if (busyRef.current) {
        // A check by hand is never dropped: it shows it is checking, and
        // runs once the check under way has ended.
        if (source === "dialog") {
          queuedRef.current = true;
          setModal({ kind: "checking" });
        }
        return;
      }
      busyRef.current = true;
      dismissedRef.current = false;
      const manual = source === "dialog";
      const duringDownload = preparingRef.current;
      const idle = () => useUpdateStatus.getState().status.kind === "idle";
      if (idle()) setUpdateStatus({ kind: "checking" });
      if (manual) setModal({ kind: "checking" });
      const code = previewCodeRef.current;
      try {
        const update = await retryDownload(
          () =>
            check({
              timeout: 15_000,
              // The update feed offers preview builds only to a valid code.
              headers: code ? { "X-TalkMate-Preview-Code": code } : undefined,
            }),
          (error, attempt) => {
            logInternalError(
              `Update check attempt ${attempt} failed; retrying`,
              error,
            );
          },
        );
        if (dismissedRef.current || isStale(code)) {
          if (update) release(update);
          if (manual && !dismissedRef.current) setModal(null);
          return;
        }
        if (!update) {
          if (!preparingRef.current && !preparedRef.current)
            setUpdateStatus({ kind: "idle", upToDate: true });
          if (manual) setModal({ kind: "upToDate" });
          return;
        }
        if (preparedRef.current?.version === update.version) {
          release(update);
          // An overlapping check may finish after the dismissed download.
          if (
            source === "automatic" &&
            duringDownload &&
            downloadDismissedRef.current
          )
            return;
          offer(source !== "automatic");
        } else if (preparingRef.current) {
          release(update);
          setUpdateStatus({ kind: "downloading" });
          if (manual) {
            downloadDismissedRef.current = false;
            setModal({ kind: "downloading" });
          }
        } else {
          void prepare(update, source, code);
        }
      } catch (error) {
        logInternalError("Failed to check for updates", error);
        if (manual && !dismissedRef.current) setModal({ kind: "failed" });
        if (source === "button")
          toast.error(t("footer.checkFailed"), { id: TOAST_ID });
      } finally {
        busyRef.current = false;
        // A check that failed or was dismissed leaves nothing to show.
        if (useUpdateStatus.getState().status.kind === "checking")
          setUpdateStatus({ kind: "idle", upToDate: false });
        // The check that a code change started was dropped while this one ran.
        if (queuedRef.current) {
          queuedRef.current = false;
          void runCheckRef.current("dialog");
        } else if (isStale(code)) void runCheckRef.current("automatic");
      }
    },
    [prepare, offer, t],
  );
  runCheckRef.current = runCheck;

  // A new or removed code drops a build fetched under the old one, so
  // leaving preview never installs a preview already downloaded.
  const previewChoiceRef = useRef(previewCode);
  useEffect(() => {
    if (previewChoiceRef.current === previewCode) return;
    previewChoiceRef.current = previewCode;
    preparedRef.current?.discard();
    preparedRef.current = null;
    window.clearTimeout(waitingRef.current);
    waitingRef.current = undefined;
    if (useUpdateStatus.getState().status.kind === "ready")
      setUpdateStatus({ kind: "idle", upToDate: false });
    if (modalRef.current?.kind === "ready") setModal(null);
  }, [previewCode]);

  // Checks by hand work whether or not automatic updates are on.
  useEffect(() => {
    if (!settingsLoaded) return;
    const listener = listen("check-for-updates", () => void runCheck("dialog"));
    // The Settings update button: a ready update opens its prompt again,
    // "Not now" or not. Anything else is a check.
    useUpdateStatus.setState({
      press: () => {
        if (preparedRef.current) offer(true);
        else void runCheck("button");
      },
    });
    return () => {
      useUpdateStatus.setState({ press: () => {} });
      listener.then((unlisten) => unlisten());
    };
  }, [settingsLoaded, runCheck, offer]);

  useEffect(() => {
    if (!settingsLoaded || !updateChecksEnabled) return;
    void runCheck("automatic");
    const listener = listen(
      "check-for-updates-automatically",
      () => void runCheck("automatic"),
    );
    return () => {
      listener.then((unlisten) => unlisten());
    };
    // A new or removed preview code checks again right away.
  }, [settingsLoaded, updateChecksEnabled, previewCode, runCheck]);

  if (!modal) return null;

  const dismiss = () => {
    dismissedRef.current = true;
    queuedRef.current = false;
    setModal(null);
  };

  if (modal.kind === "ready") {
    const restart = async () => {
      const prepared = preparedRef.current;
      if (!prepared || applyingRef.current) return;
      applyingRef.current = true;
      setModal(null);
      toast.loading(t("footer.installing"), { id: TOAST_ID });
      rememberPendingUpdate(prepared.version);
      try {
        await prepared.apply();
      } catch (error) {
        // E.g. a cancelled Linux password prompt (deb/rpm). The app keeps
        // running as is; the dialog comes back saying so, with the same
        // download ready to try again.
        forgetPendingUpdate();
        logInternalError("Failed to install update", error);
        toast.dismiss(TOAST_ID);
        setModal({ kind: "ready", version: prepared.version, failed: true });
      } finally {
        applyingRef.current = false;
      }
    };
    if (modal.failed)
      return (
        <UpdateDialog
          kind="notInstalled"
          currentVersion={currentVersion}
          version={modal.version}
          onDismiss={dismiss}
          onInstall={() => void restart()}
        />
      );
    return (
      <UpdatePrompt
        onNotNow={() => {
          snoozeUpdate(modal.version, Date.now());
          dismiss();
        }}
        onInstall={() => void restart()}
      />
    );
  }

  if (modal.kind === "downloading") {
    return (
      <UpdateDialog
        kind="downloading"
        currentVersion={currentVersion}
        onDismiss={() => {
          downloadDismissedRef.current = true;
          dismiss();
        }}
      />
    );
  }

  return (
    <UpdateDialog
      kind={modal.kind}
      currentVersion={currentVersion}
      onDismiss={dismiss}
      onRetry={() => void runCheck("dialog")}
    />
  );
};

export default UpdateNotifier;
