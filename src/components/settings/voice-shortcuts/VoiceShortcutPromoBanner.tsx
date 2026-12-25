import React from "react";
import { useTranslation } from "react-i18next";
import { ArrowRightIcon } from "../../icons/sf";
import { PromoBody, PromoSlab, HeadlineText } from "../../shared/PromoSlab";

/** One offered shortcut, plus the worked example the editor previews it with. */
export interface ShortcutStarter {
  abbreviation: string;
  replacement: string;
  /** The same sentence twice: as spoken with the trigger, and once expanded. */
  spokenExample: string;
  insertedExample: string;
}

/**
 * The shortcuts promo: the pitch, with three tappable starter rows that open
 * the editor prefilled and previewed.
 */
export const VoiceShortcutPromoBanner: React.FC<{
  onUseStarter: (starter: ShortcutStarter) => void;
  onHide: () => void;
}> = ({ onUseStarter, onHide }) => {
  const { t } = useTranslation();

  const starters: ShortcutStarter[] = [
    {
      abbreviation: t("talkmateUi.voiceShortcuts.starters.signOff.say"),
      replacement: t("talkmateUi.voiceShortcuts.starters.signOff.insert"),
      spokenExample: t("talkmateUi.voiceShortcuts.starters.signOff.spoken"),
      insertedExample: t("talkmateUi.voiceShortcuts.starters.signOff.inserted"),
    },
    {
      abbreviation: t("talkmateUi.voiceShortcuts.starters.late.say"),
      replacement: t("talkmateUi.voiceShortcuts.starters.late.insert"),
      spokenExample: t("talkmateUi.voiceShortcuts.starters.late.spoken"),
      insertedExample: t("talkmateUi.voiceShortcuts.starters.late.inserted"),
    },
    {
      abbreviation: t("talkmateUi.voiceShortcuts.starters.linkedin.say"),
      replacement: t("talkmateUi.voiceShortcuts.starters.linkedin.insert"),
      spokenExample: t("talkmateUi.voiceShortcuts.starters.linkedin.spoken"),
      insertedExample: t(
        "talkmateUi.voiceShortcuts.starters.linkedin.inserted",
      ),
    },
  ];

  return (
    <PromoSlab backdrop="voiceShortcuts" onHide={onHide}>
      <h2 className="text-heading-1 text-text-on-ink">
        <HeadlineText text={t("talkmateUi.voiceShortcuts.promo.headline")} />
      </h2>
      <PromoBody maxWidth={640}>
        {t("talkmateUi.voiceShortcuts.promo.body")}
      </PromoBody>
      <div className="grid grid-cols-[max-content_auto_minmax(0,max-content)] justify-start gap-x-3.5 gap-y-2.5 pt-6">
        {starters.map((starter) => (
          <button
            key={starter.abbreviation}
            type="button"
            onClick={() => onUseStarter(starter)}
            data-tip={t("talkmateUi.voiceShortcuts.promo.addThisShortcut")}
            // The whole row brightens on hover — trigger, arrow, and body.
            className="group col-span-3 grid cursor-pointer grid-cols-subgrid items-center text-start text-text-on-ink"
          >
            <span className="rounded-md bg-white/[0.16] px-4 py-[11px] text-caption font-medium transition-colors group-hover:bg-white/[0.26]">
              {`“${starter.abbreviation}”`}
            </span>
            <ArrowRightIcon className="shrink-0 opacity-60 group-hover:opacity-100" />
            <span className="justify-self-start max-w-full truncate rounded-md bg-white/[0.10] px-[18px] py-[11px] text-caption opacity-[0.92] group-hover:opacity-100">
              {starter.replacement}
            </span>
          </button>
        ))}
      </div>
    </PromoSlab>
  );
};
