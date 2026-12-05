//! `test` and `[`.

use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};

use flesh_exec::{sys, Shell};

pub fn bracket(sh: &mut Shell, args: &[String]) -> i32 {
    if args.last().map(String::as_str) != Some("]") {
        sh.error("[: missing ]");
        return 2;
    }
    run(sh, &args[1..args.len() - 1])
}

pub fn test(sh: &mut Shell, args: &[String]) -> i32 {
    run(sh, &args[1..])
}

fn run(sh: &Shell, args: &[String]) -> i32 {
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    // POSIX fixes the meaning of up to four arguments by count, which
    // keeps `[ "$x" = -n ]` and friends working whatever $x contains.
    let r = match args.len() {
        0 => Ok(false),
        1 => Ok(!args[0].is_empty()),
        2 if args[0] == "!" => Ok(args[1].is_empty()),
        2 => unary(args[0], args[1]),
        3 if is_binary(args[1]) => binary(args[0], args[1], args[2]),
        3 if args[0] == "!" => run_bool(&args[1..]).map(|v| !v),
        3 if args[0] == "(" && args[2] == ")" => Ok(!args[1].is_empty()),
        4 if args[0] == "!" => run_bool(&args[1..]).map(|v| !v),
        4 if args[0] == "(" && args[3] == ")" => run_bool(&args[1..3]),
        _ => {
            let mut p = Expr { args: &args, pos: 0 };
            p.or().and_then(|v| if p.pos == args.len() { Ok(v) } else { Err(format!("{}: unexpected argument", args[p.pos])) })
        }
    };
    match r {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(e) => {
            sh.error(&format!("test: {}", e));
            2
        }
    }
}

fn run_bool(args: &[&str]) -> Result<bool, String> {
    let owned: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    let sh = Shell::new();
    match run(&sh, &owned) {
        0 => Ok(true),
        1 => Ok(false),
        _ => Err("syntax error".into()),
    }
}

struct Expr<'a> {
    args: &'a [&'a str],
    pos: usize,
}

impl<'a> Expr<'a> {
    fn next(&mut self) -> Option<&'a str> {
        let a = self.args.get(self.pos).copied();
        self.pos += 1;
        a
    }

    fn peek(&self) -> Option<&'a str> {
        self.args.get(self.pos).copied()
    }

    fn or(&mut self) -> Result<bool, String> {
        let mut v = self.and()?;
        while self.peek() == Some("-o") {
            self.pos += 1;
            let r = self.and()?;
            v = v || r;
        }
        Ok(v)
    }

    fn and(&mut self) -> Result<bool, String> {
        let mut v = self.not()?;
        while self.peek() == Some("-a") {
            self.pos += 1;
            let r = self.not()?;
            v = v && r;
        }
        Ok(v)
    }

    fn not(&mut self) -> Result<bool, String> {
        if self.peek() == Some("!") {
            self.pos += 1;
            return self.not().map(|v| !v);
        }
        self.primary()
    }

    fn primary(&mut self) -> Result<bool, String> {
        let Some(a) = self.next() else { return Err("argument expected".into()) };
        if a == "(" {
            let v = self.or()?;
            if self.next() != Some(")") {
                return Err("missing ')'".into());
            }
            return Ok(v);
        }
        if let Some(op) = self.peek().filter(|o| is_binary(o)) {
            let op = op.to_string();
            self.pos += 1;
            let Some(b) = self.next() else { return Err(format!("{}: argument expected", op)) };
            return binary(a, &op, b);
        }
        if a.starts_with('-') && a.len() == 2 && self.peek().is_some() && is_unary(a) {
            let b = self.next().unwrap();
            return unary(a, b);
        }
        Ok(!a.is_empty())
    }
}

fn is_unary(op: &str) -> bool {
    matches!(op, "-b" | "-c" | "-d" | "-e" | "-f" | "-g" | "-h" | "-L" | "-n" | "-p" | "-r" | "-S" | "-s" | "-t" | "-u" | "-w" | "-x" | "-z" | "-k" | "-G" | "-O")
}

