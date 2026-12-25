use std::time::Duration;

use anyhow::{bail, Result};

pub(crate) fn check(is_cancelled: &impl Fn() -> bool) -> Result<()> {
    if is_cancelled() {
        bail!("Dictation cancelled during recognition");
    }
    Ok(())
}

/// A superseded dictation must not wait behind another dictation's decode.
pub(crate) fn lock<'a, T>(
    mutex: &'a std::sync::Mutex<T>,
    is_cancelled: &impl Fn() -> bool,
) -> Result<std::sync::MutexGuard<'a, T>> {
    loop {
        check(is_cancelled)?;
        match mutex.try_lock() {
            Ok(guard) => return Ok(guard),
            Err(std::sync::TryLockError::Poisoned(error)) => return Ok(error.into_inner()),
            Err(std::sync::TryLockError::WouldBlock) => {
                std::thread::sleep(Duration::from_millis(25));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Mutex,
    };

    #[test]
    fn cancelled_waiter_leaves_the_active_model_call_alone() {
        let model = Mutex::new(());
        let active = model.lock().unwrap();
        let cancelled = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let (started, waiting) = mpsc::channel();
            let (finished, result) = mpsc::channel();
            let model = &model;
            let cancelled = &cancelled;
            scope.spawn(move || {
                let outcome = lock(&model, &|| {
                    let is_cancelled = cancelled.load(Ordering::Acquire);
                    if !is_cancelled {
                        let _ = started.send(());
                    }
                    is_cancelled
                });
                finished.send(outcome.is_err()).unwrap();
            });
            // The first check must return false while the model remains locked;
            // only a subsequent poll can notice cancellation and finish.
            let started = waiting.recv_timeout(Duration::from_secs(1));
            cancelled.store(true, Ordering::Release);
            let result = result.recv_timeout(Duration::from_secs(1));
            assert!(model.try_lock().is_err());
            drop(active);
            assert!(started.is_ok());
            assert!(result.unwrap());
        });
        assert!(lock(&model, &|| false).is_ok());
    }
}
