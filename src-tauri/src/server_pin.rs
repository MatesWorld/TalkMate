//! How this app knows another computer's ServeMate: by its key.
//!
//! A server reached over the network answers only over TLS, with a
//! certificate it made itself. No certificate authority vouches for it, so
//! this app trusts none: it pins the server's key by its fingerprint, the
//! SHA-256 of the certificate's SubjectPublicKeyInfo. A connection to a
//! server with another key fails in its handshake, before any request (and
//! its key) is sent. The fingerprint is learnt once, when the computers pair
//! (`paired_computer.rs`), and kept with the pairing.

use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{DigitallySignedStruct, SignatureScheme};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use sha2::{Digest, Sha256};

/// How long a new connection to another computer may take.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(3);

/// The SHA-256 of a server key's SubjectPublicKeyInfo. Written as 64
/// lowercase hex digits.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Fingerprint(pub [u8; 32]);

impl Fingerprint {
    /// The fingerprint of the key in `certificate`; `None` when it cannot
    /// be read.
    pub fn of(certificate: &CertificateDer<'_>) -> Option<Self> {
        let parsed = rustls::server::ParsedCertificate::try_from(certificate).ok()?;
        Some(Self(
            Sha256::digest(parsed.subject_public_key_info().as_ref()).into(),
        ))
    }
}

impl fmt::Display for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.iter().try_for_each(|byte| write!(f, "{byte:02x}"))
    }
}

impl fmt::Debug for Fingerprint {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Fingerprint({self})")
    }
}

impl std::str::FromStr for Fingerprint {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let wrong = || format!("{text:?} is not a key fingerprint");
        if text.len() != 64 || !text.is_ascii() {
            return Err(wrong());
        }
        let mut bytes = [0u8; 32];
        for (byte, pair) in bytes.iter_mut().zip(text.as_bytes().chunks(2)) {
            let pair = std::str::from_utf8(pair).map_err(|_| wrong())?;
            *byte = u8::from_str_radix(pair, 16).map_err(|_| wrong())?;
        }
        Ok(Self(bytes))
    }
}

impl Serialize for Fingerprint {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.collect_str(self)
    }
}

impl<'de> Deserialize<'de> for Fingerprint {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        String::deserialize(deserializer)?
            .parse()
            .map_err(serde::de::Error::custom)
    }
}

/// The key a client's connections must show. Fixed for a paired computer.
/// While pairing it is learnt from the first handshake, and every later
/// connection of the same client must show the same one.
#[derive(Debug)]
pub struct KeyPin {
    expected: Mutex<Option<Fingerprint>>,
    provider: Arc<CryptoProvider>,
    /// Whether another key was logged: the paired computer is asked every
    /// few seconds, and one warning says it.
    warned: AtomicBool,
}

impl KeyPin {
    /// A pin to `fingerprint`, or one to learn when `None`.
    pub fn new(fingerprint: Option<Fingerprint>) -> Arc<Self> {
        Arc::new(Self {
            expected: Mutex::new(fingerprint),
            provider: Arc::new(rustls::crypto::ring::default_provider()),
            warned: AtomicBool::new(false),
        })
    }

