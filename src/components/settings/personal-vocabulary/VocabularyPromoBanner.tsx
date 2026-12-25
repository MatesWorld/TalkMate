import React from "react";
import { useTranslation } from "react-i18next";
import { PromoBody, PromoSlab, HeadlineText } from "../../shared/PromoSlab";

/** The example terms the promo offers; brand names, so never translated. */
const SUGGESTIONS = ["TalkMate", "ChatGPT", "Reddit", "macOS"];

/**
 * The vocabulary promo: the pitch, with tappable example chips that open the
 * add dialog prefilled.
 */
export const VocabularyPromoBanner: React.FC<{
  onUseSuggestion: (term: string) => void;
  onHide: () => void;
}> = ({ onUseSuggestion, onHide }) => {
  const { t } = useTranslation();

  return (
    <PromoSlab backdrop="personalVocabulary" onHide={onHide}>
      <h2 className="text-heading-1 text-text-on-ink">
        {/* The product's name is never translated. */}
        {/* eslint-disable-next-line i18next/no-literal-string */}
        <span>TalkMate</span>
        <HeadlineText text={t("talkmateUi.personalVocabulary.promo.learns")} />
      </h2>
      <PromoBody maxWidth={660}>
        {t("talkmateUi.personalVocabulary.promo.body")}
      </PromoBody>
      <div className="flex flex-wrap gap-2.5 pt-6">
        {SUGGESTIONS.map((term) => (
          <button
            key={term}
            type="button"
            onClick={() => onUseSuggestion(term)}
            data-tip={t("talkmateUi.personalVocabulary.promo.addThisTerm")}
            className="flex h-9 cursor-pointer active:scale-[0.97] items-center rounded-md bg-white/[0.16] px-5 text-body-sm font-medium text-text-on-ink transition-[color,background-color,border-color,scale] duration-100 hover:bg-white/[0.26]"
          >
            {term}
          </button>
        ))}
      </div>
    </PromoSlab>
  );
};
