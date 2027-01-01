//! Whether a dictation can start. ServeMate runs the models, so the models
//! are ready once the server answers and has loaded the speech model in use.
//! Recording does not wait for that: while the server starts or loads a
//! downloaded model, the user can already speak, and the dictation waits for
//! the model once they stop ([`wait_for_models`]). Only a failure stops a
//! recording from starting.
//!
//! The server's status arrives by itself (`ServerLink::follow`), and every
//! change comes through [`server_changed`]. So the app gets ready again with
//! no one asking when the server starts, restarts, or gets another model.
use crate::{
    asr::SpeechModel,
    bundled_server::BundledServer,
    managers::audio::AudioRecordingManager,
    server_status::AiModelsStatus,
    settings::{default_dictation_languages, get_settings, write_settings},
    talkmate_server::ServerLink,
};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::{AppHandle, Emitter, Manager};

/// How long the server may take to answer before a dictation is refused as
/// failed, not as still getting ready. It starts in about a second.
const SERVER_START_LIMIT: Duration = Duration::from_secs(15);

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, specta::Type)]
#[serde(rename_all = "snake_case")]
pub enum DictationReadiness {
    /// The server starts, or loads the speech model. A dictation can start.
    Preparing,
    Ready,
    /// The speech model is not downloaded, did not load, or the server does
    /// not answer.
    Failed,
}

impl DictationReadiness {
    /// Whether a recording can start now: the models are ready, or will be
    /// by themselves.
    pub fn can_record(self) -> bool {
        self != Self::Failed
    }
}

/// Why a dictation did not get its models (see [`wait_for_models`]).
#[derive(Debug, PartialEq, Eq)]
pub enum ModelsWait {
    Cancelled,
    Failed,
}

impl std::fmt::Display for ModelsWait {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Cancelled => "Dictation cancelled while the speech model got ready",
            Self::Failed => "The speech model could not be got ready",
        })
    }
}

impl std::error::Error for ModelsWait {}

/// How often a dictation waiting for its models looks again.
const MODELS_WAIT_STEP: Duration = Duration::from_millis(50);
/// How long a stopped dictation waits for its speech model. A downloaded
/// model loads in 5 to 30 seconds; one that takes longer, or a server that
/// never settles, fails the dictation with its recording kept for Retry.
const MODELS_WAIT_LIMIT: Duration = Duration::from_secs(120);
/// How long a pause lasts before the server restarts, so a quick Resume
/// finds it running.
const LASTING_PAUSE: Duration = Duration::from_secs(2);

/// While paired, only the old cleanup and style can move. Language and
/// speech choices need the local server's own status first.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
enum Migration {
    #[default]
    Pending,
    Copying,
    AwaitingLocal,
    Failed,
    Settled,
}

impl Migration {
    fn begin(&mut self, local: bool) -> bool {
        if matches!(self, Self::Copying | Self::Settled) || (!local && *self == Self::AwaitingLocal)
        {
            return false;
        }
        *self = Self::Copying;
        true
    }

    fn finish(&mut self, local: bool, success: bool) {
        *self = match (local, success) {
            (_, false) => Self::Failed,
            (false, true) => Self::AwaitingLocal,
            (true, true) => Self::Settled,
        };
    }
}

/// What the app knows of the server in use, since it last began to answer.
#[derive(Default)]
struct PreparationState {
    /// The speech model the server has loaded.
    ready: Option<SpeechModel>,
    /// The speech model the server is loading for this app.
    loading: Option<SpeechModel>,
    /// The speech model the server could not load.
    failed: Option<SpeechModel>,
    /// The cleanup that was told to get ready: its provider and model.
    warmed_cleanup: Option<(String, Option<String>)>,
    /// Since when the server has not answered.
    silent_since: Option<Instant>,
    /// Counts the times the server stopped answering or TalkMate paused, so a
    /// load that began before one does not count after it.
    stretch: u64,
    migration: Migration,
    published: Option<DictationReadiness>,
}

impl PreparationState {
    fn status(&self, server: Option<&AiModelsStatus>) -> DictationReadiness {
        let Some(server) = server else {
            let silent_too_long = self
                .silent_since
                .is_some_and(|since| since.elapsed() >= SERVER_START_LIMIT);
            return if silent_too_long {
                DictationReadiness::Failed
            } else {
                DictationReadiness::Preparing
            };
        };
        // The app's own server does not have the user's choices yet.
        if !server.linked && self.migration != Migration::Settled {
            return if self.migration == Migration::Failed {
                DictationReadiness::Failed
            } else {
                DictationReadiness::Preparing
            };
        }
        match installed_speech_model(server) {
            // Nothing to load: the model has to be downloaded first.
            None => DictationReadiness::Failed,
            Some(model) if self.ready.as_ref() == Some(&model) => DictationReadiness::Ready,
            Some(model) if self.failed.as_ref() == Some(&model) && self.loading.is_none() => {
                DictationReadiness::Failed
            }
            Some(_) => DictationReadiness::Preparing,
        }
    }

