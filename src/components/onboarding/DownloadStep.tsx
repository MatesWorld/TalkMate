import { useEffect } from "react";
import { useTranslation } from "react-i18next";
import { BackButton, Copy, Heading, plain } from "./Meadow";
import type { SetupModels } from "./useSetupModels";

/**
 * Waiting for the models, with one bar for the download and for getting the
 * speech model ready. It moves on by itself once they are ready. A download
 * that stops says so and offers to try again.
 */
export function DownloadStep({
  models,
  retryFinish,
  onDone,
  onBack,
}: {
  models: SetupModels;
  retryFinish: (() => void) | null;
  onDone: () => void;
  onBack: () => void;
}) {
  const { t } = useTranslation();
  const { progress } = models;
  const ready = models.ready && !retryFinish;
  const failed = models.failed || !!retryFinish;

  // A short "ready" beat, so the next screen does not arrive out of nowhere.
  useEffect(() => {
    if (!ready) return;
    const timer = setTimeout(onDone, 1400);
    return () => clearTimeout(timer);
  }, [ready, onDone]);

  return (
    <>
      <Copy data-state={ready ? "ready" : failed ? "paused" : "preparing"}>
        <Heading
          i18nKey={
            retryFinish
              ? "settings.aiModels.problems.failed"
              : ready
                ? "onboarding.setup.download.ready"
                : failed
                  ? "onboarding.setup.download.paused"
                  : "onboarding.setup.download.downloading"
          }
        />
        {failed && !retryFinish && (
          <p className="setup-text">
            {t("onboarding.setup.download.checkConnection")}
          </p>
        )}
        <div
          className="setup-track"
          role="progressbar"
          aria-label={plain(t("onboarding.setup.download.downloading"))}
          aria-valuemin={0}
          aria-valuemax={100}
          aria-valuenow={Math.floor(progress * 100)}
        >
          <i style={{ width: `${progress * 100}%` }} />
        </div>
        {failed && (
          <div className="setup-actions">
            <button
              type="button"
              className="setup-button"
              onClick={retryFinish ?? models.retry}
            >
              {t("onboarding.setup.download.retry")}
            </button>
          </div>
        )}
      </Copy>
      <BackButton onClick={onBack} />
    </>
  );
}
