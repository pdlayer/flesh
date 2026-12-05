//! Shell pattern matching (`case`, `${x%pat}`, pathname expansion).
//!
//! Patterns arrive as strings where a backslash protects the next
//! character: the expander escapes everything that was quoted in the
//! source, so quoted `*` never acts as a wildcard.

/// Options that change how patterns match.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct MatchOpts {
    /// `?(..)`, `*(..)`, `+(..)`, `@(..)` and `!(..)` (shopt -s extglob).
    pub extglob: bool,
    /// Letters match regardless of case (nocaseglob, nocasematch).
    pub nocase: bool,
}

/// Options for pathname expansion.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct GlobOpts {
    pub matching: MatchOpts,
    /// Wildcards also match names starting with a dot.
    pub dotglob: bool,
    /// `**` as a whole component matches any number of directories.
    pub globstar: bool,
}

pub fn has_wildcards(pat: &str) -> bool {
    has_wildcards_with(pat, false)
}

pub fn has_wildcards_with(pat: &str, extglob: bool) -> bool {
    let p: Vec<char> = pat.chars().collect();
    let mut i = 0;
    while i < p.len() {
        match p[i] {
            '\\' => i += 1,
            '*' | '?' | '[' => return true,
            '+' | '@' | '!' if extglob && p.get(i + 1) == Some(&'(') => return true,
            _ => {}
        }
        i += 1;
    }
    false
}

pub fn unescape(pat: &str) -> String {
    let mut out = String::with_capacity(pat.len());
    let mut it = pat.chars();
    while let Some(c) = it.next() {
        if c == '\\' {
            if let Some(n) = it.next() {
                out.push(n);
            } else {
                out.push('\\');
            }
        } else {
            out.push(c);
        }
    }
    out
}

pub fn matches(pat: &str, s: &str) -> bool {
    matches_with(pat, s, MatchOpts::default())
}

pub fn matches_with(pat: &str, s: &str, opts: MatchOpts) -> bool {
    let p: Vec<char> = pat.chars().collect();
    let s: Vec<char> = s.chars().collect();
    if opts.nocase || (opts.extglob && has_ext_group(&p)) {
        let mut steps = STEP_LIMIT;
        ext_match(&p, &s, opts, &mut steps)
    } else {
        match_from(&p, &s)
    }
}

/// Upper bound on matcher steps, so a pathological pattern such as
/// `*(*(*(a)))` against a long string fails instead of hanging the shell.
const STEP_LIMIT: u64 = 10_000_000;

fn has_ext_group(p: &[char]) -> bool {
    let mut i = 0;
    while i < p.len() {
        if p[i] == '\\' {
            i += 2;
            continue;
        }
        if matches!(p[i], '?' | '*' | '+' | '@' | '!') && p.get(i + 1) == Some(&'(') && group_end(p, i + 1).is_some() {
            return true;
        }
        i += 1;
    }
    false
}

/// With `p[open] == '('`, the index of the matching `)` and the
/// alternatives between them, split at top-level `|`.
fn group_end(p: &[char], open: usize) -> Option<(usize, Vec<(usize, usize)>)> {
    let mut depth = 0usize;
    let mut alts = Vec::new();
    let mut start = open + 1;
    let mut i = open + 1;
    while i < p.len() {
        match p[i] {
            '\\' => i += 1,
            '[' => {
                // A bracket expression may contain `)` or `|` literally.
                if let Some(end) = bracket_end(p, i) {
                    i = end;
                    continue;
                }
            }
            '(' => depth += 1,
            '|' if depth == 0 => {
                alts.push((start, i));
                start = i + 1;
            }
            ')' if depth == 0 => {
                alts.push((start, i));
                return Some((i, alts));
            }
            ')' => depth -= 1,
            _ => {}
        }
        i += 1;
    }
    None
}

/// Index just past a terminated bracket expression starting at `p[start]`.
fn bracket_end(p: &[char], start: usize) -> Option<usize> {
    let mut i = start + 1;
    if matches!(p.get(i), Some('!') | Some('^')) {
        i += 1;
    }
    if p.get(i) == Some(&']') {
        i += 1;
    }
    while i < p.len() {
        match p[i] {
            '\\' => i += 1,
            '[' if p.get(i + 1) == Some(&':') => {
                let rest: String = p[i + 2..].iter().collect();
                if let Some(end) = rest.find(":]") {
                    i += 2 + rest[..end].chars().count() + 2;
                    continue;
                }
            }
            ']' => return Some(i + 1),
            _ => {}
        }
        i += 1;
    }
    None
}

