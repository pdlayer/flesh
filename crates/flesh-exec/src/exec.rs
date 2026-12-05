use std::rc::Rc;

use flesh_syntax::ast::*;

use crate::expand::ExpandError;
use crate::{pattern, sys, Flow, Shell};

impl Shell {
    pub fn run_program(&mut self, p: &Program) -> i32 {
        for item in &p.items {
            if item.background {
                self.run_background(&item.and_or);
            } else {
                self.run_and_or(&item.and_or);
            }
            self.run_pending_traps();
            if self.flow != Flow::Normal {
                break;
            }
        }
        self.status
    }

    fn run_background(&mut self, ao: &AndOr) {
        let jc = self.job_control();
        let interactive = self.opts.interactive;
        let mut pgid = 0;
        match self.spawn(&mut pgid, false) {
            Ok(0) => {
                self.enter_child();
                // Without job control a background command must not steal
                // the terminal's input or be killed by the user's Ctrl+C.
                // With it, the job's own process group takes care of both.
                if !jc {
                    sys::ignore_signal(libc::SIGINT);
                    sys::ignore_signal(libc::SIGQUIT);
                    if let Ok(fd) = sys::open("/dev/null", libc::O_RDONLY) {
                        let _ = sys::dup2(fd, 0);
                        sys::close(fd);
                    }
                }
                self.run_and_or(ao);
                self.exit_child();
            }
            Ok(pid) => {
                let desc = self.current_line.trim().trim_end_matches('&').trim_end().to_string();
                let id = self.add_background_job(crate::Job::new(pgid, &[pid], &desc));
                if interactive {
                    let _ = sys::write_all(2, format!("[{}] {}\n", id, pid).as_bytes());
                }
                self.status = 0;
            }
            Err(e) => {
                self.error(&format!("cannot fork: {}", sys::strerror(&e)));
                self.status = 2;
            }
        }
    }

    fn run_and_or(&mut self, ao: &AndOr) -> i32 {
        let n = ao.rest.len();
        // `set -e` ignores failures of every pipeline but the last one in
        // an && / || list: `test -f x && rm x` must not abort the script.
        if n > 0 {
            self.errexit_off += 1;
        }
        let mut st = self.run_pipeline(&ao.first);
        if n > 0 {
            self.errexit_off -= 1;
        }
        for (i, (op, pl)) in ao.rest.iter().enumerate() {
            if self.flow != Flow::Normal {
                return st;
            }
            let run = match op {
                AndOrOp::And => st == 0,
                AndOrOp::Or => st != 0,
            };
            if run {
                let last = i == n - 1;
                if !last {
                    self.errexit_off += 1;
                }
                st = self.run_pipeline(pl);
                if !last {
                    self.errexit_off -= 1;
                }
            }
        }
        self.status = st;
        st
    }

    fn set_pipestatus(&mut self, statuses: &[i32]) {
        if self.opts.arrays {
            let items = statuses.iter().map(|s| (None, s.to_string())).collect();
            let _ = self.set_array("PIPESTATUS", items, false);
        }
    }

    fn run_pipeline(&mut self, pl: &Pipeline) -> i32 {
        if pl.negated {
            self.errexit_off += 1;
        }
        let mut st = if pl.commands.len() == 1 {
            let s = self.run_command(&pl.commands[0], false);
            if matches!(
                pl.commands[0],
                Command::Simple(_)
                    | Command::Compound(CompoundCommand::Subshell(_) | CompoundCommand::Cond(_) | CompoundCommand::Arith(_), _)
            ) {
                self.set_pipestatus(&[s]);
            }
            s
        } else {
            self.run_multi(&pl.commands, &pl.pipe_stderr)
        };
        if pl.negated {
            self.errexit_off -= 1;
            st = (st == 0) as i32;
        }
        self.status = st;
        st
    }

