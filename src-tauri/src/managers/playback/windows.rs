use super::{lower, pending, DictationSound, Receiver, Volume};
use ::windows::core::Interface;
use ::windows::Win32::Media::Audio::{
    eMultimedia, eRender, Endpoints::IAudioEndpointVolume, IAudioSessionControl2,
    IAudioSessionManager2, IMMDevice, IMMDeviceEnumerator, ISimpleAudioVolume, MMDeviceEnumerator,
};
use ::windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_ALL, COINIT_MULTITHREADED,
};

pub(super) fn run(sound: DictationSound, stop: &Receiver<()>) {
    // All interfaces live on this worker and are released before CoUninitialize.
    unsafe {
        if CoInitializeEx(None, COINIT_MULTITHREADED).is_err() {
            return;
        }
        if let Err(error) = apply(sound, stop) {
            log::warn!("Could not adjust playback: {error}");
        }
        CoUninitialize();
    }
}

fn apply(sound: DictationSound, stop: &Receiver<()>) -> ::windows::core::Result<()> {
    unsafe {
        let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        let device = devices.GetDefaultAudioEndpoint(eRender, eMultimedia)?;
        if sound == DictationSound::Mute {
            // Keep the exact endpoint, even if the user changes headphones.
            let output: IAudioEndpointVolume = device.Activate(CLSCTX_ALL, None)?;
            if !output.GetMute()?.as_bool() && pending(stop) {
                output.SetMute(true, std::ptr::null())?;
                let _ = stop.recv();
                output.SetMute(false, std::ptr::null())?;
            }
        } else {
            lower(other_apps(&device)?, stop);
        }
    }
    Ok(())
}

fn other_apps(device: &IMMDevice) -> ::windows::core::Result<Vec<ISimpleAudioVolume>> {
    unsafe {
        let manager: IAudioSessionManager2 = device.Activate(CLSCTX_ALL, None)?;
        let sessions = manager.GetSessionEnumerator()?;
        let mut apps = Vec::new();
        for index in 0..sessions.GetCount()? {
            let Ok(session) = sessions.GetSession(index) else {
                continue;
            };
            let Ok(control) = session.cast::<IAudioSessionControl2>() else {
                continue;
            };
            let Ok(pid) = control.GetProcessId() else {
                continue;
            };
            if pid != std::process::id() {
                if let Ok(volume) = session.cast::<ISimpleAudioVolume>() {
                    apps.push(volume);
                }
            }
        }
        Ok(apps)
    }
}

impl Volume for ISimpleAudioVolume {
    fn read(&self) -> Option<f32> {
        unsafe { self.GetMasterVolume().ok() }
    }

    fn write(&self, value: f32) -> bool {
        unsafe { self.SetMasterVolume(value, std::ptr::null()).is_ok() }
    }
}