fn same_char(a: char, b: char, nocase: bool) -> bool {
    a == b || (nocase && a.to_lowercase().eq(b.to_lowercase()))
}

/// Backtracking matcher for extended patterns and case-insensitive
/// matching. `p` must match the whole of `s`.
fn ext_match(p: &[char], s: &[char], o: MatchOpts, steps: &mut u64) -> bool {
    if *steps == 0 {
        return false;
    }
    *steps -= 1;
    let Some(&c) = p.first() else { return s.is_empty() };
    if o.extglob && matches!(c, '?' | '*' | '+' | '@' | '!') && p.get(1) == Some(&'(') {
        if let Some((close, alts)) = group_end(p, 1) {
            let rest = &p[close + 1..];
            let alt_matches = |t: &[char], steps: &mut u64| alts.iter().any(|&(a, b)| ext_match(&p[a..b], t, o, steps));
            return match c {
                '@' => (0..=s.len()).any(|k| alt_matches(&s[..k], steps) && ext_match(rest, &s[k..], o, steps)),
                '?' => {
                    ext_match(rest, s, o, steps)
                        || (0..=s.len()).any(|k| alt_matches(&s[..k], steps) && ext_match(rest, &s[k..], o, steps))
                }
                '!' => (0..=s.len()).any(|k| !alt_matches(&s[..k], steps) && ext_match(rest, &s[k..], o, steps)),
                _ => {
                    // `*` and `+`: one or more non-empty repetitions, then the rest.
                    fn reps(
                        s: &[char],
                        rest: &[char],
                        o: MatchOpts,
                        steps: &mut u64,
                        alt: &dyn Fn(&[char], &mut u64) -> bool,
                    ) -> bool {
                        if ext_match(rest, s, o, steps) {
                            return true;
                        }
                        (1..=s.len()).any(|k| alt(&s[..k], steps) && reps(&s[k..], rest, o, steps, alt))
                    }
                    if c == '*' {
                        reps(s, rest, o, steps, &alt_matches)
                    } else {
                        (0..=s.len()).any(|k| alt_matches(&s[..k], steps) && reps(&s[k..], rest, o, steps, &alt_matches))
                    }
                }
            };
        }
    }
    match c {
        '*' => {
            // Consecutive stars act as one.
            let mut i = 1;
            while p.get(i) == Some(&'*') && !(o.extglob && p.get(i + 1) == Some(&'(')) {
                i += 1;
            }
            (0..=s.len()).any(|k| ext_match(&p[i..], &s[k..], o, steps))
        }
        '?' => !s.is_empty() && ext_match(&p[1..], &s[1..], o, steps),
        '[' => {
            let Some(&first) = s.first() else { return false };
            match match_bracket_nocase(p, 0, first, o.nocase) {
                Some((ok, next)) => ok && ext_match(&p[next..], &s[1..], o, steps),
                None => first == '[' && ext_match(&p[1..], &s[1..], o, steps),
            }
        }
        '\\' if p.len() > 1 => !s.is_empty() && same_char(p[1], s[0], o.nocase) && ext_match(&p[2..], &s[1..], o, steps),
        _ => !s.is_empty() && same_char(c, s[0], o.nocase) && ext_match(&p[1..], &s[1..], o, steps),
    }
}

fn match_bracket_nocase(p: &[char], start: usize, c: char, nocase: bool) -> Option<(bool, usize)> {
    match_bracket_impl(p, start, c, nocase)
}

