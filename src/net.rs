//! The network path: which of this distro's addresses the runtime VM can
//! reach its NFS servers on.
//!
//! WSL localhost forwarding (mirrored and virtioproxy networking) makes
//! LOOPBACK work, and it is always preferred. Elsewhere (bridged networking,
//! say) the VM may still reach one of this distro's own addresses. Which one
//! works is probed, not guessed from the networking mode: listen on a
//! candidate, have the VM connect to it, and see which address it comes from.
//! The server then listens on that address only, and its export admits only
//! that client.
//!
//! The answer is cached in `$STATE/net.env`, as the bash implementation did.

use std::fs::{self, File};
use std::io::Read;
use std::net::{Ipv4Addr, TcpListener, UdpSocket};
use std::path::PathBuf;
use std::time::Duration;

use crate::bail;
use crate::config::{Config, LOOPBACK};
use crate::nfs::alloc_port;
use crate::state::{parse_assignments, Store};
use crate::ui::{Context, Error, Result};
use crate::wslc::Wslc;

/// At most this many of this distro's own addresses are probed.
const MAX_CANDIDATES: usize = 6;

/// Where an NFS server listens, and the one client its export admits.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Net {
    /// The address unfsd listens on and the runtime VM dials.
    pub bind: Ipv4Addr,
    /// The address the runtime VM's connections come from. UNSPECIFIED if
    /// unknown (state written by the bash implementation doesn't have it).
    pub client: Ipv4Addr,
}

impl Net {
    pub const LOCAL: Net = Net {
        bind: LOOPBACK,
        client: LOOPBACK,
    };

    pub fn is_loopback(&self) -> bool {
        self.bind == LOOPBACK
    }

    /// A server can be started on this path: its client is known, and this
    /// distro (still) has its address.
    pub fn usable(&self) -> bool {
        !self.client.is_unspecified() && (self.is_loopback() || own_addrs().contains(&self.bind))
    }
}

impl Default for Net {
    fn default() -> Self {
        Net::LOCAL
    }
}

/// A probed address, and the client address seen if the VM reached it.
pub type Probed = (Ipv4Addr, Option<Ipv4Addr>);

fn cache_path(cfg: &Config) -> PathBuf {
    cfg.state_dir.join("net.env")
}

/// Forget the cached path, so that it is probed again next time.
pub fn forget(cfg: &Config) {
    let _ = fs::remove_file(cache_path(cfg));
}

fn parse_cache(text: &str) -> Option<Net> {
    let vars = parse_assignments(text);
    let get = |name: &str| vars.iter().find(|(k, _)| k == name)?.1.parse().ok();
    Some(Net {
        bind: get("CACHED_BIND")?,
        client: get("CACHED_CLIENT")?,
    })
}

/// Cache a detected path. One forced with WSLC_REMOTE_ADDR isn't cached, so
/// unsetting the variable goes back to detection.
pub fn save(cfg: &Config, net: Net) -> Result<()> {
    if cfg.addr()?.is_some() {
        return Ok(());
    }
    let path = cache_path(cfg);
    fs::write(
        &path,
        format!("CACHED_BIND={}\nCACHED_CLIENT={}\n", net.bind, net.client),
    )
    .context(format!("cannot write {}", path.display()))
}

/// The path to use: the cached one while this distro still has its address,
/// else a detected one.
pub fn resolve(cfg: &Config, wslc: &Wslc, store: &Store) -> Result<Net> {
    if cfg.addr()?.is_none() {
        let cached = fs::read_to_string(cache_path(cfg))
            .ok()
            .and_then(|t| parse_cache(&t))
            .filter(Net::usable);
        if let Some(net) = cached {
            return Ok(net);
        }
    }
    let (net, tried) = detect(cfg, wslc, store)?;
    let Some(net) = net else {
        let tried: Vec<String> = tried.iter().map(|(a, _)| a.to_string()).collect();
        bail!(
            "the runtime VM cannot reach this distro's NFS server.\n  Tried: {}\n  Check WSL networking (see the README), or set WSLC_REMOTE_ADDR to an address\n  of this distro that the VM can reach. 'wslc _check' shows the details.",
            tried.join(" ")
        );
    };
    if !net.is_loopback() {
        crate::warn!(
            "NFS server is listening on {} (not loopback), restricted to client {}",
            net.bind,
            net.client
        );
    }
    save(cfg, net)?;
    Ok(net)
}

/// Find a path without looking at the cache. Returns it (None if the VM
/// reaches this distro on no address tried), and what was probed.
pub fn detect(cfg: &Config, wslc: &Wslc, store: &Store) -> Result<(Option<Net>, Vec<Probed>)> {
    let forced = cfg.addr()?;
    let candidates = match forced {
        // Always the loopback client; the servers' own checks do the rest.
        Some(LOOPBACK) => return Ok((Some(Net::LOCAL), Vec::new())),
        Some(bind) => {
            if let Some(client) = cfg.client()? {
                return Ok((Some(Net { bind, client }), Vec::new()));
            }
            vec![bind]
        }
        None => {
            let mut all = vec![LOOPBACK];
            all.extend(candidates());
            all
        }
    };
    let mut tried = Vec::new();
    for bind in candidates {
        let client = probe(wslc, bind, alloc_port(cfg, store)?)?;
        tried.push((bind, client));
        if let Some(client) = client {
            return Ok((Some(Net { bind, client }), tried));
        }
    }
    Ok((None, tried))
}

