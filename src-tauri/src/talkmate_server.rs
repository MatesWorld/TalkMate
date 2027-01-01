//! The desktop's link to ServeMate: the program that runs every speech
//! and text model. The app has no model engine of its own.
//!
//! [`ServerLink::target`] says which server the app uses: the one that ships
//! inside the app (`bundled_server.rs`), unless this computer is paired with
//! another computer ([`ServerLink::link`]) and that computer answers.
//! Everything else here, and the windows' bridge (`commands/ai_models.rs`),
//! talks to that server.
//!
//! While the paired computer does the work, this computer's own server holds
//! no model. A paired computer that does not answer (asleep, on another
//! network) is left alone: the app uses this computer's own models, with no
//! error but a short notice after the first dictation they do, and looks for
//! the other computer again in the background, at each address it knows and
//! by name on the network. A pairing that the other computer ended (its
//! Device Key no longer works) ends here too.
//!
//! The server only runs models, and keeps which ones are in use. The link
//! follows the server's status (`GET /v1/events`), so the app always knows
//! the choice without asking: there is one status stream, and
//! [`ServerLink::status`] is the one place the app reads it. Everything
//! TalkMate knows about a dictation stays in the app: how a recording is cut
//! up, the cleanup instructions and the checks on a reply all come from
//! `talkmate_core`.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::Result;
use base64::Engine;
use futures_util::StreamExt;
use serde::Deserialize;
use talkmate_core::cleanup::practice::{self, PracticeRound};
use talkmate_core::cleanup::{
    clean, reply_token_limit, ChatCleanupSettings, ChatTurn, CleanupPrompt, CleanupSettings,
    Completion, ModelTurn,
};
use talkmate_core::styling::{Category, CategoryStyles, Destination, Styling};
use talkmate_core::write::Form;
use talkmate_core::CleanupModel;

use crate::asr::{DictationLanguage, SpeechModel};
use crate::cleanup::{CleanupCancellation, CleanupProvider, CleanupResult, CursorCleanupContext};
use crate::paired_computer::Pairing;
use crate::server_pin::{Fingerprint, KeyPin};
use crate::server_status::{AiModelsStatus, CleanupInUse, ModelKind, ProviderKind};
use crate::settings::CloudSpeech;
use crate::usage::{CloudUsage, TokenUsage};

/// The port a ServeMate listens on unless its owner chose another.
pub(crate) const DEFAULT_PORT: u16 = 47800;
/// The server interface this app speaks.
const API_VERSION: u32 = 2;
const STATUS_TIMEOUT: Duration = Duration::from_secs(8);
const CONNECT_TIMEOUT: Duration = Duration::from_millis(1500);
/// How long a request waits for a server that does not answer: the app's own
/// server starts in about a second, and is started again when it dies.
const SERVER_WAIT: Duration = Duration::from_secs(6);
const SERVER_WAIT_STEP: Duration = Duration::from_millis(50);
/// How long a plan's model (ChatGPT, Claude Code) may take over one
/// dictation's cleanup, all its passes together. It answers in about two
/// seconds.
pub const CHAT_CLEANUP_BUDGET: Duration = Duration::from_secs(6);
const CANCELLATION_POLL_INTERVAL: Duration = Duration::from_millis(25);
/// How long the server may take over one stretch of audio. A loaded model
/// answers in well under a second; a slow processor takes a few.
const SPEECH_BUDGET: Duration = Duration::from_secs(60);
/// How long a speech model's first load may take: on Windows and Linux it
/// times the model on the processor and the graphics card, and on a Mac it
/// compiles a CoreML model.
const SPEECH_LOAD_BUDGET: Duration = Duration::from_secs(600);
/// A status stream that says nothing for this long has lost its server. The
/// server sends a line every 15 seconds at least.
const STREAM_SILENCE: Duration = Duration::from_secs(40);
/// How often the status stream checks that it still follows the right server.
const TARGET_CHECK_INTERVAL: Duration = Duration::from_millis(500);
/// How often a paired computer is asked whether it still answers, and how
/// long it has to: a computer that went to sleep costs a dictation no more.
const PAIRED_CHECK_INTERVAL: Duration = Duration::from_secs(3);
const PAIRED_ANSWER_TIMEOUT: Duration = Duration::from_millis(1500);
/// How long the network is searched for a paired computer that answers at
/// none of the addresses kept, and how many checks pass between searches.
const PAIRED_SEARCH: Duration = Duration::from_secs(2);
const CHECKS_PER_SEARCH: u32 = 4;
/// How often the app looks for a server it has not told about itself yet
/// (see [`introduce`]).
const INTRODUCE_CHECK_INTERVAL: Duration = Duration::from_secs(5);

/// What the server's owner chose, as a dictation uses it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Selection {
    pub cloud: crate::server_status::CloudSettings,
    /// The server's speech model; the default until the server names one
    /// this app knows.
    pub speech_model: SpeechModel,
    /// The writing style of each category. Everything else's is the
    /// Writing style.
    pub styles: CategoryStyles,
    /// Whether the style follows the place the user dictates in
    /// (Automatic styling).
    pub automatic_styling: bool,
    /// The owner's choice of category for an app or website, by its id.
    pub chosen_categories: Vec<(String, Category)>,
    /// The languages the user dictates in, for every speech model; empty
    /// means any (see [`AiModelsStatus::dictation_languages`]).
    pub languages: Vec<DictationLanguage>,
    /// Raw ISO language hints for cloud speech APIs (unfiltered by the local
    /// speech model's capabilities; empty when auto-detect is on).
    pub cloud_languages: Vec<String>,
}

impl Selection {
    /// How a dictation into `destination` is cleaned. Without Automatic
    /// styling, or when the place is not known (Linux, or a capture that
    /// failed), it gets the style of Everything else.
    pub fn styling(&self, destination: Option<&Destination>) -> Styling {
        let category = match destination {
            Some(destination) if self.automatic_styling => destination.category(|id| {
                self.chosen_categories
                    .iter()
                    .find(|(chosen, _)| chosen == id)
                    .map(|(_, category)| *category)
            }),
            _ => Category::EverythingElse,
        };
        self.styles.styling(category)
    }

    /// The languages the user dictates in with the speech model in use: its
    /// one language, or the picks it knows; empty means any. Picks the model
    /// lacks stay on the server for the models that have them.
    pub fn spoken_languages(&self) -> Vec<DictationLanguage> {
        let known = self.speech_model.languages();
        if let [only] = known {
            return vec![*only];
        }
        self.languages
            .iter()
            .copied()
            .filter(|language| known.contains(language))
            .collect()
    }
}

/// Extra hints and context for an API speech request (`POST /v1/api/{id}/dictate`).
#[derive(Clone, Default)]
pub struct ApiSpeechOptions {
    pub keywords: Vec<String>,
    pub languages: Vec<String>,
    pub instructions: Option<String>,
    pub image: Option<String>,
}

/// Why the server could not be used.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "snake_case")]
pub enum ServerProblem {
    /// Nothing answered at the address.
    Unreachable,
    /// It answered, but did not finish in the time given.
    TooSlow,
    /// Something answered, but not a ServeMate this app can use.
    Incompatible,
    WrongKey,
    /// The paired computer failed this request and is left for now: the
    /// request is to be made again, as this computer's own models take it
    /// (their own model and choices), not resent as it was.
    LeftPaired,
    /// The server replied. Its upstream model timed out, not the connection.
    ProviderTimeout,
    UnknownModel,
    UsageLimit,
    NotSignedIn,
    NotInstalled,
    NotReady,
    Failed,
}

impl ServerProblem {
    fn reported(code: &str) -> Self {
        match code {
            "unknown_model" => Self::UnknownModel,
            "wrong_key" => Self::WrongKey,
            "usage_limit" => Self::UsageLimit,
            "not_signed_in" => Self::NotSignedIn,
            // A model the user removed: its files, or an import altogether.
            "not_installed" | "unknown_model" => Self::NotInstalled,
            "timeout" => Self::ProviderTimeout,
            _ => Self::Failed,
        }
    }
}

/// Which server a request was planned for. A dictation keeps it from its
/// start: its model, and how its recording is cut up, are that server's
/// choice. A request planned for the paired computer goes there or nowhere:
/// once that computer is left, it fails as [`ServerProblem::LeftPaired`] and
/// is never sent to this computer's server with the other one's model.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Planned {
    /// This computer's own server, wherever it answers now.
    #[default]
    Own,
    /// The paired computer's server, at this address.
    Paired(Connection),
}

/// Whether `error` says the paired computer was left during the request,
/// so that the dictation is redone with this computer's own models.
pub fn left_paired(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause
            .downcast_ref::<ServerError>()
            .is_some_and(|error| error.problem == ServerProblem::LeftPaired)
    })
}

