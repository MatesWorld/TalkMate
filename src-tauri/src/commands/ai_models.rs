//! The windows' bridge to the ServeMate that runs the app's models:
//! what the AI Models screen, the Setup Assistant and the setup modal show
//! and do.
//!
//! The app follows one server (`talkmate_server::ServerLink`), which keeps
//! that server's latest status in memory. The bridge passes each new status
//! to the windows as an [`AiModelsStatus`] event, so a window asks
//! [`get_ai_models`] once and is told the rest. The other commands pass a
//! change on to the same server, and its status brings back what came of it.
//!
//! The link decides which server that is. When this computer pairs with
//! another one ([`connect_to_computer`]), everything here follows at once.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use reqwest::Method;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use specta::Type;
use tauri::{AppHandle, Manager};
use tauri_specta::Event;

use crate::bundled_server::BundledServer;
use crate::paired_computer::{Found, Pairing};
use crate::server_pin::{Fingerprint, KeyPin};
use crate::server_status::AiModelsStatus;
use crate::settings::CloudSpeech;
use crate::talkmate_server::{Planned, ServerLink};

/// How long one change may take. A provider check runs a program.
const COMMAND_TIMEOUT: Duration = Duration::from_secs(30);

/// The settings a window may change. An absent field stays as it is, and an
/// empty one goes back to nothing chosen.
#[derive(Debug, Clone, Default, Serialize, Deserialize, Type)]
pub struct AiModelsSettingsChange {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub antigravity_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claude_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chatgpt_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub antigravity_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claude_fast: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud: Option<CloudChange>,

    /// The speech model in use.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speech_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dictation_languages: Option<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_detect_language: Option<bool>,
    /// The text provider that cleans up: `local` for a model on the computer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cleanup_provider: Option<String>,
    /// The cleanup provider's model; sent with `cleanup_provider`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cleanup_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub writing_style: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chatgpt_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claude_model: Option<String>,
    /// Newer models the user was asked to download and answered, either
    /// way: they are not asked about again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answered_new_models: Option<Vec<String>>,
}

/// A new Pairing Code, as this computer shows it.
#[derive(Debug, Clone, Serialize, Deserialize, Type)]
pub struct PairingCode {
    /// Six digits, for a person to type on another computer.
    pub code: String,
    /// The same code with how to reach this computer, for a phone to read
    /// from a QR code.
    pub link: String,
    /// Seconds until the code stops working.
    pub expires_in: u32,
}

/// A computer on the same network whose models this one can use.
#[derive(Debug, Clone, Serialize, Type)]
pub struct FoundComputer {
    /// What [`connect_to_computer`] takes.
    pub id: String,
    pub name: String,
    pub system: String,
}

/// Why a command failed. `problem` is the server's own word for it
/// (`wrong_code`, `unknown_model`, …) or one of the bridge's: `starting` (the
/// models do not answer yet), `unreachable`, `failed`, and `not_available` (a
/// command this version does not have yet).
#[derive(Debug, Clone, Serialize, Type)]
pub struct AiModelsError {
    pub problem: String,
    pub message: String,
}

impl AiModelsError {
    fn new(problem: &str, message: impl std::fmt::Display) -> Self {
        Self {
            problem: problem.into(),
            message: message.to_string(),
        }
    }
}

/// The status the windows may show now: the link's, once it is settled
/// (`model_readiness::status_is_settled`).
fn shown_status(app: &AppHandle) -> Option<AiModelsStatus> {
    app.state::<Arc<ServerLink>>()
        .status()
        .filter(|status| crate::model_readiness::status_is_settled(app, status))
}

/// Tells the windows the status of the server in use, as the link has it
/// now. The link calls this whenever the status changes.
pub fn show_status(app: &AppHandle) {
    let Some(status) = shown_status(app) else {
        return;
    };
    if let Err(error) = status.emit(app) {
        log::error!("The AI models' status did not reach the windows: {error}");
    }
}

/// Sends one change to the server in use and returns its reply's body.
async fn send(
    link: &ServerLink,
    method: Method,
    path: &[&str],
    body: Option<serde_json::Value>,
) -> Result<Vec<u8>, AiModelsError> {
    let request = link
        .request(method, path)
        .ok_or_else(|| AiModelsError::new("starting", "the AI models do not answer yet"))?;
    finish(request, body).await
}

