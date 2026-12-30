import { useTranslation } from "react-i18next";
import { FallbackCheckmarkIcon } from "@/components/icons/sf";

export const COPY_LABEL_KEYS = {
  idle: "talkmateUi.common.copy",
  copied: "talkmateUi.fallback.copied",
  failed: "talkmateUi.fallback.copyFailed",
} as const;

export type CopyState = keyof typeof COPY_LABEL_KEYS;

/** The copy button's labels, stacked so the button keeps the widest one's
    width as Copy turns to Copied. */
export const CopyLabel: React.FC<{ state: CopyState }> = ({ state }) => {
  const { t } = useTranslation();
  return (
    <span className="fb-copy-label" aria-hidden="true">
      {(["idle", "copied", "failed"] as const).map((candidate) => (
        <span
          key={candidate}
          className={`fb-copy-state${candidate === "copied" ? " fb-copied" : ""}${candidate === state ? "" : " hidden"}`}
        >
          {t(COPY_LABEL_KEYS[candidate])}
          {candidate === "copied" && <FallbackCheckmarkIcon />}
        </span>
      ))}
    </span>
  );
};
