//! Platform-agnostic hotkey manager built on top of KeyboardListener

use std::collections::{HashMap, HashSet};
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

use crate::error::{Error, Result};
use crate::listener::{BlockingHotkeys, KeyboardListener};
use crate::types::{Hotkey, HotkeyEvent, HotkeyId, HotkeyState, Key, KeyEvent};

/// Internal state shared between the manager and the processing thread
struct ManagerState {
    hotkeys: HashMap<HotkeyId, Hotkey>,
    next_id: u32,
    /// Optional notification for ordinary typing, ordered with the hotkeys.
    unmatched_key_down: Option<HotkeyId>,
    /// Track which hotkeys are currently pressed
    pressed_hotkeys: HashSet<HotkeyId>,
    /// Pressed keyed hotkeys that have seen a modifier event since their press.
    /// A matching key-down for one of these is a fresh press whose key-up was
    /// missed (Secure Input, a disabled tap, a dropped device), not autorepeat.
    interrupted_hotkeys: HashSet<HotkeyId>,
}

/// Left and right clicks are only reported while a modifier is held, so their
/// button-up can go missing; they keep releasing when the modifiers stop
/// matching. Other mouse buttons always report their button-up.
fn is_modifier_gated_click(key: Key) -> bool {
    matches!(key, Key::MouseLeft | Key::MouseRight)
}

impl ManagerState {
    fn matches(&self, hotkey: &Hotkey, event: &KeyEvent) -> bool {
        hotkey.key == event.key
            && hotkey.modifiers.matches(event.modifiers)
            && hotkey.held_key.is_none_or(|held| {
                self.pressed_hotkeys.iter().any(|id| {
                    self.hotkeys.get(id).is_some_and(|prefix| {
                        prefix.key == Some(held)
                            && prefix.held_key.is_none()
                            && prefix.modifiers == hotkey.modifiers
                    })
                })
            })
    }

    fn new() -> Self {
        Self {
            hotkeys: HashMap::new(),
            next_id: 0,
            unmatched_key_down: None,
            pressed_hotkeys: HashSet::new(),
            interrupted_hotkeys: HashSet::new(),
        }
    }

    /// Process a key event and return any matching hotkey events
    fn process_event(&mut self, event: &KeyEvent) -> Vec<HotkeyEvent> {
        let mut results = Vec::new();

        if event.key.is_none() {
            for (&id, hotkey) in &self.hotkeys {
                if hotkey.key.is_some() && self.pressed_hotkeys.contains(&id) {
                    self.interrupted_hotkeys.insert(id);
                }
            }
        }

        if event.is_key_down {
            // A second listener can see a blocked modifier differently or
            // deliver a cancellation before the shortcut it belongs to.
            // Report only keyboard presses outside registered shortcuts,
            // including neither mouse buttons nor a shortcut's autorepeat.
            if let (Some(id), Some(key)) = (self.unmatched_key_down, event.key) {
                if !matches!(
                    key,
                    Key::MouseLeft
                        | Key::MouseRight
                        | Key::MouseMiddle
                        | Key::MouseX1
                        | Key::MouseX2
                ) && !self
                    .hotkeys
                    .values()
                    .any(|hotkey| self.matches(hotkey, event))
                {
                    results.push(HotkeyEvent {
                        id,
                        state: HotkeyState::Pressed,
                    });
                    return results;
                }
            }
            // Check for hotkeys that should be pressed. An interrupted keyed
            // hotkey missed its key-up, so release it before pressing again.
            // Side buttons don't autorepeat. A new press after a lost
            // button-up (e.g. during a window switch) is always a fresh hold.
            let mouse_press = matches!(
                event.key,
                Some(Key::MouseMiddle | Key::MouseX1 | Key::MouseX2)
            );
            let to_press: Vec<HotkeyId> = self
                .hotkeys
                .iter()
                .filter(|(&id, hotkey)| {
                    self.matches(hotkey, event)
                        && (!self.pressed_hotkeys.contains(&id)
                            || mouse_press
                            || self.interrupted_hotkeys.contains(&id))
                })
                .map(|(&id, _)| id)
                .collect();

            for id in to_press {
                self.interrupted_hotkeys.remove(&id);
                if !self.pressed_hotkeys.insert(id) {
                    results.push(HotkeyEvent {
                        id,
                        state: HotkeyState::Released,
                    });
                }
                results.push(HotkeyEvent {
                    id,
                    state: HotkeyState::Pressed,
                });
            }
        } else {
            // Check for hotkeys that should be released
            // A keyed hotkey is released only when its key is released, whatever
            // the modifiers are by then: people often lift a modifier just before
            // the key, and that must not end a held combo early. A modifier-only
            // hotkey (or a left/right-click one) is released by a modifier event
            // whose modifiers no longer match; one that still matches (e.g.
            // tapping Shift while a Cmd-only hotkey is held) must not release it.
            let to_release: Vec<HotkeyId> = self
                .hotkeys
                .iter()
                .filter(|(&id, hotkey)| {
                    let modifiers_broke =
                        event.key.is_none() && !hotkey.modifiers.matches(event.modifiers);
                    self.pressed_hotkeys.contains(&id)
                        && match hotkey.key {
                            Some(key) if is_modifier_gated_click(key) => {
                                event.key == Some(key) || modifiers_broke
                            }
                            Some(key) => event.key == Some(key),
                            None => modifiers_broke,
                        }
                })
                .map(|(&id, _)| id)
                .collect();

            for id in to_release {
                self.pressed_hotkeys.remove(&id);
                self.interrupted_hotkeys.remove(&id);
                results.push(HotkeyEvent {
                    id,
                    state: HotkeyState::Released,
                });
            }
        }

        results
    }
}

