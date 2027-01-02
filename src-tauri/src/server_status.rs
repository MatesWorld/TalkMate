//! A ServeMate's status: everything a client shows about it, as the
//! server sends it (`server/README.md`). `ServerLink` keeps the latest one of
//! the server the app dictates with. Dictation reads its choices from it, and
//! the windows draw the models, badges and meters it carries, and name none
//! themselves.

use serde::{Deserialize, Serialize};
use specta::Type;
use tauri_specta::Event;

use crate::asr::{DictationLanguage, SpeechFamily, SpeechModel};
use crate::cleanup::CleanupStyle;
use talkmate_core::styling::{Category, CategoryStyles};

/// Everything the AI Models screen shows: the server's status, and whose
/// models these are. The windows get each new one as an event.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type, Event)]
pub struct AiModelsStatus {
    /// Compatibility with standalone servers. Never sent to the windows.
    #[serde(skip)]
    #[specta(skip)]
    pub(crate) prompts: talkmate_core::cleanup::chat::ServerPrompts,
    #[serde(default)]
    pub cloud: Option<CloudSettings>,
    #[serde(default)]
    pub can_write: bool,
    /// The name of the computer that runs these models.
    pub computer: String,
    /// What that computer runs: "Windows", "macOS", "Linux".
    pub system: String,
    /// Whether that is another computer, which this one is connected to.
    /// False for this computer's own models. The server does not send it:
    /// `ServerLink` knows.
    #[serde(default)]
    pub linked: bool,
    /// The paired computer's name while it does not answer and this
    /// computer's own models stand in. `ServerLink` knows, as `linked`.
    #[serde(default)]
    pub unreachable: Option<String>,
    /// The computer that ended this one's pairing, to say so.
    #[serde(default)]
    pub disconnected_by: Option<String>,
    /// The models that run on the computer, in the order to list them.
    pub models: Vec<ModelCard>,
    /// Newer models the user is asked to download, for the speech and the
    /// cleanup model in use.
    #[serde(default)]
    pub new_models: Vec<String>,
    /// The card for the chat providers in `text`.
    pub plan: PlanCard,
    /// The text providers. Those of kind `chat` are the rows of `plan`.
    pub text: Vec<TextProvider>,
    /// The id of the speech model in use.
    pub speech: Option<String>,
    /// What cleans up a dictation, when something was chosen.
    pub cleanup: Option<CleanupInUse>,
    /// The writing style of the cleanup in use: one of the app's cleanup
    /// styles, which the server only keeps. With Automatic styling, the
    /// style of Everything else.
    pub writing_style: Option<String>,
    /// Whether the writing style follows the place the user dictates in.
    #[serde(default = "on")]
    pub automatic_styling: bool,
    /// The writing style of each other category; TalkMate's default where
    /// none was chosen.
    #[serde(default)]
    pub category_styles: ChosenCategoryStyles,
    /// The apps and websites dictated in, and those the owner chose a
    /// category for.
    #[serde(default)]
    pub places: Vec<ShownPlace>,
    /// The languages the user dictates in, as ISO codes in the order picked;
    /// never empty. The server only keeps them: the user picks them on its
    /// page. A server older than that list says nothing, which is English.
    #[serde(default = "english")]
    pub dictation_languages: Vec<String>,
    /// Whether the speech model finds the language itself, in place of
    /// `dictation_languages`.
    #[serde(default)]
    pub auto_detect_language: bool,
    /// The other devices that may use these models.
    pub devices: Vec<Device>,
    /// Whether a pairing code can add a device now.
    pub pairing: bool,
    /// Whether its six digits can still add a computer: they have one try,
    /// and the code's QR code may outlive them.
    #[serde(default)]
    pub pairing_digits: bool,
    /// Whether a model import or a sign-in runs. `None` from a server too
    /// old to say. Never sent to the windows.
    #[serde(default, skip_serializing)]
    #[specta(skip)]
    pub working: Option<bool>,
    /// Whether other devices can reach the computer now.
    pub on_network: bool,
}

/// The writing style the owner chose for each category but Everything else.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct ChosenCategoryStyles {
    #[serde(default)]
    pub email: Option<String>,
    #[serde(default)]
    pub work_chat: Option<String>,
    #[serde(default)]
    pub personal_chat: Option<String>,
}