    fn run_multi(&mut self, cmds: &[Command], pipe_stderr: &[bool]) -> i32 {
        let n = cmds.len();
        let mut pids = Vec::with_capacity(n);
        let mut pgid = 0;
        let mut prev_read: Option<i32> = None;
        for (i, cmd) in cmds.iter().enumerate() {
            let (r, w) = if i < n - 1 {
                match sys::pipe() {
                    Ok(p) => (Some(p.0), Some(p.1)),
                    Err(e) => {
                        self.error(&format!("cannot create pipe: {}", sys::strerror(&e)));
                        break;
                    }
                }
            } else {
                (None, None)
            };
            let both = pipe_stderr.get(i).copied().unwrap_or(false);
            match self.spawn(&mut pgid, true) {
                Ok(0) => {
                    self.enter_child();
                    if let Some(fd) = prev_read {
                        let _ = sys::dup2(fd, 0);
                        sys::close(fd);
                    }
                    if let (Some(r), Some(w)) = (r, w) {
                        let _ = sys::dup2(w, 1);
                        if both {
                            let _ = sys::dup2(w, 2);
                        }
                        sys::close(w);
                        sys::close(r);
                    }
                    self.run_command(cmd, true);
                    self.exit_child();
                }
                Ok(pid) => pids.push(pid),
                Err(e) => self.error(&format!("cannot fork: {}", sys::strerror(&e))),
            }
            if let Some(fd) = prev_read {
                sys::close(fd);
            }
            if let Some(w) = w {
                sys::close(w);
            }
            prev_read = r;
        }
        if let Some(fd) = prev_read {
            sys::close(fd);
        }
        let desc = self.current_line.trim().to_string();
        let (last_st, statuses) = self.wait_foreground_pipeline(crate::Job::new(pgid, &pids, &desc));
        self.set_pipestatus(&statuses);
        let st = if self.opts.pipefail {
            statuses.iter().rev().copied().find(|&s| s != 0).unwrap_or(last_st)
        } else {
            last_st
        };
        self.check_errexit(st);
        st
    }

    /// Forks one process for a foreground command and waits for it.
    fn fork_foreground(&mut self, child: impl FnOnce(&mut Self) -> !) -> i32 {
        let mut pgid = 0;
        match self.spawn(&mut pgid, true) {
            Ok(0) => {
                self.enter_child();
                child(self)
            }
            Ok(pid) => {
                let desc = self.current_line.trim().to_string();
                self.wait_foreground(crate::Job::new(pgid, &[pid], &desc))
            }
            Err(e) => {
                self.error(&format!("cannot fork: {}", sys::strerror(&e)));
                2
            }
        }
    }

    fn check_errexit(&mut self, st: i32) {
        if st != 0 && self.errexit_off == 0 && self.flow == Flow::Normal {
            if self.func_depth == 0 || self.opts.errtrace {
                self.run_err_trap(st);
            }
            if self.opts.errexit && self.flow == Flow::Normal {
                self.flow = Flow::Exit;
                self.exit_status = st;
            }
        }
    }

    /// `in_child` means this process was forked just for this command, so
    /// an external program can replace it instead of forking again.
    fn run_command(&mut self, cmd: &Command, in_child: bool) -> i32 {
        let fd_mark = self.procsubst_fds.len();
        let pid_mark = self.procsubst_pids.len();
        let st = match cmd {
            Command::Simple(sc) => {
                let st = self.run_simple(sc, in_child);
                self.close_procsubst_since(fd_mark, pid_mark);
                st
            }
            Command::Compound(cc, redirs) => {
                let saved = match self.apply_redirects(redirs) {
                    Ok(s) => s,
                    Err(e) => {
                        self.close_procsubst_since(fd_mark, pid_mark);
                        self.error(&e);
                        self.status = 1;
                        self.check_errexit(1);
                        return 1;
                    }
                };
                let st = self.run_compound(cc, in_child);
                self.restore_fds(saved);
                self.close_procsubst_since(fd_mark, pid_mark);
                st
            }
            Command::FunctionDef(f) => {
                self.functions.insert(f.name.clone(), Rc::clone(f));
                0
            }
        };
        self.status = st;
        st
    }

