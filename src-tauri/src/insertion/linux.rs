//! Identify the focused editor over AT-SPI on both X11 and Wayland.
//! Query only object references, states and roles. Never fetch text.
use super::{FocusedInsertionSnapshot, FocusedTextTargetIdentifier};
use gtk::{
    gio::{self, Cancellable, DBusCallFlags, DBusConnection, DBusConnectionFlags},
    glib::{variant::ObjectPath, ToVariant, Variant},
};
use std::time::{Duration, Instant};

type Accessible = (String, ObjectPath);
const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
// AtspiStateType bit positions, from atspi-constants.h.
const FIELD: u32 = (1 << 7) | (1 << 8) | (1 << 12); // editable, enabled, focused

fn field(
    process: u32,
    app: &str,
    path: &str,
    role: u32,
    states: &[u32],
) -> Option<FocusedInsertionSnapshot> {
    // Editable spin button, text, paragraph, entry, document text. In particular a password
    // (role 40) can be editable and focused too.
    if process == 0
        || process == std::process::id()
        || !matches!(role, 52 | 61 | 73 | 79 | 94)
        || states.first()? & FIELD != FIELD
    {
        return None;
    }
    Some(FocusedInsertionSnapshot {
        target_identifier: FocusedTextTargetIdentifier {
            process_identifier: process,
            element_identifier: app.bytes().chain(path.bytes()).map(i32::from).collect(),
        },
        selection: None,
        context: None,
        secure: false,
        destination: None,
        numeric: (role == 52).then(|| {
            // GTK initializes the process locale. Copy its decimal separator immediately.
            let separator = unsafe { std::ffi::CStr::from_ptr(libc::nl_langinfo(libc::RADIXCHAR)) };
            super::NumericField::Decimal(separator.to_string_lossy().into_owned())
        }),
        unverified: false,
    })
}

pub(super) fn capture() -> Option<FocusedInsertionSnapshot> {
    // Bound the whole search, including unresponsive accessibility providers.
    let deadline = Instant::now() + Duration::from_millis(250);
    let call = |bus: &DBusConnection,
                name: &str,
                path: &str,
                interface: &str,
                method: &str,
                args: Option<&Variant>| {
        let remaining = deadline.checked_duration_since(Instant::now())?;
        bus.call_sync(
            Some(name),
            path,
            interface,
            method,
            args,
            None,
            DBusCallFlags::NONE,
            remaining.as_millis().clamp(1, 50) as i32,
            Cancellable::NONE,
        )
        .ok()
    };
    let session = gio::bus_get_sync(gio::BusType::Session, Cancellable::NONE).ok()?;
    let (address,) = call(
        &session,
        "org.a11y.Bus",
        "/org/a11y/bus",
        "org.a11y.Bus",
        "GetAddress",
        None,
    )?
    .get::<(String,)>()?;
    let bus = DBusConnection::for_address_sync(
        &address,
        DBusConnectionFlags::AUTHENTICATION_CLIENT | DBusConnectionFlags::MESSAGE_BUS_CONNECTION,
        None,
        Cancellable::NONE,
    )
    .ok()?;
    let (apps,) = call(
        &bus,
        "org.a11y.atspi.Registry",
        "/org/a11y/atspi/accessible/root",
        ACCESSIBLE,
        "GetChildren",
        None,
    )?
    .get::<(Vec<Accessible>,)>()?;

    // Collection.GetMatches uses two state words, four role words, and
    // MATCH_ALL (1). Ask for two matches so ambiguous focus fails closed.
    let rule = (
        vec![FIELD as i32, 0],
        1,
        std::collections::HashMap::<String, String>::new(),
        1,
        vec![0i32; 4],
        1,
        Vec::<String>::new(),
        1,
        false,
    );
    let query = (rule, 1u32, 2i32, true).to_variant();
    let mut found = None;
    for (app, root) in apps {
        let Some((matches,)) = call(
            &bus,
            &app,
            &root,
            "org.a11y.atspi.Collection",
            "GetMatches",
            Some(&query),
        )
        .and_then(|reply| reply.get::<(Vec<Accessible>,)>()) else {
            continue;
        };
        for candidate in matches {
            if found.replace(candidate).is_some() {
                return None;
            }
        }
    }
    let (app, path) = found?;
    let (process,) = call(
        &bus,
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        "org.freedesktop.DBus",
        "GetConnectionUnixProcessID",
        Some(&(app.as_str(),).to_variant()),
    )?
    .get::<(u32,)>()?;
    let (role,) = call(&bus, &app, &path, ACCESSIBLE, "GetRole", None)?.get::<(u32,)>()?;
    let (states,) = call(&bus, &app, &path, ACCESSIBLE, "GetState", None)?.get::<(Vec<u32>,)>()?;
    field(process, &app, &path, role, &states)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_identified_editors_can_receive_dictation_and_history() {
        let editor = |path, role, state| field(7, ":1.2", path, role, &[state, 0]);
        let original = editor("/first", 79, FIELD).unwrap();
        assert!(!original.secure && !original.unverified);
        assert!(original.context.is_none() && original.selection.is_none());
        assert!(original.numeric.is_none());
        assert!(editor("/amount", 52, FIELD).unwrap().numeric.is_some());
        assert!(editor("/amount", 52, FIELD ^ (1 << 7)).is_none());
        assert_ne!(
            original.target_identifier,
            editor("/second", 79, FIELD).unwrap().target_identifier
        );
        for role in [0, 40, 60] {
            assert!(editor("/first", role, FIELD).is_none());
        }
        for bit in [7, 8, 12] {
            assert!(editor("/first", 79, FIELD ^ (1 << bit)).is_none());
        }
        assert!(field(std::process::id(), ":1.2", "/first", 79, &[FIELD]).is_none());
    }
}
