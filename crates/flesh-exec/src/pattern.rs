//! Shell pattern matching (`case`, `${x%pat}`, pathname expansion).
//!
//! Patterns arrive as strings where a backslash protects the next
//! character: the expander escapes everything that was quoted in the
//! source, so quoted `*` never acts as a wildcard.

pub fn has_wildcards(pat: &str) -> bool {
    let mut it = pat.chars();
    while let Some(c) = it.next() {
        match c {
            '\\' => {
                it.next();
            }
            '*' | '?' | '[' => return true,
            _ => {}
        }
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
    let p: Vec<char> = pat.chars().collect();
    let s: Vec<char> = s.chars().collect();
    match_from(&p, &s)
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
    let mut i = start + 1;
    let negate = matches!(p.get(i), Some('!') | Some('^'));
    if negate {
        i += 1;
    }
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
                if class_matches(class, c) {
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
            if lo <= c && c <= hi {
                matched = true;
            }
            i = next;
        } else {
            if lo == c {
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
    let absolute = pat.starts_with('/');
    let comps: Vec<&str> = pat.split('/').filter(|c| !c.is_empty()).collect();
    let mut results = vec![if absolute { "/".to_string() } else { String::new() }];
    for (idx, comp) in comps.iter().enumerate() {
        let last = idx == comps.len() - 1;
        let mut next = Vec::new();
        for base in &results {
            if !has_wildcards(comp) {
                let path = format!("{}{}", base, unescape(comp));
                if last {
                    if std::fs::symlink_metadata(&path).is_ok() {
                        next.push(path);
                    }
                } else if std::path::Path::new(&path).is_dir() {
                    next.push(format!("{}/", path));
                }
                continue;
            }
            let dir = if base.is_empty() { "." } else { base.as_str() };
            let Ok(rd) = std::fs::read_dir(dir) else { continue };
            // Hidden files only match a pattern that starts with a literal dot.
            let want_hidden = comp.starts_with('.') || comp.starts_with("\\.");
            let mut names: Vec<String> = rd
                .filter_map(|e| e.ok())
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .filter(|n| want_hidden || !n.starts_with('.'))
                .filter(|n| matches(comp, n))
                .collect();
            names.sort();
            for n in names {
                let path = format!("{}{}", base, n);
                if last {
                    next.push(path);
                } else if std::path::Path::new(&path).is_dir() {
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
            if r.len() > 1 && r.ends_with('/') {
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