/// An app or website dictated in, as the server keeps it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct ShownPlace {
    /// `app:` and the app's identifier, or `site:` and a host name.
    pub id: String,
    pub name: String,
    /// TalkMate's guess of its category.
    pub guess: String,
    /// The owner's choice of category, when made.
    #[serde(default)]
    pub chosen: Option<String>,
}

/// One model with its card and how it stands on the computer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type)]
pub struct ModelCard {
    #[serde(default, skip_serializing)]
    #[specta(skip)]
    pub template: Option<[String; 2]>,
    pub id: String,
    pub name: String,
    pub kind: ModelKind,
    /// How the model runs: a speech model's family tells the app how to
    /// dictate with it (see [`SpeechFamily::named`]).
    #[serde(default)]
    pub family: String,
    /// What the model is best at, in a few words.
    pub badge: String,
    /// The one model of its kind that suits most people.
    #[serde(default)]
    pub recommended: bool,
    /// Listed under "more models", not in the main list.
    #[serde(default)]
    pub more: bool,
    /// One of the few models TalkMate's own lists show; the others are
    /// chosen on the server's page. The app works it out (see
    /// [`AiModelsStatus::mark_talkmates_models`]); a server older than that
    /// sent it itself.
    #[serde(default)]
    pub talkmate: bool,
    /// The models of its kind it is newer than: their users are asked to
    /// download it. A server older than that does not say.
    #[serde(default)]
    pub replaces: Vec<String>,
    #[serde(default)]
    pub meters: Vec<Meter>,
    /// The size of the download.
    pub bytes: u64,
    /// Speech: whether the model takes a vocabulary term list.
    #[serde(default)]
    pub vocabulary: bool,
    #[serde(default, skip_serializing)]
    #[specta(skip)]
    pub token_times: bool,
    /// Speech: whether the model takes a language.
    #[serde(default)]
    pub language: bool,
    /// Speech: the languages the model transcribes, as ISO codes.
    #[serde(default)]
    pub languages: Vec<String>,
    /// Text: whether the model writes in the style it is asked for.
    #[serde(default)]
    pub writing_style: bool,
    pub installed: bool,
    /// How far a running download is, 0 to 1; absent when none runs.
    #[serde(default)]
    pub downloading: Option<f64>,
    /// Whether the model is being got ready ahead of its first use.
    #[serde(default)]
    pub preparing: bool,
    /// The day a deprecated model retires, as `YYYY-MM-DD`. Only a
    /// ServeMate of its own sends it: the app's own server changes its
    /// models only with the app.
    #[serde(default)]
    pub retires: Option<String>,
    /// Whether the model was added to that ServeMate's list lately.
    #[serde(default)]
    pub new: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum ModelKind {
    Speech,
    Text,
}

/// The card for the user's own AI plans, which has no model file.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type)]
pub struct PlanCard {
    pub name: String,
    pub badge: String,
    #[serde(default)]
    pub meters: Vec<Meter>,
}

/// One strength on a card.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type)]
pub struct Meter {
    pub label: String,
    pub value: MeterValue,
}

/// A number is that many dots of five, a text is shown as it is, and true or
/// false is a yes or a no.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type)]
#[serde(untagged)]
pub enum MeterValue {
    Dots(u8),
    Yes(bool),
    Text(String),
}

/// A text provider: ChatGPT, Claude Code, Antigravity, or the models on the
/// computer.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, Type)]
pub struct TextProvider {
    #[serde(default)]
    pub effort: Option<String>,
    #[serde(default)]
    pub fast: bool,
    #[serde(default)]
    pub fast_allowed: bool,
    #[serde(default)]
    pub fast_refused: bool,
    pub id: String,
    pub name: String,
    pub kind: ProviderKind,
    /// Whether it can take requests now.
    pub ready: bool,
    /// Why it is not ready, as the server names it: `not_signed_in`,
    /// `not_installed`, …
    #[serde(default)]
    pub problem: Option<String>,
    /// The one thing to do next; nothing for the provider in use.
    #[serde(default)]
    pub action: Option<ProviderAction>,
    /// The provider's own page about its program.
    #[serde(default)]
    pub link: Option<String>,
    /// Whether it writes in the style it is asked for, whatever its model.
    #[serde(default)]
    pub writing_style: bool,
    /// Whether it can fill in Write for me's `result` form
    /// (`POST /v1/text/result`). An older server never says so.
    #[serde(default)]
    pub result: bool,
    /// The signed-in account, when the provider knows it.
    #[serde(default)]
    pub account: Option<String>,
    #[serde(default)]
    pub models: Vec<ProviderModel>,
    /// The model a request without one runs.
    #[serde(default)]
    pub default_model: Option<String>,
    /// Model available for one-pass dictation on this computer.
    #[serde(default)]
    pub dictation_model: Option<String>,
    /// Its program's install, while the models' computer can install it.
    #[serde(default)]
    pub install: Option<ProviderInstall>,
    /// Its program's installed version, when known.
    #[serde(default)]
    pub version: Option<String>,
    /// The latest available version of its program, when known.
    #[serde(default)]
    pub latest_version: Option<String>,
}

/// A provider's install with its maker's official installer
/// (`install_ai_plan`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct ProviderInstall {
    /// The official command, to run in a terminal instead.
    pub command: String,
    /// Whether the installer runs now.
    #[serde(default)]
    pub installing: bool,
    /// Whether it failed when it last ran.
    #[serde(default)]
    pub failed: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum ProviderKind {
    /// A plan's model, which takes instructions.
    Chat,
    /// A model on the computer, which continues a prompt.
    Completion,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum ProviderAction {
    /// Clean up with it (`change_ai_models_settings`).
    Use,
    /// `sign_in_chatgpt`, or `sign_in_ai_plan`.
    SignIn,
    /// `install_ai_plan`.
    Install,
    /// `check_ai_plans`.
    CheckAgain,
}

/// A model a provider offers.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct ProviderModel {
    #[serde(default)]
    pub efforts: Vec<String>,
    #[serde(default)]
    pub fast: bool,
    pub id: String,
    pub name: String,
}

/// The cleanup choice in use.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct CleanupInUse {
    /// A text provider's id.
    pub provider: String,
    pub kind: ProviderKind,
    /// The chosen model, or the provider's own default.
    pub model: Option<String>,
    /// Whether it can take requests now.
    pub ready: bool,
    /// Whether it writes in the style it is asked for.
    pub writing_style: bool,
}

