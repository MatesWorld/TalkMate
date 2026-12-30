//! This computer answering its paired devices: HTTPS on its own port, with
//! its own key (`Identity`), on every network it is on. Only while Network
//! access is on. See `wire.rs` for what it answers.

use std::convert::Infallible;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use http_body_util::{BodyExt, Full, Limited};
use hyper::body::{Bytes, Incoming};
use hyper::header::{HeaderValue, AUTHORIZATION, CONTENT_TYPE};
use hyper::{Method, Request, Response, StatusCode};
use hyper_util::rt::{TokioIo, TokioTimer};
use serde::de::DeserializeOwned;
use serde::Serialize;

use super::data::Data;
use super::wire::{self, DEVICE_HEADER};
use super::{NetworkSync, Refused};

/// The largest request taken: a page of changes, which holds one item of
/// up to 8 MB.
const MAX_BODY: usize = 24 * 1024 * 1024;
const MAX_PAIRING: usize = 16 * 1024;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const READ_TIMEOUT: Duration = Duration::from_secs(60);
/// How long an idle connection may wait for its next request.
const IDLE_TIMEOUT: Duration = Duration::from_secs(30);

/// The listener, for as long as this lives.
pub struct Listener {
    pub port: u16,
    _stop: tokio::sync::watch::Sender<bool>,
}

/// Starts answering on `port`, or on any free port when that one is taken.
pub async fn listen<D: Data>(
    sync: Arc<NetworkSync>,
    data: D,
    port: u16,
) -> anyhow::Result<Listener> {
    let identity = sync.identity()?;
    let host = if crate::paired_computer::lan_enabled() {
        std::net::Ipv4Addr::UNSPECIFIED
    } else {
        std::net::Ipv4Addr::LOCALHOST
    };
    let socket = match tokio::net::TcpListener::bind((host, port)).await {
        Ok(socket) => socket,
        Err(error) if port != 0 => {
            log::info!("Port {port} is taken ({error}); network sync takes another");
            tokio::net::TcpListener::bind((host, 0)).await?
        }
        Err(error) => return Err(error.into()),
    };
    serve(socket, sync, data, identity.tls.clone()).await
}

async fn serve<D: Data>(
    socket: tokio::net::TcpListener,
    sync: Arc<NetworkSync>,
    data: D,
    tls: Arc<rustls::ServerConfig>,
) -> anyhow::Result<Listener> {
    let port = socket.local_addr()?.port();
    let acceptor = tokio_rustls::TlsAcceptor::from(tls);
    let (stop, mut stopped) = tokio::sync::watch::channel(false);
    let connections = Arc::new(tokio::sync::Semaphore::new(24));
    tokio::spawn(async move {
        loop {
            let accepted = tokio::select! {
                _ = stopped.changed() => break,
                accepted = socket.accept() => accepted,
            };
            let Ok((stream, remote)) = accepted else {
                continue;
            };
            let Ok(permit) = connections.clone().try_acquire_owned() else {
                continue;
            };
            let (acceptor, sync, data, mut stopped) = (
                acceptor.clone(),
                Arc::clone(&sync),
                data.clone(),
                stopped.clone(),
            );
            tokio::spawn(async move {
                let _permit = permit;
                let Ok(Ok(stream)) =
                    tokio::time::timeout(HANDSHAKE_TIMEOUT, acceptor.accept(stream)).await
                else {
                    return;
                };
                let service = hyper::service::service_fn(move |request| {
                    let (sync, data) = (Arc::clone(&sync), data.clone());
                    async move { Ok::<_, Infallible>(handle(&sync, &data, remote, request).await) }
                });
                let connection = hyper::server::conn::http1::Builder::new()
                    .timer(TokioTimer::new())
                    .header_read_timeout(IDLE_TIMEOUT)
                    .serve_connection(TokioIo::new(stream), service);
                tokio::pin!(connection);
                tokio::select! {
                    _ = connection.as_mut() => {}
                    // Network access went off: open connections end too.
                    _ = stopped.changed() => {}
                }
            });
        }
    });
    Ok(Listener { port, _stop: stop })
}

