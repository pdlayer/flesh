//! bash extensions that are on only when their option is: `[[ ]]`,
//! brace expansion, `${v:o:l}`-style operators, process substitution.

use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};

use flesh_syntax::ast::*;

use crate::expand::ExpandError;
use crate::{arith, pattern, sys, Shell};

type Result<T> = std::result::Result<T, ExpandError>;

impl Shell {
    pub(crate) fn eval_cond(&mut self, e: &CondExpr) -> Result<bool> {
        Ok(match e {
            CondExpr::And(a, b) => self.eval_cond(a)? && self.eval_cond(b)?,
            CondExpr::Or(a, b) => self.eval_cond(a)? || self.eval_cond(b)?,
            CondExpr::Not(a) => !self.eval_cond(a)?,
            CondExpr::Word(w) => !self.expand_string(w)?.is_empty(),
            CondExpr::Unary(op, w) => {
                let s = self.expand_string(w)?;
                self.cond_unary(op, &s)?
            }
            CondExpr::Binary(l, op, r) => {
                let a = self.expand_string(l)?;
                match op.as_str() {
                    "==" | "=" | "!=" => {
                        let pat = self.expand_pattern(r)?;
                        pattern::matches_with(&pat, &a, crate::pattern::MatchOpts { extglob: true, ..self.opts.match_opts(true) }) == (op != "!=")
                    }
                    "=~" => {
                        let re = self.expand_regex(r)?;
                        let compiled = crate::regex::Regex::new(&re).map_err(|e| ExpandError(format!("=~: {}: {}", re, e)))?;
                        match compiled.captures_nocase(&a, self.opts.nocasematch) {
                            Some(caps) => {
                                let items = caps.into_iter().map(|c| (None, c.unwrap_or_default())).collect();
                                let _ = self.set_array("BASH_REMATCH", items, false);
                                true
                            }
                            None => {
                                let _ = self.set_array("BASH_REMATCH", Vec::new(), false);
                                false
                            }
                        }
                    }
                    "<" => a < self.expand_string(r)?,
                    ">" => a > self.expand_string(r)?,
                    "-nt" | "-ot" | "-ef" => {
                        let b = self.expand_string(r)?;
                        file_binary(&a, op, &b)
                    }
                    _ => {
                        // Numeric comparisons evaluate both sides as
                        // arithmetic, as bash does.
                        let b = self.expand_string(r)?;
                        let x = arith::eval(self, &a).map_err(ExpandError)?;
                        let y = arith::eval(self, &b).map_err(ExpandError)?;
                        match op.as_str() {
                            "-eq" => x == y,
                            "-ne" => x != y,
                            "-lt" => x < y,
                            "-le" => x <= y,
                            "-gt" => x > y,
                            "-ge" => x >= y,
                            _ => return Err(ExpandError(format!("{}: unknown operator", op))),
                        }
                    }
                }
            }
        })
    }

    fn cond_unary(&mut self, op: &str, s: &str) -> Result<bool> {
        let path = crate::bytes::to_path_buf(s);
        let meta = || std::fs::metadata(&path);
        Ok(match op {
            "-n" => !s.is_empty(),
            "-z" => s.is_empty(),
            "-v" => match s.split_once('[') {
                Some((n, rest)) => match rest.strip_suffix(']') {
                    Some("@") | Some("*") => !self.array_values(n).is_empty(),
                    Some(k) => {
                        let key = if self.is_assoc(n) {
                            k.to_string()
                        } else {
                            match arith::eval(self, k) {
                                Ok(v) => v.to_string(),
                                Err(_) => return Ok(false),
                            }
                        };
                        self.array_get(n, &key).is_some()
                    }
                    None => false,
                },
                None => self.var(s).is_some_and(|v| v.is_set()),
            },
            "-o" => self.opts.get(s).unwrap_or(false),
            "-a" | "-e" => meta().is_ok(),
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
            "-N" => meta().map(|m| m.mtime() >= m.atime()).unwrap_or(false),
            "-r" | "-w" | "-x" => {
                let mode = match op {
                    "-r" => libc::R_OK,
                    "-w" => libc::W_OK,
                    _ => libc::X_OK,
                };
                let p = sys::cstr(s);
                unsafe { libc::access(p.as_ptr(), mode) == 0 }
            }
            "-t" => s.parse::<i32>().map(sys::isatty).unwrap_or(false),
            _ => return Err(ExpandError(format!("{}: unknown operator", op))),
        })
    }

