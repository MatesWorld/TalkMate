use std::process::Command;
use std::sync::mpsc::Receiver;

pub(super) fn run(stop: &Receiver<()>) {
    mute_until_stopped(stop, |program, args| {
        let out = Command::new(program)
            .env("LC_ALL", "C")
            .args(args)
            .output()
            .ok()?;
        out.status
            .success()
            .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
    });
}

fn mute_until_stopped(stop: &Receiver<()>, mut run: impl FnMut(&str, &[&str]) -> Option<String>) {
    // Resolve the default once. Query, mute and restore through the same
    // backend, even if the default changes while the user is speaking.
    if pipewire(stop, &mut run).is_none() && pulse(stop, &mut run).is_none() {
        alsa(stop, &mut run);
    }
}

// Some(()) means the backend handled the device, including an existing mute.
fn pipewire(
    stop: &Receiver<()>,
    run: &mut impl FnMut(&str, &[&str]) -> Option<String>,
) -> Option<()> {
    let info = run("wpctl", &["inspect", "@DEFAULT_AUDIO_SINK@"])?;
    let (id, _) = info.strip_prefix("id ")?.split_once(',')?;
    id.parse::<u32>().ok()?;
    let volume = run("wpctl", &["get-volume", id])?;
    if volume.contains("[MUTED]") {
        return Some(());
    }
    volume.strip_prefix("Volume:")?;
    run("wpctl", &["set-mute", id, "1"])?;
    let _ = stop.recv();
    // PipeWire can recycle the node ID after a disconnect.
    if let Some(serial) = node_serial(&info) {
        let current = run("wpctl", &["inspect", id]);
        if current.as_deref().and_then(node_serial) != Some(serial) {
            return Some(());
        }
    }
    run("wpctl", &["set-mute", id, "0"]);
    Some(())
}

fn pulse(stop: &Receiver<()>, run: &mut impl FnMut(&str, &[&str]) -> Option<String>) -> Option<()> {
    let sink = run("pactl", &["get-default-sink"])?;
    let sink = sink.trim();
    if sink.is_empty() {
        return None;
    }
    match run("pactl", &["get-sink-mute", sink])?.trim() {
        "Mute: yes" => return Some(()),
        "Mute: no" => {}
        _ => return None,
    }
    run("pactl", &["set-sink-mute", sink, "1"])?;
    let _ = stop.recv();
    run("pactl", &["set-sink-mute", sink, "0"]);
    Some(())
}

fn alsa(stop: &Receiver<()>, run: &mut impl FnMut(&str, &[&str]) -> Option<String>) -> Option<()> {
    // amixer info: Card default 'PCH'/'HDA Intel PCH'
    let info = run("amixer", &["info"])?;
    let card = info
        .lines()
        .next()?
        .split('\'')
        .nth(1)
        .filter(|s| !s.is_empty())?;
    let state = run("amixer", &["-c", card, "get", "Master"])?;
    if state.contains("[on]") && !state.contains("[off]") {
        run("amixer", &["-c", card, "set", "Master", "mute"])?;
        let _ = stop.recv();
        run("amixer", &["-c", card, "set", "Master", "unmute"]);
    }
    Some(())
}

fn node_serial(info: &str) -> Option<&str> {
    info.lines().find_map(|line| {
        line.trim_start_matches([' ', '*'])
            .strip_prefix("object.serial = ")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn commands(answers: &[(&str, &str)]) -> Vec<String> {
        let (_, stop) = std::sync::mpsc::channel();
        let mut changes = Vec::new();
        mute_until_stopped(&stop, |program, args| {
            let command = format!("{program} {}", args.join(" "));
            if args.contains(&"set-mute")
                || args.contains(&"set-sink-mute")
                || args.contains(&"set")
            {
                changes.push(command.clone());
            }
            answers
                .iter()
                .find(|(key, _)| *key == command)
                .map(|(_, reply)| reply.to_string())
        });
        changes
    }

    #[test]
    fn restores_only_the_pipewire_node_that_was_muted() {
        let mut replies = [
            (
                "wpctl inspect @DEFAULT_AUDIO_SINK@",
                "id 31, type Node\n * object.serial = 42",
            ),
            ("wpctl get-volume 31", "Volume: 0.5"),
            ("wpctl set-mute 31 1", ""),
            (
                "wpctl inspect 31",
                "id 31, type Node\n * object.serial = 42",
            ),
        ];
        assert_eq!(
            commands(&replies),
            ["wpctl set-mute 31 1", "wpctl set-mute 31 0"]
        );
        replies[3].1 = "id 31, type Node\n * object.serial = 43";
        assert_eq!(commands(&replies), ["wpctl set-mute 31 1"]);
        replies[1].1 = "Volume: 0.5 [MUTED]";
        assert!(commands(&replies).is_empty());
    }

    #[test]
    fn only_the_successful_backend_restores_its_original_output() {
        let replies = [
            ("wpctl inspect @DEFAULT_AUDIO_SINK@", "id 31, type Node"),
            ("wpctl get-volume 31", "Volume: 0.5"),
            ("pactl get-default-sink", "headphones\n"),
            ("pactl get-sink-mute headphones", "Mute: no"),
            ("pactl set-sink-mute headphones 1", ""),
        ];
        assert_eq!(
            commands(&replies),
            [
                "wpctl set-mute 31 1",
                "pactl set-sink-mute headphones 1",
                "pactl set-sink-mute headphones 0"
            ]
        );
        assert_eq!(
            commands(&replies[..4]),
            ["wpctl set-mute 31 1", "pactl set-sink-mute headphones 1"]
        );
        assert_eq!(
            commands(&[
                ("amixer info", "Card default 'PCH'/'HDA Intel PCH'"),
                ("amixer -c PCH get Master", "Front Left [on]"),
                ("amixer -c PCH set Master mute", ""),
            ]),
            [
                "amixer -c PCH set Master mute",
                "amixer -c PCH set Master unmute"
            ]
        );
    }
}
