import React, { useEffect, useRef } from "react";
import { useTranslation } from "react-i18next";
import { type as osType } from "@tauri-apps/plugin-os";
import { toast } from "@ui-sdk/react/toast";
import { commands, type Screenshot } from "@/bindings";
import {
  screenshotSrc,
  splitMarkers,
  useScreenshotDrag,
} from "@/lib/screenshots";
import { ChevronRightIcon } from "../icons/sf";
import { Dialog } from "../ui/Dialog";
import { PrimaryButton } from "../shared/dialogChrome";

/** A dictation's text with its `[image n]` markers as buttons. */
export function MarkedText({
  text,
  shots,
  selected,
  onOpen,
  renderText = (part) => part,
  chipClassName = "",
}: {
  text: string;
  shots: Screenshot[];
  selected?: number;
  onOpen: (index: number) => void;
  renderText?: (part: string) => React.ReactNode;
  chipClassName?: string;
}) {
  const { t } = useTranslation();
  return (
    <>
      {splitMarkers(text).map((part, index) => {
        if (typeof part === "string")
          return (
            <React.Fragment key={index}>{renderText(part)}</React.Fragment>
          );
        const at = shots.findIndex((shot) => shot.number === part.number);
        if (at < 0) return part.text;
        return (
          <button
            key={index}
            type="button"
            onClick={(e) => {
              e.stopPropagation();
              onOpen(at);
            }}
            aria-label={t("talkmateUi.screenshots.number", {
              number: part.number,
            })}
            aria-current={at === selected ? "true" : undefined}
            className={`mx-px inline-block cursor-pointer rounded-xs px-[5px] align-baseline font-medium leading-[1.4] whitespace-nowrap shadow-[inset_0_0_0_1px_var(--color-border)] ${
              at === selected
                ? "bg-highlight font-semibold text-text-primary"
                : "bg-surface-subtle text-text-secondary hover:text-text-primary"
            } ${chipClassName}`}
          >
            {part.text}
          </button>
        );
      })}
    </>
  );
}

/** The first screenshots, stacked, with how many there are. */
export function ScreenshotStack({
  shots,
  onOpen,
}: {
  shots: Screenshot[];
  onOpen: () => void;
}) {
  const { t } = useTranslation();
  const drag = useScreenshotDrag();
  const [front, back] = shots;
  const card =
    "absolute h-[33px] w-[52px] overflow-hidden rounded-xs bg-white shadow-[0_0_0_1px_var(--color-border-subtle)]";
  return (
    <button
      type="button"
      onClick={onOpen}
      aria-label={t("talkmateUi.screenshots.count", { count: shots.length })}
      data-tip={t("talkmateUi.screenshots.count", { count: shots.length })}
      className="relative -mt-0.5 me-1 h-10 w-[60px] shrink-0 cursor-pointer rounded-xs"
      {...drag(shots.map((shot) => shot.id))}
    >
      {back && (
        <span className={`${card} start-[7px] top-0 opacity-75`}>
          <img
            src={screenshotSrc(back)}
            alt=""
            draggable={false}
            className="size-full object-cover object-left-top"
          />
        </span>
      )}
      <span
        className={`${card} start-0 top-1.5 shadow-[0_0_0_1px_var(--color-border-subtle),0_2px_6px_rgba(0,0,0,0.25)]`}
      >
        <img
          src={screenshotSrc(front)}
          alt=""
          draggable={false}
          className="size-full object-cover object-left-top"
        />
      </span>
      <span className="absolute -end-0.5 -bottom-1 h-[18px] min-w-[18px] rounded-full bg-text-primary px-[5px] text-center text-eyebrow leading-[18px] text-surface tabular-nums shadow-[0_0_0_2px_var(--color-surface)]">
        {shots.length}
      </span>
    </button>
  );
}

/**
 * A dictation's screenshots, large. The whole dictation sits above in muted
 * text, the marker of the screenshot on show highlighted. Arrow keys and the
 * side buttons move between screenshots; Cmd/Ctrl+C copies the one on show.
 * The large image can be dragged out.
 */
