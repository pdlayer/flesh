//! Word expansion: tilde, parameters, command substitution, arithmetic,
//! field splitting, pathname expansion and quote removal.

use flesh_syntax::ast::*;

use crate::{arith, pattern, sys, Flow, Shell};

#[derive(Debug)]
pub struct ExpandError(pub String);

type Result<T> = std::result::Result<T, ExpandError>;

/// One expanded character with the facts later stages need: quoted
/// characters are never wildcards, and only characters produced by an
/// unquoted expansion may separate fields.
#[derive(Clone, Copy)]
struct Ch {
    c: char,
    quoted: bool,
    split: bool,
}

#[derive(Clone, Copy)]
enum Piece {
    Ch(Ch),
    /// Boundary between positional parameters in `$@`.
    Break,
    /// The field exists even if empty (e.g. `""`).
    Live,
}

#[derive(Default)]
struct Buf {
    pieces: Vec<Piece>,
}

impl Buf {
    fn push_str(&mut self, s: &str, quoted: bool, split: bool) {
        for c in s.chars() {
            self.pieces.push(Piece::Ch(Ch { c, quoted, split }));
        }
    }
}

impl Shell {
    /// Expands command words into fields.
    pub(crate) fn expand_words(&mut self, words: &[Word]) -> Result<Vec<String>> {
        let mut out = Vec::new();
        for w in words {
            out.extend(self.expand_fields(w)?);
        }
        Ok(out)
    }