    /// Whether a dictation that uses `model` can be transcribed now. `None`
    /// is the model in use, for a dictation that did not know it when it
    /// started. A dictation keeps its model when another is chosen: it then
    /// waits only for a load of its own model, and otherwise lets the server
    /// answer as it does.
    fn status_for(
        &self,
        server: Option<&AiModelsStatus>,
        model: Option<&SpeechModel>,
    ) -> DictationReadiness {
        let current = self.status(server);
        let Some(model) = model else {
            return current;
        };
        let in_use = server.and_then(installed_speech_model);
        if server.is_none() || in_use.as_ref() == Some(model) {
            return current;
        }
        if self.loading.as_ref() == Some(model) {
            DictationReadiness::Preparing
        } else if self.failed.as_ref() == Some(model) && self.loading.is_none() {
            DictationReadiness::Failed
        } else {
            DictationReadiness::Ready
        }
    }

    /// The server stopped answering: what it had loaded is unknown.
    fn forget_server(&mut self) {
        if self.silent_since.is_none() {
            self.silent_since = Some(Instant::now());
            self.stretch += 1;
        }
        self.ready = None;
        self.failed = None;
        self.warmed_cleanup = None;
    }

    /// Whether this is still the pause of `stretch`, not a later one, with
    /// the same server and no load left to finish.
    fn rests_since(&self, stretch: u64) -> bool {
        self.stretch == stretch && self.loading.is_none()
    }

    /// TalkMate paused: the server let go of its models, and a load that
    /// runs now counts for nothing.
    fn let_go(&mut self) {
        self.stretch += 1;
        self.ready = None;
        self.failed = None;
        self.warmed_cleanup = None;
    }
}

/// A ready connection can dictate without waiting for the local speech model.
/// Local captions still check their own model through `status_for`.
fn cloud_speech_ready(server: &AiModelsStatus) -> bool {
    let Some(route) = server.cloud().route(None) else {
        return false;
    };
    server.text.iter().any(|p| {
        p.id == route.id()
            && p.ready
            && (p.dictation_model.is_some()
                || matches!(
                    route,
                    crate::settings::CloudSpeech::OpenaiApi
                        | crate::settings::CloudSpeech::GeminiApi
                ))
    })
}

/// The speech model in use on `server`, when this app knows it and the
/// server has it downloaded.
fn installed_speech_model(server: &AiModelsStatus) -> Option<SpeechModel> {
    server
        .speech_model()
        .filter(|model| server.has_model(model.id()))
}

/// Whether the status of the server in use is the user's to see: the app's
/// own server shows nothing until it has the choices the user made before
/// it kept them, so no window takes a model for missing meanwhile.
pub fn status_is_settled(app: &AppHandle, server: &AiModelsStatus) -> bool {
    server.linked || app.state::<Arc<ModelReadiness>>().state().migration == Migration::Settled
}

/// Whether nothing is left to download on `server` before it transcribes: it
/// has the speech model it uses, a ready cloud route, or a paired API.
fn has_speech(server: &AiModelsStatus) -> bool {
    server.cloud().paired || cloud_speech_ready(server) || installed_speech_model(server).is_some()
}

/// [`has_speech`] of the server in use, so dictation is ready or soon will be.
pub fn speech_installed(app: &AppHandle) -> bool {
    app.state::<Arc<ServerLink>>()
        .status()
        .as_ref()
        .is_some_and(has_speech)
}

#[derive(Default)]
pub struct ModelReadiness(Mutex<PreparationState>);

impl ModelReadiness {
    fn state(&self) -> std::sync::MutexGuard<'_, PreparationState> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A retry can find the changes already applied after a lost reply.
    /// No further server event will tell setup it can use this status.
    fn remaining_choices(
        &self,
        settings: &crate::settings::AppSettings,
        own: Option<&AiModelsStatus>,
        settled: impl FnOnce(),
    ) -> Option<serde_json::Value> {
        let choices = choices_to_copy(settings, own);
        if choices.is_none() {
            self.state().migration.finish(own.is_some(), true);
            if own.is_some() {
                settled();
            }
        }
        choices
    }

    /// Uses what the app already knows, so it never waits for the server.
    pub fn status(&self, app: &AppHandle) -> DictationReadiness {
        let server = app.state::<Arc<ServerLink>>().status();
        let state = self.state();
        if server.as_ref().is_some_and(|s| {
            (s.linked || state.migration == Migration::Settled) && cloud_speech_ready(s)
        }) {
            return DictationReadiness::Ready;
        }
        state.status(server.as_ref())
    }

    /// Whether a dictation that uses `model` can be transcribed now (see
    /// [`PreparationState::status_for`]).
    pub fn status_for(&self, app: &AppHandle, model: Option<&SpeechModel>) -> DictationReadiness {
        let server = app.state::<Arc<ServerLink>>().status();
        self.state().status_for(server.as_ref(), model)
    }
}

