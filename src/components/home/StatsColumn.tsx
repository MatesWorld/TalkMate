import React, { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import {
  commands,
  events,
  type DayActivity,
  type DictationStats,
} from "@/bindings";

/**
 * The stats column on Home: today's totals, the last seven days, and the
 * streak heatmap. HomeScreen places it inside the content panel, beside the
 * hero and transcripts; it stays in view while the transcripts scroll.
 */

const Card: React.FC<{ children: React.ReactNode }> = ({ children }) => (
  <div className="bg-surface-raised border border-border rounded-lg pt-6 px-6 max-[1099px]:px-4 pb-5">
    {children}
  </div>
);

/** Section eyebrow: the 12pt semibold label. */
const Eyebrow: React.FC<{ children: React.ReactNode }> = ({ children }) => (
  <p className="text-eyebrow text-text-muted">{children}</p>
);

const StatLine: React.FC<{ words: number; dictations: number }> = ({
  words,
  dictations,
}) => {
  const { t, i18n } = useTranslation();
  return (
    <>
      <p className="mt-3.5 flex items-baseline gap-2">
        <span className="text-stat tabular-nums text-text-primary">
          {words.toLocaleString(i18n.language)}
        </span>
        <span className="text-caption text-text-muted">{t("home.words")}</span>
      </p>
      <p className="mt-2 text-supporting text-text-muted">
        {t("home.dictations", { count: dictations })}
      </p>
    </>
  );
};

/** Narrow weekday letter ("T", "W", ...) for a YYYY-MM-DD local date. */
const weekdayLetter = (date: string, locale: string) =>
  new Intl.DateTimeFormat(locale, { weekday: "narrow" })
    .format(new Date(`${date}T12:00:00`))
    .slice(0, 1);

const PLOT_HEIGHT = 80;

const WeekBars: React.FC<{ days: DayActivity[] }> = ({ days }) => {
  const { i18n } = useTranslation();
  const max = Math.max(...days.map((d) => d.words), 1);

  const barHeight = (words: number) =>
    words > 0 ? Math.max(8, (PLOT_HEIGHT * words) / max) : 5;

  const barClass = (day: DayActivity, isToday: boolean) => {
    if (isToday) return "bg-chart";
    return day.words > 0 ? "bg-chart-muted" : "bg-chart-bar-idle";
  };

  return (
    <div
      className="flex items-end gap-[9px] mt-7"
      style={{ height: PLOT_HEIGHT + 20 }}
    >
      {days.map((day, i) => {
        const isToday = i === days.length - 1;
        return (
          <div
            key={day.date}
            className="flex-1 flex flex-col items-center gap-[9px] justify-end"
            data-tip={`${day.words}`}
          >
            <div
              className={`w-full rounded-xs ${barClass(day, isToday)}`}
              style={{ height: barHeight(day.words) }}
            />
            <span
              className={`text-[11px] ${
                isToday
                  ? "font-semibold text-text-primary"
                  : "font-medium text-text-muted"
              }`}
            >
              {weekdayLetter(day.date, i18n.language)}
            </span>
          </div>
        );
      })}
    </div>
  );
};

const COLUMNS = 10;
const ROWS = 7;
/** Weekday rows that carry a label: Monday, Wednesday, Friday. */
const LABELED_ROWS = [1, 3, 5];

const localDate = (date: string) => new Date(`${date}T12:00:00`);

/** Ten weeks as a calendar: a column per week, a row per weekday from Sunday,
    today the last cell filled, labelled with the months and three weekdays. */
const StreakHeatmap: React.FC<{ activity: DayActivity[] }> = ({ activity }) => {
  const { i18n } = useTranslation();
  // Tier thresholds match the native design's heat scale.
  const cellClass = (words: number) => {
    if (words === 0) return "bg-heat-empty";
    if (words < 900) return "bg-chart/25";
    if (words < 2000) return "bg-chart/55";
    return "bg-chart";
  };

  const today = activity[activity.length - 1];
  if (!today) return null;
  // Whole weeks back from today, so every row is one weekday.
  const days = activity.slice(
    -(ROWS * (COLUMNS - 1) + localDate(today.date).getDay() + 1),
  );
  const monthFormat = new Intl.DateTimeFormat(i18n.language, {
    month: "short",
  });
  const weekdayFormat = new Intl.DateTimeFormat(i18n.language, {
    weekday: "narrow",
  });
  // A month's name sits over the first week that starts in it. The month the
  // grid opens on is only named if it has room before the next one.
  const months = days
    .filter((_, index) => index % ROWS === 0)
    .map((day) => localDate(day.date));
  const monthStarts = months.flatMap((date, column) =>
    column > 0 && date.getMonth() !== months[column - 1].getMonth()
      ? [column]
      : [],
  );
  const monthLabels = months.map((date, column) =>
    monthStarts.includes(column) ||
    (column === 0 && (monthStarts[0] ?? COLUMNS) >= 3)
      ? monthFormat.format(date)
      : null,
  );

  return (
    <div className="mt-[18px] grid grid-cols-[auto_minmax(0,1fr)] gap-x-2 text-[11px] leading-4 tabular-nums text-text-muted">
      <span />
      <div className="mb-1 grid grid-cols-10 gap-[5px]">
        {monthLabels.map((label, column) => (
          // The last columns run their names back from the grid's edge.
          <span
            key={column}
            className={`flex whitespace-nowrap ${
              column >= COLUMNS - 2 ? "justify-end" : ""
            }`}
          >
            {label}
          </span>
        ))}
      </div>
      <div className="grid grid-rows-7 gap-[5px]">
        {Array.from({ length: ROWS }, (_, row) => (
          <span key={row} className="flex items-center">
            {LABELED_ROWS.includes(row) &&
              // 2023-01-01 was a Sunday.
              weekdayFormat.format(new Date(2023, 0, 1 + row))}
          </span>
        ))}
      </div>
      <div className="grid grid-flow-col grid-cols-10 grid-rows-7 gap-[5px]">
        {days.map((day) => (
          <div
            key={day.date}
            className={`aspect-square rounded-xs ${cellClass(day.words)} ${
              day.date === today.date
                ? "outline-[1.5px] outline-offset-1 outline-chart"
                : ""
            }`}
            data-tip={`${day.date}: ${day.words}`}
          />
        ))}
      </div>
    </div>
  );
};

/** Sticky `top` for the column: 24px below the panel's top edge, or, when the
    column is taller than the window, just far enough up that its bottom sits
    24px above the panel's bottom edge. 80px is the window chrome and the
    panel's inset on macOS and Windows, plus that 24px; Linux has no chrome
    offset, so there the gap below is 32px larger. */
const COLUMN_TOP = "min(24px, calc(100vh - 80px - var(--column-height, 0px)))";

export const HomeStatsColumn: React.FC = () => {
  const { t } = useTranslation();
  const [stats, setStats] = useState<DictationStats | null>(null);
  const columnRef = useRef<HTMLDivElement>(null);

  // Keep `--column-height` current for COLUMN_TOP.
  useEffect(() => {
    const column = columnRef.current;
    if (!column) return;
    const observer = new ResizeObserver(() =>
      column.style.setProperty("--column-height", `${column.offsetHeight}px`),
    );
    observer.observe(column);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    let disposed = false;
    let dirty = true;
    let inFlight = false;
    let timer: ReturnType<typeof setInterval> | undefined;
    const clockKey = () => {
      const now = new Date();
      return `${now.toDateString()}/${now.getTimezoneOffset()}/${Intl.DateTimeFormat().resolvedOptions().timeZone}`;
    };
    let clock = clockKey();
    const refresh = async () => {
      if (
        disposed ||
        inFlight ||
        !dirty ||
        document.visibilityState !== "visible"
      )
        return;
      dirty = false;
      inFlight = true;
      try {
        const result = await commands.getDictationStats();
        if (!disposed && result.status === "ok") setStats(result.data);
      } catch (error) {
        console.error("Failed to load dictation stats:", error);
      } finally {
        inFlight = false;
        if (!disposed && dirty) void refresh();
      }
    };
    const checkClock = () => {
      const next = clockKey();
      if (clock !== next) {
        clock = next;
        dirty = true;
      }
      void refresh();
    };
    const onVisibility = () => {
      clearInterval(timer);
      if (document.visibilityState === "visible") {
        // Reconcile after App Nap, including events missed while hidden.
        dirty = true;
        checkClock();
        timer = setInterval(checkClock, 60_000);
      }
    };
    const unlisten = events.historyUpdatePayload.listen(() => {
      dirty = true;
      void refresh();
    });
    document.addEventListener("visibilitychange", onVisibility);
    window.addEventListener("focus", checkClock);
    onVisibility();
    return () => {
      disposed = true;
      clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener("focus", checkClock);
      unlisten.then((fn) => fn());
    };
  }, []);

  // The counts start with the first dictation.
  const hasStreak = stats !== null && stats.best_streak > 0;

  return (
    <div
      ref={columnRef}
      className="w-[300px] max-[1099px]:w-[240px] shrink-0 sticky"
      style={{ top: COLUMN_TOP }}
    >
      {stats && (
        <div className="flex flex-col gap-4">
          <Card>
            <Eyebrow>{t("home.today")}</Eyebrow>
            <StatLine
              words={stats.today_words}
              dictations={stats.today_dictations}
            />
          </Card>
          <Card>
            <Eyebrow>{t("home.last7days")}</Eyebrow>
            <StatLine
              words={stats.week_words}
              dictations={stats.week_dictations}
            />
            <WeekBars days={stats.week_days} />
          </Card>
          <Card>
            <div className="flex items-baseline justify-between">
              <p className="text-title text-text-primary">
                {hasStreak
                  ? t("home.streak", { count: stats.current_streak })
                  : t("home.streakTitle")}
              </p>
              {hasStreak && (
                <p className="text-small font-medium tabular-nums text-text-muted">
                  {t("home.best", { count: stats.best_streak })}
                </p>
              )}
            </div>
            <StreakHeatmap activity={stats.activity} />
            <div className="flex items-center gap-2 mt-4 text-small text-text-muted">
              <span>{t("home.less")}</span>
              <div className="w-[11px] h-[11px] rounded-xs bg-heat-empty" />
              <div className="w-[11px] h-[11px] rounded-xs bg-chart/25" />
              <div className="w-[11px] h-[11px] rounded-xs bg-chart/55" />
              <div className="w-[11px] h-[11px] rounded-xs bg-chart" />
              <span>{t("home.more")}</span>
            </div>
          </Card>
        </div>
      )}
    </div>
  );
};