export function ScreenshotViewer({
  text,
  shots,
  when,
  index,
  onIndexChange,
  onClose,
}: {
  text: string;
  shots: Screenshot[];
  /** When the dictation was made, as shown beside the title. */
  when: string;
  index: number;
  onIndexChange: (index: number) => void;
  onClose: () => void;
}) {
  const { t } = useTranslation();
  const drag = useScreenshotDrag();
  const strip = useRef<HTMLDivElement>(null);
  const isMac = osType() === "macos";
  const transcript = useRef<HTMLParagraphElement>(null);
  const shot = shots[index];
  const go = (by: number) => {
    const next = index + by;
    if (next >= 0 && next < shots.length) onIndexChange(next);
  };
  const copy = async () => {
    if (!shot) return;
    const result = await commands.copyScreenshot(shot.id).catch(() => null);
    if (result?.status === "ok") toast.success(t("talkmateUi.fallback.copied"));
    else toast.error(t("talkmateUi.fallback.copyFailed"));
  };
  const keys = useRef({ go, copy });
  keys.current = { go, copy };

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const rtl = document.dir === "rtl";
      if (e.key === "ArrowLeft") keys.current.go(rtl ? 1 : -1);
      else if (e.key === "ArrowRight") keys.current.go(rtl ? -1 : 1);
      else if (
        e.key.toLowerCase() === "c" &&
        (isMac ? e.metaKey : e.ctrlKey) &&
        !window.getSelection()?.toString()
      )
        void keys.current.copy();
      else return;
      e.preventDefault();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [isMac]);

  // A long transcript and the thumbnail row scroll independently.
  useEffect(() => {
    transcript.current
      ?.querySelector('[aria-current="true"]')
      ?.scrollIntoView({ block: "nearest" });
    strip.current?.children[index]?.scrollIntoView({
      block: "nearest",
      inline: "nearest",
    });
  }, [index]);

  if (!shot) return null;
  const side =
    "absolute top-1/2 -mt-4 grid size-8 cursor-pointer place-items-center rounded-md border border-border-strong bg-surface-raised text-text-primary hover:bg-surface active:scale-[0.97]";
  return (
    <Dialog
      open
      onOpenChange={(open) => !open && onClose()}
      title={t("talkmateUi.screenshots.ofTotal", {
        number: index + 1,
        total: shots.length,
      })}
      actions={
        <span className="me-1.5 text-supporting text-text-muted">{when}</span>
      }
      closeLabel={t("common.close")}
      width={620}
      contentClassName="flex flex-col"
    >
      <p
        ref={transcript}
        className="mb-3.5 max-h-25 shrink-0 overflow-y-auto text-caption text-text-muted select-text"
      >
        <MarkedText
          text={text}
          shots={shots}
          selected={index}
          onOpen={onIndexChange}
          chipClassName="text-supporting"
        />
      </p>
      <div className="relative aspect-[572/357] w-full shrink-0 overflow-hidden rounded-xl bg-surface-sunk shadow-[0_0_0_1px_var(--color-border)]">
        <img
          src={screenshotSrc(shot)}
          alt={t("talkmateUi.screenshots.number", { number: shot.number })}
          className="size-full cursor-grab object-contain active:cursor-grabbing"
          {...drag([shot.id])}
        />
        {index > 0 && (
          <button
            type="button"
            className={`${side} start-2.5`}
            aria-label={t("settings.general.draw.previous")}
            onClick={() => go(-1)}
          >
            <ChevronRightIcon className="rotate-180 rtl:rotate-0" />
          </button>
        )}
        {index < shots.length - 1 && (
          <button
            type="button"
            className={`${side} end-2.5`}
            aria-label={t("settings.general.draw.next")}
            onClick={() => go(1)}
          >
            <ChevronRightIcon className="rtl:rotate-180" />
          </button>
        )}
      </div>
      <div className="mt-3 flex items-center gap-3">
        <div
          ref={strip}
          className="flex min-w-0 flex-1 gap-2 overflow-x-auto p-0.5 [scrollbar-width:none]"
        >
          {shots.map((one, at) => (
            <button
              key={one.id}
              type="button"
              onClick={() => onIndexChange(at)}
              aria-label={t("talkmateUi.screenshots.number", {
                number: one.number,
              })}
              aria-current={at === index}
              className={`h-[45px] w-[72px] shrink-0 cursor-pointer overflow-hidden rounded-sm bg-white ${
                at === index
                  ? "shadow-[0_0_0_2px_var(--color-text-primary)]"
                  : "opacity-60 shadow-[0_0_0_1px_var(--color-border-subtle)] hover:opacity-90"
              }`}
            >
              <img
                src={screenshotSrc(one)}
                alt=""
                draggable={false}
                className="size-full object-cover object-left-top"
              />
            </button>
          ))}
        </div>
        <PrimaryButton
          onClick={() => void copy()}
          aria-keyshortcuts={isMac ? "Meta+C" : "Control+C"}
        >
          {t("talkmateUi.screenshots.copy")}
        </PrimaryButton>
      </div>
    </Dialog>
  );
}