/// Another device that may use these models.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
pub struct Device {
    pub id: String,
    /// The name the device gave itself, such as "Anshy's iPhone".
    pub name: String,
    pub kind: DeviceKind,
    /// What the device runs, as it said: "iPhone", "Windows".
    #[serde(default)]
    pub system: Option<String>,
    /// When it was added, in seconds since 1970.
    pub created: u64,
    /// When it last used the models, to the minute.
    pub active: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum DeviceKind {
    Phone,
    Computer,
}

/// The models TalkMate's own lists show. Every other model is chosen on
/// the server's page. A model newer than one of these (`replaces`) shows
/// too, so a model released online reaches TalkMate without an app release.
pub const TALKMATE_MODELS: [&str; 5] = [
    "cohere_transcribe_2_nano",
    "cohere_transcribe_2",
    "minidictate_01",
    "s1_mini",
    "emberon_2",
];

impl AiModelsStatus {
    /// Use the active connection, never an unrelated CLI sign-in discovered on the computer.
    pub(crate) fn writing_provider(&self, previous: Option<&str>) -> Option<&TextProvider> {
        let route = self.cloud.as_ref().and_then(|cloud| cloud.route(None));
        let speech = route.map(crate::settings::CloudSpeech::id);
        let combined = self
            .cloud
            .as_ref()
            .is_some_and(|cloud| cloud.combined(route));
        let ready = |id: &str| {
            self.text.iter().find(|p| {
                p.id == id
                    && p.kind == ProviderKind::Chat
                    && p.ready
                    && !(self.linked && id.ends_with("_api"))
            })
        };
        // Resolve the account before checking readiness. A temporary outage
        // must not redirect a later request to another account or paid key.
        let cleanup = self
            .cleanup
            .as_ref()
            .filter(|c| c.kind == ProviderKind::Chat);
        if combined && !self.linked {
            return speech.and_then(ready);
        }
        if let Some(choice) = cleanup {
            return if choice.ready {
                ready(&choice.provider)
            } else {
                None
            };
        }
        if self.linked {
            return None;
        }
        if let Some(id) = speech.or(previous) {
            return ready(id);
        }
        // Codex and Antigravity have isolated sign-ins. Claude Code can be
        // signed in outside TalkMate, so only use it when chosen here.
        self.text.iter().find(|p| {
            p.ready
                && p.kind == ProviderKind::Chat
                && (matches!(p.id.as_str(), "chatgpt" | "codex" | "antigravity")
                    || p.id.ends_with("_api"))
        })
    }

