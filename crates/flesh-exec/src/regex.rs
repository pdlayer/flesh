//! A small POSIX extended regular expression engine for `[[ =~ ]]`.
//! Written here rather than pulled in as a dependency; it covers what
//! scripts use: . [] [^] [:class:] * + ? {n,m} | () ^ $ and the common
//! \d \w \s shorthands. Matching is backtracking; the result is the
//! leftmost-longest match POSIX asks for.

#[derive(Debug, Clone)]
enum Node {
    Char(char),
    Any,
    Class(bool, Vec<Item>),
    Start,
    End,
    Group(Box<Node>, usize),
    Alt(Vec<Node>),
    Concat(Vec<Node>),
    Repeat(Box<Node>, usize, Option<usize>),
}

#[derive(Debug, Clone)]
enum Item {
    One(char),
    Range(char, char),
    Named(String),
}

/// Marks the next character of a bracket expression as a plain member.
/// `[[ =~ ]]` uses it for characters the user quoted or escaped, which
/// bash treats as literal even inside `[...]`. A private-use character, so
/// it never comes from real text.
pub const LITERAL_MARK: char = '\u{F8FF}';

pub struct Regex {
    root: Node,
    groups: usize,
}

struct P<'a> {
    c: &'a [char],
    i: usize,
    groups: usize,
}

impl P<'_> {
    fn alt(&mut self) -> Result<Node, String> {
        let mut alts = vec![self.concat()?];
        while self.c.get(self.i) == Some(&'|') {
            self.i += 1;
            alts.push(self.concat()?);
        }
        Ok(if alts.len() == 1 { alts.pop().unwrap() } else { Node::Alt(alts) })
    }

    fn concat(&mut self) -> Result<Node, String> {
        let mut items = Vec::new();
        while let Some(&c) = self.c.get(self.i) {
            if c == '|' || c == ')' {
                break;
            }
            let atom = self.atom()?;
            items.push(self.quantified(atom)?);
        }
        Ok(Node::Concat(items))
    }

    fn quantified(&mut self, mut atom: Node) -> Result<Node, String> {
        loop {
            let (min, max) = match self.c.get(self.i) {
                Some('*') => (0, None),
                Some('+') => (1, None),
                Some('?') => (0, Some(1)),
                Some('{') => {
                    let close = self.c[self.i..].iter().position(|&c| c == '}').ok_or("unterminated {")?;
                    let body: String = self.c[self.i + 1..self.i + close].iter().collect();
                    let (a, b) = match body.split_once(',') {
                        Some((a, b)) => (a.trim().parse().map_err(|_| "bad {}")?, if b.trim().is_empty() { None } else { Some(b.trim().parse().map_err(|_| "bad {}")?) }),
                        None => {
                            let n: usize = body.trim().parse().map_err(|_| "bad {}")?;
                            (n, Some(n))
                        }
                    };
                    self.i += close;
                    (a, b)
                }
                _ => return Ok(atom),
            };
            self.i += 1;
            atom = Node::Repeat(Box::new(atom), min, max);
        }
    }

    fn atom(&mut self) -> Result<Node, String> {
        let c = self.c[self.i];
        self.i += 1;
        Ok(match c {
            '.' => Node::Any,
            '^' => Node::Start,
            '$' => Node::End,
            '(' => {
                self.groups += 1;
                let n = self.groups;
                let inner = self.alt()?;
                if self.c.get(self.i) != Some(&')') {
                    return Err("missing )".into());
                }
                self.i += 1;
                Node::Group(Box::new(inner), n)
            }
            '[' => self.bracket()?,
            '\\' => {
                let e = *self.c.get(self.i).ok_or("trailing backslash")?;
                self.i += 1;
                match e {
                    'd' => Node::Class(false, vec![Item::Named("digit".into())]),
                    'D' => Node::Class(true, vec![Item::Named("digit".into())]),
                    'w' => Node::Class(false, vec![Item::Named("alnum".into()), Item::One('_')]),
                    'W' => Node::Class(true, vec![Item::Named("alnum".into()), Item::One('_')]),
                    's' => Node::Class(false, vec![Item::Named("space".into())]),
                    'S' => Node::Class(true, vec![Item::Named("space".into())]),
                    'n' => Node::Char('\n'),
                    't' => Node::Char('\t'),
                    c => Node::Char(c),
                }
            }
            c => Node::Char(c),
        })
    }

    fn bracket(&mut self) -> Result<Node, String> {
        // Marked literals from `[[ =~ ]]` (see LITERAL_MARK) count as members.
        let neg = self.c.get(self.i) == Some(&'^');
        if neg {
            self.i += 1;
        }
        let mut items = Vec::new();
        let mut first = true;
        loop {
            let c = *self.c.get(self.i).ok_or("missing ]")?;
            if c == ']' && !first {
                self.i += 1;
                break;
            }
            first = false;
            let c = if c == LITERAL_MARK {
                self.i += 1;
                *self.c.get(self.i).ok_or("missing ]")?
            } else if c == '[' && self.c.get(self.i + 1) == Some(&':') {
                let rest: String = self.c[self.i + 2..].iter().collect();
                if let Some(end) = rest.find(":]") {
                    items.push(Item::Named(rest[..end].to_string()));
                    self.i += 2 + rest[..end].chars().count() + 2;
                    continue;
                }
                c
            } else {
                c
            };
            if false {
                let rest: String = self.c[self.i + 2..].iter().collect();
                if let Some(end) = rest.find(":]") {
                    items.push(Item::Named(rest[..end].to_string()));
                    self.i += 2 + rest[..end].chars().count() + 2;
                    continue;
                }
            }
            self.i += 1;
            if self.c.get(self.i) == Some(&'-') && self.c.get(self.i + 1).is_some_and(|&x| x != ']') {
                let hi = if self.c[self.i + 1] == LITERAL_MARK && self.i + 2 < self.c.len() {
                    let h = self.c[self.i + 2];
                    self.i += 3;
                    h
                } else {
                    let h = self.c[self.i + 1];
                    self.i += 2;
                    h
                };
                items.push(Item::Range(c, hi));
            } else {
                items.push(Item::One(c));
            }
        }
        Ok(Node::Class(neg, items))
    }
}

