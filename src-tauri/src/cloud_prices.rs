//! What cloud models cost, for the Usage page's estimates. The prices are
//! LiteLLM's public list: TalkMate keeps none of its own, so a model the
//! list does not price shows no cost.
//!
//! The list is downloaded when Usage asks, once a day at most, and the last
//! good copy is kept in the app's data folder. A saved copy answers at once
//! while a newer one is fetched. The request names no user, device or model.

use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use talkmate_core::prices::{ModelPrice, PriceTable};
use tauri::{Emitter, State};

const LIST: &str =
    "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json";
const FILE: &str = "cloud-prices.json";
/// How long a list is used before a newer one is fetched.
const KEPT: Duration = Duration::from_secs(24 * 3600);
/// The least time between two downloads, whatever the reason.
const APART: Duration = Duration::from_secs(60);
/// The list is about 7 MB. One far larger is not the list.
const LARGEST: usize = 64 * 1024 * 1024;

/// The copy in the app's data folder: only the prices TalkMate reads.
#[derive(Serialize, Deserialize)]
struct Saved {
    /// Seconds since 1970.
    fetched_at: u64,
    prices: PriceTable,
}

#[derive(Default)]
struct Known {
    /// Whether the saved copy was looked for.
    loaded: bool,
    prices: Option<Arc<PriceTable>>,
    fetched_at: Option<SystemTime>,
    /// The last download, fetched or failed.
    tried: Option<Instant>,
    /// Models a list was already fetched for. One the list never prices
    /// must not fetch it again every minute.
    asked_for: HashSet<String>,
}

pub struct CloudPrices {
    file: PathBuf,
    known: Mutex<Known>,
}

/// Whether to download the list now: there is none, it is a day old, or it
/// lacks a model it was not yet fetched for. Never within a minute of the
/// last download.
fn due(age: Option<Duration>, since_tried: Option<Duration>, new_model: bool) -> bool {
    since_tried.is_none_or(|since| since >= APART)
        && (new_model || age.is_none_or(|age| age >= KEPT))
}

impl CloudPrices {
    pub fn new(app_data_dir: &Path) -> Self {
        Self {
            file: app_data_dir.join(FILE),
            known: Mutex::default(),
        }
    }

    fn known(&self) -> std::sync::MutexGuard<'_, Known> {
        self.known.lock().unwrap_or_else(|lock| lock.into_inner())
    }

    /// The prices in use, and whether to download newer ones for `models`.
    /// Asking counts as the download: the caller starts it.
    fn plan(&self, models: &[String], now: SystemTime) -> (Option<Arc<PriceTable>>, bool) {
        let mut known = self.known();
        if !known.loaded {
            known.loaded = true;
            let saved = std::fs::read_to_string(&self.file)
                .ok()
                .and_then(|text| serde_json::from_str::<Saved>(&text).ok());
            if let Some(saved) = saved {
                known.prices = Some(Arc::new(saved.prices));
                known.fetched_at = Some(UNIX_EPOCH + Duration::from_secs(saved.fetched_at));
            }
        }
        let unlisted = models.iter().any(|model| {
            !known.asked_for.contains(model)
                && known
                    .prices
                    .as_ref()
                    .is_none_or(|prices| prices.price(model).is_none())
        });
        // A clock set back makes the list look new: it is then fetched again.
        let age = known
            .fetched_at
            .map(|at| now.duration_since(at).unwrap_or(KEPT));
        let fetch = due(age, known.tried.map(|tried| tried.elapsed()), unlisted);
        if fetch {
            known.tried = Some(Instant::now());
        }
        (known.prices.clone(), fetch)
    }

    /// Puts a downloaded `document` in use and saves it. A document that is
    /// not the list keeps the last good copy. Whether any price changed.
    fn take(&self, document: &str, now: SystemTime, models: &[String]) -> anyhow::Result<bool> {
        let prices = PriceTable::read(document)
            .ok_or_else(|| anyhow::anyhow!("the price list could not be read"))?;
        let saved = Saved {
            fetched_at: now.duration_since(UNIX_EPOCH)?.as_secs(),
            prices,
        };
        // Written beside the file and moved over it, so a crash keeps one whole.
        let partial = self.file.with_extension("json.part");
        std::fs::write(&partial, serde_json::to_vec(&saved)?)?;
        std::fs::rename(&partial, &self.file)?;
        let mut known = self.known();
        let changed = known.prices.as_deref() != Some(&saved.prices);
        known.prices = Some(Arc::new(saved.prices));
        known.fetched_at = Some(now);
        known.asked_for.extend(models.iter().cloned());
        Ok(changed)
    }

    async fn download(&self, models: &[String]) -> anyhow::Result<bool> {
        let response = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(30))
            .build()?
            .get(LIST)
            .send()
            .await?
            .error_for_status()?;
        let document = read_list(response, LARGEST).await?;
        self.take(std::str::from_utf8(&document)?, SystemTime::now(), models)
    }
}

