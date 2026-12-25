//! Stereo HFP for capable Bluetooth headsets on macOS. Adapted from Hex
//! (MIT). A session belongs to one prepared microphone, not one dictation.
//! The real recording stream still pauses between dictations.
use std::time::{Duration, Instant};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub(crate) use macos::{can_retry, defer_preparation, mac_active, prepare, MacHeadset};

const MEDIA: u32 = u32::from_be_bytes(*b"tacl");
const CALL: u32 = u32::from_be_bytes(*b"tsco");
const IDLE: Duration = Duration::from_secs(600);
// Give a playing track a chance to finish, but never let a silent player
// or a driver reporting our own activity keep the microphone open forever.
const PLAYBACK_GRACE: Duration = Duration::from_secs(60);
const RETRY_DELAY: Duration = Duration::from_secs(120);

/// Keep a working fallback stream for a while after a failed profile
/// switch. A different headset (or a reconnected device) can try at once.
#[derive(Default)]
pub(crate) struct Retry {
    failed: Option<(u32, Instant)>,
}

impl Retry {
    fn allowed(&self, input: u32, now: Instant) -> bool {
        self.failed
            .is_none_or(|(id, at)| id != input || now.duration_since(at) >= RETRY_DELAY)
    }

    fn attempt(&mut self, input: u32, now: Instant) {
        self.failed = Some((input, now));
    }