    fn run_compound(&mut self, cc: &CompoundCommand, in_child: bool) -> i32 {
        match cc {
            CompoundCommand::Brace(p) => self.run_program(p),
            CompoundCommand::Subshell(p) => {
                if in_child {
                    return self.run_program(p);
                }
                let st = self.fork_foreground(|sh| {
                    sh.run_program(p);
                    sh.exit_child()
                });
                self.check_errexit(st);
                st
            }
            CompoundCommand::If { branches, otherwise } => {
                for (cond, body) in branches {
                    self.errexit_off += 1;
                    let c = self.run_program(cond);
                    self.errexit_off -= 1;
                    if self.flow != Flow::Normal {
                        return c;
                    }
                    if c == 0 {
                        return self.run_program(body);
                    }
                }
                match otherwise {
                    Some(p) => self.run_program(p),
                    None => 0,
                }
            }
            CompoundCommand::Loop { kind, cond, body } => {
                self.loop_depth += 1;
                let mut st = 0;
                loop {
                    self.errexit_off += 1;
                    let c = self.run_program(cond);
                    self.errexit_off -= 1;
                    if self.loop_control() {
                        break;
                    }
                    if (c == 0) != (*kind == LoopKind::While) {
                        break;
                    }
                    st = self.run_program(body);
                    if self.loop_control() {
                        break;
                    }
                }
                self.loop_depth -= 1;
                if self.flow == Flow::Normal {
                    self.status = st;
                }
                st
            }
            CompoundCommand::For { var, words, body } => {
                let items = match words {
                    Some(ws) => match self.expand_words(ws) {
                        Ok(v) => v,
                        Err(e) => return self.expansion_failed(e),
                    },
                    None => self.positional.clone(),
                };
                self.loop_depth += 1;
                let mut st = 0;
                for item in items {
                    if let Err(e) = self.set_var(var, &item) {
                        self.error(&e.0);
                        st = 1;
                        break;
                    }
                    st = self.run_program(body);
                    if self.loop_control() {
                        break;
                    }
                }
                self.loop_depth -= 1;
                st
            }
            CompoundCommand::Cond(e) => {
                let st = match self.eval_cond(e) {
                    Ok(true) => 0,
                    Ok(false) => 1,
                    Err(e) => {
                        self.error(&e.0);
                        2
                    }
                };
                self.check_errexit(st);
                st
            }
            CompoundCommand::Arith(w) => {
                let st = match self.expand_string(w).map_err(|e| e.0).and_then(|t| crate::arith::eval(self, &t)) {
                    Ok(v) => (v == 0) as i32,
                    Err(e) => {
                        self.error(&format!("((: {}", e));
                        1
                    }
                };
                self.check_errexit(st);
                st
            }
            CompoundCommand::ArithFor { init, cond, step, body } => {
                let eval = |sh: &mut Self, w: &Word, empty: i64| -> Result<i64, String> {
                    let t = sh.expand_string(w).map_err(|e| e.0)?;
                    if t.trim().is_empty() {
                        return Ok(empty);
                    }
                    crate::arith::eval(sh, &t)
                };
                if let Err(e) = eval(self, init, 0) {
                    self.error(&format!("for: {}", e));
                    self.check_errexit(1);
                    return 1;
                }
                self.loop_depth += 1;
                let mut st = 0;
                let mut arith_err = false;
                loop {
                    match eval(self, cond, 1) {
                        Ok(0) => break,
                        Ok(_) => {}
                        Err(e) => {
                            self.error(&format!("for: {}", e));
                            st = 1;
                            arith_err = true;
                            break;
                        }
                    }
                    st = self.run_program(body);
                    if self.loop_control() {
                        break;
                    }
                    if let Err(e) = eval(self, step, 0) {
                        self.error(&format!("for: {}", e));
                        st = 1;
                        arith_err = true;
                        break;
                    }
                }
                self.loop_depth -= 1;
                if arith_err {
                    self.check_errexit(st);
                }
                st
            }
            CompoundCommand::Case { word, arms } => {
                let subject = match self.expand_string(word) {
                    Ok(s) => s,
                    Err(e) => return self.expansion_failed(e),
                };
                let mut st = 0;
                let mut i = 0;
                // `;&` runs the next body without testing its patterns.
                let mut fall = false;
                while i < arms.len() {
                    let arm = &arms[i];
                    let mut hit = fall;
                    if !hit {
                        for pat in &arm.patterns {
                            let p = match self.expand_pattern(pat) {
                                Ok(p) => p,
                                Err(e) => return self.expansion_failed(e),
                            };
                            if pattern::matches_with(&p, &subject, self.opts.match_opts(true)) {
                                hit = true;
                                break;
                            }
                        }
                    }
                    fall = false;
                    if hit {
                        st = self.run_program(&arm.body);
                        if self.flow != Flow::Normal {
                            return st;
                        }
                        match arm.end {
                            CaseEnd::Break => return st,
                            CaseEnd::FallThrough => fall = true,
                            CaseEnd::TestNext => {}
                        }
                    }
                    i += 1;
                }
                self.status = st;
                st
            }
        }
    }

