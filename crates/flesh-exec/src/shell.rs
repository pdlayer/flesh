use std::collections::HashMap;
use std::rc::Rc;

use flesh_syntax::ast::FunctionDef;
use flesh_syntax::Parser;

use crate::sys;

pub type BuiltinFn = fn(&mut Shell, &[String]) -> i32;

#[derive(Clone, Copy)]
pub struct Builtin {
    pub run: BuiltinFn,
    /// POSIX "special" builtins: found before functions, their variable
    /// assignments persist, and their errors are fatal to scripts.
    pub special: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Var {
    pub value: String,
    pub exported: bool,
    pub readonly: bool,
}

#[derive(Debug, Clone, Default)]
pub struct Options {
    pub allexport: bool,
    pub errexit: bool,
    pub noglob: bool,
    pub noexec: bool,
    pub nounset: bool,
    pub verbose: bool,
    pub xtrace: bool,
    pub noclobber: bool,
    /// Job control: each job gets its own process group and the terminal.
    pub monitor: bool,
    /// Colour the command line while typing (interactive only).
    pub highlight: bool,
    /// Offer completions from history in grey while typing.
    pub suggest: bool,
    pub interactive: bool,
    /// Started as `sh` or with `--posix`: no flesh extensions.
    pub posix: bool,
}

/// Option names usable with `set -o`, with their single-letter flags.
pub const OPTION_NAMES: &[(&str, Option<char>)] = &[
    ("allexport", Some('a')),
    ("errexit", Some('e')),
    ("noglob", Some('f')),
    ("noexec", Some('n')),
    ("nounset", Some('u')),
    ("verbose", Some('v')),
    ("xtrace", Some('x')),
    ("noclobber", Some('C')),
    ("monitor", Some('m')),
    ("highlight", None),
    ("suggest", None),
];

impl Options {
    pub fn get(&self, name: &str) -> Option<bool> {
        Some(match name {
            "allexport" => self.allexport,
            "errexit" => self.errexit,
            "noglob" => self.noglob,
            "noexec" => self.noexec,
            "nounset" => self.nounset,
            "verbose" => self.verbose,
            "xtrace" => self.xtrace,
            "noclobber" => self.noclobber,
            "monitor" => self.monitor,
            "highlight" => self.highlight,
            "suggest" => self.suggest,
            _ => return None,
        })
    }

    pub fn set(&mut self, name: &str, on: bool) -> bool {
        let slot = match name {
            "allexport" => &mut self.allexport,
            "errexit" => &mut self.errexit,
            "noglob" => &mut self.noglob,
            "noexec" => &mut self.noexec,
            "nounset" => &mut self.nounset,
            "verbose" => &mut self.verbose,
            "xtrace" => &mut self.xtrace,
            "noclobber" => &mut self.noclobber,
            "monitor" => &mut self.monitor,
            "highlight" => &mut self.highlight,
            "suggest" => &mut self.suggest,
            _ => return false,
        };
        *slot = on;
        true
    }

    pub fn name_of_flag(c: char) -> Option<&'static str> {
        OPTION_NAMES.iter().find(|(_, f)| *f == Some(c)).map(|(n, _)| *n)
    }

    /// The value of `$-`.
    pub fn flags(&self) -> String {
        let mut s: String = OPTION_NAMES
            .iter()
            .filter_map(|(n, f)| f.filter(|_| self.get(n) == Some(true)))
            .collect();
        if self.interactive {
            s.push('i');
        }
        s
    }
}

/// Pending non-local control flow. Commands stop running as soon as this
/// is not Normal, and the construct it targets resets it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Flow {
    Normal,
    Break(u32),
    Continue(u32),
    Return,
    Exit,
}

/// One prompt segment as configured, e.g. `duration:min=2s`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Segment {
    pub name: String,
    pub options: Vec<(String, String)>,
}

impl Segment {
    pub fn option(&self, key: &str) -> Option<&str> {
        self.options.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }
}

