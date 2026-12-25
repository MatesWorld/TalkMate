//! Sync's rules, shared by every platform so two devices merging the same
//! data always agree. Storage, the network and timers stay with each app.
//!
//! - `merge` decides what to send, what to take, and which duplicate survives.
//! - `payloads` is each item as it is sent.
//! - `engine` describes how to read and apply changes locally.
//! - `peer` is sync between paired devices, with no server in the middle.

pub mod engine;
pub mod merge;
pub mod payloads;
pub mod peer;
