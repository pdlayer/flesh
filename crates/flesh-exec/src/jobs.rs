//! Jobs: background commands, and with job control (interactive shells)
//! process groups, the terminal hand-over and stopped jobs.

use std::io;

use crate::{sys, Shell};

#[derive(Debug, Clone)]
pub struct Proc {
    pub pid: i32,
    pub status: Option<i32>,
    pub stopped: bool,
}

#[derive(Debug, Clone)]
pub struct Job {
    /// 0 until the job needs a number (a foreground job that never stops
    /// does not use one up).
    pub id: usize,
    pub pgid: i32,
    pub procs: Vec<Proc>,
    pub desc: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JobState {
    Running,
    Stopped,
    Done(i32),
}

impl Job {
    pub fn new(pgid: i32, pids: &[i32], desc: &str) -> Self {
        Job {
            id: 0,
            pgid,
            procs: pids.iter().map(|&pid| Proc { pid, status: None, stopped: false }).collect(),
            desc: desc.to_string(),
        }
    }

    pub fn state(&self) -> JobState {
        if self.procs.iter().all(|p| p.status.is_some()) {
            return JobState::Done(self.procs.last().and_then(|p| p.status).unwrap_or(0));
        }
        if self.procs.iter().all(|p| p.stopped || p.status.is_some()) {
            JobState::Stopped
        } else {
            JobState::Running
        }
    }

    pub fn last_pid(&self) -> i32 {
        self.procs.last().map(|p| p.pid).unwrap_or(0)
    }

    /// Applies a raw wait status; false if the pid is not in this job.
    fn update(&mut self, pid: i32, raw: i32) -> bool {
        let Some(p) = self.procs.iter_mut().find(|p| p.pid == pid) else { return false };
        if libc::WIFSTOPPED(raw) {
            p.stopped = true;
        } else if libc::WIFCONTINUED(raw) {
            p.stopped = false;
        } else {
            p.stopped = false;
            p.status = Some(sys::decode_status(raw));
        }
        true
    }
}

/// How `jobs` and notifications describe a job's state.
pub fn describe_state(state: JobState) -> String {
    match state {
        JobState::Running => "Running".into(),
        JobState::Stopped => "Stopped".into(),
        JobState::Done(0) => "Done".into(),
        JobState::Done(st) if st > 128 => match st - 128 {
            libc::SIGINT => "Interrupt".into(),
            libc::SIGKILL => "Killed".into(),
            libc::SIGTERM => "Terminated".into(),
            libc::SIGHUP => "Hangup".into(),
            libc::SIGSEGV => "Segmentation fault".into(),
            libc::SIGPIPE => "Broken pipe".into(),
            libc::SIGABRT => "Aborted".into(),
            n => format!("Signal {}", n),
        },
        JobState::Done(st) => format!("Exit {}", st),
    }
}

impl Shell {
    /// Job control is only for the interactive shell itself: subshells and
    /// scripts keep every command in one process group, so a script's
    /// children die with it on Ctrl+C.
    pub fn job_control(&self) -> bool {
        self.opts.monitor && self.tty_fd >= 0 && !self.in_subshell
    }

    /// Takes over the terminal for job control. Called once when an
    /// interactive shell starts on a terminal.
    pub fn init_job_control(&mut self) {
        let Some(tty) = sys::save_fd(0).filter(|&fd| sys::isatty(fd)) else { return };
        // If started in the background (e.g. `flesh &`), wait until we are
        // brought to the foreground instead of fighting over the terminal.
        loop {
            let fg = sys::tcgetpgrp(tty);
            if fg < 0 || fg == sys::getpgrp() {
                break;
            }
            let _ = sys::kill(-sys::getpgrp(), libc::SIGTTIN);
        }
        for s in [libc::SIGTSTP, libc::SIGTTIN, libc::SIGTTOU] {
            sys::ignore_signal(s);
        }
        let pid = sys::getpid();
        if sys::getpgrp() != pid {
            sys::setpgid(0, 0);
        }
        self.shell_pgid = sys::getpgrp();
        sys::tcsetpgrp(tty, self.shell_pgid);
        self.termios = sys::tcgetattr(tty);
        self.tty_fd = tty;
        self.opts.monitor = true;
    }

