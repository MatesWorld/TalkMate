//! The ServeMate that ships inside the app.
//!
//! One server runs per user (its folder holds a lock), and the app uses it:
//!
//! - The app starts it as a hidden helper when it opens, starts it again if
//!   it dies, and the server stops when the app quits. The server says which
//!   port it listens on (one line on its standard output), so the app never
//!   guesses.
//! - When the app opens and finds a server already running for its folder,
//!   it uses it instead of starting another: the server notes where it
//!   listens in its folder (`running.json`), and its Server Key is in its
//!   settings there. A server of another binary, as one an earlier version
//!   left running, is stopped and the app starts its own.
//!
//! The server keeps its settings and models in the `server` folder inside the
//! app's data folder. A server someone runs by hand has its own folder, which
//! the app leaves alone. The rest of the app asks
//! [`BundledServer::connection`] where the server answers, through
//! `talkmate_server::ServerLink`.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::talkmate_server::{Connection, DEFAULT_PORT};

/// How long a new server may take to say where it listens before it is
/// started again.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(20);
const ANSWER_CHECK_INTERVAL: Duration = Duration::from_millis(50);
/// How a server started with `--stop-with-parent` begins the one line it
/// writes to standard output once it listens: `port=47800`.
const PORT_LINE: &str = "port=";
/// How often the app checks that the server still runs.
const WATCH_INTERVAL: Duration = Duration::from_millis(250);
/// How often the app checks that a server it did not start still answers.
const ADOPTED_CHECK_INTERVAL: Duration = Duration::from_secs(1);
/// How long a server of another binary may take to stop when asked.
const STOP_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the app waits for a running server that does not answer yet.
const STARTING_CHECK_INTERVAL: Duration = Duration::from_millis(200);
/// A server that ran this long was healthy: its next restart is quick again.
const HEALTHY_AFTER: Duration = Duration::from_secs(60);
const LONGEST_RESTART_DELAY: Duration = Duration::from_secs(30);

#[derive(Default)]
struct State {
    /// Where the server answers; `None` while it starts or restarts.
    connection: Option<Connection>,
    stopping: bool,
    /// The server is to be started afresh (see [`BundledServer::restart`]).
    restart: bool,
    supervisor: Option<JoinHandle<()>>,
}

/// The app's own ServeMate and the thread that keeps it running.
pub struct BundledServer {
    binary: PathBuf,
    /// The server's folder: its settings, sign-ins and models.
    home: PathBuf,
    /// For a server the app did not start: it is on this computer, so no
    /// proxy stands between.
    http: reqwest::Client,
    state: Mutex<State>,
    /// Wakes the supervisor when the app quits.
    stopped: Condvar,
}

