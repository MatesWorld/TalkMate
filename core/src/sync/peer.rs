//! Sync between the user's paired devices, with no server in the middle.
//!
//! Each device keeps a [`Ledger`]: for every item it has seen, the version
//! stored here, a [`Stamp`] saying when and on which device the item last
//! changed, and a local change number. A deleted item stays as a tombstone,
//! so a delete travels like an edit. Two devices exchange what changed since
//! each last read the other, and the newer stamp wins on both. Any order of
//! exchanges, repeated, interrupted or passed on through a third device,
//! ends with the same items everywhere.
//!
//! One device asks ([`sync`]) and the other answers ([`Ledger::answer`]). One
//! exchange carries both directions, so a device that cannot be reached, such
//! as a phone, still gets the other's changes. The network, storage and the
//! clock stay with each app: the app passes the time in.

#![allow(async_fn_in_trait)]

use std::collections::{BTreeMap, HashMap};
use std::ops::DerefMut;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;

use super::engine::LocalData;
use super::merge::Kind;

/// A list that reads as empty while the ledger holds this many of its items
/// is taken as lost, not as deleted by the user.
const LOST_AT: usize = 2;
/// Most changes in one page of an exchange.
pub const MAX_PAGE_CHANGES: usize = 200;
/// Room for one page's payloads, as JSON. A page holds at least one change.
pub const MAX_PAGE_BYTES: usize = 2_000_000;
/// Largest single item sent, as JSON. A larger one stays on its device.
pub const MAX_ITEM_BYTES: usize = 8_000_000;
/// Most requests in one sync. A sync that needs more stops, and the next
/// one carries on from where it stopped.
const MAX_ROUNDS: usize = 1_000;

/// When and where an item last changed. The later stamp wins; the device id
/// breaks a tie, so every device picks the same winner.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct Stamp {
    /// Milliseconds since 1970, and never behind a stamp the device has
    /// seen. 0 for an item that was already on the device when it started
    /// its ledger: any change made since wins over it.
    pub time: i64,
    /// The device that made the change.
    pub device: String,
}

/// One item as it travels between two devices. A deleted item has no
/// payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Change {
    pub kind: Kind,
    pub id: String,
    pub stamp: Stamp,
    #[serde(default)]
    pub deleted: bool,
    #[serde(default)]
    pub payload: Option<Value>,
}

/// What the asking device sends.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Request {
    /// Ask what the other device accepts before sending any items.
    #[serde(default)]
    pub offer: bool,
    /// The kinds the asking device shares.
    #[serde(deserialize_with = "known")]
    pub kinds: Vec<Kind>,
    /// Names the asking device's ledger. A new ledger starts its change
    /// numbers again, so a new epoch means reading it from the start.
    pub epoch: String,
    /// How far the asking device has read the answering one's changes.
    pub since: u64,
    /// The answering device's epoch that `since` counts in.
    #[serde(default)]
    pub since_epoch: String,
    /// The asking device's changes after change number `after`, up to `upto`.
    pub after: u64,
    pub upto: u64,
    #[serde(deserialize_with = "known")]
    pub changes: Vec<Change>,
    /// True when the asking device has more changes to send after `upto`.
    #[serde(default)]
    pub more: bool,
}

/// What the answering device sends back.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Answer {
    /// The kinds both devices share: only those travel.
    #[serde(deserialize_with = "known")]
    pub kinds: Vec<Kind>,
    /// Names the answering device's ledger.
    pub epoch: String,
    /// The answering device's changes after the request's `since`.
    #[serde(deserialize_with = "known")]
    pub changes: Vec<Change>,
    /// The change number to send back as `since`.
    pub upto: u64,
    /// True when there is more to read: ask again straight away.
    pub more: bool,
    /// How far the answering device has now read the asking one's changes.
    pub read: u64,
}

/// Reads a list item by item, leaving out what this version cannot read,
/// such as a kind a newer TalkMate added.
fn known<'de, D, T>(deserializer: D) -> Result<Vec<T>, D::Error>
where
    D: Deserializer<'de>,
    T: DeserializeOwned,
{
    Ok(Vec::<Value>::deserialize(deserializer)?
        .into_iter()
        .filter_map(|value| serde_json::from_value(value).ok())
        .collect())
}

/// What the ledger knows of one item.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Entry {
    kind: Kind,
    id: String,
    /// The item's version on this device; `None` once it is deleted.
    version: Option<String>,
    stamp: Stamp,
    /// This device's change number for it. Higher is more recent.
    seq: u64,
}

/// How far this device has read another one's changes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Cursor {
    at: u64,
    /// The kinds covered by the latest exchange.
    kinds: Vec<Kind>,
    /// Keep the app's place in History and Notes while the keyboard syncs
    /// other lists. Older ledgers have just the latest exchange.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    paused: BTreeMap<Kind, u64>,
    /// The ledger the numbers count in.
    epoch: String,
}

impl Cursor {
    /// Where to read from to cover `kinds` in `epoch`.
    fn from(&self, kinds: &[Kind], epoch: &str) -> u64 {
        if self.epoch != epoch {
            return 0;
        }
        kinds
            .iter()
            .map(|kind| {
                if self.kinds.contains(kind) {
                    self.at
                } else {
                    self.paused.get(kind).copied().unwrap_or(0)
                }
            })
            .min()
            .unwrap_or(self.at)
    }

    fn advance(&mut self, kinds: Vec<Kind>, epoch: String, at: u64) {
        if self.epoch == epoch {
            for &kind in &self.kinds {
                self.paused.insert(kind, self.at);
            }
            self.paused.retain(|kind, _| !kinds.contains(kind));
        } else {
            self.paused.clear();
        }
        self.at = at;
        self.epoch = epoch;
        self.kinds = kinds;
    }
}

/// This device's dealings with one paired device.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct Peer {
    /// How far this device has read the paired one's changes.
    read: Cursor,
    /// How far the paired device said it has read this one's changes.
    sent: u64,
}

/// One device's record of every synced item, and of its paired devices.
/// Each app keeps it as JSON (`serde`), next to its data.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ledger {
    /// This device's id, in its stamps.
    device: String,
    /// Names this ledger, so a paired device can tell it was started anew.
    epoch: String,
    /// The latest stamp time made or seen here.
    clock: i64,
    /// The latest change number.
    seq: u64,
    /// By `kind:id`.
    entries: BTreeMap<String, Entry>,
    /// The kinds the ledger follows. A kind's first look records what is
    /// already here without making it a change.
    tracked: Vec<Kind>,
    peers: BTreeMap<String, Peer>,
    /// [`LocalData::mark`] of each kind the entries match. Only this run's:
    /// a ledger just read looks at every item first.
    #[serde(skip)]
    marks: BTreeMap<Kind, i64>,
    /// Whether something changed since the app last saved it.
    #[serde(skip)]
    changed: bool,
    /// Whether only [`Peer`] positions moved since then.
    #[serde(skip)]
    moved: bool,
}

/// One page of changes to send.
struct Page {
    changes: Vec<Change>,
    upto: u64,
    more: bool,
}

fn key(kind: Kind, id: &str) -> String {
    format!("{}:{id}", kind.as_str())
}