async fn handle<D: Data>(
    sync: &NetworkSync,
    data: &D,
    remote: SocketAddr,
    request: Request<Incoming>,
) -> Response<Full<Bytes>> {
    if !sync.enabled() {
        return refused(Refused::new(
            503,
            "off",
            "network access is off on this device",
        ));
    }
    let remote = Some(remote.ip().to_canonical().to_string());
    let method = request.method().clone();
    let path = request.uri().path().to_string();
    let header = |name: &str| {
        request
            .headers()
            .get(name)
            .and_then(|value| value.to_str().ok())
            .map(str::to_string)
    };
    let device = header(DEVICE_HEADER);
    let key = header(AUTHORIZATION.as_str())
        .and_then(|value| value.strip_prefix("Bearer ").map(str::to_string));
    let receipt = header("x-talkmate-receipt");
    let body = request.into_body();
    match (method, path.as_str()) {
        (Method::GET, "/peer/v1/hello") => {
            // A caller checking a pinned key only needs the corresponding
            // device id. Keep all addresses and names behind authentication.
            reply(Ok(serde_json::json!({ "id": sync.config().device })))
        }
        (Method::GET, "/peer/v1/pair/available") => {
            let available = super::lock(&sync.code)
                .as_ref()
                .is_some_and(|code| code.digits_live(std::time::Instant::now()));
            reply(Ok(serde_json::json!({ "available": available })))
        }
        (Method::POST, "/peer/v1/pair/start") => match read(body, MAX_PAIRING).await {
            Ok(start) => reply(sync.pair_start(start)),
            Err(refusal) => refused(refusal),
        },
        (Method::POST, "/peer/v1/pair/redeem") => match read(body, MAX_PAIRING).await {
            Ok(finish) => reply(sync.redeem(finish)),
            Err(refusal) => refused(refusal),
        },
        (Method::POST, "/peer/v1/pair/finish") => match read(body, MAX_PAIRING).await {
            Ok(finish) => reply(sync.pair_finish(finish, remote).await),
            Err(refusal) => refused(refusal),
        },
        (Method::POST, "/peer/v1/pair/link") => match read(body, MAX_PAIRING).await {
            Ok(link) => reply(sync.pair_link(link).await),
            Err(refusal) => refused(refusal),
        },
        (Method::POST, "/peer/v1/settings") => {
            if let Err(refusal) = sync.authenticate(device.as_deref(), key.as_deref()) {
                return refused(refusal);
            }
            let choices = match read::<super::config::Choices>(body, MAX_PAIRING).await {
                Ok(value) => value,
                Err(error) => return refused(error),
            };
            let _guard = sync.ledger.lock().await;
            match sync.authenticate(device.as_deref(), key.as_deref()) {
                Ok(peer) => reply(
                    sync.merge_choices(&peer.id, &choices)
                        .map_err(Refused::failed),
                ),
                Err(error) => refused(error),
            }
        }
        (Method::POST, "/peer/v1/sync") => {
            if let Err(refusal) = sync.authenticate(device.as_deref(), key.as_deref()) {
                return refused(refusal);
            }
            match read::<wire::SyncBody>(body, MAX_BODY).await {
                Ok(body) => reply(
                    sync.answer(
                        data,
                        device.as_deref().unwrap_or_default(),
                        key.as_deref().unwrap_or_default(),
                        body,
                        remote,
                        receipt.as_deref(),
                    )
                    .await,
                ),
                Err(refusal) => refused(refusal),
            }
        }
        (Method::POST, "/peer/v1/received") => {
            let _guard = sync.ledger.lock().await;
            match sync.authenticate(device.as_deref(), key.as_deref()) {
                Ok(device) => reply(sync.received(&device.id).map(|()| serde_json::json!({}))),
                Err(error) => refused(error),
            }
        }
        (Method::POST, "/peer/v1/forget") => {
            match sync.authenticate(device.as_deref(), key.as_deref()) {
                Ok(device) => reply(sync.forgotten(&device).map(|()| serde_json::json!({}))),
                Err(refusal) => refused(refusal),
            }
        }
        _ => refused(Refused::new(404, "not_found", "no such request")),
    }
}

/// Reads a JSON body of at most [`MAX_BODY`].
async fn read<T: DeserializeOwned>(body: Incoming, limit: usize) -> Result<T, Refused> {
    let collected = tokio::time::timeout(READ_TIMEOUT, Limited::new(body, limit).collect())
        .await
        .map_err(|_| Refused::new(408, "timeout", "the request took too long"))?
        .map_err(|_| Refused::new(413, "too_large", "the request is too large"))?;
    serde_json::from_slice(&collected.to_bytes())
        .map_err(|error| Refused::new(400, "bad_request", format!("unreadable request: {error}")))
}

fn reply<T: Serialize>(result: Result<T, Refused>) -> Response<Full<Bytes>> {
    match result {
        Ok(value) => json(StatusCode::OK, &value),
        Err(refusal) => refused(refusal),
    }
}

fn refused(refusal: Refused) -> Response<Full<Bytes>> {
    let status = StatusCode::from_u16(refusal.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    json(
        status,
        &wire::Failure {
            error: wire::Problem {
                problem: refusal.problem.to_string(),
                message: refusal.message,
            },
        },
    )
}

fn json<T: Serialize>(status: StatusCode, value: &T) -> Response<Full<Bytes>> {
    let body = serde_json::to_vec(value).unwrap_or_default();
    let mut response = Response::new(Full::new(Bytes::from(body)));
    *response.status_mut() = status;
    response
        .headers_mut()
        .insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    response
}