/// Resolve the route before sending any audio. A cloud selection does not
/// require a downloaded speech model to finish loading.
pub async fn wait_for_choices(
    app: &AppHandle,
    is_cancelled: impl Fn() -> bool,
) -> Result<AiModelsStatus, ModelsWait> {
    let link = app.state::<Arc<ServerLink>>();
    let started = Instant::now();
    loop {
        if is_cancelled() {
            return Err(ModelsWait::Cancelled);
        }
        if let Some(status) = link.status().filter(|s| status_is_settled(app, s)) {
            return Ok(status);
        }
        if started.elapsed() >= MODELS_WAIT_LIMIT {
            return Err(ModelsWait::Failed);
        }
        tokio::time::sleep(MODELS_WAIT_STEP).await;
    }
}

/// Waits until the speech model of a dictation recorded while it got ready
/// is loaded: `model`, or the model in use when `None`. Returns at once when
/// it is. A model that takes longer than [`MODELS_WAIT_LIMIT`] counts as
/// failed, so the dictation keeps its recording for Retry.
pub async fn wait_for_models(
    app: &AppHandle,
    model: Option<&SpeechModel>,
    is_cancelled: impl Fn() -> bool,
) -> Result<(), ModelsWait> {
    let readiness = Arc::clone(&app.state::<Arc<ModelReadiness>>());
    wait_until_settled(
        || readiness.status_for(app, model),
        is_cancelled,
        MODELS_WAIT_LIMIT,
    )
    .await
}

async fn wait_until_settled(
    status: impl Fn() -> DictationReadiness,
    is_cancelled: impl Fn() -> bool,
    limit: Duration,
) -> Result<(), ModelsWait> {
    let started = Instant::now();
    loop {
        if is_cancelled() {
            return Err(ModelsWait::Cancelled);
        }
        match status() {
            DictationReadiness::Ready => return Ok(()),
            DictationReadiness::Failed => return Err(ModelsWait::Failed),
            DictationReadiness::Preparing if started.elapsed() >= limit => {
                return Err(ModelsWait::Failed)
            }
            DictationReadiness::Preparing => tokio::time::sleep(MODELS_WAIT_STEP).await,
        }
    }
}

/// Starts the wait for the server in use, and loads what a recording needs
/// of the app's own: the voice activity detector. Call it once, at launch,
/// before the link is followed.
pub fn start(app: &AppHandle) {
    app.state::<Arc<ModelReadiness>>().state().silent_since = Some(Instant::now());
    let handle = app.clone();
    std::thread::spawn(move || {
        if let Err(error) = handle.state::<Arc<AudioRecordingManager>>().preload_vad() {
            log::warn!("Voice activity detector could not be prepared: {error:#}");
        }
    });
}

/// The server's status changed, or it stopped answering. The link calls
/// this (`ServerLink::follow`).
pub fn server_changed(app: &AppHandle) {
    let server = app.state::<Arc<ServerLink>>().status();
    {
        let readiness = app.state::<Arc<ModelReadiness>>();
        let mut state = readiness.state();
        match server {
            Some(_) => state.silent_since = None,
            None => state.forget_server(),
        }
    }
    if server.is_some() {
        copy_choices_once(app);
        get_ready(app, false);
    }
    publish_status(app);
}

/// Asks the server to load what the next dictation needs, unless it has. A
/// press of the shortcut and Retry call this, and a load that failed is
/// tried again.
pub fn prepare(app: &AppHandle) {
    copy_choices_once(app);
    get_ready(app, true);
    publish_status(app);
}

/// TalkMate paused: this computer's server lets go of its speech and cleanup
/// models, and nothing loads them again until a resume ([`prepare`]).
pub fn release(app: &AppHandle) {
    app.state::<Arc<ModelReadiness>>().state().let_go();
    app.state::<Arc<ServerLink>>().unload_own();
    publish_status(app);
}

/// After a pause that lasts, restarts this computer's own server to give back
/// the graphics memory unloading leaves behind: NVIDIA's Windows driver keeps
/// up to a few gigabytes of what the models used until the process ends, and
/// Windows does not take it back for a game that needs it. Nothing the server
/// may still be doing is cut off.
pub fn free_graphics_memory(app: &AppHandle) {
    if !has_nvidia_driver() {
        return;
    }
    let app = app.clone();
    let paused = app.state::<Arc<ModelReadiness>>().state().stretch;
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(LASTING_PAUSE).await;
        let idle = app
            .state::<Arc<ServerLink>>()
            .status()
            .is_some_and(|server| server.may_restart());
        let readiness = app.state::<Arc<ModelReadiness>>();
        // Under the lock a resume takes to load the models.
        let state = readiness.state();
        if idle && crate::pause::is_paused() && state.rests_since(paused) {
            app.state::<Arc<BundledServer>>().restart();
        }
    });
}

/// TalkMate resumed: the server keeps running, unless its restart has begun.
/// Call it once TalkMate counts as resumed.
pub fn keep_server(app: &AppHandle) {
    // Under the lock `free_graphics_memory` checks the pause and asks for
    // the restart with, so it cannot ask after this.
    let readiness = app.state::<Arc<ModelReadiness>>();
    let _state = readiness.state();
    app.state::<Arc<BundledServer>>().keep_running();
}

fn has_nvidia_driver() -> bool {
    cfg!(windows)
        && std::env::var_os("SystemRoot")
            .is_some_and(|root| Path::new(&root).join(r"System32\nvapi64.dll").is_file())
}