fn named(class: &str, c: char) -> bool {
    match class {
        "alpha" => c.is_alphabetic(),
        "digit" => c.is_ascii_digit(),
        "alnum" => c.is_alphanumeric(),
        "upper" => c.is_uppercase(),
        "lower" => c.is_lowercase(),
        "space" => c.is_whitespace(),
        "blank" => c == ' ' || c == '\t',
        "punct" => c.is_ascii_punctuation(),
        "xdigit" => c.is_ascii_hexdigit(),
        "cntrl" => c.is_control(),
        "print" => !c.is_control(),
        "graph" => !c.is_control() && !c.is_whitespace(),
        _ => false,
    }
}

type Caps = Vec<Option<(usize, usize)>>;

impl Regex {
    pub fn new(pattern: &str) -> Result<Regex, String> {
        let chars: Vec<char> = pattern.chars().collect();
        let mut p = P { c: &chars, i: 0, groups: 0 };
        let root = p.alt()?;
        if p.i != chars.len() {
            return Err("unmatched )".into());
        }
        Ok(Regex { root, groups: p.groups })
    }

    /// The match POSIX (and so bash) picks: the leftmost start, and from
    /// there the longest match; groups come from the first way, in greedy
    /// order, of reaching that end. Returns the whole match and each group.
    pub fn captures(&self, text: &str) -> Option<Vec<Option<String>>> {
        self.captures_nocase(text, false)
    }

    pub fn captures_nocase(&self, text: &str, nocase: bool) -> Option<Vec<Option<String>>> {
        let s: Vec<char> = text.chars().collect();
        for start in 0..=s.len() {
            let mut caps: Caps = vec![None; self.groups + 1];
            let mut best: Option<(usize, Caps)> = None;
            // Every way of matching is tried, to find the longest; a match
            // reaching the end of the text cannot be beaten, and a budget
            // keeps pathological patterns from running away.
            let mut budget: u32 = 100_000;
            self.m(&self.root, &s, start, nocase, &mut caps, &mut |i, c: &mut Caps| {
                if best.as_ref().map_or(true, |(e, _)| i > *e) {
                    best = Some((i, c.clone()));
                }
                budget -= 1;
                i == s.len() || budget == 0
            });
            if let Some((end, mut caps)) = best {
                caps[0] = Some((start, end));
                return Some(caps.iter().map(|c| c.map(|(a, b)| s[a..b].iter().collect())).collect());
            }
        }
        None
    }

