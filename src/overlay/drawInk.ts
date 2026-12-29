// Keep the path in fractions of the display. The overlay can still be
// resizing when the first pointer samples arrive.
type Point = [number, number];

const pen = new Path2D("M0 0 L3 -11 L20 -28 C26 -34 35 -26 29 -19 L11 -2 Z");
const penMargin = 36; // Covers the pen, its outline and the letter.
const strokeMargin = 6; // Half the outer stroke plus antialiasing and pixel rounding.
const sectionSize = 32;

function bounds(points: Point[], start = 0, end = points.length, margin = 0) {
  let l = Infinity,
    t = Infinity,
    r = -Infinity,
    b = -Infinity;
  for (let i = start; i < end; i++) {
    const [x, y] = points[i];
    l = Math.min(l, x);
    r = Math.max(r, x);
    t = Math.min(t, y);
    b = Math.max(b, y);
  }
  return {
    l: l * innerWidth - margin,
    r: r * innerWidth + margin,
    t: t * innerHeight - margin,
    b: b * innerHeight + margin,
  };
}

// Soften small wobbles without moving either endpoint or pulling a
// deliberate corner more than 1.5 CSS pixels towards its neighbours.
function smooth(
  points: Point[],
  i: number,
  width: number,
  height: number,
): Point {
  const x = points[i][0] * width,
    y = points[i][1] * height;
  const prev = points[i - 1],
    next = points[i + 1];
  if (!prev || !next) return [x, y];
  const dx = (prev[0] + next[0]) * width - 2 * x;
  const dy = (prev[1] + next[1]) * height - 2 * y;
  const weight = Math.min(0.3, 1.5 / Math.hypot(dx, dy));
  return [x + dx * weight, y + dy * weight];
}

// Join neighbouring midpoints with a curve. Limit the rounding to the
// nearest 12 pixels on each side when a fast motion leaves large gaps.
function section(points: Point[], start: number, end: number) {
  const path = new Path2D();
  const { innerWidth, innerHeight } = window;
  const point = (i: number) => smooth(points, i, innerWidth, innerHeight);
  const first = Math.max(0, start - 1);
  let [x, y] = point(first);
  let [cx, cy] = point(start);
  path.moveTo((x + cx) / 2, (y + cy) / 2);
  for (let i = start; i < end; i++) {
    if (i === points.length - 1) {
      path.lineTo(cx, cy);
      break;
    }
    const [nx, ny] = point(i + 1);
    const before = Math.min(0.5, 12 / Math.hypot(x - cx, y - cy));
    const after = Math.min(0.5, 12 / Math.hypot(nx - cx, ny - cy));
    if (before < 0.5)
      path.lineTo(cx + (x - cx) * before, cy + (y - cy) * before);
    path.quadraticCurveTo(
      cx,
      cy,
      cx + (nx - cx) * after,
      cy + (ny - cy) * after,
    );
    if (after < 0.5) path.lineTo((cx + nx) / 2, (cy + ny) / 2);
    x = cx;
    y = cy;
    cx = nx;
    cy = ny;
  }
  return {
    path,
    ...bounds(
      points,
      Math.max(0, first - 1),
      Math.min(points.length, end + 2),
      strokeMargin,
    ),
  };
}

// The last two samples can still change the curve. Cache only sections
// with enough following points to settle both ends.
function strokePath(
  points: Point[],
  sections: ReturnType<typeof section>[],
  area: ReturnType<typeof bounds> | null,
  complete = false,
) {
  const path = new Path2D();
  // A stationary pen has no stroke. A zero-length line would leave a round dot.
  if (points.length < 2) return path;
  for (let i = 0; i < points.length; i += sectionSize) {
    const index = i / sectionSize;
    let part = sections[index];
    if (!part) {
      const end = Math.min(i + sectionSize, points.length);
      part = section(points, i, end);
      if (complete || end + 1 < points.length) sections[index] = part;
    }
    if (
      area &&
      (part.r < area.l || part.l > area.r || part.b < area.t || part.t > area.b)
    )
      continue;
    // Stroke all crossings together so the white edge stays outside the ink.
    path.addPath(part.path);
  }
  return path;
}

function brush(id: number) {
  const theme = getComputedStyle(document.documentElement);
  return {
    id,
    ink: theme.getPropertyValue(`--draw-ink-${(id - 1) % 7}`).trim(),
    edge: theme.getPropertyValue("--draw-edge").trim(),
  };
}

function paint(
  ctx: CanvasRenderingContext2D,
  path: Path2D,
  { id, ink, edge }: ReturnType<typeof brush>,
  start: Point | undefined,
  tip: Point | undefined,
) {
  const { innerWidth, innerHeight } = window;
  ctx.lineCap = "round";
  ctx.lineJoin = "round";
  ctx.strokeStyle = edge;
  ctx.lineWidth = 7.5;
  ctx.stroke(path);
  ctx.strokeStyle = ink;
  ctx.lineWidth = 4.5;
  ctx.stroke(path);
  ctx.strokeStyle = edge;
  ctx.fillStyle = ink;
  if (start) {
    const cx = Math.max(10, start[0] * innerWidth - 10),
      cy = Math.max(10, start[1] * innerHeight - 15);
    ctx.beginPath();
    ctx.arc(cx, cy, 8.5, 0, 2 * Math.PI);
    ctx.fill();
    ctx.lineWidth = 1.25;
    ctx.stroke();
    ctx.fillStyle = edge;
    ctx.font = "700 10px Inter, sans-serif";
    ctx.textAlign = "center";
    ctx.textBaseline = "middle";
    ctx.fillText(String.fromCharCode(65 + ((id - 1) % 26)), cx, cy + 0.5);
  }
  if (tip) {
    ctx.save();
    ctx.translate(tip[0] * innerWidth, tip[1] * innerHeight);
    ctx.fillStyle = ink;
    ctx.lineWidth = 1.8;
    ctx.fill(pen);
    ctx.stroke(pen);
    ctx.restore();
  }
}