    /// Consumes a pending break/continue aimed at the current loop.
    /// Returns true when the loop must stop.
    fn loop_control(&mut self) -> bool {
        match self.flow {
            Flow::Normal => false,
            Flow::Break(n) => {
                self.flow = if n > 1 { Flow::Break(n - 1) } else { Flow::Normal };
                true
            }
            Flow::Continue(n) => {
                if n > 1 {
                    self.flow = Flow::Continue(n - 1);
                    true
                } else {
                    self.flow = Flow::Normal;
                    false
                }
            }
            Flow::Return | Flow::Exit | Flow::Discard => true,
        }
    }

    fn expansion_failed(&mut self, e: ExpandError) -> i32 {
        self.error(&e.0);
        if std::mem::take(&mut self.glob_failed) {
            self.status = 1;
            if self.flow == Flow::Normal {
                self.flow = Flow::Discard;
            }
            return 1;
        }
        // POSIX: an expansion error makes a non-interactive shell exit.
        if !self.opts.interactive {
            self.flow = Flow::Exit;
            self.exit_status = 2;
        }
        self.status = 2;
        2
    }

    /// Expands plain `name=value` assignments to pairs, and performs the
    /// bash forms (`a[i]=`, `a=(...)`, `+=`) right away: those cannot be
    /// temporary for one command anyway.
    fn expand_assignments(&mut self, assigns: &[Assignment]) -> Result<Vec<(String, String)>, ExpandError> {
        let mut out = Vec::with_capacity(assigns.len());
        for a in assigns {
            if a.index.is_none() && a.array.is_none() && !a.append {
                out.push((a.name.clone(), self.expand_assignment_string(&a.value)?));
                continue;
            }
            if let Err(e) = self.apply_bash_assignment(a)? {
                self.error(&e);
            }
        }
        Ok(out)
    }

    /// Ok(Err(msg)) for a variable error (read-only and the like), Err for
    /// an expansion error.
    pub(crate) fn apply_bash_assignment(&mut self, a: &Assignment) -> Result<Result<(), String>, ExpandError> {
        if let Some(items) = &a.array {
            let mut values: Vec<(Option<String>, String)> = Vec::new();
            for w in items {
                // `[key]=value` inside an array literal (key may contain
                // quotes or expansions like `["a b"]=1` or `[$k]=1`).
                if let Some((key_parts, val_parts)) = split_array_keyed_item(&w.parts) {
                    let key_word = Word { parts: key_parts, span: w.span };
                    let key = if self.is_assoc(&a.name) {
                        self.expand_string(&key_word)?
                    } else {
                        let t = self.expand_string(&key_word)?;
                        crate::arith::eval(self, &t).map_err(ExpandError)?.to_string()
                    };
                    let value = self.expand_assignment_string(&Word { parts: val_parts, span: w.span })?;
                    values.push((Some(key), value));
                    continue;
                }
                for f in self.expand_words(std::slice::from_ref(w))? {
                    values.push((None, f));
                }
            }
            return Ok(self.set_array(&a.name, values, a.append).map_err(|e| e.0));
        }
        let value = self.expand_assignment_string(&a.value)?;
        if let Some(idx) = &a.index {
            let text = self.expand_string(idx)?;
            let key = if self.is_assoc(&a.name) { text } else { crate::arith::eval(self, &text).map_err(ExpandError)?.to_string() };
            return Ok(self.set_element(&a.name, &key, &value, a.append).map_err(|e| e.0));
        }
        let value = if a.append && self.is_integer(&a.name) {
            // `n+=5` on an integer adds.
            format!("({})+({})", self.get_var(&a.name).filter(|v| !v.is_empty()).unwrap_or_else(|| "0".into()), value)
        } else if a.append {
            format!("{}{}", self.get_var(&a.name).unwrap_or_default(), value)
        } else {
            value
        };
        if a.append && self.is_array(&a.name) {
            return Ok(self.set_element(&a.name, "0", &value, false).map_err(|e| e.0));
        }
        Ok(self.set_var(&a.name, &value).map_err(|e| e.0))
    }