/// Platform-agnostic Hotkey Manager
///
/// This manager wraps a `KeyboardListener` and filters events against
/// registered hotkeys, emitting `HotkeyEvent`s when matches occur.
///
/// Registered hotkeys are blocked from reaching other applications.
/// Note: On Linux, blocking requires write access to `/dev/uinput`
/// (non-blocked keystrokes are re-injected through it).
pub struct HotkeyManager {
    state: Arc<Mutex<ManagerState>>,
    event_receiver: Receiver<HotkeyEvent>,
    /// Dropping it stops the event loop.
    listener: Option<KeyboardListener>,
    _thread_handle: Option<JoinHandle<()>>,
    /// Shared set of hotkeys to block
    blocking_hotkeys: Option<BlockingHotkeys>,
}

impl HotkeyManager {
    /// Create a new HotkeyManager (non-blocking mode)
    ///
    /// On macOS, this will check for accessibility permissions and fail if not granted.
    pub fn new() -> Result<Self> {
        let (tx, rx) = mpsc::channel();
        let mut manager = Self::start(KeyboardListener::new()?, None, move |event| {
            let _ = tx.send(event);
        });
        manager.event_receiver = rx;
        Ok(manager)
    }

    /// Create a new HotkeyManager with blocking support
    ///
    /// On macOS, this will check for accessibility permissions and fail if not granted.
    /// Registered hotkeys will be blocked from reaching other applications.
    ///
    /// Note: On Linux, blocking requires write access to `/dev/uinput`
    /// and this fails with an actionable error without it.
    pub fn new_with_blocking() -> Result<Self> {
        let (tx, rx) = mpsc::channel();
        let mut manager = Self::new_with_blocking_handler(move |event| {
            let _ = tx.send(event);
        })?;
        manager.event_receiver = rx;
        Ok(manager)
    }

    /// Like `new_with_blocking`, but hands each event to `on_event` instead of
    /// `recv` and `try_recv`. A caller that also waits for other work can send
    /// both to one channel rather than poll. The handler must not block or
    /// call back into the manager.
    pub fn new_with_blocking_handler(
        on_event: impl Fn(HotkeyEvent) + Send + 'static,
    ) -> Result<Self> {
        let blocking_hotkeys: BlockingHotkeys = Arc::new(Mutex::new(HashSet::new()));
        let listener = KeyboardListener::new_with_blocking(blocking_hotkeys.clone())?;
        Ok(Self::start(listener, Some(blocking_hotkeys), on_event))
    }

    fn start(
        mut listener: KeyboardListener,
        blocking_hotkeys: Option<BlockingHotkeys>,
        on_event: impl Fn(HotkeyEvent) + Send + 'static,
    ) -> Self {
        let events = listener.take_events();
        let state = Arc::new(Mutex::new(ManagerState::new()));
        let thread_state = Arc::clone(&state);
        let handle = thread::spawn(move || Self::event_loop(events, thread_state, on_event));

        Self {
            state,
            event_receiver: mpsc::channel().1,
            listener: Some(listener),
            _thread_handle: Some(handle),
            blocking_hotkeys,
        }
    }