async fn read_list(mut response: reqwest::Response, limit: usize) -> anyhow::Result<Vec<u8>> {
    let mut document = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        anyhow::ensure!(
            chunk.len() <= limit - document.len(),
            "the price list is too large"
        );
        document.extend_from_slice(&chunk);
    }
    Ok(document)
}

fn priced(prices: Option<&PriceTable>, models: &[String]) -> HashMap<String, ModelPrice> {
    let Some(prices) = prices else {
        return HashMap::new();
    };
    models
        .iter()
        .filter_map(|model| Some((model.clone(), prices.price(model)?.clone())))
        .collect()
}

/// The prices of `models`, for those the list prices. With a saved list it
/// answers at once, and `cloud-prices-changed` follows when a newer list
/// changed a price. Without one it waits for the first download, and fails
/// when that brought none, so Usage asks again.
#[tauri::command]
#[specta::specta]
pub async fn get_cloud_prices(
    app: tauri::AppHandle,
    prices: State<'_, Arc<CloudPrices>>,
    models: Vec<String>,
) -> Result<HashMap<String, ModelPrice>, String> {
    let prices = prices.inner().clone();
    let (known, fetch) = prices.plan(&models, SystemTime::now());
    let Some(known) = known else {
        if fetch {
            if let Err(error) = prices.download(&models).await {
                log::warn!("Could not download cloud prices: {error:#}");
            }
        }
        let known = prices.known().prices.clone();
        return known
            .map(|known| priced(Some(&known), &models))
            .ok_or_else(|| "The price list has not been downloaded".to_string());
    };
    let known = Some(known);
    if !fetch {
        return Ok(priced(known.as_deref(), &models));
    }
    let current = priced(known.as_deref(), &models);
    tauri::async_runtime::spawn(async move {
        match prices.download(&models).await {
            Ok(true) => {
                let _ = app.emit("cloud-prices-changed", ());
            }
            Ok(false) => {}
            Err(error) => log::warn!("Could not refresh cloud prices: {error:#}"),
        }
    });
    Ok(current)
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIST: &str = r#"{"gpt-6.1-terra": {"input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06, "litellm_provider": "openai"}}"#;

    #[test]
    fn a_list_is_fetched_daily_or_early_for_a_new_model_but_never_twice_a_minute() {
        let (minute, day) = (Some(APART), Some(KEPT));
        let recent = Some(Duration::from_secs(59));
        assert!(due(None, None, false));
        assert!(!due(None, recent, false));
        assert!(due(None, minute, false));
        assert!(!due(Some(KEPT - APART), None, false));
        assert!(due(day, minute, false));
        assert!(due(Some(Duration::from_secs(3600)), minute, true));
        assert!(!due(day, recent, true));
    }

    #[tokio::test]
    async fn an_oversized_list_is_rejected_before_the_response_ends() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let serve = async {
            let (mut peer, _) = listener.accept().await.unwrap();
            assert!(peer.read(&mut [0; 1024]).await.unwrap() > 0);
            peer.write_all(
                b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n",
            )
            .await
            .unwrap();
            peer
        };
        let client = reqwest::Client::builder().no_proxy().build().unwrap();
        let (response, _peer) = tokio::join!(client.get(url).send(), serve);
        let error = tokio::time::timeout(Duration::from_secs(2), read_list(response.unwrap(), 4))
            .await
            .unwrap()
            .unwrap_err();
        assert_eq!(error.to_string(), "the price list is too large");
    }

    #[test]
    fn the_last_good_list_is_kept_and_answers_at_once() {
        let dir = tempfile::tempdir().unwrap();
        let now = SystemTime::now();
        let models = vec!["gpt-6.1-terra".to_string(), "gpt-next".to_string()];
        let first = CloudPrices::new(dir.path());
        assert!(matches!(first.plan(&models, now), (None, true)));
        assert!(first.take(LIST, now, &models).unwrap());
        // The same prices again are no change, and a broken list is not taken.
        assert!(!first.take(LIST, now, &models).unwrap());
        assert!(
            first.take("{}", now, &models).is_err() && first.take("<html>", now, &models).is_err()
        );

        // After a restart the saved copy answers. The model it lacks fetches
        // a newer list once, and a day later it is fetched again.
        let next = CloudPrices::new(dir.path());
        let (known, fetch) = next.plan(&models, now);
        assert!(fetch);
        assert_eq!(priced(known.as_deref(), &models).len(), 1);
        assert!(next.take("{}", now, &models).is_err());
        assert!(!next.plan(&models, now).1);
        next.known().tried = Some(Instant::now() - APART);
        assert!(next.plan(&models, now).1);
        assert!(!next.take(LIST, now, &models).unwrap());
        next.known().tried = None;
        assert!(!next.plan(&models, now).1);
        assert!(next.plan(&models, now + KEPT).1);
    }
}