/// Sends a request made for a server and returns its reply's body.
async fn finish(
    request: reqwest::RequestBuilder,
    body: Option<serde_json::Value>,
) -> Result<Vec<u8>, AiModelsError> {
    let mut request = request.timeout(COMMAND_TIMEOUT);
    if let Some(body) = body {
        request = request.json(&body);
    }
    let response = request
        .send()
        .await
        .map_err(|error| AiModelsError::new("unreachable", error))?;
    let succeeded = response.status().is_success();
    let body = response
        .bytes()
        .await
        .map_err(|error| AiModelsError::new("unreachable", error))?;
    if succeeded {
        return Ok(body.to_vec());
    }
    #[derive(Deserialize)]
    struct Failure {
        error: FailureDetail,
    }
    #[derive(Deserialize)]
    struct FailureDetail {
        problem: String,
        message: String,
    }
    Err(match serde_json::from_slice::<Failure>(&body) {
        Ok(failure) => AiModelsError::new(&failure.error.problem, failure.error.message),
        Err(_) => AiModelsError::new("failed", "the AI models could not do that"),
    })
}

/// Sends one change whose reply is not needed: the status brings what comes
/// of it.
async fn pass_on(
    link: &ServerLink,
    method: Method,
    path: &[&str],
    body: Option<serde_json::Value>,
) -> Result<(), AiModelsError> {
    send(link, method, path, body).await.map(|_| ())
}

/// Sends one change and reads its reply.
async fn ask<T: DeserializeOwned>(
    link: &ServerLink,
    method: Method,
    path: &[&str],
) -> Result<T, AiModelsError> {
    let body = send(link, method, path, None).await?;
    serde_json::from_slice(&body).map_err(|error| AiModelsError::new("failed", error))
}

type Link<'a> = tauri::State<'a, Arc<ServerLink>>;

#[derive(Deserialize, Type)]
#[serde(rename_all = "snake_case")]
pub enum CodexAction {
    Check,
    SignIn,
    SignOut,
}

#[derive(Serialize, Deserialize, Type, PartialEq)]
#[serde(rename_all = "snake_case")]
pub enum CodexStatus {
    NotInstalled,
    NotSignedIn,
    Unavailable,
    Ready,
}

#[tauri::command]
#[specta::specta]
pub async fn codex_account(
    link: Link<'_>,
    action: CodexAction,
) -> Result<CodexStatus, AiModelsError> {
    let method = match action {
        CodexAction::Check => Method::GET,
        CodexAction::SignIn => Method::POST,
        CodexAction::SignOut => Method::DELETE,
    };
    // Never sign in, or sign out, on a paired computer.
    let response = link
        .request_of(false, method, &["v1", "codex", "account"])
        .ok_or_else(|| AiModelsError::new("starting", "ServeMate is starting"))?
        .timeout(Duration::from_secs(200))
        .send()
        .await
        .map_err(|_| AiModelsError::new("unreachable", "ServeMate did not answer"))?;
    response
        .error_for_status()
        .map_err(|_| AiModelsError::new("failed", "Codex could not complete sign-in"))?
        .json()
        .await
        .map_err(|_| AiModelsError::new("failed", "Unexpected Codex status"))
}

#[tauri::command]
#[specta::specta]
pub async fn change_cloud_speech(
    app: AppHandle,
    link: Link<'_>,
    provider: Option<CloudSpeech>,
) -> Result<(), AiModelsError> {
    if matches!(link.plan(), Planned::Own) && link.status().is_some_and(|s| s.cloud.is_some()) {
        let route = provider.map_or("local", CloudSpeech::id);
        let request = link
            .request_of(false, Method::PUT, &["v1", "settings"])
            .ok_or_else(|| AiModelsError::new("starting", "ServeMate is starting"))?;
        finish(request, Some(serde_json::json!({"cloud":{"speech":route}}))).await?;
    } else if let Some(choice) = provider {
        let ready = match choice {
            CloudSpeech::GeminiApi | CloudSpeech::OpenaiApi => false,
            CloudSpeech::Codex => {
                codex_account(link, CodexAction::Check).await? == CodexStatus::Ready
            }
            CloudSpeech::Antigravity if matches!(link.plan(), Planned::Own) => {
                // The status stream may still show the account before sign-in.
                let request = link
                    .request_of(false, Method::GET, &["v1", "status"])
                    .ok_or_else(|| AiModelsError::new("starting", "ServeMate is starting"))?;
                let status: AiModelsStatus = serde_json::from_slice(&finish(request, None).await?)
                    .map_err(|error| AiModelsError::new("failed", error))?;
                status.text.iter().any(|plan| {
                    plan.id == choice.id() && plan.ready && plan.dictation_model.is_some()
                })
            }
            CloudSpeech::Antigravity => false,
        };
        if !ready {
            return Err(AiModelsError::new(
                "not_available",
                "Speech provider is not ready",
            ));
        }
    }
    let mut settings = crate::settings::get_settings(&app);
    // Keep only the legacy subscription choice here. Paid routes and their
    // options belong together on the local server, never on a paired device.
    settings.cloud_speech =
        provider.filter(|p| matches!(p, CloudSpeech::Codex | CloudSpeech::Antigravity));
    crate::settings::write_settings(&app, settings);
    Ok(())
}

