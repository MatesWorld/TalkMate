use rubato::{
    Resampler, SincFixedIn, SincInterpolationParameters, SincInterpolationType, WindowFunction,
};
use std::time::Duration;

const RESAMPLER_CHUNK_SIZE: usize = 1024;
const RESAMPLER_SINC_LENGTH: usize = 256;
const RESAMPLER_OVERSAMPLING_FACTOR: usize = 128;
const RESAMPLER_CUTOFF: f32 = 0.95;

pub struct FrameResampler {
    resampler: Option<SincFixedIn<f32>>,
    chunk_in: usize,
    in_buf: Vec<f32>,
    frame_samples: usize,
    pending: Vec<f32>,
    in_hz: usize,
    out_hz: usize,
    // Session totals: input samples received and resampled samples emitted.
    // finish() uses their difference to know how much real audio is still
    // inside the sinc filter, so the recording's tail can be drained instead
    // of dropped.
    in_samples: usize,
    out_samples: usize,
}

impl FrameResampler {
    pub fn new(in_hz: usize, out_hz: usize, frame_dur: Duration) -> Self {
        let frame_samples = ((out_hz as f64 * frame_dur.as_secs_f64()).round()) as usize;
        assert!(frame_samples > 0, "frame duration too short");

        let chunk_in = RESAMPLER_CHUNK_SIZE;

        let resampler = (in_hz != out_hz).then(|| {
            // One explicit quality profile for every platform. The 256-tap
            // Blackman-Harris filter keeps speech-band energy while suppressing
            // frequencies that would alias into 16 kHz audio.
            let parameters = SincInterpolationParameters {
                sinc_len: RESAMPLER_SINC_LENGTH,
                f_cutoff: RESAMPLER_CUTOFF,
                oversampling_factor: RESAMPLER_OVERSAMPLING_FACTOR,
                interpolation: SincInterpolationType::Cubic,
                window: WindowFunction::BlackmanHarris2,
            };
            SincFixedIn::<f32>::new(out_hz as f64 / in_hz as f64, 1.0, parameters, chunk_in, 1)
                .expect("Failed to create resampler")
        });

        Self {
            resampler,
            chunk_in,
            in_buf: Vec::with_capacity(chunk_in),
            frame_samples,
            pending: Vec::with_capacity(frame_samples),
            in_hz,
            out_hz,
            in_samples: 0,
            out_samples: 0,
        }
    }

    pub fn push(&mut self, mut src: &[f32], mut emit: impl FnMut(&[f32])) {
        if self.resampler.is_none() {
            self.emit_frames(src, &mut emit);
            return;
        }
        self.in_samples += src.len();

        while !src.is_empty() {
            let space = self.chunk_in - self.in_buf.len();
            let take = space.min(src.len());
            self.in_buf.extend_from_slice(&src[..take]);
            src = &src[take..];

            if self.in_buf.len() == self.chunk_in {
                if let Ok(out) = self
                    .resampler
                    .as_mut()
                    .unwrap()
                    .process(&[&self.in_buf[..]], None)
                {
                    self.out_samples += out[0].len();
                    self.emit_frames(&out[0], &mut emit);
                }
                self.in_buf.clear();
            }
        }
    }

    pub fn finish(&mut self, mut emit: impl FnMut(&[f32])) {
        // Drain the resampler. Its windowed-sinc filter runs output_delay()
        // samples behind, so the end of the final word is still inside it when
        // capture stops. Feed zero chunks until emitted audio covers the full
        // input duration and filter delay. Taken out of self so emit_frames can
        // borrow self mutably between process() calls.
        if let Some(mut resampler) = self.resampler.take() {
            let target = if self.in_samples == 0 {
                0
            } else {
                self.in_samples * self.out_hz / self.in_hz + resampler.output_delay()
            };
            let mut owed = target.saturating_sub(self.out_samples);

            if !self.in_buf.is_empty() && owed > 0 {
                // Pad the final partial chunk with zeros to reach chunk size.
                self.in_buf.resize(self.chunk_in, 0.0);
                if let Ok(out) = resampler.process(&[&self.in_buf[..]], None) {
                    let take = owed.min(out[0].len());
                    self.emit_frames(&out[0][..take], &mut emit);
                    owed -= take;
                }
                // Drop the consumed input: a full in_buf would satisfy the
                // next push()'s chunk check immediately, re-processing this
                // padded tail into the following recording.
                self.in_buf.clear();
            }

            let zeros = vec![0.0f32; self.chunk_in];
            while owed > 0 {
                let Ok(out) = resampler.process(&[&zeros[..]], None) else {
                    break;
                };
                let take = owed.min(out[0].len());
                self.emit_frames(&out[0][..take], &mut emit);
                owed -= take;
                if out[0].is_empty() {
                    // Only ever true before the resampler's first output; a
                    // second dry call would mean it stopped producing, so bail
                    // rather than spin.
                    break;
                }
            }
            self.resampler = Some(resampler);
        }
        self.in_samples = 0;
        self.out_samples = 0;

        // Emit any remaining pending frame (padded with zeros)
        if !self.pending.is_empty() {
            self.pending.resize(self.frame_samples, 0.0);
            emit(&self.pending);
            self.pending.clear();
        }
    }

