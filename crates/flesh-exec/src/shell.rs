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
    /// `None` when the variable was declared with attributes (`export x`,
    /// `readonly x`, `declare -i x`) without being assigned a value yet.
    pub value: Option<String>,
    pub exported: bool,
    pub readonly: bool,
    /// bash arrays; `value` is unused while this is set.
    pub array: Option<Array>,
    /// `declare -i`: assigned values are evaluated as arithmetic.
    pub integer: bool,
    /// `declare -l` / `declare -u`: assigned values are lower/upper-cased.
    pub lower: bool,
    pub upper: bool,
    /// `declare -n`: `value` names another variable, and reads, writes and
    /// unsets of this one act on that one instead.
    pub nameref: bool,
}

impl Var {
    pub fn is_set(&self) -> bool {
        self.value.is_some() || self.array.as_ref().is_some_and(|a| !a.is_empty())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Array {
    Indexed(std::collections::BTreeMap<i64, String>),
    Assoc(std::collections::BTreeMap<String, String>),
}

impl Array {
    pub fn is_empty(&self) -> bool {
        match self {
            Array::Indexed(m) => m.is_empty(),
            Array::Assoc(m) => m.is_empty(),
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct Options {
    pub allexport: bool,
    pub errexit: bool,
    pub errtrace: bool,
    pub noglob: bool,
    pub noexec: bool,
    pub nounset: bool,
    pub verbose: bool,
    pub xtrace: bool,
    pub noclobber: bool,
    pub pipefail: bool,
    /// Job control: each job gets its own process group and the terminal.
    pub monitor: bool,
    /// Colour the command line while typing (interactive only).
    pub highlight: bool,
    /// Offer completions from history in grey while typing.
    pub suggest: bool,
    /// vi key bindings in the line editor (otherwise emacs ones).
    pub vi: bool,
    /// `set -o autocd` / `shopt -s autocd`: a command name that is a directory
    /// changes into it as if `cd -- <dir>` had been typed.
    pub autocd: bool,
    /// Load the bash-completion collection at startup when bash features
    /// are on (interactive shells only).
    pub bashcomp: bool,
    // bash extensions, each switched on by its own option or all by `bash`.
    pub dbracket: bool,
    pub arrays: bool,
    pub assoc: bool,
    pub local: bool,
    pub source: bool,
    pub brace: bool,
    pub herestring: bool,
    pub subst: bool,
    pub procsubst: bool,
    pub arithfor: bool,
    pub ampredir: bool,
    pub interactive: bool,
    // `shopt` options.
    pub extglob: bool,
    pub nullglob: bool,
    pub failglob: bool,
    pub dotglob: bool,
    pub nocaseglob: bool,
    pub nocasematch: bool,
    pub globstar: bool,
    /// bash `shopt` options flesh accepts but that change nothing, so
    /// bash startup files and completion scripts can set them; only
    /// values that differ from the default are kept.
    pub shopt_other: std::collections::BTreeMap<String, bool>,
    /// Started as `sh` or with `--posix`: no flesh extensions.
    pub posix: bool,
}

/// Option names usable with `set -o`, with their single-letter flags.
pub const OPTION_NAMES: &[(&str, Option<char>)] = &[
    ("allexport", Some('a')),
    ("errexit", Some('e')),
    ("errtrace", Some('E')),
    ("noglob", Some('f')),
    ("noexec", Some('n')),
    ("nounset", Some('u')),
    ("verbose", Some('v')),
    ("xtrace", Some('x')),
    ("noclobber", Some('C')),
    ("pipefail", None),
    ("monitor", Some('m')),
    ("highlight", None),
    ("suggest", None),
    ("vi", None),
    ("emacs", None),
    ("autocd", None),
    ("bashcomp", None),
    ("bash", None),
    ("dbracket", None),
    ("arrays", None),
    ("assoc", None),
    ("local", None),
    ("source", None),
    ("brace", None),
    ("herestring", None),
    ("subst", None),
    ("procsubst", None),
    ("arithfor", None),
    ("ampredir", None),
];

/// Options for `shopt` that change how flesh behaves.
pub const SHOPT_NAMES: &[&str] = &["autocd", "dotglob", "extglob", "failglob", "globstar", "nocaseglob", "nocasematch", "nullglob"];

/// bash `shopt` options that are accepted without effect, with bash's
/// default value.
pub const SHOPT_COMPAT: &[(&str, bool)] = &[
    ("cdspell", false),
    ("checkhash", false),
    ("checkjobs", false),
    ("checkwinsize", true),
    ("cmdhist", true),
    ("complete_fullquote", true),
    ("direxpand", false),
    ("dirspell", false),
    ("expand_aliases", true),
    ("extquote", true),
    ("force_fignore", true),
    ("histappend", false),
    ("histreedit", false),
    ("histverify", false),
    ("hostcomplete", true),
    ("interactive_comments", true),
    ("lithist", false),
    ("no_empty_cmd_completion", false),
    ("progcomp", true),
    ("progcomp_alias", false),
    ("promptvars", true),
    ("sourcepath", true),
];

/// The options `set -o bash` switches together.
pub const BASH_FEATURES: &[&str] =
    &["dbracket", "arrays", "assoc", "local", "source", "brace", "herestring", "subst", "procsubst", "arithfor", "ampredir"];

impl Options {
    /// Value of a `shopt` option; None for names shopt does not know.
    pub fn shopt_get(&self, name: &str) -> Option<bool> {
        Some(match name {
            "autocd" => self.autocd,
            "extglob" => self.extglob,
            "nullglob" => self.nullglob,
            "failglob" => self.failglob,
            "dotglob" => self.dotglob,
            "nocaseglob" => self.nocaseglob,
            "nocasematch" => self.nocasematch,
            "globstar" => self.globstar,
            _ => {
                let default = SHOPT_COMPAT.iter().find(|(n, _)| *n == name)?.1;
                self.shopt_other.get(name).copied().unwrap_or(default)
            }
        })
    }

    /// Sets a `shopt` option; false for unknown names.
    pub fn shopt_set(&mut self, name: &str, on: bool) -> bool {
        let slot = match name {
            "autocd" => &mut self.autocd,
            "extglob" => &mut self.extglob,
            "nullglob" => &mut self.nullglob,
            "failglob" => &mut self.failglob,
            "dotglob" => &mut self.dotglob,
            "nocaseglob" => &mut self.nocaseglob,
            "nocasematch" => &mut self.nocasematch,
            "globstar" => &mut self.globstar,
            _ => {
                let Some(&(_, default)) = SHOPT_COMPAT.iter().find(|(n, _)| *n == name) else { return false };
                if on == default {
                    self.shopt_other.remove(name);
                } else {
                    self.shopt_other.insert(name.to_string(), on);
                }
                return true;
            }
        };
        *slot = on;
        true
    }

    /// How patterns match in `case`, `[[ == ]]` (`casematch`) and in
    /// parameter expansions.
    pub fn match_opts(&self, casematch: bool) -> crate::pattern::MatchOpts {
        crate::pattern::MatchOpts { extglob: self.extglob, nocase: casematch && self.nocasematch }
    }

    pub fn glob_opts(&self) -> crate::pattern::GlobOpts {
        crate::pattern::GlobOpts {
            matching: crate::pattern::MatchOpts { extglob: self.extglob, nocase: self.nocaseglob },
            dotglob: self.dotglob,
            globstar: self.globstar,
        }
    }

    pub fn get(&self, name: &str) -> Option<bool> {
        Some(match name {
            "allexport" => self.allexport,
            "errexit" => self.errexit,
            "errtrace" => self.errtrace,
            "noglob" => self.noglob,
            "noexec" => self.noexec,
            "nounset" => self.nounset,
            "verbose" => self.verbose,
            "xtrace" => self.xtrace,
            "noclobber" => self.noclobber,
            "pipefail" => self.pipefail,
            "monitor" => self.monitor,
            "highlight" => self.highlight,
            "suggest" => self.suggest,
            "vi" => self.vi,
            "emacs" => !self.vi,
            "autocd" => self.autocd,
            "bashcomp" => self.bashcomp,
            "bash" => BASH_FEATURES.iter().all(|f| self.get(f) == Some(true)),
            "dbracket" => self.dbracket,
            "arrays" => self.arrays,
            "assoc" => self.assoc,
            "local" => self.local,
            "source" => self.source,
            "brace" => self.brace,
            "herestring" => self.herestring,
            "subst" => self.subst,
            "procsubst" => self.procsubst,
            "arithfor" => self.arithfor,
            "ampredir" => self.ampredir,
            _ => return None,
        })
    }

    pub fn set(&mut self, name: &str, on: bool) -> bool {
        if name == "bash" {
            for f in BASH_FEATURES {
                self.set(f, on);
            }
            return true;
        }
        // The two editing modes exclude each other.
        if name == "emacs" {
            self.vi = !on;
            return true;
        }
        let slot = match name {
            "dbracket" => &mut self.dbracket,
            "arrays" => &mut self.arrays,
            "assoc" => &mut self.assoc,
            "local" => &mut self.local,
            "source" => &mut self.source,
            "brace" => &mut self.brace,
            "herestring" => &mut self.herestring,
            "subst" => &mut self.subst,
            "procsubst" => &mut self.procsubst,
            "arithfor" => &mut self.arithfor,
            "ampredir" => &mut self.ampredir,
            "allexport" => &mut self.allexport,
            "errexit" => &mut self.errexit,
            "errtrace" => &mut self.errtrace,
            "noglob" => &mut self.noglob,
            "noexec" => &mut self.noexec,
            "nounset" => &mut self.nounset,
            "verbose" => &mut self.verbose,
            "xtrace" => &mut self.xtrace,
            "noclobber" => &mut self.noclobber,
            "pipefail" => &mut self.pipefail,
            "monitor" => &mut self.monitor,
            "highlight" => &mut self.highlight,
            "suggest" => &mut self.suggest,
            "vi" => &mut self.vi,
            "autocd" => &mut self.autocd,
            "bashcomp" => &mut self.bashcomp,
            _ => return false,
        };
        *slot = on;
        true
    }

    /// What the parser should accept under the current options.
    pub fn features(&self) -> flesh_syntax::Features {
        flesh_syntax::Features {
            dbracket: self.dbracket,
            arrays: self.arrays || self.assoc,
            herestring: self.herestring,
            subst: self.subst,
            procsubst: self.procsubst,
            arithfor: self.arithfor,
            extglob: self.extglob,
            ampredir: self.ampredir,
        }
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
    /// Abandon the rest of the command line being run, as bash does after
    /// a failglob error; the top level resets it.
    Discard,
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
    /// Snapshot of parent traps shown by bare `trap` in a subshell until
    /// that subshell installs or resets a trap (POSIX 2.12).
    pub(crate) subshell_traps: Option<HashMap<i32, String>>,
    pub(crate) in_trap: bool,
    pub(crate) in_err_trap: bool,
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
    /// Variables shadowed by `local`, per function call, to restore on return.
    pub(crate) local_frames: Vec<Vec<(String, Option<Var>)>>,
    /// Read/write ends kept open for `<( )` and `>( )` until the command
    /// using them is done.
    pub(crate) procsubst_fds: Vec<i32>,
    pub(crate) procsubst_pids: Vec<i32>,
    /// Line of the command running now.
    pub lineno: usize,
    /// Scripts and `-c` say which line an error comes from; an interactive
    /// shell does not (every line is "line 1" there).
    pub report_lines: bool,
    pub shell_pid: i32,
    /// The last expansion error was failglob's: bash fails only that
    /// command instead of leaving a non-interactive shell.
    pub(crate) glob_failed: bool,
    /// Set by `fc` to the command it ran, which then goes into history in
    /// place of the `fc` line itself, as in bash.
    pub history_line: Option<String>,
    /// Nesting of run_source (scripts, `.`, eval, traps): only the
    /// outermost one turns Flow::Discard back into Normal.
    run_depth: u32,
    /// Inside a completion function: the `compopt` changes it made to the
    /// completion being generated, as (on, option name).
    pub comp_opts: Option<Vec<(bool, String)>>,
    /// Commands whose completion a helper loaded on demand (status 124)
    /// in its detached child; the interactive loop loads them for real
    /// before the next prompt, so later Tabs need not load them again.
    pub pending_comp_loads: std::cell::RefCell<Vec<String>>,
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
            subshell_traps: None,
            in_trap: false,
            in_err_trap: false,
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
            local_frames: Vec::new(),
            procsubst_fds: Vec::new(),
            procsubst_pids: Vec::new(),
            lineno: 0,
            report_lines: false,
            shell_pid: sys::getpid(),
            glob_failed: false,
            history_line: None,
            run_depth: 0,
            comp_opts: None,
            pending_comp_loads: std::cell::RefCell::new(Vec::new()),
        }
    }

    /// Imports the environment and sets the variables every POSIX shell
    /// starts with.
    pub fn init_env(&mut self) {
        for (k, v) in std::env::vars_os() {
            let k = crate::bytes::decode_os(&k);
            if flesh_syntax::is_name(&k) {
                self.vars.insert(k, Var { value: Some(crate::bytes::decode_os(&v)), exported: true, ..Default::default() });
            }
        }
        // IFS is never inherited: a hostile environment could otherwise
        // change how every script splits words.
        self.vars.insert("IFS".into(), Var { value: Some(" \t\n".into()), ..Default::default() });
        let defaults = [
            ("PS1", if sys::geteuid() == 0 { "# " } else { "$ " }),
            ("PS2", "> "),
            ("PS4", "+ "),
            ("OPTIND", "1"),
        ];
        for (k, v) in defaults {
            if !self.vars.contains_key(k) || k == "OPTIND" {
                self.vars.insert(k.into(), Var { value: Some(v.into()), ..Default::default() });
            }
        }
        self.vars.insert("PPID".into(), Var { value: Some(sys::getppid().to_string()), ..Default::default() });
        // Keep an inherited PWD only if it really names the current
        // directory, so `pwd` keeps the user's symlinked path.
        let cwd = std::env::current_dir().ok().map(|p| crate::bytes::decode_os(p.as_os_str()));
        let inherited = self.get_var("PWD").filter(|p| p.starts_with('/') && same_file(p, "."));
        let pwd = inherited.or(cwd).unwrap_or_default();
        let exported = self.vars.get("PWD").map(|v| v.exported).unwrap_or(false);
        self.vars.insert("PWD".into(), Var { value: Some(pwd), exported, ..Default::default() });
    }

    // ---- variables ----

    /// The variable a name stands for, following `declare -n` references
    /// (at most 8 deep, so a loop of references cannot hang the shell).
    pub fn resolved<'n>(&self, name: &'n str) -> std::borrow::Cow<'n, str> {
        if !self.vars.get(name).is_some_and(|v| v.nameref && v.value.as_deref().is_some_and(|s| !s.is_empty())) {
            return std::borrow::Cow::Borrowed(name);
        }
        let mut n = name.to_string();
        for _ in 0..8 {
            match self.vars.get(&n) {
                Some(v) if v.nameref => match v.value.as_deref() {
                    Some(t) if !t.is_empty() => n = t.to_string(),
                    _ => break,
                },
                _ => break,
            }
        }
        std::borrow::Cow::Owned(n)
    }

    /// Makes `name` a reference to `target` (`declare -n name=target`), or
    /// clears that with `on` false. The reference itself is changed, not
    /// what it points to.
    pub fn set_nameref(&mut self, name: &str, target: Option<&str>, on: bool) -> Result<(), VarError> {
        if target == Some(name) {
            return Err(VarError(format!("{}: nameref variable self references not allowed", name)));
        }
        let v = self.vars.entry(name.to_string()).or_default();
        if v.readonly {
            return Err(VarError(format!("{}: is read only", name)));
        }
        v.nameref = on;
        if let Some(t) = target {
            v.value = Some(t.to_string());
            v.array = None;
        }
        Ok(())
    }

    /// Removes a variable itself even when it is a reference (`unset -n`).
    pub fn unset_ref(&mut self, name: &str) -> Result<(), VarError> {
        if self.vars.get(name).is_some_and(|v| v.readonly) {
            return Err(VarError(format!("{}: is read only", name)));
        }
        self.vars.remove(name);
        Ok(())
    }

    /// The variable itself, without following a `declare -n` reference.
    pub fn var_raw(&self, name: &str) -> Option<&Var> {
        self.vars.get(name)
    }

    pub fn get_var(&self, name: &str) -> Option<String> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let v = self.vars.get(name)?;
        match &v.array {
            // `$a` on an array means element 0, as in bash.
            Some(Array::Indexed(m)) => m.get(&0).cloned(),
            Some(Array::Assoc(m)) => m.get("0").cloned(),
            None => v.value.clone(),
        }
    }

    pub fn var(&self, name: &str) -> Option<&Var> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        self.vars.get(name)
    }