impl BundledServer {
    /// Starts the server that sits beside the app's own binary, with `home`
    /// as its folder, and keeps it running until [`Self::stop`].
    pub fn start(home: PathBuf) -> Arc<Self> {
        let binary = tauri::utils::platform::current_exe()
            .ok()
            .and_then(|app| Some(app.parent()?.join(BINARY_NAME)))
            .unwrap_or_default();
        let server = Arc::new(Self {
            binary,
            home,
            http: reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_millis(800))
                .build()
                .unwrap_or_default(),
            state: Mutex::default(),
            stopped: Condvar::new(),
        });
        if !server.binary.is_file() {
            log::error!(
                "ServeMate is missing from the app ({})",
                server.binary.display()
            );
            return server;
        }
        let supervisor = std::thread::Builder::new().name("servemate".into()).spawn({
            let server = Arc::clone(&server);
            move || server.supervise()
        });
        match supervisor {
            Ok(supervisor) => server.state().supervisor = Some(supervisor),
            Err(error) => log::error!("ServeMate could not be started: {error}"),
        }
        server
    }

    /// Where the server answers now, with its Server Key. `None` while it
    /// starts or restarts.
    pub fn connection(&self) -> Option<Connection> {
        self.state().connection.clone()
    }

    /// The server's id, which stays the same for it; `None` before its first
    /// run.
    pub fn id(&self) -> Option<String> {
        saved_settings(&self.home).map(|saved| saved.id)
    }

    /// Lets the server go and stops watching it. Called when the app quits.
    /// A server the app started stops with it.
    pub fn release(&self) {
        let supervisor = {
            let mut state = self.state();
            state.stopping = true;
            state.connection = None;
            state.supervisor.take()
        };
        self.stopped.notify_all();
        if let Some(supervisor) = supervisor {
            let _ = supervisor.join();
        }
    }

    /// Ends the server the app started and starts it again at once. No crash:
    /// it is neither delayed nor counted as one. A server the app found
    /// running is left alone.
    pub fn restart(&self) {
        self.state().restart = true;
    }

    /// Takes back a [`Self::restart`] that has not begun: the server keeps
    /// running. Once one begins, [`Self::connection`] is `None` until the
    /// fresh server answers.
    pub fn keep_running(&self) {
        self.state().restart = false;
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Waits for `duration`, or less when the app quits. Says whether it quits.
    fn stopping_within(&self, duration: Duration) -> bool {
        let (state, _) = self
            .stopped
            .wait_timeout_while(self.state(), duration, |state| !state.stopping)
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.stopping
    }

    /// Runs the server again each time it ends, until the app quits.
    fn supervise(&self) {
        let mut failures = 0;
        // The server keeps its port from one run to the next, so the devices
        // that were added find it again. When it cannot have that port, it
        // takes any free one.
        // A local development copy must leave the usual port free, even
        // when it starts before the installed app.
        let initial = if tauri::is_dev() {
            Port::AnyFree
        } else {
            Port::Saved
        };
        let mut port = initial;
        while !self.state().stopping {
            let started = Instant::now();
            let ended = match self.running_server() {
                Found::None => match self.run_once(port) {
                    // The app quits, or asked for a fresh server.
                    Ok(()) => {
                        failures = 0;
                        continue;
                    }
                    ended => ended,
                },
                Found::Ours(port) => {
                    self.adopt(port);
                    failures = 0;
                    Ok(())
                }
                Found::Outdated(port) => {
                    self.stop_outdated(port);
                    continue;
                }
                Found::Starting => {
                    if self.stopping_within(STARTING_CHECK_INTERVAL) {
                        return;
                    }
                    continue;
                }
            };
            self.state().connection = None;
            if self.stopping_within(Duration::ZERO) {
                return;
            }
            port = match &ended {
                Err(Ended::BeforeItListened(_)) if port == Port::Saved => Port::AnyFree,
                _ => initial,
            };
            failures = if failures == 0 {
                0
            } else if started.elapsed() >= HEALTHY_AFTER {
                1
            } else {
                failures + 1
            };
            // Another port is tried at once: nothing was wrong but the port.
            // A server the app did not start ended as it should: the app
            // starts its own at once.
            let delay = if (initial == Port::Saved && port == Port::AnyFree && failures == 1)
                || failures == 0
            {
                Duration::ZERO
            } else {
                restart_delay(failures)
            };
            let reason = match ended {
                Ok(()) => String::new(),
                Err(Ended::BeforeItListened(error) | Ended::Later(error)) => {
                    format!(" ({error:#})")
                }
            };
            log::warn!("ServeMate stopped{reason}; starting it again in {delay:?}");
            if self.stopping_within(delay) {
                return;
            }
            failures = failures.max(1);
        }
    }

    /// Whether a server already runs for the app's folder, and which.
    fn running_server(&self) -> Found {
        // A server that runs holds the lock; nothing else takes it.
        match take_lock(&self.home) {
            Ok(Some(_free)) => return Found::None,
            Ok(None) => {}
            Err(error) => {
                log::warn!("ServeMate's lock cannot be read: {error:#}");
                return Found::None;
            }
        }
        let Some(running) = running_note(&self.home) else {
            return Found::Starting;
        };
        #[derive(Deserialize)]
        struct Info {
            name: String,
            id: String,
        }
        let address = format!("http://127.0.0.1:{}", running.port);
        let info = tauri::async_runtime::block_on(async {
            let response = self.http.get(format!("{address}/v1/info")).send().await;
            response.ok()?.json::<Info>().await.ok()
        });
        let ours = info.is_some_and(|info| {
            SERVER_NAMES.contains(&info.name.as_str()) && Some(info.id) == self.id()
        });
        if !ours {
            return Found::Starting;
        }
        if Binary::of(&self.binary).is_some_and(|ours| ours.same_as(&running.binary)) {
            Found::Ours(running.port)
        } else {
            Found::Outdated(running.port)
        }
    }

    /// Uses the server that runs at `port`, which the app did not start, for
    /// as long as it answers or until the app quits.
    fn adopt(&self, port: u16) {
        let Some(saved) = saved_settings(&self.home) else {
            return;
        };
        let address = format!("http://127.0.0.1:{port}");
        {
            let mut state = self.state();
            if state.stopping {
                return;
            }
            state.connection = Some(Connection {
                address: address.clone(),
                key: Some(saved.key),
                pin: None,
            });
        }
        log::info!("ServeMate already runs at {address}; the app uses it");
        let mut unanswered = 0;
        while !self.stopping_within(ADOPTED_CHECK_INTERVAL) {
            let answers = tauri::async_runtime::block_on(async {
                let response = self.http.get(format!("{address}/v1/info")).send().await;
                response.is_ok_and(|response| response.status().is_success())
            });
            unanswered = if answers { 0 } else { unanswered + 1 };
            if unanswered >= 2 {
                log::info!("The ServeMate the app used stopped");
                return;
            }
        }
    }

    /// Stops the server of another binary at `port`, and waits until it is
    /// gone: after an update, a server an earlier version left running may
    /// still run.
    fn stop_outdated(&self, port: u16) {
        log::info!("ServeMate of another version runs; the app starts its own");
        // Stopping takes the Server Key, which is in the server's settings.
        let key = saved_settings(&self.home)
            .map(|saved| saved.key)
            .unwrap_or_default();
        let asked = tauri::async_runtime::block_on(async {
            self.http
                .post(format!("http://127.0.0.1:{port}/v1/stop"))
                .bearer_auth(key)
                .send()
                .await
                .and_then(reqwest::Response::error_for_status)
        });
        if let Err(error) = asked {
            log::warn!("ServeMate of another version was not stopped: {error}");
        }
        let started = Instant::now();
        while started.elapsed() < STOP_TIMEOUT && !self.stopping_within(STARTING_CHECK_INTERVAL) {
            if take_lock(&self.home).is_ok_and(|free| free.is_some()) {
                return;
            }
        }
    }

    /// Starts the server and returns when it has ended: `Ok` when the app
    /// quits or asked for a fresh one.
    fn run_once(&self, port: Port) -> Result<(), Ended> {
        let port = match port {
            Port::Saved => saved_settings(&self.home).map_or(DEFAULT_PORT, |saved| saved.port),
            Port::AnyFree => 0,
        };
        let (mut child, said_port) = {
            // Under the lock, so the app cannot quit between the check and
            // the start and leave a server behind.
            let state = self.state();
            if state.stopping {
                return Ok(());
            }
            spawn(&self.binary, &self.home, port)
                .with_context(|| format!("cannot start {}", self.binary.display()))
                .map_err(Ended::BeforeItListened)?
        };
        let ended = self.watch(&mut child, &said_port);
        if self.stopping_within(Duration::ZERO) {
            // The app quits. Closing the server's standard input tells it
            // the app is gone, and it stops.
            drop(child.stdin.take());
            return ended;
        }
        if ended.is_ok() {
            // A fresh server was asked for: this one stops the same way.
            drop(child.stdin.take());
            let asked = Instant::now();
            while asked.elapsed() < STOP_TIMEOUT && matches!(child.try_wait(), Ok(None)) {
                if self.stopping_within(ANSWER_CHECK_INTERVAL) {
                    return ended;
                }
            }
        }
        // The server ended or never listened: no server is left behind.
        let _ = child.kill();
        let _ = child.wait();
        ended
    }

    /// Waits until the server says where it listens, shares that, then waits
    /// until it ends, the app quits or a fresh server is asked for.
    fn watch(&self, child: &mut Child, said_port: &mpsc::Receiver<u16>) -> Result<(), Ended> {
        let started = Instant::now();
        let port = loop {
            match said_port.recv_timeout(ANSWER_CHECK_INTERVAL) {
                Ok(port) => break port,
                Err(RecvTimeoutError::Timeout) if started.elapsed() < ANSWER_TIMEOUT => {}
                Err(RecvTimeoutError::Timeout) => {
                    return Err(Ended::BeforeItListened(anyhow::anyhow!(
                        "it did not say where it listens in time"
                    )))
                }
                // Its output closed without a port: it could not listen,
                // most often because another program has the port.
                Err(RecvTimeoutError::Disconnected) => {
                    let status = child
                        .wait()
                        .map_err(|error| Ended::BeforeItListened(error.into()))?;
                    return Err(Ended::BeforeItListened(anyhow::anyhow!(
                        "it ended before it listened: {status}"
                    )));
                }
            }
            if self.stopping_within(Duration::ZERO) {
                return Ok(());
            }
        };
        let address = format!("http://127.0.0.1:{port}");
        // The server wrote its settings before it listened.
        let key = saved_settings(&self.home)
            .context("its settings cannot be read")
            .map_err(Ended::Later)?
            .key;
        {
            // Under the lock, so a connection is never shared after the app
            // began to quit.
            let mut state = self.state();
            if state.stopping {
                return Ok(());
            }
            state.restart = false;
            state.connection = Some(Connection {
                address: address.clone(),
                key: Some(key),
                pin: None,
            });
        }
        log::info!(
            "ServeMate answers at {address} after {:?}",
            started.elapsed()
        );
        while !self.stopping_within(WATCH_INTERVAL) {
            let ended = child
                .try_wait()
                .map_err(|error| Ended::Later(error.into()))?;
            if let Some(status) = ended {
                return Err(Ended::Later(anyhow::anyhow!("{status}")));
            }
            let mut state = self.state();
            if state.restart {
                // Requests wait for the fresh server from here on.
                state.connection = None;
                log::info!("ServeMate restarts, as the app asked");
                return Ok(());
            }
        }
        Ok(())
    }
}

