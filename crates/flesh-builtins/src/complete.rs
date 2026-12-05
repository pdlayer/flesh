//! `complete` and `compgen`, compatible with bash's options, and the
//! candidate generators the line editor's Tab completion shares with them.

use flesh_exec::{pattern, sys, CompSpec, JobState, Shell};

use crate::usage;
use crate::vars::shell_quote;

pub const KEYWORDS: &[&str] =
    &["if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for", "in", "{", "}", "!"];

/// Short flags and the action each stands for.
const SHORT: &[(char, &str)] = &[
    ('a', "alias"),
    ('b', "builtin"),
    ('c', "command"),
    ('d', "directory"),
    ('e', "export"),
    ('f', "file"),
    ('g', "group"),
    ('j', "job"),
    ('k', "keyword"),
    ('s', "service"),
    ('u', "user"),
    ('v', "variable"),
];

const ACTIONS: &[&str] = &[
    "alias", "arrayvar", "binding", "builtin", "command", "directory", "disabled", "enabled", "export", "file",
    "function", "group", "helptopic", "hostname", "job", "keyword", "running", "service", "setopt", "shopt",
    "signal", "stopped", "user", "variable",
];

/// What the command line looks like, for `-F` and `-C` helpers.
pub struct Context<'a> {
    pub line: &'a str,
    pub point: usize,
    pub cword: usize,
    pub command: &'a str,
    pub word: &'a str,
    pub prev: &'a str,
    /// All words of the command line, for COMP_WORDS.
    pub words: &'a [String],
}

