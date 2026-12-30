//! Stream capture to this computer's ServeMate. The final recording supplies
//! the tail after the recorder hands off its buffer. Never resend a turn on
//! network failure; only an explicit retry starts another paid request.
use crate::audio_toolkit::LiveRecording;
use crate::live_transcription::{LiveTranscript, SettledSink, TranscriptSink, TranscriptWatch};
use crate::server_status::CloudSettings;
use crate::settings::CloudSpeech;
use crate::talkmate_server::{pcm16, ServerLink};
use anyhow::{anyhow, Result};
use futures_util::{SinkExt, StreamExt};
use std::{
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::sync::oneshot;
use tokio_tungstenite::{connect_async, tungstenite::Message};

#[derive(Debug)]
pub(crate) struct LiveApi {
    finish: Mutex<Option<Finish>>,
    worker: Mutex<Option<tauri::async_runtime::JoinHandle<()>>>,
}
impl Drop for LiveApi {
    fn drop(&mut self) {
        if let Ok(mut worker) = self.worker.lock() {
            if let Some(handle) = worker.take() {
                handle.abort();
            }
        }
    }
}
#[derive(Debug)]
struct Finish {
    done: oneshot::Sender<(Arc<Vec<f32>>, LiveFinish)>,
    result: oneshot::Receiver<Result<String>>,
}

/// Single-snapshot privacy decision evaluated once per frame right before
/// transmission so screen text and screen image permissions can never disagree.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum LiveConsent {
    None,
    TextOnly,
    TextAndImage,
}

/// Live privacy check re-evaluated right before transmitting start or finish
/// frames so toggling consent mid-connection never leaks screen text or images.
#[derive(Clone)]
pub(crate) struct ConsentCheck(Arc<dyn Fn() -> LiveConsent + Send + Sync>);

impl ConsentCheck {
    pub(crate) fn new(check: impl Fn() -> LiveConsent + Send + Sync + 'static) -> Self {
        Self(Arc::new(check))
    }

    pub(crate) fn check(&self) -> LiveConsent {
        (self.0)()
    }
}

impl std::fmt::Debug for ConsentCheck {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ConsentCheck(..)")
    }
}

/// Hints and options sent on the initial frame when the live socket opens.
#[derive(Clone, Default)]
pub(crate) struct LiveConfig {
    /// Saved vocabulary and Voice Shortcut spellings (never screen text).
    pub keywords: Vec<String>,
    /// Screen-derived spelling hints, sent only if `consent` still allows
    /// screen text right before the start frame is transmitted.
    pub screen_keywords: Vec<String>,
    pub consent: Option<ConsentCheck>,
    pub languages: Vec<String>,
    pub instructions: Option<String>,
    /// Fallback instructions without any screen/cursor/image context, used if
    /// `consent` drops to `LiveConsent::None` before the start frame sends.
    pub instructions_without_screen: Option<String>,
    pub preview: bool,
}

/// Late screen context and final instructions delivered only once recording
/// stops (never sent if the user cancels or promotes without screen consent).
#[derive(Clone, Debug, Default)]
pub(crate) struct LiveFinish {
    pub instructions: Option<String>,
    /// Instructions without the attached-image note, used if consent drops to
    /// `LiveConsent::TextOnly` before the end frame sends.
    pub instructions_without_image: Option<String>,
    /// Instructions without any screen/cursor/image context, used if consent
    /// drops to `LiveConsent::None` before the end frame sends.
    pub instructions_without_screen: Option<String>,
    pub image: Option<String>,
    pub consent: Option<ConsentCheck>,
}

pub fn limit(route: CloudSpeech) -> Duration {
    Duration::from_secs(if route == CloudSpeech::GeminiApi {
        600
    } else {
        1200
    })
}

pub fn check_length(route: CloudSpeech, count: usize) -> Result<()> {
    let seconds = limit(route).as_secs() as usize;
    anyhow::ensure!(count <= seconds * 16000, "Live transcription supports up to {} minutes. Choose a model that transcribes after recording.", seconds / 60);
    Ok(())
}

#[derive(Default)]
pub(crate) struct LiveUpdates {
    pub sink: Option<TranscriptSink>,
    pub watch: Option<TranscriptWatch>,
    pub read_ahead: Option<SettledSink>,
}