/// The kinds in both lists, in sending order.
fn both(mine: &[Kind], theirs: &[Kind]) -> Vec<Kind> {
    Kind::PEER
        .into_iter()
        .filter(|kind| mine.contains(kind) && theirs.contains(kind))
        .collect()
}

impl Ledger {
    /// A new ledger for the device `device`. `epoch` is any value no earlier
    /// ledger of the device had: a random id.
    pub fn new(device: impl Into<String>, epoch: impl Into<String>) -> Self {
        Self {
            device: device.into(),
            epoch: epoch.into(),
            clock: 0,
            seq: 0,
            entries: BTreeMap::new(),
            tracked: Vec::new(),
            peers: BTreeMap::new(),
            marks: BTreeMap::new(),
            changed: true,
            moved: false,
        }
    }

    pub fn device(&self) -> &str {
        &self.device
    }

    /// Whether the ledger changed since [`Ledger::saved`] was last called.
    pub fn changed(&self) -> bool {
        self.changed || self.moved
    }

    /// Whether the ledger must be saved before a paired device hears from
    /// this one. False when all that changed is how far the two have read
    /// each other: a saved ledger that is behind on that only exchanges some
    /// changes again, and a stamp already here changes nothing. An app that
    /// reports `expired_dictations` must save on [`Ledger::changed`] instead,
    /// or reading them again would bring them back.
    pub fn must_save(&self) -> bool {
        self.changed
    }

    /// Marks the ledger as saved.
    pub fn saved(&mut self) {
        self.changed = false;
        self.moved = false;
    }

    /// Forgets a paired device that was removed. Pairing it again starts
    /// both directions from the start.
    pub fn forget_peer(&mut self, peer: &str) {
        if self.peers.remove(peer).is_some() {
            self.changed = true;
        }
    }

    /// A stamp for a change made here now. Never behind one seen before, so
    /// a change made after taking another device's wins over it even when
    /// this device's clock is behind.
    fn stamp(&mut self, now: i64) -> Stamp {
        self.clock = now.max(self.clock.saturating_add(1));
        Stamp {
            time: self.clock,
            device: self.device.clone(),
        }
    }

    fn put(&mut self, kind: Kind, id: String, version: Option<String>, stamp: Stamp) {
        self.seq += 1;
        let entry = Entry {
            kind,
            id,
            version,
            stamp,
            seq: self.seq,
        };
        self.entries.insert(key(kind, &entry.id), entry);
        self.changed = true;
    }

    /// Records what changed on this device since the last look: a new or
    /// edited item gets a new stamp, and one that is gone a tombstone.
    pub async fn refresh<L: LocalData>(&mut self, local: &L, now: i64) -> Result<(), L::Error> {
        self.refresh_kinds(local, now, &Kind::PEER).await
    }

    // A keyboard exchange skips History and Notes. Leave their local
    // expiry and deletion records untouched.
    async fn refresh_kinds<L: LocalData>(
        &mut self,
        local: &L,
        now: i64,
        kinds: &[Kind],
    ) -> Result<(), L::Error> {
        for &kind in kinds {
            // Taken before the look, so a change made during it shows next time.
            let mark = local.mark(kind).await?;
            if mark.is_some() && self.marks.get(&kind) == mark.as_ref() {
                continue;
            }
            self.marks.remove(&kind);
            let here = local.versions(kind).await?;
            if kind == Kind::Dictation {
                // Read after the live list so a concurrent prune can never
                // turn a local expiry into a delete on another device.
                for id in local.expired_dictations().await? {
                    // Saving also acknowledges pending expiry ids on the phone.
                    self.changed = true;
                    let slot = key(kind, &id);
                    if self
                        .entries
                        .get(&slot)
                        .is_some_and(|entry| entry.version.is_some())
                        && !here.iter().any(|(live, _)| live == &id)
                    {
                        self.entries.remove(&slot);
                    }
                }
            }
            if !self.tracked.contains(&kind) {
                // A kind's first look: what is here was here before the
                // ledger, so any change another device made wins over it.
                for (id, version) in here {
                    let stamp = Stamp {
                        time: 0,
                        device: self.device.clone(),
                    };
                    self.put(kind, id, Some(version), stamp);
                }
                self.tracked.push(kind);
                self.changed = true;
                self.marks.extend(mark.map(|mark| (kind, mark)));
                continue;
            }
            let live: Vec<String> = self
                .entries
                .values()
                .filter(|entry| entry.kind == kind && entry.version.is_some())
                .map(|entry| entry.id.clone())
                .collect();
            if here.is_empty()
                && live.len() >= LOST_AT
                && !matches!(kind, Kind::Dictation | Kind::Clipboard)
                && kind.screenshot_owner().is_none()
            {
                self.lose(kind);
                continue;
            }
            let present: HashMap<&str, &str> = here
                .iter()
                .map(|(id, version)| (id.as_str(), version.as_str()))
                .collect();
            for (id, version) in &here {
                let known = self.entries.get(&key(kind, id));
                if known.and_then(|entry| entry.version.as_deref()) != Some(version.as_str()) {
                    let stamp = self.stamp(now);
                    self.put(kind, id.clone(), Some(version.clone()), stamp);
                }
            }
            for id in live {
                if !present.contains_key(id.as_str()) {
                    let stamp = self.stamp(now);
                    self.put(kind, id, None, stamp);
                }
            }
            self.marks.extend(mark.map(|mark| (kind, mark)));
        }
        Ok(())
    }

    /// A missing or unreadable file at launch is different from a saved
    /// empty list, even if there was only one item.
    pub fn recover_missing(&mut self, kind: Kind) {
        if self
            .entries
            .values()
            .any(|entry| entry.kind == kind && entry.version.is_some())
        {
            self.lose(kind);
        }
    }

    /// A list gone all at once on this device: it could not be read or was
    /// reset, and a user deletes items one at a time. Sending that as deletes
    /// would empty every other device, so the ledger forgets the kind and
    /// reads every paired device from the start, which puts the list back.
    fn lose(&mut self, kind: Kind) {
        self.entries.retain(|_, entry| entry.kind != kind);
        self.marks.remove(&kind);
        for peer in self.peers.values_mut() {
            peer.read = Cursor::default();
        }
        self.changed = true;
    }

