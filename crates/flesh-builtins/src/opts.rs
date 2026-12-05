use std::collections::HashMap;
use std::rc::Rc;

use flesh_exec::Shell;

use crate::usage;
use crate::vars::shell_quote;

pub fn getopts(sh: &mut Shell, args: &[String]) -> i32 {
    let start = if args.get(1).map(String::as_str) == Some("--") { 2 } else { 1 };
    if args.len() < start + 2 {
        return usage(sh, "getopts", "usage: getopts optstring name [arg...]");
    }
    let optstring = args[start].as_str();
    let name = args[start + 1].clone();
    let params: Vec<String> = if args.len() > start + 2 { args[start + 2..].to_vec() } else { sh.positional.clone() };
    let silent = optstring.starts_with(':');
    let opterr = !silent && sh.get_var("OPTERR").as_deref() != Some("0");
    let spec = optstring.trim_start_matches(':');

    let optind_text = sh.get_var("OPTIND").unwrap_or_default();
    if optind_text != sh.getopts_optind {
        sh.getopts_pos = 0;
    }
    let mut optind: usize = optind_text.trim().parse().unwrap_or(1).max(1);

    let finish = |sh: &mut Shell, optind: usize| {
        sh.getopts_pos = 0;
        let _ = sh.set_var(&name, "?");
        let _ = sh.unset_var("OPTARG");
        let _ = sh.set_var("OPTIND", &optind.to_string());
        sh.getopts_optind = optind.to_string();
        1
    };

    if sh.getopts_pos == 0 {
        let Some(arg) = params.get(optind - 1) else { return finish(sh, optind) };
        if arg == "--" {
            return finish(sh, optind + 1);
        }
        if !arg.starts_with('-') || arg == "-" {
            return finish(sh, optind);
        }
        sh.getopts_pos = 1;
    }
    let Some(raw_arg) = params.get(optind - 1) else {
        return finish(sh, optind);
    };
    let arg: Vec<char> = raw_arg.chars().collect();
    let Some(&c) = arg.get(sh.getopts_pos) else {
        return finish(sh, optind);
    };
    sh.getopts_pos += 1;
    let at_end = sh.getopts_pos >= arg.len();

    let mut result = c.to_string();
    let mut optarg: Option<String> = None;
    let known = c != ':' && spec.contains(c);
    let takes_arg = known && spec.chars().skip_while(|&x| x != c).nth(1) == Some(':');
    if !known {
        if silent {
            optarg = Some(c.to_string());
        } else if opterr {
            sh.error(&format!("getopts: illegal option -- {}", c));
        }
        result = "?".into();
    } else if takes_arg {
        if !at_end {
            optarg = Some(arg[sh.getopts_pos..].iter().collect());
            sh.getopts_pos = arg.len();
        } else if let Some(next) = params.get(optind) {
            optarg = Some(next.clone());
            optind += 1;
        } else if silent {
            optarg = Some(c.to_string());
            result = ":".into();
        } else {
            if opterr {
                sh.error(&format!("getopts: option requires an argument -- {}", c));
            }
            result = "?".into();
        }
    }
    if sh.getopts_pos >= arg.len() {
        optind += 1;
        sh.getopts_pos = 0;
    }
    let _ = sh.set_var(&name, &result);
    match optarg {
        Some(v) => {
            let _ = sh.set_var("OPTARG", &v);
        }
        None => {
            let _ = sh.unset_var("OPTARG");
        }
    }
    let _ = sh.set_var("OPTIND", &optind.to_string());
    sh.getopts_optind = optind.to_string();
    0
}

pub fn alias(sh: &mut Shell, args: &[String]) -> i32 {
    if args.len() == 1 {
        let mut names: Vec<(&String, &String)> = sh.aliases.iter().collect();
        names.sort();
        let out: String = names.iter().map(|(k, v)| format!("{}={}\n", k, shell_quote(v))).collect();
        sh.out(&out);
        return 0;
    }
    let mut st = 0;
    let mut out = String::new();
    for a in &args[1..] {
        match a.split_once('=') {
            Some((name, value)) if !name.is_empty() => {
                Rc::make_mut(&mut sh.aliases).insert(name.to_string(), value.to_string());
            }
            _ => match sh.aliases.get(a.as_str()) {
                Some(v) => out.push_str(&format!("{}={}\n", a, shell_quote(v))),
                None => {
                    sh.error(&format!("alias: {}: not found", a));
                    st = 1;
                }
            },
        }
    }
    sh.out(&out);
    st
}