    pub(crate) fn expand_fields(&mut self, w: &Word) -> Result<Vec<String>> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, true, &mut buf)?;
        let fields = self.split_fields(&buf.pieces);
        let mut out = Vec::new();
        for f in fields {
            let has_glob = !self.opts.noglob && f.iter().any(|ch| !ch.quoted && matches!(ch.c, '*' | '?' | '['));
            if has_glob {
                let pat = to_pattern(&f);
                let found = pattern::glob(&pat);
                if !found.is_empty() {
                    out.extend(found);
                    continue;
                }
            }
            out.push(f.iter().map(|ch| ch.c).collect());
        }
        Ok(out)
    }

    /// Expansion without field splitting or globbing: assignments,
    /// redirection targets, here-documents, `case` words.
    pub(crate) fn expand_string(&mut self, w: &Word) -> Result<String> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, true, &mut buf)?;
        Ok(join_pieces(&buf.pieces))
    }

    /// Expansion into a pattern: quoted characters are escaped so they
    /// match literally.
    pub(crate) fn expand_pattern(&mut self, w: &Word) -> Result<String> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, false, &mut buf)?;
        let chars: Vec<Ch> = buf
            .pieces
            .iter()
            .filter_map(|p| match p {
                Piece::Ch(c) => Some(*c),
                Piece::Break => Some(Ch { c: ' ', quoted: true, split: false }),
                Piece::Live => None,
            })
            .collect();
        Ok(to_pattern(&chars))
    }

    fn expand_parts(&mut self, parts: &[WordPart], quoted: bool, split_literals: bool, tilde: bool, buf: &mut Buf) -> Result<()> {
        for (i, part) in parts.iter().enumerate() {
            match part {
                WordPart::Literal(s) => {
                    let mut s = s.as_str();
                    if tilde && i == 0 && !quoted && s.starts_with('~') {
                        let end = s.find('/').unwrap_or(s.len());
                        let user = &s[1..end];
                        // `~user` must be the whole prefix; `~$x` is not expanded.
                        let whole_prefix = end < s.len() || parts.len() == 1;
                        let home = if !whole_prefix {
                            None
                        } else if user.is_empty() {
                            self.get_var("HOME")
                        } else {
                            sys::home_of(user)
                        };
                        if let Some(h) = home {
                            buf.push_str(&h, true, false);
                            s = &s[end..];
                        }
                    }
                    buf.push_str(s, quoted, split_literals && !quoted);
                }
                WordPart::Quoted(s) => {
                    buf.pieces.push(Piece::Live);
                    buf.push_str(s, true, false);
                }
                WordPart::DoubleQuoted(inner) => {
                    // "$@" with no parameters produces no field at all.
                    let lone_at = matches!(inner.as_slice(), [WordPart::Param(Param { name, op: ParamOp::Plain })] if name == "@");
                    if !(lone_at && self.positional.is_empty()) {
                        buf.pieces.push(Piece::Live);
                    }
                    self.expand_parts(inner, true, false, false, buf)?;
                }
                WordPart::Param(p) => self.expand_param(p, quoted, buf)?,
                WordPart::CommandSubst(prog) => {
                    let out = self.command_subst(prog);
                    buf.push_str(&out, quoted, !quoted);
                }
                WordPart::Arith(w) => {
                    let text = self.expand_string(w)?;
                    let v = arith::eval(self, &text).map_err(|e| ExpandError(format!("arithmetic: {}", e)))?;
                    buf.push_str(&v.to_string(), quoted, !quoted);
                }
            }
        }
        Ok(())
    }

    pub(crate) fn param_value(&self, name: &str) -> Option<String> {
        match name {
            "?" => Some(self.status.to_string()),
            "$" => Some(self.shell_pid.to_string()),
            "!" => self.last_bg.map(|p| p.to_string()),
            "#" => Some(self.positional.len().to_string()),
            "-" => Some(self.opts.flags()),
            "0" => Some(self.arg0.clone()),
            "@" | "*" => {
                if self.positional.is_empty() {
                    None
                } else {
                    Some(self.positional.join(" "))
                }
            }
            n if n.chars().all(|c| c.is_ascii_digit()) => {
                let i: usize = n.parse().ok()?;
                self.positional.get(i.checked_sub(1)?).cloned()
            }
            n => self.get_var(n),
        }
    }

    fn expand_param(&mut self, p: &Param, quoted: bool, buf: &mut Buf) -> Result<()> {
        if matches!(p.op, ParamOp::Plain) && (p.name == "@" || p.name == "*") {
            let params = self.positional.clone();
            if quoted && p.name == "*" {
                let sep = self.ifs().chars().next().map(String::from).unwrap_or_default();
                buf.push_str(&params.join(&sep), true, false);
                return Ok(());
            }
            for (i, a) in params.iter().enumerate() {
                if i > 0 {
                    buf.pieces.push(Piece::Break);
                }
                if quoted {
                    buf.pieces.push(Piece::Live);
                }
                buf.push_str(a, quoted, !quoted);
            }
            return Ok(());
        }
        let val = self.param_value(&p.name);
        let set = |null: bool| match &val {
            None => false,
            Some(v) => !(null && v.is_empty()),
        };
        let value = match &p.op {
            ParamOp::Plain => self.require(&p.name, val.clone())?,
            ParamOp::Length => {
                let v = self.require(&p.name, val.clone())?;
                v.chars().count().to_string()
            }
            ParamOp::Default { null, word } => {
                if set(*null) {
                    val.clone().unwrap_or_default()
                } else {
                    return self.expand_parts(&word.parts, quoted, !quoted, true, buf);
                }
            }
            ParamOp::Alternative { null, word } => {
                if set(*null) {
                    return self.expand_parts(&word.parts, quoted, !quoted, true, buf);
                }
                String::new()
            }
            ParamOp::Assign { null, word } => {
                if set(*null) {
                    val.clone().unwrap_or_default()
                } else {
                    if !flesh_syntax::is_name(&p.name) {
                        return Err(ExpandError(format!("{}: cannot assign in this way", p.name)));
                    }
                    let v = self.expand_string(word)?;
                    self.set_var(&p.name, &v).map_err(|e| ExpandError(e.0))?;
                    v
                }
            }
            ParamOp::Error { null, word } => {
                if set(*null) {
                    val.clone().unwrap_or_default()
                } else {
                    let msg = self.expand_string(word)?;
                    let msg = if msg.is_empty() { "parameter null or not set".to_string() } else { msg };
                    return Err(ExpandError(format!("{}: {}", p.name, msg)));
                }
            }
            ParamOp::TrimPrefix { longest, pattern } => {
                let v = self.require(&p.name, val.clone())?;
                let pat = self.expand_pattern(pattern)?;
                trim_prefix(&v, &pat, *longest)
            }
            ParamOp::TrimSuffix { longest, pattern } => {
                let v = self.require(&p.name, val.clone())?;
                let pat = self.expand_pattern(pattern)?;
                trim_suffix(&v, &pat, *longest)
            }
        };
        buf.push_str(&value, quoted, !quoted);
        Ok(())
    }

    fn require(&self, name: &str, v: Option<String>) -> Result<String> {
        match v {
            Some(v) => Ok(v),
            None if self.opts.nounset && name != "@" && name != "*" => Err(ExpandError(format!("{}: parameter not set", name))),
            None => Ok(String::new()),
        }
    }

    /// Runs source text in a subshell and returns its output, like `$(...)`.
    pub fn capture(&mut self, src: &str) -> String {
        match flesh_syntax::Parser::new(src).parse_all() {
            Ok(prog) => {
                let status = self.status;
                let out = self.command_subst(&prog);
                self.status = status;
                self.cmdsub_status = None;
                out
            }
            Err(_) => String::new(),
        }
    }

    /// Runs `src` in a child process and returns its standard output,
    /// without changing anything in this shell. Completion helpers run
    /// this way while the editor holds the shell; `timeout` seconds stop a
    /// helper that hangs from freezing the command line.
    pub fn capture_detached(&self, src: &str, timeout: u32) -> String {
        let Ok((r, w)) = sys::pipe() else { return String::new() };
        match sys::fork() {
            Ok(0) => {
                let mut child = self.clone();
                child.enter_child();
                unsafe { libc::alarm(timeout) };
                sys::close(r);
                if let Ok(null) = sys::open("/dev/null", libc::O_RDWR) {
                    let _ = sys::dup2(null, 0);
                    let _ = sys::dup2(null, 2);
                    sys::close(null);
                }
                let _ = sys::dup2(w, 1);
                sys::close(w);
                child.run_source(src);
                child.exit_child();
            }
            Ok(pid) => {
                sys::close(w);
                let out = sys::read_to_end(r);
                sys::close(r);
                sys::wait_pid(pid);
                let mut s = String::from_utf8_lossy(&out).into_owned();
                while s.ends_with('\n') {
                    s.pop();
                }
                s
            }
            Err(_) => {
                sys::close(r);
                sys::close(w);
                String::new()
            }
        }
    }

    /// Starts `src` in the background; when it finishes, one message
    /// `key US output RS` is written to `fd`. Messages stay under PIPE_BUF
    /// so several of them never interleave.
    pub fn spawn_capture(&mut self, src: &str, key: &str, fd: i32) -> bool {
        match sys::fork() {
            Ok(0) => {
                self.enter_child();
                // A prompt helper must never read the keyboard or print noise.
                if let Ok(null) = sys::open("/dev/null", libc::O_RDWR) {
                    let _ = sys::dup2(null, 0);
                    let _ = sys::dup2(null, 2);
                    sys::close(null);
                }
                let out = self.capture(src).replace(['\x1e', '\x1f'], "");
                let mut msg = format!("{}\x1f{}", key, out);
                while msg.len() > 3000 {
                    msg.pop();
                }
                msg.push('\x1e');
                let _ = sys::write_all(fd, msg.as_bytes());
                sys::exit(0);
            }
            Ok(_) => true,
            Err(_) => false,
        }
    }

    fn command_subst(&mut self, prog: &Program) -> String {
        let (r, w) = match sys::pipe() {
            Ok(p) => p,
            Err(e) => {
                self.error(&format!("cannot create pipe: {}", sys::strerror(&e)));
                return String::new();
            }
        };
        let pid = match sys::fork() {
            Ok(p) => p,
            Err(e) => {
                self.error(&format!("cannot fork: {}", sys::strerror(&e)));
                sys::close(r);
                sys::close(w);
                return String::new();
            }
        };
        if pid == 0 {
            self.enter_child();
            sys::close(r);
            let _ = sys::dup2(w, 1);
            sys::close(w);
            self.run_program(prog);
            self.exit_child();
        }
        sys::close(w);
        let out = sys::read_to_end(r);
        sys::close(r);
        let st = sys::wait_pid(pid);
        self.cmdsub_status = Some(st);
        self.status = st;
        let mut s = String::from_utf8_lossy(&out).into_owned();
        while s.ends_with('\n') {
            s.pop();
        }
        s
    }

    fn split_fields(&self, pieces: &[Piece]) -> Vec<Vec<Ch>> {
        let ifs = self.ifs();
        let is_ws = |c: char| ifs.contains(c) && matches!(c, ' ' | '\t' | '\n');
        #[derive(PartialEq)]
        enum Delim {
            None,
            Ws,
            NonWs,
        }
        let mut fields = Vec::new();
        let mut cur: Vec<Ch> = Vec::new();
        let mut live = false;
        let mut prev = Delim::None;
        for p in pieces {
            match *p {
                Piece::Live => live = true,
                Piece::Break => {
                    if live {
                        fields.push(std::mem::take(&mut cur));
                    }
                    live = false;
                    prev = Delim::None;
                }
                Piece::Ch(ch) if ch.split && ifs.contains(ch.c) => {
                    if is_ws(ch.c) {
                        if live {
                            fields.push(std::mem::take(&mut cur));
                            live = false;
                            prev = Delim::Ws;
                        }
                    } else if live {
                        fields.push(std::mem::take(&mut cur));
                        live = false;
                        prev = Delim::NonWs;
                    } else if prev == Delim::Ws {
                        // Whitespace next to a non-whitespace separator is
                        // part of that one separator.
                        prev = Delim::NonWs;
                    } else {
                        fields.push(Vec::new());
                        prev = Delim::NonWs;
                    }
                }
                Piece::Ch(ch) => {
                    cur.push(ch);
                    live = true;
                    prev = Delim::None;
                }
            }
        }
        if live {
            fields.push(cur);
        }
        fields
    }

    /// Makes the shell process a child: it must never return to the
    /// caller's loop, and Ctrl+C should reach it like any other command.
    pub(crate) fn enter_child(&mut self) {
        if self.opts.interactive {
            for s in [libc::SIGINT, libc::SIGQUIT, libc::SIGTERM] {
                sys::default_signal(s);
            }
        }
        self.reset_traps_for_child();
        self.in_subshell = true;
        self.opts.interactive = false;
        self.jobs.clear();
    }

    pub(crate) fn exit_child(&mut self) -> ! {
        self.run_exit_trap();
        let st = if self.flow == Flow::Exit { self.exit_status } else { self.status };
        sys::exit(st)
    }
}