    /// Event processing loop. Ends when the listener stops.
    fn event_loop(
        events: Receiver<KeyEvent>,
        state: Arc<Mutex<ManagerState>>,
        on_event: impl Fn(HotkeyEvent),
    ) {
        for key_event in events {
            if let Ok(mut state) = state.lock() {
                state
                    .process_event(&key_event)
                    .into_iter()
                    .for_each(&on_event);
            }
        }
    }

    /// Request a press notification for unmatched keyboard keys. The key
    /// itself is neither blocked nor included in the notification.
    pub fn listen_for_unmatched_keys(&self) -> Result<HotkeyId> {
        let mut state = self.state.lock().map_err(|_| Error::MutexPoisoned)?;
        if let Some(id) = state.unmatched_key_down {
            return Ok(id);
        }
        let id = HotkeyId(state.next_id);
        state.next_id += 1;
        state.unmatched_key_down = Some(id);
        Ok(id)
    }

    /// Register a hotkey and return its unique ID
    ///
    /// Returns an error if the hotkey is already registered.
    pub fn register(&self, hotkey: Hotkey) -> Result<HotkeyId> {
        self.register_with_blocking(hotkey, true)
    }

    /// Report the shortcut while allowing the foreground app to see it.
    pub fn register_passthrough(&self, hotkey: Hotkey) -> Result<HotkeyId> {
        self.register_with_blocking(hotkey, false)
    }

    fn register_with_blocking(&self, hotkey: Hotkey, block: bool) -> Result<HotkeyId> {
        let mut state = self.state.lock().map_err(|_| Error::MutexPoisoned)?;

        // Check if already registered
        for (id, existing) in &state.hotkeys {
            if existing == &hotkey {
                return Err(Error::HotkeyAlreadyRegistered(format!(
                    "{} (id: {:?})",
                    hotkey, id
                )));
            }
        }

        let id = HotkeyId(state.next_id);
        state.next_id += 1;
        state.hotkeys.insert(id, hotkey);

        // Add to blocking set
        if let Some(blocking_hotkeys) = self.blocking_hotkeys.as_ref().filter(|_| block) {
            if let Ok(mut blocking) = blocking_hotkeys.lock() {
                blocking.insert(hotkey);
            }
        }

        Ok(id)
    }

    /// Unregister a hotkey by its ID
    ///
    /// Returns an error if the hotkey ID is not found.
    pub fn unregister(&self, id: HotkeyId) -> Result<()> {
        let mut state = self.state.lock().map_err(|_| Error::MutexPoisoned)?;

        let hotkey = state.hotkeys.remove(&id);
        state.pressed_hotkeys.remove(&id);
        state.interrupted_hotkeys.remove(&id);
        if hotkey.is_none() {
            return Err(Error::HotkeyNotFound(id));
        }

        // Remove from blocking set
        if let Some(blocking_hotkeys) = &self.blocking_hotkeys {
            if let Some(hotkey) = hotkey {
                if let Ok(mut blocking) = blocking_hotkeys.lock() {
                    blocking.remove(&hotkey);
                }
            }
        }

        Ok(())
    }

    /// Get the hotkey definition associated with an ID
    ///
    /// Returns `None` if the ID is not found.
    pub fn get_hotkey(&self, id: HotkeyId) -> Option<Hotkey> {
        let state = self.state.lock().ok()?;
        state.hotkeys.get(&id).copied()
    }

    /// Blocking receive for hotkey events
    ///
    /// Blocks until a hotkey event is received or the event loop stops.
    pub fn recv(&self) -> Result<HotkeyEvent> {
        self.event_receiver
            .recv()
            .map_err(|_| Error::EventLoopNotRunning)
    }

    /// Non-blocking receive for hotkey events
    ///
    /// Returns `Some(event)` if an event is available, `None` otherwise.
    pub fn try_recv(&self) -> Option<HotkeyEvent> {
        match self.event_receiver.try_recv() {
            Ok(event) => Some(event),
            Err(TryRecvError::Empty) => None,
            Err(TryRecvError::Disconnected) => None,
        }
    }