    /// The changes after `after` of `kinds` to send to `peer`, as much as
    /// fits in one page.
    async fn page<L: LocalData>(
        &mut self,
        local: &L,
        after: u64,
        kinds: &[Kind],
    ) -> Result<Page, L::Error> {
        let mut due: Vec<&Entry> = self
            .entries
            .values()
            .filter(|entry| entry.seq > after && kinds.contains(&entry.kind))
            .collect();
        due.sort_by_key(|entry| entry.seq);
        let more_due = due.len() > MAX_PAGE_CHANGES;
        due.truncate(MAX_PAGE_CHANGES);
        let due: Vec<Entry> = due.into_iter().cloned().collect();

        let mut payloads: HashMap<(Kind, String), Value> = HashMap::new();
        for kind in Kind::PEER {
            let ids: Vec<String> = due
                .iter()
                .filter(|entry| entry.kind == kind && entry.version.is_some())
                .map(|entry| entry.id.clone())
                .collect();
            if ids.is_empty() {
                continue;
            }
            for outgoing in local.payloads(kind, &ids).await? {
                payloads.insert((kind, outgoing.id), outgoing.payload);
            }
        }

        let mut changes = Vec::new();
        let mut bytes = 0;
        let mut last_emitted = 0;
        for entry in &due {
            let payload = match &entry.version {
                None => None,
                Some(_) => match payloads.remove(&(entry.kind, entry.id.clone())) {
                    Some(payload) => Some(payload),
                    // Gone since the last look: the next one records it.
                    None => continue,
                },
            };
            let size = payload
                .as_ref()
                .map_or(0, |payload| payload.to_string().len());
            if size > MAX_ITEM_BYTES {
                continue;
            }
            if !changes.is_empty() && bytes + size > MAX_PAGE_BYTES {
                return Ok(Page {
                    changes,
                    upto: last_emitted,
                    more: true,
                });
            }
            bytes += size;
            last_emitted = entry.seq;
            changes.push(Change {
                kind: entry.kind,
                id: entry.id.clone(),
                stamp: entry.stamp.clone(),
                deleted: entry.version.is_none(),
                payload,
            });
        }
        let upto = if more_due {
            due.last().map_or(self.seq, |entry| entry.seq)
        } else {
            self.seq
        };
        Ok(Page {
            changes,
            upto,
            more: more_due,
        })
    }

    /// Takes changes from a paired device: each one newer than what is here is
    /// stored or deleted. Returns whether anything here changed.
    async fn take<L: LocalData>(
        &mut self,
        local: &L,
        changes: Vec<Change>,
        kinds: &[Kind],
        now: i64,
    ) -> Result<bool, L::Error> {
        let mut newest: HashMap<(Kind, String), Change> = HashMap::new();
        for change in changes {
            if !kinds.contains(&change.kind)
                || change.id.is_empty()
                || change.deleted != change.payload.is_none()
                || change.stamp.time < 0
                || change.stamp.time > 253_402_300_799_999
            // Beyond year 9999.
            {
                continue;
            }
            self.clock = self.clock.max(change.stamp.time);
            let here = self.entries.get(&key(change.kind, &change.id));
            if here.is_some_and(|entry| entry.stamp >= change.stamp) {
                continue;
            }
            let slot = (change.kind, change.id.clone());
            if newest
                .get(&slot)
                .is_none_or(|kept| kept.stamp < change.stamp)
            {
                newest.insert(slot, change);
            }
        }
        let mut touched = false;
        for kind in Kind::PEER {
            let mut stamps: HashMap<String, Stamp> = HashMap::new();
            let mut incoming = Vec::new();
            let mut removed = Vec::new();
            for ((of, id), change) in newest.iter() {
                if *of != kind {
                    continue;
                }
                stamps.insert(id.clone(), change.stamp.clone());
                match (&change.payload, change.deleted) {
                    (Some(payload), false) => incoming.push((id.clone(), payload.clone())),
                    _ => removed.push(id.clone()),
                }
            }
            if incoming.is_empty() && removed.is_empty() {
                continue;
            }
            incoming.sort_by(|a, b| a.0.cmp(&b.0));
            removed.sort();

            // An item that already reads the same here is only recorded:
            // storing it again would change its version for nothing.
            let ids: Vec<String> = incoming.iter().map(|(id, _)| id.clone()).collect();
            let same: HashMap<String, String> = local
                .payloads(kind, &ids)
                .await?
                .into_iter()
                .filter(|here| {
                    incoming
                        .iter()
                        .any(|(id, payload)| *id == here.id && *payload == here.payload)
                })
                .map(|here| (here.id, here.version))
                .collect();
            incoming.retain(|(id, _)| !same.contains_key(id));
            for (id, version) in same {
                let stamp = stamps[&id].clone();
                self.put(kind, id, Some(version), stamp);
            }

            // The mark holds again only once everything stored is recorded.
            let mark = self.marks.remove(&kind);
            let applied = if incoming.is_empty() && removed.is_empty() {
                Default::default()
            } else {
                touched = true;
                local.apply(kind, incoming, &removed).await?
            };
            for (id, version) in applied.stored {
                if let Some(stamp) = stamps.get(&id).cloned() {
                    self.put(kind, id, Some(version), stamp);
                }
            }
            for id in removed {
                let stamp = stamps[&id].clone();
                self.put(kind, id, None, stamp);
            }
            // An item that lost its name to another is deleted here, with a
            // stamp newer than both, so the delete reaches every device.
            for id in applied.losers {
                let stamp = self.stamp(now);
                self.put(kind, id, None, stamp);
            }
            self.marks.extend(mark.map(|mark| (kind, mark)));
        }
        Ok(touched)
    }

    /// Answers `peer`'s request: takes its changes and returns this
    /// device's. `kinds` are the kinds this device shares with it.
    pub async fn answer<L: LocalData>(
        &mut self,
        local: &L,
        peer: &str,
        request: Request,
        kinds: &[Kind],
        now: i64,
    ) -> Result<(Answer, bool), L::Error> {
        let shared = both(kinds, &request.kinds);
        if request.offer {
            return Ok((
                Answer {
                    kinds: shared,
                    epoch: self.epoch.clone(),
                    changes: Vec::new(),
                    upto: 0,
                    more: true,
                    read: 0,
                },
                false,
            ));
        }
        self.refresh(local, now).await?;
        let mut state = self.peers.get(peer).cloned().unwrap_or_default();
        let read_at = state.read.from(&shared, &request.epoch);
        let touched = self.take(local, request.changes, &shared, now).await?;
        // A page that leaves a gap is taken but not counted: the asking
        // device sends again from where this one has read to.
        let read = if request.after <= read_at {
            read_at.max(request.upto)
        } else {
            read_at
        };
        state.read.advance(shared.clone(), request.epoch, read);
        let since = if request.since_epoch == self.epoch {
            state.sent = request.since;
            request.since
        } else {
            0
        };
        let page = self.page(local, since, &shared).await?;
        self.record_peer(peer, state);
        Ok((
            Answer {
                kinds: shared,
                epoch: self.epoch.clone(),
                changes: page.changes,
                upto: page.upto,
                more: page.more,
                read,
            },
            touched,
        ))
    }

    /// The next request to `peer`. `kinds` are the kinds this device shares.
    pub async fn request<L: LocalData>(
        &mut self,
        local: &L,
        peer: &str,
        kinds: &[Kind],
        now: i64,
    ) -> Result<Request, L::Error> {
        self.refresh_kinds(local, now, kinds).await?;
        let state = self.peers.get(peer).cloned().unwrap_or_default();
        let page = self.page(local, state.sent, kinds).await?;
        Ok(Request {
            offer: false,
            kinds: kinds.to_vec(),
            epoch: self.epoch.clone(),
            since: state.read.from(kinds, &state.read.epoch),
            since_epoch: state.read.epoch.clone(),
            after: state.sent,
            upto: page.upto,
            changes: page.changes,
            more: page.more,
        })
    }