/// What runs for the app's folder.
enum Found {
    /// Nothing: the app starts its server.
    None,
    /// A server of the app's own binary, at this port: the app uses it.
    Ours(u16),
    /// A server of another binary, at this port: the app stops it.
    Outdated(u16),
    /// A server that does not answer yet.
    Starting,
}

/// What a running server notes in its folder (`running.json`).
#[derive(Deserialize)]
struct Running {
    port: u16,
    binary: Binary,
}

/// Which binary a server is: where it is, and its size and time, which
/// change when an update replaces it in place.
#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
struct Binary {
    path: String,
    bytes: u64,
    modified: u64,
}

impl Binary {
    /// Whether `other` is this binary. A path may be written either way on
    /// Windows: resolved (`\\?\C:\…`) or not, in either case.
    fn same_as(&self, other: &Self) -> bool {
        let plain = |path: &str| {
            let path = plain_path(Path::new(path));
            if cfg!(windows) {
                path.to_lowercase()
            } else {
                path
            }
        };
        plain(&self.path) == plain(&other.path)
            && self.bytes == other.bytes
            && self.modified == other.modified
    }

    fn of(path: &Path) -> Option<Self> {
        let metadata = std::fs::metadata(path).ok()?;
        let modified = metadata
            .modified()
            .ok()?
            .duration_since(std::time::UNIX_EPOCH)
            .ok()?
            .as_secs();
        Some(Self {
            path: path.to_string_lossy().into_owned(),
            bytes: metadata.len(),
            modified,
        })
    }
}

