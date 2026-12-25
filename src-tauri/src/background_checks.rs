//! One timer keeps running when the window is hidden. Each network task runs
//! independently. The window handles its own launch update once it is ready.
use std::time::{Duration, SystemTime};
use tauri::{AppHandle, Emitter, Manager};

use crate::{commands, installation::Installation};

const TICK: Duration = Duration::from_secs(60);
const EVERY: Duration = Duration::from_secs(3600);
/// A tick this late means the computer slept in between.
const SLEPT: Duration = Duration::from_secs(180);

/// Whether the hourly check is due at `now`, `checked` being the last one.
/// A clock that was set back checks, and starts the hour again.
fn hour_up(checked: SystemTime, now: SystemTime) -> bool {
    now.duration_since(checked)
        .is_ok_and(|since| since >= EVERY)
        || now < checked
}

/// Whether the computer slept between the tick at `ticked` and `now`. The
/// check this asks for is an extra one: the hourly ones keep their times.
fn woke(ticked: SystemTime, now: SystemTime) -> bool {
    now.duration_since(ticked).is_ok_and(|since| since >= SLEPT)
}

fn daily_check_due(checked_at: SystemTime, now: SystemTime) -> bool {
    // Match active-installations-per-day.sql. Brisbane uses UTC+10 year-round,
    // independent of the computer's time zone or daylight-saving setting.
    let offset = chrono::FixedOffset::east_opt(10 * 60 * 60).expect("valid Brisbane offset");
    let reporting_date = |time| {
        chrono::DateTime::<chrono::Utc>::from(time)
            .with_timezone(&offset)
            .date_naive()
    };
    reporting_date(now) != reporting_date(checked_at)
}

fn run_daily(app: &AppHandle) {
    app.state::<Installation>().report_activity();
    commands::licensing::refresh_saved_key(app);
}

pub fn start(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        let mut checked = SystemTime::now();
        let mut ticked = checked;
        run_daily(&app);
        loop {
            tokio::time::sleep(TICK).await;
            let now = SystemTime::now();
            let hourly = hour_up(checked, now);
            if hourly {
                checked = now;
            }
            let daily = daily_check_due(ticked, now);
            if hourly || daily || woke(ticked, now) {
                let _ = app.emit("check-for-updates-automatically", ());
            }
            if daily {
                run_daily(&app);
            }
            ticked = now;
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checks_hourly_and_at_the_first_tick_after_a_sleep() {
        let start = SystemTime::UNIX_EPOCH + Duration::from_secs(1_800_000_000);
        let at = |seconds: u64| start + Duration::from_secs(seconds);
        // Minute by minute, nothing is due until the hour is up.
        assert!(!hour_up(start, at(3540)) && !woke(at(3480), at(3540)));
        assert!(hour_up(start, at(3600)));
        // The lid was closed for ten minutes: one more check, and the
        // hourly one still comes an hour after the last.
        assert!(woke(at(60), at(660)) && !hour_up(start, at(660)));
        assert!(!woke(at(660), at(720)));
        // A clock set back starts over instead of waiting out the difference.
        assert!(hour_up(at(7200), at(60)));
    }

    fn time(value: &str) -> SystemTime {
        chrono::DateTime::parse_from_rfc3339(value)
            .unwrap()
            .with_timezone(&chrono::Utc)
            .into()
    }

    #[test]
    fn daily_checks_follow_brisbane_midnight_not_utc_midnight() {
        let evening = time("2026-09-21T23:59:59+10:00");
        let midnight = time("2026-09-21T14:00:00Z");
        assert!(daily_check_due(evening, midnight));
        assert!(!daily_check_due(midnight, time("2026-09-22T00:00:00Z")));
        assert!(!daily_check_due(
            midnight,
            time("2026-09-22T23:59:59+10:00")
        ));
    }

    #[test]
    fn morning_wake_counts_a_new_day_even_before_24_hours_have_elapsed() {
        let monday_evening = time("2026-09-21T20:00:00+10:00");
        let tuesday_morning = time("2026-09-22T09:00:00+10:00");
        assert!(daily_check_due(monday_evening, tuesday_morning));
        assert!(!daily_check_due(
            tuesday_morning,
            time("2026-09-22T17:00:00+10:00")
        ));
        assert!(daily_check_due(
            tuesday_morning,
            time("2026-09-23T09:00:00+10:00")
        ));
    }

    #[test]
    fn a_long_sleep_checks_the_current_day_without_replaying_missed_days() {
        let before_sleep = time("2026-09-21T20:00:00+10:00");
        let wake = time("2026-09-25T09:00:00+10:00");
        assert!(daily_check_due(before_sleep, wake));
        assert!(!daily_check_due(wake, wake + Duration::from_secs(60)));
    }

    #[test]
    fn clock_corrections_only_check_again_when_the_reporting_date_changes() {
        let checked = time("2026-09-22T09:00:00+10:00");
        assert!(!daily_check_due(checked, time("2026-09-22T08:00:00+10:00")));
        let corrected = time("2026-09-21T09:00:00+10:00");
        assert!(daily_check_due(checked, corrected));
        assert!(!daily_check_due(
            corrected,
            corrected + Duration::from_secs(60)
        ));
    }
}