// The flash frames the mark on screen only. The Screenshot always spans
// the full display, even when this frame touches a window or screen edge.
function paintFlash(ctx: CanvasRenderingContext2D, points: Point[]) {
  const { l, r, t, b } = bounds(points);
  const span = Math.max(240, r - l + 112, (b - t + 88) * 1.6);
  const width = Math.min(innerWidth, Math.ceil(span));
  const height = Math.min(innerHeight, Math.ceil(span / 1.6));
  const left = Math.max(
    0,
    Math.min(innerWidth - width, Math.round((l + r - width) / 2)),
  );
  const top = Math.max(
    0,
    Math.min(innerHeight - height, Math.round((t + b - height) / 2)),
  );
  ctx.beginPath();
  ctx.roundRect(left + 1, top + 1, width - 2, height - 2, 8);
  ctx.lineWidth = 1.5;
  ctx.strokeStyle = getComputedStyle(ctx.canvas)
    .getPropertyValue("--draw-edge")
    .trim();
  ctx.stroke();
}

export function drawInk(canvas: HTMLCanvasElement) {
  const ctx = canvas.getContext("2d")!;
  type Stroke = {
    id: number;
    points: Point[];
    sections: ReturnType<typeof section>[];
  };
  const strokes: Stroke[] = [];
  let points: Point[] = [];
  let sections: ReturnType<typeof section>[] = [];
  let painted = 0;
  let style: ReturnType<typeof brush> | undefined;
  let viewWidth = 0,
    viewHeight = 0;
  let frame = 0;
  let flash: Animation | undefined;
  function clearPen() {
    cancelAnimationFrame(frame);
    frame = 0;
    painted = 0;
    sections = [];
    points = [];
  }
  function reset() {
    flash?.cancel();
    flash = undefined;
    if (painted || strokes.length)
      ctx.clearRect(0, 0, canvas.width, canvas.height);
    strokes.length = 0;
    clearPen();
  }
  function render(id: number, capture = false) {
    // The saved layer covers the same display as the live canvas. Match
    // the Screenshot's size limit before encoding the transparent PNG.
    const scale = capture
      ? Math.min(devicePixelRatio, 2048 / Math.max(innerWidth, innerHeight))
      : devicePixelRatio;
    const width = Math.max(1, Math.round(innerWidth * scale));
    const height = Math.max(1, Math.round(innerHeight * scale));
    const resized = viewWidth !== innerWidth || viewHeight !== innerHeight;
    if (resized) {
      viewWidth = innerWidth;
      viewHeight = innerHeight;
      sections.length = 0;
      for (const stroke of strokes) stroke.sections.length = 0;
    }
    const partial =
      !capture &&
      painted &&
      !resized &&
      id === style?.id &&
      canvas.width === width &&
      canvas.height === height;
    if (!painted || id !== style?.id) style = brush(id);
    if (canvas.width !== width) canvas.width = width;
    if (canvas.height !== height) canvas.height = height;
    const sx = width / viewWidth,
      sy = height / viewHeight;
    ctx.save();
    // The previous tip becomes a smoothed curve. Include its neighbours
    // and both pen positions. Clip on whole device pixels to avoid seams.
    const area = partial
      ? bounds(points, Math.max(0, painted - 3), points.length, penMargin)
      : null;
    if (area) {
      const x = Math.floor(area.l * sx),
        y = Math.floor(area.t * sy);
      const w = Math.ceil(area.r * sx) - x,
        h = Math.ceil(area.b * sy) - y;
      ctx.beginPath();
      ctx.rect(x, y, w, h);
      ctx.clip();
      ctx.clearRect(x, y, w, h);
    } else ctx.clearRect(0, 0, width, height);
    ctx.scale(sx, sy);
    // Separate paths keep the gap between strokes clear. Stroke them
    // together so a crossing has the same outline as a continuous line.
    const path = strokePath(points, sections, area);
    for (const stroke of strokes)
      path.addPath(strokePath(stroke.points, stroke.sections, area, true));
    const start =
      strokes[0]?.points[0] ?? (points.length > 1 ? points[0] : undefined);
    paint(ctx, path, style, start, points[points.length - 1]);
    ctx.restore();
    painted = points.length;
  }
  function move(x: number, y: number, id: number) {
    if (points.length >= 8192) return;
    points.push([x, y]);
    if (frame) return;
    frame = requestAnimationFrame(() => {
      frame = 0;
      render(id);
    });
  }
  function begin() {
    if (flash) reset();
  }
  function release(id: number | null) {
    if (!points.length) return;
    // A tap, cancelled stroke or lone sample never adds ink to a picture.
    if (id !== null && points.length >= 2)
      strokes.push({ id, points, sections });
    if (!strokes.length) return reset();
    clearPen();
    render(strokes[0].id);
  }
  function finish(id: number) {
    if (flash || strokes[0]?.id !== id) return;
    render(id, true);
    const ink = canvas.toDataURL().split(",")[1];
    if (matchMedia("(prefers-reduced-motion: reduce)").matches) {
      reset();
    } else {
      ctx.save();
      ctx.scale(canvas.width / innerWidth, canvas.height / innerHeight);
      paintFlash(
        ctx,
        strokes.flatMap((stroke) => stroke.points),
      );
      ctx.restore();
      flash = canvas.animate([{ opacity: 1 }, { opacity: 0 }], {
        duration: 210,
        easing: "ease-out",
        fill: "forwards",
      });
    }
    return { id, ink };
  }
  return { begin, move, release, finish, reset };
}