fn match_from(p: &[char], s: &[char]) -> bool {
    let (mut pi, mut si) = (0, 0);
    // Position to resume from when a later mismatch forces the last `*`
    // to swallow one more character. Classic linear-time backtracking.
    let mut star: Option<(usize, usize)> = None;
    while si < s.len() {
        if pi < p.len() {
            match p[pi] {
                '*' => {
                    star = Some((pi, si));
                    pi += 1;
                    continue;
                }
                '?' => {
                    pi += 1;
                    si += 1;
                    continue;
                }
                '[' => {
                    if let Some((ok, next)) = match_bracket(p, pi, s[si]) {
                        if ok {
                            pi = next;
                            si += 1;
                            continue;
                        }
                    } else if s[si] == '[' {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                }
                '\\' if pi + 1 < p.len() => {
                    if p[pi + 1] == s[si] {
                        pi += 2;
                        si += 1;
                        continue;
                    }
                }
                c => {
                    if c == s[si] {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                }
            }
        }
        match star {
            Some((sp, ss)) => {
                pi = sp + 1;
                si = ss + 1;
                star = Some((sp, ss + 1));
            }
            None => return false,
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

/// Matches one character against the bracket expression starting at
/// `p[start] == '['`. Returns None when the bracket is not terminated, in
/// which case POSIX treats `[` as an ordinary character.
fn match_bracket(p: &[char], start: usize, c: char) -> Option<(bool, usize)> {
    match_bracket_impl(p, start, c, false)
}

fn match_bracket_impl(p: &[char], start: usize, c: char, nocase: bool) -> Option<(bool, usize)> {
    let mut i = start + 1;
    let negate = matches!(p.get(i), Some('!') | Some('^'));
    if negate {
        i += 1;
    }
    let test_char = |pred: &dyn Fn(char) -> bool| -> bool {
        if pred(c) {
            return true;
        }
        if nocase {
            for alt in c.to_lowercase().chain(c.to_uppercase()) {
                if alt != c && pred(alt) {
                    return true;
                }
            }
        }
        false
    };
    let mut matched = false;
    let mut first = true;
    loop {
        let ch = *p.get(i)?;
        if ch == ']' && !first {
            i += 1;
            break;
        }
        first = false;
        if ch == '[' && p.get(i + 1) == Some(&':') {
            let rest: String = p[i + 2..].iter().collect();
            if let Some(end) = rest.find(":]") {
                let class = &rest[..end];
                if test_char(&|x| class_matches(class, x)) {
                    matched = true;
                }
                i += 2 + class.chars().count() + 2;
                continue;
            }
        }
        let (lo, after) = if ch == '\\' && i + 1 < p.len() { (p[i + 1], i + 2) } else { (ch, i + 1) };
        if p.get(after) == Some(&'-') && p.get(after + 1).is_some_and(|&x| x != ']') {
            let (hi, next) = if p[after + 1] == '\\' && after + 2 < p.len() {
                (p[after + 2], after + 3)
            } else {
                (p[after + 1], after + 2)
            };
            if test_char(&|x| lo <= x && x <= hi) {
                matched = true;
            }
            i = next;
        } else {
            if test_char(&|x| lo == x) {
                matched = true;
            }
            i = after;
        }
    }
    Some((matched != negate, i))
}

fn class_matches(class: &str, c: char) -> bool {
    match class {
        "alpha" => c.is_alphabetic(),
        "digit" => c.is_ascii_digit(),
        "alnum" => c.is_alphanumeric(),
        "upper" => c.is_uppercase(),
        "lower" => c.is_lowercase(),
        "space" => c.is_whitespace(),
        "blank" => c == ' ' || c == '\t',
        "punct" => c.is_ascii_punctuation(),
        "print" => !c.is_control(),
        "graph" => !c.is_control() && !c.is_whitespace(),
        "cntrl" => c.is_control(),
        "xdigit" => c.is_ascii_hexdigit(),
        _ => false,
    }
}

/// Pathname expansion. Returns the sorted matches; empty when nothing
/// matched, in which case the caller keeps the word as written.
pub fn glob(pat: &str) -> Vec<String> {
    glob_with(pat, GlobOpts::default())
}

/// Every entry below `dir` (which ends in `/` or is empty for the current
/// directory), depth first in name order; directories only when
/// `dirs_only`. Symbolic links to directories are not followed, as in bash.
fn walk(dir: &str, dotglob: bool, dirs_only: bool, out: &mut Vec<String>) {
    let path = if dir.is_empty() { std::path::PathBuf::from(".") } else { crate::bytes::to_path_buf(dir) };
    let Ok(rd) = std::fs::read_dir(&path) else { return };
    let mut names: Vec<(String, bool)> = rd
        .filter_map(|e| e.ok())
        .map(|e| (crate::bytes::decode_os(&e.file_name()), e.file_type().is_ok_and(|t| t.is_dir())))
        .filter(|(n, _)| dotglob || !n.starts_with('.'))
        .collect();
    names.sort();
    for (n, is_dir) in names {
        let full = format!("{}{}", dir, n);
        if is_dir {
            out.push(format!("{}/", full));
            walk(&format!("{}/", full), dotglob, dirs_only, out);
        } else if !dirs_only {
            out.push(full);
        }
    }
}

pub fn glob_with(pat: &str, opts: GlobOpts) -> Vec<String> {
    let extglob = opts.matching.extglob;
    let dirs_wanted = pat.ends_with('/');
    // Entries that keep their trailing slash: the directory `d/**` starts in.
    let mut keep_slash: Vec<String> = Vec::new();
    let absolute = pat.starts_with('/');
    let comps: Vec<&str> = pat.split('/').filter(|c| !c.is_empty()).collect();
    let mut results = vec![if absolute { "/".to_string() } else { String::new() }];
    for (idx, comp) in comps.iter().enumerate() {
        let last = idx == comps.len() - 1;
        let mut next = Vec::new();
        if opts.globstar && *comp == "**" {
            for base in &results {
                let mut found = Vec::new();
                walk(base, opts.dotglob, !last || dirs_wanted, &mut found);
                if last {
                    // `**` last: the directory itself and everything below.
                    if !base.is_empty() && !dirs_wanted {
                        keep_slash.push(base.clone());
                        next.push(base.clone());
                    }
                    next.extend(found);
                } else {
                    // `a/**/b`: zero or more directories in between.
                    next.push(base.clone());
                    next.extend(found);
                }
            }
            next.dedup();
            results = next;
            if results.is_empty() {
                return results;
            }
            continue;
        }
        for base in &results {
            if !has_wildcards_with(comp, extglob) {
                let path = format!("{}{}", base, unescape(comp));
                if last {
                    let pb = crate::bytes::to_path_buf(&path);
                    let ok = if dirs_wanted { pb.is_dir() } else { std::fs::symlink_metadata(&pb).is_ok() };
                    if ok {
                        next.push(path);
                    }
                } else if crate::bytes::to_path_buf(&path).is_dir() {
                    next.push(format!("{}/", path));
                }
                continue;
            }
            let dir = if base.is_empty() { std::path::PathBuf::from(".") } else { crate::bytes::to_path_buf(base) };
            let Ok(rd) = std::fs::read_dir(&dir) else { continue };
            // Hidden files only match a pattern that starts with a literal dot.
            let want_hidden = comp.starts_with('.') || comp.starts_with("\\.");
            let mut names: Vec<String> = rd
                .filter_map(|e| e.ok())
                .map(|e| crate::bytes::decode_os(&e.file_name()))
                .filter(|n| want_hidden || (opts.dotglob && n != "." && n != "..") || !n.starts_with('.'))
                .filter(|n| matches_with(comp, n, opts.matching))
                .collect();
            names.sort();
            for n in names {
                let path = format!("{}{}", base, n);
                if last && !dirs_wanted {
                    next.push(path);
                } else if crate::bytes::to_path_buf(&path).is_dir() {
                    next.push(format!("{}/", path));
                }
            }
        }
        results = next;
        if results.is_empty() {
            return results;
        }
    }
    if pat.ends_with('/') {
        // Keep the trailing slash the user typed.
    } else {
        for r in results.iter_mut() {
            if r.len() > 1 && r.ends_with('/') && !keep_slash.contains(r) {
                r.pop();
            }
        }
    }
    results.sort();
    results
}

#[cfg(test)]
mod tests {
    use super::matches;

    #[test]
    fn wildcards() {
        assert!(matches("*.rs", "main.rs"));
        assert!(!matches("*.rs", "main.c"));
        assert!(matches("a?c", "abc"));
        assert!(matches("[a-c]x", "bx"));
        assert!(!matches("[!a-c]x", "bx"));
        assert!(matches("[[:digit:]]*", "1abc"));
        assert!(matches("\\*", "*"));
        assert!(!matches("\\*", "x"));
        assert!(matches("[", "["));
        assert!(matches("*a*b*", "xxaxxbxx"));
        assert!(matches("", ""));
        assert!(matches("[]]", "]"));
    }
}
