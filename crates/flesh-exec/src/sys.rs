//! Thin wrappers over the system calls the shell needs. Kept in one place
//! so that the rest of the code never touches raw libc.

use std::ffi::CString;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};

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
    let bytes: Vec<u8> = crate::bytes::encode(s).into_iter().take_while(|&b| b != 0).collect();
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

// Signal handlers may only touch async-signal-safe state, so they just
// raise a flag; the shell runs the trap later, between commands.
static PENDING: [AtomicBool; 65] = [const { AtomicBool::new(false) }; 65];

extern "C" fn flag_handler(sig: i32) {
    if let Some(f) = PENDING.get(sig as usize) {
        f.store(true, Ordering::SeqCst);
    }
}

pub fn catch_signal(sig: i32) {
    set_signal(sig, flag_handler as *const () as libc::sighandler_t);
}

/// Signals received since the last call, in numeric order.
pub fn take_pending() -> Vec<i32> {
    (1..PENDING.len()).filter(|&s| PENDING[s].swap(false, Ordering::SeqCst)).map(|s| s as i32).collect()
}

/// Returns true if `sig` is pending, clearing its flag.
pub fn take_sig(sig: i32) -> bool {
    PENDING.get(sig as usize).is_some_and(|f| f.swap(false, Ordering::SeqCst))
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

pub const SIGNALS: &[(&str, i32)] = &[
    ("HUP", libc::SIGHUP),
    ("INT", libc::SIGINT),
    ("QUIT", libc::SIGQUIT),
    ("ILL", libc::SIGILL),
    ("TRAP", libc::SIGTRAP),
    ("ABRT", libc::SIGABRT),
    ("BUS", libc::SIGBUS),
    ("FPE", libc::SIGFPE),
    ("KILL", libc::SIGKILL),
    ("USR1", libc::SIGUSR1),
    ("SEGV", libc::SIGSEGV),
    ("USR2", libc::SIGUSR2),
    ("PIPE", libc::SIGPIPE),
    ("ALRM", libc::SIGALRM),
    ("TERM", libc::SIGTERM),
    ("CHLD", libc::SIGCHLD),
    ("CONT", libc::SIGCONT),
    ("STOP", libc::SIGSTOP),
    ("TSTP", libc::SIGTSTP),
    ("TTIN", libc::SIGTTIN),
    ("TTOU", libc::SIGTTOU),
    ("URG", libc::SIGURG),
    ("XCPU", libc::SIGXCPU),
    ("XFSZ", libc::SIGXFSZ),
    ("VTALRM", libc::SIGVTALRM),
    ("PROF", libc::SIGPROF),
    ("WINCH", libc::SIGWINCH),
    ("IO", libc::SIGIO),
    ("PWR", libc::SIGPWR),
    ("SYS", libc::SIGSYS),
];

/// The realtime signal range, when the system has one.
pub fn realtime_range() -> Option<(i32, i32)> {
    #[cfg(target_os = "linux")]
    {
        Some((libc::SIGRTMIN(), libc::SIGRTMAX()))
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

/// Accepts `TERM`, `SIGTERM`, `term`, `15`, and realtime signals as
/// `RTMIN`, `RTMIN+3`, `RTMAX-2` (with or without `SIG`).
pub fn signal_number(name: &str) -> Option<i32> {
    if let Ok(n) = name.parse::<i32>() {
        let max = realtime_range().map_or(64, |(_, hi)| hi);
        return (0..=max).contains(&n).then_some(n);
    }
    let upper = name.to_ascii_uppercase();
    let bare = upper.strip_prefix("SIG").unwrap_or(&upper);
    if let Some((lo, hi)) = realtime_range() {
        let off = |s: &str| if s.is_empty() { Some(0) } else { s.parse::<i32>().ok() };
        if let Some(rest) = bare.strip_prefix("RTMIN") {
            let k = if rest.is_empty() { 0 } else { off(rest.strip_prefix('+')?)? };
            return (lo + k <= hi).then_some(lo + k);
        }
        if let Some(rest) = bare.strip_prefix("RTMAX") {
            let k = if rest.is_empty() { 0 } else { off(rest.strip_prefix('-')?)? };
            return (hi - k >= lo).then_some(hi - k);
        }
    }
    #[cfg(target_os = "linux")]
    if bare == "STKFLT" {
        return Some(libc::SIGSTKFLT);
    }
    SIGNALS.iter().find(|(s, _)| *s == bare).map(|(_, n)| *n)
}

/// A signal's name without `SIG`, realtime ones the way bash names them:
/// the lower half counts up from RTMIN, the upper half down from RTMAX.
pub fn signal_name(n: i32) -> Option<String> {
    if let Some(s) = SIGNALS.iter().find(|(_, x)| *x == n).map(|(s, _)| *s) {
        return Some(s.to_string());
    }
    #[cfg(target_os = "linux")]
    if n == libc::SIGSTKFLT {
        return Some("STKFLT".into());
    }
    let (lo, hi) = realtime_range()?;
    if !(lo..=hi).contains(&n) {
        return None;
    }
    Some(if n == lo {
        "RTMIN".into()
    } else if n == hi {
        "RTMAX".into()
    } else if n - lo <= (hi - lo) / 2 {
        format!("RTMIN+{}", n - lo)
    } else {
        format!("RTMAX-{}", hi - n)
    })
}

/// Every signal with its number, in number order, realtime ones included.
pub fn all_signals() -> Vec<(String, i32)> {
    let mut v: Vec<(String, i32)> = SIGNALS.iter().map(|(s, n)| (s.to_string(), *n)).collect();
    #[cfg(target_os = "linux")]
    v.push(("STKFLT".into(), libc::SIGSTKFLT));
    if let Some((lo, hi)) = realtime_range() {
        for n in lo..=hi {
            if let Some(name) = signal_name(n) {
                v.push((name, n));
            }
        }
    }
    v.sort_by_key(|(_, n)| *n);
    v
}

/// Raw waitpid; None when there is nothing (more) to wait for.
pub fn waitpid_raw(pid: i32, flags: i32) -> Option<(i32, i32)> {
    let mut status = 0;
    loop {
        let r = unsafe { libc::waitpid(pid, &mut status, flags) };
        if r < 0 && errno() == libc::EINTR {
            continue;
        }
        if r <= 0 {
            return None;
        }
        return Some((r, status));
    }
}

pub fn kill(pid: i32, sig: i32) -> io::Result<()> {
    if unsafe { libc::kill(pid, sig) } < 0 {
        return Err(last_error());
    }
    Ok(())
}

pub fn setpgid(pid: i32, pgid: i32) {
    unsafe { libc::setpgid(pid, pgid) };
}

pub fn getpgrp() -> i32 {
    unsafe { libc::getpgrp() }
}

pub fn tcgetpgrp(fd: i32) -> i32 {
    unsafe { libc::tcgetpgrp(fd) }
}

pub fn tcsetpgrp(fd: i32, pgid: i32) {
    unsafe { libc::tcsetpgrp(fd, pgid) };
}

pub fn tcgetattr(fd: i32) -> Option<libc::termios> {
    unsafe {
        let mut t: libc::termios = std::mem::zeroed();
        (libc::tcgetattr(fd, &mut t) == 0).then_some(t)
    }
}

pub fn tcsetattr(fd: i32, t: &libc::termios) {
    unsafe { libc::tcsetattr(fd, libc::TCSADRAIN, t) };
}