    /// The key the connections showed, once one did.
    pub fn fingerprint(&self) -> Option<Fingerprint> {
        *self.expected.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// A client whose every connection shows this key. It follows no
    /// redirect: one could send a request on to an address without TLS.
    /// Connections stay open between requests, and a new one resumes the TLS
    /// session, so a dictation pays for no handshake. There is no fallback:
    /// without this client, nothing is sent.
    pub fn client(self: &Arc<Self>) -> Result<reqwest::Client, String> {
        let config = rustls::ClientConfig::builder_with_provider(Arc::clone(&self.provider))
            .with_safe_default_protocol_versions()
            .map_err(|error| error.to_string())?
            .dangerous()
            .with_custom_certificate_verifier(Arc::clone(self) as Arc<dyn ServerCertVerifier>)
            .with_no_client_auth();
        reqwest::Client::builder()
            .use_preconfigured_tls(config)
            .https_only(true)
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(CONNECT_TIMEOUT)
            .pool_idle_timeout(None)
            .build()
            .map_err(|error| error.to_string())
    }
}

impl ServerCertVerifier for KeyPin {
    fn verify_server_cert(
        &self,
        certificate: &CertificateDer<'_>,
        _: &[CertificateDer<'_>],
        _: &ServerName<'_>,
        _: &[u8],
        _: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let shown = Fingerprint::of(certificate).ok_or(rustls::Error::InvalidCertificate(
            rustls::CertificateError::BadEncoding,
        ))?;
        let mut expected = self.expected.lock().unwrap_or_else(|e| e.into_inner());
        match *expected {
            Some(pinned) if pinned == shown => Ok(ServerCertVerified::assertion()),
            Some(pinned) => {
                if !self.warned.swap(true, Ordering::Relaxed) {
                    log::warn!("A server showed the key {shown}, not the pinned {pinned}");
                }
                Err(rustls::Error::InvalidCertificate(
                    rustls::CertificateError::ApplicationVerificationFailure,
                ))
            }
            None => {
                *expected = Some(shown);
                Ok(ServerCertVerified::assertion())
            }
        }
    }

    // The handshake's signature proves the server holds the key it showed.
    fn verify_tls12_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signed: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            certificate,
            signed,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        certificate: &CertificateDer<'_>,
        signed: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            certificate,
            signed,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A TLS server on this computer with a key of its own, for one test,
    /// that gives every request `answer`: a JSON body, or a whole reply.
    /// An empty answer holds the connection open without sending headers.
    /// Returns its address and its key's fingerprint, and says through the
    /// channel whatever a client sent it after the handshake.
    pub(crate) async fn tls_server(
        answer: &'static str,
    ) -> (
        String,
        Fingerprint,
        tokio::sync::mpsc::UnboundedReceiver<Vec<u8>>,
    ) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let key = rcgen::KeyPair::generate().unwrap();
        let fingerprint = Fingerprint(Sha256::digest(key.public_key_der()).into());
        let certificate = rcgen::CertificateParams::new(vec!["talkmate-server".into()])
            .unwrap()
            .self_signed(&key)
            .unwrap();
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(
            rustls::crypto::ring::default_provider(),
        ))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![certificate.der().clone()],
            rustls::pki_types::PrivateKeyDer::try_from(key.serialize_der()).unwrap(),
        )
        .unwrap();
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = format!(
            "https://127.0.0.1:{}",
            listener.local_addr().unwrap().port()
        );
        let (heard, hear) = tokio::sync::mpsc::unbounded_channel();
        tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                let Ok(mut tls) = acceptor.accept(stream).await else {
                    continue;
                };
                let mut request = vec![0u8; 8192];
                let read = tls.read(&mut request).await.unwrap_or(0);
                request.truncate(read);
                let _ = heard.send(request);
                if answer.is_empty() {
                    // A request can span several TLS records. Only the client
                    // ending the connection should stop the wait for a reply.
                    let _ = tokio::io::copy(&mut tls, &mut tokio::io::sink()).await;
                    continue;
                }
                // A whole reply as it is, or a JSON body for a 200.
                let reply = if answer.starts_with("HTTP/") {
                    answer.to_string()
                } else {
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                        answer.len()
                    )
                };
                let _ = tls.write_all(reply.as_bytes()).await;
                let _ = tls.shutdown().await;
            }
        });
        (address, fingerprint, hear)
    }

    #[tokio::test]
    async fn a_server_with_another_key_never_gets_the_request_or_its_key() {
        let (address, fingerprint, mut heard) = tls_server("{}").await;
        // The pinned key answers.
        let pinned = KeyPin::new(Some(fingerprint)).client().unwrap();
        let answered = pinned
            .get(format!("{address}/v1/status"))
            .bearer_auth("tmd_secret")
            .send()
            .await
            .unwrap();
        assert!(answered.status().is_success());
        let request = String::from_utf8(heard.recv().await.unwrap()).unwrap();
        assert!(request.contains("tmd_secret"));
        // Any other key fails in the handshake: nothing is sent.
        let other = KeyPin::new(Some(Fingerprint([1; 32]))).client().unwrap();
        let refused = other
            .get(format!("{address}/v1/status"))
            .bearer_auth("tmd_secret")
            .send()
            .await;
        assert!(refused.is_err());
        let nothing = tokio::time::timeout(Duration::from_millis(300), heard.recv()).await;
        assert!(nothing.is_err(), "the server heard {nothing:?}");
    }

    #[tokio::test]
    async fn a_key_learnt_while_pairing_must_stay_the_same() {
        let (first, fingerprint, _heard) = tls_server("{}").await;
        let (second, _, mut heard_second) = tls_server("{}").await;
        let pin = KeyPin::new(None);
        let client = pin.client().unwrap();
        client.get(format!("{first}/v1/info")).send().await.unwrap();
        assert_eq!(pin.fingerprint(), Some(fingerprint));
        // Another server, with another key, is refused by the same client.
        assert!(client
            .get(format!("{second}/v1/info"))
            .send()
            .await
            .is_err());
        let nothing = tokio::time::timeout(Duration::from_millis(300), heard_second.recv()).await;
        assert!(nothing.is_err());
    }

    #[test]
    fn a_fingerprint_is_written_as_hex_and_read_back() {
        let fingerprint = Fingerprint([0xab; 32]);
        let text = fingerprint.to_string();
        assert_eq!(text, "ab".repeat(32));
        assert_eq!(text.parse::<Fingerprint>().unwrap(), fingerprint);
        assert!("abc".parse::<Fingerprint>().is_err());
        assert!("zz".repeat(32).parse::<Fingerprint>().is_err());
    }

    #[test]
    fn a_fingerprint_is_the_sha256_of_the_certificates_key() {
        let key = rcgen::KeyPair::generate().unwrap();
        let certificate = rcgen::CertificateParams::new(vec!["talkmate-server".into()])
            .unwrap()
            .self_signed(&key)
            .unwrap();
        let spki = Sha256::digest(key.public_key_der());
        assert_eq!(
            Fingerprint::of(certificate.der()).unwrap(),
            Fingerprint(spki.into())
        );
    }
}
