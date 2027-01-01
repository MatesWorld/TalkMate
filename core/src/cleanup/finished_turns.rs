//! The model turns of a dictation finished while the user still speaks (see
//! [`super::clean_ahead`]), for [`super::clean_after_ahead`] to use at release.
//!
//! A reply is used only for the exact prompt it was given for. The prompt
//! holds the piece as spoken, the piece before it, spoken and cleaned, and
//! the cursor's text, so a word corrected since, or a setting changed, asks
//! for a new reply: nothing stale can reach the text.

use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::Duration;

use super::{Completion, ModelTurn};
use crate::CleanupModel;

/// How often a wait for a turn still being written checks whether to go on.
const CHECK_INTERVAL: Duration = Duration::from_millis(10);

/// Shared by the pass that cleans ahead and the one at release.
#[derive(Debug, Default)]
pub struct FinishedTurns {
    turns: Mutex<Turns>,
    ended: Condvar,
}

#[derive(Debug, Default)]
struct Turns {
    finished: Vec<(CleanupModel, String, Completion)>,
    /// The turn being written ahead.
    running: Option<(CleanupModel, String)>,
    closed: bool,
}

impl FinishedTurns {
    /// Writes `turn` ahead with `complete` and keeps the reply, unless it is
    /// kept already. A failed turn is not kept and closes the pass ahead: a
    /// model that fails or is too slow is not asked over and over.
    pub fn write_ahead<E>(
        &self,
        model: CleanupModel,
        turn: ModelTurn<'_>,
        complete: impl FnOnce(ModelTurn<'_>) -> Result<Completion, E>,
    ) -> Result<Completion, E> {
        /// Lets release go on, also when the turn panics.
        struct Ends<'a>(&'a FinishedTurns, bool);
        impl Drop for Ends<'_> {
            fn drop(&mut self) {
                let mut turns = self.0.lock();
                turns.running = None;
                turns.closed |= !self.1;
                self.0.ended.notify_all();
            }
        }
        let prompt = turn.prompt.to_string();
        {
            let mut turns = self.lock();
            if let Some(reply) = turns.reply(model, &prompt) {
                return Ok(reply);
            }
            turns.running = Some((model, prompt.clone()));
        }
        let mut ends = Ends(self, false);
        let reply = complete(turn)?;
        self.lock().finished.push((model, prompt, reply.clone()));
        ends.1 = true;
        Ok(reply)
    }

    /// The reply to `prompt` at release, when one was written ahead, waiting
    /// for one still being written unless `check` fails. Any other prompt
    /// closes the pass ahead, so that a turn nothing needs does not hold up
    /// the one release does.
    pub fn take<E>(
        &self,
        model: CleanupModel,
        prompt: &str,
        check: impl Fn() -> Result<(), E>,
    ) -> Result<Option<Completion>, E> {
        let mut turns = self.lock();
        loop {
            if let Some(reply) = turns.reply(model, prompt) {
                return Ok(Some(reply));
            }
            let is_running = turns
                .running
                .as_ref()
                .is_some_and(|running| running.0 == model && running.1 == prompt);
            if !is_running {
                turns.closed = true;
                return Ok(None);
            }
            check()?;
            turns = self
                .ended
                .wait_timeout(turns, CHECK_INTERVAL)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
    }

    /// Whether a turn was written ahead, or is being written.
    pub fn has_begun(&self) -> bool {
        let turns = self.lock();
        turns.running.is_some() || !turns.finished.is_empty()
    }

    /// Whether the pass ahead must stop, and write no more.
    pub fn is_closed(&self) -> bool {
        self.lock().closed
    }

    fn lock(&self) -> MutexGuard<'_, Turns> {
        self.turns.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl Turns {
    fn reply(&self, model: CleanupModel, prompt: &str) -> Option<Completion> {
        self.finished
            .iter()
            .find(|turn| turn.0 == model && turn.1 == prompt)
            .map(|turn| turn.2.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cleanup::ResumeWatch;

    const MODEL: CleanupModel = CleanupModel::MiniDictate01;

    fn turn(prompt: &str) -> ModelTurn<'_> {
        ModelTurn {
            prompt,
            draft_source: "",
            reply_source: "",
            stop: ResumeWatch::never(),
        }
    }

    fn reply(text: &str) -> Completion {
        Completion::Finished(text.into())
    }

    fn take(turns: &FinishedTurns, model: CleanupModel, prompt: &str) -> Option<Completion> {
        turns.take(model, prompt, || Ok::<_, ()>(())).unwrap()
    }

    #[test]
    fn a_reply_serves_only_its_own_prompt_and_model() {
        let turns = FinishedTurns::default();
        turns
            .write_ahead(MODEL, turn("one"), |_| Ok::<_, ()>(reply("One.")))
            .unwrap();
        // Kept already: the model is not asked again.
        let again = turns.write_ahead(MODEL, turn("one"), |_| Err("asked"));
        assert_eq!(again, Ok(reply("One.")));
        assert_eq!(take(&turns, MODEL, "one"), Some(reply("One.")));
        assert!(turns.has_begun() && !turns.is_closed());
        // The two read the same prompt, and answer it differently.
        assert_eq!(take(&turns, CleanupModel::S1Mini, "one"), None);
        assert!(turns.is_closed());
    }

    #[test]
    fn a_failed_turn_is_left_to_release() {
        let turns = FinishedTurns::default();
        assert!(turns.write_ahead(MODEL, turn("one"), |_| Err(())).is_err());
        assert!(turns.is_closed() && !turns.has_begun());
        assert_eq!(take(&turns, MODEL, "one"), None);
    }

    #[test]
    fn release_waits_for_its_own_turn_and_stops_any_other() {
        let turns = FinishedTurns::default();
        std::thread::scope(|scope| {
            let (began, begun) = std::sync::mpsc::channel();
            let shared = &turns;
            scope.spawn(move || {
                shared.write_ahead(MODEL, turn("one"), |_| {
                    began.send(()).unwrap();
                    std::thread::sleep(Duration::from_millis(100));
                    Ok::<_, ()>(reply("One."))
                })
            });
            begun.recv().unwrap();
            // Its time is up, or it was cancelled: it stops waiting.
            assert_eq!(turns.take(MODEL, "one", || Err("up")), Err("up"));
            assert_eq!(take(&turns, MODEL, "one"), Some(reply("One.")));
        });
        std::thread::scope(|scope| {
            let (began, begun) = std::sync::mpsc::channel();
            let shared = &turns;
            let stale = scope.spawn(move || {
                shared.write_ahead(MODEL, turn("stale"), |_| {
                    began.send(()).unwrap();
                    while !shared.is_closed() {
                        std::thread::yield_now();
                    }
                    Err("stopped")
                })
            });
            begun.recv().unwrap();
            assert_eq!(take(&turns, MODEL, "corrected"), None);
            assert_eq!(stale.join().unwrap(), Err("stopped"));
        });
    }
}
