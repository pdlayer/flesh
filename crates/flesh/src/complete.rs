//! Tab completion: works out what is being completed at the cursor
//! (command, argument, file, variable, option) and produces candidates,
//! quoted for the place they are inserted.

use std::cell::RefCell;
use std::collections::HashMap;

use flesh_builtins::complete::{self as gen, Context};
use flesh_exec::{sys, Shell};
use flesh_line::{Candidate, Completion};

/// Words after which the next word is a command again.
const COMMAND_KEYWORDS: &[&str] = &["if", "then", "else", "elif", "do", "while", "until", "!", "{", "time"];
/// Commands that run another command given as their argument.
const PRECOMMANDS: &[&str] = &["sudo", "doas", "env", "exec", "command", "nohup", "nice", "xargs", "elev", "watch", "builtin"];

#[derive(Debug, Clone)]
struct Word {
    start: usize,
    value: String,
}

#[derive(Debug)]
struct Line {
    /// Words of the command the cursor is in, before the current word.
    words: Vec<Word>,
    /// The word being completed: where it starts and its unquoted value.
    current: Word,
    /// Quote open at the cursor, if any.
    quote: Option<char>,
    /// The token before the current word was a redirection operator.
    after_redirect: bool,
}

/// Splits the text before the cursor the way the shell will, enough to
/// know which word is being completed. Only the last command matters:
/// separators and pipes start a new one.
fn analyze(chars: &[char]) -> Line {
    let mut words: Vec<Word> = Vec::new();
    let mut cur: Option<Word> = None;
    let mut quote: Option<char> = None;
    let mut after_redirect = false;
    let mut last_was_redirect = false;
    let mut i = 0;
    let finish = |cur: &mut Option<Word>, words: &mut Vec<Word>, last_redirect: &mut bool, after: &mut bool| {
        if let Some(w) = cur.take() {
            words.push(w);
            *after = *last_redirect;
            *last_redirect = false;
        }
    };
    while i < chars.len() {
        let c = chars[i];
        match quote {
            Some('\'') => {
                if c == '\'' {
                    quote = None;
                } else {
                    cur.as_mut().unwrap().value.push(c);
                }
            }
            Some(_) => {
                if c == '"' {
                    quote = None;
                } else if c == '\\' && i + 1 < chars.len() && "$`\"\\".contains(chars[i + 1]) {
                    i += 1;
                    cur.as_mut().unwrap().value.push(chars[i]);
                } else {
                    cur.as_mut().unwrap().value.push(c);
                }
            }
            None => match c {
                ' ' | '\t' => finish(&mut cur, &mut words, &mut last_was_redirect, &mut after_redirect),
                ';' | '&' | '|' | '(' | ')' | '\n' | '`' => {
                    cur = None;
                    words.clear();
                    last_was_redirect = false;
                    after_redirect = false;
                }
                '<' | '>' => {
                    // `2>` : the digits belong to the operator.
                    if cur.as_ref().is_some_and(|w| w.value.chars().all(|d| d.is_ascii_digit())) {
                        cur = None;
                    } else {
                        finish(&mut cur, &mut words, &mut last_was_redirect, &mut after_redirect);
                    }
                    last_was_redirect = true;
                }
                '\'' | '"' => {
                    cur.get_or_insert(Word { start: i, value: String::new() });
                    quote = Some(c);
                }
                '\\' => {
                    let w = cur.get_or_insert(Word { start: i, value: String::new() });
                    if i + 1 < chars.len() {
                        i += 1;
                        w.value.push(chars[i]);
                    }
                }
                c => {
                    if c == '$' && chars.get(i + 1) == Some(&'(') {
                        cur = None;
                        words.clear();
                        i += 2;
                        continue;
                    }
                    cur.get_or_insert(Word { start: i, value: String::new() }).value.push(c);
                }
            },
        }
        i += 1;
    }
    let current = match cur {
        Some(w) => {
            after_redirect = last_was_redirect;
            w
        }
        None => {
            after_redirect = last_was_redirect;
            Word { start: chars.len(), value: String::new() }
        }
    };
    Line { words, current, quote, after_redirect }
}