fn is_binary(op: &str) -> bool {
    matches!(op, "=" | "!=" | "-eq" | "-ne" | "-lt" | "-le" | "-gt" | "-ge" | "-nt" | "-ot" | "-ef" | "<" | ">")
}

fn access(path: &str, mode: i32) -> bool {
    let p = sys::cstr(path);
    unsafe { libc::access(p.as_ptr(), mode) == 0 }
}

fn unary(op: &str, a: &str) -> Result<bool, String> {
    let path = flesh_exec::bytes::to_path_buf(a);
    let meta = || std::fs::metadata(&path);
    Ok(match op {
        "-n" => !a.is_empty(),
        "-z" => a.is_empty(),
        "-e" => meta().is_ok(),
        "-f" => meta().map(|m| m.is_file()).unwrap_or(false),
        "-d" => meta().map(|m| m.is_dir()).unwrap_or(false),
        "-b" => meta().map(|m| m.file_type().is_block_device()).unwrap_or(false),
        "-c" => meta().map(|m| m.file_type().is_char_device()).unwrap_or(false),
        "-p" => meta().map(|m| m.file_type().is_fifo()).unwrap_or(false),
        "-S" => meta().map(|m| m.file_type().is_socket()).unwrap_or(false),
        "-h" | "-L" => std::fs::symlink_metadata(&path).map(|m| m.file_type().is_symlink()).unwrap_or(false),
        "-s" => meta().map(|m| m.len() > 0).unwrap_or(false),
        "-g" => meta().map(|m| m.permissions().mode() & 0o2000 != 0).unwrap_or(false),
        "-u" => meta().map(|m| m.permissions().mode() & 0o4000 != 0).unwrap_or(false),
        "-k" => meta().map(|m| m.permissions().mode() & 0o1000 != 0).unwrap_or(false),
        "-O" => meta().map(|m| m.uid() == sys::geteuid()).unwrap_or(false),
        "-G" => meta().map(|m| m.gid() == unsafe { libc::getegid() }).unwrap_or(false),
        "-r" => access(a, libc::R_OK),
        "-w" => access(a, libc::W_OK),
        "-x" => access(a, libc::X_OK),
        "-t" => {
            let fd: i32 = a.parse().map_err(|_| format!("{}: bad number", a))?;
            sys::isatty(fd)
        }
        _ => return Err(format!("{}: unknown operator", op)),
    })
}

fn int(s: &str) -> Result<i64, String> {
    s.trim().parse::<i64>().map_err(|_| format!("{}: integer expected", s))
}

fn binary(a: &str, op: &str, b: &str) -> Result<bool, String> {
    let mtime = |p: &str| std::fs::metadata(flesh_exec::bytes::to_path_buf(p)).ok().map(|m| (m.mtime(), m.mtime_nsec()));
    Ok(match op {
        "=" => a == b,
        "!=" => a != b,
        "<" => a < b,
        ">" => a > b,
        "-eq" => int(a)? == int(b)?,
        "-ne" => int(a)? != int(b)?,
        "-lt" => int(a)? < int(b)?,
        "-le" => int(a)? <= int(b)?,
        "-gt" => int(a)? > int(b)?,
        "-ge" => int(a)? >= int(b)?,
        "-nt" => match (mtime(a), mtime(b)) {
            (Some(x), Some(y)) => x > y,
            (Some(_), None) => true,
            _ => false,
        },
        "-ot" => match (mtime(a), mtime(b)) {
            (Some(x), Some(y)) => x < y,
            (None, Some(_)) => true,
            _ => false,
        },
        "-ef" => match (std::fs::metadata(flesh_exec::bytes::to_path_buf(a)), std::fs::metadata(flesh_exec::bytes::to_path_buf(b))) {
            (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
            _ => false,
        },
        _ => return Err(format!("{}: unknown operator", op)),
    })
}