fn read_names(path: &str, field: usize) -> Vec<String> {
    std::fs::read_to_string(path)
        .map(|t| {
            t.lines()
                .filter(|l| !l.trim_start().starts_with('#'))
                .filter_map(|l| l.split(':').nth(field).map(str::to_string))
                .filter(|n| !n.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

fn hosts() -> Vec<String> {
    std::fs::read_to_string("/etc/hosts")
        .map(|t| {
            t.lines()
                .filter(|l| !l.trim_start().starts_with('#'))
                .flat_map(|l| l.split_whitespace().skip(1).map(str::to_string).collect::<Vec<_>>())
                .collect()
        })
        .unwrap_or_default()
}

/// Executable names found in PATH.
pub fn path_commands(sh: &Shell, prefix: &str) -> Vec<String> {
    let path = sh.get_var("PATH").unwrap_or_default();
    let mut out = Vec::new();
    for dir in path.split(':').filter(|d| !d.is_empty()) {
        let Ok(rd) = std::fs::read_dir(dir) else { continue };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with(prefix) && sys::is_executable(&format!("{}/{}", dir, name)) {
                out.push(name);
            }
        }
    }
    out
}

/// Files (or only directories) whose path starts with `word`, written the
/// way the user started writing them: `~/Doc` stays `~/Documents`.
pub fn paths(sh: &Shell, word: &str, dirs_only: bool) -> Vec<String> {
    let (shown_dir, name_prefix) = match word.rfind('/') {
        Some(i) => (&word[..=i], &word[i + 1..]),
        None => ("", word),
    };
    let real_dir = if let Some(rest) = shown_dir.strip_prefix('~') {
        let home = sh.get_var("HOME").unwrap_or_default();
        format!("{}{}", home, rest)
    } else {
        shown_dir.to_string()
    };
    let read_from = if real_dir.is_empty() { ".".to_string() } else { real_dir.clone() };
    let Ok(rd) = std::fs::read_dir(&read_from) else { return Vec::new() };
    let mut out = Vec::new();
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().into_owned();
        if !name.starts_with(name_prefix) {
            continue;
        }
        // Hidden files only when the user started typing a dot.
        if name.starts_with('.') && !name_prefix.starts_with('.') {
            continue;
        }
        if dirs_only && !std::path::Path::new(&format!("{}{}", real_dir, name)).is_dir() {
            continue;
        }
        out.push(format!("{}{}", shown_dir, name));
    }
    out
}

pub fn is_dir(sh: &Shell, shown: &str) -> bool {
    let real = match shown.strip_prefix('~') {
        Some(rest) => format!("{}{}", sh.get_var("HOME").unwrap_or_default(), rest),
        None => shown.to_string(),
    };
    std::path::Path::new(&real).is_dir()
}

/// Candidates for one action, already filtered by `word`.
pub fn action_words(sh: &Shell, action: &str, word: &str) -> Vec<String> {
    let all: Vec<String> = match action {
        "alias" => sh.aliases.keys().cloned().collect(),
        "builtin" | "enabled" | "helptopic" => sh.builtin_names(),
        "function" => sh.function_names(),
        "keyword" => KEYWORDS.iter().map(|s| s.to_string()).collect(),
        "command" => {
            let mut v: Vec<String> = sh.aliases.keys().cloned().collect();
            v.extend(sh.builtin_names());
            v.extend(sh.function_names());
            v.extend(KEYWORDS.iter().map(|s| s.to_string()));
            v.extend(path_commands(sh, word));
            v
        }
        "file" => return paths(sh, word, false),
        "directory" => return paths(sh, word, true),
        "variable" => sh.vars_sorted().into_iter().map(|(k, _)| k.clone()).collect(),
        "export" => sh.vars_sorted().into_iter().filter(|(_, v)| v.exported).map(|(k, _)| k.clone()).collect(),
        "user" => read_names("/etc/passwd", 0),
        "group" => read_names("/etc/group", 0),
        "hostname" => hosts(),
        "job" | "running" | "stopped" => sh
            .jobs
            .iter()
            .filter(|j| match action {
                "running" => j.state() == JobState::Running,
                "stopped" => j.state() == JobState::Stopped,
                _ => true,
            })
            .filter_map(|j| j.desc.split_whitespace().next().map(str::to_string))
            .collect(),
        "signal" => sys::all_signals().into_iter().map(|(n, _)| format!("SIG{}", n)).collect(),
        "setopt" => flesh_exec::OPTION_NAMES.iter().map(|(n, _)| n.to_string()).collect(),
        "service" => std::fs::read_dir("/etc/init.d")
            .map(|rd| rd.flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    };
    all.into_iter().filter(|c| c.starts_with(word)).collect()
}

/// What a `-F` function or `-C` command produced.
#[derive(Default)]
struct HelperOut {
    words: Vec<String>,
    /// `compopt` changes made by the function: (on, option).
    opts: Vec<(bool, String)>,
    /// The function returned 124 after defining a completion for the
    /// command, and that completion was used instead.
    loaded: bool,
}

/// Runs a `-F` function or `-C` command in a detached child and takes its
/// output lines as candidates; with arrays on, COMPREPLY is collected as
/// in bash. A function returning 124 has loaded a completion for the
/// command (bash-completion's `complete -D` loader does this): the new
/// function is called right away. The child reports `compopt` changes and
/// such loads after the candidates, on lines starting with RS (\x1e).
fn run_helper(sh: &Shell, helper: &str, ctx: &Context, is_function: bool) -> HelperOut {
    let arrays = sh.opts.arrays;
    let mut setup = String::new();
    if arrays {
        let w: Vec<String> = ctx.words.iter().map(|w| shell_quote(w)).collect();
        setup.push_str(&format!("COMP_WORDS=({}); COMPREPLY=(); ", w.join(" ")));
    }
    setup.push_str(&format!(
        "COMP_LINE={}; COMP_POINT={}; COMP_CWORD={}; COMP_KEY=9; COMP_TYPE=9",
        shell_quote(ctx.line),
        ctx.point,
        ctx.cword
    ));
    let args = format!("{} {} {}", shell_quote(ctx.command), shell_quote(ctx.word), shell_quote(ctx.prev));
    let command = ctx.command.to_string();
    let call = format!("{} {}", helper, args);
    let text = sh.run_detached(3, |c| {
        c.run_source(&setup);
        c.comp_opts = Some(Vec::new());
        c.run_source(&call);
        let mut loaded = false;
        if is_function && c.status == 124 {
            let next = c.completions.get(&command).and_then(|s| s.function.clone()).filter(|f| f != helper);
            if let Some(f) = next {
                loaded = true;
                if arrays {
                    c.run_source("COMPREPLY=()");
                }
                c.run_source(&format!("{} {}", f, args));
            }
        }
        let mut out = String::new();
        if arrays {
            for v in c.array_values("COMPREPLY") {
                out.push_str(&v);
                out.push('\n');
            }
        }
        for (on, name) in c.comp_opts.take().unwrap_or_default() {
            out.push_str(&format!("\x1eopt {}{}\n", if on { '-' } else { '+' }, name));
        }
        if loaded {
            out.push_str("\x1eloaded\n");
        }
        c.out(&out);
    });
    let mut res = HelperOut::default();
    for line in text.lines() {
        if let Some(ctl) = line.strip_prefix('\x1e') {
            if let Some(o) = ctl.strip_prefix("opt ") {
                res.opts.push((o.starts_with('-'), o[1..].to_string()));
            } else if ctl == "loaded" {
                res.loaded = true;
            }
        } else if !line.is_empty() {
            res.words.push(line.to_string());
        }
    }
    res
}

fn apply_opts(spec: &mut CompSpec, changes: &[(bool, String)]) {
    for (on, name) in changes {
        spec.options.retain(|o| o != name);
        if *on {
            spec.options.push(name.clone());
        }
    }
}

/// All candidates a specification produces for `word`. `compopt` calls
/// made by a completion function change `spec.options`, so the caller
/// sees options such as nospace or filenames the function turned on.
pub fn generate(sh: &Shell, spec: &mut CompSpec, word: &str, ctx: Option<&Context>) -> Vec<String> {
    let mut out = Vec::new();
    for a in &spec.actions {
        out.extend(action_words(sh, a, word));
    }
    if let Some(list) = &spec.wordlist {
        out.extend(expand_wordlist(sh, list).into_iter().filter(|w| w.starts_with(word)));
    }
    if let Some(ctx) = ctx {
        if let Some(f) = spec.function.clone() {
            let r = run_helper(sh, &f, ctx, true);
            out.extend(r.words);
            apply_opts(spec, &r.opts);
            if r.loaded && !ctx.command.is_empty() {
                sh.pending_comp_loads.borrow_mut().push(ctx.command.to_string());
            }
        }
        if let Some(c) = spec.command.clone() {
            out.extend(run_helper(sh, &c, ctx, false).words);
        }
    }
    if let Some(filter) = &spec.filter {
        let (invert, pat) = match filter.strip_prefix('!') {
            Some(p) => (true, p),
            None => (false, filter.as_str()),
        };
        let pat = pat.replace('&', word);
        let mo = sh.opts.match_opts(false);
        out.retain(|c| pattern::matches_with(&pat, c, mo) == invert);
    }
    if spec.options.iter().any(|o| o == "plusdirs") {
        out.extend(paths(sh, word, true));
    }
    if out.is_empty() && spec.options.iter().any(|o| o == "default" || o == "bashdefault") {
        out = paths(sh, word, false);
    }
    if out.is_empty() && spec.options.iter().any(|o| o == "dirnames") {
        out = paths(sh, word, true);
    }
    if !spec.options.iter().any(|o| o == "nosort") {
        out.sort();
    }
    out.dedup();
    out.into_iter().map(|c| format!("{}{}{}", spec.prefix, c, spec.suffix)).collect()
}

/// Parses the options shared by `complete` and `compgen`. Returns the spec
/// and the remaining operands.
fn parse_spec<'a>(name: &str, args: &'a [String], spec: &mut CompSpec, flags: &mut Vec<char>) -> Result<&'a [String], String> {
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            return Ok(&args[i + 1..]);
        }
        if !a.starts_with('-') || a.len() == 1 {
            break;
        }
        let chars: Vec<char> = a[1..].chars().collect();
        let mut j = 0;
        while j < chars.len() {
            let c = chars[j];
            let needs_arg = matches!(c, 'o' | 'A' | 'W' | 'F' | 'C' | 'X' | 'P' | 'S' | 'G');
            let value = if needs_arg {
                let rest: String = chars[j + 1..].iter().collect();
                j = chars.len();
                if !rest.is_empty() {
                    rest
                } else {
                    i += 1;
                    args.get(i).cloned().ok_or_else(|| format!("{}: -{}: option requires an argument", name, c))?
                }
            } else {
                j += 1;
                String::new()
            };
            match c {
                'o' => spec.options.push(value),
                'A' => {
                    if !ACTIONS.contains(&value.as_str()) {
                        return Err(format!("{}: {}: invalid action name", name, value));
                    }
                    spec.actions.push(value);
                }
                'W' => spec.wordlist = Some(value),
                'F' => spec.function = Some(value),
                'C' => spec.command = Some(value),
                'X' => spec.filter = Some(value),
                'P' => spec.prefix = value,
                'S' => spec.suffix = value,
                'G' => {
                    // Glob patterns: matched against files in the directory.
                    spec.actions.push("file".into());
                    spec.filter = Some(format!("!{}", value));
                }
                'p' | 'r' | 'D' | 'E' | 'I' => flags.push(c),
                c => match SHORT.iter().find(|(s, _)| *s == c) {
                    Some((_, action)) => spec.actions.push(action.to_string()),
                    None => return Err(format!("{}: -{}: invalid option", name, c)),
                },
            }
        }
        i += 1;
    }
    Ok(&args[i..])
}