fn is_assignment(w: &str) -> bool {
    w.split_once('=').is_some_and(|(n, _)| flesh_syntax::is_name(n))
}

/// Escapes text for insertion where the cursor is: inside quotes only
/// what the quotes do not protect, outside them every special character.
fn escape(s: &str, quote: Option<char>) -> String {
    match quote {
        Some('\'') => s.replace('\'', "'\\''"),
        Some(_) => {
            let mut o = String::new();
            for c in s.chars() {
                if "\"$`\\".contains(c) {
                    o.push('\\');
                }
                o.push(c);
            }
            o
        }
        None => {
            let mut o = String::new();
            for (i, c) in s.chars().enumerate() {
                if " \t\n'\"\\$`&|;<>()*?[]#!{}".contains(c) || (c == '~' && i == 0) {
                    o.push('\\');
                }
                o.push(c);
            }
            o
        }
    }
}

fn closing(quote: Option<char>) -> String {
    quote.map(|q| q.to_string()).unwrap_or_default()
}

thread_local! {
    static HELP_CACHE: RefCell<HashMap<String, Vec<(String, String)>>> = RefCell::new(HashMap::new());
}

/// Options a program lists in its `--help` output. The program runs with
/// no input and is killed after a second, and each one is asked once per
/// session.
fn help_options(path: &str, name: &str) -> Vec<(String, String)> {
    if let Some(v) = HELP_CACHE.with(|c| c.borrow().get(path).cloned()) {
        return v;
    }
    let text = run_help(path, name);
    let opts = parse_help(&text);
    HELP_CACHE.with(|c| c.borrow_mut().insert(path.to_string(), opts.clone()));
    opts
}

fn run_help(path: &str, name: &str) -> String {
    let Ok((r, w)) = sys::pipe() else { return String::new() };
    match sys::fork() {
        Ok(0) => {
            unsafe { libc::alarm(1) };
            if let Ok(null) = sys::open("/dev/null", libc::O_RDONLY) {
                let _ = sys::dup2(null, 0);
            }
            let _ = sys::dup2(w, 1);
            let _ = sys::dup2(w, 2);
            let env: Vec<String> = std::env::vars().map(|(k, v)| format!("{}={}", k, v)).collect();
            sys::execve(path, &[name.to_string(), "--help".to_string()], &env);
            sys::exit(127);
        }
        Ok(pid) => {
            sys::close(w);
            let mut out = sys::read_to_end(r);
            sys::close(r);
            sys::wait_pid(pid);
            out.truncate(256 * 1024);
            String::from_utf8_lossy(&out).into_owned()
        }
        Err(_) => {
            sys::close(r);
            sys::close(w);
            String::new()
        }
    }
}

/// Reads lines like `  -a, --all   do not ignore entries starting with .`
fn parse_help(text: &str) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    for line in text.lines() {
        let t = line.trim_start();
        if !t.starts_with('-') {
            continue;
        }
        let (spec, desc) = match t.find("  ").or_else(|| t.find('\t')) {
            Some(i) => (&t[..i], t[i..].trim()),
            None => (t, ""),
        };
        for tok in spec.split(|c: char| c == ',' || c.is_whitespace()) {
            if !tok.starts_with('-') || tok == "-" || tok == "--" {
                continue;
            }
            let name: String = tok.chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_').collect();
            if name.len() < 2 || !name.chars().nth(if name.starts_with("--") { 2 } else { 1 }).is_some_and(|c| c.is_ascii_alphanumeric()) {
                continue;
            }
            // `--format=FORMAT` wants a value right after the `=`.
            let takes_value = tok[name.len()..].starts_with('=');
            let opt = if takes_value { format!("{}=", name) } else { name };
            if !out.iter().any(|(o, _)| *o == opt) {
                out.push((opt, desc.chars().take(70).collect()));
            }
        }
    }
    out
}