impl LiveApi {
    pub fn start(
        server: Arc<ServerLink>,
        route: CloudSpeech,
        options: CloudSettings,
        config: LiveConfig,
        recording: Arc<LiveRecording>,
        updates: LiveUpdates,
        cancelled: impl Fn() -> bool + Send + 'static,
    ) -> Arc<Self> {
        let (done, tail) = oneshot::channel();
        let (reply, result) = oneshot::channel();
        let worker = tauri::async_runtime::spawn(async move {
            let turn = stream(
                &server, route, &options, config, recording, tail, updates, cancelled,
            );
            let _ = reply.send(turn.await);
        });
        Arc::new(Self {
            finish: Mutex::new(Some(Finish { done, result })),
            worker: Mutex::new(Some(worker)),
        })
    }

    pub async fn finish(&self, samples: &Arc<Vec<f32>>, end: LiveFinish) -> Option<Result<String>> {
        let finish = self.finish.lock().ok()?.take()?;
        let _ = finish.done.send((Arc::clone(samples), end));
        let outcome = match tokio::time::timeout(Duration::from_secs(75), finish.result).await {
            Ok(Ok(result)) => result,
            _ => {
                if let Ok(mut worker) = self.worker.lock() {
                    if let Some(handle) = worker.take() {
                        handle.abort();
                    }
                }
                Err(anyhow!("Live transcription did not finish"))
            }
        };
        Some(outcome)
    }
}

/// A cloud provider may send no further text until the user speaks again.
/// Recheck the last partial once after a half second of captured silence,
/// matching the local transcript's polling interval.
#[derive(Default)]
struct CloudWatch {
    pending: Option<(usize, String)>,
}