    /// Clear all internal buffers so the next `push()` starts from a clean state.
    ///
    /// Call this between recordings to prevent stale audio from the previous
    /// session leaking into the start of the next one via the FFT overlap buffers.
    pub fn reset(&mut self) {
        self.in_buf.clear();
        self.pending.clear();
        self.in_samples = 0;
        self.out_samples = 0;
        if let Some(ref mut resampler) = self.resampler {
            resampler.reset();
        }
    }

    fn emit_frames(&mut self, mut data: &[f32], emit: &mut impl FnMut(&[f32])) {
        while !data.is_empty() {
            let space = self.frame_samples - self.pending.len();
            let take = space.min(data.len());
            self.pending.extend_from_slice(&data[..take]);
            data = &data[take..];

            if self.pending.len() == self.frame_samples {
                emit(&self.pending);
                self.pending.clear();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Generate a 1kHz sine wave at the given sample rate and duration.
    fn sine_wave(sample_rate: usize, freq: f64, duration_secs: f64) -> Vec<f32> {
        let n = (sample_rate as f64 * duration_secs) as usize;
        (0..n)
            .map(|i| {
                (2.0 * std::f64::consts::PI * freq * i as f64 / sample_rate as f64).sin() as f32
            })
            .collect()
    }

    fn collect_output(resampler: &mut FrameResampler, input: &[f32]) -> Vec<f32> {
        let mut out = Vec::new();
        resampler.push(input, |frame| out.extend_from_slice(frame));
        out
    }

    #[test]
    fn reset_clears_in_buf_and_pending() {
        let mut r = FrameResampler::new(48000, 16000, Duration::from_millis(30));

        // Push less than one chunk (1024 samples) to leave data in in_buf
        let partial = vec![0.5f32; 500];
        let _ = collect_output(&mut r, &partial);

        r.reset();

        // Now push silence — should get only silence out, no remnants of 0.5
        let silence = vec![0.0f32; 4096];
        let out = collect_output(&mut r, &silence);

        let max_abs = out.iter().map(|s| s.abs()).fold(0.0f32, f32::max);
        assert!(
            max_abs < 0.01,
            "After reset, silence input should produce near-silence output, got max_abs={}",
            max_abs
        );
    }

    #[test]
    fn reset_clears_resampler_filter_state() {
        let mut r = FrameResampler::new(48000, 16000, Duration::from_millis(30));

        // Push a loud 1kHz sine wave through the resampler (simulates recording 1)
        let sine = sine_wave(48000, 1000.0, 0.5); // 500ms of audio
        let _ = collect_output(&mut r, &sine);
        r.finish(|_| {});

        // Reset (simulates new recording starting)
        r.reset();

        // Push silence (simulates recording 2 starting with no speech)
        let silence = vec![0.0f32; 4096];
        let out = collect_output(&mut r, &silence);

        // The output should be near-zero. If the FFT overlap buffers weren't
        // cleared, the sine wave's tail would leak into this output.
        let max_abs = out.iter().map(|s| s.abs()).fold(0.0f32, f32::max);
        assert!(
            max_abs < 0.01,
            "resampler state should not leak after reset; got max_abs={} (expected near-zero)",
            max_abs
        );
    }

    #[test]
    fn reset_between_recordings_no_crosstalk() {
        let mut r = FrameResampler::new(48000, 16000, Duration::from_millis(30));

        // Recording 1: ascending ramp (distinctive pattern)
        let ramp: Vec<f32> = (0..48000).map(|i| i as f32 / 48000.0).collect(); // 1 second
        let out1 = collect_output(&mut r, &ramp);
        r.finish(|_| {});
        assert!(!out1.is_empty(), "Recording 1 should produce output");

        // Reset between recordings
        r.reset();

        // Recording 2: constant DC signal of -0.5
        let dc = vec![-0.5f32; 48000]; // 1 second
        let out2 = collect_output(&mut r, &dc);

        // After the resampler settles (skip first frame which may have transient),
        // all samples should be near -0.5, not contaminated by the ascending ramp.
        if out2.len() > 480 {
            // Skip first frame (480 samples at 16kHz/30ms), check the rest
            let tail = &out2[480..];
            for (i, &s) in tail.iter().enumerate() {
                assert!(
                    (s - (-0.5)).abs() < 0.05,
                    "Recording 2 sample {} = {} (expected ~-0.5); ramp leaked through",
                    i + 480,
                    s
                );
            }
        }
    }

    #[test]
    fn reset_passthrough_mode_clears_pending() {
        // When in_hz == out_hz, no rubato resampler is created (passthrough mode).
        // Reset should still clear the pending frame buffer.
        let mut r = FrameResampler::new(16000, 16000, Duration::from_millis(30));

        // Push partial frame (less than 480 samples) to leave data in pending
        let partial = vec![1.0f32; 200];
        let _ = collect_output(&mut r, &partial);

        r.reset();

        // Push silence
        let silence = vec![0.0f32; 960];
        let out = collect_output(&mut r, &silence);

        // First complete frame should be all zeros, not contain the 1.0 values
        if !out.is_empty() {
            let max_abs = out.iter().take(480).map(|s| s.abs()).fold(0.0f32, f32::max);
            assert!(
                max_abs < 0.001,
                "Passthrough mode: pending buffer should be cleared after reset, got max_abs={}",
                max_abs
            );
        }
    }

    #[test]
    fn finish_flushes_resampler_delay_tail() {
        // The last ~10ms of a recording sits inside the sinc resampler's delay
        // line at stop time. Mark the input's final 10ms and verify the marker
        // survives finish(); without the flush most of it never comes out,
        // clipping the last word's final consonant.
        let mut r = FrameResampler::new(48000, 16000, Duration::from_millis(30));
        let mut input = vec![0.0f32; 48_000];
        let marker_len = 480; // 10ms at 48kHz -> ~160 samples at 16kHz
        for s in input[48_000 - marker_len..].iter_mut() {
            *s = 1.0;
        }

        let mut out = Vec::new();
        r.push(&input, |f| out.extend_from_slice(f));
        r.finish(|f| out.extend_from_slice(f));

        let strong = out.iter().filter(|s| s.abs() > 0.5).count();
        assert!(
            strong >= 100,
            "resampler delay tail was not flushed: only {strong} of ~160 marker samples emitted"
        );
    }

    #[test]
    fn finish_does_not_leak_tail_into_next_session() {
        // 48kHz -> 16kHz, 30ms frames (480 output samples per frame).
        let mut rs = FrameResampler::new(48000, 16000, Duration::from_millis(30));

        // Leave a partial chunk buffered, then end the session.
        rs.push(&[0.5f32; 100], |_| {});
        rs.finish(|_| {});

        // One fresh chunk yields ~341 output samples — below one frame, so
        // nothing should be emitted yet. If finish() left its padded tail in
        // in_buf, that tail is re-processed first, the output crosses the
        // 480-sample frame boundary, and a stale frame is emitted here.
        let mut emitted = 0usize;
        rs.push(&[0.25f32; RESAMPLER_CHUNK_SIZE], |frame| {
            emitted += frame.len()
        });
        assert_eq!(
            emitted, 0,
            "stale resampler tail from finish() leaked into the next session"
        );
    }

    #[test]
    fn downsampling_preserves_speech_band_energy() {
        let mut resampler = FrameResampler::new(48_000, 16_000, Duration::from_millis(30));
        let input = sine_wave(48_000, 1_000.0, 1.0);
        let mut output = Vec::new();
        resampler.push(&input, |frame| output.extend_from_slice(frame));
        resampler.finish(|frame| output.extend_from_slice(frame));

        let settled = &output[1_000.min(output.len())..];
        let rms = (settled.iter().map(|sample| sample * sample).sum::<f32>()
            / settled.len() as f32)
            .sqrt();
        assert!(
            rms > 0.65,
            "speech-band tone lost too much energy after resampling: rms={rms}"
        );
    }

    #[test]
    fn downsampling_rejects_energy_above_the_output_nyquist_limit() {
        let mut resampler = FrameResampler::new(48_000, 16_000, Duration::from_millis(30));
        let input = sine_wave(48_000, 12_000.0, 1.0);
        let mut output = Vec::new();
        resampler.push(&input, |frame| output.extend_from_slice(frame));
        resampler.finish(|frame| output.extend_from_slice(frame));

        let settled = &output[1_000.min(output.len())..];
        let rms = (settled.iter().map(|sample| sample * sample).sum::<f32>()
            / settled.len() as f32)
            .sqrt();
        assert!(
            rms < 0.01,
            "out-of-band tone aliased into ASR audio: rms={rms}"
        );
    }
}