/// The latest status, at once: nothing is asked of the server. `None` while
/// the server does not answer, as when the app has just started.
#[tauri::command]
#[specta::specta]
pub fn get_ai_models(app: AppHandle) -> Option<AiModelsStatus> {
    shown_status(&app)
}

/// The paired computer's name while it does not answer, so this one does the
/// work.
#[tauri::command]
#[specta::specta]
pub fn get_unavailable_computer(link: Link<'_>) -> Option<String> {
    let (pairing, connection) = link.paired()?;
    connection.is_none().then_some(pairing.computer)
}

/// Changes what is in use: the speech model, what cleans up, its model, the
/// writing style.
#[tauri::command]
#[specta::specta]
pub async fn change_ai_models_settings(
    link: Link<'_>,
    change: AiModelsSettingsChange,
) -> Result<(), AiModelsError> {
    let body = serde_json::to_value(change).map_err(|error| AiModelsError::new("failed", error))?;
    pass_on(&link, Method::PUT, &["v1", "settings"], Some(body)).await
}

/// Starts a model's download. Its progress comes with the status.
#[tauri::command]
#[specta::specta]
pub async fn download_ai_model(link: Link<'_>, id: String) -> Result<(), AiModelsError> {
    pass_on(&link, Method::POST, &["v1", "models", &id], None).await
}

/// Removes a downloaded model, or stops its download, and says whether it
/// did. With `unused`, for a delete that waited for its Undo: a model that
/// is in use by now stays, and the model is only removed from the computer
/// it was shown on, the paired one (`paired`) or this one. The server in use
/// may have changed meanwhile, as when the paired computer stopped answering.
#[tauri::command]
#[specta::specta]
pub async fn remove_ai_model(
    link: Link<'_>,
    id: String,
    unused: bool,
    paired: bool,
) -> Result<bool, AiModelsError> {
    if !unused {
        pass_on(&link, Method::DELETE, &["v1", "models", &id], None).await?;
        return Ok(true);
    }
    #[derive(Deserialize)]
    struct Removal {
        removed: bool,
    }
    let request = link
        .request_of(paired, Method::DELETE, &["v1", "models", &id, "unused"])
        .ok_or_else(|| AiModelsError::new("unreachable", "the computer does not answer"))?;
    let body = finish(request, None).await?;
    let removal: Removal =
        serde_json::from_slice(&body).map_err(|error| AiModelsError::new("failed", error))?;
    Ok(removal.removed)
}

/// Gets a speech model ready ahead of its first use: `id`, or the one in use.
/// On Windows and Linux the first time also tests which device runs it
/// faster, which takes 5 to 30 s. The status shows the model as `preparing`
/// meanwhile.
#[tauri::command]
#[specta::specta]
pub async fn prepare_speech_model(link: Link<'_>, id: Option<String>) -> Result<(), AiModelsError> {
    // Keep the user's selection. Resume prepares the selected model.
    if crate::pause::is_paused() {
        return Ok(());
    }
    let body = serde_json::json!({ "provider": "speech", "model": id });
    pass_on(&link, Method::POST, &["v1", "warm"], Some(body)).await
}

/// Asks the AI plans about themselves again: the user may just have installed
/// Claude Code or Antigravity, or signed in to Claude Code in a terminal,
/// which nothing tells the server.
#[tauri::command]
#[specta::specta]
pub async fn check_ai_plans(link: Link<'_>) -> Result<(), AiModelsError> {
    pass_on(&link, Method::POST, &["v1", "text", "check"], None).await
}

#[derive(Deserialize)]
struct SignInPage {
    url: String,
}

impl SignInPage {
    // Native open_url also accepts local paths and registered app schemes.
    // Only pass it a parsed web address, even when the server is paired.
    fn address(&self) -> Result<reqwest::Url, AiModelsError> {
        reqwest::Url::parse(&self.url)
            .ok()
            .filter(|url| url.scheme() == "https")
            .ok_or_else(|| AiModelsError::new("failed", "Invalid sign-in page"))
    }

    fn open(self) -> Result<String, AiModelsError> {
        let url = self.address()?;
        tauri_plugin_opener::open_url(url.as_str(), None::<&str>)
            .map_err(|error| AiModelsError::new("failed", error))?;
        Ok(url.into())
    }
}

/// Starts a ChatGPT sign-in and opens its page in the browser. The status
/// says when the browser is done.
#[tauri::command]
#[specta::specta]
pub async fn sign_in_chatgpt(link: Link<'_>) -> Result<(), AiModelsError> {
    let page: SignInPage = ask(&link, Method::POST, &["v1", "text", "chatgpt", "sign-in"]).await?;
    page.open().map(|_| ())
}

