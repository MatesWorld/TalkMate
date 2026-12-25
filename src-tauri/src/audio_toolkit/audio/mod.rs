// Re-export all audio components
#[cfg(any(target_os = "macos", test))]
pub(crate) mod airpods;
mod device;
mod first_sound;
mod recorder;
mod release_tail;
mod resampler;
mod speech_level;
mod utils;
mod visualizer;
#[cfg(windows)]
mod windows_standby;

pub use device::{device_name, list_input_devices, list_output_devices, CpalDeviceInfo};
pub use first_sound::BLUETOOTH_SETTLE_CAP;
pub use recorder::{
    is_microphone_access_denied, is_no_input_device_error, AudioRecorder, CapturedRecording,
    LiveRecording, SpeechRanges, VadPolicy,
};
pub use release_tail::{ReleaseTail, MAX_RELEASE_TAIL};
pub use resampler::FrameResampler;
pub use speech_level::speech_level;
pub use utils::{read_wav_samples, save_wav_file, verify_wav_file};
pub use visualizer::AudioVisualiser;