fn plain(insert: String, suffix: &str, display: String) -> Candidate {
    Candidate { insert, suffix: suffix.to_string(), display, desc: String::new() }
}

/// File candidates for the current word. Only the last path component is
/// replaced, so whatever the user typed before it stays as typed.
fn file_candidates(sh: &Shell, chars: &[char], line: &Line, executables_only: bool) -> Completion {
    let value = &line.current.value;
    let raw_slash = chars[line.current.start..].iter().rposition(|&c| c == '/').map(|i| line.current.start + i + 1);
    let start = raw_slash.unwrap_or(line.current.start + usize::from(line.quote.is_some() && chars.get(line.current.start).is_some_and(|c| *c == '\'' || *c == '"')));
    let mut items = Vec::new();
    for shown in gen::paths(sh, value, false) {
        let name = shown.rsplit('/').next().unwrap_or(&shown).to_string();
        let dir = gen::is_dir(sh, &shown);
        if executables_only && !dir {
            let real = match shown.strip_prefix('~') {
                Some(r) => format!("{}{}", sh.get_var("HOME").unwrap_or_default(), r),
                None => shown.clone(),
            };
            if !sys::is_executable(&real) {
                continue;
            }
        }
        let suffix = if dir { "/".to_string() } else { format!("{} ", closing(line.quote)) };
        let display = if dir { format!("{}/", name) } else { name.clone() };
        items.push(Candidate { insert: escape(&name, line.quote), suffix, display, desc: String::new() });
    }
    items.sort_by(|a, b| a.display.cmp(&b.display));
    Completion { start, items }
}