    /// Brace expansion of a word: `a{b,c}` gives `ab ac`, `{1..3}` gives
    /// `1 2 3`, `{$a,$b}` and `{"a,b",c}` work across parts. Only unquoted
    /// braces/commas take part, as in bash.
    pub(crate) fn brace_expand(&self, w: &Word) -> Vec<Word> {
        if let Some(expanded) = expand_word_braces(w) {
            let mut out = Vec::new();
            for nw in expanded {
                out.extend(self.brace_expand(&nw));
            }
            return out;
        }
        vec![w.clone()]
    }

    /// `<(cmd)` and `>(cmd)`: runs cmd with a pipe and gives the path of
    /// the shell's end of it, which stays open until the command is done.
    pub(crate) fn proc_subst(&mut self, output: bool, prog: &Program) -> String {
        let Ok((r, w)) = sys::pipe() else { return String::new() };
        match sys::fork() {
            Ok(0) => {
                self.enter_child();
                if output {
                    let _ = sys::dup2(r, 0);
                } else {
                    let _ = sys::dup2(w, 1);
                }
                sys::close(r);
                sys::close(w);
                self.run_program(prog);
                self.exit_child();
            }
            Ok(pid) => {
                let (keep, other) = if output { (w, r) } else { (r, w) };
                sys::close(other);
                // The command reads /dev/fd/N after exec, so this end must
                // survive it.
                unsafe { libc::fcntl(keep, libc::F_SETFD, 0) };
                self.procsubst_fds.push(keep);
                self.procsubst_pids.push(pid);
                format!("/dev/fd/{}", keep)
            }
            Err(_) => {
                sys::close(r);
                sys::close(w);
                String::new()
            }
        }
    }

    pub(crate) fn close_procsubst_since(&mut self, fd_mark: usize, pid_mark: usize) {
        for fd in self.procsubst_fds.drain(fd_mark..) {
            sys::close(fd);
        }
        for pid in self.procsubst_pids.drain(pid_mark..) {
            let _ = sys::wait_pid(pid);
        }
    }
}

