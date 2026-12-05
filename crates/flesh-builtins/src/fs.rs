use flesh_exec::{sys, Shell};

use crate::usage;

/// Resolves `.` and `..` textually, the way `cd` without -P does: going
/// up from a symlinked directory returns to where the user came from.
fn normalize(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for c in path.split('/') {
        match c {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            c => parts.push(c),
        }
    }
    format!("/{}", parts.join("/"))
}

pub fn cd(sh: &mut Shell, args: &[String]) -> i32 {
    let mut physical = false;
    let mut rest = &args[1..];
    while let Some(a) = rest.first() {
        match a.as_str() {
            "-P" => physical = true,
            "-L" => physical = false,
            "--" => {
                rest = &rest[1..];
                break;
            }
            _ => break,
        }
        rest = &rest[1..];
    }
    let mut print = false;
    let target = match rest.first().map(String::as_str) {
        None => match sh.get_var("HOME") {
            Some(h) if !h.is_empty() => h,
            _ => return usage(sh, "cd", "HOME not set"),
        },
        Some("-") => {
            print = true;
            match sh.get_var("OLDPWD") {
                Some(o) => o,
                None => return usage(sh, "cd", "OLDPWD not set"),
            }
        }
        Some(d) => d.to_string(),
    };
    let pwd = sh.get_var("PWD").unwrap_or_default();
    let mut candidates = Vec::new();
    let relative = !target.starts_with('/') && !target.starts_with("./") && !target.starts_with("../") && target != "." && target != "..";
    if relative {
        if let Some(cdpath) = sh.get_var("CDPATH") {
            for d in cdpath.split(':').filter(|d| !d.is_empty()) {
                candidates.push((format!("{}/{}", d, target), true));
            }
        }
    }
    candidates.push((target.clone(), false));
    for (cand, from_cdpath) in candidates {
        let logical = if cand.starts_with('/') { normalize(&cand) } else { normalize(&format!("{}/{}", pwd, cand)) };
        let dest = if physical { cand.clone() } else { logical.clone() };
        if std::env::set_current_dir(flesh_exec::bytes::to_path_buf(&dest)).is_ok() {
            let new_pwd = if physical {
                std::env::current_dir().map(|p| flesh_exec::bytes::decode_os(p.as_os_str())).unwrap_or(logical)
            } else {
                logical
            };
            let _ = sh.set_var("OLDPWD", &pwd);
            let _ = sh.set_var("PWD", &new_pwd);
            if print || from_cdpath {
                sh.out(&format!("{}\n", new_pwd));
            }
            return 0;
        }
    }
    let err = std::env::set_current_dir(flesh_exec::bytes::to_path_buf(&target)).unwrap_err();
    sh.error(&format!("cd: {}: {}", target, err.raw_os_error().map(|_| sys::strerror(&err)).unwrap_or_else(|| err.to_string())));
    1
}

pub fn pwd(sh: &mut Shell, args: &[String]) -> i32 {
    let physical = args[1..].iter().any(|a| a == "-P");
    let logical = sh.get_var("PWD").filter(|p| p.starts_with('/'));
    let path = match (physical, logical) {
        (false, Some(p)) => p,
        _ => match std::env::current_dir() {
            Ok(p) => flesh_exec::bytes::decode_os(p.as_os_str()),
            Err(e) => {
                sh.error(&format!("pwd: {}", e));
                return 1;
            }
        },
    };
    sh.out(&format!("{}\n", path));
    0
}

pub fn umask(sh: &mut Shell, args: &[String]) -> i32 {
    let symbolic = args.get(1).map(String::as_str) == Some("-S");
    let value = args[1..].iter().find(|a| a.as_str() != "-S");
    match value {
        None => {
            let cur = sys::umask(0);
            sys::umask(cur);
            if symbolic {
                let perm = |shift: u32| {
                    let bits = !cur >> shift & 7;
                    let mut s = String::new();
                    if bits & 4 != 0 {
                        s.push('r');
                    }
                    if bits & 2 != 0 {
                        s.push('w');
                    }
                    if bits & 1 != 0 {
                        s.push('x');
                    }
                    s
                };
                sh.out(&format!("u={},g={},o={}\n", perm(6), perm(3), perm(0)));
            } else {
                sh.out(&format!("{:04o}\n", cur));
            }
            0
        }
        Some(v) => match u32::from_str_radix(v, 8) {
            Ok(m) if m <= 0o777 => {
                sys::umask(m);
                0
            }
            _ => usage(sh, "umask", &format!("{}: only octal masks are supported for now", v)),
        },
    }
}
