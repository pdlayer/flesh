use flesh_exec::Shell;
use flesh_line::{parse_style, ROLE_NAMES};

use crate::usage;
use crate::vars::shell_quote;

/// `color` lists the highlight styles, `color role style` changes one,
/// `color role` shows it and `color -r role` puts the default back.
pub fn color(sh: &mut Shell, args: &[String]) -> i32 {
    let current = |sh: &Shell, name: &str, default: &str| sh.colors.get(name).cloned().unwrap_or_else(|| default.to_string());
    match args.len() {
        1 => {
            let mut out = String::new();
            for (name, _, default) in ROLE_NAMES {
                out.push_str(&format!("color {} {}\n", name, shell_quote(&current(sh, name, default))));
            }
            sh.out(&out);
            0
        }
        _ if args[1] == "-r" => {
            for name in &args[2..] {
                sh.colors.remove(name);
            }
            0
        }
        2 => match ROLE_NAMES.iter().find(|(n, _, _)| *n == args[1]) {
            Some((name, _, default)) => {
                sh.out(&format!("color {} {}\n", name, shell_quote(&current(sh, name, default))));
                0
            }
            None => unknown_role(sh, &args[1]),
        },
        _ => {
            if !ROLE_NAMES.iter().any(|(n, _, _)| *n == args[1]) {
                return unknown_role(sh, &args[1]);
            }
            let spec = args[2..].join(",");
            match parse_style(&spec) {
                Ok(_) => {
                    sh.colors.insert(args[1].clone(), spec);
                    0
                }
                Err(e) => usage(sh, "color", &e),
            }
        }
    }
}

fn unknown_role(sh: &Shell, role: &str) -> i32 {
    let names: Vec<&str> = ROLE_NAMES.iter().map(|(n, _, _)| *n).collect();
    usage(sh, "color", &format!("{}: unknown role (one of: {})", role, names.join(", ")))
}