    /// Marks the models TalkMate's lists show (`talkmate`): those in
    /// [`TALKMATE_MODELS`], and each model newer than a marked one, however
    /// many steps newer. A model an older server marked stays marked.
    pub fn mark_talkmates_models(&mut self) {
        // Imported files belong to the computer that added them.
        if self.linked {
            self.models.retain(|m| !m.id.starts_with("custom-"));
            self.speech.take_if(|id| id.starts_with("custom-"));
            self.cleanup.take_if(|choice| {
                choice
                    .model
                    .as_deref()
                    .is_some_and(|id| id.starts_with("custom-"))
            });
        }
        let mut shown: Vec<String> = TALKMATE_MODELS.iter().map(|id| id.to_string()).collect();
        shown.extend(
            self.models
                .iter()
                .filter(|model| model.talkmate)
                .map(|model| model.id.clone()),
        );
        // Each pass marks the models one step newer; a chain is never longer
        // than the list.
        for _ in 0..=self.models.len() {
            let newer: Vec<String> = self
                .models
                .iter()
                .filter(|model| !shown.contains(&model.id))
                .filter(|model| model.replaces.iter().any(|old| shown.contains(old)))
                .map(|model| model.id.clone())
                .collect();
            if newer.is_empty() {
                break;
            }
            shown.extend(newer);
        }
        for model in &mut self.models {
            model.talkmate = shown.contains(&model.id) || model.id.starts_with("custom-");
        }
    }

    /// The speech model in use, when its card names a family this app knows.
    pub fn speech_model(&self) -> Option<SpeechModel> {
        let id = self.speech.as_deref()?;
        let card = self
            .models
            .iter()
            .find(|model| model.id == id && model.kind == ModelKind::Speech)?;
        let languages: Vec<DictationLanguage> = card
            .languages
            .iter()
            .filter_map(|code| DictationLanguage::from_code(code))
            .collect();
        let family = if id.starts_with("custom-") {
            match card.family.as_str() {
                "parakeet" => SpeechFamily::Parakeet,
                "cohere_v2" if card.token_times => SpeechFamily::Cohere {
                    vocabulary: card.vocabulary,
                },
                _ if card.vocabulary => SpeechFamily::AudioLlm,
                _ => SpeechFamily::Imported,
            }
        } else {
            SpeechFamily::named(&card.family, card.vocabulary)?
        };
        Some(SpeechModel::new(id, family, &languages))
    }

    /// The writing style of the cleanup in use, when the server keeps one of
    /// the app's. A saved old lowest style reads as the lowest offered one.
    pub fn cleanup_style(&self) -> Option<CleanupStyle> {
        style_named(self.writing_style.as_deref())
    }

    /// The writing style of each category: the owner's, else TalkMate's.
    pub fn category_styles(&self) -> CategoryStyles {
        let own = CategoryStyles::default();
        let chosen = &self.category_styles;
        CategoryStyles {
            email: style_named(chosen.email.as_deref()).unwrap_or(own.email),
            work_chat: style_named(chosen.work_chat.as_deref()).unwrap_or(own.work_chat),
            personal_chat: style_named(chosen.personal_chat.as_deref())
                .unwrap_or(own.personal_chat),
            everything_else: self.cleanup_style().unwrap_or(own.everything_else),
        }
    }

    /// The owner's choice of category for each place, by its id.
    pub fn chosen_categories(&self) -> Vec<(String, Category)> {
        self.places
            .iter()
            .filter_map(|place| {
                let category = Category::from_id(place.chosen.as_deref()?)?;
                Some((place.id.clone(), category))
            })
            .collect()
    }

    /// Whether the app may restart this server: it is this computer's, no
    /// other device uses or may join it, it downloads and installs nothing,
    /// and it says that no import or sign-in runs.
    pub fn may_restart(&self) -> bool {
        !self.linked
            && self.working == Some(false)
            && self.devices.is_empty()
            && !self.pairing
            && !self
                .models
                .iter()
                .any(|model| model.downloading.is_some() || model.preparing)
            && !self
                .text
                .iter()
                .any(|p| p.install.as_ref().is_some_and(|install| install.installing))
    }

    /// Whether the model `id` is downloaded on the server's computer.
    pub fn has_model(&self, id: &str) -> bool {
        self.models
            .iter()
            .any(|model| model.id == id && model.installed)
    }

