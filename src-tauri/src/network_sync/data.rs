//! The synced items network sync reads and writes: the app's stores, or in
//! tests a list in memory.

use std::future::Future;

use serde_json::Value;
use tauri::AppHandle;

use super::local::AppData;
use talkmate_core::sync::engine::{Applied, LocalData, Outgoing};
use talkmate_core::sync::merge::Kind;

/// `talkmate_core`'s [`LocalData`], with futures that can move between
/// threads, as the server's do.
pub trait Data: Clone + Send + Sync + 'static {
    fn versions(
        &self,
        kind: Kind,
    ) -> impl Future<Output = anyhow::Result<Vec<(String, String)>>> + Send;
    fn payloads(
        &self,
        kind: Kind,
        ids: &[String],
    ) -> impl Future<Output = anyhow::Result<Vec<Outgoing>>> + Send;
    fn apply(
        &self,
        kind: Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> impl Future<Output = anyhow::Result<Applied>> + Send;
}

/// A [`Data`] as `talkmate_core` takes it.
pub struct Local<'a, D>(pub &'a D);

impl<D: Data> LocalData for Local<'_, D> {
    type Error = anyhow::Error;

    async fn versions(&self, kind: Kind) -> anyhow::Result<Vec<(String, String)>> {
        self.0.versions(kind).await
    }

    async fn payloads(&self, kind: Kind, ids: &[String]) -> anyhow::Result<Vec<Outgoing>> {
        self.0.payloads(kind, ids).await
    }

    async fn apply(
        &self,
        kind: Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> anyhow::Result<Applied> {
        self.0.apply(kind, incoming, removed).await
    }
}

/// The app's stores.
impl Data for AppHandle {
    async fn versions(&self, kind: Kind) -> anyhow::Result<Vec<(String, String)>> {
        AppData(self).versions(kind).await
    }

    async fn payloads(&self, kind: Kind, ids: &[String]) -> anyhow::Result<Vec<Outgoing>> {
        AppData(self).payloads(kind, ids).await
    }

    async fn apply(
        &self,
        kind: Kind,
        incoming: Vec<(String, Value)>,
        removed: &[String],
    ) -> anyhow::Result<Applied> {
        AppData(self).apply(kind, incoming, removed).await
    }
}

#[cfg(test)]
pub mod memory {
    //! Items kept in memory, as a device's stores in the tests.

    use std::collections::{BTreeMap, HashMap};
    use std::sync::{Arc, Mutex};

    use super::*;

    #[derive(Clone, Default)]
    pub struct Memory(Arc<Mutex<HashMap<Kind, BTreeMap<String, Value>>>>);

    impl Memory {
        pub fn set(&self, kind: Kind, id: &str, text: &str) {
            self.0
                .lock()
                .unwrap()
                .entry(kind)
                .or_default()
                .insert(id.into(), serde_json::json!({ "text": text }));
        }

        pub fn delete(&self, kind: Kind, id: &str) {
            self.0.lock().unwrap().entry(kind).or_default().remove(id);
        }

        /// The items of one kind as "id=text".
        pub fn all(&self, kind: Kind) -> Vec<String> {
            self.0
                .lock()
                .unwrap()
                .get(&kind)
                .into_iter()
                .flatten()
                .map(|(id, payload)| format!("{id}={}", payload["text"].as_str().unwrap_or("")))
                .collect()
        }
    }

    impl Data for Memory {
        fn versions(
            &self,
            kind: Kind,
        ) -> impl Future<Output = anyhow::Result<Vec<(String, String)>>> + Send {
            let items = self
                .0
                .lock()
                .unwrap()
                .get(&kind)
                .cloned()
                .unwrap_or_default();
            async move {
                Ok(items
                    .into_iter()
                    .map(|(id, payload)| (id, payload.to_string()))
                    .collect())
            }
        }

        fn payloads(
            &self,
            kind: Kind,
            ids: &[String],
        ) -> impl Future<Output = anyhow::Result<Vec<Outgoing>>> + Send {
            let items = self
                .0
                .lock()
                .unwrap()
                .get(&kind)
                .cloned()
                .unwrap_or_default();
            let found: Vec<Outgoing> = ids
                .iter()
                .filter_map(|id| {
                    let payload = items.get(id)?.clone();
                    Some(Outgoing {
                        id: id.clone(),
                        version: payload.to_string(),
                        payload,
                    })
                })
                .collect();
            async move { Ok(found) }
        }

        fn apply(
            &self,
            kind: Kind,
            incoming: Vec<(String, Value)>,
            removed: &[String],
        ) -> impl Future<Output = anyhow::Result<Applied>> + Send {
            let mut all = self.0.lock().unwrap();
            let items = all.entry(kind).or_default();
            items.retain(|id, _| !removed.contains(id));
            let mut stored = Vec::new();
            for (id, payload) in incoming {
                stored.push((id.clone(), payload.to_string()));
                items.insert(id, payload);
            }
            async move {
                Ok(Applied {
                    stored,
                    losers: Vec::new(),
                })
            }
        }
    }
}
