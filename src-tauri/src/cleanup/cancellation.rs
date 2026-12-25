use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};
use std::time::Instant;

#[derive(Debug)]
pub struct CleanupDeadlineExceeded;

impl std::fmt::Display for CleanupDeadlineExceeded {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("cleanup request expired")
    }
}

impl std::error::Error for CleanupDeadlineExceeded {}

/// One request's lifetime, shared with the worker even after its caller stops waiting.
#[derive(Clone, Default)]
pub struct CleanupCancellation {
    cancelled: Arc<AtomicBool>,
    deadline: Option<Instant>,
}

impl CleanupCancellation {
    pub fn until(deadline: Instant) -> Self {
        Self {
            deadline: Some(deadline),
            ..Self::default()
        }
    }

    pub fn check(&self) -> anyhow::Result<()> {
        if self
            .deadline
            .is_some_and(|deadline| Instant::now() >= deadline)
        {
            return Err(CleanupDeadlineExceeded.into());
        }
        if self.cancelled.load(Ordering::Acquire) {
            anyhow::bail!("cleanup request cancelled");
        }
        Ok(())
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }

    pub fn cancel_on_drop(&self) -> CancelOnDrop {
        CancelOnDrop(self.clone())
    }
}

pub struct CancelOnDrop(CleanupCancellation);

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.cancel();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn abandoning_one_request_does_not_cancel_the_next() {
        let abandoned = CleanupCancellation::default();
        let worker = abandoned.clone();
        let next = CleanupCancellation::default();
        drop(abandoned.cancel_on_drop());
        assert!(worker.check().is_err());
        assert!(next.check().is_ok());
    }

    #[test]
    fn expired_request_cannot_begin_work() {
        assert!(CleanupCancellation::until(Instant::now())
            .check()
            .unwrap_err()
            .is::<CleanupDeadlineExceeded>());
    }
}