    /// The languages the user dictates in, as this app knows them; empty
    /// means any, as with auto-detect on. A code this app does not know is
    /// left out.
    pub fn dictation_languages(&self) -> Vec<DictationLanguage> {
        if self.auto_detect_language {
            return Vec::new();
        }
        self.dictation_languages
            .iter()
            .filter_map(|code| serde_json::from_value(code.as_str().into()).ok())
            .collect()
    }

    /// Raw ISO language hints for cloud speech APIs (independent of the local
    /// speech model's supported languages). Empty when auto-detect is on.
    pub fn cloud_languages(&self) -> Vec<String> {
        if self.auto_detect_language {
            return Vec::new();
        }
        talkmate_core::recognition::speech_languages(&self.dictation_languages)
    }
}

/// The style `name` names, when it is one of the app's.
fn style_named(name: Option<&str>) -> Option<CleanupStyle> {
    serde_json::from_value::<CleanupStyle>(name?.into())
        .ok()
        .map(CleanupStyle::offered)
}

fn on() -> bool {
    true
}

fn english() -> Vec<String> {
    vec!["en".into()]
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// The cards of the models in ServeMate's built-in catalogue, none
    /// downloaded.
    fn catalogue_cards() -> serde_json::Value {
        let catalogue: serde_json::Value =
            serde_json::from_str(include_str!("../../server/src/catalogue.json")).unwrap();
        let mut models = catalogue["models"].clone();
        for model in models.as_array_mut().unwrap() {
            model["installed"] = false.into();
        }
        models
    }

    /// The speech model `id` as ServeMate's built-in catalogue describes it.
    pub(crate) fn speech_model(id: &str) -> SpeechModel {
        status(serde_json::json!({ "speech": id }))
            .speech_model()
            .unwrap()
    }

    /// A status with `fields` set, the built-in catalogue's models, and the
    /// rest empty.
    pub(crate) fn status(fields: serde_json::Value) -> AiModelsStatus {
        let mut status = serde_json::json!({
            "computer": "This PC", "system": "Windows", "models": catalogue_cards(),
            "plan": { "name": "Your AI plan", "badge": "No download" },
            "text": [], "speech": null, "cleanup": null, "writing_style": null,
            "devices": [], "pairing": false, "on_network": false,
        });
        status
            .as_object_mut()
            .unwrap()
            .extend(fields.as_object().unwrap().clone());
        serde_json::from_value(status).unwrap()
    }

    #[test]
    fn only_an_idle_server_no_device_uses_may_restart() {
        let idle = |fields: serde_json::Value| {
            let mut server = status(fields);
            server.working.get_or_insert(false);
            server
        };
        assert!(idle(serde_json::json!({})).may_restart());
        let text = |installing| {
            serde_json::json!([{
                "id": "codex", "name": "Codex", "kind": "chat", "ready": false,
                "install": {"command": "", "installing": installing},
            }])
        };
        assert!(idle(serde_json::json!({ "text": text(false) })).may_restart());
        let phone = serde_json::json!([{
            "id": "a", "name": "Phone", "kind": "phone", "created": 0, "active": 0,
        }]);
        for busy in [
            serde_json::json!({ "linked": true }),
            serde_json::json!({ "devices": phone }),
            serde_json::json!({ "pairing": true }),
            serde_json::json!({ "working": true }),
            serde_json::json!({ "text": text(true) }),
        ] {
            assert!(!idle(busy.clone()).may_restart(), "{busy}");
        }
        // A server too old to say may be importing a model or signing in.
        assert!(!status(serde_json::json!({})).may_restart());
        let mut downloading = idle(serde_json::json!({}));
        downloading.models[0].downloading = Some(0.4);
        assert!(!downloading.may_restart());
        let mut preparing = idle(serde_json::json!({}));
        preparing.models[0].preparing = true;
        assert!(!preparing.may_restart());
    }

    #[test]
    fn the_servers_status_is_read_as_it_is_written() {
        let status: AiModelsStatus = serde_json::from_str(
            r#"{
                "name": "TalkMate Server", "version": "0.1.0", "api": 1, "id": "9f2c",
                "computer": "Anshy's PC", "system": "Windows",
                "models": [{
                    "id": "fluid_speech_pro", "name": "Fluid Speech Pro", "kind": "speech",
                    "badge": "Best for most", "recommended": true, "more": false,
                    "meters": [
                        {"label": "Speed", "value": 5},
                        {"label": "Languages", "value": "25"},
                        {"label": "Writing style", "value": true}
                    ],
                    "bytes": 741819456, "languages": ["en", "de"],
                    "installed": false, "downloading": 0.42, "preparing": false
                }],
                "plan": {"name": "Your AI plan", "badge": "No download", "meters": []},
                "text": [{
                    "id": "chatgpt", "name": "ChatGPT", "kind": "chat", "ready": false,
                    "problem": "not_signed_in", "action": "sign_in", "writing_style": true,
                    "models": [], "default_model": "gpt-5.6-luna"
                }, {
                    "id": "codex", "name": "Codex", "kind": "chat", "ready": true,
                    "writing_style": true, "models": [], "version": "0.10.0",
                    "latest_version": "0.11.0",
                    "install": {"command": "npm i -g @openai/codex", "installing": false, "failed": false}
                }],
                "speech": null,
                "cleanup": {"provider": "local", "kind": "completion", "model": "s1_mini",
                            "ready": true, "writing_style": true},
                "writing_style": "formal",
                "devices": [{"id": "Qhy", "name": "Anshy's iPhone", "kind": "phone",
                             "system": "iPhone", "created": 1796036400, "active": 1796040000}],
                "pairing": false, "on_network": true
            }"#,
        )
        .unwrap();
        let model = &status.models[0];
        assert_eq!(model.downloading, Some(0.42));
        assert_eq!(
            model
                .meters
                .iter()
                .map(|meter| &meter.value)
                .collect::<Vec<_>>(),
            [
                &MeterValue::Dots(5),
                &MeterValue::Text("25".into()),
                &MeterValue::Yes(true)
            ]
        );
        assert_eq!(status.text[0].action, Some(ProviderAction::SignIn));
        assert_eq!(status.text[0].version, None);
        assert_eq!(status.text[0].latest_version, None);
        assert_eq!(status.text[1].id, "codex");
        assert_eq!(status.text[1].version.as_deref(), Some("0.10.0"));
        assert_eq!(status.text[1].latest_version.as_deref(), Some("0.11.0"));
        assert!(status.text[1].install.is_some());
        assert_eq!(status.devices[0].kind, DeviceKind::Phone);
        assert!(!status.linked);
    }

