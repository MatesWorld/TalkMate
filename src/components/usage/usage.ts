import type { CloudUsage, ModelPrice } from "@/bindings";

export const periods = [1, 7, 30, 90] as const;
export const metrics = ["cost", "tokens"] as const;
export type Metric = (typeof metrics)[number];

export const providers: Record<string, string> = {
  openai_api: "OpenAI API",
  gemini_api: "Gemini API",
  claude_api: "Claude API",
  chatgpt: "ChatGPT",
  codex: "Codex",
  claude_code: "Claude Code",
  antigravity: "Antigravity",
};

/**
 * Standard USD rates by model, from LiteLLM's public price list (the app
 * fetches it: see `cloud_prices.rs`). TalkMate keeps no prices of its own,
 * and every request is priced at today's rates.
 */
export type Prices = Partial<Record<string, ModelPrice>>;

/** Subscriptions have no per-request price; API keys do. */
export const isSubscription = (provider: string) => !provider.endsWith("_api");

/** A request's estimated USD cost, split by what it paid for. */
export interface CostParts {
  audio: number;
  input: number;
  cached: number;
  output: number;
}

/**
 * The same rule as `ModelPrice::cost` in `core/src/prices.rs`, split by
 * type: a model without a price, or a rate the request needed and the list
 * lacks, gives no cost instead of a smaller one. A recording priced by its
 * tokens has no cost when the provider did not count them.
 */
export function estimateParts(
  row: CloudUsage,
  prices: Prices,
): CostParts | null {
  if (isSubscription(row.provider)) return null;
  const price = prices[row.model];
  if (!price) return null;
  // One way of pricing per request: by the second where the model has
  // that rate, and nothing else is added; otherwise by tokens.
  if (row.audio_ms > 0) {
    if (typeof price.audio_second === "number")
      return {
        audio: (row.audio_ms / 1000) * price.audio_second,
        input: 0,
        cached: 0,
        output: 0,
      };
    if (row.audio_input_tokens === 0) return null;
  }
  const part = (tokens: number, rate: number | null | undefined) =>
    tokens > 0 ? (typeof rate === "number" ? tokens * rate : null) : 0;
  const cachedTokens = Math.min(row.cached_input_tokens, row.input_tokens);
  const imageTokens = row.image_input_tokens ?? 0;
  const cachedImageTokens = row.cached_image_input_tokens ?? 0;
  const uncachedInput = part(row.input_tokens - cachedTokens, price.input);
  const imageInput = part(imageTokens, price.image_input ?? price.input);
  const cachedText = part(cachedTokens, price.cached_input ?? price.input);
  const cachedImage = part(
    cachedImageTokens,
    price.cached_image_input ??
      price.image_input ??
      price.cached_input ??
      price.input,
  );
  const output = part(row.output_tokens, price.output);
  const audio = part(row.audio_input_tokens, price.audio_input);
  if (
    audio === null ||
    uncachedInput === null ||
    imageInput === null ||
    cachedText === null ||
    cachedImage === null ||
    output === null
  )
    return null;
  return {
    audio,
    input: uncachedInput + imageInput,
    cached: cachedText + cachedImage,
    output,
  };
}

export function estimate(row: CloudUsage, prices: Prices) {
  const parts = estimateParts(row, prices);
  return parts && parts.audio + parts.input + parts.cached + parts.output;
}

function totals() {
  return {
    requests: 0,
    minutes: 0,
    tokens: 0,
    cost: 0,
    input: 0,
    cached: 0,
    output: 0,
    estimated: false,
    priced: 0,
    tokenRequests: 0,
    /** The cost by type, from `CostParts`. */
    costAudio: 0,
    costInput: 0,
    costCached: 0,
    costOutput: 0,
  };
}
export type Totals = ReturnType<typeof totals>;

function add(sum: Totals, row: CloudUsage, price: CostParts | null) {
  const audioTokens = row.audio_input_tokens ?? 0;
  const imageTokens = row.image_input_tokens ?? 0;
  const cachedImageTokens = row.cached_image_input_tokens ?? 0;
  const totalInput =
    row.input_tokens + audioTokens + imageTokens + cachedImageTokens;
  const totalCached = row.cached_input_tokens + cachedImageTokens;
  sum.requests += row.requests;
  sum.minutes += row.audio_ms / 60000;
  sum.input += totalInput;
  sum.output += row.output_tokens;
  sum.cached += totalCached;
  sum.tokens += totalInput + row.output_tokens;
  if (totalInput || row.output_tokens) sum.tokenRequests += row.requests;
  sum.estimated ||= row.estimated;
  if (price !== null) {
    sum.costAudio += price.audio;
    sum.costInput += price.input;
    sum.costCached += price.cached;
    sum.costOutput += price.output;
    sum.cost += price.audio + price.input + price.cached + price.output;
    sum.priced += row.requests;
  }
}

export function summarize(
  rows: CloudUsage[],
  days: number,
  hidden: string[],
  now: Date,
  prices: Prices,
) {
  const hourly = days === 1;
  const count = hourly ? 24 : days;
  // Walk calendar days in local time. The hourly view uses elapsed hours so
  // that the two occurrences of an hour at a clock change remain separate.
  const end = new Date(now);
  if (hourly)
    end.setTime(
      end.getTime() -
        end.getMinutes() * 60000 -
        end.getSeconds() * 1000 -
        end.getMilliseconds(),
    );
  else end.setHours(0, 0, 0, 0);
  const columns = Array.from({ length: count }, (_, i) => {
    const date = new Date(end);
    if (hourly) date.setTime(+end - (count - 1 - i) * 3600000);
    else date.setDate(end.getDate() - (count - 1 - i));
    return { date, sum: totals(), providers: new Map<string, Totals>() };
  });
  const byDate = new Map(columns.map((c) => [+c.date, c]));
  const all = totals();
  const routes = new Map<string, Totals>();
  const models = new Map<
    string,
    { provider: string; model: string; activity: string; sum: Totals }
  >();
  for (const row of rows) {
    const time = row.minute * 60000;
    if (time < +columns[0].date || time > +now) continue;
    const day = new Date(time);
    const column = byDate.get(
      hourly ? time - day.getMinutes() * 60000 : day.setHours(0, 0, 0, 0),
    );
    if (!column) continue;
    const price = estimateParts(row, prices);
    const route = routes.get(row.provider) ?? totals();
    add(route, row, price);
    routes.set(row.provider, route);
    if (hidden.includes(row.provider)) continue;
    const { provider, model, activity } = row;
    const key = JSON.stringify([provider, model, activity]);
    const group = models.get(key) ?? {
      provider,
      model,
      activity,
      sum: totals(),
    };
    const series = column.providers.get(provider) ?? totals();
    for (const sum of [all, column.sum, series, group.sum])
      add(sum, row, price);
    column.providers.set(provider, series);
    models.set(key, group);
  }
  return { all, routes, columns, models: [...models.values()] };
}

export type Summary = ReturnType<typeof summarize>;
