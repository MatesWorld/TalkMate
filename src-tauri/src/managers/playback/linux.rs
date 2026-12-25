use std::sync::mpsc::Receiver;

pub(super) fn run(stop: &Receiver<()>) {
    if get_mute() == Some(false) {
        set_mute(true);
        let _ = stop.recv();
        set_mute(false);
    }
}

fn set_mute(mute: bool) {
    use std::process::Command;

    let mute_val = if mute { "1" } else { "0" };
    let amixer_state = if mute { "mute" } else { "unmute" };

    // Try multiple backends to increase compatibility
    // 1. PipeWire (wpctl)
    if Command::new("wpctl")
        .args(["set-mute", "@DEFAULT_AUDIO_SINK@", mute_val])
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
    {
        return;
    }

    // 2. PulseAudio (pactl)
    if Command::new("pactl")
        .args(["set-sink-mute", "@DEFAULT_SINK@", mute_val])
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
    {
        return;
    }

    // 3. ALSA (amixer)
    let _ = Command::new("amixer")
        .args(["set", "Master", amixer_state])
        .output();
}

fn get_mute() -> Option<bool> {
    use std::process::Command;

    // 1. PipeWire (wpctl): prints "[MUTED]" in the volume line when muted.
    if let Ok(out) = Command::new("wpctl")
        .args(["get-volume", "@DEFAULT_AUDIO_SINK@"])
        .output()
    {
        if out.status.success() {
            return Some(String::from_utf8_lossy(&out.stdout).contains("[MUTED]"));
        }
    }

    // 2. PulseAudio (pactl): prints "Mute: yes" / "Mute: no".
    // Force LC_ALL=C so a localized system still emits the parseable English
    // "yes"/"no" instead of e.g. "ja"/"nein".
    if let Ok(out) = Command::new("pactl")
        .env("LC_ALL", "C")
        .args(["get-sink-mute", "@DEFAULT_SINK@"])
        .output()
    {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).to_lowercase();
            if s.contains("yes") {
                return Some(true);
            }
            if s.contains("no") {
                return Some(false);
            }
        }
    }

    // 3. ALSA (amixer): prints "[off]" for muted channels, "[on]" otherwise.
    // LC_ALL=C keeps the "[on]"/"[off]" tokens stable across locales.
    if let Ok(out) = Command::new("amixer")
        .env("LC_ALL", "C")
        .args(["get", "Master"])
        .output()
    {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout);
            if s.contains("[off]") {
                return Some(true);
            }
            if s.contains("[on]") {
                return Some(false);
            }
        }
    }

    None
}
