import React, { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { useTranslation } from "react-i18next";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { ChevronRightIcon, TrashIcon } from "@/components/icons/sf";
import { syncLanguageFromSettings } from "@/i18n";
import {
  applyTheme,
  getStoredTheme,
  syncThemeFromSettings,
} from "@/lib/utils/theme";
import "@/App.css";
import { drawInk } from "./drawInk";

type Tray = {
  generation: number;
  expanded: boolean;
  failed: boolean;
  permission: boolean;
  shots: [number, string][];
};

function control(action: string, generation?: number, id?: number) {
  return invoke("draw_control", { action, generation, id });
}

// A panel per display, always click-through, so a Shift-click still
// reaches the app. While the Draw shortcut is held during a dictation,
// native code reports where the pointer is. Lifting the pen leaves the ink
// visible until the native capture deadline. Typing cancels only the stroke
// in progress.
function DrawingLayer() {
  const ref = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const canvas = ref.current!;
    const ink = drawInk(canvas);
    let generation: number | null = null;
    let pen = false;
    let active: number | null = null;
    function lift(stroke: number | null) {
      if (pen) ink.release(stroke);
      pen = false;
      active = null;
    }
    const listeners = Promise.all([
      listen<number | null>("draw-session", ({ payload }) => {
        generation = payload;
        pen = false;
        active = null;
        ink.reset();
      }),
      listen<[number, number, number, number | null, number]>(
        "draw-pointer",
        ({ payload: [id, x, y, stroke, next] }) => {
          if (id !== generation || !pen) return;
          active = stroke;
          // Show the pen immediately. Native code assigns the letter only
          // once the pointer has travelled far enough to count as a mark.
          ink.move(x, y, stroke ?? next);
        },
      ),
      listen("draw-pen", () => {
        ink.begin();
        pen = true;
        active = null;
      }),
      listen("draw-release", () => lift(active)),
      listen("draw-cancel", () => lift(null)),
      listen<[number, number]>("draw-capture", ({ payload: [session, id] }) => {
        if (session !== generation || pen) return;
        const result = ink.finish(id);
        if (result)
          void invoke("draw_stroke", { generation, ...result }).catch(
            console.warn,
          );
      }),
    ]);
    void listeners.then(() => control("ready"));
    return () => {
      void listeners.then((off) => off.forEach((fn) => fn()));
      ink.reset();
    };
  }, []);
  return <canvas ref={ref} className="block size-full" />;
}

const button =
  "grid size-7 shrink-0 cursor-pointer place-items-center rounded-md hover:bg-surface-hover active:scale-[0.97]";