    /// Forks a member of a job. `pgid` is 0 for the first member and is
    /// filled in with its pid; later members join that group. Both parent
    /// and child set the group to avoid a race over which runs first.
    pub(crate) fn spawn(&mut self, pgid: &mut i32, foreground: bool) -> io::Result<i32> {
        let jc = self.job_control();
        let pid = sys::fork()?;
        if pid == 0 {
            if jc {
                sys::setpgid(0, *pgid);
                if foreground {
                    sys::tcsetpgrp(self.tty_fd, sys::getpgrp());
                }
                for s in [libc::SIGTSTP, libc::SIGTTIN, libc::SIGTTOU] {
                    sys::default_signal(s);
                }
            }
            return Ok(0);
        }
        if *pgid == 0 {
            *pgid = pid;
        }
        if jc {
            sys::setpgid(pid, *pgid);
        }
        Ok(pid)
    }

    fn next_job_id(&self) -> usize {
        self.jobs.iter().map(|j| j.id).max().unwrap_or(0) + 1
    }

    pub(crate) fn add_background_job(&mut self, mut job: Job) -> usize {
        job.id = self.next_job_id();
        let id = job.id;
        self.last_bg = Some(job.last_pid());
        self.jobs.push(job);
        id
    }

    /// Waits for a job in the foreground. A job stopped with Ctrl+Z goes
    /// into the job table; the result is then 128 + SIGTSTP.
    pub fn wait_foreground(&mut self, job: Job) -> i32 {
        self.wait_foreground_pipeline(job).0
    }

    /// Waits for a foreground job and returns `(last_status, all_statuses)`.
    pub fn wait_foreground_pipeline(&mut self, mut job: Job) -> (i32, Vec<i32>) {
        if !self.job_control() {
            let mut st = 0;
            let mut statuses = Vec::with_capacity(job.procs.len());
            for p in &mut job.procs {
                st = match p.status {
                    Some(s) => s,
                    None => sys::wait_pid(p.pid),
                };
                p.status = Some(st);
                statuses.push(st);
            }
            return (st, statuses);
        }
        sys::tcsetpgrp(self.tty_fd, job.pgid);
        let mut stop_sig = libc::SIGTSTP;
        let pids: Vec<i32> = job.procs.iter().filter(|p| p.status.is_none()).map(|p| p.pid).collect();
        for pid in pids {
            match sys::waitpid_raw(pid, libc::WUNTRACED) {
                Some((_, raw)) => {
                    if libc::WIFSTOPPED(raw) {
                        stop_sig = libc::WSTOPSIG(raw);
                    }
                    job.update(pid, raw);
                }
                None => {
                    if let Some(p) = job.procs.iter_mut().find(|p| p.pid == pid) {
                        p.status = Some(127);
                    }
                }
            }
        }
        sys::tcsetpgrp(self.tty_fd, self.shell_pgid);
        // Programs like editors may leave the terminal in raw mode when
        // they are stopped or crash.
        if let Some(t) = &self.termios {
            sys::tcsetattr(self.tty_fd, t);
        }
        match job.state() {
            JobState::Stopped => {
                if job.id == 0 {
                    job.id = self.next_job_id();
                }
                let line = format!("\n[{}]+  Stopped                 {}\n", job.id, job.desc);
                let _ = sys::write_all(2, line.as_bytes());
                let st = 128 + stop_sig;
                let statuses = job.procs.iter().map(|p| p.status.unwrap_or(st)).collect();
                self.jobs.push(job);
                (st, statuses)
            }
            JobState::Done(st) => {
                if st == 128 + libc::SIGINT {
                    let _ = sys::write_all(2, b"\n");
                }
                let statuses = job.procs.iter().map(|p| p.status.unwrap_or(0)).collect();
                (st, statuses)
            }
            JobState::Running => (0, Vec::new()),
        }
    }

    /// Collects status changes of background jobs without blocking.
    pub fn reap_jobs(&mut self) {
        while let Some((pid, raw)) = sys::waitpid_raw(-1, libc::WNOHANG | libc::WUNTRACED | libc::WCONTINUED) {
            for j in self.jobs.iter_mut() {
                if j.update(pid, raw) {
                    break;
                }
            }
        }
    }

    /// Reports finished jobs before the prompt and forgets them.
    pub fn notify_jobs(&mut self) {
        self.reap_jobs();
        let mut keep = Vec::new();
        for j in std::mem::take(&mut self.jobs) {
            match j.state() {
                JobState::Done(st) => {
                    let line = format!("[{}]   {:<24}{}\n", j.id, describe_state(JobState::Done(st)), j.desc);
                    let _ = sys::write_all(2, line.as_bytes());
                }
                _ => keep.push(j),
            }
        }
        self.jobs = keep;
    }