    /// `local a=(1 2)`: array values given to declaration builtins.
    /// `was_ro` tracks which names were already readonly *before* the builtin
    /// ran, so `local -r a=(1 2)` can initialize `a` before locking it.
    fn apply_decl_assignments(&mut self, sc: &SimpleCommand, was_ro: &[bool], builtin_ok: bool) {
        for (i, a) in sc.decl_assignments.iter().enumerate() {
            let newly_ro = builtin_ok
                && !was_ro.get(i).copied().unwrap_or(false)
                && self.var(&a.name).is_some_and(|v| v.readonly);
            if newly_ro {
                self.clear_readonly(&a.name);
            }
            match self.apply_bash_assignment(a) {
                Ok(Ok(())) => {}
                Ok(Err(e)) | Err(ExpandError(e)) => self.error(&e),
            }
            if newly_ro {
                self.set_readonly(&a.name);
            }
        }
    }

    fn decl_readonly_snapshot(&self, sc: &SimpleCommand) -> Vec<bool> {
        sc.decl_assignments
            .iter()
            .map(|a| self.var(&a.name).is_some_and(|v| v.readonly))
            .collect()
    }

    fn trace(&self, assigns: &[(String, String)], words: &[String]) {
        if !self.opts.xtrace {
            return;
        }
        let ps4 = self.get_var("PS4").unwrap_or_else(|| "+ ".into());
        let mut parts: Vec<String> = assigns.iter().map(|(k, v)| format!("{}={}", k, quote_for_trace(v))).collect();
        parts.extend(words.iter().map(|w| quote_for_trace(w)));
        let _ = sys::write_all(2, format!("{}{}\n", ps4, parts.join(" ")).as_bytes());
    }

