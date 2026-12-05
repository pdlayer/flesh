//! bash's `declare`/`typeset` and `local` (on with `set -o arrays`,
//! `assoc` or `local`, or all with `set -o bash`).

use flesh_exec::{Array, Shell};

use crate::usage;

fn quote(s: &str) -> String {
    format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\"").replace('$', "\\$").replace('`', "\\`"))
}

/// One variable the way `declare -p` shows it, readable back by bash.
fn describe(sh: &Shell, name: &str) -> Option<String> {
    let v = sh.var_raw(name)?;
    let mut flags = String::new();
    match &v.array {
        Some(Array::Indexed(_)) => flags.push('a'),
        Some(Array::Assoc(_)) => flags.push('A'),
        None => {}
    }
    if v.integer {
        flags.push('i');
    }
    if v.lower {
        flags.push('l');
    }
    if v.nameref {
        flags.push('n');
    }
    if v.readonly {
        flags.push('r');
    }
    if v.upper {
        flags.push('u');
    }
    if v.exported {
        flags.push('x');
    }
    let flags = if flags.is_empty() { "--".to_string() } else { format!("-{}", flags) };
    Some(match &v.array {
        Some(Array::Indexed(m)) => {
            let items: Vec<String> = m.iter().map(|(k, v)| format!("[{}]={}", k, quote(v))).collect();
            format!("declare {} {}=({})", flags, name, items.join(" "))
        }
        Some(Array::Assoc(m)) => {
            let items: Vec<String> = m.iter().map(|(k, v)| format!("[{}]={}", quote(k), quote(v))).collect();
            format!("declare {} {}=({})", flags, name, items.join(" "))
        }
        None => match &v.value {
            Some(val) => format!("declare {} {}={}", flags, name, quote(val)),
            None => format!("declare {} {}", flags, name),
        },
    })
}