    /// Takes `peer`'s answer to `request`. Returns whether both sides have
    /// now read everything, and whether anything here changed.
    pub async fn receive<L: LocalData>(
        &mut self,
        local: &L,
        peer: &str,
        request: &Request,
        answer: Answer,
        kinds: &[Kind],
        now: i64,
    ) -> Result<(bool, bool), L::Error> {
        let shared = both(kinds, &answer.kinds);
        // An edit made while the network was answering must get its own stamp
        // before an older reply can replace it.
        self.refresh_kinds(local, now, &shared).await?;
        let touched = self.take(local, answer.changes, &shared, now).await?;
        let mut state = self.peers.get(peer).cloned().unwrap_or_default();
        // A reset during the exchange can invalidate the requested position.
        let read = state.read.from(&shared, &answer.epoch);
        let valid = request.since <= read;
        let at = if valid { read.max(answer.upto) } else { 0 };
        state.read.advance(shared, answer.epoch, at);
        state.sent = answer.read;
        let done = valid && !answer.more && !request.more && answer.read >= request.upto;
        self.record_peer(peer, state);
        Ok((done, touched))
    }

    fn record_peer(&mut self, peer: &str, state: Peer) {
        if self.peers.get(peer) != Some(&state) {
            self.peers.insert(peer.to_string(), state);
            self.moved = true;
        }
    }
}

/// Carries one request to the paired device and brings back its answer.
pub trait Link {
    type Error;
    async fn send(&self, request: &Request) -> Result<Answer, Self::Error>;
}

/// Where the app keeps its ledger. A sync holds it only between requests, so
/// the device can answer another while it waits for an answer. Implement it
/// for a reference (`&'a Store`) to lend a guard that borrows the store: a
/// guard type with a lifetime of its own would keep the compiler from
/// seeing that a sync can move between threads.
pub trait Keeper {
    type Error;
    type Guard: DerefMut<Target = Ledger>;
    async fn lock(&self) -> Self::Guard;
    /// Saves the ledger once it changed.
    async fn save(&self, ledger: &mut Ledger) -> Result<(), Self::Error>;
}

/// What one sync did.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct Synced {
    /// Items were stored or removed on this device.
    pub applied: bool,
    /// Both devices have read everything.
    pub done: bool,
}