    #[test]
    fn the_choices_are_read_as_the_app_names_them() {
        let chosen = status(serde_json::json!({
            "models": [{
                "id": "qwen3_asr", "name": "Qwen3-ASR 1.7B", "kind": "speech",
                "family": "qwen3_asr", "languages": ["en", "tlh", "de"],
                "badge": "Fewest mistakes", "bytes": 1, "installed": true
            }, {
                "id": "from_the_future", "name": "Future", "kind": "speech",
                "family": "a_new_family", "languages": ["en"],
                "badge": "New", "bytes": 1, "installed": true
            }],
            "speech": "qwen3_asr",
            "writing_style": "casual",
        }));
        assert_eq!(
            chosen.speech_model(),
            Some(SpeechModel::new(
                "qwen3_asr",
                SpeechFamily::AudioLlm,
                &[DictationLanguage::En, DictationLanguage::De]
            ))
        );
        // The old lowest style, no longer offered, reads as very casual.
        assert_eq!(chosen.cleanup_style(), Some(CleanupStyle::SemiCasual));
        assert!(chosen.has_model("qwen3_asr") && !chosen.has_model("s1_mini"));
        // A model of a family or a style this app does not know is no choice
        // of its own; nor is a model the server does not list.
        let mut future = chosen.clone();
        future.speech = Some("from_the_future".into());
        assert_eq!(future.speech_model(), None);
        let unknown = status(serde_json::json!({
            "speech": "a_newer_model", "writing_style": "poetic",
        }));
        assert_eq!(unknown.speech_model(), None);
        assert_eq!(unknown.cleanup_style(), None);
    }

    /// A model card with only what the lists need.
    fn card(id: &str, kind: &str, more: serde_json::Value) -> serde_json::Value {
        let mut card = serde_json::json!({
            "id": id, "name": id, "kind": kind, "badge": "", "bytes": 1, "installed": false,
        });
        card.as_object_mut()
            .unwrap()
            .extend(more.as_object().unwrap().clone());
        card
    }

    /// The ids of the models TalkMate's lists show.
    fn marked(models: Vec<serde_json::Value>) -> Vec<String> {
        let mut status = status(serde_json::json!({ "models": models }));
        status.mark_talkmates_models();
        status
            .models
            .into_iter()
            .filter(|model| model.talkmate)
            .map(|model| model.id)
            .collect()
    }

