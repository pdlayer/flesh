use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

use flesh_exec::{sys, Flow, Options, Shell};
use flesh_line::{Editor, ReadResult, Request, Theme};
use flesh_syntax::Parser;

mod complete;
mod dump;
mod prompt;
mod startup;

const HELP: &str = "\
usage: flesh [options] [script [args...]]
       flesh [options] -c command [name [args...]]

  -c command   run the command string and exit
  -s           read commands from standard input
  -i           force an interactive shell
  -o name      turn on an option (see `set -o`)
  -aefnuvxC    the usual single-letter shell options
  -l, --login  run as a login shell (read /etc/profile and ~/.profile)
  --posix      strict POSIX mode (also when started as `sh`)
  --bash       turn on all bash extensions (same as `set -o bash`)
  --dump-history [file]
               print the history log record by record
  --version    print the version
  --help       print this help
";

struct Args {
    command: Option<String>,
    script: Option<String>,
    rest: Vec<String>,
    stdin: bool,
    interactive: bool,
    login: bool,
}

fn parse_args(sh: &mut Shell, argv: &[String]) -> Result<Args, String> {
    let mut a = Args { command: None, script: None, rest: Vec::new(), stdin: false, interactive: false, login: false };
    let mut want_command = false;
    let mut i = 1;
    while i < argv.len() {
        let arg = &argv[i];
        match arg.as_str() {
            "--" => {
                i += 1;
                break;
            }
            "--posix" => sh.opts.posix = true,
            "--login" => a.login = true,
            "--bash" => {
                sh.opts.set("bash", true);
            }
            "--dump-history" => {
                std::process::exit(dump::dump_history(argv.get(i + 1).map(String::as_str)));
            }
            "--version" => {
                println!("flesh {}", env!("CARGO_PKG_VERSION"));
                std::process::exit(0);
            }
            "--help" => {
                print!("{}", HELP);
                std::process::exit(0);
            }
            _ if (arg.starts_with('-') || arg.starts_with('+')) && arg.len() > 1 => {
                let on = arg.starts_with('-');
                for c in arg[1..].chars() {
                    match c {
                        'c' => want_command = true,
                        's' => a.stdin = true,
                        'i' => a.interactive = true,
                        'l' => a.login = true,
                        'o' => {
                            i += 1;
                            let name = argv.get(i).ok_or("-o: option name expected")?;
                            if !sh.opts.set(name, on) {
                                return Err(format!("{}: unknown option", name));
                            }
                        }
                        c => match Options::name_of_flag(c) {
                            Some(name) => {
                                sh.opts.set(name, on);
                            }
                            None => return Err(format!("-{}: unknown option", c)),
                        },
                    }
                }
            }
            _ => break,
        }
        i += 1;
    }
    let mut rest = argv[i..].to_vec().into_iter();
    if want_command {
        a.command = Some(rest.next().ok_or("-c: command string expected")?);
    } else if !a.stdin {
        a.script = rest.next();
    }
    a.rest = rest.collect();
    Ok(a)
}