/// Starts installing an AI plan's program with its maker's official
/// installer. The status shows it installing, then what to do next.
#[tauri::command]
#[specta::specta]
pub async fn install_ai_plan(link: Link<'_>, provider: String) -> Result<(), AiModelsError> {
    pass_on(
        &link,
        Method::POST,
        &["v1", "text", &provider, "install"],
        None,
    )
    .await
}

/// Starts signing in to an AI plan that signs in with a code: Claude Code
/// or Antigravity. Opens the sign-in page in the browser, which shows a code
/// at the end that [`finish_ai_plan_sign_in`] brings back. Returns the page,
/// to open again.
#[tauri::command]
#[specta::specta]
pub async fn sign_in_ai_plan(link: Link<'_>, provider: String) -> Result<String, AiModelsError> {
    let page: SignInPage = ask(&link, Method::POST, &["v1", "text", &provider, "sign-in"]).await?;
    page.open()
}

/// Finishes signing in to an AI plan with the code its sign-in page showed.
#[tauri::command]
#[specta::specta]
pub async fn finish_ai_plan_sign_in(
    link: Link<'_>,
    provider: String,
    code: String,
) -> Result<(), AiModelsError> {
    pass_on(
        &link,
        Method::PUT,
        &["v1", "text", &provider, "sign-in"],
        Some(serde_json::json!({ "code": code })),
    )
    .await
}

#[tauri::command]
#[specta::specta]
pub async fn sign_out_antigravity(link: Link<'_>) -> Result<(), AiModelsError> {
    pass_on(
        &link,
        Method::DELETE,
        &["v1", "text", "antigravity", "sign-in"],
        None,
    )
    .await
}

#[tauri::command]
#[specta::specta]
pub async fn sign_out_claude_code(link: Link<'_>) -> Result<(), AiModelsError> {
    // Never sign out of Claude Code on a paired computer.
    let request = link
        .request_of(
            false,
            Method::DELETE,
            &["v1", "text", "claude_code", "sign-in"],
        )
        .ok_or_else(|| AiModelsError::new("starting", "the AI models do not answer yet"))?;
    finish(request, None).await.map(|_| ())
}

/// Opens the settings page of this computer's own models in the browser:
/// what the app does not show, such as a plan's model and the cleanup
/// instructions. The page opens on this computer only, where it needs no
/// key: its plain address is enough.
#[tauri::command]
#[specta::specta]
pub fn open_ai_models_page(own: tauri::State<'_, Arc<BundledServer>>) -> Result<(), AiModelsError> {
    let connection = own
        .connection()
        .ok_or_else(|| AiModelsError::new("starting", "the AI models do not answer yet"))?;
    tauri_plugin_opener::open_url(&connection.address, None::<&str>)
        .map_err(|error| AiModelsError::new("failed", error))
}

#[tauri::command]
#[specta::specta]
pub async fn sign_out_chatgpt(link: Link<'_>) -> Result<(), AiModelsError> {
    pass_on(
        &link,
        Method::DELETE,
        &["v1", "text", "chatgpt", "sign-in"],
        None,
    )
    .await
}

/// Makes a Pairing Code that adds one device. A new code replaces the one
/// before.
#[tauri::command]
#[specta::specta]
pub async fn create_pairing_code(link: Link<'_>) -> Result<PairingCode, AiModelsError> {
    ask(&link, Method::POST, &["v1", "pairing-code"]).await
}

#[tauri::command]
#[specta::specta]
pub async fn cancel_pairing_code(link: Link<'_>) -> Result<(), AiModelsError> {
    pass_on(&link, Method::DELETE, &["v1", "pairing-code"], None).await
}

/// Disconnects another device: its Device Key stops working at once.
#[tauri::command]
#[specta::specta]
pub async fn disconnect_device(link: Link<'_>, id: String) -> Result<(), AiModelsError> {
    pass_on(&link, Method::DELETE, &["v1", "devices", &id], None).await
}

/// The computers [`find_computers`] found last, with how to reach them.
#[derive(Default)]
pub struct FoundComputers(Mutex<Vec<Found>>);

/// How long the network is searched for computers.
const SEARCH: Duration = Duration::from_secs(3);
/// How long a computer has to answer a pairing, at each of its addresses.
const PAIRING_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a computer has to answer that this one leaves it.
const LEAVING_TIMEOUT: Duration = Duration::from_secs(2);

