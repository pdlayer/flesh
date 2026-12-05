use flesh_exec::{sys, Flow, Shell, TRAP_ERR};

use crate::vars::shell_quote;

fn name_of(sig: i32) -> String {
    if sig == 0 {
        "EXIT".into()
    } else if sig == TRAP_ERR {
        "ERR".into()
    } else {
        sys::signal_name(sig).map(String::from).unwrap_or_else(|| sig.to_string())
    }
}

fn parse_sig(s: &str) -> Option<i32> {
    if s == "0" || s.eq_ignore_ascii_case("EXIT") {
        return Some(0);
    }
    if s.eq_ignore_ascii_case("ERR") {
        return Some(TRAP_ERR);
    }
    sys::signal_number(s).filter(|&n| n > 0)
}

pub fn trap(sh: &mut Shell, args: &[String]) -> i32 {
    let mut rest = &args[1..];
    if rest.first().map(String::as_str) == Some("--") {
        rest = &rest[1..];
    }
    if rest.is_empty() || rest.first().map(String::as_str) == Some("-p") {
        let mut filter = if rest.first().map(String::as_str) == Some("-p") { &rest[1..] } else { &[] };
        if filter.first().map(String::as_str) == Some("--") {
            filter = &filter[1..];
        }
        let mut out = String::new();
        if filter.is_empty() {
            for (sig, action) in sh.traps_sorted() {
                out.push_str(&format!("trap -- {} {}\n", shell_quote(&action), name_of(sig)));
            }
        } else {
            let mut st = 0;
            let traps = sh.traps_sorted();
            for s in filter {
                match parse_sig(s) {
                    Some(n) => {
                        if let Some((_, action)) = traps.iter().find(|(sig, _)| *sig == n) {
                            out.push_str(&format!("trap -- {} {}\n", shell_quote(action), name_of(n)));
                        }
                    }
                    None => {
                        sh.error(&format!("trap: {}: bad trap", s));
                        st = 1;
                    }
                }
            }
            sh.out(&out);
            return st;
        }
        sh.out(&out);
        return 0;
    }
    if rest.first().map(String::as_str) == Some("-l") {
        let names: Vec<String> = sys::all_signals().into_iter().map(|(n, x)| format!("{}) {}", x, n)).collect();
        sh.out(&format!("{}\n", names.join("\n")));
        return 0;
    }
    // POSIX: if the first operand is a number, or there is only one operand
    // and it names a signal, reset those signals; otherwise the first operand
    // is the action (or `-` to reset).
    let (action, sigs) = if rest[0].parse::<u32>().is_ok() || (rest.len() == 1 && parse_sig(&rest[0]).is_some()) {
        (None, rest)
    } else if rest[0] == "-" {
        (None, &rest[1..])
    } else {
        (Some(rest[0].clone()), &rest[1..])
    };
    let mut st = 0;
    for s in sigs {
        match parse_sig(s) {
            Some(n) if n == libc::SIGKILL || n == libc::SIGSTOP => {
                sh.error(&format!("trap: {}: cannot be trapped", s));
                st = 1;
            }
            Some(n) => sh.set_trap(n, action.clone()),
            None => {
                sh.error(&format!("trap: {}: bad trap", s));
                st = 1;
            }
        }
    }
    if st != 0 && !sh.opts.interactive {
        sh.flow = Flow::Exit;
        sh.exit_status = st;
    }
    st
}
