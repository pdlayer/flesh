use flesh_syntax::ast::{RedirOp, Redirect};

use crate::{sys, Shell};

/// File descriptors replaced by redirections, to put back afterwards:
/// (fd, saved copy or None if it was closed before).
#[derive(Default)]
pub(crate) struct SavedFds(Vec<(i32, Option<i32>)>);

impl SavedFds {
    /// Keeps the redirections in place (used by `exec` without a command).
    pub(crate) fn forget(self) {
        for (_, copy) in self.0 {
            if let Some(c) = copy {
                sys::close(c);
            }
        }
    }
}

// Pipes hold at least this much on Linux; bigger here-documents are fed
// by a helper process so the shell cannot block on its own pipe.
const PIPE_SAFE: usize = 60 * 1024;

impl Shell {
    pub(crate) fn apply_redirects(&mut self, rs: &[Redirect]) -> Result<SavedFds, String> {
        let mut saved = SavedFds::default();
        for r in rs {
            if let Err(e) = self.apply_one(r, &mut saved) {
                self.restore_fds(saved);
                return Err(e);
            }
        }
        Ok(saved)
    }

    pub(crate) fn restore_fds(&mut self, saved: SavedFds) {
        for (fd, copy) in saved.0.into_iter().rev() {
            match copy {
                Some(c) => {
                    let _ = sys::dup2(c, fd);
                    sys::close(c);
                }
                None => sys::close(fd),
            }
        }
    }

    fn save(saved: &mut SavedFds, fd: i32) {
        if saved.0.iter().any(|(f, _)| *f == fd) {
            return;
        }
        let copy = if sys::fd_is_open(fd) { sys::save_fd(fd) } else { None };
        saved.0.push((fd, copy));
    }

    fn apply_one(&mut self, r: &Redirect, saved: &mut SavedFds) -> Result<(), String> {
        if matches!(r.op, RedirOp::OutputBoth | RedirOp::AppendBoth) {
            // `&>f` is `>f 2>&1`.
            let op = if r.op == RedirOp::OutputBoth { RedirOp::Output } else { RedirOp::Append };
            self.apply_one(&Redirect { fd: Some(1), op, target: r.target.clone() }, saved)?;
            let one = flesh_syntax::ast::Word { parts: vec![flesh_syntax::ast::WordPart::Literal("1".into())], ..Default::default() };
            return self.apply_one(&Redirect { fd: Some(2), op: RedirOp::DupOutput, target: one }, saved);
        }
        let fd = r.fd.unwrap_or(match r.op {
            RedirOp::Input | RedirOp::ReadWrite | RedirOp::DupInput | RedirOp::HereDoc | RedirOp::HereString => 0,
            _ => 1,
        });
        let text = self.expand_string(&r.target).map_err(|e| e.0)?;
        let src = match r.op {
            RedirOp::HereDoc => heredoc_fd(&text, &mut self.procsubst_pids)?,
            RedirOp::HereString => heredoc_fd(&format!("{}\n", text), &mut self.procsubst_pids)?,
            RedirOp::DupInput | RedirOp::DupOutput => {
                if text == "-" {
                    Self::save(saved, fd);
                    sys::close(fd);
                    return Ok(());
                }
                let n: i32 = text.parse().map_err(|_| format!("{}: bad file descriptor", text))?;
                if n == fd {
                    return Ok(());
                }
                if !sys::fd_is_open(n) {
                    return Err(format!("{}: bad file descriptor", n));
                }
                Self::save(saved, fd);
                sys::dup2(n, fd).map_err(|e| sys::strerror(&e))?;
                return Ok(());
            }
            op => {
                let flags = match op {
                    RedirOp::Input => libc::O_RDONLY,
                    RedirOp::ReadWrite => libc::O_RDWR | libc::O_CREAT,
                    RedirOp::Append => libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND,
                    RedirOp::Output if self.opts.noclobber => {
                        // Regular files are protected; devices like /dev/null are not.
                        if std::fs::metadata(crate::bytes::to_path_buf(&text)).map(|m| m.is_file()).unwrap_or(false) {
                            return Err(format!("{}: cannot overwrite existing file", text));
                        }
                        libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC
                    }
                    _ => libc::O_WRONLY | libc::O_CREAT | libc::O_TRUNC,
                };
                sys::open(&text, flags).map_err(|e| format!("{}: {}", text, sys::strerror(&e)))?
            }
        };
        Self::save(saved, fd);
        if src != fd {
            let res = sys::dup2(src, fd);
            sys::close(src);
            res.map_err(|e| sys::strerror(&e))?;
        }
        Ok(())
    }
}

fn heredoc_fd(text: &str, pids: &mut Vec<i32>) -> Result<i32, String> {
    let raw = crate::bytes::encode(text);
    let (r, w) = sys::pipe().map_err(|e| sys::strerror(&e))?;
    if raw.len() <= PIPE_SAFE {
        let _ = sys::write_all(w, &raw);
        sys::close(w);
        return Ok(r);
    }
    match sys::fork() {
        Ok(0) => {
            sys::close(r);
            let _ = sys::write_all(w, &raw);
            sys::exit(0);
        }
        Ok(pid) => {
            sys::close(w);
            pids.push(pid);
            Ok(r)
        }
        Err(e) => {
            sys::close(r);
            sys::close(w);
            Err(sys::strerror(&e))
        }
    }
}