/// Has the server load the speech model in use and get its cleanup ready,
/// where that is not done. A load that failed is tried again only when
/// `retry_failed`: the status changes often, and each change comes here.
/// Nothing loads while TalkMate is paused.
fn get_ready(app: &AppHandle, retry_failed: bool) {
    let link = Arc::clone(&app.state::<Arc<ServerLink>>());
    let Some(server) = link.status() else {
        return;
    };
    let readiness = Arc::clone(&app.state::<Arc<ModelReadiness>>());
    let mut state = readiness.state();
    // Check under the same lock that invalidates pending loads on pause.
    if crate::pause::is_paused() {
        return;
    }

    // The cleanup model loads at launch, as the speech model does, so the
    // first dictation does not wait for it.
    let cleanup = server
        .cleanup
        .as_ref()
        .filter(|cleanup| cleanup.ready)
        .map(|cleanup| (cleanup.provider.clone(), cleanup.model.clone()));
    if cleanup.is_some() && state.warmed_cleanup != cleanup {
        state.warmed_cleanup = cleanup;
        let link = Arc::clone(&link);
        tauri::async_runtime::spawn(async move {
            link.warm_cleanup(link.selection().styling(None), false, None)
                .await;
            // TalkMate paused meanwhile.
            if crate::pause::is_paused() {
                link.unload_own();
            }
        });
    }

    let Some(model) = installed_speech_model(&server) else {
        return;
    };
    // A load that is running comes back here when it ends.
    if state.ready.as_ref() == Some(&model)
        || state.loading.is_some()
        || (state.failed.as_ref() == Some(&model) && !retry_failed)
    {
        return;
    }
    state.loading = Some(model.clone());
    state.failed = None;
    let stretch = state.stretch;
    drop(state);
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let started = Instant::now();
        let loaded = link.prepare_speech(&model).await;
        let id = model.id();
        match &loaded {
            Ok(()) => log::info!("Speech model {id} ready in {:?}", started.elapsed()),
            Err(error) => log::warn!("Speech model {id} could not be got ready: {error}"),
        }
        {
            let mut state = readiness.state();
            state.loading = None;
            // The server stopped answering, or TalkMate paused, meanwhile: it
            // has to load again.
            if state.stretch == stretch {
                match loaded {
                    Ok(()) => state.ready = Some(model),
                    Err(_) => state.failed = Some(model),
                }
            }
        }
        // TalkMate paused while the model loaded: let go of it again.
        if crate::pause::is_paused() {
            link.unload_own();
        }
        // Another model may have been chosen meanwhile.
        get_ready(&app, false);
        publish_status(&app);
    });
}

/// Before ServeMate kept them, the app's settings held the cleanup model,
/// the writing style and the Dictation languages. The first time the app's
/// own server answers, they are copied to it (see [`choices_to_copy`]); a new
/// install copies the defaults. From then on the server's choice is the only
/// one. The speech model chosen then is not copied: everyone moved to
/// TalkMate's default since, which setup downloads.
fn copy_choices_once(app: &AppHandle) {
    let link = Arc::clone(&app.state::<Arc<ServerLink>>());
    // The app's own server gets them, also while this computer uses another
    // one's models: that one keeps its owner's choices.
    let Some(own) = link.own_server() else {
        return;
    };
    let readiness = Arc::clone(&app.state::<Arc<ModelReadiness>>());
    let Some(current) = link.status() else {
        return;
    };
    let own_status = (!current.linked).then_some(current);
    let local = own_status.is_some();
    if !readiness.state().migration.begin(local) {
        return;
    }
    let mut settings = get_settings(app);
    // The languages are settled once the own server's status is known: copied,
    // or left out for a choice made on the page (see `choices_to_copy`). Then
    // the default goes back in settings, so they are never copied again.
    let Some(choices) = readiness.remaining_choices(&settings, own_status.as_ref(), || {
        publish_choices(app);
    }) else {
        if local && settings.dictation_languages != default_dictation_languages() {
            settings.dictation_languages = default_dictation_languages();
            write_settings(app, settings);
        }
        if !local && link.status().is_some_and(|s| !s.linked) {
            copy_choices_once(app);
        }
        return;
    };
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let copied = link.change_settings(&own, &choices).await;
        match &copied {
            Ok(()) => {
                let mut settings = get_settings(&app);
                settings.server_has_choices = true;
                if local {
                    settings.dictation_languages = default_dictation_languages();
                }
                write_settings(&app, settings);
                log::info!("Copied the model choices to ServeMate: {choices}");
            }
            // Retried on a status change, on Retry, or after a short delay.
            Err(error) => log::warn!("The model choices were not copied to the server: {error}"),
        }
        readiness.state().migration.finish(local, copied.is_ok());
        // A switch to this computer while copying may already have delivered
        // the only status that lets us check the language and speech choices.
        if !local && link.status().is_some_and(|s| !s.linked) {
            copy_choices_once(&app);
        }
        // Setup may still be waiting for its first status, with no Retry
        // button yet. Retry transient failures even if the stream stays quiet.
        if copied.is_err() && local {
            let retry = app.clone();
            tauri::async_runtime::spawn(async move {
                tokio::time::sleep(Duration::from_secs(5)).await;
                if retry.state::<Arc<ModelReadiness>>().state().migration == Migration::Failed {
                    copy_choices_once(&retry);
                }
            });
        }
        // The status with these choices may have come just before.
        publish_choices(&app);
    });
}