    fn m(&self, n: &Node, s: &[char], i: usize, nocase: bool, caps: &mut Caps, k: &mut dyn FnMut(usize, &mut Caps) -> bool) -> bool {
        match n {
            Node::Char(c) => {
                s.get(i).is_some_and(|&x| eq_char(*c, x, nocase)) && k(i + 1, caps)
            }
            Node::Any => i < s.len() && k(i + 1, caps),
            Node::Class(neg, items) => {
                let Some(&c) = s.get(i) else { return false };
                let hit = items.iter().any(|it| class_item_matches(it, c, nocase));
                hit != *neg && k(i + 1, caps)
            }
            Node::Start => i == 0 && k(i, caps),
            Node::End => i == s.len() && k(i, caps),
            Node::Group(inner, idx) => {
                let idx = *idx;
                let saved = caps[idx];
                let ok = self.m(inner, s, i, nocase, caps, &mut |j, caps: &mut Caps| {
                    let before = caps[idx];
                    caps[idx] = Some((i, j));
                    if k(j, caps) {
                        return true;
                    }
                    caps[idx] = before;
                    false
                });
                if !ok {
                    caps[idx] = saved;
                }
                ok
            }
            Node::Alt(alts) => alts.iter().any(|a| self.m(a, s, i, nocase, caps, k)),
            Node::Concat(items) => self.seq(items, s, i, nocase, caps, k),
            Node::Repeat(inner, min, max) => self.rep(inner, *min, *max, 0, s, i, nocase, caps, k),
        }
    }

    fn seq(&self, items: &[Node], s: &[char], i: usize, nocase: bool, caps: &mut Caps, k: &mut dyn FnMut(usize, &mut Caps) -> bool) -> bool {
        match items.split_first() {
            None => k(i, caps),
            Some((first, rest)) => self.m(first, s, i, nocase, caps, &mut |j, caps: &mut Caps| self.seq(rest, s, j, nocase, caps, k)),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn rep(&self, n: &Node, min: usize, max: Option<usize>, count: usize, s: &[char], i: usize, nocase: bool, caps: &mut Caps, k: &mut dyn FnMut(usize, &mut Caps) -> bool) -> bool {
        // Greedy: try one more repetition first. An iteration that consumes
        // nothing ends the loop once `min` is satisfied, so `(a*)*` terminates
        // while `(a*){2}` still matches `""`.
        if max.map_or(true, |m| count < m) {
            let more = self.m(n, s, i, nocase, caps, &mut |j, caps: &mut Caps| {
                (j > i || count < min) && self.rep(n, min, max, count + 1, s, j, nocase, caps, k)
            });
            if more {
                return true;
            }
        }
        count >= min && k(i, caps)
    }
}

fn eq_char(a: char, b: char, nocase: bool) -> bool {
    a == b || (nocase && a.to_lowercase().eq(b.to_lowercase()))
}

fn class_item_matches(it: &Item, c: char, nocase: bool) -> bool {
    let check = |x: char| match it {
        Item::One(a) => *a == x,
        Item::Range(a, b) => *a <= x && x <= *b,
        Item::Named(n) => named(n, x),
    };
    if check(c) {
        return true;
    }
    if nocase {
        for alt in c.to_lowercase().chain(c.to_uppercase()) {
            if alt != c && check(alt) {
                return true;
            }
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::Regex;

    fn caps(p: &str, t: &str) -> Option<Vec<Option<String>>> {
        Regex::new(p).unwrap().captures(t)
    }

    #[test]
    fn matches() {
        assert!(caps("^a.c$", "abc").is_some());
        assert!(caps("^a.c$", "abcd").is_none());
        assert_eq!(caps("([0-9]+)-([a-z]+)", "id 42-ab!").unwrap(), [Some("42-ab".into()), Some("42".into()), Some("ab".into())]);
        assert!(caps("^(foo|bar)+$", "foobarfoo").is_some());
        assert!(caps("^x{2,3}$", "xxxx").is_none());
        assert!(caps("^[[:alpha:]_][[:alnum:]_]*$", "_ab1").is_some());
        assert!(caps("^[^a-c]$", "d").is_some());
        assert!(caps(r"^\d+\.\d+$", "3.14").is_some());
        assert!(caps("(a*)*b", "aaab").is_some());
    }
}
