//! Stream capture to this computer's ServeMate. The final recording supplies
//! the tail after the recorder hands off its buffer. Never resend a turn on
//! network failure; only an explicit retry starts another paid request.
use crate::audio_toolkit::LiveRecording;
use crate::live_transcription::{LiveTranscript, TranscriptSink, TranscriptWatch};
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
}
#[derive(Debug)]
struct Finish {
    samples: oneshot::Sender<Arc<Vec<f32>>>,
    result: oneshot::Receiver<Result<String>>,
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

impl LiveApi {
    pub fn start(
        server: Arc<ServerLink>,
        route: CloudSpeech,
        options: CloudSettings,
        recording: Arc<LiveRecording>,
        sink: Option<TranscriptSink>,
        watch: Option<TranscriptWatch>,
        cancelled: impl Fn() -> bool + Send + 'static,
    ) -> Arc<Self> {
        let (samples, tail) = oneshot::channel();
        let (reply, result) = oneshot::channel();
        tauri::async_runtime::spawn(async move {
            let turn = stream(
                &server, route, &options, recording, tail, sink, watch, cancelled,
            );
            let _ = reply.send(turn.await);
        });
        Arc::new(Self {
            finish: Mutex::new(Some(Finish { samples, result })),
        })
    }

    pub async fn finish(&self, samples: &Arc<Vec<f32>>) -> Option<Result<String>> {
        let finish = self.finish.lock().ok()?.take()?;
        let _ = finish.samples.send(Arc::clone(samples));
        Some(
            match tokio::time::timeout(Duration::from_secs(65), finish.result).await {
                Ok(Ok(result)) => result,
                _ => Err(anyhow!("Live transcription did not finish")),
            },
        )
    }
}

#[allow(clippy::too_many_arguments)]
async fn stream(
    server: &ServerLink,
    route: CloudSpeech,
    options: &CloudSettings,
    recording: Arc<LiveRecording>,
    mut tail: oneshot::Receiver<Arc<Vec<f32>>>,
    sink: Option<TranscriptSink>,
    mut watch: Option<TranscriptWatch>,
    cancelled: impl Fn() -> bool,
) -> Result<String> {
    let request = server.live_socket(route, options)?;
    let (mut socket, _) =
        tokio::time::timeout(Duration::from_secs(12), connect_async(request)).await??;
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
                    let to = recording.sample_count().min(sent + 16000);
                    if to > sent {
                        if let Some(new) = recording.copy(sent..to) {
                            socket.send(Message::binary(pcm16(&new))).await?;
                            sent = to;
                        }
                    }
                }
            }
            samples = &mut tail, if !ended => {
                let samples = samples?;
                check_length(route, samples.len())?;
                for chunk in samples.get(sent..).unwrap_or_default().chunks(16000) {
                    if cancelled() {
                        anyhow::bail!("Recording cancelled");
                    }
                    socket.send(Message::binary(pcm16(chunk))).await?;
                }
                sent = sent.max(samples.len());
                socket.send(Message::text("end")).await?;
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
                    // Gemini's token counts, which it prices a recording by.
                    let usage = serde_json::from_value(result["usage"].clone()).ok();
                    server.record_usage(crate::usage::CloudUsage::speech(route,true,options.smart,sent,usage));
                    if text.trim().is_empty() {
                        return Err(crate::asr::NoSpeech.into());
                    }
                    return Ok(text.into());
                }
                if ended {
                    continue;
                }
                if let Some(sink) = &sink {
                    sink(&LiveTranscript { settled: String::new(), tentative: text.into() });
                }
                if let Some(w) = &mut watch {
                    if (w.listens)() {
                        (w.read)(text);
                    }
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
            assert_eq!(
                socket.next().await.unwrap().unwrap().into_data().as_ref(),
                pcm16(&[0.1, 0.2])
            );
            socket
                .send(Message::text(r#"{"text":"pre","done":false}"#))
                .await
                .unwrap();
            assert_eq!(
                socket.next().await.unwrap().unwrap().into_data().as_ref(),
                pcm16(&[0.3])
            );
            assert_eq!(
                socket.next().await.unwrap().unwrap().to_text().unwrap(),
                "end"
            );
            socket
                .send(Message::text(r#"{"text":"Final.","done":true}"#))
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
            recording,
            Some(Box::new(move |t| {
                let _ = tx.send(t.tentative.clone());
            })),
            None,
            || false,
        );
        let update = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap();
        assert_eq!(update.as_deref(), Some("pre"));
        let result = stream
            .finish(&Arc::new(vec![0.1, 0.2, 0.3]))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(result, "Final.");
        assert_eq!(usage_rx.try_iter().count(), 1);
        fake.await.unwrap();
    }
}