fn publish_choices(app: &AppHandle) {
    publish_status(app);
    crate::commands::ai_models::show_status(app);
}

/// What `settings` still has to copy to the app's own server, whose status is
/// `own` (`None` while another computer's models are in use), as
/// `PUT /v1/settings` takes it; `None` when nothing.
///
/// One-time migration: the Dictation languages moved from the app's settings
/// to ServeMate's page. Languages other than the default are copied once,
/// and only onto the server's untouched default, so they never replace a
/// choice made on the page. Then the default is put back in settings. An
/// empty list was the app's Auto-detect.
fn choices_to_copy(
    settings: &crate::settings::AppSettings,
    own: Option<&AiModelsStatus>,
) -> Option<serde_json::Value> {
    let mut choices = serde_json::Map::new();
    if !settings.server_has_choices {
        if let serde_json::Value::Object(earlier) = earlier_choices(settings) {
            choices.extend(earlier);
        }
    }
    use crate::settings::CloudSpeech;
    if let Some(route @ (CloudSpeech::Codex | CloudSpeech::Antigravity)) = settings.cloud_speech {
        if own
            .and_then(|status| status.cloud.as_ref())
            .is_some_and(|cloud| cloud.speech.is_none())
        {
            choices.insert(
                "cloud".into(),
                serde_json::json!({"migrate_speech":route.id()}),
            );
        }
    }
    let untouched =
        own.is_some_and(|own| own.dictation_languages == ["en"] && !own.auto_detect_language);
    let languages = &settings.dictation_languages;
    if untouched && *languages != default_dictation_languages() {
        if !languages.is_empty() {
            choices.insert("dictation_languages".into(), serde_json::json!(languages));
        }
        choices.insert("auto_detect_language".into(), languages.is_empty().into());
    }
    (!choices.is_empty()).then_some(serde_json::Value::Object(choices))
}

/// The choices in `settings`, as `PUT /v1/settings` takes them. S1-ASR-Cleanup
/// is no longer offered: whoever chose it gets S1-mini.
fn earlier_choices(settings: &crate::settings::AppSettings) -> serde_json::Value {
    use crate::cleanup::CleanupModel;
    let cleanup_model = match settings.cleanup_model {
        CleanupModel::S1AsrCleanup => CleanupModel::S1Mini,
        model => model,
    };
    serde_json::json!({
        "cleanup_provider": "local",
        "cleanup_model": cleanup_model,
        "writing_style": settings.cleanup_style,
    })
}

/// What Retry does next. Preparing cannot download a missing model, so it would
/// only fail again; the setup assistant downloads whichever models are missing.
#[derive(Debug, PartialEq, Eq)]
enum Retry {
    Prepare,
    /// Setup was never finished, so it still needs its permission steps.
    StartSetup,
    /// A returning user has already been through the earlier steps, which
    /// have no skip.
    OpenSetupDownload,
    /// Opening setup again would restart a run that may be mid-download.
    RaiseSetup,
}

impl Retry {
    fn next(models_installed: bool, setup_active: bool, onboarded: bool) -> Self {
        match (models_installed, setup_active, onboarded) {
            (true, _, _) => Self::Prepare,
            (false, true, _) => Self::RaiseSetup,
            (false, false, false) => Self::StartSetup,
            (false, false, true) => Self::OpenSetupDownload,
        }
    }
}

pub fn retry(app: &AppHandle) {
    use crate::window_presentation::{
        raise_current, setup, setup_at, setup_is_active, SETUP_DOWNLOAD_STEP,
    };
    let onboarded = get_settings(app).onboarding_completed;
    // A server that does not answer has nothing to download.
    let models_installed = app
        .state::<Arc<ServerLink>>()
        .status()
        .is_none_or(|server| !status_is_settled(app, &server) || has_speech(&server));
    match Retry::next(models_installed, setup_is_active(app), onboarded) {
        Retry::Prepare => return prepare(app),
        Retry::StartSetup => setup(app),
        Retry::OpenSetupDownload => setup_at(app, SETUP_DOWNLOAD_STEP),
        Retry::RaiseSetup => raise_current(app),
    }
    // Setup takes over from the modal. Retry on the home screen shows no modal,
    // and must not cancel a recording.
    if crate::overlay::model_readiness_overlay_visible() {
        crate::utils::cancel_current_operation(app);
    }
}

