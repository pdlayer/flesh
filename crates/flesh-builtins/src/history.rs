use std::fs::OpenOptions;
use std::io::{self, Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

use flesh_exec::Shell;

use crate::usage;

/// Creates a private (`0600`, `O_CREAT|O_EXCL`) temporary file with a
/// random name and writes `text` into it.
fn create_fc_temp(text: &str) -> io::Result<PathBuf> {
    let dir = std::env::temp_dir();
    let mut seed = [0u8; 8];
    let mut has_urandom = false;
    if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
        has_urandom = f.read_exact(&mut seed).is_ok();
    }
    let pid = std::process::id();
    for attempt in 0u32..32 {
        let mut rand_bytes = seed;
        if !has_urandom {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos() as u64)
                .unwrap_or(0);
            rand_bytes = (nanos ^ ((pid as u64) << 32) ^ (attempt as u64).wrapping_mul(0x9e3779b97f4a7c15)).to_le_bytes();
        } else if attempt > 0 {
            if let Ok(mut f) = std::fs::File::open("/dev/urandom") {
                let _ = f.read_exact(&mut rand_bytes);
            }
        }
        let hex: String = rand_bytes.iter().map(|b| format!("{:02x}", b)).collect();
        let path = dir.join(format!("flesh-fc-{}-{}", pid, hex));
        match OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path) {
            Ok(mut file) => {
                if let Err(e) = file.write_all(text.as_bytes()) {
                    let _ = std::fs::remove_file(&path);
                    return Err(e);
                }
                return Ok(path);
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(io::Error::new(io::ErrorKind::AlreadyExists, "cannot create unique temporary file"))
}

/// `history` lists earlier commands, `history N` the last N, and
/// `history -c` clears this shell's view (the shared file is kept, since
/// other open shells are still using it).
pub fn history(sh: &mut Shell, args: &[String]) -> i32 {
    let Some(h) = sh.history.as_mut() else {
        return usage(sh, "history", "no history in a non-interactive shell");
    };
    match args.get(1).map(String::as_str) {
        Some("-c") => {
            h.clear_view();
            return 0;
        }
        Some(n) if n.parse::<usize>().is_err() => {
            let msg = format!("{}: number expected", n);
            return usage(sh, "history", &msg);
        }
        _ => {}
    }
    h.sync();
    let cmds = h.commands();
    let count = args.get(1).and_then(|n| n.parse::<usize>().ok()).unwrap_or(cmds.len());
    let start = cmds.len().saturating_sub(count);
    let mut out = String::new();
    for (i, c) in cmds.iter().enumerate().skip(start) {
        // Continuation lines of multi-line commands line up under the text.
        out.push_str(&format!("{:5}  {}\n", i + 1, c.replace('\n', "\n       ")));
    }
    sh.out(&out);
    0
}


/// Finds a history entry for `fc`: a positive number counts from the
/// first command, a negative one back from the last, anything else is
/// the most recent command starting with that text.
fn fc_find(cmds: &[String], spec: &str) -> Option<usize> {
    if cmds.is_empty() {
        return None;
    }
    let last = cmds.len() - 1;
    match spec.parse::<i64>() {
        Ok(0) => Some(last),
        Ok(n) if n > 0 => Some((n as usize - 1).min(last)),
        Ok(n) => Some(cmds.len().saturating_sub(n.unsigned_abs() as usize)),
        Err(_) => cmds.iter().rposition(|c| c.starts_with(spec)),
    }
}

/// `fc -l [-nr] [first [last]]` lists commands, `fc -s [old=new] [first]`
/// runs one again, and `fc [-e editor] [-r] [first [last]]` opens commands
/// in an editor ($FCEDIT, $EDITOR, vi) and runs what the editor saved.
pub fn fc(sh: &mut Shell, args: &[String]) -> i32 {
    let (mut list, mut numbers, mut reverse, mut again) = (false, true, false, false);
    let mut editor: Option<String> = None;
    let mut i = 1;
    while let Some(a) = args.get(i) {
        if a == "--" {
            i += 1;
            break;
        }
        // `-5` is a history position, not an option.
        if !a.starts_with('-') || a.len() == 1 || a[1..].parse::<i64>().is_ok() {
            break;
        }
        let flags: Vec<char> = a[1..].chars().collect();
        for (k, c) in flags.iter().enumerate() {
            match c {
                'l' => list = true,
                'n' => numbers = false,
                'r' => reverse = true,
                's' => again = true,
                'e' => {
                    let rest: String = flags[k + 1..].iter().collect();
                    if !rest.is_empty() {
                        editor = Some(rest);
                    } else {
                        i += 1;
                        match args.get(i) {
                            Some(e) => editor = Some(e.clone()),
                            None => return usage(sh, "fc", "-e: option requires an argument"),
                        }
                    }
                    break;
                }
                _ => return usage(sh, "fc", &format!("-{}: invalid option\nfc: usage: fc [-e ename] [-lnr] [first] [last] or fc -s [pat=rep] [command]", c)),
            }
        }
        i += 1;
    }
    if editor.as_deref() == Some("-") {
        again = true;
    }
    let Some(h) = sh.history.as_mut() else {
        return usage(sh, "fc", "no history in a non-interactive shell");
    };
    h.sync();
    let cmds: Vec<String> = h.commands().to_vec();
    let rest = &args[i..];

    if again {
        let subs: Vec<(&str, &str)> = rest.iter().take_while(|a| a.contains('=')).filter_map(|a| a.split_once('=')).collect();
        let spec = rest.get(subs.len()).map(String::as_str).unwrap_or("-1");
        let Some(idx) = fc_find(&cmds, spec) else {
            sh.error("fc: no command found");
            return 1;
        };
        let mut cmd = cmds[idx].clone();
        for (old, new) in subs {
            if !old.is_empty() {
                cmd = cmd.replace(old, new);
            }
        }
        sh.out(&format!("{}\n", cmd));
        sh.history_line = Some(cmd.clone());
        return sh.run_source(&cmd);
    }

    let default_first = if list { "-16" } else { "-1" };
    let first_spec = rest.first().map(String::as_str).unwrap_or(default_first);
    let Some(first) = fc_find(&cmds, first_spec) else {
        sh.error("fc: history specification out of range");
        return 1;
    };
    let last = match rest.get(1) {
        Some(spec) => match fc_find(&cmds, spec) {
            Some(n) => n,
            None => {
                sh.error("fc: history specification out of range");
                return 1;
            }
        },
        None if list => cmds.len() - 1,
        None => first,
    };
    let mut range: Vec<usize> = if first <= last { (first..=last).collect() } else { (last..=first).rev().collect() };
    if reverse {
        range.reverse();
    }

    if list {
        let mut out = String::new();
        for n in range {
            let text = cmds[n].replace('\n', "\n\t ");
            if numbers {
                out.push_str(&format!("{}\t {}\n", n + 1, text));
            } else {
                out.push_str(&format!("\t {}\n", text));
            }
        }
        sh.out(&out);
        return 0;
    }

    let editor = editor
        .or_else(|| sh.get_var("FCEDIT").filter(|v| !v.is_empty()))
        .or_else(|| sh.get_var("EDITOR").filter(|v| !v.is_empty()))
        .unwrap_or_else(|| "vi".into());
    let text: String = range.iter().map(|&n| format!("{}\n", cmds[n])).collect();
    let path = match create_fc_temp(&text) {
        Ok(p) => p,
        Err(e) => {
            sh.error(&format!("fc: cannot create temp file: {}", e));
            return 1;
        }
    };
    let quoted = format!("'{}'", path.display().to_string().replace('\'', "'\\''"));
    let st = sh.run_source(&format!("{} {}", editor, quoted));
    let edited = std::fs::read_to_string(&path);
    let _ = std::fs::remove_file(&path);
    if st != 0 {
        return st;
    }
    match edited {
        Ok(src) if !src.trim().is_empty() => {
            sh.out(&src);
            sh.history_line = Some(src.trim_end().to_string());
            sh.run_source(&src)
        }
        Ok(_) => 0,
        Err(e) => {
            sh.error(&format!("fc: {}: {}", path.display(), e));
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn fc_temp_is_private_and_unique() {
        let p1 = create_fc_temp("echo one\n").unwrap();
        let p2 = create_fc_temp("echo two\n").unwrap();
        assert_ne!(p1, p2);
        let mode = std::fs::metadata(&p1).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(std::fs::read_to_string(&p1).unwrap(), "echo one\n");
        let _ = std::fs::remove_file(&p1);
        let _ = std::fs::remove_file(&p2);
    }
}