/// A segment defined with `prompt segment`: the output of a function.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CustomSegment {
    pub function: String,
    /// Run in the background so a slow command never delays the prompt.
    pub is_async: bool,
    pub style: String,
}

#[derive(Debug, Clone, Default)]
pub struct PromptConfig {
    pub left: Vec<Segment>,
    pub right: Vec<Segment>,
    /// What an accepted command line's prompt shrinks to, if set.
    pub transient: Option<String>,
    pub custom: HashMap<String, CustomSegment>,
}

/// A completion specification set with `complete`, as in bash.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CompSpec {
    /// Generators such as "file", "directory", "command", "variable".
    pub actions: Vec<String>,
    pub wordlist: Option<String>,
    pub function: Option<String>,
    pub command: Option<String>,
    pub filter: Option<String>,
    pub prefix: String,
    pub suffix: String,
    /// `-o` options: nospace, filenames, default, dirnames, plusdirs,
    /// bashdefault, nosort.
    pub options: Vec<String>,
}

#[derive(Debug)]
pub struct VarError(pub String);

impl std::fmt::Display for VarError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Clone)]
pub struct Shell {
    vars: HashMap<String, Var>,
    pub positional: Vec<String>,
    pub arg0: String,
    pub status: i32,
    pub opts: Options,
    pub flow: Flow,
    pub exit_status: i32,
    pub last_bg: Option<i32>,
    pub jobs: Vec<crate::Job>,
    /// Private copy of the controlling terminal, -1 without job control.
    pub tty_fd: i32,
    pub shell_pgid: i32,
    pub(crate) termios: Option<libc::termios>,
    /// Text of the command line being run, used to describe jobs.
    pub current_line: String,
    /// Trap actions by signal number; 0 is EXIT. An empty action ignores.
    pub(crate) traps: HashMap<i32, String>,
    pub(crate) in_trap: bool,
    pub aliases: Rc<HashMap<String, String>>,
    /// getopts position inside a group like `-abc`, and the OPTIND value
    /// it belongs to: if a script resets OPTIND, the position resets too.
    pub getopts_pos: usize,
    pub getopts_optind: String,
    /// Styles set with `color`, by role name.
    pub colors: HashMap<String, String>,
    /// Command history; only interactive shells have one.
    pub history: Option<flesh_history::History>,
    pub prompt: PromptConfig,
    /// `complete` specifications by command name.
    pub completions: HashMap<String, CompSpec>,
    pub(crate) functions: HashMap<String, Rc<FunctionDef>>,
    builtins: HashMap<String, Builtin>,
    pub loop_depth: u32,
    pub func_depth: u32,
    pub source_depth: u32,
    pub(crate) errexit_off: u32,
    pub(crate) cmdsub_status: Option<i32>,
    pub(crate) in_subshell: bool,
    pub shell_pid: i32,
}

impl Default for Shell {
    fn default() -> Self {
        Self::new()
    }
}

impl Shell {
    pub fn new() -> Self {
        Shell {
            vars: HashMap::new(),
            positional: Vec::new(),
            arg0: "flesh".into(),
            status: 0,
            opts: Options::default(),
            flow: Flow::Normal,
            exit_status: 0,
            last_bg: None,
            jobs: Vec::new(),
            tty_fd: -1,
            shell_pgid: 0,
            termios: None,
            current_line: String::new(),
            traps: HashMap::new(),
            in_trap: false,
            aliases: Rc::new(HashMap::new()),
            getopts_pos: 0,
            getopts_optind: String::new(),
            colors: HashMap::new(),
            history: None,
            prompt: PromptConfig::default(),
            completions: HashMap::new(),
            functions: HashMap::new(),
            builtins: HashMap::new(),
            loop_depth: 0,
            func_depth: 0,
            source_depth: 0,
            errexit_off: 0,
            cmdsub_status: None,
            in_subshell: false,
            shell_pid: sys::getpid(),
        }
    }