/// Syncs with one paired device: sends this device's changes and takes its,
/// a page at a time, until both have read everything. `kinds` are the kinds
/// this device shares; `now` reads the clock.
pub async fn sync<E, K, Lk, L>(
    keeper: &K,
    link: &Lk,
    local: &L,
    peer: &str,
    kinds: &[Kind],
    now: impl Fn() -> i64,
) -> Result<Synced, E>
where
    K: Keeper,
    Lk: Link,
    L: LocalData,
    E: From<K::Error> + From<Lk::Error> + From<L::Error>,
{
    let mut synced = Synced::default();
    // Never use a previous session's permissions. Even a disabled or removed
    // device must receive no personal data in the first request.
    let offer = Request {
        offer: true,
        kinds: kinds.to_vec(),
        epoch: String::new(),
        since: 0,
        since_epoch: String::new(),
        after: 0,
        upto: 0,
        changes: Vec::new(),
        more: false,
    };
    let agreed = both(kinds, &link.send(&offer).await?.kinds);
    let kinds = agreed.as_slice();
    for _ in 0..MAX_ROUNDS {
        let request = {
            let mut ledger = keeper.lock().await;
            let request = ledger.request(local, peer, kinds, now()).await?;
            keeper.save(&mut ledger).await?;
            request
        };
        let answer = link.send(&request).await?;
        let mut ledger = keeper.lock().await;
        let (done, touched) = ledger
            .receive(local, peer, &request, answer, kinds, now())
            .await?;
        keeper.save(&mut ledger).await?;
        synced.applied |= touched;
        if done {
            synced.done = true;
            break;
        }
    }
    Ok(synced)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sync::engine::{Applied, Outgoing};
    use crate::sync::merge::deduplicate;
    use std::cell::Cell;
    use std::convert::Infallible;
    use std::sync::{Mutex, MutexGuard};

    type Done<T> = Result<T, Infallible>;

    /// The paired device could not be reached.
    #[derive(Debug, PartialEq)]
    struct Unreachable;

    impl From<Infallible> for Unreachable {
        fn from(never: Infallible) -> Self {
            match never {}
        }
    }

    /// One device: its items, its ledger, the kinds it shares, and its clock.
    struct Device {
        id: String,
        items: Mutex<HashMap<Kind, BTreeMap<String, Value>>>,
        ledger: Mutex<Ledger>,
        kinds: Mutex<Vec<Kind>>,
        clock: Cell<i64>,
        /// Counts this device's own changes, on one that can tell.
        mark: Cell<Option<i64>>,
        /// How many times every version was read.
        looks: Cell<usize>,
        /// How many times an item was stored, to catch churn.
        writes: Cell<usize>,
        /// The ledger as last saved, and whether to save it only when it must be.
        disk: Mutex<String>,
        lazy: Cell<bool>,
    }

    impl Device {
        fn new(id: &str) -> Self {
            Self {
                id: id.into(),
                items: Mutex::new(HashMap::new()),
                ledger: Mutex::new(Ledger::new(id, format!("{id}-1"))),
                kinds: Mutex::new(Kind::PEER.to_vec()),
                clock: Cell::new(1_000),
                mark: Cell::new(None),
                looks: Cell::new(0),
                writes: Cell::new(0),
                disk: Mutex::new(String::new()),
                lazy: Cell::new(false),
            }
        }

        fn keep(&self, ledger: &mut Ledger) {
            if ledger.must_save() || ledger.changed() && !self.lazy.get() {
                *self.disk.lock().unwrap() = serde_json::to_string(&*ledger).unwrap();
                ledger.saved();
            }
        }

        /// Stops without warning and starts again from what was saved.
        fn restart(&self) {
            if let Ok(saved) = serde_json::from_str(&self.disk.lock().unwrap()) {
                *self.ledger.lock().unwrap() = saved;
            }
        }

        fn touch(&self) {
            self.mark.set(self.mark.get().map(|mark| mark + 1));
        }

        /// The time on this device; each read moves it on a little.
        fn now(&self) -> i64 {
            self.clock.set(self.clock.get() + 1);
            self.clock.get()
        }

        fn set(&self, kind: Kind, id: &str, text: &str) {
            self.items
                .lock()
                .unwrap()
                .entry(kind)
                .or_default()
                .insert(id.into(), serde_json::json!({ "text": text }));
            self.touch();
        }

        fn delete(&self, kind: Kind, id: &str) {
            self.items
                .lock()
                .unwrap()
                .entry(kind)
                .or_default()
                .remove(id);
            self.touch();
        }

        fn all(&self, kind: Kind) -> Vec<String> {
            self.items
                .lock()
                .unwrap()
                .get(&kind)
                .into_iter()
                .flatten()
                .map(|(id, payload)| format!("{id}={}", payload["text"].as_str().unwrap()))
                .collect()
        }

        fn share(&self, kinds: &[Kind]) {
            *self.kinds.lock().unwrap() = kinds.to_vec();
        }

        /// Answers a request that arrived as JSON, and returns the answer as
        /// JSON, as the network carries both.
        fn answer_json(&self, from: &str, request: &str) -> String {
            let request: Request = serde_json::from_str(request).unwrap();
            let kinds = self.kinds.lock().unwrap().clone();
            let mut ledger = self.ledger.lock().unwrap();
            let (answer, _) =
                pollster::block_on(ledger.answer(self, from, request, &kinds, self.now())).unwrap();
            self.keep(&mut ledger);
            serde_json::to_string(&answer).unwrap()
        }

        /// One sync, this device asking `other`.
        fn sync_with(&self, other: &Device) -> Synced {
            self.try_sync(other, None).unwrap()
        }

        /// One sync whose link fails after `fail_after` requests.
        fn try_sync(
            &self,
            other: &Device,
            fail_after: Option<usize>,
        ) -> Result<Synced, Unreachable> {
            let link = Wire {
                to: other,
                from: &self.id,
                sent: Cell::new(0),
                fail_after,
            };
            let kinds = self.kinds.lock().unwrap().clone();
            pollster::block_on(sync(&self, &link, self, &other.id, &kinds, || self.now()))
        }

        fn ledger_seq(&self) -> u64 {
            self.ledger.lock().unwrap().seq
        }
    }

    /// The network between two devices: requests and answers travel as JSON.
    struct Wire<'a> {
        to: &'a Device,
        from: &'a str,
        sent: Cell<usize>,
        fail_after: Option<usize>,
    }

    impl Link for Wire<'_> {
        type Error = Unreachable;

        async fn send(&self, request: &Request) -> Result<Answer, Unreachable> {
            if self.sent.get() == 0 {
                assert!(request.offer && request.changes.is_empty());
            }
            let allowed = self.to.kinds.lock().unwrap().clone();
            assert!(request
                .changes
                .iter()
                .all(|change| allowed.contains(&change.kind)));
            if self
                .fail_after
                .is_some_and(|limit| self.sent.get() >= limit)
            {
                return Err(Unreachable);
            }
            self.sent.set(self.sent.get() + 1);
            let json = serde_json::to_string(request).unwrap();
            let answer = self.to.answer_json(self.from, &json);
            Ok(serde_json::from_str(&answer).unwrap())
        }
    }

    impl<'a> Keeper for &'a Device {
        type Error = Infallible;
        type Guard = MutexGuard<'a, Ledger>;

        async fn lock(&self) -> MutexGuard<'a, Ledger> {
            self.ledger.lock().unwrap()
        }

        async fn save(&self, ledger: &mut Ledger) -> Done<()> {
            // Saved as JSON and read back, as each app keeps it.
            let json = serde_json::to_string(&*ledger).unwrap();
            let read: Ledger = serde_json::from_str(&json).unwrap();
            assert_eq!(read.entries, ledger.entries);
            assert_eq!(read.peers, ledger.peers);
            self.keep(ledger);
            Ok(())
        }
    }

    impl LocalData for Device {
        type Error = Infallible;

        async fn mark(&self, _kind: Kind) -> Done<Option<i64>> {
            Ok(self.mark.get())
        }

        async fn versions(&self, kind: Kind) -> Done<Vec<(String, String)>> {
            self.looks.set(self.looks.get() + 1);
            Ok(self
                .items
                .lock()
                .unwrap()
                .get(&kind)
                .into_iter()
                .flatten()
                .map(|(id, payload)| (id.clone(), payload.to_string()))
                .collect())
        }

        async fn payloads(&self, kind: Kind, ids: &[String]) -> Done<Vec<Outgoing>> {
            let items = self.items.lock().unwrap();
            Ok(ids
                .iter()
                .filter_map(|id| {
                    let payload = items.get(&kind)?.get(id)?.clone();
                    Some(Outgoing {
                        id: id.clone(),
                        version: payload.to_string(),
                        payload,
                    })
                })
                .collect())
        }

        async fn apply(
            &self,
            kind: Kind,
            incoming: Vec<(String, Value)>,
            removed: &[String],
        ) -> Done<Applied> {
            let mut all = self.items.lock().unwrap();
            let items = all.entry(kind).or_default();
            items.retain(|id, _| !removed.contains(id));
            // A vocabulary word exists once, as in the real stores.
            let losers = if kind == Kind::Vocabulary {
                let existing: Vec<(String, Value)> = items.clone().into_iter().collect();
                deduplicate(
                    incoming.clone(),
                    &existing,
                    |item| &item.0,
                    |item| item.1["text"].as_str().unwrap().to_lowercase(),
                )
                .losers
            } else {
                Vec::new()
            };
            let mut stored = Vec::new();
            for (id, payload) in incoming {
                if !losers.contains(&id) {
                    self.writes.set(self.writes.get() + 1);
                    stored.push((id.clone(), payload.to_string()));
                    items.insert(id, payload);
                }
            }
            items.retain(|id, _| !losers.contains(id));
            Ok(Applied { stored, losers })
        }
    }

    #[test]
    fn two_devices_end_up_with_the_same_items_both_ways() {
        let (laptop, phone) = (Device::new("laptop"), Device::new("phone"));
        laptop.set(Kind::Note, "n1", "from the laptop");
        phone.set(Kind::Note, "n2", "from the phone");
        phone.set(Kind::Dictation, "d1", "hello");

        // Only the phone asks: one exchange carries both directions.
        assert!(phone.sync_with(&laptop).done);
        for device in [&laptop, &phone] {
            assert_eq!(
                device.all(Kind::Note),
                ["n1=from the laptop", "n2=from the phone"]
            );
            assert_eq!(device.all(Kind::Dictation), ["d1=hello"]);
        }

        // An edit and a delete travel the same way, from either side.
        laptop.set(Kind::Note, "n1", "edited");
        phone.delete(Kind::Note, "n2");
        phone.sync_with(&laptop);
        for device in [&laptop, &phone] {
            assert_eq!(device.all(Kind::Note), ["n1=edited"]);
        }
    }

    #[test]
    fn repeated_syncs_change_nothing_and_nothing_echoes_back() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Shortcut, "s1", "one");
        b.set(Kind::Vocabulary, "v1", "word");
        a.sync_with(&b);
        b.sync_with(&a);
        let (seq_a, seq_b, writes) = (
            a.ledger_seq(),
            b.ledger_seq(),
            a.writes.get() + b.writes.get(),
        );
        for _ in 0..3 {
            let synced = a.sync_with(&b);
            assert!(synced.done && !synced.applied);
            assert!(!b.sync_with(&a).applied);
        }
        assert_eq!((a.ledger_seq(), b.ledger_seq()), (seq_a, seq_b));
        assert_eq!(a.writes.get() + b.writes.get(), writes);
    }

    #[test]
    fn when_both_edit_one_item_the_later_edit_wins_on_both() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Shortcut, "s1", "original");
        a.sync_with(&b);

        a.set(Kind::Shortcut, "s1", "a's edit");
        pollster::block_on(a.ledger.lock().unwrap().refresh(&a, a.now())).unwrap();
        b.clock.set(a.clock.get() + 50);
        b.set(Kind::Shortcut, "s1", "b's later edit");
        // Whichever device asks, the later edit wins.
        a.sync_with(&b);
        for device in [&a, &b] {
            assert_eq!(device.all(Kind::Shortcut), ["s1=b's later edit"]);
        }

        // An edit against a delete: the later one wins too.
        b.delete(Kind::Shortcut, "s1");
        pollster::block_on(b.ledger.lock().unwrap().refresh(&b, b.now())).unwrap();
        a.clock.set(b.clock.get() + 50);
        a.set(Kind::Shortcut, "s1", "kept by a later edit");
        b.sync_with(&a);
        for device in [&a, &b] {
            assert_eq!(device.all(Kind::Shortcut), ["s1=kept by a later edit"]);
        }
    }

    #[test]
    fn a_change_made_after_taking_another_wins_even_with_a_slow_clock() {
        let (fast, slow) = (Device::new("fast"), Device::new("slow"));
        fast.clock.set(1_000_000);
        slow.clock.set(10);
        fast.set(Kind::Note, "n", "from the fast clock");
        slow.sync_with(&fast);
        // Made after it was taken, so it must win, whatever the clock says.
        slow.set(Kind::Note, "n", "edited on the slow clock");
        slow.sync_with(&fast);
        for device in [&fast, &slow] {
            assert_eq!(device.all(Kind::Note), ["n=edited on the slow clock"]);
        }
    }

    #[test]
    fn changes_reach_a_device_through_another_while_it_is_offline() {
        let (a, b, c) = (Device::new("a"), Device::new("b"), Device::new("c"));
        a.set(Kind::Note, "na", "from a");
        c.set(Kind::Note, "nc", "from c");
        // A and C never meet: B carries their changes between them.
        a.sync_with(&b);
        c.sync_with(&b);
        a.sync_with(&b);
        a.delete(Kind::Note, "nc");
        a.sync_with(&b);
        c.sync_with(&b);
        for device in [&a, &b, &c] {
            assert_eq!(device.all(Kind::Note), ["na=from a"]);
        }
    }

    #[test]
    fn an_interrupted_sync_carries_on_and_converges() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        for index in 0..(MAX_PAGE_CHANGES * 2 + 7) {
            a.set(Kind::Dictation, &format!("a{index:04}"), "text");
            b.set(Kind::Dictation, &format!("b{index:04}"), "text");
        }
        assert_eq!(a.try_sync(&b, Some(2)), Err(Unreachable));
        assert!(a.sync_with(&b).done);
        assert_eq!(a.all(Kind::Dictation), b.all(Kind::Dictation));
        assert_eq!(a.all(Kind::Dictation).len(), (MAX_PAGE_CHANGES * 2 + 7) * 2);
        assert!(!b.sync_with(&a).applied);
    }

    #[test]
    fn large_items_are_split_over_pages() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        let big = "x".repeat(MAX_PAGE_BYTES / 3);
        for index in 0..5 {
            a.set(Kind::Note, &format!("n{index}"), &big);
        }
        a.set(Kind::Note, "huge", &"y".repeat(MAX_ITEM_BYTES + 1));
        assert!(a.sync_with(&b).done);
        // The one too big to send stays on its device; the rest arrive.
        assert_eq!(b.all(Kind::Note).len(), 5);
        assert_eq!(a.all(Kind::Note).len(), 6);
    }

    #[test]
    fn one_of_two_duplicate_words_survives_everywhere() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Vocabulary, "w-a", "Kubernetes");
        b.set(Kind::Vocabulary, "w-b", "kubernetes");
        b.sync_with(&a);
        a.sync_with(&b);
        b.sync_with(&a);
        for device in [&a, &b] {
            assert_eq!(device.all(Kind::Vocabulary), ["w-a=Kubernetes"]);
        }
    }

    #[test]
    fn keyboard_and_app_alternate_without_losing_other_changes() {
        let (phone, desk) = (Device::new("phone"), Device::new("desk"));
        desk.set(Kind::Note, "n", "first");
        phone.sync_with(&desk);
        let full_read = phone.ledger.lock().unwrap().peers["desk"].read.at;
        assert!(full_read > 0);
        phone.share(&[Kind::Shortcut, Kind::Vocabulary, Kind::Clipboard]);
        desk.set(Kind::Note, "n", "second");
        desk.set(Kind::Vocabulary, "word", "TalkMate");
        desk.set(Kind::Shortcut, "key", "expand");
        phone.set(Kind::Dictation, "d", "recorded");
        phone.set(Kind::Clipboard, "copy", "first copy");
        assert!(phone.sync_with(&desk).done);
        assert_eq!(desk.all(Kind::Clipboard), ["copy=first copy"]);
        assert_eq!(phone.all(Kind::Vocabulary), ["word=TalkMate"]);
        assert_eq!(phone.all(Kind::Shortcut), ["key=expand"]);
        assert_eq!(phone.all(Kind::Note), ["n=first"]);
        assert!(desk.all(Kind::Dictation).is_empty());
        assert!(!phone.sync_with(&desk).applied);
        phone.set(Kind::Clipboard, "next", "copied after opening");
        desk.delete(Kind::Shortcut, "key");
        phone.sync_with(&desk);
        assert!(phone.all(Kind::Shortcut).is_empty());
        assert_eq!(
            desk.all(Kind::Clipboard),
            ["copy=first copy", "next=copied after opening"]
        );

        phone.share(&Kind::PEER);
        let cursor = phone.ledger.lock().unwrap().peers["desk"].read.clone();
        assert_eq!(cursor.from(&Kind::PEER, &cursor.epoch), full_read);
        assert!(phone.sync_with(&desk).done);
        assert_eq!(phone.all(Kind::Note), ["n=second"]);
        assert_eq!(desk.all(Kind::Dictation), ["d=recorded"]);
    }

    #[test]
    fn a_kind_not_shared_stays_put_until_both_share_it() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        b.share(&[Kind::Shortcut, Kind::Vocabulary, Kind::Dictation]);
        a.set(Kind::Note, "na", "a's note");
        b.set(Kind::Note, "nb", "b's note");
        a.set(Kind::Clipboard, "c1", "copied on a");
        b.set(Kind::Shortcut, "s1", "shared");
        a.sync_with(&b);
        b.sync_with(&a);
        assert_eq!(a.all(Kind::Note), ["na=a's note"]);
        assert_eq!(b.all(Kind::Note), ["nb=b's note"]);
        assert!(b.all(Kind::Clipboard).is_empty());
        assert_eq!(a.all(Kind::Shortcut), ["s1=shared"]);

        // Shared later: both lists merge, though both read past them before.
        b.share(&Kind::PEER);
        a.sync_with(&b);
        for device in [&a, &b] {
            assert_eq!(device.all(Kind::Note), ["na=a's note", "nb=b's note"]);
            assert_eq!(device.all(Kind::Clipboard), ["c1=copied on a"]);
        }

        // Sharing stopped on the asking side works the same way.
        a.share(&[Kind::Shortcut]);
        b.set(Kind::Note, "nb2", "new on b");
        a.sync_with(&b);
        assert_eq!(a.all(Kind::Note).len(), 2);
        a.share(&Kind::PEER);
        a.sync_with(&b);
        assert_eq!(a.all(Kind::Note).len(), 3);
    }

    #[test]
    fn a_missing_file_recovers_even_one_item_but_a_saved_empty_list_deletes_it() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        for kind in [
            Kind::Shortcut,
            Kind::Vocabulary,
            Kind::Note,
            Kind::Clipboard,
        ] {
            a.set(kind, "item", "saved");
            a.sync_with(&b);
            b.delete(kind, "item");
            b.ledger.lock().unwrap().recover_missing(kind);
            b.sync_with(&a);
            assert_eq!(b.all(kind), ["item=saved"]);
            b.delete(kind, "item");
            b.sync_with(&a);
            assert!(a.all(kind).is_empty());
        }
    }

    #[test]
    fn a_list_lost_on_one_device_comes_back_instead_of_emptying_the_other() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Vocabulary, "v1", "Kubernetes");
        a.set(Kind::Vocabulary, "v2", "TalkMate");
        a.set(Kind::Shortcut, "s1", "only one");
        a.sync_with(&b);

        // B's whole vocabulary goes at once, as when it cannot be read.
        b.delete(Kind::Vocabulary, "v1");
        b.delete(Kind::Vocabulary, "v2");
        b.sync_with(&a);
        for device in [&a, &b] {
            assert_eq!(
                device.all(Kind::Vocabulary),
                ["v1=Kubernetes", "v2=TalkMate"]
            );
        }

        // Deleting the only item of a list is still a delete.
        b.delete(Kind::Shortcut, "s1");
        b.sync_with(&a);
        assert!(a.all(Kind::Shortcut).is_empty());

        // The copies on B originally came from A. A full read must be
        // allowed to send them back to their original author, too.
        a.delete(Kind::Vocabulary, "v1");
        a.delete(Kind::Vocabulary, "v2");
        a.sync_with(&b);
        assert_eq!(a.all(Kind::Vocabulary), ["v1=Kubernetes", "v2=TalkMate"]);
    }

    #[test]
    fn a_full_read_restores_later_pages_to_their_original_device() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        for index in 0..=MAX_PAGE_CHANGES {
            a.set(Kind::Note, &format!("n{index}"), "old");
        }
        a.sync_with(&b);
        for index in 0..=MAX_PAGE_CHANGES {
            a.delete(Kind::Note, &format!("n{index}"));
        }
        assert!(a.sync_with(&b).done);
        assert_eq!(a.all(Kind::Note).len(), MAX_PAGE_CHANGES + 1);
        assert_eq!(a.all(Kind::Note), b.all(Kind::Note));
    }

    #[test]
    fn a_device_that_starts_a_new_ledger_loses_nothing() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Note, "n1", "one");
        b.set(Kind::Note, "n2", "two");
        a.sync_with(&b);
        // A's ledger is lost, as after a reinstall; its items stay.
        *a.ledger.lock().unwrap() = Ledger::new("a", "a-2");
        a.set(Kind::Note, "n3", "three");
        b.set(Kind::Note, "n4", "four");
        a.sync_with(&b);
        b.sync_with(&a);
        for device in [&a, &b] {
            assert_eq!(
                device.all(Kind::Note),
                ["n1=one", "n2=two", "n3=three", "n4=four"]
            );
        }
        // And from the other side, when the answering device starts anew.
        *b.ledger.lock().unwrap() = Ledger::new("b", "b-2");
        b.set(Kind::Note, "n5", "five");
        a.sync_with(&b);
        assert_eq!(a.all(Kind::Note).len(), 5);
    }

    #[test]
    fn items_already_on_both_devices_are_not_stored_again() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        // The same items on both devices.
        for device in [&a, &b] {
            device.set(Kind::Note, "n1", "same");
            device.set(Kind::Dictation, "d1", "same");
        }
        a.sync_with(&b);
        b.sync_with(&a);
        assert_eq!(a.writes.get() + b.writes.get(), 0);

        // An item both had before they paired, different on each: one copy
        // wins on both. A change made since pairing beats either.
        let (fresh_a, fresh_b) = (Device::new("a2"), Device::new("b2"));
        fresh_a.set(Kind::Shortcut, "s1", "a's old copy");
        fresh_b.set(Kind::Shortcut, "s1", "b's old copy");
        fresh_a.sync_with(&fresh_b);
        assert_eq!(fresh_a.all(Kind::Shortcut), fresh_b.all(Kind::Shortcut));
        fresh_a.set(Kind::Shortcut, "s1", "edited");
        fresh_b.sync_with(&fresh_a);
        assert_eq!(fresh_b.all(Kind::Shortcut), ["s1=edited"]);
    }

    #[test]
    fn a_kind_from_a_newer_version_is_skipped_not_fatal() {
        let json = serde_json::json!({
            "kinds": ["note", "future_kind"],
            "epoch": "e", "since": 0, "after": 0, "upto": 1,
            "changes": [
                { "kind": "future_kind", "id": "x", "stamp": { "time": 1, "device": "d" } },
                { "kind": "note", "id": "n", "stamp": { "time": 1, "device": "d" },
                  "payload": { "text": "ok" } }
            ]
        });
        let request: Request = serde_json::from_value(json).unwrap();
        assert_eq!(request.kinds, [Kind::Note]);
        assert_eq!(request.changes.len(), 1);
    }

    #[test]
    fn a_forgotten_peer_starts_again_from_the_start() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.set(Kind::Note, "n1", "one");
        b.set(Kind::Note, "n2", "two");
        a.sync_with(&b);
        let request = || {
            let mut ledger = a.ledger.lock().unwrap();
            pollster::block_on(ledger.request(&a, "b", &Kind::PEER, a.now())).unwrap()
        };
        let before = request();
        assert!(before.after > 0 && before.since > 0);
        a.ledger.lock().unwrap().forget_peer("b");
        let after = request();
        assert_eq!((after.after, after.since), (0, 0));
        assert_eq!(after.changes.len(), 2);
    }

    #[test]
    fn a_device_that_can_tell_looks_only_after_its_own_changes() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        for device in [&a, &b] {
            device.mark.set(Some(1));
        }
        for index in 0..(MAX_PAGE_CHANGES * 3) {
            a.set(Kind::Note, &format!("n{index:04}"), "text");
        }
        a.sync_with(&b);
        assert_eq!(a.all(Kind::Note), b.all(Kind::Note));
        let every_kind = Kind::PEER.len();
        assert_eq!((a.looks.get(), b.looks.get()), (every_kind, every_kind));
        // Nothing that B stored is taken for a change made there.
        assert_eq!(b.ledger_seq(), (MAX_PAGE_CHANGES * 3) as u64);

        b.set(Kind::Note, "n0000", "edited");
        b.delete(Kind::Note, "n0001");
        a.sync_with(&b);
        assert_eq!((a.looks.get(), b.looks.get()), (every_kind, every_kind * 2));
        assert_eq!(a.all(Kind::Note), b.all(Kind::Note));
        assert_eq!(a.all(Kind::Note)[0], "n0000=edited");
        assert_eq!(a.all(Kind::Note).len(), MAX_PAGE_CHANGES * 3 - 1);
    }

    /// A device that stops looking while nothing changed ends with exactly
    /// the same record and items as one that always looks.
    #[test]
    fn looking_only_after_changes_ends_the_same_as_always_looking() {
        let play = |seed: u64, mark: Option<i64>| {
            let mut random = seed;
            let mut next = |below: u64| {
                random = random
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                (random >> 33) % below
            };
            let devices = [Device::new("a"), Device::new("b"), Device::new("c")];
            let kinds = [Kind::Shortcut, Kind::Vocabulary, Kind::Dictation];
            for device in &devices {
                device.mark.set(mark);
            }
            for step in 0..120 {
                let at = next(3) as usize;
                let (device, other) = (&devices[at], &devices[(at + 1 + next(2) as usize) % 3]);
                let (kind, id) = (kinds[next(3) as usize], format!("i{}", next(6)));
                match next(7) {
                    0 | 1 => device.delete(kind, &id),
                    2 | 3 => {
                        let _ = device.try_sync(other, Some(1 + next(3) as usize));
                    }
                    4 => {
                        // Restarted, or a list found missing.
                        let mut ledger = device.ledger.lock().unwrap();
                        if next(2) == 0 {
                            let saved = serde_json::to_string(&*ledger).unwrap();
                            *ledger = serde_json::from_str(&saved).unwrap();
                        } else {
                            ledger.recover_missing(kind);
                        }
                    }
                    _ => device.set(kind, &id, &format!("t{}", next(4) + step / 40)),
                }
            }
            devices.map(|device| {
                // Change numbers within one page follow no fixed order.
                let ledger = device.ledger.lock().unwrap();
                let entries: Vec<_> = ledger
                    .entries
                    .iter()
                    .map(|(slot, entry)| (slot.clone(), entry.version.clone(), entry.stamp.clone()))
                    .collect();
                (entries, ledger.clock, kinds.map(|kind| device.all(kind)))
            })
        };
        for seed in 1..=60 {
            assert!(play(seed, Some(1)) == play(seed, None), "seed {seed}");
        }
    }

    /// Edits, deletes and syncs in a random order on three devices, with
    /// clocks that disagree: once every pair has synced, all three hold the
    /// same items, and syncing again changes nothing.
    #[test]
    fn any_order_of_edits_and_syncs_converges() {
        for seed in 1..=40u64 {
            let mut random = seed;
            let mut next = |below: u64| {
                random = random
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                (random >> 33) % below
            };
            let devices = [Device::new("a"), Device::new("b"), Device::new("c")];
            devices[1].clock.set(500);
            devices[2].clock.set(5_000);
            let kinds = [Kind::Shortcut, Kind::Vocabulary, Kind::Note];
            for _ in 0..60 {
                let device = &devices[next(3) as usize];
                let kind = kinds[next(3) as usize];
                let id = format!("i{}", next(6));
                match next(4) {
                    0 => device.delete(kind, &id),
                    1 => {
                        let (from, to) = (next(3) as usize, next(3) as usize);
                        if from != to {
                            devices[from].sync_with(&devices[to]);
                        }
                    }
                    _ => device.set(kind, &id, &format!("t{}", next(4))),
                }
                device.clock.set(device.clock.get() + next(30) as i64);
            }
            for _ in 0..2 {
                for (from, to) in [(0, 1), (1, 2), (2, 0), (1, 0)] {
                    devices[from].sync_with(&devices[to]);
                }
            }
            for kind in kinds {
                assert_eq!(devices[0].all(kind), devices[1].all(kind), "seed {seed}");
                assert_eq!(devices[1].all(kind), devices[2].all(kind), "seed {seed}");
            }
            for (from, to) in [(0, 1), (1, 2), (2, 0)] {
                assert!(
                    !devices[from].sync_with(&devices[to]).applied,
                    "seed {seed}"
                );
            }
        }
    }

    /// A connection that drops after `left` requests, the last one answered
    /// but the answer lost.
    struct Dropping<'a>(Wire<'a>, Cell<usize>);

    impl Link for Dropping<'_> {
        type Error = Unreachable;

        async fn send(&self, request: &Request) -> Result<Answer, Unreachable> {
            let answer = self.0.send(request).await?;
            let left = self.1.get().checked_sub(1).ok_or(Unreachable)?;
            self.1.set(left);
            Ok(answer)
        }
    }

    /// Saving only when the ledger must be saved ends with the same items as
    /// saving every time, whichever device stops without warning and
    /// wherever a connection drops.
    #[test]
    fn a_restart_behind_on_what_was_read_loses_and_revives_nothing() {
        let play = |seed: u64, lazy: bool| {
            let mut random = seed;
            let mut next = |below: u64| {
                random = random
                    .wrapping_mul(6_364_136_223_846_793_005)
                    .wrapping_add(1_442_695_040_888_963_407);
                (random >> 33) % below
            };
            let devices = [Device::new("a"), Device::new("b"), Device::new("c")];
            for device in &devices {
                device.lazy.set(lazy);
            }
            let kinds = [Kind::Shortcut, Kind::Note, Kind::Dictation];
            for step in 1..=120 {
                for (offset, device) in devices.iter().enumerate() {
                    device.clock.set(step * 1_000 + offset as i64 * 300);
                }
                let at = next(3) as usize;
                let (device, other) = (&devices[at], &devices[(at + 1 + next(2) as usize) % 3]);
                let (kind, id) = (kinds[next(3) as usize], format!("i{}", next(8)));
                match next(9) {
                    0 | 1 => device.delete(kind, &id),
                    2 => device.restart(),
                    3 | 4 => {
                        device.sync_with(other);
                    }
                    5 => {
                        let wire = Wire {
                            to: other,
                            from: &device.id,
                            sent: Cell::new(0),
                            fail_after: None,
                        };
                        let link = Dropping(wire, Cell::new(next(3) as usize));
                        let _ = pollster::block_on(sync::<Unreachable, _, _, _>(
                            &device,
                            &link,
                            device,
                            &other.id,
                            &Kind::PEER,
                            || device.now(),
                        ));
                    }
                    6 => {
                        // A pairing removed and made again on this side only.
                        let mut ledger = device.ledger.lock().unwrap();
                        ledger.forget_peer(&other.id);
                        device.keep(&mut ledger);
                    }
                    _ => device.set(kind, &id, &format!("t{step}")),
                }
            }
            for device in &devices {
                device.restart();
            }
            for _ in 0..2 {
                for (from, to) in [(0, 1), (1, 2), (2, 0), (1, 0)] {
                    assert!(devices[from].sync_with(&devices[to]).done);
                }
            }
            let items = kinds.map(|kind| devices[0].all(kind));
            for device in &devices[1..] {
                assert_eq!(kinds.map(|kind| device.all(kind)), items, "seed {seed}");
            }
            items
        };
        for seed in 1..=30 {
            assert_eq!(play(seed, true), play(seed, false), "seed {seed}");
        }
    }

    #[test]
    fn only_reading_progress_can_wait_to_be_saved() {
        let (a, b) = (Device::new("a"), Device::new("b"));
        a.lazy.set(true);
        a.set(Kind::Note, "n", "text");
        a.sync_with(&b);
        let ledger = |device: &Device| {
            let ledger = device.ledger.lock().unwrap();
            (ledger.must_save(), ledger.changed())
        };
        assert_eq!(ledger(&a), (false, true));
        // Back to before anything was read: the exchange repeats, and stops.
        a.restart();
        assert_eq!(a.ledger.lock().unwrap().peers, BTreeMap::new());
        let synced = a.sync_with(&b);
        assert!(synced.done && !synced.applied);
        a.ledger.lock().unwrap().forget_peer("b");
        assert_eq!(ledger(&a), (true, true));
    }
}
