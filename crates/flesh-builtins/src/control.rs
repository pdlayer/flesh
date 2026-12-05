use flesh_exec::{Flow, Shell};

use crate::usage;

pub fn colon(_: &mut Shell, _: &[String]) -> i32 {
    0
}

pub fn true_(_: &mut Shell, _: &[String]) -> i32 {
    0
}

pub fn false_(_: &mut Shell, _: &[String]) -> i32 {
    1
}

fn count_arg(sh: &Shell, args: &[String]) -> Result<u32, i32> {
    match args.get(1) {
        None => Ok(1),
        Some(a) => match a.parse::<u32>() {
            Ok(n) if n >= 1 => Ok(n),
            _ => Err(usage(sh, &args[0], &format!("{}: bad number", a))),
        },
    }
}

pub fn break_(sh: &mut Shell, args: &[String]) -> i32 {
    let n = match count_arg(sh, args) {
        Ok(n) => n,
        Err(st) => return st,
    };
    // Outside a loop this is a no-op, as in other shells.
    if sh.loop_depth > 0 {
        sh.flow = Flow::Break(n.min(sh.loop_depth));
    }
    0
}

pub fn continue_(sh: &mut Shell, args: &[String]) -> i32 {
    let n = match count_arg(sh, args) {
        Ok(n) => n,
        Err(st) => return st,
    };
    if sh.loop_depth > 0 {
        sh.flow = Flow::Continue(n.min(sh.loop_depth));
    }
    0
}

fn status_arg(sh: &Shell, args: &[String]) -> Result<i32, i32> {
    match args.get(1) {
        None => Ok(sh.status),
        Some(a) => match a.parse::<i64>() {
            Ok(n) => Ok((n & 0xff) as i32),
            Err(_) => Err(usage(sh, &args[0], &format!("{}: bad number", a))),
        },
    }
}

pub fn exit(sh: &mut Shell, args: &[String]) -> i32 {
    let st = match status_arg(sh, args) {
        Ok(n) => n,
        Err(st) => st,
    };
    sh.flow = Flow::Exit;
    sh.exit_status = st;
    st
}

pub fn return_(sh: &mut Shell, args: &[String]) -> i32 {
    let st = match status_arg(sh, args) {
        Ok(n) => n,
        Err(st) => return st,
    };
    if sh.func_depth == 0 && sh.source_depth == 0 {
        sh.error("return: can only be used in a function or sourced script");
        return 1;
    }
    sh.flow = Flow::Return;
    st
}

pub fn eval(sh: &mut Shell, args: &[String]) -> i32 {
    // bash accepts `--` before the text, as with any builtin.
    let start = if args.get(1).map(String::as_str) == Some("--") { 2 } else { 1 };
    let src = args[start..].join(" ");
    sh.run_source(&src)
}

pub fn dot(sh: &mut Shell, args: &[String]) -> i32 {
    let cmd = args[0].as_str();
    let start = if args.get(1).map(String::as_str) == Some("--") { 2 } else { 1 };
    let Some(name) = args.get(start) else {
        return usage(sh, cmd, "filename argument required");
    };
    // POSIX `.` searches PATH for names without a slash (not cwd).
    // bash `source` searches PATH first and falls back to cwd.
    let path = if name.contains('/') {
        Some(name.clone())
    } else {
        let p = sh.get_var("PATH").unwrap_or_default();
        p.split(':')
            .map(|d| format!("{}/{}", if d.is_empty() { "." } else { d }, name))
            .find(|f| std::path::Path::new(f).is_file())
            .or_else(|| {
                if cmd == "source" && std::path::Path::new(name).is_file() {
                    Some(name.clone())
                } else {
                    None
                }
            })
    };
    let Some(path) = path else {
        sh.error(&format!("{}: {}: not found", cmd, name));
        return 1;
    };
    let src = match std::fs::read(flesh_exec::bytes::to_path_buf(&path)) {
        Ok(b) => flesh_exec::bytes::decode(&b),
        Err(e) => {
            sh.error(&format!("{}: {}: {}", cmd, path, e.kind()));
            return 1;
        }
    };
    let extra_start = start + 1;
    let saved = if args.len() > extra_start { Some(std::mem::replace(&mut sh.positional, args[extra_start..].to_vec())) } else { None };
    sh.source_depth += 1;
    // With arrays on, BASH_SOURCE[0] names the file being read, as in bash
    // (bash-completion finds its completions directory through it). Only
    // the innermost file is kept, not bash's whole call stack.
    let saved_source = if sh.opts.arrays {
        let old = sh.var("BASH_SOURCE").cloned();
        let _ = sh.set_array("BASH_SOURCE", vec![(None, path.clone())], false);
        Some(old)
    } else {
        None
    };
    let st = sh.run_source(&src);
    if let Some(old) = saved_source {
        let _ = sh.unset_var("BASH_SOURCE");
        if let Some(v) = old {
            match &v.array {
                Some(flesh_exec::Array::Indexed(m)) => {
                    let _ = sh.set_array("BASH_SOURCE", m.values().map(|x| (None, x.clone())).collect(), false);
                }
                _ => {
                    if let Some(val) = &v.value {
                        let _ = sh.set_var("BASH_SOURCE", val);
                    }
                }
            }
        }
    }
    sh.source_depth -= 1;
    if let Some(p) = saved {
        sh.positional = p;
    }
    if sh.flow == Flow::Return {
        sh.flow = Flow::Normal;
    }
    st
}

pub fn exec(sh: &mut Shell, args: &[String]) -> i32 {
    let rest = if args.get(1).map(String::as_str) == Some("--") { &args[2..] } else { &args[1..] };
    if rest.is_empty() {
        return 0;
    }
    sh.exec_external(rest, &[], &[])
}