fn file_binary(a: &str, op: &str, b: &str) -> bool {
    let mtime = |p: &str| std::fs::metadata(p).ok().map(|m| (m.mtime(), m.mtime_nsec()));
    match op {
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
        _ => match (std::fs::metadata(a), std::fs::metadata(b)) {
            (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
            _ => false,
        },
    }
}

/// Expands the first valid brace expression in `s`, recursively. None if
/// there is none (a lone `{x}` or `{}` stays as written).
#[cfg(test)]
pub(crate) fn expand_braces(s: &str) -> Option<Vec<String>> {
    let c: Vec<char> = s.chars().collect();
    let mut start = 0;
    while let Some(off) = c[start..].iter().position(|&x| x == '{') {
        let open = start + off;
        let mut depth = 0;
        let mut close = None;
        let mut commas = Vec::new();
        for (i, &ch) in c.iter().enumerate().skip(open) {
            match ch {
                '{' => depth += 1,
                '}' => {
                    depth -= 1;
                    if depth == 0 {
                        close = Some(i);
                        break;
                    }
                }
                ',' if depth == 1 => commas.push(i),
                _ => {}
            }
        }
        let Some(close) = close else { return None };
        let prefix: String = c[..open].iter().collect();
        let suffix: String = c[close + 1..].iter().collect();
        let inner: String = c[open + 1..close].iter().collect();
        let alts: Option<Vec<String>> = if !commas.is_empty() {
            let mut v = Vec::new();
            let mut from = open + 1;
            for &k in commas.iter().chain(std::iter::once(&close)) {
                v.push(c[from..k].iter().collect());
                from = k + 1;
            }
            Some(v)
        } else {
            sequence(&inner)
        };
        if let Some(alts) = alts {
            let mut out = Vec::new();
            for a in alts {
                let whole = format!("{}{}{}", prefix, a, suffix);
                match expand_braces(&whole) {
                    Some(more) => out.extend(more),
                    None => out.push(whole),
                }
            }
            return Some(out);
        }
        start = open + 1;
    }
    None
}

/// `1..5`, `a..e`, `10..1..3`, `01..10` (zero padded).
fn sequence(s: &str) -> Option<Vec<String>> {
    let parts: Vec<&str> = s.split("..").collect();
    if parts.len() < 2 || parts.len() > 3 {
        return None;
    }
    let step: i64 = match parts.get(2) {
        Some(st) => st.parse::<i64>().ok()?.abs().max(1),
        None => 1,
    };
    if let (Ok(a), Ok(b)) = (parts[0].parse::<i64>(), parts[1].parse::<i64>()) {
        let pad = [parts[0], parts[1]]
            .iter()
            .filter(|p| p.trim_start_matches('-').len() > 1 && p.trim_start_matches('-').starts_with('0'))
            .map(|p| p.len())
            .max()
            .unwrap_or(0);
        let mut out = Vec::new();
        let mut x = a;
        loop {
            out.push(if pad > 0 { format!("{:0width$}", x, width = pad) } else { x.to_string() });
            if x == b || out.len() > 100_000 {
                break;
            }
            x = if a < b { (x + step).min(if x + step > b { b + 1 } else { b }) } else { x - step };
            if (a < b && x > b) || (a > b && x < b) {
                break;
            }
        }
        return Some(out);
    }
    let (ca, cb) = (parts[0].chars().collect::<Vec<_>>(), parts[1].chars().collect::<Vec<_>>());
    if ca.len() == 1 && cb.len() == 1 && ca[0].is_ascii_alphabetic() && cb[0].is_ascii_alphabetic() {
        let (a, b) = (ca[0] as i64, cb[0] as i64);
        let mut out = Vec::new();
        let mut x = a;
        loop {
            out.push(char::from_u32(x as u32)?.to_string());
            if x == b {
                break;
            }
            x += if a < b { step } else { -step };
            if (a < b && x > b) || (a > b && x < b) {
                break;
            }
        }
        return Some(out);
    }
    None
}

/// `${v/pat/rep}` and friends on one string.
pub(crate) fn replace(v: &str, pat: &str, with: &str, mode: ReplaceMode, mo: pattern::MatchOpts) -> String {
    if pat.is_empty() {
        return v.to_string();
    }
    let b: Vec<usize> = v.char_indices().map(|(i, _)| i).chain(std::iter::once(v.len())).collect();
    match mode {
        ReplaceMode::Prefix => {
            for &j in b.iter().rev() {
                if pattern::matches_with(pat, &v[..j], mo) {
                    return format!("{}{}", with, &v[j..]);
                }
            }
            v.to_string()
        }
        ReplaceMode::Suffix => {
            for &i in &b {
                if pattern::matches_with(pat, &v[i..], mo) {
                    return format!("{}{}", &v[..i], with);
                }
            }
            v.to_string()
        }
        ReplaceMode::First | ReplaceMode::All => {
            let mut out = String::new();
            let mut k = 0;
            while k < b.len() {
                let i = b[k];
                // Longest match starting here (including empty match at i..i).
                let hit = b[k..].iter().rev().find(|&&j| pattern::matches_with(pat, &v[i..j], mo)).copied();
                match hit {
                    Some(j) => {
                        out.push_str(with);
                        if mode == ReplaceMode::First {
                            out.push_str(&v[j..]);
                            return out;
                        }
                        if j == i {
                            // Zero-width match: emit one char (if any) and advance.
                            if k + 1 < b.len() {
                                out.push_str(&v[i..b[k + 1]]);
                            }
                            k += 1;
                        } else {
                            k = b.iter().position(|&x| x == j).unwrap();
                        }
                    }
                    None => {
                        if k + 1 < b.len() {
                            out.push_str(&v[i..b[k + 1]]);
                        }
                        k += 1;
                    }
                }
            }
            out
        }
    }
}

pub(crate) fn change_case(v: &str, upper: bool, all: bool) -> String {
    let conv = |c: char| -> String { if upper { c.to_uppercase().collect() } else { c.to_lowercase().collect() } };
    if all {
        return v.chars().map(conv).collect();
    }
    let mut it = v.chars();
    match it.next() {
        Some(f) => conv(f) + it.as_str(),
        None => String::new(),
    }
}

/// `${v@Q}`, `${v@U}`, `${v@u}`, `${v@L}` (bash).
pub(crate) fn transform(v: &str, op: char) -> String {
    match op {
        'Q' => quote_value(v),
        'U' => change_case(v, true, true),
        'u' => change_case(v, true, false),
        'L' => change_case(v, false, true),
        _ => v.to_string(),
    }
}

/// Quotes a string in bash's `${v@Q}` format: `$'...'` when it contains
/// ASCII control characters, otherwise `'...'` with `'` escaped as `'\''`.
pub(crate) fn quote_value(s: &str) -> String {
    let has_ctrl = s.bytes().any(|b| b < 0x20 || b == 0x7f);
    if has_ctrl {
        let mut out = String::with_capacity(s.len() + 3);
        out.push_str("$'");
        for c in s.chars() {
            match c {
                '\'' => out.push_str("\\'"),
                '\\' => out.push_str("\\\\"),
                '\x07' => out.push_str("\\a"),
                '\x08' => out.push_str("\\b"),
                '\x1b' => out.push_str("\\E"),
                '\x0c' => out.push_str("\\f"),
                '\n' => out.push_str("\\n"),
                '\r' => out.push_str("\\r"),
                '\t' => out.push_str("\\t"),
                '\x0b' => out.push_str("\\v"),
                c if (c as u32) < 0x20 || c == '\x7f' => {
                    out.push_str(&format!("\\{:03o}", c as u32));
                }
                c => out.push(c),
            }
        }
        out.push('\'');
        out
    } else {
        let mut out = String::with_capacity(s.len() + 2);
        out.push('\'');
        for c in s.chars() {
            if c == '\'' {
                out.push_str("'\\''");
            } else {
                out.push(c);
            }
        }
        out.push('\'');
        out
    }
}

/// `${v:offset:length}` on characters; negative values count from the end.
pub(crate) fn substring<T: Clone>(items: &[T], offset: i64, length: Option<i64>) -> Vec<T> {
    let n = items.len() as i64;
    let start = if offset < 0 {
        let s = n + offset;
        if s < 0 {
            return Vec::new();
        }
        s
    } else {
        offset.min(n)
    };
    let end = match length {
        None => n,
        Some(l) if l < 0 => (n + l).max(start),
        Some(l) => (start + l).min(n),
    };
    items[start as usize..end as usize].to_vec()
}

/// Expands the first unquoted `{a,b}` or `{1..5}` across all `WordPart`s of
/// a word (so `{$a,$b}` and `{"a,b",c}` expand properly).
fn expand_word_braces(w: &Word) -> Option<Vec<Word>> {
    // Find each unquoted `{` in Literal parts and look for a matching unquoted `}`.
    for open_pi in 0..w.parts.len() {
        let WordPart::Literal(open_s) = &w.parts[open_pi] else { continue };
        for (open_bi, ch) in open_s.char_indices() {
            if ch != '{' {
                continue;
            }
            // Scan forward from (open_pi, open_bi + 1) for top-level commas and matching `}`.
            let mut depth = 0usize;
            let mut alts: Vec<Vec<WordPart>> = Vec::new();
            let mut cur: Vec<WordPart> = Vec::new();
            let mut found_close: Option<(usize, usize)> = None;

            let mut pi = open_pi;
            let mut start_in_part = open_bi + 1;
            'scan: while pi < w.parts.len() {
                match &w.parts[pi] {
                    WordPart::Literal(s) => {
                        let mut seg_start = start_in_part;
                        for (bi, c) in s[start_in_part..].char_indices() {
                            let abs = start_in_part + bi;
                            match c {
                                '{' => depth += 1,
                                ',' if depth == 0 => {
                                    if abs > seg_start {
                                        cur.push(WordPart::Literal(s[seg_start..abs].to_string()));
                                    }
                                    alts.push(std::mem::take(&mut cur));
                                    seg_start = abs + 1;
                                }
                                '}' if depth == 0 => {
                                    if abs > seg_start {
                                        cur.push(WordPart::Literal(s[seg_start..abs].to_string()));
                                    }
                                    alts.push(std::mem::take(&mut cur));
                                    found_close = Some((pi, abs));
                                    break 'scan;
                                }
                                '}' => depth -= 1,
                                _ => {}
                            }
                        }
                        if seg_start < s.len() {
                            cur.push(WordPart::Literal(s[seg_start..].to_string()));
                        }
                    }
                    other => cur.push(other.clone()),
                }
                pi += 1;
                start_in_part = 0;
            }

            let Some((close_pi, close_bi)) = found_close else { continue };

            let expanded_alts: Vec<Vec<WordPart>> = if alts.len() >= 2 {
                alts
            } else if alts.len() == 1 {
                if let [WordPart::Literal(body)] = alts[0].as_slice() {
                    if let Some(seq) = sequence(body) {
                        seq.into_iter().map(|s| vec![WordPart::Literal(s)]).collect()
                    } else {
                        continue;
                    }
                } else {
                    continue;
                }
            } else {
                continue;
            };

            let mut prefix: Vec<WordPart> = w.parts[..open_pi].to_vec();
            if open_bi > 0 {
                prefix.push(WordPart::Literal(open_s[..open_bi].to_string()));
            }
            let mut suffix: Vec<WordPart> = Vec::new();
            if let WordPart::Literal(close_s) = &w.parts[close_pi] {
                if close_bi + 1 < close_s.len() {
                    suffix.push(WordPart::Literal(close_s[close_bi + 1..].to_string()));
                }
            }
            suffix.extend(w.parts[close_pi + 1..].iter().cloned());

            let mut out = Vec::with_capacity(expanded_alts.len());
            for alt in expanded_alts {
                let mut parts = prefix.clone();
                parts.extend(alt);
                parts.extend(suffix.clone());
                out.push(Word { parts, span: w.span });
            }
            return Some(out);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn braces() {
        assert_eq!(expand_braces("a{b,c}d").unwrap(), ["abd", "acd"]);
        assert_eq!(expand_braces("{1..3}").unwrap(), ["1", "2", "3"]);
        assert_eq!(expand_braces("{01..03}").unwrap(), ["01", "02", "03"]);
        assert_eq!(expand_braces("{a..c}").unwrap(), ["a", "b", "c"]);
        assert_eq!(expand_braces("{5..1..2}").unwrap(), ["5", "3", "1"]);
        assert_eq!(expand_braces("x{a,b{1,2}}").unwrap(), ["xa", "xb1", "xb2"]);
        assert!(expand_braces("{x}").is_none());
        assert!(expand_braces("{}").is_none());
    }

    #[test]
    fn replacing() {
        assert_eq!(replace("hello world", "o", "0", ReplaceMode::All, Default::default()), "hell0 w0rld");
        assert_eq!(replace("hello world", "o", "0", ReplaceMode::First, Default::default()), "hell0 world");
        assert_eq!(replace("hello", "h*l", "J", ReplaceMode::Prefix, Default::default()), "Jo");
        assert_eq!(replace("file.tar.gz", ".*", "", ReplaceMode::Suffix, Default::default()), "file");
        assert_eq!(change_case("hello", true, false), "Hello");
        assert_eq!(substring(&['a', 'b', 'c', 'd'], -2, None), ['c', 'd']);
    }
}