/// The computers on the same network whose models this one can use: those
/// that show a Pairing Code now, or already share with a device. This
/// computer's own server is not among them.
#[tauri::command]
#[specta::specta]
pub async fn find_computers(
    own: tauri::State<'_, Arc<BundledServer>>,
    found: tauri::State<'_, FoundComputers>,
) -> Result<Vec<FoundComputer>, AiModelsError> {
    let own_id = own.id();
    let computers = tauri::async_runtime::spawn_blocking(move || {
        crate::paired_computer::browse(SEARCH, own_id.as_deref())
    })
    .await
    .map_err(|error| AiModelsError::new("failed", error))?;
    let shown = computers
        .iter()
        .map(|computer| FoundComputer {
            id: computer.id.clone(),
            name: computer.name.clone(),
            system: computer.system.clone(),
        })
        .collect();
    *found.0.lock().unwrap_or_else(|e| e.into_inner()) = computers;
    Ok(shown)
}

/// Pairs this computer with another one, found by [`find_computers`], with
/// the six digits that computer shows. This computer uses that computer's
/// models from then on: the AI Models screen shows them and dictation runs
/// there.
///
/// The search on the network is only a hint: anyone can answer it. The code
/// is never sent; a SPAKE2 exchange proves it, and both sides confirm the
/// server key each saw (see `paired_computer.rs`). A wrong code, or someone
/// between, cancels the other computer's code and adds nothing.
#[tauri::command]
#[specta::specta]
pub async fn connect_to_computer(
    link: Link<'_>,
    found: tauri::State<'_, FoundComputers>,
    computer: String,
    code: String,
) -> Result<(), AiModelsError> {
    let Some(computer) = found
        .0
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|found| found.id == computer)
        .cloned()
    else {
        return Err(AiModelsError::new(
            "unreachable",
            "that computer is no longer on the network",
        ));
    };
    let code: String = code.chars().filter(|c| !c.is_whitespace()).collect();
    for host in &computer.hosts {
        let address = crate::paired_computer::address_at(host, computer.port);
        // A client of its own for each address: it learns the key the first
        // handshake shows, and every later connection must show the same.
        let pin = KeyPin::new(None);
        let client = pin
            .client()
            .map_err(|error| AiModelsError::new("failed", error))?;
        let Some(added) = exchange(&client, &pin, &address, &code).await? else {
            log::debug!("{} did not answer at {host}", computer.name);
            continue;
        };
        let pairing = Pairing {
            server: added.server,
            fingerprint: added.fingerprint,
            device: added.id,
            computer: added.computer,
            port: computer.port,
            hosts: computer.hosts.clone(),
        };
        let device = pairing.device.clone();
        if let Err(error) = link.link(pairing, added.key.clone(), host.clone()) {
            // The other computer added a device that this one cannot keep:
            // it would list it, and stay running for it, for nothing.
            log::warn!("The pairing could not be kept here, so it is undone: {error:#}");
            let undone = crate::paired_computer::notify_removal(
                client
                    .delete(format!("{address}/v1/devices/{device}"))
                    .bearer_auth(&added.key)
                    .timeout(LEAVING_TIMEOUT),
            )
            .await;
            if let Err(error) = undone {
                log::warn!("{} still lists this computer: {error}", computer.name);
            }
            return Err(AiModelsError::new("failed", error));
        }
        log::info!("This computer uses the models of {}", computer.name);
        return Ok(());
    }
    Err(AiModelsError::new(
        "unreachable",
        "that computer did not answer",
    ))
}

/// What a computer's server gave this one in a pairing exchange.
struct Exchanged {
    id: String,
    key: String,
    server: String,
    computer: String,
    /// The key its TLS handshakes showed, which both sides confirmed.
    fingerprint: Fingerprint,
}

