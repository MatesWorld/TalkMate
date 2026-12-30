//! What a request to a cloud model costs, from LiteLLM's public price list
//! (`model_prices_and_context_window.json`). TalkMate keeps no prices of its
//! own: a model the list does not price shows no cost.
//!
//! Each app downloads and saves the list itself; this file only reads it.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// One model's rates in USD: per token, and per second of audio. A rate the
/// list does not give is `None`.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[cfg_attr(feature = "specta", derive(specta::Type))]
#[serde(default)]
pub struct ModelPrice {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub input: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cached_input: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub output: Option<f64>,
    /// Speech models priced by the length of the recording.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_second: Option<f64>,
    /// Speech models priced by the tokens the recording became.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub audio_input: Option<f64>,
    /// Multimodal models that price image input tokens separately from text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_input: Option<f64>,
    /// Cached image input token rate, when distinct from uncached image input.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cached_image_input: Option<f64>,
}

/// What one request, or many to the same model, used.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Spent {
    pub audio_seconds: f64,
    /// The recording as the provider counted it. Not part of `input_tokens`.
    pub audio_input_tokens: u64,
    /// Uncached image tokens. Not part of `input_tokens`.
    pub image_input_tokens: u64,
    /// Cached image tokens. Not part of `input_tokens` or `cached_input_tokens`.
    pub cached_image_input_tokens: u64,
    /// Text read, cached or not.
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub output_tokens: u64,
}

impl ModelPrice {
    /// The cost of `spent` in USD, priced one way: a recording by its
    /// length where the model has a rate per second, and nothing else is
    /// added; otherwise by tokens. `None` when a rate it needs is missing,
    /// so a cost is never understated. A recording priced by its tokens has
    /// no cost when the provider did not count them.
    pub fn cost(&self, spent: &Spent) -> Option<f64> {
        if spent.audio_seconds > 0.0 {
            if let Some(rate) = self.audio_second {
                return Some(spent.audio_seconds * rate);
            }
            if spent.audio_input_tokens == 0 {
                return None;
            }
        }
        let part = |tokens: u64, rate: Option<f64>| match tokens {
            0 => Some(0.0),
            tokens => Some(tokens as f64 * rate?),
        };
        let cached = spent.cached_input_tokens.min(spent.input_tokens);
        Some(
            part(spent.audio_input_tokens, self.audio_input)?
                + part(spent.image_input_tokens, self.image_input.or(self.input))?
                + part(
                    spent.cached_image_input_tokens,
                    self.cached_image_input
                        .or(self.image_input)
                        .or(self.cached_input)
                        .or(self.input),
                )?
                + part(spent.input_tokens - cached, self.input)?
                + part(cached, self.cached_input.or(self.input))?
                + part(spent.output_tokens, self.output)?,
        )
    }

    fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// Model names and their prices. As JSON it is the compact form an app
/// saves: far smaller than LiteLLM's document, and read by [`Self::read`].
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PriceTable(BTreeMap<String, ModelPrice>);

/// How LiteLLM names the model makers' own APIs, which the apps call. A
/// cloud's or a reseller's price for the same model is not ours.
const MAKERS: [&str; 3] = ["openai", "anthropic", "gemini"];
/// Google's cloud lists Gemini models under their bare names, at the Gemini
/// API's rates. It stands in for a model the Gemini API's entry lacks.
const STAND_IN: &str = "vertex_ai-language-models";

impl PriceTable {
    /// The prices in `document`: LiteLLM's list, or a table this type wrote.
    /// `None` when it is neither, or prices nothing.
    pub fn read(document: &str) -> Option<Self> {
        let entries: BTreeMap<String, serde_json::Value> = serde_json::from_str(document).ok()?;
        let mut prices = BTreeMap::new();
        let mut stand_ins = BTreeMap::new();
        for (name, entry) in entries {
            let Some(provider) = entry.get("litellm_provider") else {
                // Our own saved form.
                if let Ok(price) = serde_json::from_value::<ModelPrice>(entry)
                    && !price.is_empty()
                    && price.rates().all(sane)
                {
                    prices.insert(name, price);
                }
                continue;
            };
            let provider = provider.as_str().unwrap_or_default();
            let price = ModelPrice::from_litellm(&entry);
            if price.is_empty() {
                continue;
            }
            if MAKERS.contains(&provider) {
                // `gemini/gemini-3.8-flash` is the Gemini API's price.
                let bare = name
                    .strip_prefix(provider)
                    .and_then(|rest| rest.strip_prefix('/'))
                    .unwrap_or(&name);
                if !bare.contains('/') {
                    prices.insert(bare.to_string(), price);
                }
            } else if provider == STAND_IN && !name.contains('/') {
                stand_ins.insert(name, price);
            }
        }
        for (name, price) in stand_ins {
            prices.entry(name).or_insert(price);
        }
        (!prices.is_empty()).then_some(Self(prices))
    }

