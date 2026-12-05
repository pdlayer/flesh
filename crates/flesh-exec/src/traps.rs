//! `trap`: commands run when a signal arrives or the shell exits.

use crate::{sys, Flow, Shell};

/// Pseudo-signal number for `trap ... ERR` (bash).
pub const TRAP_ERR: i32 = -1;

impl Shell {
    /// None restores the default action, Some("") ignores the signal.
    pub fn set_trap(&mut self, sig: i32, action: Option<String>) {
        self.subshell_traps = None;
        match &action {
            None => {
                self.traps.remove(&sig);
                if sig > 0 {
                    self.default_disposition(sig);
                }
            }
            Some(a) => {
                if sig > 0 {
                    if a.is_empty() {
                        sys::ignore_signal(sig);
                    } else {
                        sys::catch_signal(sig);
                    }
                }
                self.traps.insert(sig, a.clone());
            }
        }
    }

    /// What a signal does when no trap is set. An interactive shell must
    /// survive Ctrl+C, `kill` and, with job control, Ctrl+Z.
    fn default_disposition(&self, sig: i32) {
        let interactive = self.opts.interactive && !self.in_subshell;
        match sig {
            libc::SIGINT if interactive => sys::catch_signal(sig),
            libc::SIGQUIT | libc::SIGTERM if interactive => sys::ignore_signal(sig),
            libc::SIGTSTP | libc::SIGTTIN | libc::SIGTTOU if self.job_control() => sys::ignore_signal(sig),
            _ => sys::default_signal(sig),
        }
    }

    pub fn has_trap(&self, sig: i32) -> bool {
        self.traps.get(&sig).is_some_and(|a| !a.is_empty())
    }

    pub fn traps_sorted(&self) -> Vec<(i32, String)> {
        let map = self.subshell_traps.as_ref().unwrap_or(&self.traps);
        let mut v: Vec<(i32, String)> = map.iter().map(|(k, v)| (*k, v.clone())).collect();
        v.sort();
        v
    }

    /// Runs traps for signals that arrived since the last check. Called
    /// between commands, never from the signal handler itself.
    pub fn run_pending_traps(&mut self) {
        if self.in_trap {
            return;
        }
        for sig in sys::take_pending() {
            let Some(action) = self.traps.get(&sig).filter(|a| !a.is_empty()).cloned() else { continue };
            self.in_trap = true;
            let status = self.status;
            self.run_source(&action);
            // A trap must not change $? for the code it interrupted,
            // unless it ends the shell.
            if self.flow != Flow::Exit {
                self.status = status;
            }
            self.in_trap = false;
        }
    }

    /// Runs the EXIT trap once, keeping the exit status unless the trap
    /// itself calls `exit` with a new one.
    pub fn run_exit_trap(&mut self) {
        let Some(action) = self.traps.remove(&0).filter(|a| !a.is_empty()) else { return };
        let st = self.final_status();
        self.flow = Flow::Normal;
        self.in_trap = true;
        self.status = st;
        self.run_source(&action);
        self.in_trap = false;
        if self.flow != Flow::Exit {
            self.flow = Flow::Exit;
            self.exit_status = st;
        }
    }

    /// Runs the ERR trap (bash) when a command fails with non-zero status.
    pub(crate) fn run_err_trap(&mut self, st: i32) {
        if self.in_err_trap {
            return;
        }
        let Some(action) = self.traps.get(&TRAP_ERR).filter(|a| !a.is_empty()).cloned() else { return };
        self.in_err_trap = true;
        self.status = st;
        self.run_source(&action);
        self.in_err_trap = false;
        if self.flow != Flow::Exit {
            self.status = st;
        }
    }

    /// A subshell starts with the parent's ignored signals but not its
    /// trap commands (POSIX 2.12). With `set -E` (`errtrace`), the ERR
    /// trap is inherited by subshells as in bash.
    pub(crate) fn reset_traps_for_child(&mut self) {
        self.subshell_traps = Some(self.traps.clone());
        let keep_err = self.opts.errtrace;
        let caught: Vec<i32> = self
            .traps
            .iter()
            .filter(|(&s, a)| !a.is_empty() && !(keep_err && s == TRAP_ERR))
            .map(|(s, _)| *s)
            .collect();
        for sig in caught {
            self.traps.remove(&sig);
            if sig > 0 {
                sys::default_signal(sig);
            }
        }
    }
}
