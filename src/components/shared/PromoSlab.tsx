import React from "react";
import { useTranslation } from "react-i18next";
import { InfoCircleIcon, XmarkIcon } from "../icons/sf";
import backdropVocab from "@/assets/backdrops/backdrop-vocab.png";
import backdropShortcuts from "@/assets/backdrops/backdrop-shortcuts.png";
import backdropNotes from "@/assets/backdrops/backdrop-notes.png";

const BACKDROPS = {
  personalVocabulary: backdropVocab,
  voiceShortcuts: backdropShortcuts,
  notes: backdropNotes,
} as const;

/**
 * The promo slab: a pitch laid over a backdrop photograph with the design's
 * angled scrim, and a circular button to hide it. Callers supply the headline,
 * the body, and the tappable starters.
 */
export const PromoSlab: React.FC<{
  backdrop: keyof typeof BACKDROPS;
  onHide: () => void;
  children: React.ReactNode;
}> = ({ backdrop, onHide, children }) => {
  const { t } = useTranslation();
  return (
    <div className="on-ink relative overflow-hidden rounded-xl bg-night px-[38px] py-[34px]">
      <img
        src={BACKDROPS[backdrop]}
        alt=""
        className="absolute inset-0 h-full w-full object-cover"
      />
      <div className="absolute inset-0 backdrop-scrim" />
      <button
        type="button"
        onClick={onHide}
        data-tip={t("talkmateUi.collection.promoHide")}
        aria-label={t("talkmateUi.collection.promoHide")}
        className="absolute end-5 top-5 z-10 flex h-[34px] w-[34px] cursor-pointer active:scale-[0.94] items-center justify-center rounded-md bg-white/[0.14] text-text-on-ink transition-[color,background-color,border-color,scale] duration-100 hover:bg-white/[0.24]"
      >
        <XmarkIcon />
      </button>
      <div className="relative">{children}</div>
    </div>
  );
};

/** A banner headline's text, all in Inter. The translations still mark one
    word between asterisks, from when it was set in the serif; the marks are
    dropped here. */
export const HeadlineText: React.FC<{ text: string }> = ({ text }) => (
  <span>{text.split("*").join("")}</span>
);

/** The slab's body copy, under the headline. */
export const PromoBody: React.FC<{
  maxWidth: number;
  children: React.ReactNode;
}> = ({ maxWidth, children }) => (
  <p
    className="pt-3.5 text-body-sm text-text-on-ink/[0.72]"
    style={{ maxWidth }}
  >
    {children}
  </p>
);

/** The dashed chip that brings a hidden promo back. */
export const PromoReopenChip: React.FC<{
  label: string;
  onShow: () => void;
}> = ({ label, onShow }) => (
  <button
    type="button"
    onClick={onShow}
    className="flex h-[34px] cursor-pointer active:scale-[0.97] items-center gap-2.5 rounded-md border border-dashed border-border-subtle ps-[11px] pe-3.5 text-[13px] font-medium text-text-muted transition-[color,background-color,border-color,scale] duration-100 hover:border-accent hover:bg-surface-hover hover:text-accent"
  >
    <InfoCircleIcon />
    {label}
  </button>
);