    /// Get the number of currently registered hotkeys
    pub fn hotkey_count(&self) -> usize {
        let state = if let Ok(s) = self.state.lock() {
            s
        } else {
            return 0;
        };
        state.hotkeys.len()
    }
}

impl Drop for HotkeyManager {
    fn drop(&mut self) {
        self.listener = None;
        // Join the thread to ensure clean shutdown
        if let Some(handle) = self._thread_handle.take() {
            let _ = handle.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::{Key, Modifiers};

    fn make_key_event(modifiers: Modifiers, key: Option<Key>, is_key_down: bool) -> KeyEvent {
        KeyEvent {
            modifiers,
            key,
            is_key_down,
            changed_modifier: None,
        }
    }

    fn make_modifier_event(
        modifiers: Modifiers,
        is_key_down: bool,
        changed: Modifiers,
    ) -> KeyEvent {
        KeyEvent {
            modifiers,
            key: None,
            is_key_down,
            changed_modifier: Some(changed),
        }
    }

    /// Nothing polls for shutdown any more, so a missed wake would hang here.
    #[cfg(windows)]
    #[test]
    fn a_manager_stops_while_resting_and_right_after_it_starts() {
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            for rest in [0, 0, 0, 0, 0, 1, 20, 300] {
                let manager = HotkeyManager::new_with_blocking_handler(|_| {}).unwrap();
                manager.register("ctrl+alt+f13".parse().unwrap()).unwrap();
                thread::sleep(std::time::Duration::from_millis(rest));
                drop(manager);
            }
            let _ = tx.send(());
        });
        assert!(rx.recv_timeout(std::time::Duration::from_secs(20)).is_ok());
    }

    #[test]
    fn the_handler_gets_every_event_in_order_until_the_listener_stops() {
        let state = Arc::new(Mutex::new(ManagerState::new()));
        state.lock().unwrap().hotkeys.insert(
            HotkeyId(0),
            Hotkey::new(Modifiers::empty(), Key::F13).unwrap(),
        );
        let (keys, events) = mpsc::channel();
        for down in [true, false, true] {
            keys.send(make_key_event(Modifiers::empty(), Some(Key::F13), down))
                .unwrap();
        }
        drop(keys);
        let (tx, rx) = mpsc::channel();
        HotkeyManager::event_loop(events, state, move |event| tx.send(event.state).unwrap());
        assert_eq!(
            rx.iter().collect::<Vec<_>>(),
            [
                HotkeyState::Pressed,
                HotkeyState::Released,
                HotkeyState::Pressed
            ]
        );
    }

    mod manager_state {
        use super::*;

        #[test]
        fn a_pass_through_modifier_leaves_close_tab_alone_until_w_is_armed() {
            for modifier in [Modifiers::CTRL_LEFT, Modifiers::CMD_LEFT] {
                let manager = HotkeyManager {
                    state: Arc::new(Mutex::new(ManagerState::new())),
                    event_receiver: mpsc::channel().1,
                    listener: None,
                    _thread_handle: None,
                    blocking_hotkeys: Some(Arc::new(Mutex::new(HashSet::new()))),
                };
                let hold = manager
                    .register_passthrough(Hotkey::new(modifier, None).unwrap())
                    .unwrap();
                let blocking = manager.blocking_hotkeys.as_ref().unwrap();
                let input = |event| manager.state.lock().unwrap().process_event(&event);
                assert_eq!(
                    input(make_modifier_event(modifier, true, modifier))[0].id,
                    hold
                );
                let w = |down| make_key_event(modifier, Some(Key::W), down);
                assert!(blocking.lock().unwrap().is_empty());
                assert!(input(w(true)).is_empty());
                input(w(false));
                let chord = Hotkey::new(modifier, Key::W).unwrap();
                let switch = manager.register(chord).unwrap();
                assert!(blocking.lock().unwrap().contains(&chord));
                assert_eq!(input(w(true))[0].id, switch);
                manager.unregister(switch).unwrap();
                input(w(false));
                assert!(blocking.lock().unwrap().is_empty());
                assert!(input(w(true)).is_empty());
                assert_eq!(
                    input(make_modifier_event(Modifiers::empty(), false, modifier))[0].id,
                    hold
                );
            }
        }

