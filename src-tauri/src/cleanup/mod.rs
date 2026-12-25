//! AI Text Cleanup on the desktop: when a dictation is cleaned, and the
//! English check. The cleanup rules themselves are shared with iOS and live
//! in `talkmate_core::cleanup`; ServeMate runs the model
//! (`talkmate_server.rs`).

pub mod cancellation;
pub mod decision;
pub mod language;
pub mod service;

pub use talkmate_core::cleanup::{context, masker, policy, prompt};

pub use cancellation::CleanupCancellation;
pub use context::{ContextualCleanup, CursorCleanupContext};
pub use decision::{CleanupDecision, CleanupResult};
pub use policy::CleanupOutputPolicy;
pub use service::{CleanupProvider, NoCleanup, TextCleanupService, TextMode};
pub use talkmate_core::styling::Styling;
pub use talkmate_core::{CleanupModel, CleanupStyle};