/// `path` as a person writes it: without the `\\?\` that marks a resolved
/// Windows path.
fn plain_path(path: &Path) -> String {
    let path = path.to_string_lossy();
    match path.strip_prefix(r"\\?\") {
        Some(plain) if !plain.starts_with(r"UNC\") => plain.to_string(),
        _ => path.into_owned(),
    }
}

fn running_note(home: &Path) -> Option<Running> {
    serde_json::from_slice(&std::fs::read(home.join("running.json")).ok()?).ok()
}

/// The server's lock in `home`, when no server holds it; dropping it frees
/// it again.
fn take_lock(home: &Path) -> std::io::Result<Option<std::fs::File>> {
    std::fs::create_dir_all(home)?;
    let file = std::fs::File::options()
        .create(true)
        .truncate(false)
        .write(true)
        .open(home.join("server.lock"))?;
    match file.try_lock() {
        Ok(()) => Ok(Some(file)),
        Err(std::fs::TryLockError::WouldBlock) => Ok(None),
        Err(std::fs::TryLockError::Error(error)) => Err(error),
    }
}

/// The port a run of the server asks for.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Port {
    /// The one in its settings; the usual one before its first run.
    Saved,
    /// Whichever is free: the server says which it got.
    AnyFree,
}

/// When a run of the server ended by itself.
enum Ended {
    /// Before it listened: it may not have got its port.
    BeforeItListened(anyhow::Error),
    Later(anyhow::Error),
}

