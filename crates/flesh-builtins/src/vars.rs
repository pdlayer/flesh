use flesh_exec::{Flow, Options, Shell, OPTION_NAMES};

use crate::usage;

/// Quotes a value so it can be read back by the shell.
pub fn shell_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn assign_args(sh: &mut Shell, args: &[String], mark: fn(&mut Shell, &str), prefix: &str, show: fn(&flesh_exec::Var) -> bool) -> i32 {
    let mut i = 1;
    let mut unexport = false;
    while let Some(a) = args.get(i) {
        if a == "--" {
            i += 1;
            break;
        }
        if a == "-p" {
            i += 1;
            continue;
        }
        if prefix == "export" && a == "-n" {
            unexport = true;
            i += 1;
            continue;
        }
        break;
    }
    let rest = &args[i..];
    if rest.is_empty() {
        let mut out = String::new();
        for (k, v) in sh.vars_sorted() {
            if show(v) {
                match &v.value {
                    Some(val) => out.push_str(&format!("{} {}={}\n", prefix, k, shell_quote(val))),
                    None => out.push_str(&format!("{} {}\n", prefix, k)),
                }
            }
        }
        sh.out(&out);
        return 0;
    }
    let mut st = 0;
    for a in rest {
        let (name, value) = match a.split_once('=') {
            Some((n, v)) => (n, Some(v)),
            None => (a.as_str(), None),
        };
        if !flesh_syntax::is_name(name) {
            sh.error(&format!("{}: {}: bad variable name", &args[0], name));
            st = 1;
            continue;
        }
        if let Some(v) = value {
            if let Err(e) = sh.set_var(name, v) {
                sh.error(&e.0);
                st = 1;
                continue;
            }
        }
        if unexport {
            sh.unexport_var(name);
        } else {
            mark(sh, name);
        }
    }
    st
}

pub fn export(sh: &mut Shell, args: &[String]) -> i32 {
    assign_args(sh, args, |s, n| s.export_var(n), "export", |v| v.exported)
}

pub fn readonly(sh: &mut Shell, args: &[String]) -> i32 {
    assign_args(sh, args, |s, n| s.set_readonly(n), "readonly", |v| v.readonly)
}

pub fn unset(sh: &mut Shell, args: &[String]) -> i32 {
    let mut functions = false;
    let mut refs = false;
    let mut st = 0;
    let mut names = &args[1..];
    while let Some(a) = names.first() {
        match a.as_str() {
            "-f" => functions = true,
            "-v" => functions = false,
            "-n" => refs = true,
            "--" => {
                names = &names[1..];
                break;
            }
            _ => break,
        }
        names = &names[1..];
    }
    for n in names {
        if functions {
            sh.unset_function(n);
        } else if refs {
            if let Err(e) = sh.unset_ref(n) {
                sh.error(&format!("unset: {}", e.0));
                st = 1;
            }
        } else if let Some((name, rest)) = n.split_once('[').filter(|_| n.ends_with(']') && sh.is_array(n.split('[').next().unwrap_or(""))) {
            let key = &rest[..rest.len() - 1];
            if key == "@" || key == "*" {
                let _ = sh.unset_var(name);
                continue;
            }
            let key = if sh.is_assoc(name) {
                key.to_string()
            } else {
                match flesh_exec::eval_arith(sh, key) {
                    Ok(v) => v.to_string(),
                    Err(e) => {
                        sh.error(&format!("unset: {}: {}", n, e));
                        st = 1;
                        continue;
                    }
                }
            };
            sh.unset_element(name, &key);
        } else if !flesh_syntax::is_name(n) {
            sh.error(&format!("unset: {}: bad variable name", n));
            st = 1;
        } else if let Err(e) = sh.unset_scoped(n) {
            sh.error(&format!("unset: {}", e.0));
            st = 1;
        }
    }
    st
}

pub fn shift(sh: &mut Shell, args: &[String]) -> i32 {
    let n = match args.get(1).map(|a| a.parse::<usize>()) {
        None => 1,
        Some(Ok(n)) => n,
        Some(Err(_)) => return usage(sh, "shift", &format!("{}: bad number", args[1])),
    };
    if n > sh.positional.len() {
        sh.error(&format!("shift: can't shift that many"));
        return 1;
    }
    sh.positional.drain(..n);
    0
}

pub fn set(sh: &mut Shell, args: &[String]) -> i32 {
    if args.len() == 1 {
        let mut out = String::new();
        for (k, v) in sh.vars_sorted() {
            if let Some(val) = &v.value {
                out.push_str(&format!("{}={}\n", k, shell_quote(val)));
            }
        }
        sh.out(&out);
        return 0;
    }
    let mut i = 1;
    let mut new_positional: Option<Vec<String>> = None;
    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            new_positional = Some(args[i + 1..].to_vec());
            break;
        }
        let (on, body) = match a.chars().next() {
            Some('-') => (true, &a[1..]),
            Some('+') => (false, &a[1..]),
            _ => {
                new_positional = Some(args[i..].to_vec());
                break;
            }
        };
        if body.is_empty() {
            // A lone `-` ends options and turns off -x and -v (historical);
            // positional parameters are only replaced when operands follow.
            if on {
                sh.opts.xtrace = false;
                sh.opts.verbose = false;
                if i + 1 < args.len() {
                    new_positional = Some(args[i + 1..].to_vec());
                }
                break;
            }
            i += 1;
            continue;
        }
        for c in body.chars() {
            if c == 'o' {
                i += 1;
                match args.get(i) {
                    None => {
                        print_options(sh, on);
                        return 0;
                    }
                    Some(name) => {
                        if !sh.opts.set(name, on) {
                            return special_error(sh, &format!("set: {}: unknown option", name));
                        }
                    }
                }
            } else if let Some(name) = Options::name_of_flag(c) {
                sh.opts.set(name, on);
            } else {
                return special_error(sh, &format!("set: -{}: unknown option", c));
            }
        }
        i += 1;
    }
    if let Some(p) = new_positional {
        sh.positional = p;
    }
    0
}

fn special_error(sh: &mut Shell, msg: &str) -> i32 {
    sh.error(msg);
    if !sh.opts.interactive {
        sh.flow = Flow::Exit;
        sh.exit_status = 2;
    }
    2
}

fn print_options(sh: &Shell, human: bool) {
    let mut out = String::new();
    for (name, _) in OPTION_NAMES {
        let on = sh.opts.get(name).unwrap_or(false);
        if human {
            out.push_str(&format!("{:<12}{}\n", name, if on { "on" } else { "off" }));
        } else {
            out.push_str(&format!("set {}o {}\n", if on { '-' } else { '+' }, name));
        }
    }
    sh.out(&out);
}