/// The pairing exchange with the server at `address`, through `client`,
/// whose connections all showed the key `pin` learnt. `None` when nothing
/// answered there. A refusal, such as a wrong code, is the same at every
/// address, so it is an error.
async fn exchange(
    client: &reqwest::Client,
    pin: &KeyPin,
    address: &str,
    code: &str,
) -> Result<Option<Exchanged>, AiModelsError> {
    use base64::Engine;
    use spake2::{Ed25519Group, Identity, Password, Spake2};

    use crate::paired_computer::{
        confirmation, confirmation_matches, CLIENT_CONFIRMS, CLIENT_SIDE, SERVER_CONFIRMS,
        SERVER_SIDE,
    };

    #[derive(Deserialize)]
    struct Started {
        session: String,
        spake: String,
    }
    #[derive(Deserialize)]
    struct Finished {
        id: String,
        key: String,
        server: String,
        computer: String,
        confirm: String,
    }
    let base64 = base64::engine::general_purpose::STANDARD;
    let unreadable = |error: &dyn std::fmt::Display| AiModelsError::new("failed", error);
    let (side, message) = Spake2::<Ed25519Group>::start_a(
        &Password::new(code.as_bytes()),
        &Identity::new(CLIENT_SIDE),
        &Identity::new(SERVER_SIDE),
    );
    let started = client
        .post(format!("{address}/v1/pairing/start"))
        .timeout(PAIRING_TIMEOUT)
        .json(&serde_json::json!({ "spake": base64.encode(&message) }))
        .send()
        .await;
    let started = match started {
        Ok(response) if response.status().is_success() => response,
        Ok(response) => return Err(failure(response).await),
        Err(error) => {
            log::debug!("No pairing exchange at {address}: {error}");
            return Ok(None);
        }
    };
    let started: Started = started.json().await.map_err(|e| unreadable(&e))?;
    let Some(seen) = pin.fingerprint() else {
        return Err(AiModelsError::new("failed", "the computer showed no key"));
    };
    let reply = base64.decode(&started.spake).map_err(|e| unreadable(&e))?;
    let key = side.finish(&reply).map_err(|e| unreadable(&e))?;
    let finished = client
        .post(format!("{address}/v1/pairing/finish"))
        .timeout(PAIRING_TIMEOUT)
        .json(&serde_json::json!({
            "session": started.session,
            "confirm": base64.encode(confirmation(&key, CLIENT_CONFIRMS, &seen)),
            "name": crate::paired_computer::this_computer(),
            "kind": "computer",
            "system": crate::paired_computer::this_system(),
        }))
        .send()
        .await
        .map_err(|error| AiModelsError::new("unreachable", error))?;
    if !finished.status().is_success() {
        return Err(failure(finished).await);
    }
    let finished: Finished = finished.json().await.map_err(|e| unreadable(&e))?;
    let confirm = base64
        .decode(&finished.confirm)
        .map_err(|e| unreadable(&e))?;
    // The server proves it knew the code and has the key this computer saw.
    if !confirmation_matches(&key, SERVER_CONFIRMS, &seen, &confirm) {
        return Err(AiModelsError::new(
            "failed",
            "that computer could not prove who it is",
        ));
    }
    Ok(Some(Exchanged {
        id: finished.id,
        key: finished.key,
        server: finished.server,
        computer: finished.computer,
        fingerprint: seen,
    }))
}

/// Goes back to this computer's own models. The other computer is told, so
/// that it lists this one no more; one that does not answer forgets it when
/// its owner disconnects it there.
#[tauri::command]
#[specta::specta]
pub async fn disconnect_from_computer(link: Link<'_>) -> Result<(), AiModelsError> {
    let Some((pairing, connection)) = link.paired() else {
        return Ok(());
    };
    // Forgotten first, so the other computer's goodbye is not taken for its
    // own doing.
    link.unlink()
        .map_err(|error| AiModelsError::new("failed", error))?;
    if let Some(connection) = connection {
        // To the paired key only, as every request there.
        let left = crate::paired_computer::notify_removal(
            link.request_at(
                Method::DELETE,
                &connection,
                &["v1", "devices", &pairing.device],
            )
            .timeout(LEAVING_TIMEOUT),
        )
        .await;
        if let Err(error) = left {
            log::warn!(
                "{} was not told this computer leaves: {error}",
                pairing.computer
            );
        }
    }
    Ok(())
}

/// The server's `{"error": {"problem", "message"}}`, as the windows name it.
async fn failure(response: reqwest::Response) -> AiModelsError {
    #[derive(Deserialize)]
    struct Failure {
        error: FailureDetail,
    }
    #[derive(Deserialize)]
    struct FailureDetail {
        problem: String,
        message: String,
    }
    match response.json::<Failure>().await {
        Ok(failure) => AiModelsError::new(&failure.error.problem, failure.error.message),
        Err(_) => AiModelsError::new("failed", "the AI models could not do that"),
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, Type)]
pub struct CloudChange {
    /// `local`, sent with `speech_model`: goes back to the computer's own
    /// speech models.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speech: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fast: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub openai_batch: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub openai_realtime: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub gemini_batch: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub smart: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delay: Option<String>,
}

#[tauri::command]
#[specta::specta]
pub async fn save_api_key(
    link: Link<'_>,
    provider: String,
    key: Option<String>,
) -> Result<(), AiModelsError> {
    if !matches!(link.plan(), Planned::Own)
        || !matches!(
            provider.as_str(),
            "openai_api" | "gemini_api" | "claude_api"
        )
    {
        return Err(AiModelsError::new(
            "not_available",
            "Manage keys on this computer",
        ));
    }
    let request = link
        .request_of(false, Method::PUT, &["v1", "api", &provider, "key"])
        .ok_or_else(|| AiModelsError::new("starting", "ServeMate is starting"))?;
    // A new key is checked with its provider before ServeMate keeps it, so a
    // wrong key never replaces a working one. Removing a key needs no check.
    if let Some(key) = &key {
        check_key(&provider, key).await?;
    }
    finish(request, Some(serde_json::json!({"key":key}))).await?;
    Ok(())
}