    /// Imports the environment and sets the variables every POSIX shell
    /// starts with.
    pub fn init_env(&mut self) {
        for (k, v) in std::env::vars_os() {
            let k = k.to_string_lossy().into_owned();
            if flesh_syntax::is_name(&k) {
                self.vars.insert(k, Var { value: v.to_string_lossy().into_owned(), exported: true, readonly: false });
            }
        }
        // IFS is never inherited: a hostile environment could otherwise
        // change how every script splits words.
        self.vars.insert("IFS".into(), Var { value: " \t\n".into(), ..Default::default() });
        let defaults = [
            ("PS1", if sys::geteuid() == 0 { "# " } else { "$ " }),
            ("PS2", "> "),
            ("PS4", "+ "),
            ("OPTIND", "1"),
        ];
        for (k, v) in defaults {
            if !self.vars.contains_key(k) || k == "OPTIND" {
                self.vars.insert(k.into(), Var { value: v.into(), ..Default::default() });
            }
        }
        self.vars.insert("PPID".into(), Var { value: sys::getppid().to_string(), ..Default::default() });
        // Keep an inherited PWD only if it really names the current
        // directory, so `pwd` keeps the user's symlinked path.
        let cwd = std::env::current_dir().ok().map(|p| p.to_string_lossy().into_owned());
        let inherited = self.get_var("PWD").filter(|p| p.starts_with('/') && same_file(p, "."));
        let pwd = inherited.or(cwd).unwrap_or_default();
        let exported = self.vars.get("PWD").map(|v| v.exported).unwrap_or(false);
        self.vars.insert("PWD".into(), Var { value: pwd, exported, readonly: false });
    }

    // ---- variables ----

    pub fn get_var(&self, name: &str) -> Option<String> {
        self.vars.get(name).map(|v| v.value.clone())
    }

    pub fn var(&self, name: &str) -> Option<&Var> {
        self.vars.get(name)
    }

    pub fn set_var(&mut self, name: &str, value: &str) -> Result<(), VarError> {
        let allexport = self.opts.allexport;
        let v = self.vars.entry(name.to_string()).or_default();
        if v.readonly {
            return Err(VarError(format!("{}: is read only", name)));
        }
        v.value = value.to_string();
        if allexport {
            v.exported = true;
        }
        Ok(())
    }

    pub fn unset_var(&mut self, name: &str) -> Result<(), VarError> {
        if self.vars.get(name).is_some_and(|v| v.readonly) {
            return Err(VarError(format!("{}: is read only", name)));
        }
        self.vars.remove(name);
        Ok(())
    }

    /// Marks a variable exported, creating it unset-but-exported if needed.
    pub fn export_var(&mut self, name: &str) {
        self.vars.entry(name.to_string()).or_default().exported = true;
    }

    pub fn set_readonly(&mut self, name: &str) {
        self.vars.entry(name.to_string()).or_default().readonly = true;
    }

    pub(crate) fn vars_snapshot(&self, name: &str) -> Option<Var> {
        self.vars.get(name).cloned()
    }

    pub(crate) fn restore_var(&mut self, name: &str, v: Option<Var>) {
        match v {
            Some(v) => {
                self.vars.insert(name.to_string(), v);
            }
            None => {
                self.vars.remove(name);
            }
        }
    }

    /// All variables sorted by name, for `set`, `export -p` and friends.
    pub fn vars_sorted(&self) -> Vec<(&String, &Var)> {
        let mut v: Vec<_> = self.vars.iter().collect();
        v.sort_by(|a, b| a.0.cmp(b.0));
        v
    }

    pub(crate) fn environment(&self, extra: &[(String, String)]) -> Vec<String> {
        let mut env: HashMap<&str, &str> = self
            .vars
            .iter()
            .filter(|(_, v)| v.exported)
            .map(|(k, v)| (k.as_str(), v.value.as_str()))
            .collect();
        for (k, v) in extra {
            env.insert(k, v);
        }
        env.into_iter().map(|(k, v)| format!("{}={}", k, v)).collect()
    }