        #[test]
        fn a_lost_mouse_release_cannot_disable_the_next_hold_after_a_chord() {
            let mut state = ManagerState::new();
            let hold = Hotkey::new(Modifiers::empty(), Key::MouseX1).unwrap();
            let mut write = Hotkey::new(Modifiers::empty(), Key::W).unwrap();
            write.held_key = hold.key;
            state.hotkeys.insert(HotkeyId(0), hold);
            state.hotkeys.insert(HotkeyId(1), write);
            let edge = |key, down| make_key_event(Modifiers::empty(), Some(key), down);
            state.process_event(&edge(Key::MouseX1, true));
            state.process_event(&edge(Key::W, true));
            state.process_event(&edge(Key::W, false));
            let next = state.process_event(&edge(Key::MouseX1, true));
            assert_eq!(next.len(), 2);
            assert_eq!(next[0].state, HotkeyState::Released);
            assert_eq!(next[1].state, HotkeyState::Pressed);
            assert_eq!(next[1].id, HotkeyId(0));
        }

        #[test]
        fn a_chord_only_matches_during_the_registered_hold() {
            for key in [Key::MouseX1, Key::F9] {
                let mut state = ManagerState::new();
                let press = |key, down| make_key_event(Modifiers::empty(), Some(key), down);
                let hold = Hotkey::new(Modifiers::empty(), key).unwrap();
                let mut chord = Hotkey::new(Modifiers::empty(), Key::W).unwrap();
                chord.held_key = Some(key);
                state.hotkeys.insert(HotkeyId(0), hold);
                state.hotkeys.insert(HotkeyId(1), chord);
                state.unmatched_key_down = Some(HotkeyId(2));
                assert_eq!(state.process_event(&press(Key::W, true))[0].id, HotkeyId(2));
                state.process_event(&press(Key::W, false));
                assert_eq!(state.process_event(&press(key, true))[0].id, HotkeyId(0));
                assert_eq!(state.process_event(&press(Key::W, true))[0].id, HotkeyId(1));
                assert!(state.process_event(&press(Key::W, true)).is_empty());
                state.process_event(&press(key, false));
                assert_eq!(
                    state.process_event(&press(Key::W, false))[0].id,
                    HotkeyId(1)
                );
                assert_eq!(state.process_event(&press(Key::W, true))[0].id, HotkeyId(2));
            }
        }

        #[test]
        fn typing_interrupts_but_send_repeats_and_mouse_clicks_do_not() {
            let mut state = ManagerState::new();
            let other = HotkeyId(0);
            let send = HotkeyId(1);
            state.unmatched_key_down = Some(other);
            state
                .hotkeys
                .insert(send, "alt_left+enter".parse().unwrap());
            let press = |key| make_key_event(Modifiers::OPT_LEFT, Some(key), true);
            assert_eq!(state.process_event(&press(Key::Return))[0].id, send);
            assert!(state.process_event(&press(Key::Return)).is_empty());
            assert!(state.process_event(&press(Key::MouseX1)).is_empty());
            assert_eq!(state.process_event(&press(Key::V))[0].id, other);
            assert_eq!(
                state.process_event(&make_key_event(
                    Modifiers::SHIFT_LEFT,
                    Some(Key::Return),
                    true
                ))[0]
                    .id,
                other
            );
        }

        #[test]
        fn register_and_lookup_hotkey() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();

            let id = HotkeyId(state.next_id);
            state.next_id += 1;
            state.hotkeys.insert(id, hotkey);

            assert_eq!(state.hotkeys.get(&id), Some(&hotkey));
            assert_eq!(state.hotkeys.len(), 1);
        }