fn join_pieces(pieces: &[Piece]) -> String {
    let mut s = String::new();
    for p in pieces {
        match p {
            Piece::Ch(c) => s.push(c.c),
            Piece::Break => s.push(' '),
            Piece::Live => {}
        }
    }
    s
}

fn to_pattern(chars: &[Ch]) -> String {
    let mut s = String::new();
    for ch in chars {
        if ch.quoted && matches!(ch.c, '*' | '?' | '[' | ']' | '\\' | '!' | '^' | '-') {
            s.push('\\');
        }
        s.push(ch.c);
    }
    s
}

fn boundaries(s: &str) -> Vec<usize> {
    let mut b: Vec<usize> = s.char_indices().map(|(i, _)| i).collect();
    b.push(s.len());
    b
}

fn trim_prefix(v: &str, pat: &str, longest: bool) -> String {
    let b = boundaries(v);
    let order: Box<dyn Iterator<Item = &usize>> = if longest { Box::new(b.iter().rev()) } else { Box::new(b.iter()) };
    for &i in order {
        if pattern::matches(pat, &v[..i]) {
            return v[i..].to_string();
        }
    }
    v.to_string()
}

fn trim_suffix(v: &str, pat: &str, longest: bool) -> String {
    let b = boundaries(v);
    let order: Box<dyn Iterator<Item = &usize>> = if longest { Box::new(b.iter()) } else { Box::new(b.iter().rev()) };
    for &i in order {
        if pattern::matches(pat, &v[i..]) {
            return v[..i].to_string();
        }
    }
    v.to_string()
}
