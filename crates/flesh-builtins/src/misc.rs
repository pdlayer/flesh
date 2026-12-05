use flesh_exec::Shell;

const KEYWORDS: &[&str] = &[
    "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!",
];

enum Kind {
    Keyword,
    Function,
    Special,
    Builtin,
    File(String),
}

fn classify(sh: &Shell, name: &str, skip_functions: bool) -> Option<Kind> {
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
    sh.find_in_path(name).filter(|p| !name.contains('/') || std::path::Path::new(p).exists()).map(Kind::File)
}

fn describe(name: &str, k: &Kind) -> String {
    match k {
        Kind::Keyword => format!("{} is a shell keyword", name),
        Kind::Function => format!("{} is a shell function", name),
        Kind::Special => format!("{} is a special shell builtin", name),
        Kind::Builtin => format!("{} is a shell builtin", name),
        Kind::File(p) => format!("{} is {}", name, p),
    }
}

pub fn type_(sh: &mut Shell, args: &[String]) -> i32 {
    let mut st = 0;
    for name in &args[1..] {
        match classify(sh, name, false) {
            Some(k) => {
                sh.out(&format!("{}\n", describe(name, &k)));
            }
            None => {
                sh.error(&format!("type: {}: not found", name));
                st = 1;
            }
        }
    }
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

pub fn wait(sh: &mut Shell, args: &[String]) -> i32 {
    if args.len() == 1 {
        sh.wait_all_jobs();
        return 0;
    }
    let mut st = 0;
    for a in &args[1..] {
        match a.parse::<i32>() {
            Ok(pid) => {
                st = sh.wait_job(pid).unwrap_or(127);
            }
            Err(_) => {
                sh.error(&format!("wait: {}: not a process id", a));
                st = 2;
            }
        }
    }
    st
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