        #[test]
        fn hotkey_press_generates_event() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Simulate Cmd+K key down (event uses side-specific modifier)
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].id, id);
            assert_eq!(results[0].state, HotkeyState::Pressed);
            assert!(state.pressed_hotkeys.contains(&id));
        }

        #[test]
        fn hotkey_release_generates_event() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Press first
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            state.process_event(&event);

            // Then release the key
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), false);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].id, id);
            assert_eq!(results[0].state, HotkeyState::Released);
            assert!(!state.pressed_hotkeys.contains(&id));
        }

        #[test]
        fn no_duplicate_press_events() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Press once
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);

            // Press again (key repeat) - should not generate another event
            let results = state.process_event(&event);
            assert_eq!(results.len(), 0);
        }

        #[test]
        fn keyed_hotkey_held_until_its_key_is_released() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD | Modifiers::SHIFT, Key::Space).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            let event = make_key_event(
                Modifiers::CMD_LEFT | Modifiers::SHIFT_LEFT,
                Some(Key::Space),
                true,
            );
            state.process_event(&event);
            assert!(state.pressed_hotkeys.contains(&id));

            // Lifting the modifiers while Space is still held keeps it pressed
            let event = make_modifier_event(Modifiers::CMD_LEFT, false, Modifiers::SHIFT_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);
            let event = make_modifier_event(Modifiers::empty(), false, Modifiers::CMD_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);
            assert!(state.pressed_hotkeys.contains(&id));

            // Releasing Space, now with no modifiers held, releases it
            let event = make_key_event(Modifiers::empty(), Some(Key::Space), false);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Released);
            assert!(!state.pressed_hotkeys.contains(&id));
        }

        #[cfg(windows)]
        #[test]
        fn windows_listener_recovers_a_missed_release_through_the_manager() {
            use crate::platform::windows::listener::tests::missed_release_events;
            use HotkeyState::{Pressed, Released};
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            state.hotkeys.insert(HotkeyId(0), hotkey);
            let input = missed_release_events(hotkey);
            assert_eq!(
                input
                    .iter()
                    .filter(|e| e.key == Some(Key::K) && e.is_key_down)
                    .count(),
                2
            );
            let edges: Vec<_> = input
                .iter()
                .flat_map(|e| state.process_event(e))
                .map(|e| e.state)
                .collect();
            assert_eq!(edges, [Pressed, Released, Pressed, Released]);
            assert!(state.pressed_hotkeys.is_empty());
        }

        #[test]
        fn keyed_hotkey_recovers_from_a_missed_key_up() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            let press = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            state.process_event(&press);

            // Autorepeat while held is not a new press
            assert_eq!(state.process_event(&press).len(), 0);

            // Cmd is lifted and pressed again, but K's key-up never arrives
            let event = make_modifier_event(Modifiers::empty(), false, Modifiers::CMD_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);
            let event = make_modifier_event(Modifiers::CMD_LEFT, true, Modifiers::CMD_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);

            // The next press is not swallowed: the stale press is released first
            let states: Vec<_> = state
                .process_event(&press)
                .iter()
                .map(|e| e.state)
                .collect();
            assert_eq!(states, vec![HotkeyState::Released, HotkeyState::Pressed]);
            assert!(state.pressed_hotkeys.contains(&id));
            assert!(state.interrupted_hotkeys.is_empty());
        }

        #[test]
        fn mouse_hotkey_releases_when_its_modifier_lifts() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CTRL, Key::MouseLeft).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            let event = make_key_event(Modifiers::CTRL_LEFT, Some(Key::MouseLeft), true);
            state.process_event(&event);

            // The button-up is not reported without Ctrl, so Ctrl-up releases
            let event = make_modifier_event(Modifiers::empty(), false, Modifiers::CTRL_LEFT);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Released);
            assert!(!state.pressed_hotkeys.contains(&id));
        }

        #[test]
        fn wrong_modifiers_dont_trigger() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            state.hotkeys.insert(HotkeyId(0), hotkey);

            // Press Shift+K instead of Cmd+K
            let event = make_key_event(Modifiers::SHIFT_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 0);
        }

        #[test]
        fn modifier_only_hotkey() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD | Modifiers::SHIFT, None).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Press Cmd+Shift (no key) — events use side-specific modifiers
            let event = make_modifier_event(
                Modifiers::CMD_LEFT | Modifiers::SHIFT_LEFT,
                true,
                Modifiers::SHIFT_LEFT,
            );
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Pressed);
        }

        #[test]
        fn multiple_hotkeys_same_key() {
            let mut state = ManagerState::new();

            // Cmd+K and Ctrl+K
            let hotkey1 = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let hotkey2 = Hotkey::new(Modifiers::CTRL, Key::K).unwrap();
            let id1 = HotkeyId(0);
            let id2 = HotkeyId(1);
            state.hotkeys.insert(id1, hotkey1);
            state.hotkeys.insert(id2, hotkey2);

            // Press Cmd+K
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].id, id1);

            // Press Ctrl+K (release Cmd first)
            state.pressed_hotkeys.clear();
            let event = make_key_event(Modifiers::CTRL_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].id, id2);
        }

        #[test]
        fn key_only_hotkey() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::empty(), Key::F1).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Press F1 with no modifiers
            let event = make_key_event(Modifiers::empty(), Some(Key::F1), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Pressed);

            // F1 with modifiers should NOT trigger
            state.pressed_hotkeys.clear();
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::F1), true);
            let results = state.process_event(&event);

            assert_eq!(results.len(), 0);
        }

        #[test]
        fn modifier_only_hotkey_not_released_by_unrelated_modifier() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, None).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Cmd down — hotkey pressed
            let event = make_modifier_event(Modifiers::CMD_LEFT, true, Modifiers::CMD_LEFT);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Pressed);

            // Shift down while Cmd held — no state change
            let event = make_modifier_event(
                Modifiers::CMD_LEFT | Modifiers::SHIFT_LEFT,
                true,
                Modifiers::SHIFT_LEFT,
            );
            assert_eq!(state.process_event(&event).len(), 0);

            // Shift up — Cmd is still held and still matches, so the hotkey
            // must NOT be released
            let event = make_modifier_event(Modifiers::CMD_LEFT, false, Modifiers::SHIFT_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);
            assert!(state.pressed_hotkeys.contains(&id));

            // Cmd up — now it releases
            let event = make_modifier_event(Modifiers::empty(), false, Modifiers::CMD_LEFT);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Released);
            assert!(!state.pressed_hotkeys.contains(&id));
        }

        #[test]
        fn modifier_only_hotkey_releases_on_own_modifier_release() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, None).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            let event = make_modifier_event(Modifiers::CMD_LEFT, true, Modifiers::CMD_LEFT);
            state.process_event(&event);
            assert!(state.pressed_hotkeys.contains(&id));

            let event = make_modifier_event(Modifiers::empty(), false, Modifiers::CMD_LEFT);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Released);
        }

        #[test]
        fn compound_modifier_only_hotkey_releases_on_partial_release() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD | Modifiers::SHIFT, None).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Cmd down, then Shift down — pressed once both are held
            let event = make_modifier_event(Modifiers::CMD_LEFT, true, Modifiers::CMD_LEFT);
            assert_eq!(state.process_event(&event).len(), 0);
            let event = make_modifier_event(
                Modifiers::CMD_LEFT | Modifiers::SHIFT_LEFT,
                true,
                Modifiers::SHIFT_LEFT,
            );
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Pressed);

            // Releasing either modifier breaks the match — released
            let event = make_modifier_event(Modifiers::SHIFT_LEFT, false, Modifiers::CMD_LEFT);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Released);
        }

        #[test]
        fn keyed_hotkey_not_released_by_unrelated_key_release() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            state.process_event(&event);
            assert!(state.pressed_hotkeys.contains(&id));

            // Release of a different key while Cmd+K is held — no release
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::J), false);
            assert_eq!(state.process_event(&event).len(), 0);
            assert!(state.pressed_hotkeys.contains(&id));
        }

        #[test]
        fn side_specific_hotkey_matches_correct_side() {
            let mut state = ManagerState::new();
            // Register CtrlRight+Space
            let hotkey = Hotkey::new(Modifiers::CTRL_RIGHT, Key::Space).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Left ctrl should not trigger
            let event = make_key_event(Modifiers::CTRL_LEFT, Some(Key::Space), true);
            assert_eq!(state.process_event(&event).len(), 0);

            // Right ctrl should trigger
            let event = make_key_event(Modifiers::CTRL_RIGHT, Some(Key::Space), true);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
            assert_eq!(results[0].state, HotkeyState::Pressed);
        }

        #[test]
        fn compound_hotkey_matches_either_side() {
            let mut state = ManagerState::new();
            let hotkey = Hotkey::new(Modifiers::CMD, Key::K).unwrap();
            let id = HotkeyId(0);
            state.hotkeys.insert(id, hotkey);

            // Left Cmd triggers
            let event = make_key_event(Modifiers::CMD_LEFT, Some(Key::K), true);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);

            // Release
            state.pressed_hotkeys.clear();

            // Right Cmd also triggers
            let event = make_key_event(Modifiers::CMD_RIGHT, Some(Key::K), true);
            let results = state.process_event(&event);
            assert_eq!(results.len(), 1);
        }
    }
}