/// Tells the windows when the readiness is another than they last heard.
fn publish_status(app: &AppHandle) {
    let readiness = app.state::<Arc<ModelReadiness>>();
    let status = readiness.status(app);
    if readiness.state().published.replace(status) == Some(status) {
        return;
    }
    let _ = app.emit("model-readiness-changed", ());
    crate::overlay::refresh_model_readiness_overlay(app);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server_status::tests::speech_model;

    fn server(speech: Option<&str>, installed: &[&str]) -> AiModelsStatus {
        let mut status =
            crate::server_status::tests::status(serde_json::json!({ "speech": speech }));
        for id in installed {
            match status.models.iter_mut().find(|model| model.id == *id) {
                Some(model) => model.installed = true,
                None => status.models.push(
                    serde_json::from_value(serde_json::json!({
                        "id": id, "name": id, "kind": "speech", "badge": "", "bytes": 1,
                        "installed": true,
                    }))
                    .unwrap(),
                ),
            }
        }
        status
    }

    #[test]
    fn only_the_pause_that_lasts_restarts_the_server() {
        let mut state = PreparationState::default();
        state.let_go();
        let first = state.stretch;
        assert!(state.rests_since(first));
        // Resumed and paused again: the first pause's wait counts for nothing.
        state.let_go();
        assert!(!state.rests_since(first));
        let second = state.stretch;
        state.loading = Some(SpeechModel::default());
        assert!(!state.rests_since(second));
        state.loading = None;
        assert!(state.rests_since(second));
        // The server ended by itself, so nothing is left to give back.
        state.forget_server();
        assert!(!state.rests_since(second));
    }

    #[test]
    fn cloud_readiness_needs_a_ready_connection() {
        let mut offered = crate::server_status::tests::status(serde_json::json!({
            "cloud": {"speech":"openai_api"},
            "text": [{"id":"openai_api","kind":"chat","name":"ChatGPT","ready":true}]
        }));
        assert!(cloud_speech_ready(&offered));
        assert!(has_speech(&offered));
        offered.text[0].ready = false;
        assert!(!has_speech(&offered));
        offered.text[0].ready = true;
        // A paired computer's API too.
        offered.linked = true;
        assert!(cloud_speech_ready(&offered));
        // Setup has no speech model to download there.
        assert!(has_speech(&offered));
        offered.cloud.as_mut().unwrap().speech = Some("codex".into());
        assert!(!has_speech(&offered));
        offered.cloud.as_mut().unwrap().speech = Some("openai_api".into());
        offered.text[0].ready = false;
        assert!(!cloud_speech_ready(&offered));
    }

    #[test]
    fn retry_goes_to_setup_while_a_model_is_missing() {
        for setup_active in [false, true] {
            for onboarded in [false, true] {
                assert_eq!(Retry::next(true, setup_active, onboarded), Retry::Prepare);
            }
        }
        assert_eq!(Retry::next(false, false, false), Retry::StartSetup);
        assert_eq!(Retry::next(false, false, true), Retry::OpenSetupDownload);
        assert_eq!(Retry::next(false, true, false), Retry::RaiseSetup);
        assert_eq!(Retry::next(false, true, true), Retry::RaiseSetup);
    }

    #[test]
    fn a_dictation_is_ready_once_the_server_has_loaded_the_model_in_use() {
        use DictationReadiness::*;
        let pro = speech_model("fluid_speech_pro");
        let with_pro = server(Some("fluid_speech_pro"), &["fluid_speech_pro"]);
        let mut state = PreparationState {
            silent_since: Some(Instant::now()),
            migration: Migration::Settled,
            ..Default::default()
        };
        // The server is starting.
        assert_eq!(state.status(None), Preparing);
        // It answers: the model is downloaded but not loaded yet.
        assert_eq!(state.status(Some(&with_pro)), Preparing);
        state.ready = Some(pro);
        assert_eq!(state.status(Some(&with_pro)), Ready);
        // Another model was chosen: that one has to load first.
        let with_qwen = server(Some("qwen3_asr"), &["fluid_speech_pro", "qwen3_asr"]);
        assert_eq!(state.status(Some(&with_qwen)), Preparing);
        // The server died: whatever it starts with has to load again.
        state.forget_server();
        assert_eq!(state.status(None), Preparing);
        assert_eq!(state.status(Some(&with_pro)), Preparing);
    }

    #[test]
    fn a_pause_lets_go_of_the_models_and_of_a_load_that_runs() {
        use DictationReadiness::*;
        let pro = speech_model("fluid_speech_pro");
        let with_pro = server(Some("fluid_speech_pro"), &["fluid_speech_pro"]);
        let mut state = PreparationState {
            migration: Migration::Settled,
            ready: Some(pro.clone()),
            warmed_cleanup: Some(("local".into(), Some("s1_mini".into()))),
            ..Default::default()
        };
        assert_eq!(state.status(Some(&with_pro)), Ready);
        let before = state.stretch;
        state.let_go();
        // A resume loads the model and warms the cleanup again.
        assert_eq!(state.status(Some(&with_pro)), Preparing);
        assert_eq!(state.warmed_cleanup, None);
        // A load that began before the pause does not count when it ends.
        assert_ne!(state.stretch, before);
    }

    #[test]
    fn a_dictation_fails_when_nothing_can_load() {
        use DictationReadiness::*;
        let mut state = PreparationState::default();
        // The app's own server does not have the user's earlier choices yet.
        assert_eq!(state.status(Some(&server(None, &[]))), Preparing);
        state.migration = Migration::Failed;
        assert_eq!(state.status(Some(&server(None, &[]))), Failed);
        state.migration = Migration::Settled;
        // Nothing chosen, a model this app does not know, or not downloaded.
        assert_eq!(state.status(Some(&server(None, &[]))), Failed);
        assert_eq!(
            state.status(Some(&server(Some("a_newer_model"), &["a_newer_model"]))),
            Failed
        );
        let missing = server(Some("fluid_speech_pro"), &["qwen3_asr"]);
        assert_eq!(state.status(Some(&missing)), Failed);
        // The load failed; while it is tried again it is getting ready.
        let with_pro = server(Some("fluid_speech_pro"), &["fluid_speech_pro"]);
        state.failed = Some(speech_model("fluid_speech_pro"));
        assert_eq!(state.status(Some(&with_pro)), Failed);
        state.loading = Some(speech_model("fluid_speech_pro"));
        assert_eq!(state.status(Some(&with_pro)), Preparing);
        // A server that has not answered for too long.
        let long_ago = Instant::now().checked_sub(SERVER_START_LIMIT);
        state.silent_since = long_ago;
        assert_eq!(state.status(None), Failed);
    }

    #[test]
    fn only_a_failure_keeps_a_recording_from_starting() {
        use DictationReadiness::*;
        assert!(Ready.can_record());
        assert!(Preparing.can_record());
        assert!(!Failed.can_record());
    }

    #[tokio::test]
    async fn a_dictation_waits_while_the_model_gets_ready() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        // Ready after a few looks.
        let looks = AtomicUsize::new(0);
        let status = || match looks.fetch_add(1, Ordering::SeqCst) {
            0..=2 => DictationReadiness::Preparing,
            _ => DictationReadiness::Ready,
        };
        let limit = Duration::from_secs(60);
        assert_eq!(wait_until_settled(status, || false, limit).await, Ok(()));
        assert_eq!(looks.load(Ordering::SeqCst), 4);
        // The load fails meanwhile: the dictation ends, and keeps its audio.
        let looks = AtomicUsize::new(0);
        let status = || match looks.fetch_add(1, Ordering::SeqCst) {
            0 => DictationReadiness::Preparing,
            _ => DictationReadiness::Failed,
        };
        assert_eq!(
            wait_until_settled(status, || false, limit).await,
            Err(ModelsWait::Failed)
        );
        // A cancel ends the wait at once.
        assert_eq!(
            wait_until_settled(|| DictationReadiness::Preparing, || true, limit).await,
            Err(ModelsWait::Cancelled)
        );
        // A model that never gets ready, or settings that never reach the
        // server, end the wait in time.
        assert_eq!(
            wait_until_settled(
                || DictationReadiness::Preparing,
                || false,
                Duration::from_millis(120)
            )
            .await,
            Err(ModelsWait::Failed)
        );
    }

    #[test]
    fn a_dictation_waits_only_for_its_own_model() {
        use DictationReadiness::*;
        let pro = speech_model("fluid_speech_pro");
        let qwen = speech_model("qwen3_asr");
        let with_pro = server(Some("fluid_speech_pro"), &["fluid_speech_pro", "qwen3_asr"]);
        let with_qwen = server(Some("qwen3_asr"), &["fluid_speech_pro", "qwen3_asr"]);
        let mut state = PreparationState {
            migration: Migration::Settled,
            ready: Some(pro.clone()),
            ..Default::default()
        };
        // Started with Pro, which is loaded.
        assert_eq!(state.status_for(Some(&with_pro), Some(&pro)), Ready);
        // Qwen was chosen during the dictation: it keeps Pro, and does not
        // wait for Qwen's load.
        state.loading = Some(qwen.clone());
        assert_eq!(state.status_for(Some(&with_qwen), None), Preparing);
        assert_eq!(state.status_for(Some(&with_qwen), Some(&pro)), Ready);
        // Started while Qwen loaded, then Pro was chosen back: it still waits
        // for Qwen's load, and fails with it.
        assert_eq!(state.status_for(Some(&with_pro), Some(&qwen)), Preparing);
        state.loading = None;
        state.failed = Some(qwen.clone());
        assert_eq!(state.status_for(Some(&with_pro), Some(&qwen)), Failed);
        // A server that does not answer: its model is not known.
        state.silent_since = Some(Instant::now());
        assert_eq!(state.status_for(None, Some(&pro)), Preparing);
    }

    #[test]
    fn earlier_choices_go_to_the_server_under_its_names() {
        let mut settings = crate::settings::AppSettings::default();
        settings.cleanup_model = crate::cleanup::CleanupModel::S1AsrCleanup;
        settings.cleanup_style = crate::cleanup::CleanupStyle::Casual;
        assert_eq!(
            earlier_choices(&settings),
            serde_json::json!({
                "cleanup_provider": "local",
                // S1-ASR-Cleanup is gone.
                "cleanup_model": "s1_mini",
                "writing_style": "casual",
            })
        );
        // A new install gets MiniDictate 01; a chosen S1-mini stays.
        let fresh = crate::settings::AppSettings::default();
        assert_eq!(earlier_choices(&fresh)["cleanup_model"], "minidictate_01");
        settings.cleanup_model = crate::cleanup::CleanupModel::S1Mini;
        assert_eq!(earlier_choices(&settings)["cleanup_model"], "s1_mini");
    }

    #[test]
    fn copy_subscription_speech_only_onto_an_unset_server() {
        let mut settings = crate::settings::AppSettings {
            server_has_choices: true,
            cloud_speech: Some(crate::settings::CloudSpeech::Codex),
            ..Default::default()
        };
        let mut own = server(None, &[]);
        own.cloud = Some(Default::default());
        assert_eq!(
            choices_to_copy(&settings, Some(&own)),
            Some(serde_json::json!({"cloud":{"migrate_speech":"codex"}}))
        );
        assert_eq!(choices_to_copy(&settings, None), None);
        own.cloud.as_mut().unwrap().speech = Some("local".into());
        assert_eq!(choices_to_copy(&settings, Some(&own)), None);
        own.cloud = Some(Default::default());
        settings.cloud_speech = Some(crate::settings::CloudSpeech::OpenaiApi);
        assert_eq!(choices_to_copy(&settings, Some(&own)), None);
    }

    #[test]
    fn a_paired_start_leaves_local_choices_pending_and_failed_copies_can_retry() {
        let mut migration = Migration::default();
        assert!(migration.begin(false));
        assert!(!migration.begin(true));
        migration.finish(false, true);
        assert!(!migration.begin(false));
        assert!(migration.begin(true));
        migration.finish(true, false);
        assert_eq!(migration, Migration::Failed);
        assert!(migration.begin(true));
        migration.finish(true, true);
        assert_eq!(migration, Migration::Settled);
        assert!(!migration.begin(true));
    }

    #[test]
    fn retry_publishes_an_already_applied_language_without_another_server_event() {
        let readiness = ModelReadiness::default();
        let settings = crate::settings::AppSettings {
            server_has_choices: true,
            dictation_languages: vec![crate::asr::DictationLanguage::Fr],
            ..Default::default()
        };
        let mut own = server(Some("fluid_speech_pro"), &["fluid_speech_pro"]);
        readiness.state().ready = Some(speech_model("fluid_speech_pro"));
        assert!(readiness.state().migration.begin(true));
        let request =
            readiness.remaining_choices(&settings, Some(&own), || panic!("still copying"));
        assert_eq!(
            request.unwrap()["dictation_languages"],
            serde_json::json!(["fr"])
        );

        // The stream reflected the write while the request was in flight,
        // but its HTTP reply was lost. This status is the last one we get.
        own.dictation_languages = vec!["fr".into()];
        readiness.state().migration.finish(true, false);
        assert_eq!(
            readiness.state().status(Some(&own)),
            DictationReadiness::Failed
        );
        assert!(readiness.state().migration.begin(true));
        let mut shown = None;
        let request = readiness.remaining_choices(&settings, Some(&own), || {
            shown = Some((
                readiness.state().status(Some(&own)),
                own.dictation_languages.clone(),
            ));
        });
        assert!(request.is_none());
        assert_eq!(shown, Some((DictationReadiness::Ready, vec!["fr".into()])));
    }

    #[test]
    fn the_languages_picked_in_the_app_are_copied_once() {
        use crate::asr::DictationLanguage::*;
        let untouched = server(None, &[]);
        let own = Some(&untouched);
        let mut settings = crate::settings::AppSettings {
            server_has_choices: true,
            ..Default::default()
        };
        // English, the default, is the server's own: nothing to copy.
        assert_eq!(choices_to_copy(&settings, own), None);
        settings.dictation_languages = vec![Fr, En];
        assert_eq!(
            choices_to_copy(&settings, own),
            Some(serde_json::json!({
                "dictation_languages": ["fr", "en"],
                "auto_detect_language": false,
            }))
        );
        // No language was the app's Auto-detect: the server keeps its picks.
        settings.dictation_languages = Vec::new();
        assert_eq!(
            choices_to_copy(&settings, own),
            Some(serde_json::json!({ "auto_detect_language": true }))
        );
        // They go with the other choices on a first copy.
        settings.server_has_choices = false;
        let first = choices_to_copy(&settings, own).unwrap();
        assert_eq!(first["cleanup_provider"], "local");
        assert_eq!(first["auto_detect_language"], true);
    }

    #[test]
    fn the_languages_never_replace_a_choice_made_on_the_page() {
        use crate::asr::DictationLanguage::*;
        let settings = crate::settings::AppSettings {
            server_has_choices: true,
            dictation_languages: vec![Fr],
            ..Default::default()
        };
        // Picked on the page, or copied before with the reply lost.
        for picked in [
            serde_json::json!({ "dictation_languages": ["fr"] }),
            serde_json::json!({ "auto_detect_language": true }),
        ] {
            let own = crate::server_status::tests::status(picked);
            assert_eq!(choices_to_copy(&settings, Some(&own)), None);
        }
        // Another computer's models are in use: the own server's is unknown.
        assert_eq!(choices_to_copy(&settings, None), None);
    }
}
