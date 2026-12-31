//! What the app downloads instead of waiting for a release: the public price
//! list, and the signed model list the desktop's ServeMate also follows
//! (`ServeMate/src/catalogue_updates.rs`). The app fetches and saves them;
//! this file reads them. The prices' rules are `talkmate_core::prices`.

use std::collections::BTreeMap;
use std::sync::Arc;

use base64::Engine;
use serde::Deserialize;
use talkmate_core::cleanup::chat_instructions;
use talkmate_core::prices::{PriceTable, Spent};

// MARK: Prices

/// The price list in use.
#[derive(uniffi::Object)]
pub struct CloudPriceTable(PriceTable);

/// What one request used. `input_tokens` includes the cached ones;
/// `audio_input_tokens` are counted apart.
#[derive(uniffi::Record)]
pub struct CloudSpent {
    pub audio_seconds: f64,
    pub audio_input_tokens: u64,
    pub input_tokens: u64,
    pub cached_input_tokens: u64,
    pub output_tokens: u64,
}

/// The prices in `document`: LiteLLM's list as downloaded, or the small copy
/// the app saved ([`CloudPriceTable::saved`]). `None` when it prices nothing.
#[uniffi::export]
pub fn read_cloud_prices(document: Vec<u8>) -> Option<Arc<CloudPriceTable>> {
    let table = PriceTable::read(std::str::from_utf8(&document).ok()?)?;
    Some(Arc::new(CloudPriceTable(table)))
}

#[uniffi::export]
impl CloudPriceTable {
    /// The copy the app keeps: only the prices TalkMate can use.
    pub fn saved(&self) -> String {
        serde_json::to_string(&self.0).unwrap_or_default()
    }

    pub fn lists(&self, model: String) -> bool {
        self.0.price(&model).is_some()
    }

    /// What `spent` costs on `model` in USD. `None` without a price for it.
    pub fn cost(&self, model: String, spent: CloudSpent) -> Option<f64> {
        self.0.price(&model)?.cost(&Spent {
            audio_seconds: spent.audio_seconds,
            audio_input_tokens: spent.audio_input_tokens,
            input_tokens: spent.input_tokens,
            cached_input_tokens: spent.cached_input_tokens,
            output_tokens: spent.output_tokens,
            ..Default::default()
        })
    }
}

// MARK: The signed model list

/// The Tauri configuration holds the key the model list is signed with
/// (`plugins.updater.pubkey`), which also signs the desktop's updates.
const DESKTOP_CONFIGURATION: &str = include_str!("../../../src-tauri/tauri.conf.json");

/// What the app reads from a model list whose signature was checked.
#[derive(uniffi::Record)]
pub struct SignedModelList {
    /// Rises with every published list. An older list never replaces a
    /// newer one.
    pub version: u32,
    /// The day the cloud models were listed, as `2026-12-04`, and each
    /// provider's models. Empty without a list the app can use.
    pub models_updated: String,
    pub providers: Vec<ListedProvider>,
    /// The words for chat models as JSON, for [`use_chat_instructions`].
    pub chat_instructions: Option<String>,
    /// The keyboard's look as JSON, for the app's `KeyboardLook`, which
    /// holds it to its limits.
    pub keyboard_look: Option<String>,
}

/// One provider's models, in the order a picker lists them.
#[derive(uniffi::Record)]
pub struct ListedProvider {
    /// As ServeMate names it, such as `openai_api`.
    pub id: String,
    /// The model the list recommends. The first one when left out.
    pub default: Option<String>,
    pub models: Vec<ListedModel>,
}

#[derive(uniffi::Record)]
pub struct ListedModel {
    pub id: String,
    pub name: String,
    /// Whether the provider also runs it faster, for a higher price.
    pub fast: bool,
}

#[derive(Deserialize)]
struct Catalogue {
    version: u32,
    model_manifest: Option<serde_json::Value>,
    chat_instructions: Option<serde_json::Value>,
    keyboard_look: Option<serde_json::Value>,
}

/// As `ServeMate/src/text/manifest.rs` reads it.
#[derive(Deserialize)]
struct Manifest {
    updated: String,
    providers: BTreeMap<String, Provider>,
}

#[derive(Deserialize)]
struct Provider {
    default: Option<String>,
    models: Vec<Model>,
}

