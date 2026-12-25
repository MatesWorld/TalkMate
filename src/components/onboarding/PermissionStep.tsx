import { useTranslation } from "react-i18next";
import { BackButton, Copy, Heading, MeadowIcon } from "./Meadow";
import { usePermission, type OSKey } from "./usePermission";

/**
 * Letting TalkMate type: Accessibility on macOS, the input group on Linux.
 * It says where the switch is, and turns into "Ready to type" once the grant
 * lands.
 */
export function PermissionStep({
  kind,
  os,
  onNext,
  onBack,
}: {
  kind: "accessibility" | "input";
  os: OSKey;
  onNext: () => void;
  onBack: () => void;
}) {
  const { t } = useTranslation();
  const { granted, request } = usePermission(kind, os);
  const key = `onboarding.setup.${kind}`;
  return (
    <>
      <Copy data-state={granted ? "granted" : "ask"}>
        <Heading i18nKey={granted ? `${key}.granted` : `${key}.ask`} />
        {!granted && <p className="setup-text">{t(`${key}.help`)}</p>}
        <div className="setup-actions">
          {/* Linux has no grant to check, so Allow just moves on. */}
          {granted ? (
            <button type="button" className="setup-button" onClick={onNext}>
              {t("onboarding.setup.actions.next")}
              <MeadowIcon shape="next" />
            </button>
          ) : (
            <button
              type="button"
              className="setup-button"
              disabled={granted === null}
              onClick={() => (kind === "input" ? onNext() : void request())}
            >
              {t(kind === "accessibility" ? `${key}.open` : `${key}.allow`)}
              <MeadowIcon shape={kind === "accessibility" ? "open" : "next"} />
            </button>
          )}
        </div>
      </Copy>
      <BackButton onClick={onBack} />
    </>
  );
}
