//! Local stores used by paired devices.
#![allow(async_fn_in_trait)]

use super::merge::Kind;
use serde_json::Value;

/// One item as it is sent, with the version it was read at.
pub struct Outgoing {
    pub id: String,
    pub version: String,
    pub payload: Value,
}

/// What became of items taken from a peer.
#[derive(Default)]
pub struct Applied {
    /// Each stored item's id and the version it now has here.
    pub stored: Vec<(String, String)>,
    /// Ids that lost a name to another item and were removed here. Sync
    /// deletes them from peers too.
    pub losers: Vec<String>,
}

/// This device's items of every kind.
pub trait LocalData {
    type Error;
    /// Dictations removed only by a device's local retention policy.
    async fn expired_dictations(&self) -> Result<Vec<String>, Self::Error> {
        Ok(Vec::new())
    }
    /// A number that stays the same until an item of `kind` changes other
    /// than through `apply`. `None` when the device cannot tell, and the
    /// ledger reads every version again.
    async fn mark(&self, _kind: Kind) -> Result<Option<i64>, Self::Error> {
        Ok(None)
    }
    /// Every item as (id, version), in the order to send them.
    async fn versions(&self, kind: Kind) -> Result<Vec<(String, String)>, Self::Error>;
    /// The listed items as they are sent. Ones that no longer exist are left
    /// out.
    async fn payloads(&self, kind: Kind, ids: &[String]) -> Result<Vec<Outgoing>, Self::Error>;
    /// Stores other devices' items and removes the ones they deleted.
    async fn apply(
        &self,
        kind: Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> Result<Applied, Self::Error>;
}
