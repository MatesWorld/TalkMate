import React from "react";
import { useTranslation } from "react-i18next";
import { PromoBody, PromoSlab, HeadlineText } from "../shared/PromoSlab";

const STARTERS = ["meeting", "todo", "journal"] as const;

const escapeHtml = (text: string) =>
  text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

/** A starter's note: its title as the heading, then an empty line to type on. */
const starterHtml = (title: string) => `<h1>${escapeHtml(title)}</h1><p></p>`;

/**
 * The notes promo: the pitch, with tappable starter chips that open a new
 * note with its title filled in.
 */
export const NotesPromoBanner: React.FC<{
  /** Opens a new note that starts with `html`. */
  onUseStarter: (html: string) => void;
  onHide: () => void;
}> = ({ onUseStarter, onHide }) => {
  const { t } = useTranslation();

  return (
    <PromoSlab backdrop="notes" onHide={onHide}>
      <h2 className="text-heading-1 text-text-on-ink">
        <HeadlineText text={t("talkmateUi.notes.promo.headline")} />
      </h2>
      <PromoBody maxWidth={640}>{t("talkmateUi.notes.promo.body")}</PromoBody>
      <div className="flex flex-wrap gap-2.5 pt-6">
        {STARTERS.map((starter) => {
          const title = t(`talkmateUi.notes.starters.${starter}`);
          return (
            <button
              key={starter}
              type="button"
              onClick={() => onUseStarter(starterHtml(title))}
              data-tip={t("talkmateUi.notes.promo.startThisNote")}
              className="flex h-9 cursor-pointer active:scale-[0.97] items-center rounded-md bg-white/[0.16] px-5 text-body-sm font-medium text-text-on-ink transition-[color,background-color,border-color,scale] duration-100 hover:bg-white/[0.26]"
            >
              {title}
            </button>
          );
        })}
      </div>
    </PromoSlab>
  );
};
