//! Prompt strings: the familiar backslash escapes (`\u@\h \w \$`) and
//! then parameter expansion, which POSIX requires for PS1; and prompts
//! built from segments with the `prompt` builtin.

use std::collections::HashMap;

use flesh_exec::{sys, Segment, Shell};
use flesh_line::parse_style;

pub fn render(sh: &mut Shell, var: &str) -> String {
    let raw = sh.get_var(var).unwrap_or_default();
    // Strict POSIX mode keeps PS1 exactly as the standard defines it.
    let decoded = if sh.opts.posix { raw } else { decode(sh, &raw) };
    sh.expand_prompt(&decoded)
}

/// A prompt string given directly (such as the transient prompt), with
/// the same escapes and expansion as PS1.
pub fn render_text(sh: &mut Shell, raw: &str) -> String {
    let decoded = if sh.opts.posix { raw.to_string() } else { decode(sh, raw) };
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

/// Facts about the last command that segments show.
pub struct Ctx {
    pub duration_ms: u64,
}

fn default_style(name: &str) -> &'static str {
    match name {
        "cwd" => "blue,bold",
        "user" | "host" => "green",
        "status" => "red",
        "duration" => "yellow",
        "jobs" => "cyan",
        "time" => "brightblack",
        "git" => "magenta",
        "venv" => "cyan",
        _ => "none",
    }
}

/// Text from the environment can contain escape sequences; printed raw
/// they could rewrite the terminal.
fn clean(s: &str) -> String {
    s.chars().map(|c| if c.is_control() { '?' } else { c }).collect()
}

fn duration_text(ms: u64) -> String {
    let s = ms / 1000;
    if s >= 3600 {
        format!("{}h{:02}m", s / 3600, s % 3600 / 60)
    } else if s >= 60 {
        format!("{}m{:02}s", s / 60, s % 60)
    } else {
        format!("{}.{}s", s, ms % 1000 / 100)
    }
}

fn parse_secs(v: &str) -> u64 {
    let v = v.trim();
    let (num, mult) = if let Some(n) = v.strip_suffix("ms") {
        (n, 1)
    } else if let Some(n) = v.strip_suffix('m') {
        (n, 60_000)
    } else if let Some(n) = v.strip_suffix('s') {
        (n, 1000)
    } else {
        (v, 1000)
    };
    num.parse::<f64>().map(|n| (n * mult as f64) as u64).unwrap_or(2000)
}

/// The current branch, read straight from .git so the prompt never waits
/// for a git process.
pub fn git_branch(pwd: &str) -> Option<String> {
    let mut dir = std::path::PathBuf::from(pwd);
    loop {
        let dot = dir.join(".git");
        let gitdir = if dot.is_dir() {
            Some(dot)
        } else if dot.is_file() {
            // Worktrees and submodules: ".git" is a file pointing elsewhere.
            std::fs::read_to_string(&dot)
                .ok()
                .and_then(|t| t.strip_prefix("gitdir:").map(|p| dir.join(p.trim())))
        } else {
            None
        };
        if let Some(g) = gitdir {
            let head = std::fs::read_to_string(g.join("HEAD")).ok()?;
            let head = head.trim();
            return Some(match head.strip_prefix("ref: refs/heads/") {
                Some(b) => b.to_string(),
                None => head.chars().take(7).collect(),
            });
        }
        if !dir.pop() {
            return None;
        }
    }
}

/// Source run in the background to tell whether the work tree has
/// uncommitted changes; `git status` can take seconds in big repositories.
pub const GIT_DIRTY: &str = "git diff --quiet --ignore-submodules HEAD -- 2>/dev/null || echo '*'";

fn segment_text(sh: &Shell, seg: &Segment, cache: &HashMap<String, String>, ctx: &Ctx) -> String {
    match seg.name.as_str() {
        "cwd" => {
            let p = tilde_pwd(sh);
            match seg.option("depth").and_then(|d| d.parse::<usize>().ok()) {
                Some(n) if n > 0 && p.matches('/').count() > n => {
                    let parts: Vec<&str> = p.rsplitn(n + 1, '/').collect();
                    let mut keep: Vec<&str> = parts[..n].to_vec();
                    keep.reverse();
                    format!(".../{}", keep.join("/"))
                }
                _ => p,
            }
        }
        "user" => user(),
        "host" => hostname().split('.').next().unwrap_or("").to_string(),
        "char" => (if sys::geteuid() == 0 { "#" } else { "$" }).to_string(),
        "status" => match sh.status {
            0 => String::new(),
            st if st > 128 => sys::signal_name(st - 128).map(String::from).unwrap_or_else(|| st.to_string()),
            st => st.to_string(),
        },
        "duration" => {
            let min = seg.option("min").map(parse_secs).unwrap_or(2000);
            if ctx.duration_ms >= min && ctx.duration_ms > 0 {
                duration_text(ctx.duration_ms)
            } else {
                String::new()
            }
        }
        "jobs" => match sh.jobs.len() {
            0 => String::new(),
            1 => "1 job".into(),
            n => format!("{} jobs", n),
        },
        "time" => clock(seg.option("seconds").is_some()),
        "git" => {
            let pwd = sh.get_var("PWD").unwrap_or_default();
            match git_branch(&pwd) {
                Some(b) => {
                    let dirty = if seg.option("dirty").is_some() { cache.get("git:dirty").cloned().unwrap_or_default() } else { String::new() };
                    format!("{}{}", b, dirty)
                }
                None => String::new(),
            }
        }
        "venv" => sh
            .get_var("VIRTUAL_ENV")
            .and_then(|v| v.rsplit('/').next().map(String::from))
            .or_else(|| sh.get_var("CONDA_DEFAULT_ENV"))
            .unwrap_or_default(),
        custom => cache.get(custom).cloned().unwrap_or_default(),
    }
}

/// Renders one side of a segment prompt. Empty segments disappear along
/// with their separator.
pub fn render_segments(sh: &Shell, segs: &[Segment], cache: &HashMap<String, String>, ctx: &Ctx, trailing_space: bool) -> String {
    let mut parts = Vec::new();
    for seg in segs {
        let text = clean(&segment_text(sh, seg, cache, ctx));
        if text.is_empty() {
            continue;
        }
        let mut style = seg
            .option("color")
            .map(String::from)
            .or_else(|| sh.prompt.custom.get(&seg.name).map(|c| c.style.clone()).filter(|s| !s.is_empty()))
            .unwrap_or_else(|| default_style(&seg.name).to_string());
        // The prompt character turns red after a failed command unless the
        // user chose its colour.
        if seg.name == "char" && seg.option("color").is_none() && sh.status != 0 {
            style = "red".into();
        }
        let sgr = parse_style(&style).unwrap_or_default();
        parts.push(if sgr.is_empty() { text } else { format!("{}{}\x1b[0m", sgr, text) });
    }
    let mut out = parts.join(" ");
    if trailing_space && !out.is_empty() {
        out.push(' ');
    }
    out
}