/// Reads one line from a descriptor without reading past it, so that a
/// command in the script can consume the input that follows (POSIX
/// requires this when the script itself comes from standard input).
/// Bytes are accumulated into `line` so an `EINTR` never discards a
/// partially read line.
fn read_line(fd: i32, line: &mut Vec<u8>) -> Result<Option<String>, ()> {
    let mut b = [0u8; 1];
    loop {
        match sys::read(fd, &mut b) {
            Ok(0) => break,
            Ok(_) => {
                line.push(b[0]);
                if b[0] == b'\n' {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => return Err(()),
            Err(_) => break,
        }
    }
    if line.is_empty() {
        return Ok(None);
    }
    let out = flesh_exec::bytes::decode(line);
    line.clear();
    Ok(Some(out))
}

/// Leaving the shell would leave stopped jobs behind, frozen forever.
/// Warn once; a second `exit` or Ctrl+D in a row really exits.
fn warn_stopped(sh: &mut Shell, warned: &mut bool) -> bool {
    if *warned || !sh.has_stopped_jobs() {
        return false;
    }
    *warned = true;
    sh.error("there are stopped jobs");
    true
}

fn run_stream(sh: &mut Shell, fd: i32, interactive: bool) {
    let mut buf = String::new();
    let mut partial = Vec::new();
    let mut warned = false;
    loop {
        if interactive && partial.is_empty() {
            sh.notify_jobs();
            let text = prompt::render(sh, if buf.is_empty() { "PS1" } else { "PS2" });
            let _ = sys::write_all(2, text.as_bytes());
        }
        let line = match read_line(fd, &mut partial) {
            Ok(l) => l,
            Err(()) => {
                // Ctrl+C at an interactive prompt (when SIGINT is not trapped)
                // throws away the line being typed; other signals run their
                // traps and resume reading without losing buffered bytes.
                if interactive && !sh.has_trap(libc::SIGINT) && sys::take_sig(libc::SIGINT) {
                    let _ = sys::write_all(2, b"\n");
                    buf.clear();
                    partial.clear();
                }
                sh.run_pending_traps();
                if sh.flow == Flow::Exit {
                    return;
                }
                continue;
            }
        };
        let Some(line) = line else {
            if interactive && buf.is_empty() && warn_stopped(sh, &mut warned) {
                continue;
            }
            if !buf.is_empty() {
                let mut p = Parser::new(&buf);
                if let Err(e) = p.parse_all() {
                    sh.lineno = p.line_of(e.pos);
                    sh.error(&format!("syntax error: {}", e.message));
                    sh.status = 2;
                }
            }
            break;
        };
        if sh.opts.verbose {
            let _ = sys::write_all(2, line.as_bytes());
        }
        buf.push_str(&line);
        let mut p = Parser::new(&buf);
        p.set_aliases(Rc::clone(&sh.aliases));
        p.set_features(sh.opts.features());
        let mut progs = Vec::new();
        let mut incomplete = false;
        loop {
            match p.next_command() {
                Ok(Some(prog)) => progs.push(prog),
                Ok(None) => break,
                Err(e) if e.incomplete => {
                    incomplete = true;
                    break;
                }
                Err(e) => {
                    sh.error(&format!("syntax error: {}", e.message));
                    sh.status = 2;
                    if !interactive {
                        sh.flow = Flow::Exit;
                        sh.exit_status = 2;
                        return;
                    }
                    progs.clear();
                    buf.clear();
                    break;
                }
            }
        }
        if incomplete {
            continue;
        }
        sh.current_line = buf.trim_end().to_string();
        if !sh.current_line.trim_start().starts_with("exit") {
            warned = false;
        }
        buf.clear();
        for prog in progs {
            if sh.opts.noexec && !interactive {
                continue;
            }
            sh.run_program(&prog);
            let flow = sh.flow;
            match flow {
                Flow::Exit if interactive && warn_stopped(sh, &mut warned) => sh.flow = Flow::Normal,
                Flow::Exit => return,
                Flow::Normal => {}
                // break/continue/return with nothing to act on: forget it.
                _ => sh.flow = Flow::Normal,
            }
        }
    }
}

/// Whether a command name can be run, for highlighting.
fn is_known_command(sh: &Shell, name: &str) -> bool {
    sh.aliases.contains_key(name)
        || sh.builtin(name).is_some()
        || sh.has_function(name)
        || if name.contains('/') { sys::is_executable(name) } else { sh.find_in_path(name).is_some() }
        || (sh.opts.autocd && {
            let expanded = if name == "~" {
                sh.get_var("HOME").unwrap_or_else(|| name.to_string())
            } else if let Some(rest) = name.strip_prefix("~/") {
                sh.get_var("HOME").map(|h| format!("{}/{}", h, rest)).unwrap_or_else(|| name.to_string())
            } else {
                name.to_string()
            };
            flesh_exec::bytes::to_path_buf(&expanded).is_dir()
        })
}

/// A syntax error shown with the line it is on and a mark under the
/// offending text, in the style of compiler diagnostics:
///
/// ```text
/// flesh: syntax error: unexpected 'fi'
///   |
/// 1 | echo a; fi
///   |         ^^
/// ```
fn pretty_syntax_error(src: &str, pos: usize, message: &str, color: bool) -> String {
    let chars: Vec<char> = src.chars().collect();
    let pos = pos.min(chars.len());
    let line_start = chars[..pos].iter().rposition(|&c| c == '\n').map_or(0, |i| i + 1);
    let line_end = chars[pos..].iter().position(|&c| c == '\n').map_or(chars.len(), |i| pos + i);
    let line_no = 1 + chars[..line_start].iter().filter(|&&c| c == '\n').count();
    let text: String = chars[line_start..line_end].iter().collect();
    let col: usize = chars[line_start..pos].iter().map(|&c| flesh_term::char_width(c)).sum();
    // Underline the whole token that caused the error.
    let len = chars[pos..line_end].iter().take_while(|c| !c.is_whitespace()).count().max(1);
    let gutter = line_no.to_string().len();
    let (red, bold, reset) = if color { ("\x1b[1;31m", "\x1b[1m", "\x1b[0m") } else { ("", "", "") };
    format!(
        "flesh: {red}syntax error{reset}: {bold}{message}{reset}\n{pad} |\n{line_no} | {text}\n{pad} | {sp}{red}{carets}{reset}\n",
        pad = " ".repeat(gutter),
        sp = " ".repeat(col),
        carets = "^".repeat(len),
    )
}

/// Parses and runs one finished command line from the editor.
fn run_line(sh: &mut Shell, line: &str, warned: &mut bool) -> bool {
    let src = format!("{}\n", line);
    let mut p = Parser::new(&src);
    p.set_aliases(Rc::clone(&sh.aliases));
        p.set_features(sh.opts.features());
    let mut progs = Vec::new();
    loop {
        match p.next_command() {
            Ok(Some(prog)) => progs.push(prog),
            Ok(None) => break,
            Err(e) => {
                let color = sys::isatty(2);
                let _ = sys::write_all(2, pretty_syntax_error(&src, e.pos, &e.message, color).as_bytes());
                sh.status = 2;
                return true;
            }
        }
    }
    sh.current_line = line.trim_end().to_string();
    if !sh.current_line.trim_start().starts_with("exit") {
        *warned = false;
    }
    for prog in progs {
        sh.run_program(&prog);
        let flow = sh.flow;
        match flow {
            Flow::Exit if warn_stopped(sh, warned) => sh.flow = Flow::Normal,
            Flow::Exit => return false,
            Flow::Normal => {}
            _ => sh.flow = Flow::Normal,
        }
    }
    true
}

/// The interactive loop on a terminal, with the line editor.
fn open_history(sh: &mut Shell) {
    use flesh_history::{Format, History};
    // HISTFILE means the user wants a plain file other tools can read.
    let (path, format) = match sh.get_var("HISTFILE").filter(|p| !p.is_empty()) {
        Some(p) => (std::path::PathBuf::from(p), Format::Text),
        None => match History::default_path() {
            Some(p) => (p, Format::Binary),
            None => return,
        },
    };
    match History::open(&path, format) {
        Ok(h) => sh.history = Some(h),
        Err(e) => sh.error(&format!("history: {}: {}", path.display(), e)),
    }
}

fn record_history(sh: &mut Shell, line: &str, cwd: String, started: std::time::Instant) {
    // `fc` asks for the command it ran to be saved instead of itself.
    let replaced = sh.history_line.take();
    let line = replaced.as_deref().unwrap_or(line);
    // A leading space keeps a command out of history, as in other shells:
    // handy for commands with passwords or tokens in them.
    if line.starts_with(' ') || line.trim().is_empty() {
        return;
    }
    let entry = flesh_history::Entry {
        command: line.trim_end().to_string(),
        time: std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0),
        duration_ms: started.elapsed().as_millis().min(u32::MAX as u128) as u32,
        status: sh.status,
        session: sh.shell_pid as u32,
        cwd,
    };
    if let Some(h) = sh.history.as_mut() {
        if let Err(e) = h.add(entry) {
            let msg = format!("history: {}", e);
            sh.error(&msg);
        }
    }
}

/// Starts the background parts of the segment prompt (custom `--async`
/// segments, git dirty state) and computes the synchronous custom ones.
fn prepare_segments(sh: &mut Shell, cache: &mut HashMap<String, String>, wake: i32) {
    let segs: Vec<flesh_exec::Segment> = sh.prompt.left.iter().chain(sh.prompt.right.iter()).cloned().collect();
    for seg in segs {
        if seg.name == "git" && seg.option("dirty").is_some() {
            sh.spawn_capture(prompt::GIT_DIRTY, "git:dirty", wake);
            continue;
        }
        let Some(custom) = sh.prompt.custom.get(&seg.name).cloned() else { continue };
        if custom.is_async {
            sh.spawn_capture(&custom.function, &seg.name, wake);
        } else {
            let out = sh.capture(&custom.function);
            cache.insert(seg.name.clone(), out);
        }
    }
}

/// Reads finished background results: `key US value RS` messages.
fn collect_async(fd: i32, cache: &mut HashMap<String, String>, pending: &mut Vec<u8>) -> bool {
    let mut buf = [0u8; 4096];
    let mut changed = false;
    while let Ok(n) = sys::read(fd, &mut buf) {
        if n == 0 {
            break;
        }
        pending.extend_from_slice(&buf[..n]);
    }
    while let Some(end) = pending.iter().position(|&b| b == 0x1e) {
        let msg: Vec<u8> = pending.drain(..=end).collect();
        let text = String::from_utf8_lossy(&msg[..msg.len() - 1]).into_owned();
        if let Some((k, v)) = text.split_once('\x1f') {
            let v = v.trim_end_matches('\n').to_string();
            if cache.get(k) != Some(&v) {
                cache.insert(k.to_string(), v);
                changed = true;
            }
        }
    }
    changed
}

fn run_editor(sh: &mut Shell) {
    let mut editor = Editor::new(0, 2);
    let mut warned = false;
    open_history(sh);
    // One pipe for every background prompt helper; its read end wakes the
    // editor so it can redraw the prompt with the new results.
    let (wake_r, wake_w) = sys::pipe().unwrap_or((-1, -1));
    if wake_r >= 0 {
        unsafe { libc::fcntl(wake_r, libc::F_SETFL, libc::O_NONBLOCK) };
    }
    let mut seg_cache: HashMap<String, String> = HashMap::new();
    let mut pending: Vec<u8> = Vec::new();
    let mut last_ms: u64 = 0;
    loop {
        if let Some(h) = sh.history.as_mut() {
            h.sync();
        }
        sh.notify_jobs();
        sh.run_pending_traps();
        if sh.flow == Flow::Exit {
            return;
        }
        load_pending_completions(sh);
        let segmented = !sh.opts.posix && !(sh.prompt.left.is_empty() && sh.prompt.right.is_empty());
        if segmented && wake_w >= 0 {
            prepare_segments(sh, &mut seg_cache, wake_w);
        }
        let ctx = prompt::Ctx { duration_ms: last_ms };
        let ps1 = if segmented && !sh.prompt.left.is_empty() {
            prompt::render_segments(sh, &sh.prompt.left, &seg_cache, &ctx, true)
        } else {
            prompt::render(sh, "PS1")
        };
        let rps = if segmented { prompt::render_segments(sh, &sh.prompt.right, &seg_cache, &ctx, false) } else { String::new() };
        let transient = match sh.prompt.transient.clone() {
            Some(t) if !sh.opts.posix => Some(prompt::render_text(sh, &t)),
            _ => None,
        };
        let ps2 = prompt::render(sh, "PS2");
        let cache_cell = RefCell::new(std::mem::take(&mut seg_cache));
        let pending_cell = RefCell::new(std::mem::take(&mut pending));
        let theme = Theme::new(&sh.colors);
        let result = {
            let shr: &Shell = sh;
            // PATH lookups are cached for the duration of one line, since
            // highlighting runs on every keystroke.
            let cache: RefCell<HashMap<String, bool>> = RefCell::new(HashMap::new());
            let known = |name: &str| -> bool {
                if let Some(&k) = cache.borrow().get(name) {
                    return k;
                }
                let k = is_known_command(shr, name);
                cache.borrow_mut().insert(name.to_string(), k);
                k
            };
            let features = shr.opts.features();
            let highlight = |text: &str| flesh_line::highlight_with(text, &known, features);
            let complete = |text: &str| {
                let src = format!("{}\n", text);
                let mut p = Parser::new(&src);
                p.set_aliases(Rc::clone(&shr.aliases));
                p.set_features(shr.opts.features());
                !matches!(p.parse_all(), Err(e) if e.incomplete)
            };
            let cwd = shr.get_var("PWD").unwrap_or_default();
            let suggest = |text: &str| shr.history.as_ref().and_then(|h| h.suggest(text, &cwd));
            let complete_fn = |text: &str, cursor: usize| complete::complete(shr, text, cursor);
            let refresh = || -> Option<(String, String)> {
                let mut cache = cache_cell.borrow_mut();
                if !collect_async(wake_r, &mut cache, &mut pending_cell.borrow_mut()) {
                    return None;
                }
                let left = if shr.prompt.left.is_empty() { ps1.clone() } else { prompt::render_segments(shr, &shr.prompt.left, &cache, &ctx, true) };
                let right = prompt::render_segments(shr, &shr.prompt.right, &cache, &ctx, false);
                Some((left, right))
            };
            let req = Request {
                prompt: &ps1,
                continuation: &ps2,
                is_complete: &complete,
                highlight: if shr.opts.highlight { Some(&highlight) } else { None },
                theme: &theme,
                history: shr.history.as_ref().map(|h| h.commands()).unwrap_or(&[]),
                suggest: if shr.opts.suggest { Some(&suggest) } else { None },
                right_prompt: &rps,
                transient: transient.as_deref(),
                wake_fd: if segmented { wake_r } else { -1 },
                refresh: Some(&refresh),
                complete: Some(&complete_fn),
                vi: shr.opts.vi,
            };
            editor.read(&req)
        };
        seg_cache = cache_cell.into_inner();
        pending = pending_cell.into_inner();
        match result {
            Ok(ReadResult::Line(line)) => {
                let cwd = sh.get_var("PWD").unwrap_or_default();
                let started = std::time::Instant::now();
                let go_on = run_line(sh, &line, &mut warned);
                last_ms = started.elapsed().as_millis() as u64;
                record_history(sh, &line, cwd, started);
                if !go_on {
                    return;
                }
            }
            Ok(ReadResult::Interrupted) => sh.status = 130,
            Ok(ReadResult::Eof) => {
                if warn_stopped(sh, &mut warned) {
                    continue;
                }
                return;
            }
            Err(_) => {
                // The terminal refused raw mode: fall back to plain lines.
                run_stream(sh, 0, true);
                return;
            }
        }
    }
}

fn main() {
    let argv: Vec<String> = std::env::args_os().map(|a| flesh_exec::bytes::decode_os(&a)).collect();
    let mut sh = Shell::new();
    let invoked = argv.first().cloned().unwrap_or_else(|| "flesh".into());
    let base = invoked.rsplit('/').next().unwrap_or(&invoked).trim_start_matches('-');
    sh.opts.posix = base == "sh";
    sh.arg0 = invoked.clone();
    sh.init_env();
    flesh_builtins::register(&mut sh);

    let args = match parse_args(&mut sh, &argv) {
        Ok(a) => a,
        Err(e) => {
            sh.error(&e);
            std::process::exit(2);
        }
    };

    let login = args.login || invoked.starts_with('-');

    if let Some(cmd) = args.command {
        let mut rest = args.rest.into_iter();
        if let Some(name) = rest.next() {
            sh.arg0 = name;
        }
        sh.positional = rest.collect();
        sh.opts.interactive = args.interactive;
        sh.report_lines = !args.interactive;
        startup::run(&mut sh, login);
        sh.run_source(&cmd);
    } else if let Some(script) = args.script {
        let src = match std::fs::read(flesh_exec::bytes::to_path_buf(&script)) {
            Ok(b) => flesh_exec::bytes::decode(&b),
            Err(e) => {
                sh.error(&format!("{}: {}", script, e.raw_os_error().map(|_| sys::strerror(&e)).unwrap_or_else(|| e.to_string())));
                std::process::exit(127);
            }
        };
        sh.arg0 = script;
        sh.positional = args.rest;
        sh.report_lines = true;
        startup::run(&mut sh, login);
        sh.run_source(&src);
    } else {
        sh.positional = args.rest;
        let interactive = args.interactive || (sys::isatty(0) && sys::isatty(2));
        sh.opts.interactive = interactive;
        if interactive {
            // The shell itself survives Ctrl+C and `kill`; the commands it
            // runs get the default behaviour back when they start.
            sys::catch_signal(libc::SIGINT);
            sys::ignore_signal(libc::SIGQUIT);
            sys::ignore_signal(libc::SIGTERM);
            sh.init_job_control();
            sys::catch_signal(libc::SIGWINCH);
        }
        startup::run(&mut sh, login);
        if interactive && sys::isatty(0) && sys::isatty(2) {
            run_editor(&mut sh);
        } else {
            run_stream(&mut sh, 0, interactive);
        }
    }
    sh.run_exit_trap();
    std::process::exit(sh.final_status());
}

#[cfg(test)]
mod tests {
    #[test]
    fn syntax_error_points_at_the_token() {
        let out = super::pretty_syntax_error("echo a\nfoo; fi bar\n", 12, "unexpected 'fi'", false);
        assert_eq!(out, "flesh: syntax error: unexpected 'fi'\n  |\n2 | foo; fi bar\n  |      ^^\n");
    }
}

/// Completions a Tab loaded on demand in a detached helper (a `complete -D`
/// function returning 124) are loaded here, in the shell itself, so the
/// next Tab finds them ready.
fn load_pending_completions(sh: &mut Shell) {
    let names: Vec<String> = sh.pending_comp_loads.borrow_mut().drain(..).collect();
    if names.is_empty() {
        return;
    }
    let Some(loader) = sh.completions.get("_default").and_then(|s| s.function.clone()) else { return };
    let status = sh.status;
    for name in names {
        if sh.completions.contains_key(&name) {
            continue;
        }
        let q = format!("'{}'", name.replace('\'', "'\\''"));
        sh.run_source(&format!("{{ {} {} '' {}; }} </dev/null >/dev/null 2>&1", loader, q, q));
        if sh.flow != Flow::Normal && sh.flow != Flow::Exit {
            sh.flow = Flow::Normal;
        }
    }
    sh.status = status;
}