/// Listen on `bind`:`port` and have the runtime VM connect. Returns the
/// address it connected from, or None if it couldn't.
///
/// The VM sends a random token, so that nothing else that happens to connect
/// (a non-loopback address is open to the network) is taken for it: the
/// address returned here is let into the NFS export.
fn probe(wslc: &Wslc, bind: Ipv4Addr, port: u16) -> Result<Option<Ipv4Addr>> {
    let Ok(listener) = TcpListener::bind((bind, port)) else {
        return Ok(None);
    };
    listener.set_nonblocking(true)?;
    let token = token()?;
    // The connection completes in the listen backlog, so it can be accepted
    // after the VM's command is done. Retried for a few seconds, since WSL's
    // forwarding only picks up a new listener after a moment.
    let reached = wslc.sh_quiet(&format!(
        "i=0; until timeout 1 sh -c 'exec 3<>/dev/tcp/{bind}/{port} && echo {token} >&3' 2>/dev/null; do i=$((i+1)); [ $i -ge 16 ] && exit 1; sleep 0.25; done"
    ));
    if !reached {
        return Ok(None);
    }
    // WSL's forwarder may deliver the connection slightly late.
    let mut client = None;
    crate::sys::wait_until(Duration::from_secs(2), || {
        while let Ok((mut conn, peer)) = listener.accept() {
            let mut got = vec![0; token.len()];
            let read = conn
                .set_nonblocking(false)
                .and_then(|_| conn.set_read_timeout(Some(Duration::from_secs(1))))
                .and_then(|_| conn.read_exact(&mut got));
            if let (Ok(()), std::net::IpAddr::V4(ip)) = (read, peer.ip()) {
                if got == token.as_bytes() {
                    client = Some(ip);
                    return true;
                }
            }
        }
        false
    });
    Ok(client)
}

fn token() -> Result<String> {
    let mut raw = [0u8; 16];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut raw))
        .context("cannot read /dev/urandom")?;
    Ok(raw.iter().map(|b| format!("{b:02x}")).collect())
}

/// This distro's own addresses to probe, best first: the default route's
/// source address, then the others.
fn candidates() -> Vec<Ipv4Addr> {
    let own = own_addrs();
    let mut out: Vec<Ipv4Addr> = default_source()
        .filter(|a| own.contains(a))
        .into_iter()
        .collect();
    for a in own {
        if !out.contains(&a) && !a.is_loopback() && !a.is_link_local() {
            out.push(a);
        }
    }
    out.truncate(MAX_CANDIDATES);
    out
}

/// The source address of the default route. Connecting a UDP socket only
/// looks up the route; nothing is sent.
fn default_source() -> Option<Ipv4Addr> {
    let s = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).ok()?;
    s.connect((Ipv4Addr::new(1, 1, 1, 1), 53)).ok()?;
    match s.local_addr().ok()?.ip() {
        std::net::IpAddr::V4(a) if !a.is_loopback() => Some(a),
        _ => None,
    }
}

/// The IPv4 addresses of this distro's interfaces.
fn own_addrs() -> Vec<Ipv4Addr> {
    let mut out = Vec::new();
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: getifaddrs fills `list` on success; it is walked read-only and
    // freed once. An entry's address is only read as IPv4 if its family says so.
    unsafe {
        if libc::getifaddrs(&mut list) != 0 {
            return out;
        }
        let mut cur = list;
        while let Some(ifa) = cur.as_ref() {
            if let Some(sa) = ifa.ifa_addr.as_ref() {
                if i32::from(sa.sa_family) == libc::AF_INET {
                    let sin = std::ptr::read_unaligned(ifa.ifa_addr.cast::<libc::sockaddr_in>());
                    out.push(Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr)));
                }
            }
            cur = ifa.ifa_next;
        }
        libc::freeifaddrs(list);
    }
    out
}

/// Parse an address setting: None for unset or `auto`.
pub fn parse_setting(name: &str, raw: Option<&str>) -> Result<Option<Ipv4Addr>> {
    match raw {
        None | Some("auto") => Ok(None),
        Some(v) => match v.parse::<Ipv4Addr>() {
            Ok(a) if !a.is_unspecified() => Ok(Some(a)),
            _ => Err(Error(format!(
                "{name} must be 'auto' or an IPv4 address, not '{v}'"
            ))),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings() {
        let p = |v| parse_setting("X", v);
        assert_eq!(p(None).unwrap(), None);
        assert_eq!(p(Some("auto")).unwrap(), None);
        assert_eq!(
            p(Some("10.0.0.2")).unwrap(),
            Some(Ipv4Addr::new(10, 0, 0, 2))
        );
        for bad in ["0.0.0.0", "::1", "host", "10.0.0.2(rw)"] {
            assert!(p(Some(bad)).is_err(), "{bad}");
        }
    }

    /// The format the bash implementation wrote.
    #[test]
    fn cache_format() {
        let net = Net {
            bind: Ipv4Addr::new(10, 0, 0, 2),
            client: Ipv4Addr::new(10, 0, 0, 3),
        };
        assert_eq!(
            parse_cache("CACHED_BIND=10.0.0.2\nCACHED_CLIENT=10.0.0.3\n"),
            Some(net)
        );
        assert_eq!(parse_cache("CACHED_BIND=10.0.0.2\n"), None);
    }

    #[test]
    fn usable_paths() {
        assert!(Net::LOCAL.usable());
        // TEST-NET-1: never ours.
        let gone = Ipv4Addr::new(192, 0, 2, 250);
        assert!(!Net {
            bind: gone,
            client: gone
        }
        .usable());
        assert!(!Net {
            client: Ipv4Addr::UNSPECIFIED,
            ..Net::LOCAL
        }
        .usable());
    }
}
