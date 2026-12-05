//! Startup files: what a shell reads before the first command.

use flesh_exec::Shell;

/// Written to ~/.fleshrc the first time an interactive flesh starts, so
/// the features that are off by default are easy to discover.
const TEMPLATE: &str = r#"# ~/.fleshrc - read by every interactive flesh (not by scripts or `sh`).
# It is an ordinary shell script: conditions, functions and variables work.
# Uncomment what you want.

# Colour the command line while typing.
# set -o highlight

# Show in grey how a command could continue, from your history.
# Right arrow or End takes it, Alt+F takes one word.
# set -o suggest

# Colours: command error keyword operator redirect string variable
# substitution comment path argument assignment suggest.
# Styles: red, brightred, #rrggbb, 0-255, bg=blue, bold, underline...
# color command green
# color error red,bold
# color suggest brightblack

# Prompt: \u user, \h host, \w directory, \$ is # for root, \e escape.
# PS1='\e[32m\u@\h\e[0m \w \$ '

# Or build the prompt from segments (this replaces PS1):
# cwd user host char status duration jobs time git venv.
# Options after a colon: cwd:depth=3, duration:min=2s, git:dirty,
# time:seconds, any:color=STYLE.
# prompt left cwd git:dirty char
# prompt right status duration jobs
# Shrink old prompts to "$ " once a command runs.
# prompt transient on
# Your own segment: the output of a function. --async runs it in the
# background so a slow command never delays the prompt.
# k8s() { kubectl config current-context 2>/dev/null; }
# prompt segment k8s k8s --async --color cyan

# Keep history in a plain text file instead of flesh's own log.
# HISTFILE=~/.flesh_history

# alias ll='ls -l'
"#;

fn home() -> Option<String> {
    std::env::var("HOME").ok().filter(|h| !h.is_empty())
}

fn quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn source(sh: &mut Shell, path: &str) {
    if std::path::Path::new(path).is_file() {
        sh.run_source(&format!(". {}", quote(path)));
        sh.flow = flesh_exec::Flow::Normal;
    }
}

/// Runs the startup files in the order POSIX and login conventions
/// expect: profile files for login shells, then $ENV, then ~/.fleshrc.
pub fn run(sh: &mut Shell, login: bool) {
    if login {
        source(sh, "/etc/profile");
        if let Some(h) = home() {
            source(sh, &format!("{}/.profile", h));
        }
    }
    if !sh.opts.interactive {
        return;
    }
    // POSIX: ENV is parameter-expanded and sourced by interactive shells.
    if let Some(env) = sh.get_var("ENV").filter(|e| !e.is_empty()) {
        let path = sh.expand_prompt(&env);
        source(sh, &path);
    }
    if sh.opts.posix {
        return;
    }
    let Some(h) = home() else { return };
    let rc = format!("{}/.fleshrc", h);
    if !std::path::Path::new(&rc).exists() {
        // Failing to write it is harmless (read-only home, for example).
        let _ = std::fs::write(&rc, TEMPLATE);
    }
    source(sh, &rc);
}