    pub fn price(&self, model: &str) -> Option<&ModelPrice> {
        self.0.get(model)
    }
}

fn sane(rate: f64) -> bool {
    rate.is_finite() && rate >= 0.0
}

impl ModelPrice {
    fn rates(&self) -> impl Iterator<Item = f64> + '_ {
        [
            self.input,
            self.cached_input,
            self.output,
            self.audio_second,
            self.audio_input,
            self.image_input,
            self.cached_image_input,
        ]
        .into_iter()
        .flatten()
    }

    /// The standard rates of one LiteLLM entry. Its batch, priority and
    /// long-context rates are not what a dictation pays.
    fn from_litellm(entry: &serde_json::Value) -> Self {
        let rate = |key: &str| entry.get(key)?.as_f64().filter(|rate| sane(*rate));
        Self {
            input: rate("input_cost_per_token"),
            cached_input: rate("cache_read_input_token_cost"),
            output: rate("output_cost_per_token"),
            audio_second: rate("input_cost_per_second"),
            audio_input: rate("input_cost_per_audio_token"),
            image_input: rate("input_cost_per_image_token"),
            cached_image_input: rate("cache_read_input_image_token_cost"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LITELLM: &str = r#"{
        "sample_spec": {"input_cost_per_token": 0, "litellm_provider": "one of https://docs.litellm.ai/docs/providers", "mode": "chat"},
        "gpt-transcribe": {"input_cost_per_second": 7.5e-05, "litellm_provider": "openai", "mode": "audio_transcription"},
        "gpt-4o-transcribe": {"input_cost_per_audio_token": 6e-06, "input_cost_per_token": 2.5e-06, "output_cost_per_token": 1e-05, "input_cost_per_second": 0.0001, "litellm_provider": "openai"},
        "gpt-6.1-terra": {"input_cost_per_token": 1e-06, "input_cost_per_token_batches": 5e-07, "cache_read_input_token_cost": 5e-08, "output_cost_per_token": 5e-06, "litellm_provider": "openai"},
        "azure/gpt-6.1-terra": {"input_cost_per_token": 9e-06, "output_cost_per_token": 9e-06, "litellm_provider": "azure"},
        "gemini-3.8-flash": {"input_cost_per_token": 9e-07, "output_cost_per_token": 9e-06, "litellm_provider": "vertex_ai-language-models"},
        "gemini/gemini-3.8-flash": {"input_cost_per_token": 7.5e-07, "cache_read_input_token_cost": 7.5e-08, "output_cost_per_token": 3.75e-06, "litellm_provider": "gemini"},
        "gemini-3.5-flash-lite": {"input_cost_per_token": 3e-07, "output_cost_per_token": 2.5e-06, "litellm_provider": "vertex_ai-language-models"},
        "gemini/gemini-transcribe-1": {"input_cost_per_audio_token": 1.25e-06, "input_cost_per_token": 1.25e-06, "output_cost_per_token": 7.5e-06, "litellm_provider": "gemini"},
        "claude-haiku-5-5": {"input_cost_per_token": 1e-07, "output_cost_per_token": -1, "litellm_provider": "anthropic"},
        "openai/container": {"code_interpreter_cost_per_session": 0.03, "litellm_provider": "openai"}
    }"#;

    fn close(cost: Option<f64>, expected: f64) -> bool {
        cost.is_some_and(|cost| (cost - expected).abs() < 1e-12)
    }

    #[test]
    fn reads_the_makers_own_prices_from_litellm() {
        let table = PriceTable::read(LITELLM).unwrap();
        assert_eq!(table.0.len(), 7);
        let terra = table.price("gpt-6.1-terra").unwrap();
        assert_eq!(
            (terra.input, terra.cached_input, terra.output),
            (Some(1e-06), Some(5e-08), Some(5e-06))
        );
        // The Gemini API's own entry wins; Google's cloud stands in without one.
        assert_eq!(
            table.price("gemini-3.8-flash").unwrap().input,
            Some(7.5e-07)
        );
        assert_eq!(
            table.price("gemini-3.5-flash-lite").unwrap().input,
            Some(3e-07)
        );
        assert_eq!(
            table.price("gpt-transcribe").unwrap().audio_second,
            Some(7.5e-05)
        );
        assert_eq!(
            table.price("gemini-transcribe-1").unwrap().audio_input,
            Some(1.25e-06)
        );
        // A rate that cannot be right is left out.
        assert_eq!(table.price("claude-haiku-5-5").unwrap().output, None);
        assert!(table.price("azure/gpt-6.1-terra").is_none() && table.price("container").is_none());
        assert_eq!(PriceTable::read("[]"), None);
        assert_eq!(PriceTable::read("{}"), None);
    }

    #[test]
    fn the_saved_form_reads_back_the_same() {
        let table = PriceTable::read(LITELLM).unwrap();
        let saved = serde_json::to_string(&table).unwrap();
        assert!(saved.len() < LITELLM.len() / 2 && !saved.contains("null"));
        assert_eq!(PriceTable::read(&saved), Some(table));
    }

    #[test]
    fn costs_text_by_its_tokens_and_cached_text_at_its_own_rate() {
        let table = PriceTable::read(LITELLM).unwrap();
        let spent = Spent {
            input_tokens: 1000,
            cached_input_tokens: 400,
            output_tokens: 200,
            ..Spent::default()
        };
        let terra = table.price("gpt-6.1-terra").unwrap();
        assert!(close(
            terra.cost(&spent),
            600.0 * 1e-06 + 400.0 * 5e-08 + 200.0 * 5e-06
        ));
        // Without a cached rate, cached text costs what other text does.
        let lite = table.price("gemini-3.5-flash-lite").unwrap();
        assert!(close(lite.cost(&spent), 1000.0 * 3e-07 + 200.0 * 2.5e-06));
        // A missing rate that was needed gives no cost, not a smaller one.
        assert_eq!(table.price("claude-haiku-5-5").unwrap().cost(&spent), None);
        assert_eq!(terra.cost(&Spent::default()), Some(0.0));
    }

    #[test]
    fn costs_speech_by_seconds_or_by_the_tokens_the_provider_counted() {
        let table = PriceTable::read(LITELLM).unwrap();
        let heard = Spent {
            audio_seconds: 60.0,
            ..Spent::default()
        };
        assert!(close(
            table.price("gpt-transcribe").unwrap().cost(&heard),
            0.0045
        ));
        let gemini = table.price("gemini-transcribe-1").unwrap();
        assert_eq!(gemini.cost(&heard), None);
        let counted = Spent {
            audio_input_tokens: 1500,
            input_tokens: 20,
            output_tokens: 100,
            ..heard
        };
        assert!(close(
            gemini.cost(&counted),
            1500.0 * 1.25e-06 + 20.0 * 1.25e-06 + 100.0 * 7.5e-06
        ));
        // One request is priced one way. With a rate per second, the tokens
        // of the same recording add nothing, whether the model also has
        // token rates (they would count it twice) or has none.
        assert!(close(
            table.price("gpt-4o-transcribe").unwrap().cost(&counted),
            0.006
        ));
        assert!(close(
            table.price("gpt-transcribe").unwrap().cost(&counted),
            0.0045
        ));
        // A text model has no price for a recording.
        assert_eq!(table.price("gpt-6.1-terra").unwrap().cost(&heard), None);
    }

    #[test]
    fn costs_gpt_realtime_by_audio_and_text_tokens() {
        let table = PriceTable::read(
            r#"{
                "gpt-realtime-2.1": {
                    "input_cost_per_token": 4e-06,
                    "cache_read_input_token_cost": 4e-07,
                    "input_cost_per_audio_token": 3.2e-05,
                    "input_cost_per_image_token": 5e-06,
                    "cache_read_input_image_token_cost": 5e-07,
                    "output_cost_per_token": 2.4e-05,
                    "litellm_provider": "openai"
                },
                "gpt-live-transcribe": {
                    "input_cost_per_second": 0.000283333333333,
                    "litellm_provider": "openai"
                }
            }"#,
        )
        .unwrap();
        let realtime = table.price("gpt-realtime-2.1").unwrap();
        assert_eq!(
            realtime.cost(&Spent {
                audio_seconds: 10.0,
                ..Spent::default()
            }),
            None
        );
        let spent = Spent {
            audio_seconds: 10.0,
            audio_input_tokens: 200,
            image_input_tokens: 180,
            cached_image_input_tokens: 40,
            input_tokens: 500,
            cached_input_tokens: 100,
            output_tokens: 50,
        };
        assert!(close(
            realtime.cost(&spent),
            200.0 * 3.2e-05
                + 180.0 * 5e-06
                + 40.0 * 5e-07
                + 400.0 * 4e-06
                + 100.0 * 4e-07
                + 50.0 * 2.4e-05
        ));
        assert!(close(
            table.price("gpt-live-transcribe").unwrap().cost(&Spent {
                audio_seconds: 60.0,
                ..Spent::default()
            }),
            60.0 * 0.000283333333333
        ));
    }
}
