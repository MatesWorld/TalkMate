import React, { useEffect, useLayoutEffect, useRef } from "react";

/**
 * A box that scrolls and fades at the bottom while there is more below
 * (`data-more` in RecordingOverlay.css).
 */
export const FadingScroll: React.FC<React.HTMLAttributes<HTMLDivElement>> = (
  props,
) => {
  const ref = useRef<HTMLDivElement>(null);
  const measure = () => {
    const box = ref.current;
    box?.toggleAttribute(
      "data-more",
      box.scrollTop + box.clientHeight < box.scrollHeight - 1,
    );
  };
  // On every render: its content is its parent's.
  useLayoutEffect(measure);
  // The window can grow just after the text shows.
  useEffect(() => {
    const observer = new ResizeObserver(measure);
    if (ref.current) observer.observe(ref.current);
    return () => observer.disconnect();
  }, []);
  return <div {...props} ref={ref} onScroll={measure} />;
};
