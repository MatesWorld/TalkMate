//! Four low-pass stages per channel. Only the playback callback touches this
//! state. No samples are queued, saved, or passed to the microphone pipeline.
#[repr(C)]
pub(super) struct Filter {
    stages: [[f32; 4]; 2],
    alpha: f32,
    mix: f32,
    step: f32,
}

impl Filter {
    pub fn new(rate: f32) -> Self {
        Self {
            stages: [[0.0; 4]; 2],
            // Cascading the stages puts the combined -3 dB point near 230 Hz.
            alpha: 1.0 - (-std::f32::consts::TAU * 530.0 / rate).exp(),
            mix: 0.0,
            step: 1.0 / (0.12 * rate),
        }
    }

    pub fn frame(&mut self, samples: &mut [f32], restoring: bool) {
        self.mix = if restoring {
            (self.mix - self.step).max(0.0)
        } else {
            (self.mix + self.step).min(1.0)
        };
        for (sample, channel) in samples.iter_mut().zip(&mut self.stages) {
            let mut filtered = *sample;
            for state in channel {
                *state += self.alpha * (filtered - *state);
                // Let silence settle at zero before subnormal values slow
                // down the real-time audio callback on Intel Macs.
                if state.abs() < 1e-20 {
                    *state = 0.0;
                }
                filtered = *state;
            }
            *sample += self.mix * (0.65 * filtered - *sample);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_bass_attenuates_vocals_and_restores_both_channels() {
        for rate in [44100, 48000, 96000] {
            let mut filter = Filter::new(rate as f32);
            let mut peaks = [0.0_f32; 2];
            for i in 0..rate {
                let t = i as f32 / rate as f32 * std::f32::consts::TAU;
                let mut frame = [(80.0 * t).sin(), (2000.0 * t).sin()];
                filter.frame(&mut frame, false);
                if i > rate / 2 {
                    for c in 0..2 {
                        peaks[c] = peaks[c].max(frame[c].abs());
                    }
                }
            }
            assert!((0.55..0.7).contains(&peaks[0]));
            assert!(peaks[1] < 0.01);
            for _ in 0..rate / 6 {
                filter.frame(&mut [0.0, 0.0], true);
            }
            let mut frame = [0.25, -0.75];
            filter.frame(&mut frame, true);
            assert_eq!(frame, [0.25, -0.75]);
        }
    }
}