/// How long checking a new API key with its provider may take.
const KEY_CHECK_TIMEOUT: Duration = Duration::from_secs(10);

/// What a provider answered about an API key.
#[derive(Debug, PartialEq)]
enum KeyCheck {
    /// The provider accepted the key.
    Accepted,
    /// The provider does not know the key, or it no longer works.
    Rejected,
    /// The provider denied access to its model list.
    Restricted,
    /// The provider could not answer now.
    Unanswered,
}

/// The form ServeMate keeps a key in: printable ASCII without spaces.
fn key_format_is_valid(key: &str) -> bool {
    (8..=2048).contains(&key.len()) && key.bytes().all(|b| b.is_ascii_graphic())
}

/// A request that lists the provider's models with `key`. It sends no words
/// of the user and costs nothing. The key goes in a header, never in the
/// address.
fn key_check_request(
    http: &reqwest::Client,
    provider: &str,
    key: &str,
) -> Option<reqwest::RequestBuilder> {
    let request = match provider {
        "openai_api" => http
            .get("https://api.openai.com/v1/models")
            .bearer_auth(key),
        "gemini_api" => http
            .get("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1")
            .header("x-goog-api-key", key),
        "claude_api" => http
            .get("https://api.anthropic.com/v1/models?limit=1")
            .header("x-api-key", key)
            .header("anthropic-version", "2026-10-21"),
        _ => return None,
    };
    Some(request.timeout(KEY_CHECK_TIMEOUT))
}

/// Reads a provider's answer to [`key_check_request`].
fn key_check_outcome(provider: &str, status: reqwest::StatusCode) -> KeyCheck {
    match status.as_u16() {
        200..=299 => KeyCheck::Accepted,
        401 => KeyCheck::Rejected,
        // Gemini answers a key it does not know with 400 `API_KEY_INVALID`.
        400 if provider == "gemini_api" => KeyCheck::Rejected,
        403 => KeyCheck::Restricted,
        _ => KeyCheck::Unanswered,
    }
}

/// Checks a new API key with its provider. The errors never hold the key or
/// the provider's reply.
async fn check_key(provider: &str, key: &str) -> Result<(), AiModelsError> {
    if !key_format_is_valid(key) {
        return Err(AiModelsError::new("key_format", "Enter a valid API key"));
    }
    let http = key_check_client()
        .map_err(|_| AiModelsError::new("failed", "The key could not be checked"))?;
    let request = key_check_request(&http, provider, key)
        .ok_or_else(|| AiModelsError::new("not_available", "Manage keys on this computer"))?;
    ask_provider(provider, request).await
}

fn key_check_client() -> reqwest::Result<reqwest::Client> {
    reqwest::Client::builder()
        .connect_timeout(KEY_CHECK_TIMEOUT)
        .redirect(reqwest::redirect::Policy::none())
        .build()
}

