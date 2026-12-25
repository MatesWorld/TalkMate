import { useEffect, useId, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { toast } from "@ui-sdk/react/toast";
import { commands } from "@/bindings";
import backdropVocab from "@/assets/backdrops/backdrop-vocab.png";
import { useSettings } from "../../hooks/useSettings";
import {
  clearFailedDownload,
  downloadAndUse,
  isWanted,
  modelInUse,
  useAiModelsStore,
  useWantedDownloads,
} from "../../stores/aiModelsStore";
import { CheckmarkIcon, XmarkIcon } from "../icons/sf";
import {
  ModalIconButton,
  PrimaryButton,
  SecondaryButton,
} from "../shared/dialogChrome";
import { percent } from "../shared/ModelDropdown";
import { dialogSurfaceClass, ModalFrame } from "../ui/ModalFrame";
import { Waveform } from "./illustrations";
import { isUnseen, type Tour } from "./tours";

/** The cards behind the front one, furthest first. Each shows while at least
 * `left` more cards wait, then fades up into the place in front of it. */
const BACK_CARDS = [
  {
    left: 2,
    shown: "translate-y-[50px] scale-90 opacity-55",
    gone: "translate-y-[26px] scale-95 opacity-0",
  },
  {
    left: 1,
    shown: "translate-y-[26px] scale-95 opacity-80",
    gone: "opacity-0",
  },
];

/** What's New: the newer models on offer, then a release's cards, in a stack,
 * one at a time. The cards behind show how many are left. Next moves on; Got
 * it, Escape, the close button and a click outside all close it, and closing
 * marks the release as seen and the models as answered. A download goes on
 * after that, and its model is used once it is there. */
export function WhatsNewModal({
  tour,
  models,
  onClose,
}: {
  tour: Tour | null;
  /** The ids of the models on offer. One added while this is open goes last,
   * so the page being read stays. */
  models: string[];
  onClose: () => void;
}) {
  const { t } = useTranslation();
  const { settings, updateSetting } = useSettings();
  const status = useAiModelsStore((state) => state.status);
  const failed = useAiModelsStore((state) => state.failedDownloads);
  const [first] = useState(models);
  const [index, setIndex] = useState(0);
  const nextRef = useRef<HTMLButtonElement>(null);
  const titleId = useId();
  const counterId = useId();
  const textId = useId();

  const modelPage = (id: string) => {
    const model = status?.models.find((one) => one.id === id);
    return {
      model: id,
      title: t(
        model?.kind === "text" ? "whatsNew.newCleanup" : "whatsNew.newSpeech",
      ),
      detail: model?.name ?? id,
      backdrop: backdropVocab,
      Illustration: Waveform,
    };
  };
  const pages = [
    ...first.map(modelPage),
    ...(tour?.cards ?? []).map((card) => ({
      ...card,
      model: null,
      title: t(card.title),
      detail: t(card.detail),
    })),
    ...models.filter((id) => !first.includes(id)).map(modelPage),
  ];
  const page = pages[index];
  const left = pages.length - 1 - index;

  // A download that stopped is said once. Its page offers it again.
  useEffect(() => {
    for (const id of failed) {
      if (!models.includes(id) || !clearFailedDownload(id)) continue;
      const name = status?.models.find((one) => one.id === id)?.name ?? id;
      toast.error(t("settings.aiModels.downloadFailed", { name }));
    }
  }, [failed, models, status, t]);

  const close = () => {
    onClose();
    if (
      tour &&
      isUnseen(tour.version, settings?.whats_new_last_seen_version ?? "")
    )
      void updateSetting("whats_new_last_seen_version", tour.version);
    if (models.length > 0)
      void commands.changeAiModelsSettings({ answered_new_models: models });
  };

  return (
    <ModalFrame
      labelledBy={titleId}
      describedBy={`${counterId} ${textId}`}
      onDismiss={close}
      width={440}
      padded={false}
      surface={false}
    >
      {BACK_CARDS.map((back) => (
        <div
          key={back.left}
          aria-hidden
          className={`absolute inset-0 transition-[translate,scale,opacity] duration-300 ease-(--ease-out) motion-reduce:transition-none ${dialogSurfaceClass} ${left >= back.left ? back.shown : back.gone}`}
        />
      ))}
      <div
        className={`relative flex min-h-[470px] flex-col ${dialogSurfaceClass}`}
      >
        <div className="flex items-center justify-between px-5 pt-4 pb-3">
          <div className="flex items-baseline gap-2 text-supporting font-medium">
            <span id={titleId} className="text-text-primary">
              {t("whatsNew.menu")}
            </span>
            {/* Read out with the card on opening and on Next. */}
            <span
              id={counterId}
              aria-live="polite"
              className="text-text-muted tabular-nums"
            >
              {pages.length > 1 &&
                t("whatsNew.counter", {
                  current: index + 1,
                  total: pages.length,
                })}
            </span>
          </div>
          <ModalIconButton onClick={close} aria-label={t("common.close")}>
            <XmarkIcon />
          </ModalIconButton>
        </div>
        <div className="on-ink relative mx-5 h-[236px] shrink-0 overflow-hidden rounded-lg bg-night text-text-on-ink">
          <img
            src={page.backdrop}
            alt=""
            className="absolute inset-0 size-full object-cover"
          />
          <div className="absolute inset-0 bg-night-scrim" />
          {/* A new card's picture rises in; its key restarts the motion. */}
          <div
            key={index}
            className="tour-card-in absolute inset-0 flex items-center justify-center"
          >
            <page.Illustration />
          </div>
        </div>
        <div className="flex flex-1 items-start gap-4 px-5 pt-[18px]">
          <div id={textId} aria-live="polite" className="min-w-0 flex-1">
            <h2 className="text-heading-2 text-text-primary">{page.title}</h2>
            <p className="mt-1 text-body-md text-text-secondary">
              {page.detail}
            </p>
          </div>
          {page.model && (
            <ModelDownload
              key={page.model}
              id={page.model}
              name={page.detail}
              // The button goes, so focus moves on to the one that stays.
              onStart={() => nextRef.current?.focus()}
            />
          )}
        </div>
        <div className="flex justify-end px-5 pb-5">
          {/* Takes focus as the tour opens, and keeps it from card to card:
              Safari doesn't focus a button it clicks. */}
          <PrimaryButton
            ref={nextRef}
            autoFocus
            onClick={(event) => {
              if (left === 0) return close();
              setIndex(index + 1);
              event.currentTarget.focus();
            }}
          >
            {left === 0 ? t("whatsNew.gotIt") : t("whatsNew.next")}
          </PrimaryButton>
        </div>
      </div>
    </ModalFrame>
  );
}

/** A model's Download, then how far it is in the same place, then a tick
 * once the model is in use. A download that stopped offers Download again. */
function ModelDownload({
  id,
  name,
  onStart,
}: {
  id: string;
  name: string;
  onStart: () => void;
}) {
  const { t } = useTranslation();
  const status = useAiModelsStore((state) => state.status);
  useWantedDownloads();
  const model = status?.models.find((one) => one.id === id);
  const part = model?.downloading ?? (isWanted(id) ? 0 : null);

  if (status && model && modelInUse(status, model.kind) === id)
    return (
      <span
        role="img"
        aria-label={t("whatsNew.downloaded")}
        className="mt-1.5 flex h-9 items-center text-text-primary"
      >
        <CheckmarkIcon />
      </span>
    );
  if (part !== null)
    return (
      <div
        role="progressbar"
        aria-label={name}
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={Math.floor(part * 100)}
        className="relative mt-1.5 flex h-9 min-w-[114px] shrink-0 items-center justify-center overflow-hidden rounded-md border border-border bg-surface-raised text-button text-text-muted tabular-nums"
      >
        {percent(part)}
        <i
          className="absolute bottom-0 start-0 h-0.5 bg-accent transition-[width] duration-150 ease-linear motion-reduce:transition-none"
          style={{ width: percent(part) }}
        />
      </div>
    );
  return (
    <SecondaryButton
      className="mt-1.5 shrink-0"
      onClick={() => {
        void downloadAndUse(id);
        onStart();
      }}
    >
      {t("whatsNew.download")}
    </SecondaryButton>
  );
}
