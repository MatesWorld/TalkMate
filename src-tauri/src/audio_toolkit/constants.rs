use std::time::Duration;

/// Every platform hands its speech engine mono `f32` samples at this rate.
pub const ASR_SAMPLE_RATE: u32 = 16_000;
pub const ASR_FRAME_DURATION: Duration = Duration::from_millis(30);