    pub(crate) fn succeeded(&mut self) {
        self.failed = None;
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Levels {
    left: f32,
    right: f32,
    muted: Option<bool>,
}

impl Levels {
    fn close(self, other: Self) -> bool {
        (self.left - other.left).abs() <= 0.02 && (self.right - other.right).abs() <= 0.02
    }
}

pub(crate) trait Headset {
    type Hold;
    fn profile(&self) -> u32;
    fn busy(&self) -> bool;
    fn playing(&self) -> bool;
    fn switch(&self, enable: bool) -> bool;
    fn hold(&self) -> Option<Self::Hold>;
    fn healthy(&self) -> bool;
    fn levels(&self) -> Option<Levels>;
    fn restore(&self, profile: u32, levels: Levels);

    fn wait_for(&self, profile: u32, timeout: Duration) -> bool {
        let until = Instant::now() + timeout;
        while self.profile() != profile {
            if Instant::now() >= until {
                return false;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        true
    }
}

pub(crate) struct Stereo<H: Headset> {
    device: H,
    hold: Option<H::Hold>,
    media: Option<Levels>,
    stale: Option<Levels>,
    started: Instant,
    last_use: Instant,
}

impl<H: Headset> Stereo<H> {
    fn prepare(device: H) -> Option<Self> {
        // A call already using this microphone owns its profile.
        if device.busy() {
            return None;
        }
        // A previous process may have quit before releasing the profile.
        // Return to media before taking a snapshot of the user's music level.
        if device.profile() == CALL
            && (!device.switch(false) || !device.wait_for(MEDIA, Duration::from_secs(1)))
        {
            return None;
        }
        if device.profile() != MEDIA || device.busy() {
            return None;
        }
        let now = Instant::now();
        let mut session = Self {
            media: device.levels(),
            device,
            hold: None,
            stale: None,
            started: now,
            last_use: now,
        };
        // Own rollback even if Core Audio partially applied a failed write.
        let device = &session.device;
        if !device.switch(true) {
            return None;
        }
        if !device.wait_for(CALL, Duration::from_millis(1500)) {
            // Cancel the outstanding request even when the delayed transition
            // has not landed yet. Drop handles a switch already in effect.
            if device.profile() == MEDIA && !device.busy() {
                let _ = device.switch(false);
            }
            return None;
        }
        session.stale = device.levels();
        if let Some(levels) = session.media {
            device.restore(CALL, levels);
        }
        let hold = device.hold()?;
        if !session.ready() {
            return None;
        }
        // Only a successfully established session can have user changes to
        // carry back. Losing stereo later must not turn release into rollback.
        session.hold = Some(hold);
        session.started = Instant::now();
        Some(session)
    }

    pub(crate) fn ready(&self) -> bool {
        self.device.profile() == CALL && self.device.healthy()
    }

    // Bluetooth can reapply its old call volume shortly after switching. Only
    // undo that known value. Yield to any new user change, including mute.
    pub(crate) fn settle(&mut self, now: Instant) -> bool {
        // The first check may follow an entire dictation. Check once before
        // expiring the snapshot even if the watcher missed the usual window.
        if let (Some(media), Some(stale)) = (self.media, self.stale) {
            if let Some(current) = self.device.levels() {
                if current.muted != media.muted {
                    self.stale = None;
                } else if !current.close(media) {
                    if current.close(stale) {
                        self.device.restore(CALL, media);
                    } else {
                        self.stale = None;
                    }
                }
            }
        }
        if now.duration_since(self.started) > Duration::from_millis(900) {
            self.stale = None;
        }
        self.stale.is_some()
    }

    pub(crate) fn used(&mut self, now: Instant) {
        self.last_use = now;
    }

    pub(crate) fn idle(&self, now: Instant) -> bool {
        let elapsed = now.duration_since(self.last_use);
        elapsed >= IDLE + PLAYBACK_GRACE || (elapsed >= IDLE && !self.device.playing())
    }
}

impl<H: Headset> Drop for Stereo<H> {
    fn drop(&mut self) {
        let device = &self.device;
        let established = self.hold.is_some();
        drop(self.hold.take());
        if device.profile() != CALL {
            return;
        }
        // The driver may report our own hold for a few more ticks. Never
        // switch back under another app that started recording in the meantime.
        for _ in 0..15 {
            if !device.busy() {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if device.busy() || device.profile() != CALL {
            return;
        }
        let before = device.levels();
        if device.switch(false) && device.wait_for(MEDIA, Duration::from_secs(1)) {
            // Carry manual changes back when macOS reloads the old media
            // level. A different, newly selected level takes precedence.
            if !established {
                if let Some(media) = self.media {
                    device.restore(MEDIA, media);
                }
            } else if let (Some(levels), Some(current), Some(media)) =
                (before, device.levels(), self.media)
            {
                let cached = self
                    .stale
                    .is_some_and(|stale| levels.close(stale) && levels.muted == stale.muted);
                if !cached
                    && current.close(media)
                    && current.muted == media.muted
                    && levels != media
                {
                    device.restore(MEDIA, levels);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    const MUSIC: Levels = Levels {
        left: 0.3,
        right: 0.5,
        muted: Some(false),
    };
    const CACHED: Levels = Levels {
        left: 0.04,
        right: 0.04,
        muted: Some(false),
    };

    struct Fake {
        profile: Cell<u32>,
        busy: Cell<bool>,
        playing: Cell<bool>,
        held: Cell<bool>,
        levels: Cell<Levels>,
        failed_write: bool,
        delayed: bool,
        failed_hold: bool,
        healthy: Cell<bool>,
        switches: Cell<u32>,
    }

    impl Default for Fake {
        fn default() -> Self {
            Self {
                profile: Cell::new(MEDIA),
                busy: Cell::new(false),
                playing: Cell::new(false),
                held: Cell::new(false),
                levels: Cell::new(MUSIC),
                failed_write: false,
                delayed: false,
                failed_hold: false,
                healthy: Cell::new(true),
                switches: Cell::new(0),
            }
        }
    }

    struct Hold<'a>(&'a Cell<bool>);
    impl Drop for Hold<'_> {
        fn drop(&mut self) {
            self.0.set(false);
        }
    }

    impl<'a> Headset for &'a Fake {
        type Hold = Hold<'a>;
        fn profile(&self) -> u32 {
            self.profile.get()
        }
        fn busy(&self) -> bool {
            self.busy.get()
        }
        fn playing(&self) -> bool {
            self.playing.get()
        }
        fn switch(&self, enable: bool) -> bool {
            assert!(!self.held.get());
            self.switches.set(self.switches.get() + 1);
            if enable && self.delayed {
                return true;
            }
            self.profile.set(if enable { CALL } else { MEDIA });
            self.levels.set(if enable { CACHED } else { MUSIC });
            !(enable && self.failed_write)
        }
        fn hold(&self) -> Option<Self::Hold> {
            if self.failed_hold {
                return None;
            }
            self.held.set(true);
            Some(Hold(&self.held))
        }
        fn healthy(&self) -> bool {
            self.healthy.get() && self.held.get()
        }
        fn levels(&self) -> Option<Levels> {
            Some(self.levels.get())
        }
        fn restore(&self, profile: u32, levels: Levels) {
            assert_eq!(self.profile.get(), profile);
            self.levels.set(levels);
        }
        fn wait_for(&self, profile: u32, _: Duration) -> bool {
            self.profile.get() == profile
        }
    }

    #[test]
    fn a_failed_switch_only_delays_retries_for_that_input() {
        let mut retry = Retry::default();
        let now = Instant::now();
        assert!(retry.allowed(1, now));
        retry.attempt(1, now);
        assert!(!retry.allowed(1, now + Duration::from_secs(5)));
        assert!(retry.allowed(2, now));
        assert!(retry.allowed(1, now + RETRY_DELAY));
        retry.succeeded();
        assert!(retry.allowed(1, now));
    }

    #[test]
    fn a_dictation_can_outlast_the_volume_settle_window() {
        for check_before_release in [false, true] {
            let fake = Fake::default();
            let mut session = Stereo::prepare(&fake).unwrap();
            fake.levels.set(CACHED);
            let end = Instant::now() + Duration::from_secs(3);
            session.used(end);
            if check_before_release {
                assert!(!session.settle(end));
                assert_eq!(fake.levels.get(), MUSIC);
            }
            drop(session);
            assert_eq!(fake.levels.get(), MUSIC);
        }
    }

    #[test]
    fn leaves_unknown_profiles_and_existing_calls_alone() {
        let fake = Fake::default();
        for profile in [0, CALL, MEDIA] {
            fake.profile.set(profile);
            fake.busy.set(profile != 0);
            assert!(Stereo::prepare(&fake).is_none());
            assert_eq!(fake.switches.get(), 0);
        }
    }

    #[test]
    fn recovers_an_unowned_call_profile_and_cancels_a_late_switch() {
        let fake = Fake::default();
        fake.profile.set(CALL);
        let session = Stereo::prepare(&fake).unwrap();
        assert_eq!(fake.switches.get(), 2);
        drop(session);
        assert_eq!(fake.profile.get(), MEDIA);

        let delayed = Fake {
            delayed: true,
            ..Fake::default()
        };
        assert!(Stereo::prepare(&delayed).is_none());
        assert_eq!(delayed.switches.get(), 2);
        assert!(!delayed.held.get());
    }

    #[test]
    fn rollback_on_partial_write_failed_hold_or_degraded_audio() {
        for fake in [
            Fake {
                failed_write: true,
                ..Fake::default()
            },
            Fake {
                failed_hold: true,
                ..Fake::default()
            },
            Fake {
                healthy: Cell::new(false),
                ..Fake::default()
            },
        ] {
            assert!(Stereo::prepare(&fake).is_none());
            assert!(!fake.held.get());
            assert_eq!(fake.profile.get(), MEDIA);
            assert_eq!(fake.levels.get(), MUSIC);
        }
    }

    #[test]
    fn repeated_dictations_share_the_hold_and_music_defers_idle_release() {
        let fake = Fake::default();
        let mut session = Stereo::prepare(&fake).unwrap();
        let now = Instant::now();
        assert!(session.ready());
        session.used(now);
        session.used(now + IDLE);
        assert!(!session.idle(now + IDLE));
        fake.playing.set(true);
        assert!(!session.idle(now + IDLE * 2));
        assert!(session.idle(now + IDLE * 2 + PLAYBACK_GRACE));
        fake.playing.set(false);
        assert!(session.idle(now + IDLE * 2));
        assert_eq!(fake.switches.get(), 1);
        drop(session);
        assert!(!fake.held.get());
        assert_eq!(fake.profile.get(), MEDIA);
    }

    #[test]
    fn restores_balance_rejects_cached_volume_and_keeps_manual_mute() {
        let fake = Fake::default();
        let mut session = Stereo::prepare(&fake).unwrap();
        assert_eq!(fake.levels.get(), MUSIC);
        fake.levels.set(CACHED);
        assert!(session.settle(Instant::now()));
        assert_eq!(fake.levels.get(), MUSIC);
        let muted = Levels {
            muted: Some(true),
            ..MUSIC
        };
        fake.levels.set(muted);
        assert!(!session.settle(Instant::now()));
        drop(session);
        assert_eq!(fake.levels.get(), muted);
    }

    #[test]
    fn a_later_rate_drop_does_not_undo_a_manual_mute() {
        let fake = Fake::default();
        let session = Stereo::prepare(&fake).unwrap();
        let muted = Levels {
            muted: Some(true),
            ..MUSIC
        };
        fake.levels.set(muted);
        fake.healthy.set(false);
        assert!(!session.ready());
        drop(session);
        assert_eq!(fake.profile.get(), MEDIA);
        assert_eq!(fake.levels.get(), muted);
    }

    #[test]
    fn a_disconnect_or_new_call_does_not_trigger_a_profile_write() {
        for profile in [0, CALL] {
            let fake = Fake::default();
            let session = Stereo::prepare(&fake).unwrap();
            fake.profile.set(profile);
            fake.busy.set(true);
            drop(session);
            assert!(!fake.held.get());
            assert_eq!(fake.switches.get(), 1);
        }
    }
}