fn print_spec(name: &str, s: &CompSpec) -> String {
    let mut parts = vec!["complete".to_string()];
    for o in &s.options {
        parts.push(format!("-o {}", o));
    }
    for a in &s.actions {
        match SHORT.iter().find(|(_, n)| n == a) {
            Some((c, _)) => parts.push(format!("-{}", c)),
            None => parts.push(format!("-A {}", a)),
        }
    }
    let mut opt = |flag: &str, v: &Option<String>| {
        if let Some(v) = v {
            parts.push(format!("{} {}", flag, shell_quote(v)));
        }
    };
    opt("-W", &s.wordlist);
    opt("-X", &s.filter);
    opt("-F", &s.function);
    opt("-C", &s.command);
    if !s.prefix.is_empty() {
        parts.push(format!("-P {}", shell_quote(&s.prefix)));
    }
    if !s.suffix.is_empty() {
        parts.push(format!("-S {}", shell_quote(&s.suffix)));
    }
    parts.push(match name {
        "_default" => "-D".to_string(),
        "_empty" => "-E".to_string(),
        "_initial" => "-I".to_string(),
        n => n.to_string(),
    });
    parts.join(" ")
}

pub fn complete(sh: &mut Shell, args: &[String]) -> i32 {
    let mut spec = CompSpec::default();
    let mut flags = Vec::new();
    let names = match parse_spec("complete", &args[1..], &mut spec, &mut flags) {
        Ok(n) => n.to_vec(),
        Err(e) => {
            sh.error(&e);
            return 2;
        }
    };
    let mut names: Vec<String> = names;
    // -D and -E name the default and empty-line specifications.
    if flags.contains(&'D') {
        names.push("_default".into());
    }
    if flags.contains(&'E') {
        names.push("_empty".into());
    }
    if flags.contains(&'I') {
        names.push("_initial".into());
    }
    if flags.contains(&'r') {
        if names.is_empty() {
            sh.completions.clear();
        }
        for n in &names {
            sh.completions.remove(n);
        }
        return 0;
    }
    if flags.contains(&'p') || (names.is_empty() && spec == CompSpec::default()) {
        let mut keys: Vec<&String> = if names.is_empty() { sh.completions.keys().collect() } else { names.iter().collect() };
        keys.sort();
        let mut out = String::new();
        let mut st = 0;
        for k in keys {
            match sh.completions.get(k) {
                Some(s) => {
                    out.push_str(&print_spec(k, s));
                    out.push('\n');
                }
                None => {
                    sh.error(&format!("complete: {}: no completion specification", k));
                    st = 1;
                }
            }
        }
        sh.out(&out);
        return st;
    }
    if names.is_empty() {
        return usage(sh, "complete", "usage: complete [-abcdefgjksuv] [-o option] [-A action] [-W wordlist] [-F function] [-C command] [-X filter] [-P prefix] [-S suffix] name...");
    }
    for n in names {
        sh.completions.insert(n, spec.clone());
    }
    0
}

