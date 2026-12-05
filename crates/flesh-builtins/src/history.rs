use flesh_exec::Shell;

use crate::usage;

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