    fn run_simple(&mut self, sc: &SimpleCommand, in_child: bool) -> i32 {
        self.cmdsub_status = None;
        if sc.line > 0 {
            self.lineno = sc.line;
            let _ = self.set_var("LINENO", &sc.line.to_string());
        }
        let words = match self.expand_words(&sc.words) {
            Ok(w) => w,
            Err(e) => return self.expansion_failed(e),
        };
        if words.is_empty() {
            // Pure assignment / redirection command: expand and apply each
            // assignment sequentially so `a=1 b=$a` sets `b=1`.
            let mut traced = Vec::with_capacity(sc.assignments.len());
            for a in &sc.assignments {
                if a.index.is_none() && a.array.is_none() && !a.append {
                    let val = match self.expand_assignment_string(&a.value) {
                        Ok(v) => v,
                        Err(e) => return self.expansion_failed(e),
                    };
                    traced.push((a.name.clone(), val.clone()));
                    if let Err(e) = self.set_var(&a.name, &val) {
                        self.error(&e.0);
                        return self.special_failure(1);
                    }
                } else {
                    match self.apply_bash_assignment(a) {
                        Ok(Ok(())) => {}
                        Ok(Err(e)) => {
                            self.error(&e);
                            return self.special_failure(1);
                        }
                        Err(e) => return self.expansion_failed(e),
                    }
                }
            }
            self.trace(&traced, &words);
            // Redirections still happen (`> file` creates it), but they
            // only last for this empty command.
            let saved = match self.apply_redirects(&sc.redirects) {
                Ok(s) => s,
                Err(e) => {
                    self.error(&e);
                    self.check_errexit(1);
                    return 1;
                }
            };
            self.restore_fds(saved);
            let st = self.cmdsub_status.unwrap_or(0);
            self.check_errexit(st);
            return st;
        }
        let assigns = match self.expand_assignments(&sc.assignments) {
            Ok(a) => a,
            Err(e) => return self.expansion_failed(e),
        };
        self.trace(&assigns, &words);

        let name = words[0].clone();
        let builtin = self.builtin(&name);

        if let Some(b) = builtin.filter(|b| b.special) {
            for (k, v) in &assigns {
                if let Err(e) = self.set_var(k, v) {
                    self.error(&e.0);
                    return self.special_failure(1);
                }
            }
            let saved = match self.apply_redirects(&sc.redirects) {
                Ok(s) => s,
                Err(e) => {
                    self.error(&e);
                    return self.special_failure(1);
                }
            };
            let was_ro = self.decl_readonly_snapshot(sc);
            let st = (b.run)(self, &words);
            self.apply_decl_assignments(sc, &was_ro, st == 0);
            // `exec` with only redirections changes the shell's own fds.
            if name == "exec" && (words.len() == 1 || (words.len() == 2 && words[1] == "--")) {
                saved.forget();
            } else {
                self.restore_fds(saved);
            }
            self.check_errexit(st);
            return st;
        }

        if let Some(f) = self.functions.get(&name).cloned() {
            let saved_vars = self.temp_assign(&assigns, true);
            let st = match self.apply_redirects(&sc.redirects) {
                Ok(saved) => {
                    let st = self.call_function(&f, &words[1..]);
                    self.restore_fds(saved);
                    st
                }
                Err(e) => {
                    self.error(&e);
                    1
                }
            };
            self.undo_temp_assign(saved_vars);
            self.check_errexit(st);
            return st;
        }

        if let Some(b) = builtin {
            let saved_vars = self.temp_assign(&assigns, true);
            let st = match self.apply_redirects(&sc.redirects) {
                Ok(saved) => {
                    let was_ro = self.decl_readonly_snapshot(sc);
                    let st = (b.run)(self, &words);
                    self.apply_decl_assignments(sc, &was_ro, st == 0);
                    self.restore_fds(saved);
                    st
                }
                Err(e) => {
                    self.error(&e);
                    1
                }
            };
            self.undo_temp_assign(saved_vars);
            self.check_errexit(st);
            return st;
        }

        if self.opts.autocd && words.len() == 1 && assigns.is_empty() && sc.redirects.is_empty() {
            let is_cmd = if name.contains('/') {
                sys::is_executable(&name)
            } else {
                self.find_in_path(&name).is_some()
            };
            if !is_cmd && crate::bytes::to_path_buf(&name).is_dir() {
                if let Some(cd) = self.builtin("cd") {
                    let cd_args = ["cd".to_string(), "--".to_string(), name.clone()];
                    let st = (cd.run)(self, &cd_args);
                    self.check_errexit(st);
                    return st;
                }
            }
        }

        if in_child {
            self.exec_external(&words, &assigns, &sc.redirects);
        }
        let st = self.fork_foreground(|sh| sh.exec_external(&words, &assigns, &sc.redirects));
        self.check_errexit(st);
        st
    }

    fn special_failure(&mut self, st: i32) -> i32 {
        // Errors in special builtins abort a script (POSIX 2.8.1).
        if !self.opts.interactive {
            self.flow = Flow::Exit;
            self.exit_status = st;
        }
        st
    }

    fn temp_assign(&mut self, assigns: &[(String, String)], export: bool) -> Vec<(String, Option<crate::Var>)> {
        let mut saved = Vec::new();
        for (k, v) in assigns {
            saved.push((k.clone(), self.vars_snapshot(k)));
            if let Err(e) = self.set_var(k, v) {
                self.error(&e.0);
                continue;
            }
            if export {
                self.export_var(k);
            }
        }
        saved
    }

    fn undo_temp_assign(&mut self, saved: Vec<(String, Option<crate::Var>)>) {
        for (k, v) in saved.into_iter().rev() {
            self.restore_var(&k, v);
        }
    }

    pub fn call_function(&mut self, f: &FunctionDef, args: &[String]) -> i32 {
        let saved = std::mem::replace(&mut self.positional, args.to_vec());
        self.func_depth += 1;
        self.local_frames.push(Vec::new());
        let mut st = self.run_command(&f.body, false);
        if let Some(frame) = self.local_frames.pop() {
            for (name, var) in frame.into_iter().rev() {
                self.restore_var(&name, var);
            }
        }
        self.func_depth -= 1;
        self.positional = saved;
        if self.flow == Flow::Return {
            self.flow = Flow::Normal;
            st = self.status;
        }
        self.status = st;
        st
    }

