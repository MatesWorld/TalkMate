/// Returns the appropriate CPAL host for the current platform.
/// On Linux, uses ALSA host. On other platforms, uses the default host.
pub fn get_cpal_host() -> cpal::Host {
    #[cfg(target_os = "linux")]
    {
        cpal::host_from_id(cpal::HostId::Alsa).unwrap_or_else(|_| cpal::default_host())
    }
    #[cfg(not(target_os = "linux"))]
    {
        cpal::default_host()
    }
}

/// The system default microphone, as a concrete device.
///
/// On Windows cpal's own default handle follows the default mic through an
/// activation path that cpal 0.18.2 can break for the rest of the session
/// once a mic disconnects (RustAudio/cpal#1402). Opening the concrete
/// endpoint avoids it; callers watch `default_input_id` to follow changes.
pub fn default_input_device() -> Option<cpal::Device> {
    use cpal::traits::{DeviceTrait, HostTrait};

    let host = get_cpal_host();
    let default = host.default_input_device()?;
    if cfg!(target_os = "windows") {
        // A miss fails the open, and the caller's retry resolves again.
        return default.id().ok().and_then(|id| host.device_by_id(&id));
    }
    Some(default)
}

/// Id of the current system default microphone.
pub fn default_input_id() -> Option<cpal::DeviceId> {
    use cpal::traits::{DeviceTrait, HostTrait};

    get_cpal_host().default_input_device()?.id().ok()
}