pub fn complete(sh: &Shell, text: &str, cursor: usize) -> Option<Completion> {
    let all: Vec<char> = text.chars().collect();
    let chars = &all[..cursor.min(all.len())];
    let line = analyze(chars);
    let word = line.current.value.clone();
    let raw: String = chars[line.current.start..].iter().collect();

    // $NAME and ${NAME
    if line.quote != Some('\'') {
        if let Some(d) = raw.rfind('$') {
            let after = &raw[d + 1..];
            let braced = after.starts_with('{');
            let name = after.trim_start_matches('{');
            if name.chars().all(|c| c == '_' || c.is_ascii_alphanumeric()) {
                let start = line.current.start + raw[..d + 1].chars().count() + usize::from(braced);
                let mut items: Vec<Candidate> = sh
                    .vars_sorted()
                    .into_iter()
                    .filter(|(k, _)| k.starts_with(name))
                    .map(|(k, _)| plain(k.clone(), if braced { "}" } else { "" }, k.clone()))
                    .collect();
                items.dedup_by(|a, b| a.insert == b.insert);
                return Some(Completion { start, items });
            }
        }
    }

    if line.after_redirect {
        return Some(file_candidates(sh, chars, &line, false));
    }

    // Find the command word, skipping assignments, keywords and
    // precommands such as `sudo`.
    let mut command: Option<&Word> = None;
    let mut args: Vec<&Word> = Vec::new();
    let mut precommand = false;
    for w in &line.words {
        if command.is_none() {
            if is_assignment(&w.value) || COMMAND_KEYWORDS.contains(&w.value.as_str()) {
                continue;
            }
            if PRECOMMANDS.contains(&w.value.as_str()) {
                precommand = true;
                continue;
            }
            if precommand && w.value.starts_with('-') {
                continue;
            }
            command = Some(w);
        } else {
            args.push(w);
        }
    }

    let Some(cmd) = command else {
        // Command position.
        if let Some((_, value)) = word.split_once('=').filter(|_| is_assignment(&word)) {
            let _ = value;
            return Some(file_candidates(sh, chars, &line, false));
        }
        if word.contains('/') {
            return Some(file_candidates(sh, chars, &line, true));
        }
        let mut names = gen::action_words(sh, "command", &word);
        names.sort();
        names.dedup();
        let lead = if line.quote.is_some() { closing(line.quote) } else { String::new() };
        let items = names
            .into_iter()
            .map(|n| Candidate { insert: format!("{}{}", lead, escape(&n, line.quote)), suffix: format!("{} ", closing(line.quote)), display: n, desc: String::new() })
            .collect();
        return Some(Completion { start: line.current.start, items });
    };

    let name = cmd.value.rsplit('/').next().unwrap_or(&cmd.value).to_string();
    let spec = sh.completions.get(&name).or_else(|| sh.completions.get("_default")).cloned();
    if let Some(mut spec) = spec {
        let prev = args.last().map(|w| w.value.clone()).unwrap_or_else(|| cmd.value.clone());
        let mut all_words: Vec<String> = std::iter::once(cmd.value.clone()).chain(args.iter().map(|w| w.value.clone())).collect();
        all_words.push(word.clone());
        let ctx = Context { line: text, point: cursor, cword: args.len() + 1, command: &name, word: &word, prev: &prev, words: &all_words };
        let found = gen::generate(sh, &mut spec, &word, Some(&ctx));
        let filenames = spec.options.iter().any(|o| o == "filenames") || spec.actions.iter().any(|a| a == "file" || a == "directory");
        let nospace = spec.options.iter().any(|o| o == "nospace");
        let lead = if line.quote.is_some() { closing(line.quote) } else { String::new() };
        let items = found
            .into_iter()
            .map(|c| {
                let dir = filenames && gen::is_dir(sh, &c);
                let suffix = if dir {
                    "/".to_string()
                } else if nospace {
                    String::new()
                } else {
                    format!("{} ", closing(line.quote))
                };
                let display = if filenames { c.trim_end_matches('/').rsplit('/').next().unwrap_or(&c).to_string() } else { c.clone() };
                Candidate { insert: format!("{}{}", lead, escape(&c, line.quote)), suffix, display, desc: String::new() }
            })
            .collect();
        return Some(Completion { start: line.current.start, items });
    }

    if word.starts_with('-') && !sh.has_function(&cmd.value) && sh.builtin(&cmd.value).is_none() {
        if let Some(path) = sh.find_in_path(&cmd.value).filter(|p| sys::is_executable(p)) {
            let items = help_options(&path, &name)
                .into_iter()
                .filter(|(o, _)| o.starts_with(&word))
                .map(|(o, d)| {
                    let suffix = if o.ends_with('=') { String::new() } else { " ".to_string() };
                    Candidate { insert: o.clone(), suffix, display: o, desc: d }
                })
                .collect();
            return Some(Completion { start: line.current.start, items });
        }
    }

    Some(file_candidates(sh, chars, &line, false))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_current_word() {
        let l = analyze(&"echo a; git ch".chars().collect::<Vec<_>>());
        assert_eq!(l.words.iter().map(|w| w.value.as_str()).collect::<Vec<_>>(), ["git"]);
        assert_eq!(l.current.value, "ch");
        assert_eq!(l.current.start, 12);
        let l = analyze(&"cat \"my fi".chars().collect::<Vec<_>>());
        assert_eq!(l.current.value, "my fi");
        assert_eq!(l.quote, Some('"'));
        let l = analyze(&"ls > ou".chars().collect::<Vec<_>>());
        assert!(l.after_redirect);
        let l = analyze(&"ls a\\ b".chars().collect::<Vec<_>>());
        assert_eq!(l.current.value, "a b");
    }

    #[test]
    fn escaping() {
        assert_eq!(escape("my file", None), "my\\ file");
        assert_eq!(escape("it's", Some('\'')), "it'\\''s");
        assert_eq!(escape("$x", Some('"')), "\\$x");
    }

    #[test]
    fn reads_help_output() {
        let help = "Usage: ls [OPTION]...\n  -a, --all                  do not ignore entries starting with .\n      --color[=WHEN]         colorize the output\n      --format=WORD          across -x, commas -m\n";
        let opts = parse_help(help);
        let names: Vec<&str> = opts.iter().map(|(o, _)| o.as_str()).collect();
        assert_eq!(names, ["-a", "--all", "--color", "--format="]);
        assert_eq!(opts[0].1, "do not ignore entries starting with .");
    }
}
