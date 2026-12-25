import { useId } from "react";
import { Trans, useTranslation } from "react-i18next";
import { platform } from "@tauri-apps/plugin-os";
import picnic from "@/assets/onboarding/picnic.webp";
import { dictationShortcuts, keycapLabels } from "@/lib/shortcuts";
import { useSettingsStore } from "@/stores/settingsStore";
import { ModalFrame } from "../ui/ModalFrame";
import { XmarkIcon } from "../icons/sf";
import { Butterfly } from "./Butterfly";
import "./butterfly.css";
import "./fonts.css";
import "./allSet.css";

/** The user's shortcut, and how to use it, in one sentence. */
function ShortcutLine() {
  const { t } = useTranslation();
  const settings = useSettingsStore((s) => s.settings);
  const { hold, handsFree } = dictationShortcuts(settings);
  const taught = hold ?? handsFree;
  if (!taught) return null;
  const host = platform();
  const os = host === "macos" || host === "windows" ? host : "linux";
  const marker = "\uFFFC";
  const [before, after] = t(`onboarding.setup.ready.${taught.gesture}`, {
    key: marker,
  }).split(marker);
  return (
    <span>
      {before.trim()}
      <span className="all-set-keys" dir="ltr">
        {keycapLabels(taught.binding.current_binding, os, true).map(
          (name, index) => (
            <kbd key={index}>{name}</kbd>
          ),
        )}
      </span>
      {after?.trim()}
    </span>
  );
}

/**
 * Greets the user over Home once setup's practice ends: where dictation
 * works and their shortcut. Closes with its button, Escape or a click
 * outside.
 */
export function AllSetDialog({ onClose }: { onClose: () => void }) {
  const { t } = useTranslation();
  const titleId = useId();
  const textId = useId();
  return (
    <ModalFrame
      labelledBy={titleId}
      describedBy={textId}
      onDismiss={onClose}
      width={540}
      padded={false}
      className="all-set-panel"
    >
      <div className="all-set">
        <button
          type="button"
          className="all-set-close"
          aria-label={t("common.close")}
          title={t("common.close")}
          onClick={onClose}
        >
          <XmarkIcon />
        </button>
        <img className="all-set-picnic" src={picnic} alt="" draggable={false} />
        <span className="all-set-visitor" aria-hidden="true">
          <Butterfly />
        </span>
        <div className="all-set-copy">
          <h2 id={titleId}>
            <Trans
              i18nKey="onboarding.setup.ready.title"
              components={[<em key="accent" />]}
            />
          </h2>
          <p id={textId}>
            <span>{t("onboarding.setup.ready.where")}</span>
            <ShortcutLine />
          </p>
        </div>
      </div>
    </ModalFrame>
  );
}
