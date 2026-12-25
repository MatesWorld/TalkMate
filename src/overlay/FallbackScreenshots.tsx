import { useLayoutEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { commands, type Screenshot } from "@/bindings";
import { ChevronRightIcon } from "@/components/icons/sf";
import { screenshotSrc, splitMarkers } from "@/lib/screenshots";

const THUMB_WIDTH = 96;
const GAP = 8;
/** Each arrow click moves this many thumbnails. */
const STEP = 3;
/** The faded edges, where the arrows show. */
const FADE = 44;

/** The dictation's text, its `[image n]` markers as chips. */
export function MarkedText({ text }: { text: string }) {
  return (
    <>
      {splitMarkers(text).map((part, index) =>
        typeof part === "string" ? (
          part
        ) : (
          <span key={index} className="fb-chip">
            {part.text}
          </span>
        ),
      )}
    </>
  );
}

/**
 * The Copy Fallback Modal's screenshots: numbered thumbnails to drag out as
 * PNG files. A dragged one leaves its slot empty until the drag ends.
 * Three or more scroll, with an arrow at a faded edge while the pointer is
 * over it.
 *
 * `pointer` is where the pointer is on the card: the overlay panel never
 * gets hover events on macOS, so the backend reports it. `onDragging`
 * hears when a drag starts and when the system says it ended, wherever
 * the pointer went.
 */
export function FallbackScreenshots({
  shots,
  pointer,
  onDragging,
}: {
  shots: Screenshot[];
  pointer: { x: number; y: number } | null;
  onDragging?: (dragging: boolean) => void;
}) {
  const { t } = useTranslation();
  const strip = useRef<HTMLDivElement>(null);
  const [dragging, setDragging] = useState<string | null>(null);
  const [edges, setEdges] = useState({ left: false, right: false });
  const [local, setLocal] = useState<{ x: number; y: number } | null>(null);
  const down = useRef<{ id: string; x: number; y: number } | null>(null);

  const measure = () => {
    const rail = strip.current;
    if (!rail) return;
    setEdges({
      left: rail.scrollLeft > 1,
      right: rail.scrollLeft + rail.clientWidth < rail.scrollWidth - 1,
    });
  };
  // Starts at the first screenshot.
  useLayoutEffect(() => {
    const rail = strip.current;
    if (!rail) return;
    rail.scrollLeft = 0;
    measure();
  }, [shots]);

  // Which faded edge the pointer is over, from the backend's report or,
  // where hover events arrive, the page's own.
  const card = strip.current?.closest(".fallback-card");
  const at = (() => {
    const rail = strip.current;
    if (!rail || !card) return null;
    const box = rail.getBoundingClientRect();
    const origin = card.getBoundingClientRect();
    const point =
      local ??
      (pointer && { x: origin.left + pointer.x, y: origin.top + pointer.y });
    if (
      !point ||
      point.y < box.top ||
      point.y > box.bottom ||
      point.x < box.left ||
      point.x > box.right
    )
      return null;
    if (edges.left && point.x < box.left + FADE) return "left";
    if (edges.right && point.x > box.right - FADE) return "right";
    return null;
  })();

  const scroll = (by: number) =>
    strip.current?.scrollBy({
      left: by * STEP * (THUMB_WIDTH + GAP),
      behavior: "smooth",
    });

  const drag = (id: string) => {
    setDragging(id);
    onDragging?.(true);
    void commands
      .dragScreenshots([id])
      .catch(() => null)
      .finally(() => {
        setDragging(null);
        onDragging?.(false);
      });
  };

  return (
    <div className="fb-shots">
      <div
        className="fb-strip"
        onPointerMove={(e) => setLocal({ x: e.clientX, y: e.clientY })}
        onPointerLeave={() => setLocal(null)}
      >
        <div className="fb-rail" ref={strip} onScroll={measure}>
          {shots.map((shot) =>
            dragging === shot.id ? (
              <div key={shot.id} className="fb-thumb slot" aria-hidden />
            ) : (
              <div
                key={shot.id}
                className="fb-thumb"
                role="img"
                aria-label={t("talkmateUi.screenshots.number", {
                  number: shot.number,
                })}
                onPointerDown={(e) => {
                  if (e.button !== 0) return;
                  down.current = { id: shot.id, x: e.clientX, y: e.clientY };
                  e.currentTarget.setPointerCapture(e.pointerId);
                }}
                onPointerMove={(e) => {
                  const start = down.current;
                  if (
                    start?.id === shot.id &&
                    e.buttons & 1 &&
                    Math.hypot(e.clientX - start.x, e.clientY - start.y) > 4
                  ) {
                    down.current = null;
                    e.currentTarget.releasePointerCapture(e.pointerId);
                    drag(shot.id);
                  }
                }}
                onPointerUp={() => (down.current = null)}
                onPointerCancel={() => (down.current = null)}
              >
                <img src={screenshotSrc(shot)} alt="" draggable={false} />
                <span className="fb-badge">{shot.number}</span>
              </div>
            ),
          )}
        </div>
        {edges.left && <div className="fb-fade left" aria-hidden />}
        {edges.right && <div className="fb-fade right" aria-hidden />}
        {at && (
          <button
            className={`fb-chev ${at}`}
            aria-label={t(
              at === "left"
                ? "settings.general.draw.previous"
                : "settings.general.draw.next",
            )}
            onPointerDown={(e) => {
              if (e.button === 0) scroll(at === "left" ? -1 : 1);
            }}
            onClick={(e) => {
              if (e.detail === 0) scroll(at === "left" ? -1 : 1);
            }}
          >
            <ChevronRightIcon
              className={at === "left" ? "rotate-180" : undefined}
            />
          </button>
        )}
      </div>
    </div>
  );
}