/// Whether this computer's own server may still answer a later request like
/// the one that failed with `error`: it was starting, slow, or failed at this
/// one. A cancelled dictation and a model that is gone stay as they are.
pub(crate) fn may_recover(error: &anyhow::Error) -> bool {
    error.chain().any(|cause| {
        cause.downcast_ref::<ServerError>().is_some_and(|error| {
            matches!(
                error.problem,
                ServerProblem::Unreachable | ServerProblem::TooSlow | ServerProblem::Failed
            )
        })
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerError {
    pub problem: ServerProblem,
    pub message: String,
}

impl ServerError {
    pub fn new(problem: ServerProblem, message: impl Into<String>) -> Self {
        Self {
            problem,
            message: message.into(),
        }
    }
}

impl std::fmt::Display for ServerError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for ServerError {}

/// Where the Device Key of the paired computer lives between launches.
pub trait KeyVault: Send + Sync {
    fn load(&self) -> Result<Option<String>>;
    fn store(&self, key: &str) -> Result<()>;
    fn clear(&self) -> Result<()>;
}

/// The operating system's credential store
/// under the app's identifier.
pub struct SystemKeyVault {
    service: String,
    account: &'static str,
}

impl SystemKeyVault {
    /// The paired computer's Device Key, for the app of `identifier`.
    pub fn paired_computer(identifier: &str) -> Self {
        Self {
            service: identifier.to_string(),
            account: "paired-computer",
        }
    }

    /// The key of a server linked by hand in earlier versions, which an
    /// update forgets.
    pub fn earlier_link(identifier: &str) -> Self {
        Self {
            service: identifier.to_string(),
            account: "talkmate-server",
        }
    }

    fn entry(&self) -> Result<keyring::v1::Entry> {
        Ok(keyring::v1::Entry::new(&self.service, self.account)?)
    }
}

impl KeyVault for SystemKeyVault {
    fn load(&self) -> Result<Option<String>> {
        match self.entry()?.get_password() {
            Ok(key) => Ok(Some(key)),
            Err(keyring::v1::Error::NoEntry) => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    fn store(&self, key: &str) -> Result<()> {
        Ok(self.entry()?.set_password(key)?)
    }

    fn clear(&self) -> Result<()> {
        match self.entry()?.delete_credential() {
            Ok(()) | Err(keyring::v1::Error::NoEntry) => Ok(()),
            Err(error) => Err(error.into()),
        }
    }
}

/// A server to talk to: its address, the key it wants, and for another
/// computer's server, the key it must show (see `server_pin.rs`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Connection {
    pub address: String,
    pub key: Option<String>,
    pub pin: Option<Fingerprint>,
}

/// Whether `url` is plain HTTP to this computer: the app's own server.
fn is_this_computer(url: &reqwest::Url) -> bool {
    let host = url.host_str().unwrap_or_default();
    let host = host.trim_start_matches('[').trim_end_matches(']');
    url.scheme() == "http"
        && (host.eq_ignore_ascii_case("localhost")
            || host
                .parse::<std::net::IpAddr>()
                .is_ok_and(|ip| ip.is_loopback()))
}

/// Where the app's own server answers now; `None` while it starts.
pub type OwnServer = Box<dyn Fn() -> Option<Connection> + Send + Sync>;

/// The computer this one is paired with.
struct Paired {
    pairing: Pairing,
    key: String,
    /// The address it answers at; `None` while it does not answer, when
    /// this computer's own server stands in.
    host: Option<String>,
}

impl Paired {
    fn connection(&self) -> Option<Connection> {
        Some(Connection {
            address: self.pairing.address(self.host.as_deref()?),
            key: Some(self.key.clone()),
            pin: Some(self.pairing.fingerprint),
        })
    }
}

#[derive(Default)]
struct LinkState {
    /// Only an account previously used in TalkMate can keep writing after cleanup is turned off.
    writing_provider: Option<String>,
    paired: Option<Paired>,
    /// The computer that ended this one's pairing, to say so once.
    ended_by: Option<String>,
    /// What the server in use last said, and which server said it. `None`
    /// until it answers, and again whenever its status stream ends.
    status: Option<(Connection, AiModelsStatus)>,
    /// Whether the paired computer was in use since this computer last said
    /// it took over (see [`ServerLink::took_over`]).
    paired_was_used: bool,
}

/// The app's one connection to the ServeMate it uses.
pub struct ServerLink {
    /// For the paired computer's server, which must show its key.
    pinned_http: Mutex<Option<(Fingerprint, reqwest::Client)>>,
    /// For a server on this computer: no proxy stands between. `None` when
    /// it could not be made, and then nothing is sent.
    local_http: Option<reqwest::Client>,
    vault: Box<dyn KeyVault>,
    own: OwnServer,
    /// Where the pairing is kept; `None` keeps it in memory only (tests).
    pairing_file: Option<PathBuf>,
    state: Mutex<LinkState>,
    usage: OnceLock<Box<dyn Fn(CloudUsage) + Send + Sync>>,
    /// Told whenever what [`Self::status`] says may have changed.
    changed: OnceLock<Arc<dyn Fn() + Send + Sync>>,
    /// Whether the pairing kept from an earlier run was taken up, or there
    /// is none: until then no status is followed, so nothing gets this
    /// computer's own models ready while the paired computer may do the work.
    restored: AtomicBool,
}

impl ServerLink {
    /// The link to `own`, the app's own server, and to the computer this one
    /// is paired with, when `pairing_file` and `vault` keep a pairing. Until
    /// that computer answers, the app's own server stands in.
    pub fn load(vault: Box<dyn KeyVault>, own: OwnServer, pairing_file: Option<PathBuf>) -> Self {
        // Connections stay open between dictations, so a request never
        // waits for a new one.
        let local_http = reqwest::Client::builder()
            .connect_timeout(CONNECT_TIMEOUT)
            .pool_idle_timeout(None)
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .inspect_err(|error| log::error!("No client for ServeMate: {error}"))
            .ok();
        Self {
            pinned_http: Mutex::new(None),
            local_http,
            vault,
            own,
            pairing_file,
            state: Mutex::new(LinkState::default()),
            usage: OnceLock::new(),
            changed: OnceLock::new(),
            restored: AtomicBool::new(false),
        }
    }

    /// Takes up the pairing kept from an earlier run, once its key is read
    /// from the system's keychain. Blocks: the system may first ask the user,
    /// so it runs in the background (see [`Self::follow`]). Until then this
    /// computer's own models are used. Then the paired computer is used at
    /// the address it was last reached at, so this computer loads no model
    /// at launch; it is left at once if it does not answer there.
    fn restore_pairing(&self) {
        let Some(file) = &self.pairing_file else {
            return;
        };
        let Some(pairing) = Pairing::load(file) else {
            return;
        };
        let key = match self.vault.load() {
            Ok(Some(key)) => key,
            Ok(None) => return,
            Err(error) => {
                log::warn!("The paired computer's key could not be read: {error:#}");
                return;
            }
        };
        {
            let mut state = self.state();
            // A pairing made or ended meanwhile stands.
            if state.paired.is_some() || Pairing::load(file).as_ref() != Some(&pairing) {
                return;
            }
            state.paired = Some(Paired {
                host: pairing.hosts.first().cloned(),
                pairing,
                key,
            });
        }
        self.paired_in_use();
        self.tell();
    }

    /// The paired computer does the work from now on: this computer's own
    /// server lets go of its models, which would only hold memory. They load
    /// again once it stands in (`model_readiness.rs` gets them ready).
    fn paired_in_use(&self) {
        let in_use = {
            let mut state = self.state();
            let in_use = state.paired.as_ref().is_some_and(|p| p.host.is_some());
            state.paired_was_used |= in_use;
            in_use
        };
        if in_use {
            self.unload_own();
        }
    }

    /// Has this computer's own server let go of its speech and cleanup
    /// models. Best effort, in the background. A paired computer keeps its
    /// own, and a device that uses this server has its model loaded again
    /// when it asks.
    pub fn unload_own(&self) {
        // A server that is still starting holds no model.
        let Some(own) = self.own_server() else {
            return;
        };
        let unload = self
            .request_at(reqwest::Method::POST, &own, &["v1", "unload"])
            .timeout(STATUS_TIMEOUT);
        tauri::async_runtime::spawn(async move {
            if let Err(error) = unload.send().await {
                log::debug!("This computer's models were not let go: {error}");
            }
        });
    }

    /// Whether this computer's own models do the work now, after the paired
    /// computer was in use: the dictation that just ended says so. Says it
    /// once, until the paired computer is used again and left again.
    pub fn took_over(&self) -> bool {
        let mut state = self.state();
        let stands_in = state.paired.as_ref().is_some_and(|p| p.host.is_none());
        let took_over = stands_in && state.paired_was_used;
        if took_over {
            state.paired_was_used = false;
        }
        took_over
    }

    fn state(&self) -> std::sync::MutexGuard<'_, LinkState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// The server this app uses, for dictation and for everything its
    /// windows show: the other computer's it is connected to, else the app's
    /// own. `None` while the app's own server starts or restarts.
    pub fn target(&self) -> Option<Connection> {
        let paired = self.state().paired.as_ref().and_then(Paired::connection);
        paired.or_else(|| (self.own)())
    }

    /// The app's own server, whichever server it dictates with. `None`
    /// while it starts or restarts.
    pub fn own_server(&self) -> Option<Connection> {
        (self.own)()
    }

    /// The computer this one is paired with, and the address it answers at
    /// now (`None` while it does not).
    pub fn paired(&self) -> Option<(Pairing, Option<Connection>)> {
        let state = self.state();
        let paired = state.paired.as_ref()?;
        Some((paired.pairing.clone(), paired.connection()))
    }

    /// Pairs this computer with another one's server, which answered at
    /// `host`: it uses that computer's models from now on, and the windows
    /// and dictation follow at once. The pairing is kept, its Device Key in
    /// the vault.
    pub fn link(&self, pairing: Pairing, key: String, host: String) -> Result<()> {
        self.vault.store(&key)?;
        if let Some(file) = &self.pairing_file {
            pairing.save(file)?;
        }
        {
            let mut state = self.state();
            state.ended_by = None;
            state.paired = Some(Paired {
                pairing,
                key,
                host: Some(host),
            });
        }
        self.paired_in_use();
        self.tell();
        Ok(())
    }

    /// Ends the pairing: this computer uses its own models again.
    pub fn unlink(&self) -> Result<()> {
        self.vault.clear()?;
        if let Some(file) = &self.pairing_file {
            match std::fs::remove_file(file) {
                Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                    return Err(error.into())
                }
                _ => {}
            }
        }
        {
            let mut state = self.state();
            state.paired = None;
            state.ended_by = None;
            state.paired_was_used = false;
        }
        self.tell();
        Ok(())
    }

    /// The other computer ended the pairing: its key no longer works. The
    /// windows say so once.
    fn pairing_ended(&self) {
        let Some(computer) = self.paired().map(|(pairing, _)| pairing.computer) else {
            return;
        };
        log::info!("{computer} disconnected this computer; it uses its own models");
        if let Err(error) = self.unlink() {
            log::warn!("The ended pairing could not be forgotten: {error:#}");
        }
        self.state().ended_by = Some(computer);
        self.tell();
    }

    /// The paired computer stopped answering at `connection`: this computer's
    /// own server stands in until it answers again.
    fn paired_lost(&self, connection: &Connection) {
        let lost = {
            let mut state = self.state();
            match state.paired.as_mut() {
                Some(paired) if paired.connection().as_ref() == Some(connection) => {
                    paired.host = None;
                    Some(paired.pairing.computer.clone())
                }
                _ => None,
            }
        };
        if let Some(computer) = lost {
            log::info!("{computer} is not reachable; this computer's models stand in");
            self.tell();
        }
    }

    /// A request to the server at `connection` failed: when that is the
    /// paired computer, it is left for now, or the pairing ends.
    fn failed_at(&self, connection: &Connection, error: &ServerError) {
        if !self.linked_to(connection) {
            return;
        }
        match error.problem {
            ServerProblem::WrongKey => self.pairing_ended(),
            ServerProblem::Unreachable | ServerProblem::TooSlow => self.paired_lost(connection),
            _ => {}
        }
    }

    fn tell(&self) {
        if let Some(changed) = self.changed.get() {
            changed();
        }
    }

    /// What the server in use last said of itself: the status the windows
    /// show and dictation reads. `None` while it does not answer. It also
    /// says when a paired computer does not answer, or ended the pairing.
    pub fn status(&self) -> Option<AiModelsStatus> {
        let target = self.target()?;
        let state = self.state();
        let (connection, status) = state.status.as_ref()?;
        let mut status = (*connection == target).then(|| status.clone())?;
        status.can_write = status
            .writing_provider(state.writing_provider.as_deref())
            .is_some();
        status.unreachable = state
            .paired
            .as_ref()
            .filter(|paired| paired.host.is_none())
            .map(|paired| paired.pairing.computer.clone());
        status.disconnected_by = state.ended_by.clone();
        Some(status)
    }

    /// The server a request made now is planned for: the paired computer
    /// while it is in use, else this computer's own.
    pub fn plan(&self) -> Planned {
        match self.state().paired.as_ref().and_then(Paired::connection) {
            Some(paired) => Planned::Paired(paired),
            None => Planned::Own,
        }
    }

    /// Where a request planned for `planned` goes now. `None` while this
    /// computer's own server starts; an error when it was planned for a
    /// paired computer that is no longer in use.
    fn connection_for(&self, planned: &Planned) -> Result<Option<Connection>, ServerError> {
        match planned {
            Planned::Own => Ok(self.own_server()),
            Planned::Paired(paired) if self.linked_to(paired) => Ok(Some(paired.clone())),
            Planned::Paired(_) => Err(ServerError::new(
                ServerProblem::LeftPaired,
                "the paired computer is no longer in use",
            )),
        }
    }

    /// What the server's owner chose, as the next dictation uses it.
    pub fn selection(&self) -> Selection {
        selection_of(self.status().as_ref())
    }

    /// What this computer's own server has chosen, whichever server is in
    /// use: a dictation the paired computer failed is redone with it. Blocks,
    /// and waits while that server starts; the defaults when it never says.
    pub fn own_selection(&self) -> Selection {
        let asked = tauri::async_runtime::block_on(self.ask::<serde_json::Value>(
            &Planned::Own,
            |connection| {
                self.request_at(reqwest::Method::GET, connection, &["v1", "status"])
                    .timeout(STATUS_TIMEOUT)
            },
        ));
        let status = asked
            .and_then(|said| read_status(&said.to_string(), false))
            .inspect_err(|error| log::warn!("This computer's own models are not known: {error}"))
            .ok();
        selection_of(status.as_ref())
    }
}

/// What `status` says was chosen; the defaults for what it does not say.
pub(crate) fn selection_of(status: Option<&AiModelsStatus>) -> Selection {
    Selection {
        cloud: status.map(AiModelsStatus::cloud).unwrap_or_default(),
        speech_model: status
            .and_then(AiModelsStatus::speech_model)
            .unwrap_or_default(),
        styles: status
            .map(AiModelsStatus::category_styles)
            .unwrap_or_default(),
        automatic_styling: status.is_some_and(|status| status.automatic_styling),
        chosen_categories: status
            .map(AiModelsStatus::chosen_categories)
            .unwrap_or_default(),
        languages: status
            .map(AiModelsStatus::dictation_languages)
            .unwrap_or_default(),
        cloud_languages: status
            .map(AiModelsStatus::cloud_languages)
            .unwrap_or_default(),
    }
}

impl ServerLink {
    /// A request to `path` on the server in use, with its key: for the
    /// windows' bridge, which reads the reply itself. `None` while the app's
    /// own server starts or restarts.
    pub fn request(
        &self,
        method: reqwest::Method,
        path: &[&str],
    ) -> Option<reqwest::RequestBuilder> {
        Some(self.request_at(method, &self.target()?, path))
    }

    /// As [`Self::request`], for a change asked of one computer that must not
    /// reach the other: to the paired computer (`paired`), and `None` when
    /// none is connected, or to this app's own server, whichever is in use.
    pub fn request_of(
        &self,
        paired: bool,
        method: reqwest::Method,
        path: &[&str],
    ) -> Option<reqwest::RequestBuilder> {
        // Which server, and whether it is the paired one, in one look: the
        // pairing can end between two.
        let linked = self.state().paired.as_ref().and_then(Paired::connection);
        let target = match (linked, paired) {
            (Some(computer), true) => computer,
            (None, true) => return None,
            (_, false) => (self.own)()?,
        };
        Some(self.request_at(method, &target, path))
    }

    /// The client for a server that must show the key `pin`. One is kept,
    /// with its open connections, for the paired computer.
    fn pinned(&self, pin: Fingerprint) -> Result<reqwest::Client, String> {
        let mut kept = self.pinned_http.lock().unwrap_or_else(|e| e.into_inner());
        match &*kept {
            Some((kept_pin, client)) if *kept_pin == pin => Ok(client.clone()),
            _ => {
                let client = KeyPin::new(Some(pin)).client()?;
                *kept = Some((pin, client.clone()));
                Ok(client)
            }
        }
    }

    /// A request to `path` on the server at `connection`, with its key.
    pub fn request_at(
        &self,
        method: reqwest::Method,
        connection: &Connection,
        path: &[&str],
    ) -> reqwest::RequestBuilder {
        match self.checked(connection, path) {
            Ok((http, url)) => {
                let request = http.request(method, url);
                match &connection.key {
                    Some(key) => request.bearer_auth(key),
                    None => request,
                }
            }
            Err(error) => {
                log::warn!("Not sent to {}: {error}", connection.address);
                // A request that fails when sent, before it reaches any
                // address, with no key in it.
                reqwest::Client::new().request(method, "not sent:")
            }
        }
    }

    /// The client and address for `path` on the server at `connection`.
    /// Another computer's server is reached only over TLS, through the
    /// client that pins its key; a server without a pin only on this
    /// computer, in plain HTTP. Anything else is refused.
    fn checked(
        &self,
        connection: &Connection,
        path: &[&str],
    ) -> Result<(reqwest::Client, reqwest::Url), String> {
        let mut url =
            reqwest::Url::parse(&connection.address).map_err(|error| error.to_string())?;
        let http = match connection.pin {
            Some(pin) if url.scheme() == "https" => self.pinned(pin)?,
            Some(_) => return Err("another computer is reached only over TLS".into()),
            None if is_this_computer(&url) => self
                .local_http
                .clone()
                .ok_or("there is no client for ServeMate")?,
            None => return Err("another computer's key is not known".into()),
        };
        // Joined piece by piece, so an id can never change the path.
        url.path_segments_mut()
            .map_err(|()| "the address cannot take a path".to_string())?
            .pop_if_empty()
            .extend(path);
        Ok((http, url))
    }

    /// Sends the request `build` makes to the server it was `planned` for,
    /// and reads its reply. While this computer's own server does not answer,
    /// it waits: the server may be starting, or starting again after it died.
    async fn ask<T: for<'de> Deserialize<'de>>(
        &self,
        planned: &Planned,
        build: impl Fn(&Connection) -> reqwest::RequestBuilder,
    ) -> Result<T, ServerError> {
        let started = Instant::now();
        loop {
            let Some(connection) = self.connection_for(planned)? else {
                if started.elapsed() < SERVER_WAIT {
                    tokio::time::sleep(SERVER_WAIT_STEP).await;
                    continue;
                }
                return Err(ServerError::new(
                    ServerProblem::Unreachable,
                    "TalkMate's models are still starting",
                ));
            };
            let replied = match build(&connection).send().await {
                Ok(response) => read(response).await,
                Err(error) => Err(not_sent(error)),
            };
            match replied {
                Ok(reply) => return Ok(reply),
                // The paired computer is left at once. The request named its
                // models, so it is not resent: the caller makes it again as
                // this computer's own models take it. This holds however the
                // request ended, even when the paired computer was already
                // found gone meanwhile.
                Err(error)
                    if matches!(planned, Planned::Paired(_))
                        && matches!(
                            error.problem,
                            ServerProblem::Unreachable
                                | ServerProblem::WrongKey
                                | ServerProblem::TooSlow
                        ) =>
                {
                    self.failed_at(&connection, &error);
                    return Err(ServerError::new(
                        ServerProblem::LeftPaired,
                        format!("the paired computer was left ({error})"),
                    ));
                }
                Err(error)
                    if error.problem == ServerProblem::Unreachable
                        && started.elapsed() < SERVER_WAIT =>
                {
                    tokio::time::sleep(SERVER_WAIT_STEP).await;
                }
                Err(error) => return Err(error),
            }
        }
    }

    /// Changes what the server at `connection` has in use: the fields of
    /// `PUT /v1/settings`. The server answers with its new status, which is
    /// kept at once when that is the server in use: whoever asks next does
    /// not see the status from before the change.
    pub async fn change_settings(
        &self,
        connection: &Connection,
        change: &serde_json::Value,
    ) -> Result<(), ServerError> {
        let response = self
            .request_at(reqwest::Method::PUT, connection, &["v1", "settings"])
            .timeout(STATUS_TIMEOUT)
            .json(change)
            .send()
            .await
            .map_err(not_sent)?;
        if !response.status().is_success() {
            return Err(failure(response).await);
        }
        let said = response.text().await.map_err(not_sent)?;
        let status = read_status(&said, self.linked_to(connection))?;
        if self.target().as_ref() == Some(connection) {
            self.state().status = Some((connection.clone(), status));
        }
        Ok(())
    }

    /// Keeps the status of the server in use up to date, for as long as the
    /// app runs, and calls `changed` whenever it changes, is lost or still
    /// does not come. It also takes up the pairing kept from an earlier run.
    /// Call it once.
    pub fn follow(self: &Arc<Self>, changed: impl Fn() + Send + Sync + 'static) {
        let changed: Arc<dyn Fn() + Send + Sync> = Arc::new(changed);
        let _ = self.changed.set(Arc::clone(&changed));
        tauri::async_runtime::spawn(Arc::clone(self).watch_paired());
        tauri::async_runtime::spawn(Arc::clone(self).introduce_to_servers());
        let link = Arc::clone(self);
        tauri::async_runtime::spawn(async move {
            loop {
                if !link.restored.load(Ordering::Acquire) {
                    tokio::time::sleep(SERVER_WAIT_STEP).await;
                    continue;
                }
                match link.target() {
                    Some(target) => {
                        if let Err(error) = link.follow_one(&target, &*changed).await {
                            log::debug!("ServeMate's status stream ended: {error}");
                            link.failed_at(&target, &error);
                        }
                        let lost = {
                            let mut state = link.state();
                            let lost = matches!(&state.status, Some((from, _)) if *from == target);
                            if lost {
                                state.status = None;
                            }
                            lost
                        };
                        if lost {
                            log::info!("ServeMate stopped answering");
                        }
                        changed();
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                    // The app's own server is starting.
                    None => tokio::time::sleep(SERVER_WAIT_STEP).await,
                }
            }
        });
    }

    /// Reads `target`'s status stream until it ends or the app dictates
    /// with another server.
    async fn follow_one(
        &self,
        target: &Connection,
        changed: &(dyn Fn() + Send + Sync),
    ) -> Result<(), ServerError> {
        let open = async {
            let response = self
                .request_at(reqwest::Method::GET, target, &["v1", "events"])
                .send()
                .await
                .map_err(not_sent)?;
            if !response.status().is_success() {
                return Err(failure(response).await);
            }
            Ok(response)
        };
        let response = tokio::select! {
            result = tokio::time::timeout(STREAM_SILENCE, open) => result.map_err(|_| ServerError::new(
                ServerProblem::Unreachable, "the server went silent",
            ))??,
            _ = self.targets_another(target) => return Ok(()),
        };
        let mut stream = response.bytes_stream();
        let mut events = EventReader::default();
        loop {
            let chunk = tokio::select! {
                chunk = tokio::time::timeout(STREAM_SILENCE, stream.next()) => chunk,
                _ = self.targets_another(target) => return Ok(()),
            };
            let chunk = match chunk {
                Ok(Some(Ok(chunk))) => chunk,
                Ok(Some(Err(error))) => return Err(not_sent(error)),
                Ok(None) => return Ok(()),
                Err(_) => {
                    return Err(ServerError::new(
                        ServerProblem::Unreachable,
                        "the server went silent",
                    ))
                }
            };
            for event in events.push(&chunk) {
                let said = match event {
                    ServerEvent::Status(said) => said,
                    ServerEvent::Disconnected => {
                        return Err(ServerError::new(
                            ServerProblem::WrongKey,
                            "the server disconnected this device",
                        ))
                    }
                };
                let linked = self.linked_to(target);
                let status = read_status(&said, linked)?;
                if linked {
                    self.learn_hosts(&said);
                }
                {
                    let mut state = self.state();
                    let known = matches!(&state.status, Some((from, kept)) if from == target && *kept == status);
                    if known {
                        continue;
                    }
                    state.status = Some((target.clone(), status));
                }
                changed();
            }
        }
    }

    /// Whether `connection` is the paired computer's server, not the app's
    /// own.
    fn linked_to(&self, connection: &Connection) -> bool {
        let state = self.state();
        let paired = state.paired.as_ref().and_then(Paired::connection);
        paired.as_ref() == Some(connection)
    }

    /// Keeps the addresses the paired computer's status names, so that it is
    /// found again on another network (Tailscale's address among them).
    fn learn_hosts(&self, said: &str) {
        #[derive(Deserialize)]
        struct Addresses {
            #[serde(default)]
            addresses: Vec<String>,
        }
        let Ok(said) = serde_json::from_str::<Addresses>(said) else {
            return;
        };
        let mut state = self.state();
        let Some(paired) = state.paired.as_mut() else {
            return;
        };
        // The address that answers stays first: an advertised one may not.
        let hosts: Vec<String> = paired.host.iter().cloned().chain(said.addresses).collect();
        if paired.pairing.learn(&hosts) {
            if let Some(file) = &self.pairing_file {
                let _ = paired.pairing.save(file);
            }
        }
    }

    /// Keeps asking the paired computer whether it answers, for as long as
    /// the app runs: one that stops answering is left at once, and one that
    /// answers again, at any address it is known by, is used again.
    async fn watch_paired(self: Arc<Self>) {
        let link = Arc::clone(&self);
        let _ = tokio::task::spawn_blocking(move || link.restore_pairing()).await;
        self.restored.store(true, Ordering::Release);
        let mut unanswered_checks = 0u32;
        loop {
            tokio::time::sleep(PAIRED_CHECK_INTERVAL).await;
            let Some((pairing, connection)) = self.paired() else {
                unanswered_checks = 0;
                continue;
            };
            if let Some(connection) = connection {
                if !self.answers(&pairing, &connection.address).await {
                    self.paired_lost(&connection);
                }
                continue;
            }
            // Each place to try: a host, and the port it is on there.
            let mut places: Vec<(String, u16)> = Vec::new();
            unanswered_checks += 1;
            if unanswered_checks % CHECKS_PER_SEARCH == 1 {
                // Its address, or its port after a restart, may have
                // changed: ask the network by its id.
                let id = pairing.server.clone();
                let found = tokio::task::spawn_blocking(move || {
                    crate::paired_computer::browse(PAIRED_SEARCH, None)
                        .into_iter()
                        .find(|found| found.id == id)
                })
                .await
                .ok()
                .flatten();
                if let Some(found) = found {
                    places.extend(found.hosts.into_iter().map(|host| (host, found.port)));
                }
            }
            places.extend(
                pairing
                    .hosts
                    .iter()
                    .map(|host| (host.clone(), pairing.port)),
            );
            let link = &self;
            let asked = &pairing;
            // `answers` checks the server's id, so a place is used only when
            // the paired computer's own server answers there.
            let answering =
                futures_util::future::join_all(places.iter().map(|(host, port)| async move {
                    let address = crate::paired_computer::address_at(host, *port);
                    link.answers(asked, &address)
                        .await
                        .then_some((host.clone(), *port))
                }))
                .await
                .into_iter()
                .flatten()
                .next();
            let Some((host, port)) = answering else {
                continue;
            };
            let found = {
                let mut state = self.state();
                match state.paired.as_mut() {
                    Some(paired) if paired.pairing.server == pairing.server => {
                        paired.pairing.learn(std::slice::from_ref(&host));
                        paired.pairing.port = port;
                        if let Some(file) = &self.pairing_file {
                            let _ = paired.pairing.save(file);
                        }
                        paired.host = Some(host);
                        true
                    }
                    _ => false,
                }
            };
            if found {
                unanswered_checks = 0;
                log::info!(
                    "{} answers again; the app uses its models",
                    pairing.computer
                );
                self.paired_in_use();
                self.tell();
            }
        }
    }

    /// Tells each server the app talks to, its own and the paired
    /// computer's, which app this is (see [`introduce`]): once each, for as
    /// long as the app runs. One that does not answer is told when it does.
    /// Nothing waits for it.
    async fn introduce_to_servers(self: Arc<Self>) {
        let mut told: Vec<Connection> = Vec::new();
        loop {
            let paired = self.state().paired.as_ref().and_then(Paired::connection);
            for connection in [(self.own)(), paired].into_iter().flatten() {
                if told.contains(&connection) {
                    continue;
                }
                let request =
                    self.request_at(reqwest::Method::PUT, &connection, &APP_REGISTRATION_PATH);
                if introduce(request).await {
                    told.push(connection);
                }
            }
            tokio::time::sleep(INTRODUCE_CHECK_INTERVAL).await;
        }
    }

    /// Whether the paired computer's server answers at `address` now.
    async fn answers(&self, pairing: &Pairing, address: &str) -> bool {
        #[derive(Deserialize)]
        struct Info {
            id: String,
        }
        // Only the server with the paired key gets as far as the request.
        // The Device Key goes with it: the server keeps a connection on which
        // a key worked, and closes one without after a few seconds.
        let key = self
            .state()
            .paired
            .as_ref()
            .filter(|paired| paired.pairing.server == pairing.server)
            .map(|paired| paired.key.clone());
        let at = Connection {
            address: address.to_string(),
            key,
            pin: Some(pairing.fingerprint),
        };
        let response = self
            .request_at(reqwest::Method::GET, &at, &["v1", "info"])
            .timeout(PAIRED_ANSWER_TIMEOUT)
            .send()
            .await;
        match response {
            Ok(response) => response
                .json::<Info>()
                .await
                .is_ok_and(|info| info.id == pairing.server),
            Err(_) => false,
        }
    }

    /// Returns once the app dictates with a server other than `target`.
    async fn targets_another(&self, target: &Connection) {
        while self.target().as_ref() == Some(target) {
            tokio::time::sleep(TARGET_CHECK_INTERVAL).await;
        }
    }

    pub(crate) fn live_socket(
        &self,
        provider: CloudSpeech,
        options: &crate::server_status::CloudSettings,
    ) -> Result<tokio_tungstenite::tungstenite::http::Request<()>> {
        use tokio_tungstenite::tungstenite::client::IntoClientRequest;
        let own = self
            .own_server()
            .ok_or_else(|| anyhow::anyhow!("ServeMate is starting"))?;
        let (_, mut url) = self
            .checked(&own, &["v1", "api", provider.id(), "live"])
            .map_err(anyhow::Error::msg)?;
        anyhow::ensure!(is_this_computer(&url), "Live speech requires this computer");
        url.set_scheme("ws")
            .map_err(|_| anyhow::anyhow!("Invalid live speech address"))?;
        url.query_pairs_mut()
            .append_pair(
                "delay",
                if options.delay.is_empty() {
                    "low"
                } else {
                    &options.delay
                },
            )
            .append_pair("smart", if options.smart { "true" } else { "false" })
            .append_pair(
                "realtime",
                if options.openai_realtime {
                    "true"
                } else {
                    "false"
                },
            )
            .append_pair("configured", "true");
        let mut request = url.as_str().into_client_request()?;
        if let Some(key) = own.key {
            let mut auth = tokio_tungstenite::tungstenite::http::HeaderValue::from_str(&format!(
                "Bearer {key}"
            ))?;
            auth.set_sensitive(true);
            request.headers_mut().insert("authorization", auth);
        }
        Ok(request)
    }

    pub fn on_usage(&self, record: impl Fn(CloudUsage) + Send + Sync + 'static) {
        let _ = self.usage.set(Box::new(record));
    }

    pub fn record_usage(&self, row: CloudUsage) {
        if let Some(record) = self.usage.get() {
            record(row);
        }
    }

    /// Transcribes with the API that `cloud` was chosen for, on the computer
    /// it belongs to. A paired computer that is left meanwhile fails it as
    /// [`ServerProblem::LeftPaired`].
    pub async fn api_speech(
        &self,
        provider: CloudSpeech,
        samples: &[f32],
        cloud: &crate::server_status::CloudSettings,
        options: &ApiSpeechOptions,
    ) -> Result<String> {
        check_cloud_length(samples)?;
        let mut body = serde_json::json!({"audio":pcm16_base64(samples),"smart":cloud.smart});
        if provider == CloudSpeech::OpenaiApi {
            body["realtime"] = serde_json::json!(cloud.openai_realtime);
            let keywords = talkmate_core::recognition::speech_keywords(&options.keywords);
            if !keywords.is_empty() {
                body["keywords"] = serde_json::json!(keywords);
            }
            let languages = talkmate_core::recognition::speech_languages(&options.languages);
            if !languages.is_empty() {
                body["languages"] = serde_json::json!(languages);
            }
            if cloud.openai_realtime {
                if let Some(instructions) = options.instructions.as_deref() {
                    body["instructions"] = serde_json::json!(instructions);
                }
                if !cloud.paired {
                    if let Some(image) = options.image.as_deref() {
                        body["image"] = serde_json::json!(image);
                    }
                }
            }
        }
        let request = |connection: &Connection| {
            let path = ["v1", "api", provider.id(), "dictate"];
            self.request_at(reqwest::Method::POST, connection, &path)
                .timeout(Duration::from_secs(130))
                .json(&body)
        };
        let result = if cloud.paired {
            let left =
                || ServerError::new(ServerProblem::LeftPaired, "the paired computer was left");
            let planned = self.plan();
            let Planned::Paired(connection) = &planned else {
                return Err(left().into());
            };
            // An API can take long, so a computer that goes away is noticed
            // before the request's own time is up.
            tokio::select! {
                biased;
                reply = self.ask(&planned, request) => reply?,
                () = self.targets_another(connection) => return Err(left().into()),
            }
        } else {
            let own = self
                .own_server()
                .ok_or_else(|| anyhow::anyhow!("ServeMate is starting"))?;
            read(request(&own).send().await?).await?
        };
        self.finish_cloud_speech(provider, cloud, samples.len(), result)
    }

    /// Subscription dictation always uses this computer's sign-in, even while paired.
    pub async fn dictate_with_plan(
        &self,
        provider: CloudSpeech,
        samples: &[f32],
        instructions: String,
    ) -> Result<String> {
        check_cloud_length(samples)?;
        let request = self
            .request_of(
                false,
                reqwest::Method::POST,
                &["v1", provider.id(), "dictate"],
            )
            .ok_or_else(|| anyhow::anyhow!("ServeMate is starting"))?;
        let response = request
            .timeout(Duration::from_secs(match provider {
                CloudSpeech::Codex => 65,
                // Allow a cold agent and session (120s), then up to 160s for audio.
                CloudSpeech::Antigravity => 290,
                CloudSpeech::GeminiApi | CloudSpeech::OpenaiApi => anyhow::bail!("Use API speech"),
            }))
            .json(&serde_json::json!({"audio":pcm16_base64(samples), "instructions":instructions}))
            .send()
            .await?;
        self.finish_cloud_speech(
            provider,
            &Default::default(),
            samples.len(),
            read(response).await?,
        )
    }

    fn finish_cloud_speech(
        &self,
        provider: CloudSpeech,
        cloud: &crate::server_status::CloudSettings,
        samples: usize,
        result: CloudSpeechReply,
    ) -> Result<String> {
        self.record_usage(CloudUsage::speech(
            provider,
            false,
            cloud,
            samples,
            result.usage,
        ));
        if result.text.trim().is_empty() {
            return Err(crate::asr::NoSpeech.into());
        }
        Ok(result.text)
    }

    /// Transcribes one stretch of audio with the server's `model`. Blocks
    /// until the server answers, `is_cancelled` says to stop, or the server
    /// has not answered for too long.
    pub fn transcribe(
        &self,
        planned: &Planned,
        model: &SpeechModel,
        samples: &[f32],
        options: &SpeechOptions<'_>,
        is_cancelled: &(dyn Fn() -> bool + Sync),
    ) -> Result<transcribe_cpp::Transcript> {
        let body = speech_request(model, samples, options);
        let paired_budget = paired_speech_budget(samples.len());
        self.wait(
            self.ask(planned, |connection| {
                // A paired computer that stalls is left well before this
                // computer's own server would be: its models stand in.
                let budget = if matches!(planned, Planned::Paired(_)) {
                    paired_budget
                } else {
                    SPEECH_BUDGET
                };
                self.request_at(reqwest::Method::POST, connection, &["v1", "speech"])
                    .timeout(budget)
                    .json(&body)
            }),
            || {
                anyhow::ensure!(!is_cancelled(), "Dictation cancelled during recognition");
                Ok(())
            },
        )
    }

    /// Loads the server's `model`, and returns once it can transcribe. The
    /// server's status shows the model as getting ready meanwhile.
    pub async fn prepare_speech(&self, model: &SpeechModel) -> Result<(), ServerError> {
        let connection = self.target().ok_or_else(|| {
            ServerError::new(
                ServerProblem::Unreachable,
                "TalkMate's models are still starting",
            )
        })?;
        let warm = self
            .request_at(reqwest::Method::POST, &connection, &["v1", "warm"])
            .timeout(STATUS_TIMEOUT)
            .json(&serde_json::json!({ "provider": "speech", "model": model.id() }))
            .send()
            .await;
        if let Err(error) = warm {
            log::debug!("ServeMate was not told to get speech ready: {error}");
        }
        // Another server is in use now: this one's model, let go of when the
        // paired computer took over, is not loaded again.
        if self.target().as_ref() != Some(&connection) {
            return Err(ServerError::new(
                ServerProblem::Unreachable,
                "another server is in use now",
            ));
        }
        // A second of silence: the answer comes once the model is loaded.
        let silence = vec![0.0; crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize];
        let body = speech_request(model, &silence, &SpeechOptions::default());
        let response = self
            .request_at(reqwest::Method::POST, &connection, &["v1", "speech"])
            .timeout(SPEECH_LOAD_BUDGET)
            .json(&body)
            .send()
            .await
            .map_err(not_sent)?;
        read::<transcribe_cpp::Transcript>(response).await.map(drop)
    }

    /// Keeps the server's `model` quick to answer while the user still
    /// speaks (the server's `keep_warm`). Blocks for the short request. Best
    /// effort: a dictation itself reports what is wrong.
    pub fn keep_speech_warm(&self, model: &SpeechModel) {
        let Some(connection) = self.target() else {
            return;
        };
        // The request is made inside the runtime: its timeout needs one.
        let sent = tauri::async_runtime::block_on(async {
            self.request_at(reqwest::Method::POST, &connection, &["v1", "warm"])
                .timeout(Duration::from_secs(2))
                .json(&serde_json::json!({
                    "provider": "speech",
                    "model": model.id(),
                    "keep_warm": true,
                }))
                .send()
                .await
        });
        if let Err(error) = sent {
            log::debug!("ServeMate was not asked to keep speech warm: {error}");
        }
    }

    /// Start Antigravity while the microphone is recording.
    pub async fn warm_antigravity(&self) {
        if let Some(request) = self.request_of(false, reqwest::Method::POST, &["v1", "warm"]) {
            let _ = request
                .timeout(STATUS_TIMEOUT)
                .json(&serde_json::json!({"provider": CloudSpeech::Antigravity.id()}))
                .send()
                .await;
        }
    }

    /// Tells the server a dictation has started, so that what cleans it is
    /// ready when the text arrives: a text model on the server's computer is
    /// loaded and reads the start of the cleanup prompt, which `styling`
    /// settles, while the user speaks. Also sent once at launch. Best
    /// effort: the cleanup itself reports what is wrong.
    pub async fn warm_cleanup(
        &self,
        styling: Styling,
        recording: bool,
        practice: Option<PracticeRound>,
    ) {
        let Some(target) = self.cleanup_target() else {
            return;
        };
        let body = target.warm_request(styling, recording, practice);
        self.warm_target(&target, body).await;
    }

    pub(crate) fn can_read_ahead(&self) -> bool {
        self.cleanup_target()
            .is_some_and(|target| target.read_ahead_model().is_some())
    }

    /// Has this computer's own text model read ahead the start of the
    /// prompt that will clean a dictation, while the user still speaks:
    /// `prompt_start` gives it for the cleanup model in use, from the words
    /// settled so far. The words never leave this computer, nor reach a chat
    /// provider. Blocks for the short request, which the server answers
    /// before it reads. Best effort, like [`Self::warm_cleanup`].
    pub fn read_ahead_cleanup(&self, prompt_start: impl FnOnce(CleanupModel) -> Option<String>) {
        let Some(target) = self.cleanup_target() else {
            return;
        };
        let Some(prompt) = target.read_ahead_model().and_then(prompt_start) else {
            return;
        };
        let mut body = target.warm_body();
        body["prompt"] = prompt.into();
        // The request is made inside the runtime: its timeout needs one.
        let sent = tauri::async_runtime::block_on(async {
            self.request_at(reqwest::Method::POST, &target.connection, &["v1", "warm"])
                .timeout(Duration::from_secs(2))
                .json(&body)
                .send()
                .await
        });
        if let Err(error) = sent {
            log::debug!("The cleanup model was not asked to read ahead: {error}");
        }
    }

    /// Prepare only the chosen provider. No request, selection, window text
    /// or vocabulary is available to this call.
    pub(crate) async fn warm_write(&self, consented: &str) {
        let Some(target) = self.writing_target() else {
            return;
        };
        if target.offer.provider != consented {
            return;
        }
        // Codex and Antigravity can start the program without reserving
        // a dictation session or giving it any writing instructions.
        let mut body = target.warm_body();
        if target.result && consented == "claude_code" {
            body["result_instructions"] = talkmate_core::write::FORM_INSTRUCTIONS.into();
        } else if consented == "claude_code" {
            // A legacy plain-text session would displace dictation's process.
            return;
        } else if target.is_api() {
            body["preconnect"] = true.into();
        }
        self.warm_target(&target, body).await;
    }

    async fn warm_target(&self, target: &ServerCleanupTarget, body: serde_json::Value) {
        let sent = self
            .request_at(reqwest::Method::POST, &target.connection, &["v1", "warm"])
            .timeout(STATUS_TIMEOUT)
            .json(&body)
            .send()
            .await;
        if let Err(error) = sent {
            log::debug!("ServeMate was not told to prepare the text provider: {error}");
        }
    }

    /// Tells the server in use where a dictation goes, so its owner can
    /// choose a category for the app and website there: each by its id and
    /// name (a website by its host name only), with TalkMate's guess. Best
    /// effort.
    pub async fn note_places(&self, destination: &Destination) {
        for place in destination.places() {
            let guess = place.guess().unwrap_or_default();
            let Some(request) = self.request(reqwest::Method::POST, &["v1", "places"]) else {
                return;
            };
            let sent = request
                .timeout(STATUS_TIMEOUT)
                .json(&serde_json::json!({
                    "id": place.id,
                    "name": place.name,
                    "guess": guess.id(),
                }))
                .send()
                .await;
            if let Err(error) = sent {
                log::debug!("ServeMate was not told where a dictation goes: {error}");
            }
        }
    }

    pub(crate) fn set_writing_provider(&self, provider: Option<String>) {
        self.state().writing_provider = provider;
    }

    pub(crate) fn can_write(&self) -> bool {
        let Some(target) = self.target() else {
            return false;
        };
        let state = self.state();
        state.status.as_ref().is_some_and(|(source, status)| {
            *source == target
                && status
                    .writing_provider(state.writing_provider.as_deref())
                    .is_some()
        })
    }

    /// Remember only this computer's own connection, never a paired account.
    pub(crate) fn changed_writing_provider(&self) -> Option<String> {
        let mut state = self.state();
        let (_, status) = state.status.as_ref()?;
        if status.linked {
            return None;
        }
        let previous = state.writing_provider.as_deref();
        let id = &status.writing_provider(previous)?.id;
        if previous == Some(id.as_str()) {
            return None;
        }
        let id = id.clone();
        state.writing_provider = Some(id.clone());
        Some(id)
    }

    pub(crate) fn writing_target(&self) -> Option<ServerCleanupTarget> {
        self.writing_targets().into_iter().next()
    }

    /// Resolve against one snapshot. Legacy servers may offer a chat provider
    /// without listing models, in which case it runs its own default.
    fn writing_targets(&self) -> Vec<ServerCleanupTarget> {
        let planned = self.plan();
        let Some(connection) = self.connection_for(&planned).ok().flatten() else {
            return vec![];
        };
        let state = self.state();
        let Some((_, status)) = state
            .status
            .as_ref()
            .filter(|(source, _)| *source == connection)
        else {
            return vec![];
        };
        let Some(provider) = status.writing_provider(state.writing_provider.as_deref()) else {
            return vec![];
        };
        let ids: Vec<_> = provider.models.iter().map(|m| m.id.clone()).collect();
        let models = talkmate_core::rewrite::writing_models(
            &provider.id,
            &ids,
            provider.default_model.as_deref(),
        );
        let mut offer = status
            .cleanup
            .clone()
            .filter(|c| c.provider == provider.id)
            .unwrap_or_else(|| CleanupInUse {
                provider: provider.id.clone(),
                kind: ProviderKind::Chat,
                ready: true,
                writing_style: provider.writing_style,
                model: provider.default_model.clone(),
            });
        let mut targets = Vec::new();
        for model in models
            .into_iter()
            .map(Some)
            .chain(ids.is_empty().then(|| offer.model.clone()))
        {
            offer.model = model;
            targets.push(ServerCleanupTarget {
                connection: connection.clone(),
                planned: planned.clone(),
                offer: offer.clone(),
                unavailable: None,
                result: provider.result,
                prompts: status.prompts.clone(),
                template: None,
            });
        }
        targets
    }

    pub(crate) fn writing_alternative(
        &self,
        first: &ServerCleanupTarget,
    ) -> Option<ServerCleanupTarget> {
        let mut targets = self.writing_targets().into_iter();
        if targets.next().as_ref() != Some(first) {
            return None;
        }
        targets.next()
    }

    /// What cleans this dictation, when something is chosen on the server
    /// and ready.
    pub fn cleanup_target(&self) -> Option<ServerCleanupTarget> {
        self.configured_cleanup()
            .filter(|target| target.unavailable.is_none())
    }

    /// Retain an unavailable cloud choice so dictation can try local cleanup.
    pub(crate) fn configured_cleanup(&self) -> Option<ServerCleanupTarget> {
        let planned = self.plan();
        let connection = match &planned {
            Planned::Paired(paired) => paired.clone(),
            Planned::Own => self.own_server()?,
        };
        let state = self.state();
        let (source, status) = state.status.as_ref()?;
        if source != &connection {
            return None;
        }
        let offer = status.cleanup.clone()?;
        let provider = status.text.iter().find(|p| p.id == offer.provider);
        let unavailable = (!offer.ready).then(|| {
            provider
                .and_then(|p| p.problem.as_deref())
                .map(ServerProblem::reported)
                .unwrap_or(ServerProblem::NotReady)
        });
        let result = offer.kind == ProviderKind::Chat && provider.is_some_and(|p| p.result);
        let template = status
            .models
            .iter()
            .find(|card| Some(&card.id) == offer.model.as_ref() && card.id.starts_with("custom-"))
            .and_then(|card| card.template.clone());
        let mut target = ServerCleanupTarget {
            connection,
            planned,
            offer,
            unavailable,
            result,
            prompts: status.prompts.clone(),
            template,
        };
        // The owner choosing an API is not consent from this device to
        // spend credits on separate cleanup. Settings shows the local fallback.
        if target.is_api() && matches!(target.planned, Planned::Paired(_)) {
            target.unavailable = Some(ServerProblem::NotReady);
        }
        Some(target)
    }

    /// Only installed models on this computer qualify. No change to the server's
    /// selection and no second cloud request, even when paired.
    pub(crate) async fn local_cleanup_target(&self) -> Option<ServerCleanupTarget> {
        let connection = self.own_server()?;
        let cached = self
            .state()
            .status
            .as_ref()
            .filter(|(source, _)| source == &connection)
            .map(|(_, status)| status.clone());
        let status = match cached {
            Some(status) => status,
            None => {
                let response = self
                    .request_at(reqwest::Method::GET, &connection, &["v1", "status"])
                    .timeout(Duration::from_secs(1))
                    .send()
                    .await
                    .ok()?;
                read_status(&response.error_for_status().ok()?.text().await.ok()?, false).ok()?
            }
        };
        let selected = status
            .cleanup
            .as_ref()
            .filter(|c| c.kind == ProviderKind::Completion)
            .and_then(|c| c.model.as_deref());
        let card = status
            .models
            .iter()
            .filter(|m| {
                m.kind == ModelKind::Text
                    && m.installed
                    && if m.id.starts_with("custom-") {
                        selected == Some(m.id.as_str()) && m.template.is_some()
                    } else {
                        serde_json::from_value::<CleanupModel>(m.id.as_str().into()).is_ok()
                    }
            })
            .max_by_key(|m| {
                (
                    Some(m.id.as_str()) == selected,
                    m.recommended,
                    m.writing_style,
                )
            })?;
        Some(ServerCleanupTarget {
            connection,
            planned: Planned::Own,
            unavailable: None,
            result: false,
            prompts: Default::default(),
            template: card.template.clone(),
            offer: CleanupInUse {
                provider: "local".into(),
                kind: ProviderKind::Completion,
                model: Some(card.id.clone()),
                ready: true,
                writing_style: card.writing_style,
            },
        })
    }

    /// Waits for `request`, unless `check` fails first: a cancelled
    /// dictation ends the wait at once, which also drops the request, and
    /// the server stops working on a request that was dropped.
    fn wait<T>(
        &self,
        request: impl std::future::Future<Output = Result<T, ServerError>>,
        check: impl Fn() -> Result<()>,
    ) -> Result<T> {
        tauri::async_runtime::block_on(async {
            tokio::pin!(request);
            loop {
                tokio::select! {
                    reply = &mut request => return Ok(reply?),
                    _ = tokio::time::sleep(CANCELLATION_POLL_INTERVAL) => check()?,
                }
            }
        })
    }

    /// A separate, bounded background turn. Only a still-selected chat
    /// provider can judge terms. The local completion models clean speech.
    pub(crate) async fn review_vocabulary(
        &self,
        target: &ServerCleanupTarget,
        terms: &[&str],
    ) -> Option<String> {
        use talkmate_core::vocabulary::learning::{MAX_CANDIDATES, REVIEW_INSTRUCTIONS};
        if terms.is_empty()
            || terms.len() > MAX_CANDIDATES
            || !target.is_chat()
            || self.cleanup_target().as_ref() != Some(target)
        {
            return None;
        }
        let input = serde_json::to_string(terms).ok()?;
        let turn = ChatTurn {
            instructions: REVIEW_INSTRUCTIONS,
            input: &input,
        };
        let budget = Duration::from_secs(8);
        tokio::time::timeout(budget, self.generate_text(target, &turn, budget))
            .await
            .ok()?
            .ok()
    }

    /// A writing request stays on its original connection and provider.
    pub(crate) async fn write_text(
        &self,
        target: &ServerCleanupTarget,
        turn: &ChatTurn<'_>,
        budget: Duration,
    ) -> Result<String, ServerError> {
        self.still_writes(target)?;
        self.text_reply(target, turn, budget, ChatRoute::WriteText)
            .await
    }

    /// One Write for me reply as the `result` form, from the same provider
    /// as [`Self::write_text`]. Only a provider its server says fills in
    /// the form is asked: a server that does not know the form never gets
    /// a request written for it. A form that fails is not asked for again,
    /// as the form or as text.
    pub(crate) async fn write_form(
        &self,
        target: &ServerCleanupTarget,
        turn: &ChatTurn<'_>,
        budget: Duration,
    ) -> Result<Form, ServerError> {
        #[derive(Deserialize)]
        struct Generated {
            result: Form,
            usage: Option<TokenUsage>,
        }
        self.still_writes(target)?;
        if !target.result {
            return Err(ServerError::new(
                ServerProblem::Incompatible,
                "the provider does not fill in the result form",
            ));
        }
        let generated: Generated = self
            .chat_reply(target, turn, budget, ChatRoute::WriteForm)
            .await?;
        let written = format!("{}{}", generated.result.text, generated.result.reason);
        self.record_usage(CloudUsage::cleanup(
            &target.offer.provider,
            target.offer.model.as_deref(),
            generated.usage,
            turn.instructions,
            turn.input,
            &written,
        ));
        Ok(generated.result)
    }

    /// Recheck the connection and model before sending any text, including a retry.
    fn still_writes(&self, target: &ServerCleanupTarget) -> Result<(), ServerError> {
        if !self.writing_targets().contains(target) {
            return Err(ServerError::new(
                ServerProblem::NotReady,
                "The model that writes changed",
            ));
        }
        Ok(())
    }

    /// One model reply from a chat provider on the server.
    async fn generate_text(
        &self,
        target: &ServerCleanupTarget,
        turn: &ChatTurn<'_>,
        budget: Duration,
    ) -> Result<String, ServerError> {
        self.text_reply(target, turn, budget, ChatRoute::Cleanup)
            .await
    }

    async fn text_reply(
        &self,
        target: &ServerCleanupTarget,
        turn: &ChatTurn<'_>,
        budget: Duration,
        route: ChatRoute,
    ) -> Result<String, ServerError> {
        #[derive(Deserialize)]
        struct Generated {
            text: String,
            usage: Option<TokenUsage>,
        }
        let generated: Generated = self.chat_reply(target, turn, budget, route).await?;
        self.record_usage(CloudUsage::cleanup(
            &target.offer.provider,
            target.offer.model.as_deref(),
            generated.usage,
            turn.instructions,
            turn.input,
            &generated.text,
        ));
        Ok(generated.text)
    }

    /// Sends one turn to the chat provider of `target` and reads the reply.
    async fn chat_reply<T: for<'de> Deserialize<'de>>(
        &self,
        target: &ServerCleanupTarget,
        turn: &ChatTurn<'_>,
        budget: Duration,
        route: ChatRoute,
    ) -> Result<T, ServerError> {
        let path: &[&str] = match route {
            ChatRoute::Cleanup | ChatRoute::WriteText => &["v1", "text"],
            ChatRoute::WriteForm => &["v1", "text", "result"],
        };
        let body = serde_json::json!({
            "provider": target.offer.provider,
            "model": target.offer.model,
            "instructions": turn.instructions,
            "input": turn.input,
        });
        let request = |connection: &Connection| {
            self.request_at(reqwest::Method::POST, connection, path)
                .timeout(budget)
                .json(&body)
        };
        // The provider may already have handled a turn whose reply was lost.
        // Only subscription cleanup may retry on a restarting local server.
        // On paired connections ask() handles disconnects without replay.
        let local_write = matches!(target.planned, Planned::Own)
            && matches!(route, ChatRoute::WriteText | ChatRoute::WriteForm);
        if target.is_api() || local_write {
            read(request(&target.connection).send().await.map_err(not_sent)?).await
        } else {
            self.ask(&target.planned, request).await
        }
    }

    /// What one of the server's own text models writes after `prompt`: a
    /// reply that mostly copies `draft`, which lets the server write it faster.
    async fn complete_text(
        &self,
        planned: &Planned,
        model: &str,
        prompt: &str,
        draft: &str,
        max_tokens: usize,
        budget: Duration,
    ) -> Result<ServerCompletion, ServerError> {
        let body = serde_json::json!({
            "model": model,
            "prompt": prompt,
            "max_tokens": max_tokens,
            "stop": [CleanupPrompt::TURN_END_MARKER],
            "draft": draft,
        });
        self.ask(planned, |connection| {
            self.request_at(reqwest::Method::POST, connection, &["v1", "completions"])
                .timeout(budget)
                .json(&body)
        })
        .await
    }
}

/// What one decode asks of a speech model.
#[derive(Debug, Clone, Copy, Default)]
pub struct SpeechOptions<'a> {
    /// The language spoken; the model detects it when `None`.
    pub language: Option<&'a str>,
    /// Terms the model should expect, most important first.
    pub vocabulary: &'a [String],
    /// Also return when each token was spoken.
    pub token_times: bool,
}

#[derive(Deserialize)]
struct CloudSpeechReply {
    text: String,
    /// Gemini's token counts, which it prices a recording by.
    usage: Option<TokenUsage>,
}

fn check_cloud_length(samples: &[f32]) -> Result<()> {
    anyhow::ensure!(
        samples.len() <= 20 * 60 * crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize,
        "Cloud recordings can be up to 20 minutes long"
    );
    Ok(())
}

fn speech_request(
    model: &SpeechModel,
    samples: &[f32],
    options: &SpeechOptions<'_>,
) -> serde_json::Value {
    serde_json::json!({
        "model": model.id(),
        "audio": pcm16_base64(samples),
        "language": options.language,
        "vocabulary": options.vocabulary,
        "token_times": options.token_times,
    })
}

/// `samples` as 16-bit audio in base64, half the size of the floats.
fn pcm16_base64(samples: &[f32]) -> String {
    base64::engine::general_purpose::STANDARD.encode(pcm16(samples))
}
pub(crate) fn pcm16(samples: &[f32]) -> Vec<u8> {
    samples
        .iter()
        .flat_map(|sample| ((sample.clamp(-1.0, 1.0) * f32::from(i16::MAX)) as i16).to_le_bytes())
        .collect()
}

/// Reads a server's events as they arrive: text that may be cut anywhere.
#[derive(Default)]
struct EventReader {
    unread: Vec<u8>,
}

/// An event of a server's stream that the app reads.
#[derive(Debug, PartialEq, Eq)]
enum ServerEvent {
    /// The server's status, as it sent it.
    Status(String),
    /// This device was disconnected: its key no longer works.
    Disconnected,
}

impl EventReader {
    /// Takes the next piece of the stream and returns the events it
    /// completes.
    fn push(&mut self, chunk: &[u8]) -> Vec<ServerEvent> {
        self.unread.extend_from_slice(chunk);
        let mut statuses = Vec::new();
        // A blank line ends an event.
        while let Some(end) = self.unread.windows(2).position(|pair| pair == b"\n\n") {
            let event: Vec<u8> = self.unread.drain(..end + 2).collect();
            let event = String::from_utf8_lossy(&event);
            let field = |name: &str| {
                event
                    .lines()
                    .find_map(|line| line.strip_prefix(name))
                    .map(|value| value.trim_start().to_string())
            };
            match field("event:").as_deref() {
                Some("status") => statuses.extend(field("data:").map(ServerEvent::Status)),
                Some("disconnected") => statuses.push(ServerEvent::Disconnected),
                _ => {}
            }
        }
        statuses
    }
}

/// A server model's reply and why it ended: `stop`, `length` or `context`.
#[derive(Deserialize)]
struct ServerCompletion {
    text: String,
    finish: String,
}

/// A request that got no reply. One that only took too long is not sent
/// again; a server that did not answer at all may be starting.
/// How long a paired computer may take over `samples` of audio before this
/// computer's own models take the dictation: a loaded model answers a
/// 30-second window in well under a second, so this is room for a slow one
/// and no more.
fn paired_speech_budget(samples: usize) -> Duration {
    let audio = Duration::from_secs_f64(
        samples as f64 / f64::from(crate::audio_toolkit::constants::ASR_SAMPLE_RATE),
    );
    (Duration::from_secs(5) + audio / 2).min(SPEECH_BUDGET)
}

fn not_sent(error: reqwest::Error) -> ServerError {
    if error.is_timeout() && !error.is_connect() {
        return ServerError::new(
            ServerProblem::TooSlow,
            "TalkMate's models took too long to answer",
        );
    }
    ServerError::new(
        ServerProblem::Unreachable,
        format!("ServeMate did not answer: {error}"),
    )
}

/// The status in one event of a server's stream, when the server speaks
/// the interface this app does. `linked` says whether it is another
/// computer's server.
fn read_status(said: &str, linked: bool) -> Result<AiModelsStatus, ServerError> {
    #[derive(Deserialize)]
    struct Interface {
        version: String,
        api: u32,
        #[serde(default)]
        own_instructions: std::collections::HashMap<String, String>,
        #[serde(default)]
        instructions: std::collections::HashMap<String, Option<String>>,
        /// The chat instructions the server has in use (see
        /// `talkmate_core::cleanup::chat_instructions`).
        #[serde(default)]
        chat_instructions: Option<serde_json::Value>,
    }
    let unreadable = |error: serde_json::Error| {
        ServerError::new(
            ServerProblem::Incompatible,
            format!("the status is not a ServeMate's: {error}"),
        )
    };
    let interface: Interface = serde_json::from_str(said).map_err(unreadable)?;
    if interface.api != API_VERSION {
        return Err(ServerError::new(
            ServerProblem::Incompatible,
            format!(
                "ServeMate {} speaks another version of the interface",
                interface.version
            ),
        ));
    }
    let mut status: AiModelsStatus = serde_json::from_str(said).map_err(unreadable)?;
    status.prompts = talkmate_core::cleanup::chat::ServerPrompts::new(
        interface.own_instructions,
        interface
            .instructions
            .into_iter()
            .filter_map(|(key, value)| value.map(|_| key))
            .collect(),
    );
    // This computer's server checked the signature of the list its words
    // came in. Another computer's words are not taken.
    if let Some(words) = interface.chat_instructions.filter(|_| !linked) {
        talkmate_core::cleanup::chat_instructions::use_remote(&words.to_string());
    }
    status.linked = linked;
    status.mark_talkmates_models();
    Ok(status)
}

async fn read<T: for<'de> Deserialize<'de>>(response: reqwest::Response) -> Result<T, ServerError> {
    if !response.status().is_success() {
        return Err(failure(response).await);
    }
    response.json().await.map_err(|error| {
        ServerError::new(
            ServerProblem::Incompatible,
            format!("the answer is not a ServeMate's: {error}"),
        )
    })
}

/// Where a server keeps what TalkMate tells it about itself.
const APP_REGISTRATION_PATH: [&str; 3] = ["v1", "apps", "talkmate"];

/// What TalkMate tells a server about itself: its name, and the settings it
/// changes there, which the server's page names.
fn app_registration() -> serde_json::Value {
    serde_json::json!({
        "name": "TalkMate",
        "controls": [
            { "kind": "speech", "label": "Speech model" },
            { "kind": "cleanup", "label": "Cleanup model" },
            { "kind": "dictation", "label": "Dictation settings" },
        ],
    })
}

/// Sends `request`, to [`APP_REGISTRATION_PATH`], with
/// [`app_registration`]. Saying it again changes nothing. Whether the server
/// answered: a server older than its list of apps refuses it, and that is
/// an answer too.
async fn introduce(request: reqwest::RequestBuilder) -> bool {
    let sent = request
        .timeout(STATUS_TIMEOUT)
        .json(&app_registration())
        .send()
        .await;
    match sent {
        Ok(response) => {
            if !response.status().is_success() {
                log::debug!(
                    "ServeMate did not keep TalkMate's name: {}",
                    response.status()
                );
            }
            true
        }
        Err(error) => {
            log::debug!("TalkMate's name was not sent to ServeMate: {error}");
            false
        }
    }
}

/// The server's `{"error": {"problem", "message"}}`, as this app names it.
async fn failure(response: reqwest::Response) -> ServerError {
    #[derive(Deserialize)]
    struct Body {
        error: Detail,
    }
    #[derive(Deserialize)]
    struct Detail {
        problem: String,
        message: String,
    }
    let status = response.status();
    match response.json::<Body>().await {
        Ok(body) => ServerError::new(
            ServerProblem::reported(&body.error.problem),
            body.error.message,
        ),
        Err(_) => ServerError::new(
            ServerProblem::Incompatible,
            format!("the address answered {status}, not as a ServeMate"),
        ),
    }
}

enum ChatRoute {
    Cleanup,
    WriteText,
    WriteForm,
}

/// What one dictation needs to clean its text on the server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerCleanupTarget {
    template: Option<[String; 2]>,
    prompts: talkmate_core::cleanup::chat::ServerPrompts,
    connection: Connection,
    /// The server this cleanup was planned for: its offer is that server's.
    planned: Planned,
    pub(crate) offer: CleanupInUse,
    pub(crate) unavailable: Option<ServerProblem>,
    /// Whether the chat provider fills in Write for me's `result` form, as
    /// the planned server says. Without it, Write for me uses the text
    /// format.
    pub(crate) result: bool,
}

impl ServerCleanupTarget {
    pub fn is_api(&self) -> bool {
        matches!(
            self.offer.provider.as_str(),
            "openai_api" | "gemini_api" | "claude_api"
        )
    }
    fn warm_body(&self) -> serde_json::Value {
        serde_json::json!({
            "provider": self.offer.provider,
            "model": self.offer.model,
        })
    }

    fn warm_request(
        &self,
        styling: Styling,
        recording: bool,
        practice: Option<PracticeRound>,
    ) -> serde_json::Value {
        let mut body = self.warm_body();
        if let Some(model) = self.own_model() {
            body["prompt"] = self
                .template
                .as_ref()
                .map(|t| t[0].clone())
                .unwrap_or_else(|| {
                    CleanupPrompt::rendered_prompt_prefix(model, styling.style, styling.format)
                })
                .into();
        } else if recording && matches!(self.offer.provider.as_str(), "claude_code" | "antigravity")
        {
            let base = talkmate_core::cleanup::chat::instructions(styling.style, styling.format);
            let prompt = self.prompts.adapt(&base, styling.style);
            body["instructions"] = practice::instructions(prompt, practice).into_owned().into();
        } else if recording && self.is_api() {
            body["preconnect"] = true.into();
        }
        body
    }

    fn read_ahead_model(&self) -> Option<CleanupModel> {
        if self.planned != Planned::Own {
            return None;
        }
        self.own_model()
            .filter(|model| *model != CleanupModel::Custom)
    }

    /// The cleanup model of TalkMate's that the server runs itself; `None`
    /// when a chat provider cleans, or the model is not one TalkMate knows.
    fn own_model(&self) -> Option<CleanupModel> {
        if self.is_chat() {
            return None;
        }
        let model = self.offer.model.as_deref()?;
        if model.starts_with("custom-") {
            return self.template.is_some().then_some(CleanupModel::Custom);
        }
        serde_json::from_value(model.into()).ok()
    }

    /// Whether a plan's model cleans (ChatGPT, Claude Code), which takes
    /// longer than a model on the server's computer.
    pub fn is_chat(&self) -> bool {
        self.offer.kind == ProviderKind::Chat
    }
}

/// AI Text Cleanup on the ServeMate, for one dictation.
pub struct ServerCleanup {
    pub link: Arc<ServerLink>,
    pub target: ServerCleanupTarget,
    pub practice: Option<PracticeRound>,
    /// Untrusted background for the chat model's final message only.
    pub conversation: String,
    /// Optional spellings for chat, separate from the words cleanup must keep.
    pub screen_hints: Vec<String>,
    /// Ends the cleanup when the dictation is cancelled or its time is up.
    pub cancellation: CleanupCancellation,
    /// When the dictation's time for cleanup is up, all passes together.
    pub until: Instant,
}

impl ServerCleanup {
    /// The time left for this dictation's cleanup.
    fn budget(&self) -> Result<Duration> {
        let left = self.until.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(crate::cleanup::cancellation::CleanupDeadlineExceeded.into());
        }
        Ok(left)
    }

    /// One turn of one of the server's own text models. The server writes the
    /// whole reply; where this app would have stopped the model is found in
    /// the reply afterwards.
    fn complete(&self, mut turn: ModelTurn<'_>) -> Result<Completion> {
        let reply = self.link.wait(
            self.link.complete_text(
                &self.target.planned,
                self.target
                    .offer
                    .model
                    .as_deref()
                    .ok_or_else(|| anyhow::anyhow!("No cleanup model selected"))?,
                turn.prompt,
                turn.draft_source,
                reply_token_limit(estimated_tokens(turn.reply_source)),
                self.budget()?,
            ),
            || self.cancellation.check(),
        )?;
        let resumed_at = reply
            .text
            .char_indices()
            .map(|(start, character)| start + character.len_utf8())
            .find(|end| turn.stop.resumed(&reply.text[..*end]));
        Ok(match (resumed_at, reply.finish.as_str()) {
            (Some(end), _) => Completion::Finished(reply.text[..end].to_string()),
            (None, "stop") => Completion::Finished(reply.text),
            (None, "length") => Completion::RanOn,
            (None, _) => Completion::ContextLimit,
        })
    }
}

/// About how many tokens `text` is, erring high: English runs near four
/// characters a token, and a limit built on this must not cut a reply short.
fn estimated_tokens(text: &str) -> usize {
    text.chars().count() / 3 + 1
}

impl CleanupProvider for ServerCleanup {
    fn clean(
        &self,
        text: &str,
        styling: Styling,
        vocabulary: &[String],
        context: Option<&CursorCleanupContext>,
    ) -> Result<CleanupResult> {
        let Styling { style, format } = styling;
        if self.target.is_chat() {
            return talkmate_core::cleanup::chat::clean_with_conversation(
                text,
                &ChatCleanupSettings {
                    style,
                    format,
                    vocabulary,
                },
                context,
                &self.conversation,
                &self.screen_hints,
                &mut |turn| {
                    let prompt = self.target.prompts.adapt(turn.instructions, style);
                    let instructions = practice::instructions(prompt, self.practice);
                    let turn = ChatTurn {
                        instructions: &instructions,
                        ..turn
                    };
                    let budget = self.budget()?;
                    self.link
                        .wait(self.link.generate_text(&self.target, &turn, budget), || {
                            self.cancellation.check()
                        })
                },
            );
        }
        // One of TalkMate's own cleanup models, run by the server.
        let model = self.target.own_model().ok_or_else(|| {
            anyhow::anyhow!("the server's cleanup model is not one of TalkMate's")
        })?;
        clean(
            text,
            &CleanupSettings {
                model,
                template: self
                    .target
                    .template
                    .as_ref()
                    .map(|t| (t[0].as_str(), t[1].as_str())),
                style,
                format,
                vocabulary,
            },
            context,
            &mut |turn| self.complete(turn),
        )
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::server_status::tests::{speech_model, status};

    /// Keeps a key in memory.
    #[derive(Default)]
    struct Kept(Mutex<Option<String>>);
    impl KeyVault for Arc<Kept> {
        fn load(&self) -> Result<Option<String>> {
            Ok(self.0.lock().unwrap().clone())
        }
        fn store(&self, key: &str) -> Result<()> {
            *self.0.lock().unwrap() = Some(key.into());
            Ok(())
        }
        fn clear(&self) -> Result<()> {
            *self.0.lock().unwrap() = None;
            Ok(())
        }
    }

    fn at(address: &str) -> Connection {
        Connection {
            address: address.into(),
            key: None,
            pin: None,
        }
    }

    /// A link whose own server answers at `own`.
    fn link(own: Option<&str>) -> ServerLink {
        link_to(own.map(at))
    }

    /// A link whose own server is `own`, for tests that talk to a real one.
    pub(crate) fn link_to(own: Option<Connection>) -> ServerLink {
        ServerLink::load(
            Box::new(Arc::new(Kept::default())),
            Box::new(move || own.clone()),
            None,
        )
    }

    pub(crate) fn cleanup_link(address: &str, status: AiModelsStatus) -> Arc<ServerLink> {
        let link = link(Some(address));
        link.state().status = Some((at(address), status));
        Arc::new(link)
    }

    fn pairing() -> Pairing {
        Pairing {
            server: "9f2c".into(),
            fingerprint: Fingerprint([7; 32]),
            device: "QhyB".into(),
            computer: "Anshy's PC".into(),
            port: 47800,
            hosts: vec!["192.168.1.20".into()],
        }
    }

    fn paired_at(host: &str) -> Connection {
        Connection {
            address: format!("https://{host}:47800"),
            key: Some("tmd_key".into()),
            pin: Some(Fingerprint([7; 32])),
        }
    }

    /// A server on this computer for one test: each connection gets `body`
    /// as its JSON answer, or, without one, no answer at all for a while.
    /// Returns its port.
    pub(crate) fn stub_server(body: Option<String>) -> u16 {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                let mut request = [0u8; 4096];
                let _ = stream.read(&mut request);
                match &body {
                    Some(body) => {
                        let _ = write!(
                            stream,
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                    }
                    None => std::thread::sleep(Duration::from_secs(5)),
                }
            }
        });
        port
    }

    /// What a server says of itself when it has chosen `speech`.
    pub(crate) fn status_saying(speech: &str) -> String {
        let mut said =
            serde_json::to_value(status(serde_json::json!({ "speech": speech }))).unwrap();
        said["version"] = "0.1.0".into();
        said["api"] = API_VERSION.into();
        said.to_string()
    }

    /// Pairs `link` with [`pairing`], answering at `host`.
    pub(crate) fn pair(link: &ServerLink, host: &str) {
        link.link(pairing(), "tmd_key".into(), host.into()).unwrap();
    }

    #[test]
    fn only_a_failure_that_can_pass_may_recover() {
        let error = |code: &str| {
            anyhow::Error::from(ServerError::new(ServerProblem::reported(code), "no"))
                .context("a window")
        };
        assert!(may_recover(&error("upstream")));
        for code in [
            "wrong_key",
            "usage_limit",
            "not_signed_in",
            "not_installed",
            "unknown_model",
        ] {
            assert!(!may_recover(&error(code)), "{code}");
        }
        for (problem, recovers) in [
            (ServerProblem::Unreachable, true),
            (ServerProblem::TooSlow, true),
            (ServerProblem::LeftPaired, false),
            (ServerProblem::Incompatible, false),
        ] {
            let error = ServerError::new(problem, "no").into();
            assert_eq!(may_recover(&error), recovers, "{problem:?}");
        }
        assert!(!may_recover(&anyhow::anyhow!("Dictation cancelled")));
    }

    #[test]
    fn codex_uses_this_computers_server_even_while_paired() {
        let port = stub_server(Some(r#"{"text":"Astra heard this."}"#.into()));
        let link = link(Some(&format!("http://127.0.0.1:{port}")));
        pair(&link, "192.168.1.20");
        let reply = tauri::async_runtime::block_on(link.dictate_with_plan(
            CloudSpeech::Codex,
            &[0.1, 0.2],
            "Transcribe.".into(),
        ))
        .unwrap();
        assert_eq!(reply, "Astra heard this.");
        assert!(matches!(link.plan(), Planned::Paired(_)));
    }

    #[test]
    fn antigravity_dictation_only_sends_audio_to_this_computer() {
        let (port, requests) = recording_server("429 Too Many Requests", "");
        let link = link(Some(&format!("http://127.0.0.1:{port}")));
        pair(&link, "192.168.1.20");
        let result = tauri::async_runtime::block_on(link.dictate_with_plan(
            CloudSpeech::Antigravity,
            &[0.1],
            "Transcribe.".into(),
        ));
        assert!(result.is_err());
        // Pairing also asks the local server to unload its models.
        let sent = requests
            .try_iter()
            .find(|request| request.starts_with("POST /v1/antigravity/dictate "))
            .unwrap();
        assert!(sent.contains(r#""instructions":"Transcribe.""#));
        assert!(sent.contains(r#""audio":"#));
    }

    #[test]
    fn codex_blank_reply_never_reaches_the_cursor() {
        let port = stub_server(Some(r#"{"text":"  "}"#.into()));
        let link = link(Some(&format!("http://127.0.0.1:{port}")));
        let err = tauri::async_runtime::block_on(link.dictate_with_plan(
            CloudSpeech::Codex,
            &[0.0],
            "Transcribe.".into(),
        ))
        .unwrap_err();
        assert!(err.is::<crate::asr::NoSpeech>());
    }

    /// `answer` from a paired computer, asked to transcribe with its API:
    /// the result, and what it was sent.
    fn paired_api_speech(answer: &'static str) -> (Result<String>, String, ServerLink) {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let (address, fingerprint, mut heard) =
            runtime.block_on(crate::server_pin::tests::tls_server(answer));
        // This computer's own server must not be asked: nothing answers.
        let link = link(Some("http://127.0.0.1:9"));
        let at_stub = Pairing {
            port: address.rsplit(':').next().unwrap().parse().unwrap(),
            fingerprint,
            ..pairing()
        };
        link.link(at_stub, "tmd_secret".into(), "127.0.0.1".into())
            .unwrap();
        let mut said = status(serde_json::json!({
            "cloud": {"speech": "gemini_api", "smart": false}
        }));
        said.linked = true;
        let result = runtime.block_on(link.api_speech(
            CloudSpeech::GeminiApi,
            &[0.1, 0.2],
            &selection_of(Some(&said)).cloud,
            &ApiSpeechOptions::default(),
        ));
        let sent = heard.try_recv().unwrap_or_default();
        (result, String::from_utf8(sent).unwrap(), link)
    }

    #[test]
    fn cloud_speech_counts_usage_even_when_nothing_was_heard() {
        let link = link(None);
        let (send, received) = std::sync::mpsc::channel();
        link.on_usage(move |row| send.send(row).unwrap());
        let reply = serde_json::from_str(r#"{"text":"  "}"#).unwrap();
        let smart = crate::server_status::CloudSettings {
            smart: true,
            ..Default::default()
        };
        let error = link
            .finish_cloud_speech(CloudSpeech::GeminiApi, &smart, 16000, reply)
            .unwrap_err();
        assert!(error.is::<crate::asr::NoSpeech>());
        let usage = serde_json::to_value(received.try_recv().unwrap()).unwrap();
        assert_eq!(usage["activity"], "combined");
        assert_eq!(usage["audio_ms"], 1000);
        assert!(received.try_recv().is_err());
    }

    #[test]
    fn a_paired_computers_api_transcribes_over_its_pinned_connection() {
        let (result, sent, _) = paired_api_speech(r#"{"text":"Heard there."}"#);
        assert_eq!(result.unwrap(), "Heard there.");
        assert!(sent.starts_with("POST /v1/api/gemini_api/dictate "));
        assert!(sent.contains("Bearer tmd_secret"));
        assert!(sent.contains(r#""smart":false"#));
    }

    #[test]
    fn a_paired_computer_that_refuses_its_api_stays_in_use() {
        let (result, _, link) = paired_api_speech(
            "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: 53\r\nConnection: close\r\n\r\n{\"error\":{\"problem\":\"owner_only\",\"message\":\"Denied\"}}",
        );
        // An error like any other: the recording is kept for Retry.
        let error = result.unwrap_err();
        assert_eq!(error.to_string(), "Denied");
        assert!(!left_paired(&error));
        assert!(matches!(link.plan(), Planned::Paired(_)));
    }

    fn pair_at_closed_port(link: &ServerLink) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        link.link(
            Pairing { port, ..pairing() },
            "tmd_key".into(),
            "127.0.0.1".into(),
        )
        .unwrap();
        drop(listener);
    }

    async fn silent_peer(link: &ServerLink) -> tokio::sync::mpsc::UnboundedReceiver<Vec<u8>> {
        let (address, fingerprint, heard) = crate::server_pin::tests::tls_server("").await;
        let port = address.rsplit(':').next().unwrap().parse().unwrap();
        link.link(
            Pairing {
                port,
                fingerprint,
                ..pairing()
            },
            "tmd_key".into(),
            "127.0.0.1".into(),
        )
        .unwrap();
        heard
    }

    #[tokio::test]
    async fn changing_computers_cancels_the_wait_for_event_headers() {
        let link = link(None);
        let mut heard = silent_peer(&link).await;
        let target = link.target().unwrap();
        let leave = async {
            assert!(heard.recv().await.unwrap().starts_with(b"GET /v1/events "));
            link.unlink().unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            let (result, ()) = tokio::join!(link.follow_one(&target, &|| {}), leave);
            result.unwrap();
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn api_speech_is_redone_here_once_the_paired_computer_is_left() {
        let mut said = status(serde_json::json!({ "cloud": {"speech": "openai_api"} }));
        said.linked = true;
        let cloud = selection_of(Some(&said)).cloud;
        let options = ApiSpeechOptions::default();
        let gone = link(Some("http://127.0.0.1:9"));
        pair_at_closed_port(&gone);
        let ask = || gone.api_speech(CloudSpeech::OpenaiApi, &[0.1], &cloud, &options);
        assert!(left_paired(&ask().await.unwrap_err()));
        // Left before the request: this computer's own API is not used.
        assert_eq!(gone.plan(), Planned::Own);
        assert!(left_paired(&ask().await.unwrap_err()));

        let silent = link(Some("http://127.0.0.1:9"));
        let mut heard = silent_peer(&silent).await;
        let leave = async {
            assert!(heard
                .recv()
                .await
                .unwrap()
                .starts_with(b"POST /v1/api/openai_api/dictate "));
            silent.unlink().unwrap();
        };
        tokio::time::timeout(Duration::from_secs(5), async {
            let (result, ()) = tokio::join!(
                silent.api_speech(CloudSpeech::OpenaiApi, &[0.1], &cloud, &options),
                leave
            );
            assert!(left_paired(&result.unwrap_err()));
        })
        .await
        .unwrap();
    }

    #[test]
    fn keeping_speech_warm_works_from_a_plain_thread() {
        // A dictation wakes the model from a thread of its own, outside any
        // runtime. Nothing answers here; the request only has to be tried.
        let link = link(Some("http://127.0.0.1:9"));
        std::thread::spawn(move || link.keep_speech_warm(&speech_model("fluid_speech_pro")))
            .join()
            .expect("keep-warm does not panic");
    }

    #[test]
    fn a_paired_computer_has_a_bounded_time_for_speech() {
        let second = crate::audio_toolkit::constants::ASR_SAMPLE_RATE as usize;
        assert_eq!(paired_speech_budget(0), Duration::from_secs(5));
        assert_eq!(paired_speech_budget(30 * second), Duration::from_secs(20));
        assert_eq!(paired_speech_budget(3600 * second), SPEECH_BUDGET);
    }

    #[test]
    fn a_request_the_paired_computer_failed_is_not_resent_as_it_was() {
        // Nothing answers at the paired computer's address.
        let link = link(Some("http://127.0.0.1:9"));
        pair_at_closed_port(&link);
        let planned = link.plan();
        let error =
            tauri::async_runtime::block_on(link.ask::<serde_json::Value>(&planned, |connection| {
                link.request_at(reqwest::Method::GET, connection, &["v1", "status"])
            }))
            .unwrap_err();
        assert_eq!(error.problem, ServerProblem::LeftPaired);
        assert!(left_paired(&anyhow::Error::from(error)));
        // It is left: this computer's own server is used from now on.
        assert_eq!(link.target(), Some(at("http://127.0.0.1:9")));
    }

    #[tokio::test]
    async fn a_paired_request_that_times_out_after_the_computer_was_left_is_redone() {
        let link = link(Some("http://127.0.0.1:9"));
        let mut heard = silent_peer(&link).await;
        let planned = link.plan();
        let Planned::Paired(connection) = &planned else {
            panic!("the paired computer is in use");
        };
        let leave = async {
            assert!(heard.recv().await.unwrap().starts_with(b"GET /v1/status "));
            link.failed_at(
                connection,
                &ServerError::new(ServerProblem::Unreachable, "no answer"),
            );
        };
        let ask = link.ask::<serde_json::Value>(&planned, |connection| {
            link.request_at(reqwest::Method::GET, connection, &["v1", "status"])
                .timeout(Duration::from_secs(2))
        });
        tokio::time::timeout(Duration::from_secs(5), async {
            let (result, ()) = tokio::join!(ask, leave);
            assert_eq!(result.unwrap_err().problem, ServerProblem::LeftPaired);
        })
        .await
        .unwrap();
    }

    #[test]
    fn the_paired_computer_gets_its_key_only_from_behind_the_paired_key() {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        let (address, fingerprint, mut heard) =
            runtime.block_on(crate::server_pin::tests::tls_server("{}"));
        let port: u16 = address.rsplit(':').next().unwrap().parse().unwrap();
        let ask = |pinned: Fingerprint| {
            let link = link(Some("http://127.0.0.1:9"));
            let at_stub = Pairing {
                port,
                fingerprint: pinned,
                ..pairing()
            };
            link.link(at_stub, "tmd_secret".into(), "127.0.0.1".into())
                .unwrap();
            let planned = link.plan();
            runtime.block_on(link.ask::<serde_json::Value>(&planned, |connection| {
                link.request_at(reqwest::Method::GET, connection, &["v1", "status"])
            }))
        };
        // Another key: the handshake fails, and nothing is sent.
        let refused = ask(Fingerprint([1; 32])).unwrap_err();
        assert_eq!(refused.problem, ServerProblem::LeftPaired);
        assert!(heard.try_recv().is_err());
        // The paired key: the request, and its key, go through.
        ask(fingerprint).unwrap();
        let request = String::from_utf8(heard.try_recv().unwrap()).unwrap();
        assert!(request.contains("Bearer tmd_secret"));
    }

    #[test]
    fn the_paired_computer_is_reached_only_over_tls_and_no_redirect_is_followed() {
        let runtime = tokio::runtime::Runtime::new().unwrap();
        // A plain HTTP server on this computer, which must hear nothing.
        let plain = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let plain_port = plain.local_addr().unwrap().port();
        let (reached, reaches) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for stream in plain.incoming().flatten() {
                let _ = reached.send(());
                drop(stream);
            }
        });
        // The paired computer sends a request on to it.
        let redirect = format!(
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: http://127.0.0.1:{plain_port}/v1/speech\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        );
        let (address, fingerprint, _heard) = runtime.block_on(
            crate::server_pin::tests::tls_server(Box::leak(redirect.into_boxed_str())),
        );
        let port: u16 = address.rsplit(':').next().unwrap().parse().unwrap();
        let link = link(Some("http://127.0.0.1:9"));
        let at_stub = Pairing {
            port,
            fingerprint,
            ..pairing()
        };
        link.link(at_stub, "tmd_secret".into(), "127.0.0.1".into())
            .unwrap();
        let paired = link.paired().unwrap().1.unwrap();
        let send = |connection: &Connection| {
            runtime.block_on(
                link.request_at(reqwest::Method::POST, connection, &["v1", "speech"])
                    .body("audio")
                    .send(),
            )
        };
        let answered = send(&paired).unwrap();
        assert_eq!(answered.status(), reqwest::StatusCode::TEMPORARY_REDIRECT);
        // Plain HTTP to another computer is refused before anything is
        // sent: with its pin, or without one.
        for (address, pin) in [
            (format!("http://127.0.0.1:{plain_port}"), Some(fingerprint)),
            ("http://192.0.2.1:47800".to_string(), None),
        ] {
            let plain_at = Connection {
                address,
                key: Some("tmd_secret".into()),
                pin,
            };
            assert!(send(&plain_at).unwrap_err().is_builder());
        }
        std::thread::sleep(Duration::from_millis(300));
        assert!(reaches.try_recv().is_err(), "plain HTTP was reached");
    }

    #[test]
    fn speech_planned_for_the_paired_computer_never_goes_to_this_one() {
        // Nothing answers at this computer's own server: a request sent
        // there would wait for it to start.
        let link = link(Some("http://127.0.0.1:9"));
        pair(&link, "192.168.1.20");
        // A dictation starts while the paired computer is in use.
        let planned = link.plan();
        assert_eq!(planned, Planned::Paired(paired_at("192.168.1.20")));
        // The background check finds it gone before the user stops.
        let gone = ServerError::new(ServerProblem::Unreachable, "no answer");
        link.failed_at(&paired_at("192.168.1.20"), &gone);
        assert_eq!(link.plan(), Planned::Own);
        // The dictation's requests fail at once, for it to be redone with
        // this computer's own model: none is sent with the other's.
        let started = Instant::now();
        let silence = vec![0.0; 1600];
        let error = link
            .transcribe(
                &planned,
                &speech_model("qwen3_asr"),
                &silence,
                &SpeechOptions::default(),
                &|| false,
            )
            .unwrap_err();
        assert!(left_paired(&error));
        assert!(started.elapsed() < SERVER_WAIT_STEP);
    }

    #[test]
    fn the_app_uses_its_own_server_unless_another_is_linked() {
        // The app's own server is still starting.
        assert_eq!(link(None).target(), None);
        assert!(link(None)
            .request(reqwest::Method::GET, &["v1", "status"])
            .is_none());
        let link = link(Some("http://127.0.0.1:47800"));
        assert_eq!(link.target(), Some(at("http://127.0.0.1:47800")));
        pair(&link, "192.168.1.20");
        assert_eq!(link.target(), Some(paired_at("192.168.1.20")));
        assert_eq!(link.own_server(), Some(at("http://127.0.0.1:47800")));
        link.unlink().unwrap();
        assert_eq!(link.target(), Some(at("http://127.0.0.1:47800")));
    }

    #[test]
    fn a_paired_computer_that_does_not_answer_is_stood_in_for_silently() {
        let link = link(Some("http://127.0.0.1:47800"));
        pair(&link, "192.168.1.20");
        let own = status(serde_json::json!({ "speech": "fluid_speech_pro" }));
        link.state().status = Some((at("http://127.0.0.1:47800"), own));
        // It stops answering: this computer's own server is used, and the
        // windows say why.
        link.failed_at(
            &paired_at("192.168.1.20"),
            &ServerError::new(ServerProblem::Unreachable, "asleep"),
        );
        assert_eq!(link.target(), Some(at("http://127.0.0.1:47800")));
        let shown = link.status().unwrap();
        assert!(!shown.linked);
        assert_eq!(shown.unreachable.as_deref(), Some("Anshy's PC"));
        // The pairing stays, to be used again once it answers.
        assert!(link.paired().is_some_and(|(_, at)| at.is_none()));
        // The first dictation after says this computer took over, once.
        assert!(link.took_over());
        assert!(!link.took_over());
        // Again only after the paired computer was used, and left, again.
        pair(&link, "192.168.1.20");
        assert!(!link.took_over());
        link.paired_lost(&paired_at("192.168.1.20"));
        assert!(link.took_over());
        // A failure of the app's own server says nothing of the pairing.
        link.failed_at(
            &at("http://127.0.0.1:47800"),
            &ServerError::new(ServerProblem::WrongKey, "no"),
        );
        assert!(link.paired().is_some());
    }

    #[test]
    fn a_pairing_the_other_computer_ended_ends_here_with_its_key() {
        let vault = Arc::new(Kept::default());
        let folder = tempfile::tempdir().unwrap();
        let file = Pairing::file(folder.path());
        let own = || Some(at("http://127.0.0.1:47800"));
        let link = ServerLink::load(
            Box::new(Arc::clone(&vault)),
            Box::new(own),
            Some(file.clone()),
        );
        pair(&link, "192.168.1.20");
        assert!(file.is_file() && vault.load().unwrap().is_some());
        // Kept across a restart, once its key is read, and used where it
        // was last reached.
        let again = ServerLink::load(
            Box::new(Arc::clone(&vault)),
            Box::new(own),
            Some(file.clone()),
        );
        assert!(again.paired().is_none());
        again.restore_pairing();
        assert_eq!(
            again.paired(),
            Some((pairing(), Some(paired_at("192.168.1.20"))))
        );
        // Its key no longer works there.
        link.failed_at(
            &paired_at("192.168.1.20"),
            &ServerError::new(ServerProblem::WrongKey, "the key is missing or wrong"),
        );
        assert!(link.paired().is_none());
        assert!(!file.exists() && vault.load().unwrap().is_none());
        link.state().status = Some((at("http://127.0.0.1:47800"), status(serde_json::json!({}))));
        assert_eq!(
            link.status().unwrap().disconnected_by.as_deref(),
            Some("Anshy's PC")
        );
    }

    #[test]
    fn the_address_that_answers_stays_first_among_those_learned() {
        let link = link(Some("http://127.0.0.1:47800"));
        pair(&link, "192.168.1.20");
        link.learn_hosts(r#"{"addresses": ["10.0.0.9"]}"#);
        let (pairing, _) = link.paired().unwrap();
        assert_eq!(pairing.hosts, ["192.168.1.20", "10.0.0.9"]);
    }

    #[test]
    fn a_request_goes_to_the_server_in_use_and_an_id_cannot_change_its_path() {
        let link = link(Some("http://127.0.0.1:47800"));
        let url = |path: &[&str]| {
            let request = link.request(reqwest::Method::DELETE, path).unwrap();
            request.build().unwrap().url().to_string()
        };
        assert_eq!(
            url(&["v1", "models", "s1_mini"]),
            "http://127.0.0.1:47800/v1/models/s1_mini"
        );
        assert_eq!(
            url(&["v1", "models", "../settings?x"]),
            "http://127.0.0.1:47800/v1/models/..%2Fsettings%3Fx"
        );
        pair(&link, "192.168.1.20");
        assert_eq!(
            url(&["v1", "status"]),
            "https://192.168.1.20:47800/v1/status"
        );
    }

    // The bundled server puts its owner's words in place of the app's, which
    // it recognizes by its own copy of them: a difference silently disables
    // the owner's cleanup settings.
    #[test]
    fn the_bundled_server_is_built_with_the_apps_chat_instructions() {
        assert_eq!(
            include_str!("../../core/src/cleanup/chat_instructions.json"),
            include_str!("../../server/src/text/chat_instructions.json")
        );
    }

    #[test]
    fn this_computers_server_brings_newer_chat_instructions() {
        use talkmate_core::cleanup::chat_instructions::{built_in, current};
        // Tests run side by side and read the words in use, so only the day
        // differs from the built-in ones.
        let mut words = serde_json::to_value(built_in()).unwrap();
        let mut said = serde_json::to_value(chat_offer("claude_code", Some(true))).unwrap();
        said["api"] = API_VERSION.into();
        said["version"] = "0.1.0".into();
        words["updated"] = "2999-01-01".into();
        said["chat_instructions"] = words.clone();
        read_status(&said.to_string(), true).unwrap();
        assert_ne!(current().updated, "2999-01-01");
        read_status(&said.to_string(), false).unwrap();
        assert_eq!(current().updated, "2999-01-01");
        // Words that cannot be used keep the ones in use.
        words["base"] = "Clean.".into();
        words["updated"] = "2999-01-02".into();
        said["chat_instructions"] = words;
        read_status(&said.to_string(), false).unwrap();
        assert_eq!(current().updated, "2999-01-01");
    }

    #[test]
    fn a_recording_prepares_the_exact_chat_instructions_without_the_message() {
        let link = link(Some("http://127.0.0.1:47800"));
        let style = Styling {
            style: talkmate_core::CleanupStyle::Formal,
            format: talkmate_core::WritingFormat::Email,
        };
        let terms = vec![String::from("Siobhan")];
        let mut expected = String::new();
        talkmate_core::cleanup::clean_with_chat(
            "Hello",
            &ChatCleanupSettings {
                style: style.style,
                format: style.format,
                vocabulary: &terms,
            },
            None,
            &mut |turn| {
                expected = turn.instructions.to_string();
                Ok::<_, ()>("<cleaned>Hello</cleaned>".into())
            },
        )
        .unwrap();
        for provider in ["claude_code", "antigravity", "codex", "chatgpt"] {
            let said = status(serde_json::json!({
                "cleanup": { "provider": provider, "kind": "chat", "model": null,
                             "ready": true, "writing_style": true },
            }));
            link.state().status = Some((at("http://127.0.0.1:47800"), said));
            let target = link.cleanup_target().unwrap();
            assert!(target
                .warm_request(style, false, None)
                .get("instructions")
                .is_none());
            let body = target.warm_request(style, true, None);
            assert!(body.get("input").is_none());
            if matches!(provider, "claude_code" | "antigravity") {
                assert_eq!(body["instructions"], expected);
            } else {
                assert!(body.get("instructions").is_none());
            }
        }
    }

    #[test]
    fn a_standalone_servers_custom_style_is_recognizable_at_warmup_and_cleanup() {
        let (port, requests) =
            recording_server("200 OK", r#"{"text":"<cleaned>Hello.</cleaned>"}"#);
        let address = format!("http://127.0.0.1:{port}");
        let mut said = serde_json::to_value(chat_offer("claude_code", Some(true))).unwrap();
        said["api"] = API_VERSION.into();
        said["version"] = "0.1.0".into();
        said["own_instructions"] = serde_json::json!({"base":"Old base","formal":"Old formal"});
        said["instructions"] = serde_json::json!({"base":null,"formal":"Owner's style"});
        let status = read_status(&said.to_string(), false).unwrap();
        let link = cleanup_link(&address, status);
        let target = link.cleanup_target().unwrap();
        let style = Styling {
            style: talkmate_core::CleanupStyle::Formal,
            format: talkmate_core::WritingFormat::Email,
        };
        let warm = target.warm_request(style, true, None);
        assert!(warm["instructions"]
            .as_str()
            .unwrap()
            .starts_with("Old base\n\nOld formal\n\nFormat: an email"));
        let cleanup = ServerCleanup {
            link,
            target,
            practice: None,
            conversation: String::new(),
            screen_hints: Vec::new(),
            cancellation: CleanupCancellation::default(),
            until: Instant::now() + Duration::from_secs(5),
        };
        cleanup.clean("hello", style, &[], None).unwrap();
        let sent = requests.recv_timeout(Duration::from_secs(5)).unwrap();
        let body: serde_json::Value =
            serde_json::from_str(sent.split_once("\r\n\r\n").unwrap().1).unwrap();
        assert_eq!(body["instructions"], warm["instructions"]);
    }

    #[test]
    fn chat_receives_screen_spellings_even_when_recognition_missed_them() {
        use crate::cleanup::{CleanupDecision, TextMode};
        use crate::dictation_session::DictationSession;
        let temporary = tempfile::tempdir().unwrap();
        let stores = crate::stores::TalkMateStores::load(temporary.path());
        stores.add_vocabulary("Siobhan", &[], false).unwrap();
        let mut session = DictationSession::capture(
            &stores,
            TextMode::Clean,
            &crate::settings::AppSettings::default(),
            &Selection::default(),
        );
        session
            .recognition_vocabulary
            .extend(talkmate_core::vocabulary::screen::context_terms(
                "",
                "Hi Will,\nHi Anshy,\nHi Sara,\nTalkMate",
                &[],
            ));
        let (port, requests) = recording_server(
            "200 OK",
            r#"{"text":"<cleaned>I'll ask Anshy about TalkMate</cleaned>"}"#,
        );
        let link = cleanup_link(
            &format!("http://127.0.0.1:{port}"),
            chat_offer("claude_code", None),
        );
        let cleanup = ServerCleanup {
            target: link.cleanup_target().unwrap(),
            link,
            practice: None,
            conversation: String::new(),
            screen_hints: session.screen_hints().cloned().collect(),
            cancellation: CleanupCancellation::default(),
            until: Instant::now() + Duration::from_secs(5),
        };
        let result = crate::dictation_pipeline::process_dictation(
            "I will ask anshi about talk mate",
            &session,
            cleanup,
        )
        .unwrap();
        let request = requests.recv_timeout(Duration::from_secs(5)).unwrap();
        let body: serde_json::Value =
            serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
        let input = body["input"].as_str().unwrap();
        assert!(
            input
                .contains(r#"<spellings>["Siobhan","Will","Anshy","Sara","TalkMate"]</spellings>"#),
            "{input}"
        );
        assert!(input.contains("I will ask anshi about talk mate"));
        assert_eq!(result.cleanup_decision, CleanupDecision::Cleaned);
        assert_eq!(result.text, "I'll ask Anshy about TalkMate");
    }

    #[test]
    fn setup_sends_the_round_to_chat_and_the_next_regular_request_is_unchanged() {
        use PracticeRound::*;
        let (port, requests) =
            recording_server("200 OK", r#"{"text":"<cleaned>Understood.</cleaned>"}"#);
        let address = format!("http://127.0.0.1:{port}");
        let link = Arc::new(link(Some(&address)));
        link.state().status = Some((
            at(&address),
            status(serde_json::json!({
                "cleanup": {"provider":"claude_code","kind":"chat","ready":true,
                            "model":null,"writing_style":true}
            })),
        ));
        let target = link.cleanup_target().unwrap();
        let styles = CategoryStyles::default();
        let terms = vec![String::from("Siobhan")];
        let regular =
            talkmate_core::cleanup::chat::instructions(styles.everything_else, Default::default());
        for practice in [Some(Question), Some(Email), Some(List), None] {
            let style = practice.map_or_else(
                || link.selection().styling(None),
                |round| round.styling(&styles),
            );
            let warm = target.warm_request(style, true, practice);
            let cleanup = ServerCleanup {
                link: Arc::clone(&link),
                target: target.clone(),
                practice,
                conversation: String::new(),
                screen_hints: Vec::new(),
                cancellation: CleanupCancellation::default(),
                until: Instant::now() + Duration::from_secs(5),
            };
            let reply = cleanup.clean("understood", style, &terms, None).unwrap();
            assert_eq!(reply.text, "Understood.");
            let request = requests.recv_timeout(Duration::from_secs(5)).unwrap();
            let body: serde_json::Value =
                serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
            assert_eq!(body["instructions"], warm["instructions"]);
            let input = body["input"].as_str().unwrap();
            assert!(input.contains(r#"<spellings>["Siobhan"]</spellings>"#));
            assert!(input.ends_with("<dictation>\nunderstood\n</dictation>"));
            assert!(!warm.to_string().contains("Siobhan"));
            let prompt = body["instructions"].as_str().unwrap();
            match practice {
                Some(Email) => assert!(prompt.contains("Format: an email")),
                Some(List) => assert!(prompt.contains("one item per line")),
                Some(Question) | None => assert_eq!(prompt, regular),
            }
        }
    }

    #[test]
    fn the_choice_is_the_servers_and_only_of_the_server_in_use() {
        let link = link(Some("http://127.0.0.1:47800"));
        // Until the server says, the defaults.
        assert_eq!(link.selection(), Selection::default());
        assert_eq!(link.cleanup_target(), None);
        let said = status(serde_json::json!({
            "speech": "qwen3_asr",
            "cleanup": { "provider": "chatgpt", "kind": "chat", "model": null,
                         "ready": true, "writing_style": true },
            "writing_style": "casual",
            "dictation_languages": ["de", "en"],
        }));
        link.state().status = Some((at("http://127.0.0.1:47800"), said));
        assert_eq!(
            link.selection(),
            Selection {
                cloud: Default::default(),
                speech_model: speech_model("qwen3_asr"),
                styles: CategoryStyles {
                    everything_else: talkmate_core::CleanupStyle::SemiCasual,
                    ..CategoryStyles::default()
                },
                automatic_styling: true,
                chosen_categories: Vec::new(),
                languages: vec![DictationLanguage::De, DictationLanguage::En],
                cloud_languages: vec!["de".into(), "en".into()],
            }
        );
        assert!(link.cleanup_target().unwrap().is_chat());
        // Another server's choice is not this one's.
        pair(&link, "192.168.1.20");
        assert_eq!(link.status(), None);
        assert_eq!(link.selection(), Selection::default());
        // That computer's languages apply once it says them.
        let paired = link.target().unwrap();
        let said = status(serde_json::json!({ "dictation_languages": ["fr"] }));
        link.state().status = Some((paired, said));
        assert_eq!(link.selection().languages, [DictationLanguage::Fr]);
    }

    #[test]
    fn the_spoken_languages_follow_the_speech_model() {
        use DictationLanguage::*;
        let picked = |id: &str, languages: &[DictationLanguage]| Selection {
            speech_model: speech_model(id),
            languages: languages.to_vec(),
            ..Selection::default()
        };
        // A model that knows several keeps the user's picks, in order.
        let pro = "fluid_speech_pro";
        assert_eq!(picked(pro, &[Fr, En]).spoken_languages(), [Fr, En]);
        // Picks the model does not know are left out.
        assert_eq!(picked(pro, &[Zh, De]).spoken_languages(), [De]);
        let qwen = "qwen3_asr";
        assert_eq!(picked(qwen, &[Uk, En]).spoken_languages(), [En]);
        // None left, or auto-detect: any language.
        assert!(picked(qwen, &[Uk]).spoken_languages().is_empty());
        assert!(picked(qwen, &[]).spoken_languages().is_empty());
        let nano = "cohere_transcribe_2_nano";
        assert_eq!(picked(nano, &[Ru, Ja]).spoken_languages(), [Ja]);
    }

    #[tokio::test]
    async fn word_review_uses_the_selected_chat_provider_and_only_the_proposed_terms() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = format!("http://{}", listener.local_addr().unwrap());
        let link = cleanup_link(
            &address,
            status(serde_json::json!({
                "cleanup":{"provider":"openai_api","kind":"chat","ready":true,"model":"test","writing_style":true}
            })),
        );
        let target = link.cleanup_target().unwrap();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut bytes = vec![];
            let body: serde_json::Value = loop {
                let mut buf = [0; 4096];
                let n = socket.read(&mut buf).await.unwrap();
                assert!(n > 0);
                bytes.extend_from_slice(&buf[..n]);
                if let Some(i) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                    if let Ok(body) = serde_json::from_slice(&bytes[i + 4..]) {
                        break body;
                    }
                }
            };
            assert_eq!(body["input"], r#"["Anshy","Figma"]"#);
            assert_eq!(body["provider"], "openai_api");
            let reply = r#"{"text":"[\"Anshy\"]"}"#;
            let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nContent-Type: application/json\r\n\r\n{reply}",reply.len());
            socket.write_all(response.as_bytes()).await.unwrap();
        });
        assert_eq!(
            link.review_vocabulary(&target, &["Anshy", "Figma"])
                .await
                .as_deref(),
            Some(r#"["Anshy"]"#)
        );
        server.await.unwrap();
        let mut stale = target.clone();
        stale.offer.provider = "other".into();
        assert!(link.review_vocabulary(&stale, &["Anshy"]).await.is_none());
        assert!(link.review_vocabulary(&target, &[]).await.is_none());
        assert!(link.review_vocabulary(&target, &["a"; 5]).await.is_none());
    }

    async fn drop_first_request(
        status: AiModelsStatus,
    ) -> (
        Arc<ServerLink>,
        tokio::task::JoinHandle<tokio::net::TcpListener>,
    ) {
        use tokio::io::AsyncReadExt;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let link = cleanup_link(
            &format!("http://{}", listener.local_addr().unwrap()),
            status,
        );
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut bytes = [0; 4096];
            assert!(socket.read(&mut bytes).await.unwrap() > 0);
            drop(socket);
            listener
        });
        (link, server)
    }

    async fn assert_no_retry(server: tokio::task::JoinHandle<tokio::net::TcpListener>) {
        let listener = server.await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(50), listener.accept())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn a_dropped_paid_request_is_not_replayed() {
        let (link, server) = drop_first_request(status(serde_json::json!({
            "cleanup": {"provider":"claude_api","kind":"chat","ready":true,
                        "model":"claude-haiku-5-5","writing_style":true}
        })))
        .await;
        let target = link.cleanup_target().unwrap();
        let turn = ChatTurn {
            instructions: "Clean",
            input: "test",
        };
        let reply = tokio::time::timeout(
            Duration::from_secs(2),
            link.generate_text(&target, &turn, Duration::from_secs(4)),
        )
        .await
        .unwrap();
        assert!(reply.is_err());
        assert_no_retry(server).await;
    }

    /// A status whose chosen cleanup is the chat provider `id`, which says
    /// `result` of the form when it says anything.
    fn chat_offer(id: &str, result: Option<bool>) -> AiModelsStatus {
        let mut provider = serde_json::json!({"id": id, "name": id, "kind": "chat", "ready": true});
        if let Some(result) = result {
            provider["result"] = result.into();
        }
        status(serde_json::json!({
            "cleanup": {"provider": id, "kind": "chat", "ready": true,
                        "model": "test-model", "writing_style": true},
            "text": [provider],
        }))
    }

    fn write_turn() -> ChatTurn<'static> {
        ChatTurn {
            instructions: "Write.",
            input: "<request>\"say hi\"</request>",
        }
    }

    #[test]
    fn writing_with_combined_speech_ignores_a_dormant_cleanup_model() {
        let address = "http://127.0.0.1:47800";
        let mut status = chat_offer("claude_code", Some(false));
        status.cloud = Some(
            serde_json::from_value(serde_json::json!({
                "speech":"openai_api", "openai_realtime":true
            }))
            .unwrap(),
        );
        status.text.push(serde_json::from_value(serde_json::json!({
            "id":"openai_api","name":"OpenAI","kind":"chat","ready":true,"result":true,
            "models":[{"id":"gpt-6.3-astra","name":"Astra"},{"id":"gpt-6.1-terra","name":"Terra"}]
        })).unwrap());
        let link = cleanup_link(address, status.clone());
        assert!(link.can_write());
        let first = link.writing_target().unwrap();
        assert_eq!(first.offer.provider, "openai_api");
        assert_eq!(first.offer.model.as_deref(), Some("gpt-6.1-terra"));
        assert!(first.result);
        let second = link.writing_alternative(&first).unwrap();
        assert_eq!(second.offer.provider, first.offer.provider);
        assert_eq!(second.offer.model.as_deref(), Some("gpt-6.3-astra"));
        assert_eq!(link.cleanup_target().unwrap().offer.provider, "claude_code");
        status.text[1].ready = false;
        link.state().status = Some((at(address), status));
        assert!(!link.can_write());
        assert!(link.writing_alternative(&first).is_none());
        assert!(link.still_writes(&first).is_err());
    }

    #[test]
    fn writing_requires_a_connection_and_respects_paired_api_limits() {
        let address = "http://127.0.0.1:47800";
        let mut local = chat_offer("claude_code", Some(true));
        local.cleanup = None;
        // A CLI installed for another app isn't a TalkMate connection.
        let link = cleanup_link(address, local);
        assert!(!link.can_write());
        link.set_writing_provider(Some("claude_code".into()));
        assert!(link.can_write());
        for id in ["codex", "antigravity", "chatgpt", "claude_api"] {
            let mut connected = chat_offer(id, Some(true));
            connected.cleanup = None;
            let link = cleanup_link(address, connected);
            assert!(link.can_write(), "{id}");
            assert!(link.status().unwrap().can_write);
        }
        let mut signed_out = chat_offer("claude_code", Some(true));
        signed_out.cleanup.as_mut().unwrap().ready = false;
        signed_out.text[0].ready = false;
        signed_out
            .text
            .extend(chat_offer("openai_api", Some(true)).text);
        let link = cleanup_link(address, signed_out);
        assert!(!link.can_write());
        assert!(link.changed_writing_provider().is_none());
        let mut paired = chat_offer("gemini_api", Some(true));
        paired.linked = true;
        assert!(paired.writing_provider(Some("gemini_api")).is_none());
    }

    #[test]
    fn a_plan_outage_never_moves_writing_to_a_saved_key() {
        let address = "http://127.0.0.1:47800";
        for selected in [false, true] {
            let mut status = chat_offer("codex", Some(true));
            if !selected {
                status.cleanup = None;
            }
            status
                .text
                .extend(chat_offer("openai_api", Some(true)).text);
            let link = cleanup_link(address, status.clone());
            link.set_writing_provider(Some("codex".into()));
            status.text[0].ready = false;
            link.state().status = Some((at(address), status.clone()));
            assert!(link.writing_target().is_none());
            assert!(!link.status().unwrap().can_write);
            assert!(link.changed_writing_provider().is_none());
            status.text[0].ready = true;
            link.state().status = Some((at(address), status));
            assert_eq!(link.writing_target().unwrap().offer.provider, "codex");
        }
    }

    #[test]
    fn write_for_me_asks_for_the_form_only_where_the_server_offers_it() {
        let address = "http://127.0.0.1:47800";
        let link = link(Some(address));
        // An older server never says it.
        for (said, form) in [(Some(true), true), (Some(false), false), (None, false)] {
            link.state().status = Some((at(address), chat_offer("claude_code", said)));
            assert_eq!(link.cleanup_target().unwrap().result, form, "{said:?}");
        }
        // Another provider's word is not the chosen one's.
        let mut other = chat_offer("chatgpt", Some(false));
        other
            .text
            .push(chat_offer("claude_code", Some(true)).text.remove(0));
        link.state().status = Some((at(address), other));
        assert!(!link.cleanup_target().unwrap().result);
        // A model on this computer never writes at all.
        let mut local = chat_offer("local", Some(true));
        local.cleanup.as_mut().unwrap().kind = ProviderKind::Completion;
        link.state().status = Some((at(address), local));
        assert!(!link.cleanup_target().unwrap().result);
    }

    #[tokio::test]
    async fn writing_prepares_only_the_consented_provider_without_working_material() {
        let (port, requests) = recording_server("202 Accepted", "");
        let address = format!("http://127.0.0.1:{port}");
        for (id, form) in [
            ("claude_code", true),
            ("codex", true),
            ("chatgpt", true),
            ("gemini_api", true),
            ("claude_api", true),
            ("openai_api", true),
            ("antigravity", false),
        ] {
            let link = cleanup_link(&address, chat_offer(id, Some(form)));
            link.warm_write("previous-provider").await;
            assert!(requests.try_recv().is_err());
            link.warm_write(id).await;
            let request = requests.recv_timeout(Duration::from_secs(2)).unwrap();
            assert!(request.starts_with("POST /v1/warm "));
            let body: serde_json::Value =
                serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
            let mut expected = serde_json::json!({"provider":id, "model":"test-model"});
            if id == "claude_code" {
                expected["result_instructions"] = talkmate_core::write::FORM_INSTRUCTIONS.into();
            } else if id.ends_with("_api") {
                expected["preconnect"] = true.into();
            }
            assert_eq!(body, expected);
        }
        let legacy = cleanup_link(&address, chat_offer("claude_code", Some(false)));
        legacy.warm_write("claude_code").await;
        assert!(requests.try_recv().is_err());
    }

    #[test]
    fn an_api_connection_is_requested_only_for_an_active_recording() {
        let link = cleanup_link(
            "http://127.0.0.1:47800",
            chat_offer("claude_api", Some(true)),
        );
        let target = link.cleanup_target().unwrap();
        let style = link.selection().styling(None);
        assert!(target
            .warm_request(style, false, None)
            .get("preconnect")
            .is_none());
        let recording = target.warm_request(style, true, None);
        assert_eq!(recording["preconnect"], true);
        assert!(recording.get("instructions").is_none());
    }

    #[tokio::test]
    async fn a_result_form_is_asked_for_at_its_own_address_and_counted() {
        let (port, requests) = recording_server(
            "200 OK",
            r#"{"result":{"status":"answer","text":"Soon.","reason":""},"usage":{"input_tokens":12,"output_tokens":3}}"#,
        );
        let address = format!("http://127.0.0.1:{port}");
        let link = cleanup_link(&address, chat_offer("claude_api", Some(true)));
        let (counted, rows) = std::sync::mpsc::channel();
        link.on_usage(move |row| {
            let _ = counted.send(serde_json::to_value(row).unwrap());
        });
        let target = link.cleanup_target().unwrap();
        let form = link
            .write_form(&target, &write_turn(), Duration::from_secs(4))
            .await
            .unwrap();
        assert_eq!(
            form,
            Form {
                status: talkmate_core::write::Status::Answer,
                text: "Soon.".into(),
                reason: String::new(),
            }
        );
        let sent: Vec<String> = requests.try_iter().collect();
        assert_eq!(sent.len(), 1);
        assert!(sent[0].starts_with("POST /v1/text/result "), "{}", sent[0]);
        assert!(sent[0].contains(r#""instructions":"Write.""#));
        assert!(sent[0].contains(r#""provider":"claude_api""#));
        let row = rows.try_recv().unwrap();
        assert_eq!(row["activity"], "cleanup");
        assert_eq!(row["estimated"], false);
        assert_eq!(
            (row["input_tokens"].as_i64(), row["output_tokens"].as_i64()),
            (Some(12), Some(3))
        );
    }

    #[tokio::test]
    async fn a_reply_without_the_form_is_never_taken_for_one() {
        let (port, requests) = recording_server("200 OK", r#"{"text":"Hi Sam"}"#);
        let address = format!("http://127.0.0.1:{port}");
        let link = cleanup_link(&address, chat_offer("chatgpt", Some(true)));
        let target = link.cleanup_target().unwrap();
        let error = link
            .write_form(&target, &write_turn(), Duration::from_secs(4))
            .await
            .unwrap_err();
        assert_eq!(error.problem, ServerProblem::Incompatible);
        // Asked once, and never again as text.
        assert_eq!(requests.try_iter().count(), 1);
    }

    #[tokio::test]
    async fn a_text_only_provider_is_never_sent_the_form_or_a_stale_choice() {
        let (port, requests) = recording_server("200 OK", r#"{"text":"Hi"}"#);
        let address = format!("http://127.0.0.1:{port}");
        let link = cleanup_link(&address, chat_offer("antigravity", None));
        let target = link.cleanup_target().unwrap();
        assert!(!target.result);
        let error = link
            .write_form(&target, &write_turn(), Duration::from_secs(4))
            .await
            .unwrap_err();
        assert_eq!(error.problem, ServerProblem::Incompatible);
        // The server learned the form since the request was planned: the
        // plan no longer stands, and nothing is sent.
        let mut planned = target.clone();
        planned.result = true;
        let error = link
            .write_form(&planned, &write_turn(), Duration::from_secs(4))
            .await
            .unwrap_err();
        assert_eq!(error.problem, ServerProblem::NotReady);
        assert_eq!(requests.try_iter().count(), 0);
        // The text format still goes where it went.
        assert_eq!(
            link.write_text(&target, &write_turn(), Duration::from_secs(4))
                .await
                .unwrap(),
            "Hi"
        );
        let sent: Vec<String> = requests.try_iter().collect();
        assert_eq!(sent.len(), 1);
        assert!(sent[0].starts_with("POST /v1/text "), "{}", sent[0]);
    }

    #[tokio::test]
    async fn a_dropped_write_request_is_not_asked_for_again() {
        for (provider, form) in [("chatgpt", true), ("antigravity", false)] {
            check_dropped_write(provider, form).await;
        }
    }

    async fn check_dropped_write(provider: &str, form: bool) {
        let (link, server) = drop_first_request(chat_offer(provider, Some(form))).await;
        let target = link.cleanup_target().unwrap();
        let reply = tokio::time::timeout(Duration::from_secs(2), async {
            let budget = Duration::from_secs(4);
            if form {
                link.write_form(&target, &write_turn(), budget)
                    .await
                    .map(|_| ())
            } else {
                link.write_text(&target, &write_turn(), budget)
                    .await
                    .map(|_| ())
            }
        })
        .await
        .expect("should fail without waiting for a retry");
        assert!(reply.is_err(), "{provider}");
        assert_no_retry(server).await;
    }

    #[test]
    fn an_import_retains_its_id_and_template_from_warmup_through_cleanup() {
        let (port, requests) =
            recording_server("200 OK", r#"{"text":"Hello Sam.","finish":"stop"}"#);
        let status = status(serde_json::json!({
            "models": [{"id":"custom-example","name":"Example","kind":"text","badge":"","bytes":1,
                "installed":true, "template":["Keep names\nUser: ", "\nAssistant: "]}],
            "cleanup":{"provider":"local","kind":"completion","model":"custom-example","ready":true,"writing_style":false}
        }));
        let link = cleanup_link(&format!("http://127.0.0.1:{port}"), status);
        let target = link.cleanup_target().unwrap();
        let style = Styling {
            style: talkmate_core::CleanupStyle::Formal,
            format: talkmate_core::WritingFormat::General,
        };
        let warm = target.warm_request(style, true, None);
        assert_eq!(warm["prompt"], "Keep names\nUser: ");
        link.read_ahead_cleanup(|_| panic!("an imported model must keep its own template"));
        let cleanup = ServerCleanup {
            link,
            target,
            practice: None,
            conversation: String::new(),
            screen_hints: Vec::new(),
            cancellation: CleanupCancellation::default(),
            until: Instant::now() + Duration::from_secs(5),
        };
        cleanup.clean("hello sam", style, &[], None).unwrap();
        let sent = requests.recv_timeout(Duration::from_secs(5)).unwrap();
        let body: serde_json::Value =
            serde_json::from_str(sent.split_once("\r\n\r\n").unwrap().1).unwrap();
        assert_eq!(body["model"], "custom-example");
        assert_eq!(body["prompt"], "Keep names\nUser: hello sam\nAssistant: ");
    }

    #[test]
    fn paired_cleanup_does_not_spend_the_owners_api_credits() {
        let own_link = link(Some("http://127.0.0.1:9"));
        let link = link(None);
        for provider in ["openai_api", "gemini_api", "claude_api"] {
            let mut said = status(serde_json::json!({
                "cleanup": {"provider": provider, "kind": "chat", "model": null,
                            "ready": true, "writing_style": true}
            }));
            let own = own_link.target().unwrap();
            own_link.state().status = Some((own, said.clone()));
            assert!(own_link.cleanup_target().unwrap().is_api());
            pair(&link, "192.168.1.20");
            said.linked = true;
            let paired = link.target().unwrap();
            link.state().status = Some((paired, said));
            assert!(link.cleanup_target().is_none());
            let fallback = link.configured_cleanup().unwrap();
            assert!(fallback.is_chat());
            assert_eq!(fallback.unavailable, Some(ServerProblem::NotReady));
            link.unlink().unwrap();
        }
    }

    #[test]
    fn cleanup_goes_to_what_the_server_has_chosen_and_ready() {
        let link = link(Some("http://127.0.0.1:47800"));
        let own = at("http://127.0.0.1:47800");
        let offer = |ready: bool| {
            status(serde_json::json!({
                "cleanup": { "provider": "local", "kind": "completion", "model": "s1_mini",
                             "ready": ready, "writing_style": true },
            }))
        };
        // Chosen, but not downloaded yet.
        link.state().status = Some((own.clone(), offer(false)));
        assert_eq!(link.cleanup_target(), None);
        link.state().status = Some((own, offer(true)));
        let target = link.cleanup_target().unwrap();
        assert_eq!(target.own_model(), Some(CleanupModel::S1Mini));
        assert!(!target.is_chat());
    }

    #[tokio::test]
    async fn fallback_uses_only_known_installed_text_models_on_this_computer() {
        let mut said = status(serde_json::json!({}));
        // Ignore installed speech models and future text models with unknown prompts.
        for model in &mut said.models {
            model.installed = model.kind == ModelKind::Speech;
        }
        let mut unknown = said
            .models
            .iter()
            .find(|m| m.kind == ModelKind::Text)
            .unwrap()
            .clone();
        unknown.id = "future-model".into();
        unknown.installed = true;
        unknown.recommended = true;
        said.models.push(unknown.clone());
        // An imported model is opt-in, even when it is the only installed model.
        unknown.id = "custom-example".into();
        unknown.template = Some(["start".into(), "end".into()]);
        unknown.recommended = false;
        said.models.push(unknown);
        let address = "http://127.0.0.1:47800";
        let link = cleanup_link(address, said.clone());
        assert!(link.local_cleanup_target().await.is_none());
        for model in &mut said.models {
            if matches!(model.id.as_str(), "minidictate_01" | "s1_mini") {
                model.installed = true;
            }
        }
        link.state().status = Some((at(address), said));
        let target = link.local_cleanup_target().await.unwrap();
        assert_eq!(target.planned, Planned::Own);
        assert_eq!(target.own_model(), Some(CleanupModel::MiniDictate01));
        // A fallback model being available never enables cleanup on its own.
        assert!(link.configured_cleanup().is_none());
    }

    #[test]
    fn a_status_is_kept_only_from_a_server_that_speaks_this_interface() {
        let said = |api: u32| {
            let mut said = serde_json::to_value(status(serde_json::json!({}))).unwrap();
            said["version"] = "0.1.0".into();
            said["api"] = api.into();
            said.to_string()
        };
        let kept = read_status(&said(API_VERSION), true).unwrap();
        assert!(kept.linked);
        assert!(!read_status(&said(API_VERSION), false).unwrap().linked);
        let newer = read_status(&said(API_VERSION + 1), false).unwrap_err();
        assert_eq!(newer.problem, ServerProblem::Incompatible);
        let other = read_status("{\"hello\": 1}", false).unwrap_err();
        assert_eq!(other.problem, ServerProblem::Incompatible);
    }

    #[test]
    fn status_events_are_read_however_the_stream_is_cut() {
        let stream = ": keep-alive\n\nevent: status\ndata: {\"a\":1}\n\nevent: other\ndata: x\n\nevent: status\ndata: {\"a\":2}\n\nevent: disconnected\ndata: {}\n\n";
        for cut in 1..stream.len() {
            let mut events = EventReader::default();
            let mut read = events.push(&stream.as_bytes()[..cut]);
            read.extend(events.push(&stream.as_bytes()[cut..]));
            assert_eq!(
                read,
                [
                    ServerEvent::Status("{\"a\":1}".into()),
                    ServerEvent::Status("{\"a\":2}".into()),
                    ServerEvent::Disconnected,
                ],
                "cut at {cut}"
            );
        }
    }

    /// A server on this computer for one test that answers each request
    /// with the given status and body. Returns its port, and the requests it got.
    fn recording_server(
        status: &'static str,
        body: &'static str,
    ) -> (u16, std::sync::mpsc::Receiver<String>) {
        recording_replies(status, std::iter::repeat(body))
    }

    pub(crate) fn recording_replies(
        status: &'static str,
        replies: impl Iterator<Item = impl AsRef<str>> + Send + 'static,
    ) -> (u16, std::sync::mpsc::Receiver<String>) {
        recording_answers(replies.map(move |body| (status, body)))
    }

    /// As [`recording_replies`], with a status for each answer.
    pub(crate) fn recording_answers(
        answers: impl Iterator<Item = (&'static str, impl AsRef<str>)> + Send + 'static,
    ) -> (u16, std::sync::mpsc::Receiver<String>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (heard, requests) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for (status, reply) in answers {
                let Ok((mut stream, _)) = listener.accept() else {
                    break;
                };
                let body = reply.as_ref();
                let mut request = Vec::new();
                let mut buffer = [0u8; 4096];
                // Read the head, then as much body as it says.
                loop {
                    let Ok(read) = stream.read(&mut buffer) else {
                        break;
                    };
                    request.extend_from_slice(&buffer[..read]);
                    let text = String::from_utf8_lossy(&request).into_owned();
                    let Some(end) = text.find("\r\n\r\n") else {
                        if read == 0 {
                            break;
                        }
                        continue;
                    };
                    let length = text
                        .lines()
                        .find_map(|line| {
                            let (name, value) = line.split_once(':')?;
                            name.eq_ignore_ascii_case("content-length")
                                .then(|| value.trim().parse::<usize>().ok())?
                        })
                        .unwrap_or(0);
                    if read == 0 || request.len() >= end + 4 + length {
                        break;
                    }
                }
                let _ = heard.send(String::from_utf8_lossy(&request).into_owned());
                let _ = write!(
                    stream,
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
        });
        (port, requests)
    }

    /// The app tells a server its name and the settings it changes there,
    /// with the server's key. A server older than that refuses it, which is
    /// an answer; one that does not answer is told again later.
    #[test]
    fn the_app_tells_a_server_which_app_it_is() {
        let (port, requests) = recording_server("404 Not Found", "");
        let link = link(None);
        let own = Connection {
            address: format!("http://127.0.0.1:{port}"),
            key: Some("tms_key".into()),
            pin: None,
        };
        let request = link.request_at(reqwest::Method::PUT, &own, &APP_REGISTRATION_PATH);
        assert!(tauri::async_runtime::block_on(introduce(request)));
        let request = requests.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(request.starts_with("PUT /v1/apps/talkmate HTTP/1.1\r\n"));
        assert!(request
            .to_ascii_lowercase()
            .contains("authorization: bearer tms_key\r\n"));
        let body = request.split_once("\r\n\r\n").unwrap().1;
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(body).unwrap(),
            serde_json::json!({
                "name": "TalkMate",
                "controls": [
                    { "kind": "speech", "label": "Speech model" },
                    { "kind": "cleanup", "label": "Cleanup model" },
                    { "kind": "dictation", "label": "Dictation settings" },
                ],
            })
        );

        let silent = link.request_at(
            reqwest::Method::PUT,
            &at("http://127.0.0.1:9"),
            &APP_REGISTRATION_PATH,
        );
        assert!(!tauri::async_runtime::block_on(introduce(silent)));
    }

    #[test]
    fn audio_travels_as_16_bit_samples() {
        let bytes = base64::engine::general_purpose::STANDARD
            .decode(pcm16_base64(&[0.0, 1.0, -1.0, 2.0]))
            .unwrap();
        let samples: Vec<i16> = bytes
            .chunks_exact(2)
            .map(|pair| i16::from_le_bytes([pair[0], pair[1]]))
            .collect();
        // A sample past full scale is held at full scale.
        assert_eq!(samples, [0, i16::MAX, -i16::MAX, i16::MAX]);
    }
}