/// The names a ServeMate gives itself (`GET /v1/info`): its own, and the
/// one earlier versions of the app shipped it under, which may still run
/// after an update and must be stopped.
const SERVER_NAMES: [&str; 3] = ["ServeMate", "ServerMate", "TalkMate Server"];

/// ServeMate's binary (`servemate`) as the app ships it: under the name
/// earlier versions gave it, so a server they left running is known as the
/// app's, and nothing an installer or a firewall rule names changes.
pub(crate) const BINARY_NAME: &str = if cfg!(windows) {
    "talkmate-server.exe"
} else {
    "talkmate-server"
};

/// Starts the server at `binary` on `port`, hidden; port 0 is any free one.
/// The receiver gets the port the server listens on, once it does, and
/// closes without one when the server's output ends first.
fn spawn(binary: &Path, home: &Path, port: u16) -> std::io::Result<(Child, mpsc::Receiver<u16>)> {
    let mut command = Command::new(binary);
    command
        // As the app's own server, its models change only with the app.
        .args(["serve", "--stop-with-parent", "--app-managed"])
        .args(["--port", &port.to_string()])
        .arg("--home")
        .arg(home)
        // The server learns the app is gone when this closes, which it does
        // however the app ends.
        .stdin(Stdio::piped())
        // The server writes one line there: the port it listens on.
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        command.creation_flags(CREATE_NO_WINDOW);
        #[cfg(debug_assertions)]
        command.env(
            "SERVEMATE_DEV_LAN",
            if crate::paired_computer::lan_enabled() {
                "1"
            } else {
                "0"
            },
        );
    }
    let mut child = command.spawn()?;
    if let Some(log_lines) = child.stderr.take() {
        // The server's log joins the app's.
        std::thread::spawn(move || {
            use std::io::BufRead;
            for line in std::io::BufReader::new(log_lines)
                .lines()
                .map_while(Result::ok)
            {
                log::info!("ServeMate: {line}");
            }
        });
    }
    let (say_port, said_port) = mpsc::channel();
    if let Some(output) = child.stdout.take() {
        std::thread::spawn(move || {
            use std::io::BufRead;
            let mut lines = std::io::BufReader::new(output).lines();
            if let Some(port) = lines
                .by_ref()
                .map_while(Result::ok)
                .find_map(|line| listening_port(&line))
            {
                let _ = say_port.send(port);
            }
            // Read to the end, so the server never waits on a full pipe.
            lines.for_each(drop);
        });
    }
    Ok((child, said_port))
}

/// The port in the line a server writes once it listens: `port=47800`.
fn listening_port(line: &str) -> Option<u16> {
    line.trim().strip_prefix(PORT_LINE)?.parse().ok()
}

/// The settings the server keeps in its folder.
#[derive(Deserialize)]
struct SavedSettings {
    key: String,
    #[serde(default)]
    id: String,
    #[serde(default = "default_port")]
    port: u16,
}

fn default_port() -> u16 {
    DEFAULT_PORT
}

/// `None` before the server's first run, which writes them.
fn saved_settings(home: &Path) -> Option<SavedSettings> {
    serde_json::from_slice(&std::fs::read(home.join("config.json")).ok()?).ok()
}