fn run(sh: &mut Shell, args: &[String], force_local: bool) -> i32 {
    let cmd = args[0].as_str();
    let (mut indexed, mut assoc, mut readonly, mut global, mut print, mut funcs) =
        (false, false, false, false, false, false);
    let mut export: Option<bool> = None;
    let mut func_names_only = false;
    let (mut attr_i, mut attr_l, mut attr_u): (Option<bool>, Option<bool>, Option<bool>) = (None, None, None);
    let mut attr_n: Option<bool> = None;
    let mut names = Vec::new();
    let mut options_done = false;
    for a in &args[1..] {
        if !options_done && a == "--" {
            options_done = true;
            continue;
        }
        if !options_done && (a.starts_with('-') || a.starts_with('+')) && a.len() > 1 {
            let on = a.starts_with('-');
            for c in a[1..].chars() {
                match c {
                    'a' => {
                        if !on {
                            return usage(sh, cmd, "+a: cannot destroy array variables this way");
                        }
                        indexed = true;
                    }
                    'A' => {
                        if !on {
                            return usage(sh, cmd, "+A: cannot destroy array variables this way");
                        }
                        assoc = true;
                    }
                    'r' => {
                        if !on {
                            return usage(sh, cmd, "+r: cannot remove readonly attribute");
                        }
                        readonly = true;
                    }
                    'x' => export = Some(on),
                    'g' => global = true,
                    'p' => print = true,
                    'f' => funcs = true,
                    'F' => {
                        funcs = true;
                        func_names_only = true;
                    }
                    'i' => attr_i = Some(on),
                    'l' => {
                        attr_l = Some(on);
                        if on {
                            attr_u = None;
                        }
                    }
                    'u' => {
                        attr_u = Some(on);
                        if on {
                            attr_l = None;
                        }
                    }
                    'n' => attr_n = Some(on),
                    // -t (function tracing) is accepted and ignored.
                    't' => {}
                    other => return usage(sh, cmd, &format!("-{}: invalid option", other)),
                }
            }
            continue;
        }
        options_done = true;
        names.push(a.clone());
    }
    if assoc && !sh.opts.assoc && !sh.opts.arrays {
        return usage(sh, cmd, "-A needs `set -o assoc` (or `set -o bash`)");
    }
    if funcs {
        // -F prints names only, as bash does; -f prints each definition as
        // it was written (bash reformats it; flesh keeps the original text).
        let mut out = String::new();
        let mut st = 0;
        let defined = sh.function_names();
        for n in &names {
            if !defined.contains(n) {
                st = 1;
            }
        }
        for f in defined {
            if names.is_empty() || names.contains(&f) {
                if func_names_only {
                    if names.is_empty() {
                        out.push_str(&format!("declare -f {}\n", f));
                    } else {
                        out.push_str(&format!("{}\n", f));
                    }
                } else {
                    out.push_str(&format!("{}\n", sh.function_source(&f).unwrap_or_default()));
                }
            }
        }
        sh.out(&out);
        return st;
    }
    if print || names.is_empty() {
        let filter_matches = |v: &flesh_exec::Var| -> bool {
            if indexed && !matches!(v.array, Some(Array::Indexed(_))) {
                return false;
            }
            if assoc && !matches!(v.array, Some(Array::Assoc(_))) {
                return false;
            }
            if readonly && !v.readonly {
                return false;
            }
            if export == Some(true) && !v.exported {
                return false;
            }
            if attr_i == Some(true) && !v.integer {
                return false;
            }
            if attr_l == Some(true) && !v.lower {
                return false;
            }
            if attr_u == Some(true) && !v.upper {
                return false;
            }
            if attr_n == Some(true) && !v.nameref {
                return false;
            }
            true
        };
        let list: Vec<String> = if names.is_empty() {
            if force_local {
                let mut locals = sh.local_frame_names().unwrap_or_default();
                locals.sort();
                locals.into_iter().filter(|k| sh.var_raw(k).is_some_and(filter_matches)).collect()
            } else {
                sh.vars_sorted().into_iter().filter(|(_, v)| filter_matches(v)).map(|(k, _)| k.clone()).collect()
            }
        } else {
            names.clone()
        };
        let mut out = String::new();
        let mut st = 0;
        for n in list {
            match describe(sh, &n) {
                Some(line) => {
                    out.push_str(&line);
                    out.push('\n');
                }
                None => {
                    sh.error(&format!("{}: {}: not found", cmd, n));
                    st = 1;
                }
            }
        }
        sh.out(&out);
        return st;
    }
    let make_local = force_local || (sh.in_function() && !global);
    let mut st = 0;
    for spec in names {
        let (name, append, value) = match spec.split_once('=') {
            Some((lhs, v)) => match lhs.strip_suffix('+') {
                Some(n) => (n.to_string(), true, Some(v.to_string())),
                None => (lhs.to_string(), false, Some(v.to_string())),
            },
            None => (spec.clone(), false, None),
        };
        if !flesh_syntax::is_name(&name) {
            sh.error(&format!("{}: `{}': not a valid identifier", cmd, spec));
            st = 1;
            continue;
        }
        if make_local {
            if let Err(e) = sh.make_local(&name) {
                sh.error(&e.0);
                return 1;
            }
        }
        if indexed || assoc {
            if let Err(e) = sh.declare_array(&name, assoc) {
                sh.error(&format!("{}: {}", cmd, e.0));
                st = 1;
                continue;
            }
        }
        if let Some(on) = attr_n {
            // The reference itself: its value is the name it points to.
            if let Err(e) = sh.set_nameref(&name, value.as_deref(), on) {
                sh.error(&format!("{}: {}", cmd, e.0));
                st = 1;
                continue;
            }
            match export {
                Some(true) => sh.export_var(&name),
                Some(false) => sh.unexport_var(&name),
                None => {}
            }
            if readonly {
                sh.set_readonly(&name);
            }
            continue;
        }
        if attr_i.is_some() || attr_l.is_some() || attr_u.is_some() {
            sh.set_attrs(&name, attr_i, attr_l, attr_u);
        }
        if let Some(v) = value {
            let v = if append && sh.is_integer(&name) {
                format!("({})+({})", sh.get_var(&name).filter(|x| !x.is_empty()).unwrap_or_else(|| "0".into()), v)
            } else if append {
                format!("{}{}", sh.get_var(&name).unwrap_or_default(), v)
            } else {
                v
            };
            if let Err(e) = sh.set_var(&name, &v) {
                sh.error(&format!("{}: {}", cmd, e.0));
                st = 1;
                continue;
            }
        }
        match export {
            Some(true) => sh.export_var(&name),
            Some(false) => sh.unexport_var(&name),
            None => {}
        }
        if readonly {
            sh.set_readonly(&name);
        }
    }
    st
}

pub fn declare(sh: &mut Shell, args: &[String]) -> i32 {
    run(sh, args, false)
}

pub fn local(sh: &mut Shell, args: &[String]) -> i32 {
    if !sh.in_function() {
        sh.error("local: can only be used in a function");
        return 1;
    }
    run(sh, args, true)
}