impl CloudWatch {
    fn update(
        &mut self,
        watch: &mut TranscriptWatch,
        recording: &LiveRecording,
        partial: Option<(usize, &str)>,
    ) {
        if partial.is_none() && self.pending.is_none() {
            return;
        }
        if !(watch.listens)() {
            self.pending = None;
            return;
        }
        let heard = recording.sample_count();
        if let Some((from, _)) = &self.pending {
            // A continuation may still be on its way to the provider. Revoke
            // the previous observation before accepting any more text.
            if recording.spoken_since(*from, usize::MAX) != Some(0) {
                self.pending = None;
                (watch.read)("");
            }
        }
        if let Some((sent, text)) = partial {
            self.pending = None;
            if recording.spoken_since(sent, usize::MAX) == Some(0) {
                (watch.read)(text);
                self.pending = Some((sent, text.to_owned()));
            }
        } else if let Some((sent, text)) = &self.pending {
            if heard >= sent + 8_000 {
                (watch.read)(text);
                self.pending = None;
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn stream(
    server: &ServerLink,
    route: CloudSpeech,
    options: &CloudSettings,
    config: LiveConfig,
    recording: Arc<LiveRecording>,
    mut tail: oneshot::Receiver<(Arc<Vec<f32>>, LiveFinish)>,
    mut updates: LiveUpdates,
    cancelled: impl Fn() -> bool,
) -> Result<String> {
    let request = server.live_socket(route, options)?;
    let (mut socket, _) =
        tokio::time::timeout(Duration::from_secs(12), connect_async(request)).await??;
    if cancelled() {
        anyhow::bail!("Recording cancelled");
    }
    let start_consent = config
        .consent
        .as_ref()
        .map_or(LiveConsent::TextAndImage, ConsentCheck::check);
    let allow_screen = start_consent != LiveConsent::None;
    let mut all_keywords = config.keywords;
    if allow_screen {
        all_keywords.extend(config.screen_keywords);
    }
    let start_instructions = if allow_screen {
        config.instructions
    } else {
        config.instructions_without_screen.or(config.instructions)
    };
    let start_frame = serde_json::json!({
        "keywords": talkmate_core::recognition::speech_keywords(&all_keywords),
        "languages": talkmate_core::recognition::speech_languages(&config.languages),
        "instructions": start_instructions,
        "preview": config.preview,
    });
    socket.send(Message::text(start_frame.to_string())).await?;
    let mut prefix = talkmate_core::cleanup::read_ahead::LivePrefix::default();
    let mut watch = CloudWatch::default();
    let mut sent = 0;
    let mut ended = false;
    let mut clock = tokio::time::interval(Duration::from_millis(80));
    clock.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        tokio::select! {
            _ = clock.tick() => {
                if cancelled() {
                    anyhow::bail!("Recording cancelled");
                }
                if !ended {
                    if let Some(w) = &mut updates.watch {
                        watch.update(w, &recording, None);
                    }
                    let to = recording.sample_count().min(sent + 16000);
                    if to > sent {
                        if let Some(new) = recording.copy(sent..to) {
                            socket.send(Message::binary(pcm16(&new))).await?;
                            sent = to;
                        }
                    }
                }
            }
            done = &mut tail, if !ended => {
                let (samples, end) = done?;
                check_length(route, samples.len())?;
                for chunk in samples.get(sent..).unwrap_or_default().chunks(16000) {
                    if cancelled() {
                        anyhow::bail!("Recording cancelled");
                    }
                    socket.send(Message::binary(pcm16(chunk))).await?;
                }
                if cancelled() {
                    anyhow::bail!("Recording cancelled");
                }
                sent = sent.max(samples.len());
                // Evaluate consent ONCE right before building the end frame so
                // instructions and image always reflect the exact same decision.
                let end_consent = end
                    .consent
                    .as_ref()
                    .or(config.consent.as_ref())
                    .map_or(LiveConsent::TextAndImage, ConsentCheck::check);
                let (final_instructions, final_image) = match end_consent {
                    LiveConsent::TextAndImage if end.image.is_some() => {
                        (end.instructions, end.image)
                    }
                    LiveConsent::TextAndImage | LiveConsent::TextOnly => {
                        (end.instructions_without_image.or(end.instructions), None)
                    }
                    LiveConsent::None => (
                        end.instructions_without_screen
                            .or(end.instructions_without_image)
                            .or(end.instructions),
                        None,
                    ),
                };
                if options.openai_realtime
                    || final_instructions.is_some()
                    || final_image.is_some()
                {
                    let end_frame = serde_json::json!({
                        "type": "end",
                        "instructions": final_instructions,
                        "image": final_image,
                    });
                    socket.send(Message::text(end_frame.to_string())).await?;
                } else {
                    socket.send(Message::text("end")).await?;
                }
                ended = true;
            }
            event = socket.next() => {
                let message = event.ok_or_else(|| anyhow!("Live transcription disconnected"))??;
                if !message.is_text() {
                    continue;
                }
                let result: serde_json::Value = serde_json::from_slice(&message.into_data())?;
                let text = result["text"].as_str().ok_or_else(|| {
                    anyhow!("Live transcription failed. Check the API key and available credits.")
                })?;
                if result["done"] == true {
                    // Gemini's or OpenAI Realtime's token counts, which they price by.
                    let usage = serde_json::from_value(result["usage"].clone()).ok();
                    if sent > 0 || usage.is_some() {
                        server.record_usage(crate::usage::CloudUsage::speech(route, true, options, sent, usage));
                        if route == CloudSpeech::OpenaiApi && options.openai_realtime && config.preview && sent > 0 {
                            server.record_usage(crate::usage::CloudUsage::realtime_preview(sent));
                        }
                    }
                    if text.trim().is_empty() {
                        return Err(crate::asr::NoSpeech.into());
                    }
                    return Ok(text.into());
                }
                if ended {
                    continue;
                }
                if let Some(read) = &mut updates.read_ahead {
                    if let Some(heard) = prefix.update(text) {
                        read(&heard);
                    }
                }
                if let Some(sink) = &updates.sink {
                    sink(&LiveTranscript { settled: String::new(), tentative: text.into() });
                }
                if let Some(w) = &mut updates.watch {
                    watch.update(w, &recording, Some((sent, text)));
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::talkmate_server::{tests::link_to, Connection};
    #[test]
    fn only_gemini_live_is_limited_to_ten_minutes() {
        let ten_minutes = 600 * 16000;
        assert!(check_length(CloudSpeech::GeminiApi, ten_minutes).is_ok());
        assert!(check_length(CloudSpeech::GeminiApi, ten_minutes + 1).is_err());
        assert!(check_length(CloudSpeech::OpenaiApi, ten_minutes + 1).is_ok());
        assert!(check_length(CloudSpeech::OpenaiApi, 2 * ten_minutes + 1).is_err());
    }

    #[test]
    fn one_cloud_partial_needs_new_silence_and_no_continuation() {
        use talkmate_core::stop_phrase::StopPhraseDetector;
        for continued in [false, true] {
            let mut detector = StopPhraseDetector::new();
            let (tx, rx) = std::sync::mpsc::channel();
            let mut watch = TranscriptWatch {
                listens: Box::new(|| true),
                read: Box::new(move |text| {
                    if detector.observe(text, "over and out") {
                        tx.send(()).unwrap();
                    }
                }),
            };
            let recording = LiveRecording::default();
            recording.push_for_test(&[0.2; 1600], true);
            let mut cloud = CloudWatch::default();
            cloud.update(&mut watch, &recording, Some((1600, "We are over and out")));
            recording.push_for_test(&[0.; 7999], false);
            cloud.update(&mut watch, &recording, None);
            assert!(rx.try_recv().is_err());
            if continued {
                recording.push_for_test(&[0.2; 480], true);
            }
            recording.push_for_test(&[0.; 8000], false);
            cloud.update(&mut watch, &recording, None);
            cloud.update(&mut watch, &recording, None);
            assert_eq!(rx.try_iter().count(), usize::from(!continued));
        }
    }

    #[test]
    fn a_cloud_revision_replaces_the_pending_phrase() {
        let (tx, rx) = std::sync::mpsc::channel();
        let mut watch = TranscriptWatch {
            listens: Box::new(|| true),
            read: Box::new(move |text| tx.send(text.to_owned()).unwrap()),
        };
        let recording = LiveRecording::default();
        let mut cloud = CloudWatch::default();
        cloud.update(&mut watch, &recording, Some((0, "over and out")));
        cloud.update(&mut watch, &recording, Some((0, "over and out of time")));
        recording.push_for_test(&[0.; 8000], false);
        cloud.update(&mut watch, &recording, None);
        assert_eq!(
            rx.try_iter().collect::<Vec<_>>(),
            [
                "over and out",
                "over and out of time",
                "over and out of time"
            ]
        );
    }

    #[tokio::test]
    async fn sends_capture_before_stop_and_only_the_remaining_tail_at_stop() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let link = Arc::new(link_to(Some(Connection {
            address: format!("http://{}", listener.local_addr().unwrap()),
            key: None,
            pin: None,
        })));
        let (usage_tx, usage_rx) = std::sync::mpsc::channel();
        link.on_usage(move |row| usage_tx.send(row).unwrap());
        let fake = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
            let start: serde_json::Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(
                start["keywords"],
                serde_json::json!(["TalkMate", "Siobhan x"])
            );
            assert_eq!(
                socket.next().await.unwrap().unwrap().into_data().as_ref(),
                pcm16(&[0.1, 0.2])
            );
            socket
                .send(Message::text(r#"{"text":"Please book a table for the company meeting Tuesday","done":false}"#))
                .await
                .unwrap();
            socket.send(Message::text(r#"{"text":"Please book a table for the company meeting Tuesday at five","done":false}"#)).await.unwrap();
            assert_eq!(
                socket.next().await.unwrap().unwrap().into_data().as_ref(),
                pcm16(&[0.3])
            );
            assert_eq!(
                socket.next().await.unwrap().unwrap().to_text().unwrap(),
                "end"
            );
            socket
                .send(Message::text(r#"{"text":"Please book a table for the company meeting Tuesday, no, Wednesday at five, but not six.","done":true}"#))
                .await
                .unwrap();
        });
        let recording = Arc::new(LiveRecording::default());
        recording.push_for_test(&[0.1, 0.2], true);
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let stream = LiveApi::start(
            link,
            CloudSpeech::OpenaiApi,
            CloudSettings::default(),
            LiveConfig {
                keywords: vec!["TalkMate".into(), "Siobhan\n<x>".into(), "talkmate".into()],
                ..Default::default()
            },
            recording,
            LiveUpdates {
                read_ahead: Some(Box::new(move |heard| {
                    let _ = tx.send(heard.to_owned());
                })),
                ..Default::default()
            },
            || false,
        );
        let update = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap();
        assert_eq!(
            update.as_deref(),
            Some("Please book a table for the company meeting Tuesday")
        );
        let result = stream
            .finish(&Arc::new(vec![0.1, 0.2, 0.3]), LiveFinish::default())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result, "Please book a table for the company meeting Tuesday, no, Wednesday at five, but not six.");
        assert_eq!(usage_rx.try_iter().count(), 1);
        fake.await.unwrap();
    }

    #[tokio::test]
    async fn realtime_sends_start_preview_and_finish_instructions_and_image() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let link = Arc::new(link_to(Some(Connection {
            address: format!("http://{}", listener.local_addr().unwrap()),
            key: None,
            pin: None,
        })));
        let (usage_tx, usage_rx) = std::sync::mpsc::channel();
        link.on_usage(move |row| usage_tx.send(row).unwrap());
        let fake = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
            let start: serde_json::Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(start["keywords"], serde_json::json!(["Priyanka"]));
            assert_eq!(start["preview"], true);
            assert_eq!(
                socket.next().await.unwrap().unwrap().into_data().as_ref(),
                pcm16(&[0.25])
            );
            let end: serde_json::Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(end["type"], "end");
            assert_eq!(end["instructions"], "Locked cleanup rules");
            assert_eq!(end["image"], "data:image/png;base64,AAAA");
            socket
                .send(Message::text(
                    r#"{"text":"Ask Priyanka.","done":true,"usage":{"input_tokens":500,"output_tokens":8,"audio_input_tokens":150,"image_input_tokens":200,"cached_image_input_tokens":25}}"#,
                ))
                .await
                .unwrap();
        });
        let options = CloudSettings {
            openai_realtime: true,
            ..Default::default()
        };
        let stream = LiveApi::start(
            link,
            CloudSpeech::OpenaiApi,
            options,
            LiveConfig {
                keywords: vec!["Priyanka".into()],
                preview: true,
                ..Default::default()
            },
            Arc::default(),
            LiveUpdates::default(),
            || false,
        );
        let result = stream
            .finish(
                &Arc::new(vec![0.25]),
                LiveFinish {
                    instructions: Some("Locked cleanup rules".into()),
                    image: Some("data:image/png;base64,AAAA".into()),
                    ..Default::default()
                },
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result, "Ask Priyanka.");
        let row = usage_rx.try_recv().unwrap();
        let json = serde_json::to_value(row).unwrap();
        assert_eq!(json["model"], "gpt-realtime-2.1");
        assert_eq!(json["activity"], "combined");
        assert_eq!(json["audio_input_tokens"], 150);
        assert_eq!(json["image_input_tokens"], 200);
        assert_eq!(json["cached_image_input_tokens"], 25);
        // Preview transcription was enabled, so its separately billed stream is also counted.
        let preview_row = usage_rx.try_recv().unwrap();
        let preview_json = serde_json::to_value(preview_row).unwrap();
        assert_eq!(preview_json["model"], "gpt-live-transcribe");
        assert_eq!(preview_json["activity"], "speech");
        fake.await.unwrap();
    }

    #[tokio::test]
    async fn revoked_screen_consent_strips_keywords_instructions_and_image_on_both_frames() {
        use std::sync::atomic::{AtomicU8, Ordering};

        let decode = |v: u8| match v {
            2 => LiveConsent::TextAndImage,
            1 => LiveConsent::TextOnly,
            _ => LiveConsent::None,
        };

        // Case 1: consent revoked BEFORE start frame connects.
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let link = Arc::new(link_to(Some(Connection {
            address: format!("http://{}", listener.local_addr().unwrap()),
            key: None,
            pin: None,
        })));
        let state = Arc::new(AtomicU8::new(0));
        let check = ConsentCheck::new({
            let state = Arc::clone(&state);
            move || decode(state.load(Ordering::SeqCst))
        });
        let fake = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
            let start: serde_json::Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(start["keywords"], serde_json::json!(["TalkMate"]));
            assert_eq!(start["instructions"], "Safe instructions without screen");
            let _ = socket.next().await; // audio frame
            let end: serde_json::Value =
                serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                    .unwrap();
            assert_eq!(end["type"], "end");
            assert_eq!(end["instructions"], "Safe instructions without screen");
            assert!(end["image"].is_null());
            socket
                .send(Message::text(r#"{"text":"TalkMate","done":true}"#))
                .await
                .unwrap();
        });
        let stream = LiveApi::start(
            link,
            CloudSpeech::OpenaiApi,
            CloudSettings {
                openai_realtime: true,
                ..Default::default()
            },
            LiveConfig {
                keywords: vec!["TalkMate".into()],
                screen_keywords: vec!["SecretProjectName".into()],
                consent: Some(check.clone()),
                instructions: Some("Prompt with <conversation>Secret</conversation>".into()),
                instructions_without_screen: Some("Safe instructions without screen".into()),
                ..Default::default()
            },
            Arc::default(),
            LiveUpdates::default(),
            || false,
        );
        let result = stream
            .finish(
                &Arc::new(vec![0.25]),
                LiveFinish {
                    instructions: Some(
                        "Prompt with image and <conversation>Secret</conversation>".into(),
                    ),
                    instructions_without_image: Some(
                        "Prompt with <conversation>Secret</conversation>".into(),
                    ),
                    instructions_without_screen: Some("Safe instructions without screen".into()),
                    image: Some("data:image/png;base64,SECRET".into()),
                    consent: Some(check),
                },
            )
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result, "TalkMate");
        fake.await.unwrap();

        // Case 2: consent starts as TextAndImage for start_frame, then flips
        // mid-recording BEFORE end_frame is sent (both TextOnly and None).
        for (new_state, expected_instructions) in [
            (1u8, "Prompt with <conversation>Secret</conversation>"),
            (0u8, "Safe instructions without screen"),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let link = Arc::new(link_to(Some(Connection {
                address: format!("http://{}", listener.local_addr().unwrap()),
                key: None,
                pin: None,
            })));
            let state = Arc::new(AtomicU8::new(2));
            let check = ConsentCheck::new({
                let state = Arc::clone(&state);
                move || decode(state.load(Ordering::SeqCst))
            });
            let (started_tx, started_rx) = oneshot::channel::<()>();
            let fake = tokio::spawn(async move {
                let (stream, _) = listener.accept().await.unwrap();
                let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
                let start: serde_json::Value =
                    serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                        .unwrap();
                assert_eq!(
                    start["keywords"],
                    serde_json::json!(["TalkMate", "SecretProjectName"])
                );
                let _ = started_tx.send(());
                let _ = socket.next().await; // audio frame
                let end: serde_json::Value =
                    serde_json::from_str(socket.next().await.unwrap().unwrap().to_text().unwrap())
                        .unwrap();
                assert_eq!(end["type"], "end");
                assert_eq!(end["instructions"], expected_instructions);
                assert!(end["image"].is_null());
                socket
                    .send(Message::text(r#"{"text":"TalkMate","done":true}"#))
                    .await
                    .unwrap();
            });
            let stream = LiveApi::start(
                link,
                CloudSpeech::OpenaiApi,
                CloudSettings {
                    openai_realtime: true,
                    ..Default::default()
                },
                LiveConfig {
                    keywords: vec!["TalkMate".into()],
                    screen_keywords: vec!["SecretProjectName".into()],
                    consent: Some(check.clone()),
                    ..Default::default()
                },
                Arc::default(),
                LiveUpdates::default(),
                || false,
            );
            started_rx.await.unwrap();
            state.store(new_state, Ordering::SeqCst);
            let result = stream
                .finish(
                    &Arc::new(vec![0.25]),
                    LiveFinish {
                        instructions: Some(
                            "Prompt with image and <conversation>Secret</conversation>".into(),
                        ),
                        instructions_without_image: Some(
                            "Prompt with <conversation>Secret</conversation>".into(),
                        ),
                        instructions_without_screen: Some(
                            "Safe instructions without screen".into(),
                        ),
                        image: Some("data:image/png;base64,SECRET".into()),
                        consent: Some(check),
                    },
                )
                .await
                .unwrap()
                .unwrap();
            assert_eq!(result, "TalkMate");
            fake.await.unwrap();
        }
    }
}