#[derive(Deserialize)]
struct Model {
    id: String,
    name: String,
    #[serde(default)]
    aliases: Vec<String>,
    #[serde(default)]
    fast: bool,
}

impl Provider {
    /// A list a picker can use: it has models, each with an id and a name,
    /// and its default is one of them. The default may be an alias, which
    /// becomes the model's id.
    fn listed(self, id: String) -> Option<ListedProvider> {
        let named = |model: &Model| !model.id.trim().is_empty() && !model.name.trim().is_empty();
        if self.models.is_empty() || !self.models.iter().all(named) {
            return None;
        }
        let default = match &self.default {
            None => None,
            Some(name) => Some(
                self.models
                    .iter()
                    .find(|model| &model.id == name)
                    .or_else(|| {
                        self.models
                            .iter()
                            .find(|model| model.aliases.contains(name))
                    })?
                    .id
                    .clone(),
            ),
        };
        Some(ListedProvider {
            id,
            default,
            models: self
                .models
                .into_iter()
                .map(|model| ListedModel {
                    id: model.id,
                    name: model.name,
                    fast: model.fast,
                })
                .collect(),
        })
    }
}

/// The model list in `json`, when `signature` (the `.sig` file beside it) is
/// the key's. `None` for anything else: the app then keeps what it has.
#[uniffi::export]
pub fn read_signed_model_list(json: Vec<u8>, signature: String) -> Option<SignedModelList> {
    let configuration: serde_json::Value = serde_json::from_str(DESKTOP_CONFIGURATION).ok()?;
    let key = configuration.pointer("/plugins/updater/pubkey")?.as_str()?;
    verified(&json, &signature, key)
}

/// Both the key and the signature are minisign files in base64, as Tauri's
/// signer writes them.
fn verified(json: &[u8], signature: &str, public_key: &str) -> Option<SignedModelList> {
    let text = |encoded: &str| {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(encoded.trim())
            .ok()?;
        String::from_utf8(bytes).ok()
    };
    let key = minisign_verify::PublicKey::decode(&text(public_key)?).ok()?;
    let signature = minisign_verify::Signature::decode(&text(signature)?).ok()?;
    key.verify(json, &signature, false).ok()?;
    let catalogue: Catalogue = serde_json::from_slice(json).ok()?;
    let manifest = catalogue
        .model_manifest
        .and_then(|manifest| serde_json::from_value::<Manifest>(manifest).ok());
    let (models_updated, providers) = match manifest {
        Some(manifest) => (
            manifest.updated,
            manifest
                .providers
                .into_iter()
                .filter_map(|(id, provider)| provider.listed(id))
                .collect(),
        ),
        None => (String::new(), Vec::new()),
    };
    Some(SignedModelList {
        version: catalogue.version,
        models_updated,
        providers,
        chat_instructions: catalogue
            .chat_instructions
            .map(|instructions| instructions.to_string()),
        keyboard_look: catalogue.keyboard_look.map(|look| look.to_string()),
    })
}

