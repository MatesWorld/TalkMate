//! How paired devices find each other: this computer's addresses, its entry
//! on the local network (mDNS) while Network access is on, and the search
//! for other computers. The search only helps: where it does not reach,
//! such as across Tailscale, the user types an address instead.

use std::net::{IpAddr, UdpSocket};
use std::time::Duration;

use super::wire::API;

/// The service TalkMate computers announce for sync. Not ServeMate's: a
/// computer can share its models and not sync, or the other way round.
pub const SERVICE: &str = "_talkmate-sync._tcp.local.";
/// How long a search for computers listens.
pub const SEARCH: Duration = Duration::from_secs(3);

/// This computer's address on its main network. No packet is sent: the
/// socket is only asked which address it would use.
fn network_address() -> Option<IpAddr> {
    let socket = UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    socket.connect(("192.0.2.1", 9)).ok()?;
    socket.local_addr().ok().map(|address| address.ip())
}

/// Every address another device may reach this computer at, the likeliest
/// first: its main network, other networks such as a cable, then VPNs such
/// as Tailscale.
pub fn addresses() -> Vec<String> {
    if !crate::paired_computer::lan_enabled() {
        return Vec::new();
    }
    let mut found: Vec<IpAddr> = network_address().into_iter().collect();
    for interface in if_addrs::get_if_addrs().unwrap_or_default() {
        let address = interface.ip();
        if address.is_ipv4()
            && !interface.is_loopback()
            && !interface.is_link_local()
            && !found.contains(&address)
        {
            found.push(address);
        }
    }
    found.retain(|address| !address.is_unspecified() && !address.is_loopback());
    let rank = |address: &IpAddr| match address {
        IpAddr::V4(v4) if v4.is_private() => 0,
        // 100.64.0.0/10, where Tailscale puts its devices.
        IpAddr::V4(v4) if v4.octets()[0] == 100 && (64..128).contains(&v4.octets()[1]) => 1,
        _ => 2,
    };
    let main = found.first().copied();
    found.sort_by_key(|address| (Some(*address) != main, rank(address)));
    found.iter().map(IpAddr::to_string).collect()
}

/// This computer's entry among the services of the local network, for as
/// long as it lives.
pub struct Advert {
    daemon: mdns_sd::ServiceDaemon,
    fullname: String,
}

impl Advert {
    /// Best effort: without it, a device is still added with an address.
    pub fn start(id: &str, name: &str, port: u16, fingerprint: &str) -> Option<Self> {
        if !crate::paired_computer::lan_enabled() {
            return None;
        }
        let start = || -> mdns_sd::Result<Self> {
            let daemon = mdns_sd::ServiceDaemon::new()?;
            let api = API.to_string();
            let system = crate::paired_computer::this_system();
            let properties = [
                ("id", id),
                ("fp", fingerprint),
                ("name", name),
                ("system", system),
                ("api", &api),
            ];
            let service = mdns_sd::ServiceInfo::new(
                SERVICE,
                id,
                &format!("talkmate-sync-{id}.local."),
                (),
                port,
                &properties[..],
            )?
            // The computer's addresses change with its network.
            .enable_addr_auto();
            let fullname = service.get_fullname().to_string();
            daemon.register(service)?;
            Ok(Self { daemon, fullname })
        };
        start()
            .inspect_err(|error| log::warn!("Network sync could not be announced: {error}"))
            .ok()
    }
}

impl Drop for Advert {
    fn drop(&mut self) {
        let _ = self.daemon.unregister(&self.fullname);
        let _ = self.daemon.shutdown();
    }
}

/// The TalkMate computers that sync, found on the local network, but this
/// one. Blocks for [`SEARCH`].
pub fn browse(except: &str) -> Vec<crate::paired_computer::Found> {
    crate::paired_computer::browse_service(SERVICE, &API.to_string(), SEARCH, Some(except))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tests_never_discover_or_advertise_real_network_interfaces() {
        assert!(addresses().is_empty());
        assert!(Advert::start("test", "Test", 9000, "test").is_none());
        assert!(browse("test").is_empty());
    }
}