pub fn unalias(sh: &mut Shell, args: &[String]) -> i32 {
    if args.get(1).map(String::as_str) == Some("-a") {
        sh.aliases = Rc::new(HashMap::new());
        return 0;
    }
    let mut st = 0;
    for a in &args[1..] {
        if Rc::make_mut(&mut sh.aliases).remove(a.as_str()).is_none() {
            sh.error(&format!("unalias: {}: not found", a));
            st = 1;
        }
    }
    st
}


/// `shopt [-pqsu] [-o] [name...]`, as in bash: lists, queries, sets (-s)
/// or unsets (-u) shell options. With -o the names are `set -o` ones.
pub fn shopt(sh: &mut Shell, args: &[String]) -> i32 {
    let (mut print, mut quiet, mut set, mut unset, mut seto) = (false, false, false, false, false);
    let mut i = 1;
    while let Some(a) = args.get(i) {
        if a == "--" {
            i += 1;
            break;
        }
        if !a.starts_with('-') || a == "-" {
            break;
        }
        for c in a[1..].chars() {
            match c {
                'p' => print = true,
                'q' => quiet = true,
                's' => set = true,
                'u' => unset = true,
                'o' => seto = true,
                _ => return usage(sh, "shopt", &format!("-{}: invalid option\nshopt: usage: shopt [-pqsu] [-o] [optname ...]", c)),
            }
        }
        i += 1;
    }
    if set && unset {
        return usage(sh, "shopt", "cannot set and unset shell options simultaneously");
    }
    let names: Vec<String> = args[i..].to_vec();
    let get = |sh: &Shell, n: &str| if seto { sh.opts.get(n) } else { sh.opts.shopt_get(n) };
    let all: Vec<String> = if seto {
        flesh_exec::OPTION_NAMES.iter().map(|(n, _)| n.to_string()).collect()
    } else {
        let mut v: Vec<String> = flesh_exec::SHOPT_NAMES
            .iter()
            .map(|n| n.to_string())
            .chain(flesh_exec::SHOPT_COMPAT.iter().map(|(n, _)| n.to_string()))
            .collect();
        v.sort();
        v
    };
    let line = |n: &str, on: bool, as_cmd: bool| {
        if as_cmd {
            if seto {
                format!("set {}o {}\n", if on { '-' } else { '+' }, n)
            } else {
                format!("shopt {} {}\n", if on { "-s" } else { "-u" }, n)
            }
        } else {
            format!("{:<15}\t{}\n", n, if on { "on" } else { "off" })
        }
    };

    if (set || unset) && !names.is_empty() {
        let mut st = 0;
        for n in &names {
            let ok = if seto {
                sh.opts.get(n).is_some() && sh.opts.set(n, set)
            } else {
                sh.opts.shopt_set(n, set)
            };
            if !ok {
                sh.error(&format!("shopt: {}: invalid shell option name", n));
                st = 1;
            }
        }
        return st;
    }

    let mut out = String::new();
    let mut st = 0;
    if names.is_empty() {
        for n in &all {
            let on = get(sh, n).unwrap_or(false);
            // -s and -u alone list the options that are on or off.
            if (set && !on) || (unset && on) {
                continue;
            }
            out.push_str(&line(n, on, print));
        }
    } else {
        for n in &names {
            match get(sh, n) {
                Some(on) => {
                    if !on {
                        st = 1;
                    }
                    out.push_str(&line(n, on, print));
                }
                None => {
                    if !quiet {
                        sh.error(&format!("shopt: {}: invalid shell option name", n));
                    }
                    st = 1;
                }
            }
        }
    }
    if !quiet {
        sh.out(&out);
    }
    st
}
