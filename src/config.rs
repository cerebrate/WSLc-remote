//! Settings from the environment, and where the real `wslc.exe` and the
//! patched unfsd live.

use std::env;
use std::ffi::OsString;
use std::net::Ipv4Addr;
use std::path::PathBuf;

use crate::net::parse_setting;
use crate::paths::{is_executable, which};
use crate::ui::Result;

/// The address bridges listen on, and shares wherever the runtime VM reaches
/// this distro there through WSL localhost forwarding (see `net`).
pub const LOOPBACK: Ipv4Addr = Ipv4Addr::LOCALHOST;

/// The patched UNFS3 server install.sh builds next to `wslc`. A stock unfsd is
/// never picked up: it empties existing files that Linux 6.12+ NFS clients
/// open with O_CREAT (`>>`, lock files, ...).
pub const UNFSD_NAME: &str = "wslc-remote-unfsd";

const DEFAULT_WSLC: &str = "/mnt/c/Program Files/WSL/wslc.exe";
const DEFAULT_BASE_PORT: u16 = 12049;
/// Shares use ports BASE..=BASE+PORT_RANGE-1.
pub const PORT_RANGE: u16 = 128;

pub struct Config {
    /// The real wslc CLI.
    pub wslc: PathBuf,
    /// The unfsd to use: a path, or a name looked up on PATH.
    pub unfsd: PathBuf,
    /// `unfsd` came from WSLC_REMOTE_UNFSD.
    pub unfsd_from_env: bool,
    pub state_dir: PathBuf,
    base_port: Option<String>,
    addr: Option<String>,
    client: Option<String>,
}

fn var(name: &str) -> Option<OsString> {
    env::var_os(name).filter(|v| !v.is_empty())
}

impl Config {
    pub fn from_env() -> Result<Config> {
        let self_exe = env::current_exe().ok();

        // wslc-remote installs itself as `wslc`, so a bare `wslc` would resolve back
        // to us. Only ever look for `wslc.exe`, and refuse a WSLC that points at us.
        let wslc = match var("WSLC") {
            None => which("wslc.exe".as_ref()).unwrap_or_else(|| PathBuf::from(DEFAULT_WSLC)),
            Some(v) => {
                let v = PathBuf::from(v);
                let target = which(&v).and_then(|t| t.canonicalize().ok());
                let me = self_exe.as_ref().and_then(|p| p.canonicalize().ok());
                if let (Some(t), Some(me)) = (target, me) {
                    if t == me {
                        crate::bail!(
                            "$WSLC points back at wslc-remote itself ({}). Set WSLC to the real wslc.exe, e.g. {DEFAULT_WSLC}",
                            me.display()
                        );
                    }
                }
                v
            }
        };

        let (unfsd, unfsd_from_env) = match var("WSLC_REMOTE_UNFSD") {
            Some(v) => (PathBuf::from(v), true),
            None => {
                let beside = self_exe
                    .and_then(|p| p.canonicalize().ok())
                    .and_then(|p| Some(p.parent()?.join(UNFSD_NAME)))
                    .filter(|p| is_executable(p));
                (beside.unwrap_or_else(|| PathBuf::from(UNFSD_NAME)), false)
            }
        };

        let state_dir = var("WSLC_REMOTE_STATE")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                PathBuf::from(env::var_os("HOME").unwrap_or_default())
                    .join(".local/state/wslc-remote")
            });

        let text = |name| var(name).map(|v| v.to_string_lossy().into_owned());
        Ok(Config {
            wslc,
            unfsd,
            unfsd_from_env,
            state_dir,
            base_port: text("WSLC_REMOTE_BASE_PORT"),
            addr: text("WSLC_REMOTE_ADDR"),
            client: text("WSLC_REMOTE_CLIENT"),
        })
    }

    /// First port for NFS servers. Checked only when a server is started, so a
    /// bad value doesn't break plain passthrough commands.
    pub fn base_port(&self) -> Result<u16> {
        let Some(raw) = &self.base_port else {
            return Ok(DEFAULT_BASE_PORT);
        };
        match raw.parse::<u16>() {
            Ok(p) if p > 0 && p.checked_add(PORT_RANGE - 1).is_some() => Ok(p),
            _ => crate::bail!(
                "WSLC_REMOTE_BASE_PORT must be a TCP port number (it uses that port and the next {})",
                PORT_RANGE - 1
            ),
        }
    }

    /// The address NFS servers must listen on (WSLC_REMOTE_ADDR), or None to
    /// detect one. Like `base_port`, checked only when it is needed.
    pub fn addr(&self) -> Result<Option<Ipv4Addr>> {
        parse_setting("WSLC_REMOTE_ADDR", self.addr.as_deref())
    }

    /// The client NFS exports admit when `addr` is set (WSLC_REMOTE_CLIENT),
    /// or None to detect it.
    pub fn client(&self) -> Result<Option<Ipv4Addr>> {
        parse_setting("WSLC_REMOTE_CLIENT", self.client.as_deref())
    }

    pub fn base_port_display(&self) -> String {
        self.base_port
            .clone()
            .unwrap_or_else(|| DEFAULT_BASE_PORT.to_string())
    }

    /// The unfsd binary, if it exists.
    pub fn unfsd_path(&self) -> Option<PathBuf> {
        which(&self.unfsd)
    }

    pub fn unfsd_missing(&self) -> String {
        let first = if self.unfsd_from_env {
            format!(
                "userspace NFS server '{}' (WSLC_REMOTE_UNFSD) not found.",
                self.unfsd.display()
            )
        } else {
            format!("userspace NFS server '{UNFSD_NAME}' not found (next to wslc or on PATH).")
        };
        format!(
            "{first}\n  Re-run wslc-remote's install.sh to build it (from the .deb: sudo wslc-build-unfsd). A distro or stock unfsd won't do:\n  it empties existing files the container opens to append or create."
        )
    }

    pub fn wslg_dir(&self) -> PathBuf {
        self.state_dir.join("wslg")
    }
}
