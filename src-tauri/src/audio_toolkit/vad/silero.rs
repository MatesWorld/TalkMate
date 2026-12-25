use anyhow::{ensure, Context, Result};
use std::path::Path;
use std::sync::Mutex;
use transcribe_cpp::{Backend, Model, ModelOptions, VadSession, VadSessionOptions};

use super::{VadFrame, VoiceActivityDetector};
use crate::audio_toolkit::constants;

const FRAME_SAMPLES: usize =
    (constants::ASR_SAMPLE_RATE * constants::ASR_FRAME_DURATION.as_millis() as u32 / 1000) as usize;

/// Silero VAD v6.2 on transcribe.cpp. It is the one model the app runs
/// itself: it hears every frame of a recording as it arrives.
pub struct SileroVad {
    // The session is `Send` only. Every use goes through `&mut self`, so the
    // mutex never blocks; it makes the detector `Sync` for the recorder.
    session: Mutex<VadSession>,
    probability: f32,
    threshold: f32,
}

impl SileroVad {
    pub fn new<P: AsRef<Path>>(model_path: P, threshold: f32) -> Result<Self> {
        ensure!(
            (0.0..=1.0).contains(&threshold),
            "threshold must be between 0.0 and 1.0"
        );
        register_backends();
        // The CPU scores a frame in about 0.1 ms and matches Silero's reference.
        let options = ModelOptions {
            backend: Backend::Cpu,
            ..Default::default()
        };
        let session = Model::load_with(model_path, &options)
            .context("load Silero VAD")?
            .vad_session_with(&VadSessionOptions { n_threads: 1 })
            .context("create Silero VAD session")?;
        Ok(Self {
            session: Mutex::new(session),
            probability: 0.0,
            threshold,
        })
    }

    fn session(&mut self) -> &mut VadSession {
        self.session
            .get_mut()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

/// Registers the backend modules shipped beside transcribe.cpp's library:
/// the processor module the detector runs on. That must happen once, before
/// the model loads. macOS builds have no modules.
fn register_backends() {
    #[cfg(not(target_os = "macos"))]
    {
        static REGISTERED: std::sync::Once = std::sync::Once::new();
        REGISTERED.call_once(|| {
            if let Err(error) = transcribe_cpp::init_backends_default() {
                log::warn!("transcribe.cpp backend modules failed to load: {error}");
            }
        });
    }
}

impl VoiceActivityDetector for SileroVad {
    fn push_frame<'a>(&'a mut self, frame: &'a [f32]) -> Result<VadFrame<'a>> {
        ensure!(
            frame.len() == FRAME_SAMPLES,
            "expected {FRAME_SAMPLES} samples, got {}",
            frame.len()
        );
        // Silero v6.2 consumes 32 ms. The stream buffers the recorder's 30 ms
        // frames without padding or dropping samples; hold the last verdict
        // between model steps. The existing prefill preserves speech onset.
        match self.session().stream_feed(frame) {
            Ok(result) => {
                if let Some(&probability) = result.probs.last() {
                    self.probability = probability;
                }
            }
            Err(error) => {
                // Keep failed model retries from accumulating audio or state.
                self.reset();
                return Err(error.into());
            }
        }
        Ok(if self.probability > self.threshold {
            VadFrame::Speech(frame)
        } else {
            VadFrame::Noise
        })
    }

    fn reset(&mut self) {
        self.session().stream_reset();
        self.probability = 0.0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn detector() -> SileroVad {
        SileroVad::new(
            Path::new(env!("CARGO_MANIFEST_DIR")).join("resources/models/silero-vad-v6.2-F32.gguf"),
            super::super::VAD_THRESHOLD,
        )
        .unwrap()
    }

    fn speech() -> Vec<f32> {
        // A short clip of speech, which ServeMate also tests with.
        let bytes = include_bytes!("../../../../server/resources/device-test/short.wav");
        let mut reader = hound::WavReader::new(std::io::Cursor::new(bytes)).unwrap();
        assert_eq!(reader.spec().sample_rate, constants::ASR_SAMPLE_RATE);
        assert_eq!(reader.spec().channels, 1);
        reader
            .samples::<i16>()
            .map(|s| s.unwrap() as f32 / 32768.0)
            .collect()
    }

    #[test]
    fn detects_real_speech_and_returns_to_silence() {
        let mut vad = detector();
        let silence = [0.0; FRAME_SAMPLES];
        for _ in 0..100 {
            assert!(!vad.is_voice(&silence).unwrap());
        }
        let verdicts: Vec<_> = speech()
            .chunks_exact(FRAME_SAMPLES)
            .map(|f| vad.is_voice(f).unwrap())
            .collect();
        assert!(verdicts.iter().filter(|&&v| v).count() > verdicts.len() / 2);
        for _ in 0..100 {
            vad.is_voice(&silence).unwrap();
        }
        assert!(!vad.is_voice(&silence).unwrap());
    }

    #[test]
    fn reset_replays_speech_identically_across_frame_boundaries() {
        let mut vad = detector();
        let samples = speech();
        let before: Vec<_> = samples
            .chunks_exact(FRAME_SAMPLES)
            .map(|f| {
                vad.is_voice(f).unwrap();
                vad.probability
            })
            .collect();
        vad.reset();
        let after: Vec<_> = samples
            .chunks_exact(FRAME_SAMPLES)
            .map(|f| {
                vad.is_voice(f).unwrap();
                vad.probability
            })
            .collect();
        assert_eq!(before, after);
        vad.reset();
        assert!(!vad.is_voice(&[0.0; FRAME_SAMPLES]).unwrap());
    }

    #[test]
    fn detects_quiet_speech_without_treating_steady_hum_as_speech() {
        let mut vad = detector();
        let mut noise_seed = 1_u32;
        for frame in 0..100 {
            let noise: Vec<_> = (0..FRAME_SAMPLES)
                .map(|sample| {
                    noise_seed = noise_seed.wrapping_mul(1664525).wrapping_add(1013904223);
                    let white = (noise_seed as f32 / u32::MAX as f32 - 0.5) * 0.02;
                    let time =
                        (frame * FRAME_SAMPLES + sample) as f32 / constants::ASR_SAMPLE_RATE as f32;
                    white + (time * 50.0 * std::f32::consts::TAU).sin() * 0.03
                })
                .collect();
            assert!(!vad.is_voice(&noise).unwrap());
        }
        vad.reset();
        let quiet: Vec<_> = speech().into_iter().map(|s| s * 0.1).collect();
        let detected = quiet
            .chunks_exact(FRAME_SAMPLES)
            .filter(|f| vad.is_voice(f).unwrap())
            .count();
        assert!(detected > quiet.len() / FRAME_SAMPLES / 3);
    }
}
