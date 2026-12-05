//! Thin wrappers over the system calls the shell needs. Kept in one place
//! so that the rest of the code never touches raw libc.

use std::ffi::CString;
use std::io;

pub fn last_error() -> io::Error {
    io::Error::last_os_error()
}

pub fn errno() -> i32 {
    last_error().raw_os_error().unwrap_or(0)
}

/// strerror text without Rust's " (os error N)" suffix, matching what
/// users are used to seeing from other shells.
pub fn strerror(e: &io::Error) -> String {
    match e.raw_os_error() {
        Some(n) => unsafe {
            let p = libc::strerror(n);
            std::ffi::CStr::from_ptr(p).to_string_lossy().into_owned()
        },
        None => e.to_string(),
    }
}

pub fn cstr(s: &str) -> CString {
    // Interior NULs cannot be passed to the kernel; truncating mirrors what
    // C shells end up doing with such strings.
    let bytes: Vec<u8> = s.bytes().take_while(|&b| b != 0).collect();
    CString::new(bytes).unwrap()
}

pub fn write_all(fd: i32, mut buf: &[u8]) -> io::Result<()> {
    while !buf.is_empty() {
        let n = unsafe { libc::write(fd, buf.as_ptr().cast(), buf.len()) };
        if n < 0 {
            let e = last_error();
            if e.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        buf = &buf[n as usize..];
    }
    Ok(())
}

pub fn read(fd: i32, buf: &mut [u8]) -> io::Result<usize> {
    let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
    if n < 0 {
        Err(last_error())
    } else {
        Ok(n as usize)
    }
}

pub fn read_to_end(fd: i32) -> Vec<u8> {
    let mut out = Vec::new();
    let mut buf = [0u8; 8192];
    loop {
        match read(fd, &mut buf) {
            Ok(0) => break,
            Ok(n) => out.extend_from_slice(&buf[..n]),
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    out
}

pub fn pipe() -> io::Result<(i32, i32)> {
    let mut fds = [0i32; 2];
    if unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } < 0 {
        return Err(last_error());
    }
    Ok((fds[0], fds[1]))
}

pub fn close(fd: i32) {
    unsafe { libc::close(fd) };
}

pub fn dup2(from: i32, to: i32) -> io::Result<()> {
    if unsafe { libc::dup2(from, to) } < 0 {
        return Err(last_error());
    }
    Ok(())
}

/// Duplicates `fd` to a descriptor >= 10 that is closed on exec, so saved
/// copies never leak into commands and never collide with fds 0-9 that
/// scripts use explicitly.
pub fn save_fd(fd: i32) -> Option<i32> {
    let n = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 10) };
    if n < 0 {
        None
    } else {
        Some(n)
    }
}

pub fn fd_is_open(fd: i32) -> bool {
    unsafe { libc::fcntl(fd, libc::F_GETFD) >= 0 }
}

pub fn open(path: &str, flags: i32) -> io::Result<i32> {
    let p = cstr(path);
    let fd = unsafe { libc::open(p.as_ptr(), flags | libc::O_CLOEXEC, 0o666) };
    if fd < 0 {
        return Err(last_error());
    }
    // The descriptor is about to be dup2'ed onto its target; only the copy
    // should survive exec.
    Ok(fd)
}

pub fn fork() -> io::Result<i32> {
    let pid = unsafe { libc::fork() };
    if pid < 0 {
        return Err(last_error());
    }
    Ok(pid)
}

pub fn getpid() -> i32 {
    unsafe { libc::getpid() }
}

pub fn getppid() -> i32 {
    unsafe { libc::getppid() }
}

pub fn exit(code: i32) -> ! {
    unsafe { libc::_exit(code & 0xff) }
}

/// Waits for a specific child and converts its status the way shells
/// report it: the exit code, or 128 + signal number.
pub fn wait_pid(pid: i32) -> i32 {
    let mut status = 0;
    loop {
        let r = unsafe { libc::waitpid(pid, &mut status, 0) };
        if r < 0 {
            if errno() == libc::EINTR {
                continue;
            }
            return 127;
        }
        return decode_status(status);
    }
}

/// Non-blocking reap of any finished child: (pid, status).
pub fn try_wait_any() -> Option<(i32, i32)> {
    let mut status = 0;
    let r = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
    if r > 0 {
        Some((r, decode_status(status)))
    } else {
        None
    }
}

pub fn decode_status(status: i32) -> i32 {
    if libc::WIFEXITED(status) {
        libc::WEXITSTATUS(status)
    } else if libc::WIFSIGNALED(status) {
        128 + libc::WTERMSIG(status)
    } else {
        0
    }
}

pub fn isatty(fd: i32) -> bool {
    unsafe { libc::isatty(fd) == 1 }
}

pub fn execve(path: &str, argv: &[String], env: &[String]) -> io::Error {
    let path = cstr(path);
    let argv: Vec<CString> = argv.iter().map(|s| cstr(s)).collect();
    let env: Vec<CString> = env.iter().map(|s| cstr(s)).collect();
    let mut argv_p: Vec<*const libc::c_char> = argv.iter().map(|s| s.as_ptr()).collect();
    argv_p.push(std::ptr::null());
    let mut env_p: Vec<*const libc::c_char> = env.iter().map(|s| s.as_ptr()).collect();
    env_p.push(std::ptr::null());
    unsafe { libc::execve(path.as_ptr(), argv_p.as_ptr(), env_p.as_ptr()) };
    last_error()
}

pub fn set_signal(sig: i32, handler: libc::sighandler_t) {
    unsafe {
        let mut sa: libc::sigaction = std::mem::zeroed();
        sa.sa_sigaction = handler;
        // No SA_RESTART: an interactive shell wants Ctrl+C to interrupt the
        // blocking read of the command line.
        sa.sa_flags = 0;
        libc::sigemptyset(&mut sa.sa_mask);
        libc::sigaction(sig, &sa, std::ptr::null_mut());
    }
}

extern "C" fn noop_handler(_: i32) {}

pub fn catch_signal(sig: i32) {
    set_signal(sig, noop_handler as *const () as libc::sighandler_t);
}

pub fn ignore_signal(sig: i32) {
    set_signal(sig, libc::SIG_IGN);
}

pub fn default_signal(sig: i32) {
    set_signal(sig, libc::SIG_DFL);
}

pub fn is_executable(path: &str) -> bool {
    let p = cstr(path);
    if unsafe { libc::access(p.as_ptr(), libc::X_OK) } != 0 {
        return false;
    }
    std::fs::metadata(path).map(|m| m.is_file()).unwrap_or(false)
}

pub fn umask(mask: u32) -> u32 {
    unsafe { libc::umask(mask as libc::mode_t) as u32 }
}

pub fn home_of(user: &str) -> Option<String> {
    let name = cstr(user);
    unsafe {
        let pw = libc::getpwnam(name.as_ptr());
        if pw.is_null() {
            return None;
        }
        Some(std::ffi::CStr::from_ptr((*pw).pw_dir).to_string_lossy().into_owned())
    }
}

pub fn geteuid() -> u32 {
    unsafe { libc::geteuid() }
}