    /// Index of the job a `%spec` names. `%%`, `%+` and `%` mean the
    /// current (most recent) job, `%-` the one before it.
    pub fn find_job(&self, spec: &str) -> Result<usize, String> {
        let not_found = || Err(format!("{}: no such job", spec));
        if self.jobs.is_empty() {
            return not_found();
        }
        let body = spec.strip_prefix('%').unwrap_or(spec);
        let n = self.jobs.len();
        match body {
            "" | "%" | "+" => Ok(n - 1),
            "-" => Ok(n.saturating_sub(2)),
            _ => {
                if let Ok(id) = body.parse::<usize>() {
                    return self.jobs.iter().position(|j| j.id == id).map_or_else(not_found, Ok);
                }
                let found: Vec<usize> = if let Some(sub) = body.strip_prefix('?') {
                    (0..n).filter(|&i| self.jobs[i].desc.contains(sub)).collect()
                } else {
                    (0..n).filter(|&i| self.jobs[i].desc.starts_with(body)).collect()
                };
                match found.as_slice() {
                    [i] => Ok(*i),
                    [] => not_found(),
                    _ => Err(format!("{}: ambiguous job", spec)),
                }
            }
        }
    }

    /// Resumes a job, in the foreground (`fg`) or background (`bg`).
    pub fn continue_job(&mut self, idx: usize, foreground: bool) -> i32 {
        let mut job = self.jobs.remove(idx);
        if foreground {
            let _ = sys::write_all(1, format!("{}\n", job.desc).as_bytes());
        } else {
            let _ = sys::write_all(1, format!("[{}] {} &\n", job.id, job.desc).as_bytes());
        }
        if foreground && self.job_control() {
            sys::tcsetpgrp(self.tty_fd, job.pgid);
        }
        let target = if self.job_control() { -job.pgid } else { job.pgid };
        let _ = sys::kill(target, libc::SIGCONT);
        for p in job.procs.iter_mut() {
            p.stopped = false;
        }
        if foreground {
            self.wait_foreground(job)
        } else {
            self.last_bg = Some(job.last_pid());
            self.jobs.push(job);
            0
        }
    }

    /// `wait` for one pid; None if it is not one of our jobs.
    pub fn wait_pid_job(&mut self, pid: i32) -> Option<i32> {
        let idx = self.jobs.iter().position(|j| j.procs.iter().any(|p| p.pid == pid))?;
        let known = self.jobs[idx].procs.iter().find(|p| p.pid == pid).and_then(|p| p.status);
        let st = match known {
            Some(st) => st,
            None => {
                let st = sys::wait_pid(pid);
                if let Some(p) = self.jobs[idx].procs.iter_mut().find(|p| p.pid == pid) {
                    p.status = Some(st);
                }
                st
            }
        };
        if matches!(self.jobs[idx].state(), JobState::Done(_)) {
            self.jobs.remove(idx);
        }
        Some(st)
    }

    /// `wait %n`: waits for every process of the job.
    pub fn wait_job_index(&mut self, idx: usize) -> i32 {
        let pids: Vec<i32> = self.jobs[idx].procs.iter().map(|p| p.pid).collect();
        let mut st = 0;
        for pid in pids {
            st = self.wait_pid_job(pid).unwrap_or(127);
            if !self.jobs.iter().any(|j| j.procs.iter().any(|p| p.pid == pid)) {
                // The job was removed once its last process finished.
            }
        }
        st
    }

    /// `wait` without arguments. Stopped jobs are skipped: they would
    /// never finish on their own.
    pub fn wait_all_jobs(&mut self) {
        let pids: Vec<i32> = self
            .jobs
            .iter()
            .filter(|j| j.state() != JobState::Stopped)
            .flat_map(|j| j.procs.iter().filter(|p| p.status.is_none()).map(|p| p.pid))
            .collect();
        for pid in pids {
            self.wait_pid_job(pid);
        }
        self.jobs.retain(|j| !matches!(j.state(), JobState::Done(_)));
    }

    pub fn has_stopped_jobs(&self) -> bool {
        self.jobs.iter().any(|j| j.state() == JobState::Stopped)
    }
}
