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
            if self.opts.brace {
                for bw in self.brace_expand(w) {
                    out.extend(self.expand_fields(&bw)?);
                }
            } else {
                out.extend(self.expand_fields(w)?);
            }
        }
        Ok(out)
    }

    pub(crate) fn expand_fields(&mut self, w: &Word) -> Result<Vec<String>> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, true, false, &mut buf)?;
        let fields = self.split_fields(&buf.pieces);
        let mut out = Vec::new();
        for f in fields {
            let extglob = self.opts.extglob;
            let has_glob = !self.opts.noglob
                && f.iter().enumerate().any(|(i, ch)| {
                    !ch.quoted
                        && (matches!(ch.c, '*' | '?' | '[')
                            || (extglob && matches!(ch.c, '+' | '@' | '!') && f.get(i + 1).is_some_and(|n| n.c == '(' && !n.quoted)))
                });
            if has_glob {
                let pat = to_pattern(&f);
                let found = pattern::glob_with(&pat, self.opts.glob_opts());
                if !found.is_empty() {
                    out.extend(found);
                    continue;
                }
                if self.opts.failglob {
                    self.glob_failed = true;
                    return Err(ExpandError(format!("no match: {}", f.iter().map(|ch| ch.c).collect::<String>())));
                }
                if self.opts.nullglob {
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
        self.expand_parts(&w.parts, false, false, true, false, &mut buf)?;
        let sep = self.ifs_sep();
        Ok(join_pieces(&buf.pieces, &sep))
    }

    /// Expansion for assignment values: like `expand_string`, except `~`
    /// also expands after any unquoted `:` (`PATH=/bin:~/bin`).
    pub(crate) fn expand_assignment_string(&mut self, w: &Word) -> Result<String> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, true, true, &mut buf)?;
        let sep = self.ifs_sep();
        Ok(join_pieces(&buf.pieces, &sep))
    }

    /// Expansion into a pattern: quoted characters are escaped so they
    /// match literally.
    pub(crate) fn expand_pattern(&mut self, w: &Word) -> Result<String> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, true, false, &mut buf)?;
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

    fn expand_tilde_prefix(&self, s: &str, is_last_part: bool, stop_at_colon: bool) -> Option<(String, usize)> {
        if !s.starts_with('~') {
            return None;
        }
        let end = s
            .find(|c| c == '/' || (stop_at_colon && c == ':'))
            .unwrap_or(s.len());
        let user = &s[1..end];
        // `~user` must be the whole prefix; `~$x` is not expanded.
        let whole_prefix = end < s.len() || is_last_part;
        if !whole_prefix {
            return None;
        }
        let home = if user.is_empty() {
            self.get_var("HOME")
        } else if user == "+" {
            self.get_var("PWD")
        } else if user == "-" {
            self.get_var("OLDPWD")
        } else {
            sys::home_of(user)
        };
        home.map(|h| (h, end))
    }

    fn expand_parts(&mut self, parts: &[WordPart], quoted: bool, split_literals: bool, tilde: bool, tilde_after_colon: bool, buf: &mut Buf) -> Result<()> {
        let mut at_colon = false;
        for (i, part) in parts.iter().enumerate() {
            let is_last = i + 1 == parts.len();
            match part {
                WordPart::Literal(s) => {
                    let mut s = s.as_str();
                    if tilde && !quoted && (i == 0 || (tilde_after_colon && at_colon)) {
                        if let Some((h, end)) = self.expand_tilde_prefix(s, is_last, tilde_after_colon) {
                            buf.push_str(&h, true, false);
                            s = &s[end..];
                        }
                    }
                    if tilde && tilde_after_colon && !quoted && s.contains(':') {
                        while let Some(pos) = s.find(':') {
                            buf.push_str(&s[..=pos], quoted, split_literals && !quoted);
                            s = &s[pos + 1..];
                            if let Some((h, end)) = self.expand_tilde_prefix(s, is_last, true) {
                                buf.push_str(&h, true, false);
                                s = &s[end..];
                            }
                        }
                    }
                    at_colon = !quoted && s.ends_with(':');
                    buf.push_str(s, quoted, split_literals && !quoted);
                }
                WordPart::Quoted(s) => {
                    at_colon = false;
                    buf.pieces.push(Piece::Live);
                    buf.push_str(s, true, false);
                }
                WordPart::DoubleQuoted(inner) => {
                    at_colon = false;
                    // "$@" / "${a[@]}" / "${!a[@]}" / "${@:2}" with no elements
                    // produce no field at all.
                    let is_at_list = matches!(
                        inner.as_slice(),
                        [WordPart::Param(Param { name, op, index, indirect: false })]
                            if matches!(
                                op,
                                ParamOp::Plain
                                    | ParamOp::Keys
                                    | ParamOp::Substring { .. }
                                    | ParamOp::TrimPrefix { .. }
                                    | ParamOp::TrimSuffix { .. }
                                    | ParamOp::Replace { .. }
                                    | ParamOp::Case { .. }
                                    | ParamOp::Transform(_)
                            ) && (name == "@" || index.as_ref().and_then(|w| w.as_literal()) == Some("@"))
                    );
                    if !is_at_list {
                        buf.pieces.push(Piece::Live);
                    }
                    self.expand_parts(inner, true, false, false, false, buf)?;
                }
                WordPart::Param(p) => {
                    at_colon = false;
                    self.expand_param(p, quoted, buf)?;
                }
                WordPart::CommandSubst(prog) => {
                    at_colon = false;
                    let out = self.command_subst(prog);
                    buf.push_str(&out, quoted, !quoted);
                }
                WordPart::ProcSubst { output, prog } => {
                    at_colon = false;
                    let path = self.proc_subst(*output, prog);
                    buf.push_str(&path, true, false);
                }
                WordPart::Arith(w) => {
                    at_colon = false;
                    let text = self.expand_string(w)?;
                    let v = arith::eval(self, &text).map_err(|e| ExpandError(format!("arithmetic: {}", e)))?;
                    buf.push_str(&v.to_string(), quoted, !quoted);
                }
            }
        }
        Ok(())
    }

    fn ifs_sep(&self) -> String {
        self.ifs().chars().next().map(String::from).unwrap_or_default()
    }

    pub(crate) fn param_value(&self, name: &str) -> Option<String> {
        match name {
            "?" => Some(self.status.to_string()),
            "$" => Some(self.shell_pid.to_string()),
            "!" => self.last_bg.map(|p| p.to_string()),
            "#" => Some(self.positional.len().to_string()),
            "-" => Some(self.opts.flags()),
            "0" => Some(self.arg0.clone()),
            "@" => {
                if self.positional.is_empty() {
                    None
                } else {
                    Some(self.positional.join(" "))
                }
            }
            "*" => {
                if self.positional.is_empty() {
                    None
                } else {
                    Some(self.positional.join(&self.ifs_sep()))
                }
            }
            n if n.chars().all(|c| c.is_ascii_digit()) => {
                let i: usize = n.parse().ok()?;
                self.positional.get(i.checked_sub(1)?).cloned()
            }
            n => self.get_var(n),
        }
    }

    /// The evaluated subscript: text for associative arrays, a number for
    /// indexed ones.
    fn subscript_key(&mut self, name: &str, idx: &Word) -> Result<String> {
        let text = self.expand_string(idx)?;
        if self.is_assoc(name) {
            Ok(text)
        } else {
            arith::eval(self, &text).map(|v| v.to_string()).map_err(|e| ExpandError(format!("{}: {}", name, e)))
        }
    }

    /// Pushes a list of values the way `$@`/`$*` expand.
    fn push_list(&mut self, items: &[String], star: bool, quoted: bool, buf: &mut Buf) {
        if quoted && star {
            let sep = self.ifs().chars().next().map(String::from).unwrap_or_default();
            buf.push_str(&items.join(&sep), true, false);
            return;
        }
        for (i, a) in items.iter().enumerate() {
            if i > 0 {
                buf.pieces.push(Piece::Break);
            }
            if quoted {
                buf.pieces.push(Piece::Live);
            }
            buf.push_str(a, quoted, !quoted);
        }
    }

    fn expand_param(&mut self, p: &Param, quoted: bool, buf: &mut Buf) -> Result<()> {
        // ${!ref}: the value of ref names the parameter, possibly `a[1]`.
        if p.indirect {
            let target = self.param_value(&p.name).unwrap_or_default();
            let (name, index) = match target.split_once('[') {
                Some((n, rest)) if rest.ends_with(']') => {
                    let k = rest[..rest.len() - 1].to_string();
                    (n.to_string(), Some(Word { parts: vec![WordPart::Literal(k)], span: Default::default() }))
                }
                _ => (target, None),
            };
            let valid = flesh_syntax::is_name(&name)
                || name.chars().all(|c| c.is_ascii_digit())
                || (name.len() == 1 && "@*#?-$!".contains(&name));
            if name.is_empty() || !valid {
                return Err(ExpandError(format!("{}: invalid indirect expansion", p.name)));
            }
            let np = Param { name, op: p.op.clone(), index: index.or_else(|| p.index.clone()), indirect: false };
            return self.expand_param(&np, quoted, buf);
        }
        let all = p.index.as_ref().and_then(|w| w.as_literal()).filter(|t| *t == "@" || *t == "*").map(|t| t == "*");
        if let ParamOp::Keys = p.op {
            let keys = self.array_keys(&p.name);
            self.push_list(&keys, all == Some(true), quoted, buf);
            return Ok(());
        }
        // Whole lists: "$@", "${a[@]}" and friends.
        let list = match all {
            Some(star) => Some((self.array_values(&p.name), star, false)),
            None if p.name == "@" || p.name == "*" => Some((self.positional.clone(), p.name == "*", true)),
            None => None,
        };
        if let Some((items, star, positional)) = list {
            let items: Vec<String> = match &p.op {
                ParamOp::Plain => items,
                ParamOp::Length => {
                    buf.push_str(&items.len().to_string(), quoted, !quoted);
                    return Ok(());
                }
                ParamOp::Substring { offset, length } => {
                    let off = self.arith_word(offset)?;
                    let len = match length {
                        Some(l) => {
                            let v = self.arith_word(l)?;
                            if v < 0 {
                                return Err(ExpandError(format!("{}: substring expression < 0", v)));
                            }
                            Some(v)
                        }
                        None => None,
                    };
                    if positional {
                        let all: Vec<String> = std::iter::once(self.arg0.clone()).chain(items).collect();
                        crate::bash::substring(&all, off, len)
                    } else if let Some(sliced) = self.array_slice_indexed(&p.name, off, len) {
                        sliced
                    } else {
                        crate::bash::substring(&items, off, len)
                    }
                }
                ParamOp::TrimPrefix { longest, pattern } => {
                    let pat = self.expand_pattern(pattern)?;
                    { let mo = self.opts.match_opts(false); items.iter().map(|v| trim_prefix(v, &pat, *longest, mo)).collect() }
                }
                ParamOp::TrimSuffix { longest, pattern } => {
                    let pat = self.expand_pattern(pattern)?;
                    { let mo = self.opts.match_opts(false); items.iter().map(|v| trim_suffix(v, &pat, *longest, mo)).collect() }
                }
                ParamOp::Replace { mode, pattern, with } => {
                    let pat = self.expand_pattern(pattern)?;
                    let w = self.expand_string(with)?;
                    { let mo = self.opts.match_opts(false); items.iter().map(|v| crate::bash::replace(v, &pat, &w, *mode, mo)).collect() }
                }
                ParamOp::Case { upper, all } => items.iter().map(|v| crate::bash::change_case(v, *upper, *all)).collect(),
                ParamOp::Transform(op) => items.iter().map(|v| crate::bash::transform(v, *op)).collect(),
                // Default and friends treat the list as one string.
                _ => {
                    let sep = if star { self.ifs_sep() } else { " ".to_string() };
                    let joined = if items.is_empty() { None } else { Some(items.join(&sep)) };
                    return self.expand_scalar(p, joined, quoted, buf);
                }
            };
            self.push_list(&items, star, quoted, buf);
            return Ok(());
        }
        let val = match &p.index {
            Some(idx) => {
                let key = self.subscript_key(&p.name, idx)?;
                self.array_get(&p.name, &key)
            }
            None => self.param_value(&p.name),
        };
        self.expand_scalar(p, val, quoted, buf)
    }

    fn arith_word(&mut self, w: &Word) -> Result<i64> {
        let t = self.expand_string(w)?;
        arith::eval(self, &t).map_err(|e| ExpandError(format!("arithmetic: {}", e)))
    }

    fn expand_scalar(&mut self, p: &Param, val: Option<String>, quoted: bool, buf: &mut Buf) -> Result<()> {
        let set = |null: bool| match &val {
            None => false,
            Some(v) => !(null && v.is_empty()),
        };
        let value = match &p.op {
            ParamOp::Plain => self.require(&p.name, val.clone())?,
            ParamOp::Length => {
                let v = self.require(&p.name, val.clone())?;
                let n = if self.is_c_locale() { crate::bytes::encode(&v).len() } else { v.chars().count() };
                n.to_string()
            }
            ParamOp::Default { null, word } => {
                if set(*null) {
                    val.clone().unwrap_or_default()
                } else {
                    return self.expand_parts(&word.parts, quoted, !quoted, true, false, buf);
                }
            }
            ParamOp::Alternative { null, word } => {
                if set(*null) {
                    return self.expand_parts(&word.parts, quoted, !quoted, true, false, buf);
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
                    match &p.index {
                        Some(idx) => {
                            let key = self.subscript_key(&p.name, idx)?;
                            self.set_element(&p.name, &key, &v, false).map_err(|e| ExpandError(e.0))?;
                        }
                        None => self.set_var(&p.name, &v).map_err(|e| ExpandError(e.0))?,
                    }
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
                trim_prefix(&v, &pat, *longest, self.opts.match_opts(false))
            }
            ParamOp::TrimSuffix { longest, pattern } => {
                let v = self.require(&p.name, val.clone())?;
                let pat = self.expand_pattern(pattern)?;
                trim_suffix(&v, &pat, *longest, self.opts.match_opts(false))
            }
            ParamOp::Substring { offset, length } => {
                let v = self.require(&p.name, val.clone())?;
                let off = self.arith_word(offset)?;
                let len = match length {
                    Some(l) => Some(self.arith_word(l)?),
                    None => None,
                };
                if self.is_c_locale() {
                    let raw = crate::bytes::encode(&v);
                    crate::bytes::decode(&crate::bash::substring(&raw, off, len))
                } else {
                    let chars: Vec<char> = v.chars().collect();
                    crate::bash::substring(&chars, off, len).into_iter().collect()
                }
            }
            ParamOp::Replace { mode, pattern, with } => {
                let v = self.require(&p.name, val.clone())?;
                let pat = self.expand_pattern(pattern)?;
                let w = self.expand_string(with)?;
                crate::bash::replace(&v, &pat, &w, *mode, self.opts.match_opts(false))
            }
            ParamOp::Case { upper, all } => {
                let v = self.require(&p.name, val.clone())?;
                crate::bash::change_case(&v, *upper, *all)
            }
            ParamOp::Transform(op) => {
                let v = self.require(&p.name, val.clone())?;
                if val.is_none() {
                    String::new()
                } else {
                    crate::bash::transform(&v, *op)
                }
            }
            ParamOp::Keys => String::new(),
        };
        buf.push_str(&value, quoted, !quoted);
        Ok(())
    }

    /// Expansion into an extended regex for `=~`: quoted text matches
    /// literally, as bash documents.
    pub(crate) fn expand_regex(&mut self, w: &Word) -> Result<String> {
        let mut buf = Buf::default();
        self.expand_parts(&w.parts, false, false, false, false, &mut buf)?;
        let chars: Vec<Ch> = buf.pieces.iter().filter_map(|p| if let Piece::Ch(c) = p { Some(*c) } else { None }).collect();
        let mut out = String::new();
        // Inside a bracket expression a backslash is an ordinary member, so
        // a quoted character there (`[\]\[a-z]` in bash-completion) is
        // passed as a marked literal instead of a backslash escape.
        let mut in_bracket = false;
        let mut members = 0;
        let mut i = 0;
        while i < chars.len() {
            let ch = chars[i];
            if in_bracket {
                if ch.quoted {
                    out.push(crate::regex::LITERAL_MARK);
                    out.push(ch.c);
                    members += 1;
                } else if ch.c == ']' && members > 0 {
                    in_bracket = false;
                    out.push(']');
                } else if ch.c == '^' && members == 0 && out.ends_with('[') {
                    out.push('^');
                } else if ch.c == '[' && chars.get(i + 1).is_some_and(|n| !n.quoted && matches!(n.c, ':' | '.' | '=')) {
                    // [:class:] and friends: copy through the closing `:]`.
                    let kind = chars[i + 1].c;
                    out.push('[');
                    out.push(kind);
                    i += 2;
                    while i < chars.len() {
                        out.push(chars[i].c);
                        if chars[i].c == ']' && out.ends_with(&format!("{}]", kind)) && out.len() > 3 {
                            break;
                        }
                        i += 1;
                    }
                    members += 1;
                } else {
                    out.push(ch.c);
                    members += 1;
                }
            } else if ch.quoted {
                if ".[]()*+?{}|^$\\".contains(ch.c) {
                    out.push('\\');
                }
                out.push(ch.c);
            } else {
                if ch.c == '[' {
                    in_bracket = true;
                    members = 0;
                }
                out.push(ch.c);
            }
            i += 1;
        }
        Ok(out)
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
        let mut parser = flesh_syntax::Parser::new(src);
        parser.set_features(self.opts.features());
        match parser.parse_all() {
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
        self.run_detached(timeout, |child| {
            child.run_source(src);
        })
    }

    /// Like capture_detached, with `f` doing the work in the child: what it
    /// writes to standard output is returned.
    pub fn run_detached(&self, timeout: u32, f: impl FnOnce(&mut Shell)) -> String {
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
                f(&mut child);
                child.exit_child();
            }
            Ok(pid) => {
                sys::close(w);
                let out = sys::read_to_end(r);
                sys::close(r);
                sys::wait_pid(pid);
                let mut s = crate::bytes::decode(&out);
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
        let mut s = crate::bytes::decode(&out);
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
        self.procsubst_fds.clear();
        self.procsubst_pids.clear();
    }

    pub(crate) fn exit_child(&mut self) -> ! {
        self.run_exit_trap();
        let st = if self.flow == Flow::Exit { self.exit_status } else { self.status };
        sys::exit(st)
    }
}

fn join_pieces(pieces: &[Piece], sep: &str) -> String {
    let mut s = String::new();
    for p in pieces {
        match p {
            Piece::Ch(c) => s.push(c.c),
            Piece::Break => s.push_str(sep),
            Piece::Live => {}
        }
    }
    s
}

fn to_pattern(chars: &[Ch]) -> String {
    let mut s = String::new();
    for ch in chars {
        if ch.quoted && matches!(ch.c, '*' | '?' | '[' | ']' | '\\' | '!' | '^' | '-' | '+' | '@' | '(' | ')' | '|') {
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

fn trim_prefix(v: &str, pat: &str, longest: bool, mo: pattern::MatchOpts) -> String {
    let b = boundaries(v);
    let order: Box<dyn Iterator<Item = &usize>> = if longest { Box::new(b.iter().rev()) } else { Box::new(b.iter()) };
    for &i in order {
        if pattern::matches_with(pat, &v[..i], mo) {
            return v[i..].to_string();
        }
    }
    v.to_string()
}

fn trim_suffix(v: &str, pat: &str, longest: bool, mo: pattern::MatchOpts) -> String {
    let b = boundaries(v);
    let order: Box<dyn Iterator<Item = &usize>> = if longest { Box::new(b.iter()) } else { Box::new(b.iter().rev()) };
    for &i in order {
        if pattern::matches_with(pat, &v[i..], mo) {
            return v[..i].to_string();
        }
    }
    v.to_string()
}
