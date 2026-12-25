import { Tooltip, TooltipTrigger, TooltipContent } from "@ui-sdk/react/tooltip";
import {
  useCallback,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { listen } from "@tauri-apps/api/event";
import { useTranslation } from "react-i18next";
import { commands, type CloudUsage } from "@/bindings";
import { ToggleGroup, ToggleGroupItem } from "../shadcn/toggle-group";
import {
  ChevronRightIcon,
  InfoSmallIcon,
  RefreshIcon,
  XmarkIcon,
} from "../icons/sf";
import { ModalFrame } from "../ui/ModalFrame";
import { Menu, MenuCheckItem, MenuPanel, MenuTrigger } from "../ui/Menu";
import {
  isSubscription,
  metrics,
  periods,
  providers,
  summarize,
  type Metric,
  type Prices,
  type Totals,
  type Summary,
} from "./usage";

const tones = [
  "text-text-primary",
  "text-text-muted",
  "text-text-whisper",
  "text-text-secondary",
  "text-text-muted/60",
  "text-text-primary/75",
  "text-text-muted/40",
];
const preferences = "talkmate.usage.v1";
/** How soon a price list that did not come is asked for again. */
const PRICE_RETRY_MS = 60_000;

/** Saved choices. Requests and Minutes were retired: they become Cost. */
function readPreferences() {
  const defaults = {
    days: 30,
    metric: "cost" as Metric,
    hidden: [] as string[],
  };
  try {
    const saved = JSON.parse(localStorage.getItem(preferences) ?? "null");
    if (periods.includes(saved?.days)) defaults.days = saved.days;
    if (metrics.includes(saved?.metric)) defaults.metric = saved.metric;
    if (Array.isArray(saved?.hidden))
      defaults.hidden = saved.hidden.filter(
        (id: unknown) => typeof id === "string",
      );
  } catch {
    /* Storage can be unavailable. */
  }
  return defaults;
}

const quietButton =
  "grid size-[30px] shrink-0 cursor-pointer place-items-center rounded-md text-text-muted transition-[background-color,scale] duration-100 hover:bg-overlay-hover active:scale-[0.97]";

function Choice<T extends number | string>({
  label,
  values,
  value,
  select,
  name,
}: {
  label: string;
  values: readonly T[];
  value: T;
  select: (value: T) => void;
  name: (value: T) => string;
}) {
  return (
    <ToggleGroup
      aria-label={label}
      className="p-0.5"
      value={[String(value)]}
      deselectable={false}
      onValueChange={([id]) => {
        const next = values.find((v) => String(v) === id);
        if (next !== undefined) select(next);
      }}
    >
      {values.map((v) => (
        <ToggleGroupItem
          key={v}
          value={String(v)}
          className="h-6 px-2.5 text-supporting"
        >
          {name(v)}
        </ToggleGroupItem>
      ))}
    </ToggleGroup>
  );
}

/** Usage as a pop-up over the app, the size and place of Settings. */
export function UsageModal({ onClose }: { onClose: () => void }) {
  const titleId = useId();
  return (
    <ModalFrame
      labelledBy={titleId}
      onDismiss={onClose}
      width={880}
      padded={false}
      className="h-[620px]"
    >
      <UsageScreen titleId={titleId} onClose={onClose} />
    </ModalFrame>
  );
}

function UsageScreen({
  titleId,
  onClose,
}: {
  titleId: string;
  onClose: () => void;
}) {
  const { t, i18n } = useTranslation();
  const [settings, setSettings] = useState(readPreferences);
  const { days, metric, hidden } = settings;
  const [byTime, setByTime] = useState(false);
  const [rows, setRows] = useState<CloudUsage[]>();
  const [prices, setPrices] = useState<Prices>({});
  const [error, setError] = useState(false);
  const [now, setNow] = useState(() => new Date());
  const [busy, setBusy] = useState(false);
  const sequence = useRef(0);
  const refresh = useCallback(async () => {
    const request = ++sequence.current;
    setBusy(true);
    try {
      const result = await commands.getCloudUsage();
      if (request !== sequence.current) return;
      if (result.status === "error") throw new Error(result.error);
      setRows(result.data);
      setNow(new Date());
      setError(false);
    } catch {
      if (request === sequence.current) setError(true);
    } finally {
      if (request === sequence.current) setBusy(false);
    }
  }, []);
  // Prices for the models in use. They load apart from the counts, so a
  // slow or failed download only leaves the costs out.
  const pricedModels = useMemo(() => {
    const api = (rows ?? []).filter((row) => !isSubscription(row.provider));
    return [...new Set(api.map((row) => row.model))].sort().join("\n");
  }, [rows]);
  /** Whether the prices came. With no saved list, a failed download has none. */
  const loadPrices = useCallback(async () => {
    if (!pricedModels) return true;
    try {
      const result = await commands.getCloudPrices(pricedModels.split("\n"));
      if (result.status === "ok") setPrices(result.data);
      return result.status === "ok";
    } catch {
      return false;
    }
  }, [pricedModels]);
  useEffect(() => {
    // Costs stay out until the list comes: it is asked for again every
    // minute while this is open.
    let retry: number | undefined;
    let open = true;
    const load = async () => {
      window.clearTimeout(retry);
      if (!(await loadPrices()) && open)
        retry = window.setTimeout(load, PRICE_RETRY_MS);
    };
    void load();
    const unsubscribe = listen("cloud-prices-changed", load);
    return () => {
      open = false;
      window.clearTimeout(retry);
      void unsubscribe.then((stop) => stop());
    };
  }, [loadPrices]);
  useEffect(() => {
    const unsubscribe = listen("cloud-usage-changed", refresh);
    void refresh();
    const tick = window.setInterval(() => setNow(new Date()), 60000);
    window.addEventListener("focus", refresh);
    return () => {
      ++sequence.current;
      void unsubscribe.then((stop) => stop());
      window.clearInterval(tick);
      window.removeEventListener("focus", refresh);
    };
  }, [refresh]);
  useEffect(() => {
    try {
      localStorage.setItem(preferences, JSON.stringify(settings));
    } catch {
      /* Keep in memory. */
    }
  }, [settings]);

  const { all, columns, models, routes } = useMemo(
    () => summarize(rows ?? [], days, hidden, now, prices),
    [rows, days, hidden, now, prices],
  );
  const cost = metric === "cost";
  const hourly = days === 1;
  const locale = i18n.language;
  const number = new Intl.NumberFormat(locale, { maximumFractionDigits: 0 });
  const fraction = new Intl.NumberFormat(locale, { maximumFractionDigits: 2 });
  const minutes = (n: number) =>
    n > 0 && n < 0.01 ? "<" + fraction.format(0.01) : fraction.format(n);
  const compact = new Intl.NumberFormat(locale, {
    notation: "compact",
    maximumFractionDigits: 1,
  });
  // Two decimals, as money is written. Less than a cent keeps four, so a few
  // short dictations don't read as free.
  const fine = new Intl.NumberFormat(locale, {
    style: "currency",
    currency: "USD",
    maximumFractionDigits: 4,
  });
  const money = new Intl.NumberFormat(locale, {
    style: "currency",
    currency: "USD",
  });
  const percent = new Intl.NumberFormat(locale, {
    style: "percent",
    maximumFractionDigits: 1,
  });
  const date = new Intl.DateTimeFormat(locale, {
    month: "short",
    day: "numeric",
    ...(hourly ? { hour: "numeric" as const, minute: "2-digit" as const } : {}),
  });
  const dollars = (n: number) =>
    n > 0 && n < 0.0001
      ? "<" + fine.format(0.0001)
      : (n > 0 && n < 0.01 ? fine : money).format(n);
  const tokens = (sum: Totals, n = sum.tokens) =>
    (sum.estimated ? "≈ " : "") + compact.format(n);
  /** The figure for the chosen metric; a dash where there is none. */
  const figure = (sum: Totals) =>
    cost
      ? sum.priced
        ? dollars(sum.cost)
        : "—"
      : sum.tokenRequests
        ? tokens(sum)
        : "—";
  const requests = (n: number) =>
    t("usage.requests", { count: n, value: number.format(n) });

  const ids = [...routes.keys()].sort();
  const name = (id: string) => providers[id] ?? id;
  const tone = (id: string) => tones[ids.indexOf(id) % tones.length];
  const shown = ids.filter((id) => !hidden.includes(id));
  // Only priced API activity has a cost: subscriptions and unpriced models
  // stay off the cost chart and the cost columns.
  const hasPrice = (id: string) =>
    !isSubscription(id) && (routes.get(id)?.priced ?? 0) > 0;
  const charted = shown.filter((id) => !cost || hasPrice(id));
  const priced = shown.filter(hasPrice);
  const toggle = (id: string) =>
    setSettings({
      ...settings,
      hidden: hidden.includes(id)
        ? hidden.filter((h) => h !== id)
        : [...hidden, id],
    });
  const providerLabel =
    shown.length === ids.length
      ? t("usage.allProviders")
      : shown.length === 1
        ? name(shown[0])
        : shown.length === 0
          ? t("usage.noProviders")
          : t("usage.providerCount", { count: shown.length });

  const speech = t("settings.aiModels.cloud.transcription");
  const cleanup = t("settings.aiModels.cleanup");
  const activity = (a: string) =>
    a === "combined"
      ? [speech, cleanup].join(" + ")
      : a === "speech"
        ? speech
        : cleanup;
  const subscription = t("usage.subscription");

  const provider = (id: string) => {
    const sum = routes.get(id)!;
    const sub = isSubscription(id);
    const share = (part: number, whole: number) =>
      percent.format(whole ? part / whole : 0);
    const amount = sum.tokens
      ? t("usage.tokenCount", { value: tokens(sum) })
      : t("usage.audioMinuteCount", { value: minutes(sum.minutes) });
    // An API model without a known price shows no cost at all.
    const price = sub ? subscription : sum.priced ? dollars(sum.cost) : "";
    const detail = cost
      ? [
          sub
            ? subscription
            : sum.priced
              ? t("usage.shareOfCost", { share: share(sum.cost, all.cost) })
              : "",
          amount,
        ]
      : [
          t("usage.shareOfTokens", { share: share(sum.tokens, all.tokens) }),
          price,
        ];
    return { sum, detail: detail.filter(Boolean).join(" · ") };
  };

  const value = (m: Metric, sum: Totals) =>
    m === "cost" ? (sum.priced ? sum.cost : 0) : sum.tokens;
  const ranked = [...models].sort(
    (a, b) => value(metric, b.sum) - value(metric, a.sum),
  );
  const peak = Math.max(0, ...ranked.map((m) => value(metric, m.sum)));
  const whole = ranked.reduce((a, m) => a + value(metric, m.sum), 0);

  const types = (
    cost
      ? [
          [speech, all.costAudio],
          [t("usage.input"), all.costInput],
          [t("usage.cached"), all.costCached],
          [t("usage.output"), all.costOutput],
        ]
      : [
          [t("usage.input"), all.input - all.cached],
          [t("usage.cached"), all.cached],
          [t("usage.output"), all.output],
        ]
  )
    .map(([label, amount], i) => ({
      label: label as string,
      amount: amount as number,
      tone: tones[i],
    }))
    .filter((type) => type.amount > 0);
  const typeTotal = types.reduce((a, type) => a + type.amount, 0);
  const typeValue = (n: number) => (cost ? dollars(n) : tokens(all, n));

  const timeLabel = t(hourly ? "usage.hour" : "usage.day");
  const modelLabel = t("settings.aiModels.cloud.model");
  const chartHeading = t(
    hourly
      ? cost
        ? "usage.hourlyCost"
        : "usage.hourlyTokens"
      : cost
        ? "usage.dailyCost"
        : "usage.dailyTokens",
  );
  const refreshLabel = t("settings.aiModels.plan.update.refresh");

  return (
    <div className="flex min-h-0 flex-1 flex-col tabular-nums">
      <header className="flex h-12 shrink-0 items-center gap-2 border-b border-border ps-7 pe-[21px]">
        <h2 id={titleId} className="text-caption font-medium">
          {t("usage.title")}
        </h2>
        <ChevronRightIcon
          size={12}
          className="text-text-muted rtl:-scale-x-100"
        />
        <Menu>
          <MenuTrigger
            aria-label={t("usage.providers")}
            className="flex h-7 min-w-0 cursor-pointer items-center gap-1.5 rounded-md px-2 text-caption font-medium hover:bg-overlay-hover data-open:bg-overlay-hover"
          >
            <span className="truncate">{providerLabel}</span>
            <ChevronRightIcon size={12} className="rotate-90 text-text-muted" />
          </MenuTrigger>
          <MenuPanel label={t("usage.providers")} width={200}>
            {ids.map((id) => (
              <MenuCheckItem
                key={id}
                value={id}
                checked={!hidden.includes(id)}
                onCheckedChange={() => toggle(id)}
              >
                <span
                  className={`size-2 rounded-full bg-current ${tone(id)}`}
                />
                {name(id)}
              </MenuCheckItem>
            ))}
          </MenuPanel>
        </Menu>
        <div className="flex-1" />
        <Choice
          label={t("usage.period")}
          values={periods}
          value={days}
          select={(days) => setSettings({ ...settings, days })}
          name={(d) =>
            d === 1 ? t("usage.pastDay") : t("usage.days", { count: d })
          }
        />
        <Choice
          label={t("usage.metric")}
          values={metrics}
          value={metric}
          select={(metric) => setSettings({ ...settings, metric })}
          name={(m) => t("usage." + m)}
        />
        <button
          type="button"
          className={quietButton}
          aria-label={refreshLabel}
          data-tip={refreshLabel}
          onClick={refresh}
          disabled={busy}
        >
          <RefreshIcon
            size={16}
            className={busy ? "animate-spin motion-reduce:animate-none" : ""}
          />
        </button>
        <button
          type="button"
          className={quietButton}
          aria-label={t("talkmateUi.common.close")}
          data-tip={t("usage.close")}
          onClick={onClose}
        >
          <XmarkIcon size={16} />
        </button>
      </header>
      <div className="min-h-0 flex-1 overflow-y-auto px-7 pt-6 pb-8">
        {error && (
          <p role="alert" className="mb-4 text-caption text-error">
            {t("usage.error")}
          </p>
        )}
        {rows && !all.requests && (
          <div className="grid h-56 place-items-center text-body-sm text-text-muted">
            {t("usage.empty")}
          </div>
        )}
        {rows && all.requests > 0 && (
          <div className="flex flex-col gap-8">
            <section className="grid grid-cols-[256px_minmax(0,1fr)] gap-7">
              <div className="flex flex-col gap-5">
                <div>
                  <div className="text-[36px] leading-10 font-semibold tracking-[-0.015em]">
                    {cost ? dollars(all.cost) : tokens(all)}
                  </div>
                  <div className="mt-1 flex items-center gap-1 text-small text-text-muted">
                    {cost
                      ? `${requests(all.requests)} · ${t("usage.api")}`
                      : requests(all.requests)}
                    {cost && (
                      <button
                        type="button"
                        className="grid size-4 cursor-pointer place-items-center rounded-full hover:text-text-primary"
                        aria-label={t("usage.about")}
                        data-tip={t("usage.rates")}
                      >
                        <InfoSmallIcon size={12} />
                      </button>
                    )}
                  </div>
                </div>
                {shown.map((id) => {
                  const { sum, detail } = provider(id);
                  return (
                    <div key={id}>
                      <div className="flex items-baseline justify-between gap-3">
                        <span className="flex min-w-0 items-center gap-2 text-caption">
                          <span
                            className={`size-2 shrink-0 self-center rounded-full bg-current ${tone(id)}`}
                          />
                          {/* A long count goes under the name. */}
                          <span className="flex flex-wrap items-center gap-x-2">
                            <span>{name(id)}</span>
                            <span className="text-small text-text-muted">
                              {requests(sum.requests)}
                            </span>
                          </span>
                        </span>
                        <span className="text-caption font-medium">
                          {figure(sum)}
                        </span>
                      </div>
                      <div className="mt-0.5 ps-4 text-small text-text-muted">
                        {detail}
                      </div>
                    </div>
                  );
                })}
              </div>
              <UsageChart
                columns={columns}
                metric={metric}
                value={cost ? dollars : (n: number) => compact.format(n)}
                ids={charted}
                tone={tone}
                name={name}
                date={date}
                heading={chartHeading}
                total={t("usage.sum")}
              />
            </section>
            <section>
              <h3 className="mb-2 text-caption font-medium">
                {t("usage.total")}
              </h3>
              <dl className="grid grid-cols-5 gap-4">
                {(
                  [
                    [t("usage.processedTokens"), tokens(all)],
                    [t("usage.cached"), tokens(all, all.cached)],
                    [t("usage.uncached"), tokens(all, all.input - all.cached)],
                    [t("usage.output"), tokens(all, all.output)],
                    [t("usage.audioMinutes"), minutes(all.minutes)],
                  ] as const
                ).map(([label, amount]) => (
                  <div key={label} className="min-w-0">
                    <dt className="text-small text-text-muted">{label}</dt>
                    <dd className="mt-0.5 text-[16px] leading-6 font-medium">
                      {amount}
                    </dd>
                  </div>
                ))}
              </dl>
            </section>
            {types.length > 0 && (
              <section>
                <h3 className="mb-2.5 text-caption font-medium">
                  {t(cost ? "usage.costByType" : "usage.tokensByType")}
                </h3>
                <div
                  aria-hidden
                  className="flex h-2 gap-0.5 overflow-hidden rounded-full"
                >
                  {types.map((type) => (
                    <div
                      key={type.label}
                      className={`h-full min-w-1 bg-current ${type.tone}`}
                      style={{ flex: `${type.amount / typeTotal} 1 0` }}
                    />
                  ))}
                </div>
                <ul className="mt-2.5 flex flex-wrap gap-x-4 gap-y-1 text-small">
                  {types.map((type) => (
                    <li key={type.label} className="flex items-center gap-1.5">
                      <span
                        className={`size-2 rounded-xs bg-current ${type.tone}`}
                      />
                      <span className="text-text-muted">{type.label}</span>
                      {typeValue(type.amount)}
                    </li>
                  ))}
                </ul>
              </section>
            )}
            <section>
              <div className="mb-2 flex items-center justify-between gap-3">
                <h3 className="text-caption font-medium">
                  {t("usage.breakdown")}
                </h3>
                <Choice
                  label={t("usage.breakdown")}
                  values={["model", "time"]}
                  value={byTime ? "time" : "model"}
                  name={(v) => (v === "model" ? modelLabel : timeLabel)}
                  select={(v) => setByTime(v === "time")}
                />
              </div>
              <div className="overflow-x-auto">
                <table className="w-full text-caption whitespace-nowrap">
                  <thead className="text-small text-text-muted">
                    {byTime ? (
                      <tr className="border-b border-border">
                        <Head start>{timeLabel}</Head>
                        {priced.map((id) => (
                          <Head key={id}>{name(id)}</Head>
                        ))}
                        <Head>{t("usage.sum")}</Head>
                        <Head end>{t("usage.tokens")}</Head>
                      </tr>
                    ) : (
                      <tr className="border-b border-border">
                        <Head start className="w-6">
                          #
                        </Head>
                        <Head start className="w-full">
                          {modelLabel}
                        </Head>
                        <Head>{t("usage.cost")}</Head>
                        <Head>{t("usage.share")}</Head>
                        <Head end>{t("usage.tokens")}</Head>
                      </tr>
                    )}
                  </thead>
                  <tbody className="text-text-secondary">
                    {byTime
                      ? columns
                          .filter((c) => c.sum.requests)
                          .reverse()
                          .map((c) => (
                            <tr key={+c.date} className={rowClass}>
                              <td className="ps-2 py-2.5 text-start text-text-primary">
                                {date.format(c.date)}
                              </td>
                              {priced.map((id) => (
                                <Cell key={id}>
                                  {c.providers.get(id)?.priced
                                    ? dollars(c.providers.get(id)!.cost)
                                    : "—"}
                                </Cell>
                              ))}
                              <Cell className="text-text-primary">
                                {c.sum.priced ? dollars(c.sum.cost) : "—"}
                              </Cell>
                              <Cell end>
                                {c.sum.tokenRequests ? tokens(c.sum) : "—"}
                              </Cell>
                            </tr>
                          ))
                      : ranked.map(
                          ({ provider, model, activity: a, sum }, i) => {
                            const amount = value(metric, sum);
                            const sub = !sum.priced && isSubscription(provider);
                            return (
                              <tr
                                key={JSON.stringify([provider, model, a])}
                                className={rowClass}
                              >
                                <td className="ps-2 py-2.5 align-top text-start text-small text-text-muted">
                                  {i + 1}
                                </td>
                                <th
                                  scope="row"
                                  className="ps-6 py-2.5 text-start font-normal whitespace-normal"
                                >
                                  <bdi className="text-text-primary">
                                    {model || name(provider)}
                                  </bdi>
                                  <div className="text-small text-text-muted">
                                    {[name(provider), activity(a)].join(" · ")}
                                  </div>
                                  <div className="mt-1.5 h-0.5 max-w-48">
                                    <div
                                      className={`h-full rounded-full bg-current ${tone(provider)}`}
                                      style={{
                                        width: amount
                                          ? `max(8px, ${(amount / peak) * 100}%)`
                                          : 0,
                                      }}
                                    />
                                  </div>
                                </th>
                                <Cell
                                  className={
                                    sub
                                      ? "text-text-muted"
                                      : "text-text-primary"
                                  }
                                >
                                  {sub
                                    ? subscription
                                    : sum.priced
                                      ? dollars(sum.cost)
                                      : "—"}
                                </Cell>
                                <Cell>
                                  {amount && whole
                                    ? percent.format(amount / whole)
                                    : ""}
                                </Cell>
                                <Cell end>
                                  {sum.tokenRequests ? tokens(sum) : "—"}
                                </Cell>
                              </tr>
                            );
                          },
                        )}
                  </tbody>
                </table>
              </div>
            </section>
          </div>
        )}
      </div>
    </div>
  );
}

const rowClass = "border-b border-border hover:bg-overlay-hover";

function Head({
  start,
  end,
  className = "",
  children,
}: {
  start?: boolean;
  end?: boolean;
  className?: string;
  children: ReactNode;
}) {
  return (
    <th
      className={`py-2 font-normal ${start ? "ps-2 text-start" : "ps-6 text-end"} ${end ? "pe-2" : ""} ${className}`}
    >
      {children}
    </th>
  );
}

function Cell({
  end,
  className = "",
  children,
}: {
  end?: boolean;
  className?: string;
  children: ReactNode;
}) {
  return (
    <td
      className={`ps-6 py-2.5 align-top text-end ${end ? "pe-2" : ""} ${className}`}
    >
      {children}
    </td>
  );
}

// Horizontal tangents at each observation keep the curve within the
// measured range, including isolated peaks surrounded by zero usage.
function curve(values: number[], ceiling: number) {
  const step = 100 / (values.length - 1);
  const y = (v: number) => 100 - (v / ceiling) * 100;
  let path = "M0 " + y(values[0]);
  for (let i = 1; i < values.length; i++) {
    const mid = (i - 0.5) * step;
    path += ` C${mid} ${y(values[i - 1])} ${mid} ${y(values[i])} ${i * step} ${y(values[i])}`;
  }
  return path;
}

function UsageChart({
  columns,
  metric,
  value,
  ids,
  tone,
  name,
  date,
  heading,
  total,
}: {
  columns: Summary["columns"];
  metric: Metric;
  value: (n: number) => string;
  ids: string[];
  tone: (id: string) => string;
  name: (id: string) => string;
  date: Intl.DateTimeFormat;
  heading: string;
  total: string;
}) {
  const amount = (sum?: Totals) => sum?.[metric] ?? 0;
  const series = ids
    .map((id) => ({
      id,
      values: columns.map((c) => amount(c.providers.get(id))),
    }))
    .filter((line) => line.values.some(Boolean));
  const peak = Math.max(0, ...series.flatMap((line) => line.values));
  const unit = metric === "tokens" ? 1 : 0.0001;
  const magnitude = peak ? 10 ** Math.floor(Math.log10(peak / 4)) : unit;
  const step = Math.max(
    unit,
    [1, 2, 5, 10].map((n) => n * magnitude).find((n) => n >= peak / 4) ?? peak,
  );
  const intervals = Math.max(1, Math.ceil(peak / step));
  const ceiling = intervals * step;
  const ticks = Array.from(
    { length: intervals + 1 },
    (_, i) => (intervals - i) * step,
  );
  const columnTotal = (column: Summary["columns"][number]) =>
    ids.reduce((a, id) => a + amount(column.providers.get(id)), 0);
  return (
    <div className="min-w-0">
      <h3 className="mb-3 text-caption font-medium">{heading}</h3>
      <div dir="ltr" className="flex gap-2">
        <div className="flex h-56 w-12 shrink-0 flex-col justify-between text-end text-eyebrow text-text-muted">
          {ticks.map((tick) => (
            <span key={tick}>{tick ? value(tick) : "0"}</span>
          ))}
        </div>
        <div className="min-w-0 flex-1">
          <div className="relative h-56 py-2">
            <div
              aria-hidden
              className="pointer-events-none absolute inset-x-0 inset-y-2 flex flex-col justify-between"
            >
              {ticks.map((tick) => (
                <div key={tick} className="border-t border-border" />
              ))}
              <svg
                className="absolute size-full overflow-visible"
                viewBox="0 0 100 100"
                preserveAspectRatio="none"
              >
                {series.map(({ id, values }) => {
                  const line = curve(values, ceiling);
                  return (
                    <g key={id} className={tone(id)}>
                      <path
                        d={line + " L100 100 H0 Z"}
                        fill="currentColor"
                        fillOpacity={0.12}
                      />
                      <path
                        d={line}
                        stroke="currentColor"
                        strokeWidth={2}
                        strokeLinecap="round"
                        fill="none"
                        vectorEffect="non-scaling-stroke"
                      />
                    </g>
                  );
                })}
              </svg>
            </div>
            <div className="relative flex h-full">
              {columns.map((column, index) => {
                const title = date.format(column.date);
                const sum = columnTotal(column);
                return (
                  <Tooltip key={+column.date} delay={0}>
                    <TooltipTrigger
                      className="min-w-0 hover:bg-overlay-hover focus-visible:bg-overlay-hover"
                      style={{
                        flex:
                          index === 0 || index === columns.length - 1 ? 0.5 : 1,
                      }}
                      tabIndex={sum ? 0 : -1}
                      aria-label={title + " · " + value(sum)}
                    />
                    <TooltipContent
                      side="top"
                      collisionPadding={12}
                      sideOffset={4}
                      className="min-w-[168px] rounded-md border border-border bg-surface-raised shadow-lifted px-3 py-2.5 text-small text-text-primary tabular-nums"
                    >
                      <div className="mb-0.5 font-medium">{title}</div>
                      {ids.map((id) => (
                        <div key={id} className="flex items-center gap-2">
                          <span
                            className={`size-2 rounded-xs bg-current ${tone(id)}`}
                          />
                          {name(id)}
                          <span className="ms-auto">
                            {value(amount(column.providers.get(id)))}
                          </span>
                        </div>
                      ))}
                      <div className="mt-1 flex justify-between gap-4 border-t border-border pt-1">
                        {total}
                        <span>{value(sum)}</span>
                      </div>
                    </TooltipContent>
                  </Tooltip>
                );
              })}
            </div>
          </div>
          <div className="mt-1.5 flex justify-between text-eyebrow text-text-muted">
            {[0, Math.floor(columns.length / 2), columns.length - 1].map(
              (i) => (
                <span key={i}>{date.format(columns[i].date)}</span>
              ),
            )}
          </div>
        </div>
      </div>
    </div>
  );
}