/// Sends a [`key_check_request`] and says what came of it.
async fn ask_provider(
    provider: &str,
    request: reqwest::RequestBuilder,
) -> Result<(), AiModelsError> {
    let status = match request.send().await {
        Ok(response) => response.status(),
        Err(_) => {
            log::warn!("{provider} did not answer the key check");
            return Err(AiModelsError::new(
                "key_unreachable",
                "The provider did not answer",
            ));
        }
    };
    match key_check_outcome(provider, status) {
        KeyCheck::Accepted => Ok(()),
        KeyCheck::Rejected => Err(AiModelsError::new(
            "key_rejected",
            "The provider did not accept this key",
        )),
        KeyCheck::Restricted => Err(AiModelsError::new(
            "key_restricted",
            "The provider denied access to its model list",
        )),
        KeyCheck::Unanswered => {
            log::warn!("{provider} answered the key check with {status}");
            Err(AiModelsError::new(
                "key_unchecked",
                "The provider could not check the key now",
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use reqwest::StatusCode;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    const KEY: &str = "sk-test-synthetic-0000";

    #[test]
    fn sign_in_pages_cannot_open_local_files_or_scripts() {
        let page = |url: &str| SignInPage { url: url.into() }.address();
        assert!(page("https://example.com/authorize?state=test").is_ok());
        for url in [
            "file:///tmp/local",
            "C:\\local.cmd",
            "/tmp/local",
            "javascript:void(0)",
        ] {
            assert!(page(url).is_err());
        }
    }

    #[test]
    fn key_format_matches_servemate() {
        assert!(key_format_is_valid(KEY));
        assert!(!key_format_is_valid("short"));
        assert!(!key_format_is_valid("sk-test with-space"));
        assert!(!key_format_is_valid("sk-test-\u{e9}t\u{e9}-0000"));
        assert!(!key_format_is_valid(&"a".repeat(2049)));
    }

    #[tokio::test]
    async fn a_badly_formed_key_is_refused_before_any_request() {
        let error = check_key("openai_api", "not a key").await.unwrap_err();
        assert_eq!(error.problem, "key_format");
    }

    #[test]
    fn the_key_goes_in_a_header_and_never_in_the_address() {
        let http = reqwest::Client::new();
        for (provider, header, value) in [
            ("openai_api", "authorization", format!("Bearer {KEY}")),
            ("gemini_api", "x-goog-api-key", KEY.to_string()),
            ("claude_api", "x-api-key", KEY.to_string()),
        ] {
            let request = key_check_request(&http, provider, KEY)
                .unwrap()
                .build()
                .unwrap();
            assert_eq!(request.method(), Method::GET, "{provider}");
            assert!(request.url().path().ends_with("/models"), "{provider}");
            assert!(!request.url().as_str().contains(KEY), "{provider}");
            assert_eq!(request.headers()[header], value.as_str(), "{provider}");
            if provider == "claude_api" {
                assert_eq!(request.headers()["anthropic-version"], "2026-10-21");
            }
            assert!(request.body().is_none(), "{provider}");
            assert_eq!(request.timeout(), Some(&KEY_CHECK_TIMEOUT));
        }
        assert!(key_check_request(&http, "chatgpt", KEY).is_none());
    }

    #[test]
    fn answers_are_read_per_provider() {
        let outcome =
            |provider, code| key_check_outcome(provider, StatusCode::from_u16(code).unwrap());
        for provider in ["openai_api", "gemini_api", "claude_api"] {
            assert_eq!(outcome(provider, 200), KeyCheck::Accepted);
            assert_eq!(outcome(provider, 401), KeyCheck::Rejected);
            assert_eq!(outcome(provider, 403), KeyCheck::Restricted);
            for code in [302, 404, 408, 429, 500, 503] {
                assert_eq!(outcome(provider, code), KeyCheck::Unanswered);
            }
        }
        assert_eq!(outcome("gemini_api", 400), KeyCheck::Rejected);
        assert_eq!(outcome("openai_api", 400), KeyCheck::Unanswered);
        assert_eq!(outcome("claude_api", 400), KeyCheck::Unanswered);
    }

    /// A local server that answers one request with `reply`, or never
    /// answers when `reply` is `None`.
    async fn provider(reply: Option<String>) -> String {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = [0; 4096];
            let _ = socket.read(&mut request).await;
            match reply {
                Some(reply) => {
                    let _ = socket.write_all(reply.as_bytes()).await;
                }
                None => tokio::time::sleep(Duration::from_secs(5)).await,
            }
        });
        format!("http://{address}/v1/models")
    }

    async fn ask(reply: Option<String>) -> Result<(), AiModelsError> {
        let url = provider(reply).await;
        let request = key_check_client()
            .unwrap()
            .get(url)
            .header("x-api-key", KEY)
            .timeout(Duration::from_millis(300));
        ask_provider("claude_api", request).await
    }

    /// A paired computer refuses a device's change that says more of `cloud`.
    #[test]
    fn a_local_speech_pick_says_nothing_else() {
        let body = serde_json::json!({
            "speech_model": "fluid_speech_pro", "cloud": {"speech": "local"}
        });
        let change: super::AiModelsSettingsChange = serde_json::from_value(body.clone()).unwrap();
        assert_eq!(serde_json::to_value(change).unwrap(), body);
    }

    #[tokio::test]
    async fn each_answer_becomes_its_own_problem() {
        let reply = |status: &str| {
            format!("HTTP/1.1 {status}\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{{}}")
        };
        assert!(ask(Some(reply("200 OK"))).await.is_ok());
        for (status, problem) in [
            ("401 Unauthorized", "key_rejected"),
            ("403 Forbidden", "key_restricted"),
            ("429 Too Many Requests", "key_unchecked"),
            ("503 Service Unavailable", "key_unchecked"),
        ] {
            let error = ask(Some(reply(status))).await.unwrap_err();
            assert_eq!(error.problem, problem, "{status}");
            assert!(!error.message.contains(KEY));
        }
    }

    #[tokio::test]
    async fn a_redirect_never_gets_the_key() {
        let target = provider(Some("HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n".into())).await;
        let reply =
            format!("HTTP/1.1 302 Found\r\nLocation: {target}\r\ncontent-length: 0\r\n\r\n");
        assert_eq!(ask(Some(reply)).await.unwrap_err().problem, "key_unchecked");
    }

    #[tokio::test]
    async fn a_provider_that_does_not_answer_in_time_is_unreachable() {
        let error = ask(None).await.unwrap_err();
        assert_eq!(error.problem, "key_unreachable");
        assert!(!error.message.contains(KEY));
    }
}