function DrawTray() {
  const { t } = useTranslation();
  const [tray, setTray] = useState<Tray | null>(null);
  const [selected, setSelected] = useState<number>();
  const [error, setError] = useState(false);
  const [offset, setOffset] = useState(0);
  const latest = useRef<number | undefined>(undefined);
  const stack = useRef<HTMLDivElement>(null);
  useEffect(() => {
    let leaving: Animation[] = [];
    const listener = listen<Tray | null>("draw-tray", ({ payload }) => {
      if (
        !payload &&
        stack.current &&
        !matchMedia("(prefers-reduced-motion: reduce)").matches
      ) {
        if (leaving.length) return;
        const items = Array.from(
          stack.current.querySelectorAll<HTMLElement>(".draw-thumb"),
        );
        const bottom = items[items.length - 1]?.offsetTop;
        const animations = items.map((item, i) => {
          const turn = (i - (items.length - 1) / 2) * 5;
          const fold = `translateY(${bottom - item.offsetTop}px) scale(.8) rotate(${turn}deg)`;
          return item.animate(
            [
              { transform: "none" },
              { transform: fold, opacity: 1, offset: 0.65 },
              { transform: `translateX(-100%) ${fold}`, opacity: 0 },
            ],
            { duration: 320, easing: "ease-in-out", fill: "forwards" },
          );
        });
        leaving = animations;
        void Promise.allSettled(animations.map((a) => a.finished)).then(() => {
          if (leaving === animations) {
            setTray(null);
            latest.current = undefined;
            leaving = [];
          }
        });
        return;
      }
      leaving.forEach((animation) => animation.cancel());
      leaving = [];
      const newest = payload?.shots[payload.shots.length - 1]?.[0];
      if (latest.current !== newest || !payload?.expanded)
        setSelected(undefined);
      if (latest.current !== newest) setOffset(0);
      latest.current = newest;
      setTray(payload);
      setError(false);
    });
    void listener.then(() => control("ready"));
    return () => {
      leaving.forEach((animation) => animation.cancel());
      leaving = [];
      void listener.then((off) => off());
    };
  }, []);
  if (!tray) return null;
  const { shots, failed, permission, generation, expanded } = tray;
  const current =
    selected === undefined
      ? shots.length - 1
      : Math.max(
          0,
          shots.findIndex(([id]) => id === selected),
        );
  const shot = shots[current];
  const act = (action: string, id = shot?.[0]) =>
    void control(action, generation, id).catch(() => setError(true));
  const step = (by: number) =>
    setSelected(shots[(current + by + shots.length) % shots.length][0]);
  const warning = permission
    ? t("settings.general.draw.permission")
    : failed || error
      ? t("settings.general.draw.failed")
      : null;

  if (!expanded && !warning) {
    const count = shots.length;
    const end = offset >= count ? count : count - offset;
    const first = Math.max(0, end - 5);
    return (
      <div
        ref={stack}
        className="flex h-full flex-col items-center justify-end gap-[10px] p-3"
      >
        {count > 5 && (
          <button
            type="button"
            className="h-[22px] shrink-0 cursor-pointer rounded-full bg-(--draw-counter) px-2 text-small font-medium text-(--draw-edge) shadow-soft active:scale-[0.97]"
            onClick={() => setOffset(first ? count - first : 0)}
          >
            {first
              ? t("settings.general.draw.more", { count: first })
              : t("settings.general.draw.next")}
          </button>
        )}
        {shots.slice(first, end).map(([id, src], i) => (
          <button
            type="button"
            key={id}
            className="draw-thumb min-h-0 w-full max-w-36 flex-1 cursor-zoom-in overflow-hidden rounded-md border border-(--draw-border) bg-surface-field shadow-lifted hover:border-(--draw-edge) active:scale-[0.97]"
            style={{ maxHeight: 90 }}
            aria-label={t("settings.general.draw.preview", {
              number: first + i + 1,
            })}
            aria-expanded={false}
            onClick={() => {
              setSelected(id);
              act("expand", id);
            }}
          >
            <img
              className="pointer-events-none size-full object-contain"
              draggable={false}
              alt=""
              src={`data:image/png;base64,${src}`}
            />
          </button>
        ))}
      </div>
    );
  }
  return (
    <div className="flex h-full p-3">
      <div className="flex min-w-0 flex-1 flex-col gap-2 rounded-lg border border-border bg-surface-raised p-2 text-caption text-text-primary shadow-lifted">
        {warning && (
          <div
            role="alert"
            className="min-h-0 flex-1 overflow-auto px-1 text-description"
          >
            {warning}
          </div>
        )}
        {shot && (
          <>
            {expanded && (
              <button
                type="button"
                className="min-h-0 flex-1 cursor-zoom-out overflow-hidden rounded-md bg-surface-field"
                aria-expanded
                onClick={() => act("expand")}
              >
                <img
                  className="size-full object-contain"
                  draggable={false}
                  src={`data:image/png;base64,${shot[1]}`}
                  alt={t("settings.general.draw.preview", {
                    number: current + 1,
                  })}
                />
              </button>
            )}
            <div
              className="flex items-center justify-center gap-1 tabular-nums"
              dir="ltr"
            >
              <button
                className={button}
                disabled={shots.length < 2}
                aria-label={t("settings.general.draw.previous")}
                onClick={() => step(-1)}
              >
                <ChevronRightIcon className="rotate-180" />
              </button>
              <button
                className="min-w-0 flex-1 cursor-pointer truncate"
                onClick={() => act("expand")}
              >
                {t("talkmateUi.screenshots.ofTotal", {
                  number: current + 1,
                  total: shots.length,
                })}
              </button>
              <button
                className={button}
                disabled={shots.length < 2}
                aria-label={t("settings.general.draw.next")}
                onClick={() => step(1)}
              >
                <ChevronRightIcon />
              </button>
              <button
                className={button}
                aria-label={t("talkmateUi.common.delete")}
                onClick={() => act("remove")}
              >
                <TrashIcon />
              </button>
            </div>
          </>
        )}
      </div>
    </div>
  );
}

const tray = getCurrentWindow().label === "draw-tray";
if (tray) {
  applyTheme(getStoredTheme());
  void syncThemeFromSettings();
  void syncLanguageFromSettings();
}
createRoot(document.getElementById("root")!).render(
  tray ? <DrawTray /> : <DrawingLayer />,
);
