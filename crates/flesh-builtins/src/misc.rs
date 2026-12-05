use flesh_exec::Shell;

const KEYWORDS: &[&str] = &[
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!",
];

enum Kind {
    Alias(String),
    Keyword,
    Function,
    Special,
    Builtin,
    File(String),
}

fn classify(sh: &Shell, name: &str, skip_functions: bool) -> Option<Kind> {
    if let Some(v) = sh.aliases.get(name) {
        return Some(Kind::Alias(v.clone()));
    }
    if KEYWORDS.contains(&name) {
        return Some(Kind::Keyword);
    }
    if let Some(b) = sh.builtin(name).filter(|b| b.special) {
        let _ = b;
        return Some(Kind::Special);
    }
    if !skip_functions && sh.has_function(name) {
        return Some(Kind::Function);
    }
    if sh.builtin(name).is_some() {
        return Some(Kind::Builtin);
    }
    sh.find_in_path(name).filter(|p| !name.contains('/') || flesh_exec::sys::is_executable(p)).map(Kind::File)
}

fn describe(name: &str, k: &Kind) -> String {
    match k {
        Kind::Alias(v) => format!("{} is an alias for {}", name, v),
        Kind::Keyword => format!("{} is a shell keyword", name),
        Kind::Function => format!("{} is a shell function", name),
        Kind::Special => format!("{} is a special shell builtin", name),
        Kind::Builtin => format!("{} is a shell builtin", name),
        Kind::File(p) => format!("{} is {}", name, p),
    }
}

/// `type [-afptP] name...`. The options are bash's: -t prints one word
/// (alias, keyword, function, builtin, file), -p the path when the name is
/// a file, -P the path from PATH even for builtins and functions, -f skips
/// functions, -a also lists the file behind a builtin or function.
pub fn type_(sh: &mut Shell, args: &[String]) -> i32 {
    let (mut word, mut path, mut force_path, mut all, mut no_func) = (false, false, false, false, false);
    let mut i = 1;
    while let Some(a) = args.get(i) {
        if a == "--" {
            i += 1;
            break;
        }
        if !a.starts_with('-') || a.len() == 1 {
            break;
        }
        for c in a[1..].chars() {
            match c {
                't' => word = true,
                'p' => path = true,
                'P' => force_path = true,
                'a' => all = true,
                'f' => no_func = true,
                _ => {
                    sh.error(&format!("type: -{}: invalid option\ntype: usage: type [-afptP] name [name ...]", c));
                    return 2;
                }
            }
        }
        i += 1;
    }
    let in_path = |sh: &Shell, name: &str| {
        sh.find_in_path(name).filter(|p| crate::sys_is_executable(p) && (!name.contains('/') || std::path::Path::new(p).is_file()))
    };
    let mut st = 0;
    let mut out = String::new();
    for name in &args[i..] {
        if force_path {
            match in_path(sh, name) {
                Some(p) => out.push_str(&format!("{}\n", p)),
                None => st = 1,
            }
            continue;
        }
        let Some(k) = classify(sh, name, no_func) else {
            if !word && !path {
                sh.error(&format!("type: {}: not found", name));
            }
            st = 1;
            continue;
        };
        if word {
            let w = match k {
                Kind::Alias(_) => "alias",
                Kind::Keyword => "keyword",
                Kind::Function => "function",
                Kind::Special | Kind::Builtin => "builtin",
                Kind::File(_) => "file",
            };
            out.push_str(&format!("{}\n", w));
        } else if path {
            if let Kind::File(p) = &k {
                out.push_str(&format!("{}\n", p));
            }
        } else {
            out.push_str(&format!("{}\n", describe(name, &k)));
            if all && !matches!(k, Kind::File(_)) {
                if let Some(p) = in_path(sh, name) {
                    out.push_str(&format!("{}\n", describe(name, &Kind::File(p))));
                }
            }
        }
    }
    sh.out(&out);
    st
}

pub fn command(sh: &mut Shell, args: &[String]) -> i32 {
    let mut rest = &args[1..];
    let mut mode = None;
    while let Some(a) = rest.first() {
        match a.as_str() {
            "-v" => mode = Some('v'),
            "-V" => mode = Some('V'),
            // -p (default PATH) is accepted; flesh already falls back to a
            // standard PATH when none is set.
            "-p" => {}
            "--" => {
                rest = &rest[1..];
                break;
            }
            _ => break,
        }
        rest = &rest[1..];
    }
    if rest.is_empty() {
        return 0;
    }
    match mode {
        Some(m) => {
            let mut st = 0;
            for name in rest {
                match classify(sh, name, false) {
                    Some(k) => {
                        let line = match (m, &k) {
                            ('v', Kind::File(p)) => p.clone(),
                            ('v', Kind::Alias(v)) => format!("alias {}={}", name, crate::vars::shell_quote(v)),
                            ('v', _) => name.clone(),
                            _ => describe(name, &k),
                        };
                        sh.out(&format!("{}\n", line));
                    }
                    None => {
                        if m == 'V' {
                            sh.error(&format!("command: {}: not found", name));
                        }
                        st = 1;
                    }
                }
            }
            st
        }
        None => sh.run_command_no_functions(rest),
    }
}

pub fn times(sh: &mut Shell, _: &[String]) -> i32 {
    fn fmt(tv: libc::timeval) -> String {
        let secs = tv.tv_sec as f64 + tv.tv_usec as f64 / 1e6;
        format!("{}m{:.3}s", (secs / 60.0) as u64, secs % 60.0)
    }
    let mut me: libc::rusage = unsafe { std::mem::zeroed() };
    let mut kids: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe {
        libc::getrusage(libc::RUSAGE_SELF, &mut me);
        libc::getrusage(libc::RUSAGE_CHILDREN, &mut kids);
    }
    sh.out(&format!(
        "{} {}\n{} {}\n",
        fmt(me.ru_utime),
        fmt(me.ru_stime),
        fmt(kids.ru_utime),
        fmt(kids.ru_stime)
    ));
    0
}
