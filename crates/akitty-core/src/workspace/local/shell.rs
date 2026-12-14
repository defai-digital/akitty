//! Recheck the actual shell process and directory in addition to the shell's
//! untrusted OSC prompt observations. A foreground TUI can emit those too.
use crate::session::Session;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

const UNAVAILABLE: &str = "Cannot verify the workspace shell and its foreground process.";

pub(super) struct Shell {
    pid: u32,
    started: (u64, u64),
    executable: PathBuf,
    pub device: u64,
}

#[derive(PartialEq)]
pub(super) struct Directory {
    device: u32,
    inode: u64,
    pub path: String,
}

fn info(pid: u32) -> Result<libc::proc_bsdinfo, String> {
    // SAFETY: proc_bsdinfo is plain integer and byte storage.
    let mut value: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = size_of_val(&value) as i32;
    // SAFETY: the flavor matches the writable buffer and its size.
    if unsafe { libc::proc_pidinfo(pid as i32, libc::PROC_PIDTBSDINFO, 0, (&raw mut value).cast(), size) }
        != size
        || value.pbi_pid != pid
    {
        return Err(UNAVAILABLE.into());
    }
    Ok(value)
}

impl Shell {
    pub fn new(session: &Session, executable: &Path) -> Result<Self, String> {
        let pid = session.shell_pid.ok_or(UNAVAILABLE)?;
        let device = session.workspace_terminal().ok_or(UNAVAILABLE)?;
        let current = info(pid)?;
        let executable = executable.canonicalize().map_err(|_| UNAVAILABLE)?;
        Ok(Self { pid, started: (current.pbi_start_tvsec, current.pbi_start_tvusec), device, executable })
    }

    pub fn foreground_directory(&self) -> Result<Directory, String> {
        let current = info(self.pid)?;
        if self.started != (current.pbi_start_tvsec, current.pbi_start_tvusec)
            || u64::from(current.e_tdev) != self.device
            || current.e_tpgid != self.pid
            || current.pbi_pgid != self.pid
        {
            return Err("The workspace shell must be the foreground process.".into());
        }
        let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: path is writable for its entire reported length.
        let count = unsafe { libc::proc_pidpath(self.pid as i32, path.as_mut_ptr().cast(), path.len() as u32) };
        if count <= 0 || OsStr::from_bytes(&path[..count as usize]) != self.executable.as_os_str() {
            return Err(UNAVAILABLE.into());
        }
        // SAFETY: proc_vnodepathinfo is plain integer and byte storage.
        let mut value: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
        let size = size_of_val(&value) as i32;
        // SAFETY: the flavor matches the writable buffer and its size.
        if unsafe {
            libc::proc_pidinfo(self.pid as i32, libc::PROC_PIDVNODEPATHINFO, 0, (&raw mut value).cast(), size)
        } != size
        {
            return Err(UNAVAILABLE.into());
        }
        let cwd = value.pvi_cdir;
        let bytes = cwd.vip_path.as_flattened();
        let end = bytes.iter().position(|&b| b == 0).ok_or(UNAVAILABLE)?;
        let path =
            String::from_utf8(bytes[..end].iter().map(|&b| b as u8).collect()).map_err(|_| UNAVAILABLE)?;
        if !path.starts_with('/') || path.chars().any(char::is_control) {
            return Err("Workspace shell directory cannot be displayed safely.".into());
        }
        Ok(Directory { device: cwd.vip_vi.vi_stat.vst_dev, inode: cwd.vip_vi.vi_stat.vst_ino, path })
    }
}