/// How long to wait before start number `failures + 1`: one second, then
/// twice as long each time, up to [`LONGEST_RESTART_DELAY`].
fn restart_delay(failures: u32) -> Duration {
    let doublings = failures.saturating_sub(1).min(16);
    Duration::from_secs(1 << doublings).min(LONGEST_RESTART_DELAY)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_server_that_keeps_dying_is_restarted_less_and_less_often() {
        let delays: Vec<u64> = (1..=7)
            .map(|failures| restart_delay(failures).as_secs())
            .collect();
        assert_eq!(delays, [1, 2, 4, 8, 16, 30, 30]);
        assert_eq!(restart_delay(u32::MAX), LONGEST_RESTART_DELAY);
    }

    #[test]
    fn the_port_is_read_from_the_one_line_the_server_writes() {
        assert_eq!(listening_port("port=47800"), Some(47800));
        assert_eq!(listening_port("port=50123\r"), Some(50123));
        // Nothing else is a port: not a log line, not a port that cannot be.
        for line in [
            "",
            "ServeMate is running.",
            "port=",
            "port=70000",
            "port=4x",
        ] {
            assert_eq!(listening_port(line), None, "{line:?}");
        }
    }

    #[test]
    fn the_key_and_port_come_from_the_servers_own_settings() {
        let home = tempfile::tempdir().unwrap();
        assert!(saved_settings(home.path()).is_none());
        std::fs::write(home.path().join("config.json"), r#"{"key":"tms_x"}"#).unwrap();
        let saved = saved_settings(home.path()).unwrap();
        assert_eq!((saved.key.as_str(), saved.port), ("tms_x", DEFAULT_PORT));
        std::fs::write(
            home.path().join("config.json"),
            r#"{"key":"tms_x","port":50123,"id":"abc"}"#,
        )
        .unwrap();
        assert_eq!(saved_settings(home.path()).unwrap().port, 50123);
    }

    #[test]
    fn a_resolved_windows_path_is_written_plainly() {
        let plain = |path: &str| plain_path(Path::new(path));
        assert_eq!(plain(r"\\?\C:\Apps\talkmate.exe"), r"C:\Apps\talkmate.exe");
        assert_eq!(plain(r"C:\Apps\talkmate.exe"), r"C:\Apps\talkmate.exe");
        // A network path keeps its form.
        assert_eq!(plain(r"\\?\UNC\pc\share\t.exe"), r"\\?\UNC\pc\share\t.exe");
    }

    #[test]
    fn quitting_stops_the_supervisor_even_when_an_outdated_server_refuses_to_stop() {
        use std::io::{BufRead, BufReader, Write};
        let home = tempfile::tempdir().unwrap();
        let _lock = take_lock(home.path()).unwrap().unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let binary = Binary::of(&std::env::current_exe().unwrap()).unwrap();
        let note = serde_json::json!({"pid": 7, "port": port, "binary": binary});
        std::fs::write(home.path().join("running.json"), note.to_string()).unwrap();
        std::fs::write(
            home.path().join("config.json"),
            r#"{"key":"test","id":"old"}"#,
        )
        .unwrap();
        let server = Arc::new(BundledServer {
            binary: home.path().join("other"),
            home: home.path().into(),
            http: reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(2))
                .build()
                .unwrap(),
            state: Mutex::default(),
            stopped: Condvar::new(),
        });
        let supervisor = Arc::clone(&server);
        server.state().supervisor = Some(std::thread::spawn(move || supervisor.supervise()));
        listener.set_nonblocking(true).unwrap();
        let answer = |expected: &str, code: &str, body: &str| {
            let start = Instant::now();
            let mut peer = loop {
                match listener.accept() {
                    Ok((peer, _)) => break peer,
                    Err(error)
                        if error.kind() == std::io::ErrorKind::WouldBlock
                            && start.elapsed() < Duration::from_secs(5) =>
                    {
                        std::thread::sleep(Duration::from_millis(10))
                    }
                    Err(error) => panic!("waiting for {expected}: {error}"),
                }
            };
            // On Windows accepted sockets inherit the listener's nonblocking mode.
            peer.set_nonblocking(false).unwrap();
            peer.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let mut lines = BufReader::new(&peer).lines();
            assert!(lines.next().unwrap().unwrap().starts_with(expected));
            assert!(lines.any(|line| line.unwrap().is_empty()));
            write!(
                peer,
                "HTTP/1.1 {code}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            )
            .unwrap();
        };
        answer(
            "GET /v1/info ",
            "200 OK",
            r#"{"id":"old","name":"ServeMate"}"#,
        );
        answer("POST /v1/stop ", "403 Forbidden", "");
        // A new probe would wait for a reply. Quitting must not make one.
        server.release();
        assert_eq!(
            listener.accept().unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
    }

    #[test]
    fn a_restart_the_app_asks_for_is_not_delayed_as_a_crash_is() {
        // Says a port, then runs until its standard input closes. Each run
        // adds a line to `runs`.
        let home = tempfile::tempdir().unwrap();
        let (name, script) = if cfg!(windows) {
            (
                "server.cmd",
                "@echo run>>\"%~dp0runs\"\r\n@echo port=50123\r\n@more >nul\r\n",
            )
        } else {
            (
                "server",
                "#!/bin/sh\necho run >>\"$(dirname \"$0\")/runs\"\necho port=50123\ncat >/dev/null\n",
            )
        };
        let binary = home.path().join(name);
        std::fs::write(&binary, script).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        std::fs::write(home.path().join("config.json"), r#"{"key":"test"}"#).unwrap();
        let server = Arc::new(BundledServer {
            binary,
            home: home.path().into(),
            http: reqwest::Client::new(),
            state: Mutex::default(),
            stopped: Condvar::new(),
        });
        let supervisor = Arc::clone(&server);
        server.state().supervisor = Some(std::thread::spawn(move || supervisor.supervise()));
        let runs = || {
            std::fs::read_to_string(home.path().join("runs")).map_or(0, |runs| runs.lines().count())
        };
        let wait_for_run = |run: usize| {
            let started = Instant::now();
            while runs() < run || server.connection().is_none() {
                assert!(started.elapsed() < Duration::from_secs(10), "run {run}");
                std::thread::sleep(Duration::from_millis(10));
            }
        };
        wait_for_run(1);
        // As crashes, these would wait 0, 2, 4 and 8 seconds.
        let started = Instant::now();
        for run in 2..=5 {
            server.restart();
            wait_for_run(run);
        }
        assert!(started.elapsed() < Duration::from_secs(8));
        // Nothing asked for: it keeps running.
        std::thread::sleep(WATCH_INTERVAL * 2);
        assert_eq!(runs(), 5);
        // Taken back at any moment: either it had begun, and requests wait
        // for the fresh server, or the one they are sent to keeps running.
        let mut run = 5;
        for wait in (0..=300).step_by(50) {
            server.restart();
            std::thread::sleep(Duration::from_millis(wait));
            server.keep_running();
            if server.connection().is_none() || runs() > run {
                run += 1;
                wait_for_run(run);
            }
            std::thread::sleep(WATCH_INTERVAL * 2);
            assert_eq!(runs(), run, "taken back after {wait} ms");
        }
        assert!(run < 5 + 7, "no restart was taken back in time");
        server.release();
        assert!(server.connection().is_none());
    }

    #[test]
    fn the_app_knows_a_running_server_by_its_lock_and_its_note() {
        let home = tempfile::tempdir().unwrap();
        // Nothing runs: the lock is free, and freed again once dropped.
        assert!(take_lock(home.path()).unwrap().is_some());
        let running = take_lock(home.path()).unwrap().unwrap();
        assert!(take_lock(home.path()).unwrap().is_none());
        assert!(running_note(home.path()).is_none());
        // The note a server writes, read back.
        let binary = Binary::of(&std::env::current_exe().unwrap()).unwrap();
        let note = serde_json::json!({ "pid": 7, "port": 50123, "binary": binary });
        std::fs::write(home.path().join("running.json"), note.to_string()).unwrap();
        let read = running_note(home.path()).unwrap();
        assert_eq!((read.port, read.binary), (50123, binary));
        drop(running);
        assert!(take_lock(home.path()).unwrap().is_some());
    }
}