pub fn compgen(sh: &mut Shell, args: &[String]) -> i32 {
    let mut spec = CompSpec::default();
    let mut flags = Vec::new();
    let rest = match parse_spec("compgen", &args[1..], &mut spec, &mut flags) {
        Ok(r) => r,
        Err(e) => {
            sh.error(&e);
            return 2;
        }
    };
    let word = rest.first().cloned().unwrap_or_default();
    let ctx = Context { line: "", point: 0, cword: 0, command: "", word: &word, prev: "", words: &[] };
    let found = generate(sh, &mut spec, &word, Some(&ctx));
    if found.is_empty() {
        return 1;
    }
    let mut out = found.join("\n");
    out.push('\n');
    sh.out(&out);
    0
}


/// Options `compopt` and `complete -o` know.
const COMP_OPTIONS: &[&str] =
    &["bashdefault", "default", "dirnames", "filenames", "fullquote", "noquote", "nosort", "nospace", "plusdirs"];

/// `compopt [-o option] [+o option] [-DEI] [name ...]`: changes the
/// options of the completion being generated (inside a completion
/// function, without names) or of the named specifications.
pub fn compopt(sh: &mut Shell, args: &[String]) -> i32 {
    let mut changes: Vec<(bool, String)> = Vec::new();
    let mut names: Vec<String> = Vec::new();
    let mut i = 1;
    while let Some(a) = args.get(i) {
        match a.as_str() {
            "-o" | "+o" => {
                let Some(o) = args.get(i + 1) else {
                    return usage(sh, "compopt", &format!("{}: option requires an argument", a));
                };
                if !COMP_OPTIONS.contains(&o.as_str()) {
                    return usage(sh, "compopt", &format!("{}: invalid option name", o));
                }
                changes.push((a == "-o", o.clone()));
                i += 2;
                continue;
            }
            "-D" => names.push("_default".into()),
            "-E" => names.push("_empty".into()),
            "-I" => names.push("_initial".into()),
            "--" => {
                names.extend(args[i + 1..].iter().cloned());
                break;
            }
            s if s.starts_with('-') && s.len() > 1 => {
                return usage(sh, "compopt", &format!("{}: invalid option\ncompopt: usage: compopt [-o|+o option] [-DEI] [name ...]", s));
            }
            s => names.push(s.to_string()),
        }
        i += 1;
    }
    if names.is_empty() {
        let Some(cur) = sh.comp_opts.as_mut() else {
            sh.error("compopt: not currently executing completion function");
            return 1;
        };
        cur.extend(changes);
        return 0;
    }
    let mut st = 0;
    let mut out = String::new();
    for n in &names {
        let Some(spec) = sh.completions.get_mut(n) else {
            sh.error(&format!("compopt: {}: no completion specification", n));
            st = 1;
            continue;
        };
        if changes.is_empty() {
            let flags: Vec<String> = COMP_OPTIONS
                .iter()
                .map(|o| format!("{}o {}", if spec.options.iter().any(|x| x == o) { '-' } else { '+' }, o))
                .collect();
            let shown = match n.as_str() {
                "_default" => "-D".to_string(),
                "_empty" => "-E".to_string(),
                "_initial" => "-I".to_string(),
                _ => n.clone(),
            };
            out.push_str(&format!("compopt {} {}\n", flags.join(" "), shown));
        } else {
            apply_opts(spec, &changes);
        }
    }
    sh.out(&out);
    st
}


/// Expands a `-W` word list the way bash does: quotes, parameter and
/// command substitution, then splitting on IFS. A list with nothing to
/// expand is just split, without starting a child.
fn expand_wordlist(sh: &Shell, list: &str) -> Vec<String> {
    if !list.contains(['$', '\'', '"', '`', '\\']) {
        let ifs = sh.ifs();
        return list.split(|c| ifs.contains(c)).filter(|w| !w.is_empty()).map(str::to_string).collect();
    }
    let src = format!("set -- {}", list);
    let text = sh.run_detached(3, |c| {
        c.run_source(&src);
        let mut out = String::new();
        for p in &c.positional {
            out.push_str(p);
            out.push('\0');
        }
        c.out(&out);
    });
    text.split('\0').filter(|w| !w.is_empty()).map(str::to_string).collect()
}