    #[test]
    fn imports_are_selectable_only_on_their_own_computer() {
        let mut status = status(serde_json::json!({
            "models": [card("custom-example", "text", serde_json::json!({}))],
            "cleanup": { "provider": "local", "kind": "completion", "model": "custom-example",
                         "ready": true, "writing_style": false }
        }));
        status.mark_talkmates_models();
        assert!(status.models[0].talkmate);
        status.linked = true;
        status.mark_talkmates_models();
        assert!(status.models.is_empty() && status.cleanup.is_none());
    }

    /// TalkMate's lists show its own models and each model newer than one of
    /// them, however many steps newer, also when the model it replaces is
    /// gone from the server's list.
    #[test]
    fn talkmates_lists_show_its_own_models_and_those_newer() {
        let none = serde_json::json!({});
        let shown = marked(vec![
            card("cohere_transcribe_2_nano", "speech", none.clone()),
            card("qwen3_asr", "speech", none.clone()),
            card(
                "cohere_transcribe_3",
                "speech",
                serde_json::json!({ "replaces": ["cohere_transcribe_2"] }),
            ),
            card(
                "cohere_transcribe_4",
                "speech",
                serde_json::json!({ "replaces": ["cohere_transcribe_3"] }),
            ),
            card(
                "qwen3_asr_2",
                "speech",
                serde_json::json!({ "replaces": ["qwen3_asr"] }),
            ),
            card("s1_mini", "text", none.clone()),
            card(
                "s2_mini",
                "text",
                serde_json::json!({ "replaces": ["s1_mini", "emberon_2"] }),
            ),
        ]);
        assert_eq!(
            shown,
            [
                "cohere_transcribe_2_nano",
                "cohere_transcribe_3",
                "cohere_transcribe_4",
                "s1_mini",
                "s2_mini",
            ]
        );
    }

    /// Every cleanup model the pinned ServeMate lists is one TalkMate can
    /// prompt, and the one it recommends is the app's default, which a new
    /// install copies to it. Each model TalkMate's lists name is there.
    #[test]
    fn the_pinned_servers_cleanup_models_are_talkmates() {
        let catalogue: serde_json::Value =
            serde_json::from_str(include_str!("../../server/src/catalogue.json")).unwrap();
        let models = catalogue["models"].as_array().unwrap();
        for model in models.iter().filter(|model| model["kind"] == "text") {
            let known: Result<crate::cleanup::CleanupModel, _> =
                serde_json::from_value(model["id"].clone());
            assert!(known.is_ok(), "{} is not one of TalkMate's", model["id"]);
            if model["recommended"] == true {
                assert_eq!(known.unwrap(), Default::default());
            }
        }
        for id in TALKMATE_MODELS {
            assert!(models.iter().any(|model| model["id"] == id), "{id}");
        }
    }

    /// An older server marked TalkMate's models itself and named no newer
    /// ones: its marks are kept. A server that lists none of TalkMate's
    /// models marks none, so the lists show them all.
    #[test]
    fn an_older_servers_marks_are_kept() {
        let shown = marked(vec![
            card(
                "fluid_speech_pro",
                "speech",
                serde_json::json!({ "talkmate": true }),
            ),
            card("qwen3_asr", "speech", serde_json::json!({})),
        ]);
        assert_eq!(shown, ["fluid_speech_pro"]);
        let other = marked(vec![card("whisper", "speech", serde_json::json!({}))]);
        assert!(other.is_empty());
    }

    #[test]
    fn speech_controls_whether_cleanup_runs_separately() {
        use crate::settings::CloudSpeech::*;
        let mut cloud = CloudSettings::default();
        assert_eq!(cloud.route(Some(Codex)), Some(Codex));
        assert!(cloud.combined(Some(Codex)));
        assert!(cloud.combined(Some(Antigravity)));
        assert!(cloud.combined(Some(GeminiApi)));
        let verbatim: CloudSettings =
            serde_json::from_value(serde_json::json!({"smart":false})).unwrap();
        assert!(!verbatim.combined(Some(GeminiApi)));
        assert!(!cloud.combined(Some(OpenaiApi)));
        assert!(!cloud.combined(None));
        cloud.speech = Some("local".into());
        assert_eq!(cloud.route(Some(Codex)), None);
        cloud.openai_batch = true;
        assert!(!cloud.live(OpenaiApi));
        assert!(cloud.live(GeminiApi));
        cloud.openai_batch = false;
        cloud.openai_realtime = true;
        assert!(cloud.live(OpenaiApi));
        assert!(cloud.combined(Some(OpenaiApi)));
    }

