//! Prompt strings: the familiar backslash escapes (`\u@\h \w \$`) and
//! then parameter expansion, which POSIX requires for PS1.

use flesh_exec::{sys, Shell};

pub fn render(sh: &mut Shell, var: &str) -> String {
    let raw = sh.get_var(var).unwrap_or_default();
    // Strict POSIX mode keeps PS1 exactly as the standard defines it.
    let decoded = if sh.opts.posix { raw } else { decode(sh, &raw) };
    sh.expand_prompt(&decoded)
}

fn decode(sh: &Shell, raw: &str) -> String {
    let mut out = String::new();
    let mut it = raw.chars();
    while let Some(c) = it.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match it.next() {
            Some('u') => out.push_str(&user()),
            Some('h') => out.push_str(hostname().split('.').next().unwrap_or("")),
            Some('H') => out.push_str(&hostname()),
            Some('w') => out.push_str(&tilde_pwd(sh)),
            Some('W') => {
                let p = tilde_pwd(sh);
                let base = if p == "/" || p == "~" { p.as_str() } else { p.rsplit('/').next().unwrap_or("") };
                out.push_str(base);
            }
            Some('$') => out.push(if sys::geteuid() == 0 { '#' } else { '$' }),
            Some('n') => out.push('\n'),
            Some('t') => out.push_str(&clock(true)),
            Some('A') => out.push_str(&clock(false)),
            Some('j') => out.push_str(&sh.jobs.len().to_string()),
            Some('e') => out.push('\x1b'),
            Some('a') => out.push('\x07'),
            // bash marks invisible text with \[ \]; flesh measures escape
            // sequences itself, so the markers are simply dropped.
            Some('[') | Some(']') => {}
            Some('\\') => out.push('\\'),
            Some(o) => {
                out.push('\\');
                out.push(o);
            }
            None => out.push('\\'),
        }
    }
    out
}

fn user() -> String {
    if let Ok(u) = std::env::var("USER") {
        return u;
    }
    unsafe {
        let pw = libc::getpwuid(libc::geteuid());
        if pw.is_null() {
            return String::new();
        }
        std::ffi::CStr::from_ptr((*pw).pw_name).to_string_lossy().into_owned()
    }
}

fn hostname() -> String {
    let mut buf = [0u8; 256];
    unsafe {
        if libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) != 0 {
            return String::new();
        }
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    String::from_utf8_lossy(&buf[..end]).into_owned()
}

fn tilde_pwd(sh: &Shell) -> String {
    let pwd = sh.get_var("PWD").unwrap_or_default();
    match sh.get_var("HOME").filter(|h| !h.is_empty() && h != "/") {
        Some(h) if pwd == h => "~".into(),
        Some(h) if pwd.starts_with(&format!("{}/", h)) => format!("~{}", &pwd[h.len()..]),
        _ => pwd,
    }
}

fn clock(seconds: bool) -> String {
    unsafe {
        let now = libc::time(std::ptr::null_mut());
        let mut tm: libc::tm = std::mem::zeroed();
        libc::localtime_r(&now, &mut tm);
        if seconds {
            format!("{:02}:{:02}:{:02}", tm.tm_hour, tm.tm_min, tm.tm_sec)
        } else {
            format!("{:02}:{:02}", tm.tm_hour, tm.tm_min)
        }
    }
}
