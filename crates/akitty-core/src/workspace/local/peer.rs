//! The account owns the socket, but only the signed app may open a governed
//! terminal or its control channel. Bind to a kernel audit token, not a PID
//! supplied by a client or a path that can be swapped after validation.
use std::ffi::c_void;
use std::os::fd::RawFd;
use std::ptr::{null, null_mut};

pub(super) type Token = [u32; 8];
type Ref = *const c_void;

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRelease(object: Ref);
    fn CFDataCreate(allocator: Ref, bytes: *const u8, length: isize) -> Ref;
    fn CFDictionaryCreate(
        allocator: Ref,
        keys: *const Ref,
        values: *const Ref,
        count: isize,
        key_callbacks: Ref,
        value_callbacks: Ref,
    ) -> Ref;
    fn CFStringCreateWithBytes(
        allocator: Ref,
        bytes: *const u8,
        length: isize,
        encoding: u32,
        external: u8,
    ) -> Ref;
}

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    static kSecGuestAttributeAudit: Ref;
    fn SecCodeCopyGuestWithAttributes(host: Ref, attributes: Ref, flags: u32, guest: *mut Ref) -> i32;
    fn SecRequirementCreateWithString(text: Ref, flags: u32, requirement: *mut Ref) -> i32;
    fn SecCodeCheckValidity(code: Ref, flags: u32, requirement: Ref) -> i32;
}

struct Owned(Ref);
impl Drop for Owned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: each Owned holds exactly one Create/Copy reference.
            unsafe { CFRelease(self.0) };
        }
    }
}

// Match the app's Developer ID designated requirement, including across
// updates. The CLI companion and a relay are deliberately different peers.
const APP: &[u8] = br#"identifier "com.defai.akitty" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = N5ZUZDUJS6"#;

fn matches(token: &Token, requirement_text: &[u8]) -> bool {
    // SAFETY: the CF constructors copy their byte slices. The dictionary uses
    // borrowed, pointer-identical keys/values that outlive the guest lookup.
    // Both Security output slots are initialized and retained until validation.
    unsafe {
        let data = Owned(CFDataCreate(null(), token.as_ptr().cast(), size_of::<Token>() as isize));
        let text = Owned(CFStringCreateWithBytes(
            null(),
            requirement_text.as_ptr(),
            requirement_text.len() as isize,
            0x08000100,
            0,
        ));
        if data.0.is_null() || text.0.is_null() {
            return false;
        }
        let attributes =
            Owned(CFDictionaryCreate(null(), &kSecGuestAttributeAudit, &data.0, 1, null(), null()));
        let mut guest = Owned(null_mut());
        let mut requirement = Owned(null_mut());
        !attributes.0.is_null()
            && SecCodeCopyGuestWithAttributes(null(), attributes.0, 0, &mut guest.0) == 0
            && !guest.0.is_null()
            && SecRequirementCreateWithString(text.0, 0, &mut requirement.0) == 0
            && !requirement.0.is_null()
            && SecCodeCheckValidity(guest.0, 0, requirement.0) == 0
    }
}

fn peer_token(fd: RawFd) -> Result<Token, String> {
    let mut token = Token::default();
    let mut len = size_of::<Token>() as libc::socklen_t;
    // SAFETY: the socket is borrowed from the current connection, the buffer
    // matches Darwin's audit_token_t and the kernel reports the actual size.
    if unsafe {
        libc::getsockopt(fd, libc::SOL_LOCAL, libc::LOCAL_PEERTOKEN, token.as_mut_ptr().cast(), &mut len)
    } != 0
        || len as usize != size_of::<Token>()
    {
        return Err("Workspace client credentials are unavailable.".into());
    }
    Ok(token)
}

pub(super) fn authenticate(fd: RawFd) -> Result<Token, String> {
    let token = peer_token(fd)?;
    // Only the parent that directly launched an isolated debug fixture can run
    // the integration tests. This branch is absent from the release helper.
    #[cfg(debug_assertions)]
    if std::env::var_os("AKITTY_WORKSPACE_DIR").is_some()
        && std::env::var("AKITTY_WORKSPACE_TEST_PARENT").as_deref() == Ok("1")
        && token[5] > 1
        // SAFETY: getppid takes no arguments and has no memory effects.
        && token[5] == unsafe { libc::getppid() } as u32
    {
        return Ok(token);
    }
    if !matches(&token, APP) {
        return Err("Local workspace approval requires the signed AkiTTY app.".into());
    }
    Ok(token)
}

#[cfg(test)]
mod tests {
    use super::super::TimedFd;
    use super::*;
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixListener;
    use std::process::{Command, Stdio};

    #[test]
    fn live_socket_guest_must_match_the_specific_signing_requirement() {
        let path = format!("/tmp/akitty-peer-{}", super::super::random_id().unwrap());
        let listener = UnixListener::bind(&path).unwrap();
        listener.set_nonblocking(true).unwrap();
        let mut child =
            Command::new("/usr/bin/nc").args(["-U", "-w", "5", &path]).stdin(Stdio::piped()).spawn().unwrap();
        let peer = TimedFd::new(listener.as_raw_fd(), std::time::Duration::from_secs(5))
            .wait_ready(libc::POLLIN)
            .and_then(|_| listener.accept());
        std::fs::remove_file(path).unwrap();
        let (socket, _) = peer.unwrap();
        let token = peer_token(socket.as_raw_fd()).unwrap();
        let apple_client = matches(&token, br#"identifier "com.apple.nc" and anchor apple"#);
        let app = matches(&token, APP);
        let _ = child.kill();
        child.wait().unwrap();
        assert!(apple_client);
        assert!(!app);
        assert!(!matches(&token, br#"identifier "com.apple.nc" and anchor apple"#));
    }
}