    pub fn ifs(&self) -> String {
        self.get_var("IFS").unwrap_or_else(|| " \t\n".into())
    }

    // ---- builtins and functions ----

    pub fn register_builtin(&mut self, name: &str, run: BuiltinFn, special: bool) {
        self.builtins.insert(name.to_string(), Builtin { run, special });
    }

    pub fn builtin(&self, name: &str) -> Option<Builtin> {
        self.builtins.get(name).copied()
    }

    pub fn builtin_names(&self) -> Vec<String> {
        let mut v: Vec<String> = self.builtins.keys().cloned().collect();
        v.sort();
        v
    }

    pub fn function_names(&self) -> Vec<String> {
        let mut v: Vec<String> = self.functions.keys().cloned().collect();
        v.sort();
        v
    }

    pub fn has_function(&self, name: &str) -> bool {
        self.functions.contains_key(name)
    }

    pub fn unset_function(&mut self, name: &str) {
        self.functions.remove(name);
    }

    // ---- output ----

    pub fn out(&self, s: &str) -> bool {
        sys::write_all(1, s.as_bytes()).is_ok()
    }

    pub fn error(&self, msg: &str) {
        let _ = sys::write_all(2, format!("flesh: {}\n", msg).as_bytes());
    }

    // ---- running source text ----

    /// Parses and runs source text one complete command at a time.
    pub fn run_source(&mut self, src: &str) -> i32 {
        let mut p = Parser::new(src);
        loop {
            // Aliases defined by one command apply from the next one on.
            p.set_aliases(Rc::clone(&self.aliases));
            match p.next_command() {
                Ok(Some(prog)) => {
                    if self.opts.noexec && !self.opts.interactive {
                        continue;
                    }
                    self.run_program(&prog);
                    if self.flow != Flow::Normal {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    self.error(&format!("line {}: syntax error: {}", p.line_of(e.pos), e.message));
                    self.status = 2;
                    if !self.opts.interactive {
                        self.exit_status = 2;
                        self.flow = Flow::Exit;
                    }
                    break;
                }
            }
        }
        self.status
    }

    /// Final status when the shell is about to exit.
    pub fn final_status(&self) -> i32 {
        if self.flow == Flow::Exit {
            self.exit_status
        } else {
            self.status
        }
    }

    /// Locates a command in PATH.
    pub fn find_in_path(&self, name: &str) -> Option<String> {
        if name.contains('/') {
            return Some(name.to_string());
        }
        let path = self.get_var("PATH").unwrap_or_else(|| "/usr/local/bin:/usr/bin:/bin".into());
        for dir in path.split(':') {
            let dir = if dir.is_empty() { "." } else { dir };
            let full = format!("{}/{}", dir, name);
            if sys::is_executable(&full) {
                return Some(full);
            }
        }
        None
    }
}

fn same_file(a: &str, b: &str) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
        _ => false,
    }
}

impl Shell {
    /// Parameter expansion of a prompt string. Errors leave it as written:
    /// a broken PS1 must never make the shell unusable.
    pub fn expand_prompt(&mut self, raw: &str) -> String {
        let src = format!("\"{}\"", raw.replace('\\', "\\\\").replace('"', "\\\"").replace('`', "\\`"));
        let Ok(prog) = Parser::new(&format!(": {}", src)).parse_all() else { return raw.to_string() };
        let Some(flesh_syntax::ast::Command::Simple(sc)) = prog.items.first().map(|i| &i.and_or.first.commands[0]) else {
            return raw.to_string();
        };
        let Some(word) = sc.words.get(1) else { return raw.to_string() };
        let status = self.status;
        let out = self.expand_string(word).map(|s| s).unwrap_or_else(|_| raw.to_string());
        self.status = status;
        out
    }
}