/// Puts the signed list's words for chat models in use when they are newer
/// than the built-in ones and can be used (`chat_instructions::use_remote`).
/// `false` keeps what was in use.
#[uniffi::export]
pub fn use_chat_instructions(json: String) -> bool {
    chat_instructions::use_remote(&json)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A key pair as Tauri's signer makes one: the public key, in base64,
    /// and a function that signs as `tauri signer sign` does.
    fn signer() -> (String, impl Fn(&[u8]) -> String) {
        let pair = minisign::KeyPair::generate_unencrypted_keypair().unwrap();
        let encode = |text: String| base64::engine::general_purpose::STANDARD.encode(text);
        let public = encode(pair.pk.to_box().unwrap().to_string());
        let secret = pair.sk;
        let sign = move |data: &[u8]| {
            let signature =
                minisign::sign(None, &secret, std::io::Cursor::new(data), None, None).unwrap();
            encode(signature.to_string())
        };
        (public, sign)
    }

    #[test]
    fn only_a_list_the_key_signed_is_read() {
        let (public, sign) = signer();
        let (_, other) = signer();
        let json = serde_json::json!({
            "version": 41,
            "models": [],
            "model_manifest": { "updated": "2027-01-02", "providers": {
                "claude_api": { "default": "opus", "models": [
                    { "id": "claude-haiku-5-5", "name": "Haiku 5.5", "efforts": ["low"] },
                    { "id": "claude-opus-5-5", "name": "Opus 5.5", "aliases": ["opus"], "fast": true },
                ] },
                "openai_api": { "models": [{ "id": "gpt-next", "name": "GPT Next" }] },
                // Not usable: a default it does not list, no models, a model without a name.
                "gemini_api": { "default": "gone", "models": [{ "id": "one", "name": "One" }] },
                "codex": { "models": [] },
                "claude_code": { "models": [{ "id": "one", "name": " " }] },
            } },
            "chat_instructions": { "format": 1, "updated": "2027-01-02" },
            "keyboard_look": { "format": 1, "updated": "2027-01-03", "sizes": { "bar_height": 56 } },
        })
        .to_string()
        .into_bytes();

        let list = verified(&json, &sign(&json), &public).unwrap();
        assert_eq!(
            (list.version, list.models_updated.as_str()),
            (41, "2027-01-02")
        );
        let ids: Vec<_> = list.providers.iter().map(|p| p.id.as_str()).collect();
        assert_eq!(ids, ["claude_api", "openai_api"]);
        let claude = &list.providers[0];
        assert_eq!(claude.default.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(claude.models[0].name, "Haiku 5.5");
        assert!(!claude.models[0].fast && claude.models[1].fast);
        assert_eq!(list.providers[1].default, None);
        let words: serde_json::Value =
            serde_json::from_str(&list.chat_instructions.unwrap()).unwrap();
        assert_eq!(words["updated"], "2027-01-02");
        let look: serde_json::Value = serde_json::from_str(&list.keyboard_look.unwrap()).unwrap();
        assert_eq!(look["sizes"]["bar_height"], 56);

        assert!(verified(&json, &other(&json), &public).is_none());
        assert!(verified(&json, "", &public).is_none());
        let mut altered = json.clone();
        altered.push(b' ');
        assert!(verified(&altered, &sign(&json), &public).is_none());
        // Signed, but not a model list.
        assert!(verified(b"[]", &sign(b"[]"), &public).is_none());
    }

    #[test]
    fn a_list_without_the_newer_parts_still_reads() {
        let (public, sign) = signer();
        let json = br#"{"version":7,"models":[],"model_manifest":{"updated":1}}"#;
        let list = verified(json, &sign(json), &public).unwrap();
        assert_eq!(list.version, 7);
        assert!(list.providers.is_empty() && list.models_updated.is_empty());
        assert!(list.chat_instructions.is_none() && list.keyboard_look.is_none());
    }

    /// The desktop's key is there and is a minisign key, so a published
    /// list can be checked. Nothing signed with another key passes.
    #[test]
    fn the_desktops_key_is_built_in() {
        let (_, sign) = signer();
        let json = br#"{"version":7}"#;
        assert!(read_signed_model_list(json.to_vec(), sign(json)).is_none());
        let configuration: serde_json::Value = serde_json::from_str(DESKTOP_CONFIGURATION).unwrap();
        let key = configuration["plugins"]["updater"]["pubkey"]
            .as_str()
            .unwrap();
        let file = base64::engine::general_purpose::STANDARD
            .decode(key)
            .unwrap();
        assert!(minisign_verify::PublicKey::decode(std::str::from_utf8(&file).unwrap()).is_ok());
    }

    #[test]
    fn prices_cross_the_bridge() {
        let document = br#"{"gpt-6.1-terra": {"input_cost_per_token": 1e-06, "output_cost_per_token": 5e-06, "litellm_provider": "openai"}}"#;
        let table = read_cloud_prices(document.to_vec()).unwrap();
        let spent = || CloudSpent {
            audio_seconds: 0.0,
            audio_input_tokens: 0,
            input_tokens: 1000,
            cached_input_tokens: 0,
            output_tokens: 100,
        };
        let cost = table.cost("gpt-6.1-terra".into(), spent()).unwrap();
        assert!((cost - 0.0015).abs() < 1e-12);
        assert!(table.lists("gpt-6.1-terra".into()) && !table.lists("gpt-none".into()));
        assert!(table.cost("gpt-none".into(), spent()).is_none());
    }
}
