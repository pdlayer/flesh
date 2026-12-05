use flesh_exec::{describe_state, sys, JobState, Shell};

use crate::usage;

pub fn jobs(sh: &mut Shell, args: &[String]) -> i32 {
    let mut long = false;
    let mut pids_only = false;
    for a in &args[1..] {
        match a.as_str() {
            "-l" => long = true,
            "-p" => pids_only = true,
            _ => {}
        }
    }
    sh.reap_jobs();
    let n = sh.jobs.len();
    let mut out = String::new();
    for (i, j) in sh.jobs.iter().enumerate() {
        if pids_only {
            out.push_str(&format!("{}\n", j.pgid));
            continue;
        }
        let mark = if i + 1 == n {
            '+'
        } else if i + 2 == n {
            '-'
        } else {
            ' '
        };
        let pid = if long { format!("{} ", j.pgid) } else { String::new() };
        out.push_str(&format!("[{}]{} {}{:<24}{}\n", j.id, mark, pid, describe_state(j.state()), j.desc));
    }
    sh.out(&out);
    // Finished jobs are reported once, then forgotten.
    sh.jobs.retain(|j| !matches!(j.state(), JobState::Done(_)));
    0
}

fn resume(sh: &mut Shell, args: &[String], foreground: bool) -> i32 {
    let name = &args[0];
    if !sh.job_control() {
        return usage(sh, name, "no job control");
    }
    let spec = args.get(1).map(String::as_str).unwrap_or("%+");
    match sh.find_job(spec) {
        Ok(idx) => sh.continue_job(idx, foreground),
        Err(e) => {
            sh.error(&format!("{}: {}", name, e));
            1
        }
    }
}

pub fn fg(sh: &mut Shell, args: &[String]) -> i32 {
    resume(sh, args, true)
}

pub fn bg(sh: &mut Shell, args: &[String]) -> i32 {
    resume(sh, args, false)
}

pub fn kill(sh: &mut Shell, args: &[String]) -> i32 {
    let mut sig = libc::SIGTERM;
    let mut rest = &args[1..];
    match rest.first().map(String::as_str) {
        None => return usage(sh, "kill", "usage: kill [-s signal | -signal] pid | %job ..."),
        Some("-l") | Some("-L") => {
            if let Some(st) = rest.get(1).filter(|s| s.parse::<i32>().is_err()) {
                // `kill -l TERM` gives the number, as in bash.
                return match sys::signal_number(st) {
                    Some(n) => {
                        sh.out(&format!("{}\n", n));
                        0
                    }
                    None => usage(sh, "kill", &format!("{}: unknown signal", st)),
                };
            }
            if let Some(st) = rest.get(1) {
                // `kill -l $?` turns an exit status back into a name.
                let n: i32 = st.parse().unwrap_or(0);
                let n = if n > 128 { n - 128 } else { n };
                return match sys::signal_name(n) {
                    Some(name) => {
                        sh.out(&format!("{}\n", name));
                        0
                    }
                    None => usage(sh, "kill", &format!("{}: unknown signal", st)),
                };
            }
            let names: Vec<String> = sys::all_signals().into_iter().map(|(n, _)| n).collect();
            sh.out(&format!("{}\n", names.join(" ")));
            return 0;
        }
        Some("-s") | Some("-n") => {
            let Some(name) = rest.get(1) else { return usage(sh, "kill", "signal name expected") };
            match sys::signal_number(name) {
                Some(n) => sig = n,
                None => return usage(sh, "kill", &format!("{}: unknown signal", name)),
            }
            rest = &rest[2..];
        }
        Some("--") => rest = &rest[1..],
        Some(a) if a.starts_with('-') && a.len() > 1 && !a[1..].chars().all(|c| c.is_ascii_digit()) || a.starts_with('-') && a.len() > 1 && a[1..].parse::<i32>().is_ok_and(|n| n < 65) && rest.len() > 1 => {
            match sys::signal_number(&a[1..]) {
                Some(n) => sig = n,
                None => return usage(sh, "kill", &format!("{}: unknown signal", &a[1..])),
            }
            rest = &rest[1..];
        }
        _ => {}
    }
    if rest.is_empty() {
        return usage(sh, "kill", "process id expected");
    }
    let mut st = 0;
    for target in rest {
        let pids: Vec<i32> = if target.starts_with('%') {
            match sh.find_job(target) {
                Ok(i) => {
                    let j = &sh.jobs[i];
                    if sh.job_control() {
                        vec![-j.pgid]
                    } else {
                        j.procs.iter().map(|p| p.pid).collect()
                    }
                }
                Err(e) => {
                    sh.error(&format!("kill: {}", e));
                    st = 1;
                    continue;
                }
            }
        } else {
            match target.parse::<i32>() {
                Ok(p) => vec![p],
                Err(_) => {
                    sh.error(&format!("kill: {}: arguments must be process or job IDs", target));
                    st = 1;
                    continue;
                }
            }
        };
        let is_job = target.starts_with('%');
        for pid in pids {
            if let Err(e) = sys::kill(pid, sig) {
                sh.error(&format!("kill: ({}) - {}", pid, sys::strerror(&e)));
                st = 1;
            } else if is_job && !matches!(sig, libc::SIGCONT | libc::SIGSTOP | libc::SIGTSTP | libc::SIGTTIN | libc::SIGTTOU) {
                // A stopped job only sees the signal once it runs again;
                // without this `kill %1` would leave it frozen.
                let _ = sys::kill(pid, libc::SIGCONT);
            }
        }
    }
    st
}

pub fn wait(sh: &mut Shell, args: &[String]) -> i32 {
    if args.len() == 1 {
        sh.wait_all_jobs();
        return 0;
    }
    let mut st = 0;
    for a in &args[1..] {
        if a.starts_with('%') {
            st = match sh.find_job(a) {
                Ok(i) => sh.wait_job_index(i),
                Err(_) => 127,
            };
            continue;
        }
        match a.parse::<i32>() {
            Ok(pid) => st = sh.wait_pid_job(pid).unwrap_or(127),
            Err(_) => {
                sh.error(&format!("wait: {}: not a process id", a));
                st = 2;
            }
        }
    }
    st
}