    /// Runs an external command in the current process. Never returns.
    pub fn exec_external(&mut self, words: &[String], assigns: &[(String, String)], redirects: &[Redirect]) -> ! {
        if let Err(e) = self.apply_redirects(redirects) {
            self.error(&e);
            sys::exit(1);
        }
        let name = &words[0];
        let Some(path) = self.find_in_path(name) else {
            self.error(&format!("{}: not found", name));
            sys::exit(127);
        };
        let env = self.environment(assigns);
        let err = sys::execve(&path, words, &env);
        match err.raw_os_error() {
            Some(libc::ENOEXEC) => {
                // A file without a #! line is a shell script by tradition;
                // run it with this same shell.
                let me = std::env::current_exe().map(|p| p.to_string_lossy().into_owned()).unwrap_or_else(|_| "/bin/sh".into());
                let mut argv = vec![me.clone(), path.clone()];
                argv.extend(words[1..].iter().cloned());
                let err = sys::execve(&me, &argv, &env);
                self.error(&format!("{}: {}", name, sys::strerror(&err)));
                sys::exit(126);
            }
            Some(libc::ENOENT) => {
                self.error(&format!("{}: not found", name));
                sys::exit(127);
            }
            Some(libc::EACCES) if crate::bytes::to_path_buf(&path).is_dir() => {
                self.error(&format!("{}: Is a directory", name));
                sys::exit(126);
            }
            _ => {
                self.error(&format!("{}: {}", name, sys::strerror(&err)));
                sys::exit(126);
            }
        }
    }

    /// Runs a command found by name, skipping functions (for `command`).
    pub fn run_command_no_functions(&mut self, words: &[String]) -> i32 {
        if let Some(b) = self.builtin(&words[0]) {
            return (b.run)(self, words);
        }
        self.fork_foreground(|sh| sh.exec_external(words, &[], &[]))
    }
}

/// Splits `[key]=value` in an array literal into `(key_parts, value_parts)`
/// even when `key` contains quoted text or parameter expansions (`["a b"]=1`,
/// `[$k]=1`).
fn split_array_keyed_item(parts: &[WordPart]) -> Option<(Vec<WordPart>, Vec<WordPart>)> {
    let WordPart::Literal(first) = parts.first()? else { return None };
    if !first.starts_with('[') {
        return None;
    }
    let mut key_parts = Vec::new();
    let mut depth = 0usize;
    for (pi, part) in parts.iter().enumerate() {
        let start_in_part = if pi == 0 {
            depth = 1;
            1
        } else {
            0
        };
        match part {
            WordPart::Literal(s) => {
                let bytes = s.as_bytes();
                let mut i = start_in_part;
                while i < bytes.len() {
                    if bytes[i] == b'[' {
                        depth += 1;
                    } else if bytes[i] == b']' {
                        depth -= 1;
                        if depth == 0 {
                            if bytes.get(i + 1) == Some(&b'=') {
                                if i > start_in_part {
                                    key_parts.push(WordPart::Literal(s[start_in_part..i].to_string()));
                                }
                                let mut val_parts = Vec::new();
                                if i + 2 < s.len() {
                                    val_parts.push(WordPart::Literal(s[i + 2..].to_string()));
                                }
                                val_parts.extend(parts[pi + 1..].iter().cloned());
                                return Some((key_parts, val_parts));
                            }
                            return None;
                        }
                    }
                    i += 1;
                }
                if start_in_part < s.len() {
                    key_parts.push(WordPart::Literal(s[start_in_part..].to_string()));
                }
            }
            other => key_parts.push(other.clone()),
        }
    }
    None
}

fn quote_for_trace(s: &str) -> String {
    if !s.is_empty() && s.chars().all(|c| c.is_ascii_alphanumeric() || "-_./=:,+@%".contains(c)) {
        s.to_string()
    } else {
        format!("'{}'", s.replace('\'', "'\\''"))
    }
}
