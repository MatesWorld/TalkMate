import { useEffect, useState } from "react";
import {
  createTooltipController,
  Tooltip,
  TooltipContent,
} from "@ui-sdk/react/tooltip";

const GAP = 6;
const EDGE = 8;
/** The wait before a tip shows; matches the `.tip` delay in motion.css. */
const DELAY_MS = 300;

/** Where a tip shows. `data-tip-side="rail"` puts it beside an icon in the
    narrow sidebar rail and above it otherwise. */
type TipSide = "top" | "inline-end";
const RAIL = "(max-width: 1099px)";

interface Tip {
  text: string;
  /** Shows without the wait: the pointer came straight from another tip. */
  warm: boolean;
}

/**
 * The app's hover label, in place of the browser's native tooltip: any element
 * with `data-tip` shows it on hover or keyboard focus. Mounted once per window.
 * A tip that only repeats text already readable on the element stays hidden, so
 * a sidebar item shows one only while collapsed to its icon or cut short.
 * A tip waits a moment before it shows, but moving on to the next element
 * shows that one at once, so a row of icon buttons reads without pauses.
 */
export function TipLayer() {
  // One UI SDK tooltip for the whole window. The SDK places it, keeps it
  // inside the window, flips it below at the top and shows it above modals.
  const [tooltip] = useState(() => createTooltipController<Tip>());
  const [side, setSide] = useState<TipSide>("top");

  useEffect(() => {
    // When the current tip was asked for, and when the last visible one left.
    let askedAt = 0;
    let warm = false;
    let leftAt = -Infinity;
    const clear = () => {
      const now = performance.now();
      if (askedAt && (warm || now - askedAt >= DELAY_MS)) leftAt = now;
      askedAt = 0;
      tooltip.close();
    };
    const show = (target: EventTarget | null) => {
      const element =
        target instanceof Element
          ? target.closest<HTMLElement>("[data-tip]")
          : null;
      const text = element?.dataset.tip;
      if (!element || !text) {
        clear();
        return;
      }
      const cutShort = [element, ...element.querySelectorAll(".truncate")].some(
        (node) => node.scrollWidth > node.clientWidth,
      );
      if (element.innerText.trim() === text && !cutShort) {
        clear();
        return;
      }
      if (!askedAt) {
        askedAt = performance.now();
        warm = askedAt - leftAt < DELAY_MS;
      }
      const side: TipSide =
        element.dataset.tipSide === "rail" && window.matchMedia(RAIL).matches
          ? "inline-end"
          : "top";
      setSide(side);
      void tooltip.open({ payload: { text, warm }, anchor: element });
    };
    const over = (event: PointerEvent) => show(event.target);
    const focus = (event: FocusEvent) => {
      if (event.target instanceof Element) {
        if (event.target.matches(":focus-visible")) show(event.target);
      }
    };
    const hide = clear;
    document.addEventListener("pointerover", over);
    document.addEventListener("focusin", focus);
    document.addEventListener("focusout", hide);
    document.addEventListener("pointerdown", hide);
    document.documentElement.addEventListener("pointerleave", hide);
    window.addEventListener("blur", hide);
    window.addEventListener("scroll", hide, true);
    return () => {
      document.removeEventListener("pointerover", over);
      document.removeEventListener("focusin", focus);
      document.removeEventListener("focusout", hide);
      document.removeEventListener("pointerdown", hide);
      document.documentElement.removeEventListener("pointerleave", hide);
      window.removeEventListener("blur", hide);
      window.removeEventListener("scroll", hide, true);
    };
  }, [tooltip]);

  return (
    <Tooltip controller={tooltip}>
      <TooltipContent<Tip>
        aria-hidden="true"
        side={side}
        sideOffset={GAP}
        collisionPadding={EDGE}
        className={(state) =>
          `tip ${state.payload?.warm ? "tip-warm" : ""} pointer-events-none max-w-[280px] rounded-md bg-ink px-2 py-1 text-supporting font-medium text-text-on-ink shadow-lifted`
        }
      >
        {(state) => state.payload?.text}
      </TooltipContent>
    </Tooltip>
  );
}