    #[test]
    fn a_paired_computer_lends_its_api_but_not_its_plans() {
        use crate::settings::CloudSpeech::*;
        let paired = |speech: &str| {
            let mut said = status(serde_json::json!({ "cloud": {"speech": speech} }));
            said.linked = true;
            said.cloud()
        };
        for (id, route) in [("openai_api", OpenaiApi), ("gemini_api", GeminiApi)] {
            let cloud = paired(id);
            assert_eq!(cloud.route(None), Some(route));
            assert!(!cloud.live(route));
            // A plan chosen on this computer stays its choice.
            assert_eq!(cloud.route(Some(Codex)), Some(Codex));
        }
        assert!(paired("gemini_api").combined(Some(GeminiApi)));
        let mut paired_realtime = status(serde_json::json!({
            "cloud": {"speech": "openai_api", "openai_realtime": true}
        }));
        paired_realtime.linked = true;
        assert!(paired_realtime.cloud().combined(Some(OpenaiApi)));
        assert!(!paired_realtime.cloud().live(OpenaiApi));
        for id in ["codex", "antigravity", "local"] {
            assert_eq!(paired(id), CloudSettings::default());
        }
    }

    #[test]
    fn the_dictation_languages_are_read_as_the_app_knows_them() {
        use DictationLanguage::*;
        // A server that keeps no languages: English.
        assert_eq!(status(serde_json::json!({})).dictation_languages(), [En]);
        let picked = status(serde_json::json!({
            "dictation_languages": ["fr", "tlh", "de"],
        }));
        // A language this app does not know is left out.
        assert_eq!(picked.dictation_languages(), [Fr, De]);
        // Auto-detect is any language; the picks stay for later.
        let auto = status(serde_json::json!({
            "dictation_languages": ["fr", "de"], "auto_detect_language": true,
        }));
        assert!(auto.dictation_languages().is_empty());
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Type)]
#[serde(default)]
pub struct CloudSettings {
    pub speech: Option<String>,
    pub openai_batch: bool,
    pub openai_realtime: bool,
    pub gemini_batch: bool,
    pub smart: bool,
    pub delay: String,
    /// Whether these are a paired computer's (see [`AiModelsStatus::cloud`]).
    #[serde(skip)]
    #[specta(skip)]
    pub paired: bool,
}

impl AiModelsStatus {
    /// The cloud choices a dictation follows. A paired computer lends its
    /// API, never its plans: with one of those, its local model transcribes.
    pub fn cloud(&self) -> CloudSettings {
        use crate::settings::CloudSpeech::*;
        let mut cloud = self.cloud.clone().unwrap_or_default();
        if self.linked {
            if !matches!(cloud.route(None), Some(OpenaiApi | GeminiApi)) {
                return CloudSettings::default();
            }
            cloud.paired = true;
        }
        cloud
    }
}

impl Default for CloudSettings {
    fn default() -> Self {
        Self {
            speech: None,
            openai_batch: false,
            openai_realtime: false,
            gemini_batch: false,
            smart: true,
            delay: String::new(),
            paired: false,
        }
    }
}

impl CloudSettings {
    pub fn route(
        &self,
        previous: Option<crate::settings::CloudSpeech>,
    ) -> Option<crate::settings::CloudSpeech> {
        // This computer's own plan comes before a paired computer's API.
        if self.paired && previous.is_some() {
            return previous;
        }
        self.speech.as_ref().map_or(previous, |id| {
            serde_json::from_value(serde_json::Value::String(id.clone())).ok()
        })
    }
    pub fn live(&self, route: crate::settings::CloudSpeech) -> bool {
        use crate::settings::CloudSpeech::*;
        // Only this computer's own server takes live audio.
        if self.paired {
            return false;
        }
        match route {
            OpenaiApi => !self.openai_batch,
            GeminiApi => !self.gemini_batch,
            _ => false,
        }
    }
    pub fn combined(&self, route: Option<crate::settings::CloudSpeech>) -> bool {
        use crate::settings::CloudSpeech::*;
        matches!(route, Some(Codex | Antigravity))
            || (route == Some(GeminiApi) && self.smart)
            || (route == Some(OpenaiApi) && self.openai_realtime)
    }
}
