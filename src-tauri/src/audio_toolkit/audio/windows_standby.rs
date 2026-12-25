//! Ask Windows about the format *with the microphone in use*. Ordinary
//! playback can report stereo even for a mono Bluetooth call profile.
//! https://learn.microsoft.com/windows/win32/coreaudio/communications-audio-format-capabilities
use cpal::traits::DeviceTrait;
use windows::core::{GUID, HSTRING};
use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_ContainerId;
use windows::Win32::Media::Audio::{
    eRender, AudioCategory_Communications, AudioClientProperties, IAudioClient2, IMMDevice,
    IMMDeviceEnumerator, MMDeviceEnumerator, DEVICE_STATE_ACTIVE,
};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize,
    StructuredStorage::{PropVariantClear, PropVariantToGUID},
    CLSCTX_ALL, COINIT_APARTMENTTHREADED, STGM_READ,
};
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, OpenInputDesktop, DESKTOP_READOBJECTS,
};
use winreg::{enums::HKEY_LOCAL_MACHINE, RegKey};

const PC: GUID = GUID::from_u128(0x00000000_0000_0000_ffff_ffffffffffff);

// Microsoft documents unreliable channel counts on earlier Windows builds.
fn reliable_formats(build: u32, revision: u32) -> bool {
    (build, revision) >= (26100, 4484)
}

fn supported_windows() -> bool {
    static SUPPORTED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *SUPPORTED.get_or_init(|| {
        let Ok(version) = RegKey::predef(HKEY_LOCAL_MACHINE)
            .open_subkey(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion")
        else {
            return false;
        };
        let build = version
            .get_value::<String, _>("CurrentBuildNumber")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or_default();
        reliable_formats(build, version.get_value("UBR").unwrap_or_default())
    })
}

fn container(device: &IMMDevice) -> Option<GUID> {
    // A container groups the endpoints belonging to one physical device.
    unsafe {
        let store = device.OpenPropertyStore(STGM_READ).ok()?;
        let mut value = store.GetValue(&PKEY_Device_ContainerId).ok()?;
        let id = PropVariantToGUID(&value).ok();
        let _ = PropVariantClear(&mut value);
        id.filter(|id| *id != GUID::zeroed())
    }
}

fn communication_format(device: &IMMDevice) -> Option<(u16, u32)> {
    // Query only. Never initialize a communications stream or change the
    // user's output, volume, default device or Bluetooth configuration.
    unsafe {
        let client: IAudioClient2 = device.Activate(CLSCTX_ALL, None).ok()?;
        client
            .SetClientProperties(&AudioClientProperties {
                cbSize: size_of::<AudioClientProperties>() as u32,
                eCategory: AudioCategory_Communications,
                ..Default::default()
            })
            .ok()?;
        let format = client.GetMixFormat().ok()?;
        let info = format
            .as_ref()
            .map(|wave| (wave.nChannels, wave.nSamplesPerSec));
        CoTaskMemFree(Some(format.cast()));
        info
    }
}

fn compatible(input_rate: u32, output: Option<(u16, u32)>) -> bool {
    // Classic HFP capture is 8/16 kHz. A 32 kHz TMAP headset still needs
    // an explicit stereo result because Windows can be set to mono.
    input_rate >= 32_000 && matches!(output, Some((2, 32_000..)))
}

fn local_mic(interface: cpal::InterfaceType, kind: cpal::DeviceType, group: Option<GUID>) -> bool {
    use cpal::{DeviceType, InterfaceType};
    // Some laptop arrays report no transport. The PC container identifies
    // these microphones but must never be used to match a pair of endpoints.
    interface == InterfaceType::BuiltIn
        || (interface == InterfaceType::Unknown
            && kind == DeviceType::Microphone
            && group == Some(PC))
}

fn compatible_device(id: &str, input: &cpal::Device) -> Option<bool> {
    let devices: IMMDeviceEnumerator =
        unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) }.ok()?;
    let mic = unsafe { devices.GetDevice(&HSTRING::from(id)) }.ok()?;
    if unsafe { mic.GetState() }.ok()? != DEVICE_STATE_ACTIVE {
        return None;
    }
    let description = input.description().ok()?;
    let interface = description.interface_type();
    let group = container(&mic);
    if local_mic(interface, description.device_type(), group) {
        return Some(true);
    }
    let (_, rate) = communication_format(&mic)?;
    // The build restriction is specific to Bluetooth output channels.
    if interface == cpal::InterfaceType::Usb
        && description.device_type() == cpal::DeviceType::Microphone
    {
        return Some(rate >= 32_000);
    }
    if !supported_windows() {
        return Some(false);
    }
    let pair = group.filter(|id| *id != PC)?;
    let outputs = unsafe { devices.EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE) }.ok()?;
    let mut matched = false;
    for index in 0..unsafe { outputs.GetCount() }.ok()? {
        let output = unsafe { outputs.Item(index) }.ok()?;
        if container(&output) == Some(pair) {
            if matched || !compatible(rate, communication_format(&output)) {
                return Some(false);
            }
            matched = true;
        }
    }
    Some(matched)
}

/// Runs on the recorder worker after it has handed off the finished audio.
pub(super) fn can_hold(input: &cpal::Device, follows_default: bool) -> bool {
    let Ok(id) = input.id() else {
        return false;
    };
    if follows_default && crate::audio_toolkit::default_input_id().as_ref() != Some(&id) {
        return false;
    }
    unsafe {
        // The lock screen and secure desktops are inaccessible to this app.
        let Ok(desktop) = OpenInputDesktop(Default::default(), false, DESKTOP_READOBJECTS) else {
            return false;
        };
        let _ = CloseDesktop(desktop);
        // CPAL initializes the recorder thread in a single-threaded apartment.
        if CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_err() {
            return false;
        }
        let ready = compatible_device(id.id(), input).unwrap_or(false);
        CoUninitialize();
        ready
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pc_microphone_arrays_are_local_but_headsets_still_need_a_stereo_check() {
        use cpal::{DeviceType::*, InterfaceType};
        assert!(local_mic(InterfaceType::Unknown, Microphone, Some(PC)));
        assert!(local_mic(InterfaceType::BuiltIn, Microphone, None));
        assert!(!local_mic(InterfaceType::Bluetooth, Microphone, Some(PC)));
        assert!(!local_mic(InterfaceType::Unknown, Headset, Some(PC)));
        assert!(!local_mic(InterfaceType::Unknown, Microphone, None));
    }

    #[test]
    fn only_trust_windows_builds_with_reliable_channel_counts() {
        assert!(!reliable_formats(22631, 9999));
        assert!(!reliable_formats(26100, 4483));
        assert!(reliable_formats(26100, 4484));
        assert!(reliable_formats(26300, 1));
    }

    #[test]
    fn classic_mono_and_unknown_formats_never_keep_the_microphone_open() {
        assert!(!compatible(16_000, Some((2, 48_000))));
        assert!(!compatible(32_000, Some((1, 32_000))));
        assert!(!compatible(48_000, None));
        assert!(!compatible(48_000, Some((2, 16_000))));
        assert!(compatible(32_000, Some((2, 32_000))));
        assert!(compatible(48_000, Some((2, 48_000))));
    }

    #[test]
    #[ignore = "requires a compatible default microphone on Windows 11"]
    fn default_input_supports_standby() {
        let input = crate::audio_toolkit::default_input_device().expect("default input");
        assert!(can_hold(&input, true));
    }
}
