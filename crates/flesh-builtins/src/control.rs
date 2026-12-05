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
    let src = args[1..].join(" ");
    sh.status = 0;
    sh.run_source(&src)
}

pub fn dot(sh: &mut Shell, args: &[String]) -> i32 {
    let Some(name) = args.get(1) else {
        return usage(sh, ".", "filename argument required");
    };
    // POSIX searches PATH for names without a slash, not the current
    // directory: `. script` must not silently pick up a local file.
    let path = if name.contains('/') {
        Some(name.clone())
    } else {
        let p = sh.get_var("PATH").unwrap_or_default();
        p.split(':')
            .map(|d| format!("{}/{}", if d.is_empty() { "." } else { d }, name))
            .find(|f| std::path::Path::new(f).is_file())
    };
    let Some(path) = path else {
        sh.error(&format!(".: {}: not found", name));
        return 1;
    };
    let src = match std::fs::read(&path) {
        Ok(b) => String::from_utf8_lossy(&b).into_owned(),
        Err(e) => {
            sh.error(&format!(".: {}: {}", path, e.kind()));
            return 1;
        }
    };
    let saved = if args.len() > 2 { Some(std::mem::replace(&mut sh.positional, args[2..].to_vec())) } else { None };
    sh.source_depth += 1;
    sh.status = 0;
    let st = sh.run_source(&src);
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
    if args.len() == 1 {
        return 0;
    }
    sh.exec_external(&args[1..], &[], &[])
}