    /// What an assignment stores, after the variable's `declare -i/-l/-u`
    /// attributes have been applied.
    fn transform_value(&mut self, name: &str, value: &str) -> Result<String, VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let Some(v) = self.vars.get(name) else { return Ok(value.to_string()) };
        let (integer, lower, upper) = (v.integer, v.lower, v.upper);
        let mut out = value.to_string();
        if integer {
            out = crate::arith::eval(self, value).map_err(|e| VarError(format!("{}: {}", value, e)))?.to_string();
        }
        if lower {
            out = out.to_lowercase();
        } else if upper {
            out = out.to_uppercase();
        }
        Ok(out)
    }

    pub fn is_integer(&self, name: &str) -> bool {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        self.vars.get(name).is_some_and(|v| v.integer)
    }

    /// Sets or clears `declare -i`, `-l` and `-u`; None leaves one as it is.
    /// `-l` and `-u` exclude each other, the later one winning.
    pub fn set_attrs(&mut self, name: &str, integer: Option<bool>, lower: Option<bool>, upper: Option<bool>) {
        let v = self.vars.entry(name.to_string()).or_default();
        if let Some(i) = integer {
            v.integer = i;
        }
        if let Some(l) = lower {
            v.lower = l;
            if l {
                v.upper = false;
            }
        }
        if let Some(u) = upper {
            v.upper = u;
            if u {
                v.lower = false;
            }
        }
    }

    pub fn set_var(&mut self, name: &str, value: &str) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        if self.vars.get(name).is_some_and(|v| v.readonly) {
            return Err(VarError(format!("{}: is read only", name)));
        }
        let value = &self.transform_value(name, value)?;
        let allexport = self.opts.allexport;
        let v = self.vars.entry(name.to_string()).or_default();
        if v.readonly {
            return Err(VarError(format!("{}: is read only", name)));
        }
        match &mut v.array {
            Some(Array::Indexed(m)) => {
                m.insert(0, value.to_string());
            }
            Some(Array::Assoc(m)) => {
                m.insert("0".into(), value.to_string());
            }
            None => v.value = Some(value.to_string()),
        }
        if allexport {
            v.exported = true;
        }
        Ok(())
    }

    // ---- arrays (bash) ----

    pub fn is_assoc(&self, name: &str) -> bool {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        matches!(self.vars.get(name).and_then(|v| v.array.as_ref()), Some(Array::Assoc(_)))
    }

    pub fn is_array(&self, name: &str) -> bool {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        self.vars.get(name).is_some_and(|v| v.array.is_some())
    }

    /// Creates an empty array, or converts a scalar into element 0.
    pub fn declare_array(&mut self, name: &str, assoc: bool) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let v = self.vars.entry(name.to_string()).or_default();
        if v.readonly {
            return Err(VarError(format!("{}: is read only", name)));
        }
        match (&v.array, assoc) {
            (Some(Array::Assoc(_)), true) | (Some(Array::Indexed(_)), false) => {}
            (Some(_), _) => return Err(VarError(format!("{}: cannot convert array type", name))),
            (None, true) => {
                v.value = None;
                v.array = Some(Array::Assoc(Default::default()));
            }
            (None, false) => {
                let mut m = std::collections::BTreeMap::new();
                if let Some(val) = v.value.take() {
                    m.insert(0, val);
                }
                v.array = Some(Array::Indexed(m));
            }
        }
        Ok(())
    }

    /// Resolves an index for an indexed array; negative counts from the end.
    fn resolve_index(m: &std::collections::BTreeMap<i64, String>, i: i64) -> i64 {
        if i < 0 {
            m.keys().next_back().map_or(i, |last| last + 1 + i)
        } else {
            i
        }
    }

    /// One element. `key` is the evaluated subscript: text for associative
    /// arrays, a number for indexed ones.
    pub fn array_get(&self, name: &str, key: &str) -> Option<String> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let v = self.vars.get(name)?;
        match &v.array {
            Some(Array::Assoc(m)) => m.get(key).cloned(),
            Some(Array::Indexed(m)) => {
                let i = Self::resolve_index(m, key.parse().ok()?);
                m.get(&i).cloned()
            }
            None if key == "0" => v.value.clone(),
            None => None,
        }
    }

    pub fn array_values(&self, name: &str) -> Vec<String> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        match self.vars.get(name) {
            None => Vec::new(),
            Some(v) => match &v.array {
                Some(Array::Indexed(m)) => m.values().cloned().collect(),
                Some(Array::Assoc(m)) => m.values().cloned().collect(),
                None => v.value.iter().cloned().collect(),
            },
        }
    }

    /// Sparse indexed array slicing (`${a[@]:offset[:length]}`): in bash,
    /// `offset` is an array index (not a position in the dense value list)
    /// and `length` is the maximum number of elements to take.
    pub fn array_slice_indexed(&self, name: &str, offset: i64, length: Option<i64>) -> Option<Vec<String>> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let v = self.vars.get(name)?;
        let Array::Indexed(m) = v.array.as_ref()? else { return None };
        let start = if offset < 0 {
            let Some(&last) = m.keys().next_back() else { return Some(Vec::new()) };
            let s = last + 1 + offset;
            if s < 0 {
                return Some(Vec::new());
            }
            s
        } else {
            offset
        };
        let iter = m.range(start..).map(|(_, val)| val.clone());
        let out = match length {
            Some(l) => iter.take(l.max(0) as usize).collect(),
            None => iter.collect(),
        };
        Some(out)
    }

    pub fn array_keys(&self, name: &str) -> Vec<String> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        match self.vars.get(name) {
            None => Vec::new(),
            Some(v) => match &v.array {
                Some(Array::Indexed(m)) => m.keys().map(|k| k.to_string()).collect(),
                Some(Array::Assoc(m)) => m.keys().cloned().collect(),
                None => if v.value.is_some() { vec!["0".into()] } else { Vec::new() },
            },
        }
    }

    pub fn set_element(&mut self, name: &str, key: &str, value: &str, append: bool) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let is_int = self.vars.get(name).is_some_and(|v| v.integer);
        let expr_owned;
        let effective_val = if append && is_int {
            let prev = self.array_get(name, key).filter(|v| !v.is_empty()).unwrap_or_else(|| "0".into());
            expr_owned = format!("({})+({})", prev, value);
            expr_owned.as_str()
        } else {
            value
        };
        let owned;
        let value = if self.vars.get(name).is_some_and(|v| v.integer || v.lower || v.upper) {
            owned = self.transform_value(name, effective_val)?;
            owned.as_str()
        } else {
            effective_val
        };
        let append = append && !is_int;
        let assoc = self.is_assoc(name);
        self.declare_array(name, assoc)?;
        let v = self.vars.get_mut(name).unwrap();
        match v.array.as_mut().unwrap() {
            Array::Assoc(m) => {
                let e = m.entry(key.to_string()).or_default();
                if !append {
                    e.clear();
                }
                e.push_str(value);
            }
            Array::Indexed(m) => {
                let i: i64 = key.parse().map_err(|_| VarError(format!("{}: bad array subscript", key)))?;
                let i = Self::resolve_index(m, i);
                if i < 0 {
                    return Err(VarError(format!("{}[{}]: bad array subscript", name, key)));
                }
                let e = m.entry(i).or_default();
                if !append {
                    e.clear();
                }
                e.push_str(value);
            }
        }
        Ok(())
    }

    /// `a=(...)` / `a+=(...)`. Items with a key come from `[k]=v`.
    pub fn set_array(&mut self, name: &str, items: Vec<(Option<String>, String)>, append: bool) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let assoc = self.is_assoc(name);
        if !append {
            if self.vars.get(name).is_some_and(|v| v.readonly) {
                return Err(VarError(format!("{}: is read only", name)));
            }
            let fresh = if assoc { Array::Assoc(Default::default()) } else { Array::Indexed(Default::default()) };
            let v = self.vars.entry(name.to_string()).or_default();
            v.value = None;
            v.array = Some(fresh);
        } else {
            self.declare_array(name, assoc)?;
        }
        let mut next: i64 = match self.vars.get(name).and_then(|v| v.array.as_ref()) {
            Some(Array::Indexed(m)) => m.keys().next_back().map_or(0, |k| k + 1),
            _ => 0,
        };
        for (key, value) in items {
            let key = match key {
                Some(k) => {
                    if let Ok(i) = k.parse::<i64>() {
                        next = i + 1;
                    }
                    k
                }
                None => {
                    let k = next.to_string();
                    next += 1;
                    k
                }
            };
            self.set_element(name, &key, &value, false)?;
        }
        Ok(())
    }

    pub fn unset_element(&mut self, name: &str, key: &str) {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        if let Some(v) = self.vars.get_mut(name) {
            match &mut v.array {
                Some(Array::Assoc(m)) => {
                    m.remove(key);
                }
                Some(Array::Indexed(m)) => {
                    if let Ok(i) = key.parse::<i64>() {
                        let i = Self::resolve_index(m, i);
                        m.remove(&i);
                    }
                }
                None => {}
            }
        }
    }

    // ---- local variables (bash) ----

    /// Makes `name` local to the running function; its previous value
    /// comes back when the function returns.
    pub fn make_local(&mut self, name: &str) -> Result<(), VarError> {
        let saved = self.vars.get(name).cloned();
        let Some(frame) = self.local_frames.last_mut() else {
            return Err(VarError("local: can only be used in a function".into()));
        };
        if frame.iter().any(|(n, _)| n == name) {
            return Ok(());
        }
        frame.push((name.to_string(), saved));
        // A new local starts unset but keeps being exported if it was.
        let exported = self.vars.get(name).is_some_and(|v| v.exported);
        self.vars.remove(name);
        if exported {
            self.export_var(name);
        }
        Ok(())
    }

    pub fn in_function(&self) -> bool {
        !self.local_frames.is_empty()
    }

    /// `unset` as bash does it: a variable that is local to a calling
    /// function (not the running one) has that local removed, so the
    /// value from the scope outside it shows again and later assignments
    /// go there. bash-completion passes results back to callers this way.
    pub fn unset_scoped(&mut self, name: &str) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        let last = self.local_frames.len();
        let holder = self.local_frames.iter().rposition(|f| f.iter().any(|(n, _)| n == name));
        if let Some(i) = holder.filter(|&i| i + 1 < last) {
            if self.vars.get(name).is_some_and(|v| v.readonly) {
                return Err(VarError(format!("{}: is read only", name)));
            }
            let k = self.local_frames[i].iter().position(|(n, _)| n == name).unwrap_or(0);
            let (n, saved) = self.local_frames[i].remove(k);
            self.restore_var(&n, saved);
            return Ok(());
        }
        self.unset_var(name)
    }

    pub fn unset_var(&mut self, name: &str) -> Result<(), VarError> {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        if self.vars.get(name).is_some_and(|v| v.readonly) {
            return Err(VarError(format!("{}: is read only", name)));
        }
        self.vars.remove(name);
        Ok(())
    }

    /// Marks a variable exported, creating it unset-but-exported if needed.
    pub fn export_var(&mut self, name: &str) {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        self.vars.entry(name.to_string()).or_default().exported = true;
    }

    pub fn unexport_var(&mut self, name: &str) {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        if let Some(v) = self.vars.get_mut(name) {
            v.exported = false;
        }
    }

    pub fn set_readonly(&mut self, name: &str) {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        self.vars.entry(name.to_string()).or_default().readonly = true;
    }

    pub(crate) fn clear_readonly(&mut self, name: &str) {
        let resolved = self.resolved(name);
        let name: &str = &resolved;
        if let Some(v) = self.vars.get_mut(name) {
            v.readonly = false;
        }
    }

    pub fn local_frame_names(&self) -> Option<Vec<String>> {
        self.local_frames.last().map(|f| f.iter().map(|(n, _)| n.clone()).collect())
    }

    pub(crate) fn vars_snapshot(&self, name: &str) -> Option<Var> {
        let resolved = self.resolved(name);
        self.vars.get(resolved.as_ref()).cloned()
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
            .filter_map(|(k, v)| {
                if v.exported && v.array.is_none() {
                    v.value.as_deref().map(|val| (k.as_str(), val))
                } else {
                    None
                }
            })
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
        // bash-only builtins do not exist until their option is on, so a
        // POSIX script calling a function or program named `local` still works.
        let enabled = match name {
            "local" => self.opts.local,
            "source" => self.opts.source,
            "declare" | "typeset" => self.opts.arrays || self.opts.assoc || self.opts.local,
            _ => true,
        };
        if !enabled {
            return None;
        }
        self.builtins.get(name).copied()
    }

    pub fn builtin_names(&self) -> Vec<String> {
        let mut v: Vec<String> = self.builtins.keys().cloned().collect();
        v.sort();
        v
    }

    /// A function's definition as it was written.
    pub fn function_source(&self, name: &str) -> Option<String> {
        self.functions.get(name).map(|f| f.source.clone())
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

    /// True when the active `LC_CTYPE` locale is the single-byte `C` or
    /// `POSIX` locale (checking `LC_ALL`, then `LC_CTYPE`, then `LANG`).
    pub fn is_c_locale(&self) -> bool {
        let loc = self
            .get_var("LC_ALL")
            .filter(|v| !v.is_empty())
            .or_else(|| self.get_var("LC_CTYPE").filter(|v| !v.is_empty()))
            .or_else(|| self.get_var("LANG").filter(|v| !v.is_empty()));
        matches!(loc.as_deref(), Some("C" | "POSIX"))
    }

    pub fn out(&self, s: &str) -> bool {
        sys::write_all(1, &crate::bytes::encode(s)).is_ok()
    }

    pub fn error(&self, msg: &str) {
        let line = if self.report_lines && self.lineno > 0 { format!("line {}: ", self.lineno) } else { String::new() };
        let _ = sys::write_all(2, &crate::bytes::encode(&format!("flesh: {}{}\n", line, msg)));
    }

    // ---- running source text ----

    /// Parses and runs source text one complete command at a time.
    pub fn run_source(&mut self, src: &str) -> i32 {
        self.run_depth += 1;
        let st = self.run_source_inner(src);
        self.run_depth -= 1;
        st
    }

    fn run_source_inner(&mut self, src: &str) -> i32 {
        let mut p = Parser::new(src);
        let mut ran = false;
        let mut syntax_err = false;
        loop {
            // Aliases and bash options changed by one command apply from
            // the next one on.
            p.set_aliases(Rc::clone(&self.aliases));
            p.set_features(self.opts.features());
            match p.next_command() {
                Ok(Some(prog)) => {
                    if self.opts.noexec && !self.opts.interactive {
                        continue;
                    }
                    ran = true;
                    self.run_program(&prog);
                    if self.flow == Flow::Discard && self.run_depth == 1 && self.func_depth == 0 {
                        self.flow = Flow::Normal;
                    }
                    if self.flow != Flow::Normal {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    syntax_err = true;
                    self.lineno = p.line_of(e.pos);
                    self.error(&format!("syntax error: {}", e.message));
                    self.status = 2;
                    if !self.opts.interactive {
                        self.exit_status = 2;
                        self.flow = Flow::Exit;
                    }
                    break;
                }
            }
        }
        if !ran && !syntax_err {
            self.status = 0;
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
