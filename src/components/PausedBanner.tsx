import { useTranslation } from "react-i18next";
import { MicOffIcon } from "./icons/sf";
import { SecondaryButton } from "./shared/dialogChrome";
import { usePaused } from "@/hooks/usePaused";

/**
 * Shown while TalkMate is paused from the tray: its shortcuts and the
 * microphone are off. History and settings work as usual. Home hides it: its
 * hero says so and offers Resume. It stays mounted there, so it knows of a
 * pause before the next page shows.
 */
const PausedBanner: React.FC<{ hidden?: boolean }> = ({ hidden = false }) => {
  const { t } = useTranslation();
  const { paused, resume } = usePaused();

  if (!paused || hidden) {
    return null;
  }

  return (
    <div
      role="status"
      className="w-full rounded-lg border border-border bg-surface-raised px-4 py-3"
    >
      <div className="flex items-center gap-3">
        <MicOffIcon className="shrink-0 text-text-muted" />
        <p className="min-w-0 flex-1 text-body-sm">
          <span className="font-medium">{t("pause.title")}</span>{" "}
          <span className="text-text-muted">{t("pause.description")}</span>
        </p>
        <SecondaryButton
          size="compact"
          className="shrink-0"
          onClick={() => void resume()}
        >
          {t("pause.resume")}
        </SecondaryButton>
      </div>
    </div>
  );
};

export default PausedBanner;
