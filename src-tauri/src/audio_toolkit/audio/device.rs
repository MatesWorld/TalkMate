use cpal::traits::{DeviceTrait, HostTrait};

pub struct CpalDeviceInfo {
    pub index: String,
    pub name: String,
    pub is_default: bool,
    pub device: cpal::Device,
}

pub fn device_name(device: &cpal::Device) -> Result<String, cpal::Error> {
    Ok(device.description()?.name().to_owned())
}

/// Whether `device` is a Bluetooth microphone. Windows reports it through
/// cpal; macOS asks Core Audio for the device's transport. Linux (ALSA)
/// reports no transport, so it is never treated as Bluetooth there.
pub fn is_bluetooth(device: &cpal::Device) -> bool {
    #[cfg(target_os = "macos")]
    {
        macos::bluetooth_id(device).is_some()
    }
    #[cfg(not(target_os = "macos"))]
    {
        device
            .description()
            .is_ok_and(|description| description.interface_type() == cpal::InterfaceType::Bluetooth)
    }
}

#[cfg(target_os = "macos")]
pub(super) mod macos {
    use std::ffi::c_void;

    use cpal::traits::DeviceTrait;
    use objc2_core_foundation::CFString;

    #[repr(C)]
    struct AudioObjectPropertyAddress {
        selector: u32,
        scope: u32,
        element: u32,
    }

    #[link(name = "CoreAudio", kind = "framework")]
    unsafe extern "C" {
        fn AudioObjectGetPropertyData(
            object: u32,
            address: *const AudioObjectPropertyAddress,
            qualifier_size: u32,
            qualifier: *const c_void,
            data_size: *mut u32,
            data: *mut c_void,
        ) -> i32;
    }

    const fn four_cc(code: &[u8; 4]) -> u32 {
        u32::from_be_bytes(*code)
    }

    const SYSTEM_OBJECT: u32 = 1;
    const SCOPE_GLOBAL: u32 = four_cc(b"glob");
    const ELEMENT_MAIN: u32 = 0;
    const TRANSLATE_UID_TO_DEVICE: u32 = four_cc(b"uidd");
    const TRANSPORT_TYPE: u32 = four_cc(b"tran");
    const TRANSPORT_BLUETOOTH: u32 = four_cc(b"blue");
    const TRANSPORT_BLUETOOTH_LE: u32 = four_cc(b"blea");

    /// Reads one `u32` property of `object`, with an optional qualifier.
    fn read_u32(object: u32, selector: u32, qualifier: Option<&CFString>) -> Option<u32> {
        let address = AudioObjectPropertyAddress {
            selector,
            scope: SCOPE_GLOBAL,
            element: ELEMENT_MAIN,
        };
        let qualifier_ref: *const CFString =
            qualifier.map_or(std::ptr::null(), |q| q as *const CFString);
        let (qualifier_size, qualifier_ptr) = if qualifier.is_some() {
            (
                size_of::<*const CFString>() as u32,
                (&qualifier_ref as *const *const CFString).cast::<c_void>(),
            )
        } else {
            (0, std::ptr::null())
        };
        let mut value: u32 = 0;
        let mut size = size_of::<u32>() as u32;
        // SAFETY: the address names a property whose value is one UInt32,
        // `value` has room for it, and the qualifier (a CFStringRef, as
        // kAudioHardwarePropertyTranslateUIDToDevice takes) outlives the call.
        let status = unsafe {
            AudioObjectGetPropertyData(
                object,
                &address,
                qualifier_size,
                qualifier_ptr,
                &mut size,
                (&mut value as *mut u32).cast(),
            )
        };
        (status == 0).then_some(value)
    }

    pub fn bluetooth_id(device: &cpal::Device) -> Option<u32> {
        let id = device.id().ok()?;
        let uid = CFString::from_str(id.id());
        let device_id = read_u32(SYSTEM_OBJECT, TRANSLATE_UID_TO_DEVICE, Some(&uid))
            .filter(|&device_id| device_id != 0)?;
        matches!(
            read_u32(device_id, TRANSPORT_TYPE, None),
            Some(TRANSPORT_BLUETOOTH | TRANSPORT_BLUETOOTH_LE)
        )
        .then_some(device_id)
    }
}

pub fn list_input_devices() -> Result<Vec<CpalDeviceInfo>, Box<dyn std::error::Error>> {
    let host = crate::audio_toolkit::get_cpal_host();
    let default_name = host
        .default_input_device()
        .and_then(|d| device_name(&d).ok());

    let mut out = Vec::<CpalDeviceInfo>::new();

    for (index, device) in host.input_devices()?.enumerate() {
        let name = device_name(&device).unwrap_or_else(|_| "Unknown".into());

        let is_default = Some(name.clone()) == default_name;

        out.push(CpalDeviceInfo {
            index: index.to_string(),
            name,
            is_default,
            device,
        });
    }

    Ok(out)
}

pub fn list_output_devices() -> Result<Vec<CpalDeviceInfo>, Box<dyn std::error::Error>> {
    let host = crate::audio_toolkit::get_cpal_host();
    let default_name = host
        .default_output_device()
        .and_then(|d| device_name(&d).ok());

    let mut out = Vec::<CpalDeviceInfo>::new();

    for (index, device) in host.output_devices()?.enumerate() {
        let name = device_name(&device).unwrap_or_else(|_| "Unknown".into());

        let is_default = Some(name.clone()) == default_name;

        out.push(CpalDeviceInfo {
            index: index.to_string(),
            name,
            is_default,
            device,
        });
    }

    Ok(out)
}
