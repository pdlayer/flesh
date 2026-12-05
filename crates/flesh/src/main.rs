use flesh_exec::{sys, Flow, Options, Shell};
use flesh_syntax::Parser;

const HELP: &str = "\
usage: flesh [options] [script [args...]]
       flesh [options] -c command [name [args...]]

  -c command   run the command string and exit
  -s           read commands from standard input
  -i           force an interactive shell
  -o name      turn on an option (see `set -o`)
  -aefnuvxC    the usual single-letter shell options
  --posix      strict POSIX mode (also when started as `sh`)
  --version    print the version
  --help       print this help
";

struct Args {
    command: Option<String>,
    script: Option<String>,
    rest: Vec<String>,
    stdin: bool,
    interactive: bool,
}

fn parse_args(sh: &mut Shell, argv: &[String]) -> Result<Args, String> {
    let mut a = Args { command: None, script: None, rest: Vec::new(), stdin: false, interactive: false };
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
fn read_line(fd: i32) -> Result<Option<String>, ()> {
    let mut line = Vec::new();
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
    Ok(Some(String::from_utf8_lossy(&line).into_owned()))
}

fn prompt(sh: &mut Shell, var: &str) {
    let raw = sh.get_var(var).unwrap_or_default();
    // PS1 goes through parameter expansion, so `PS1='$PWD $ '` works.
    let text = sh.expand_prompt(&raw);
    let _ = sys::write_all(2, text.as_bytes());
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
    let mut warned = false;
    loop {
        if interactive {
            sh.notify_jobs();
            prompt(sh, if buf.is_empty() { "PS1" } else { "PS2" });
        }
        let line = match read_line(fd) {
            Ok(l) => l,
            Err(()) => {
                // A signal interrupted the read: Ctrl+C at the prompt throws
                // away the line being typed; other signals may have traps.
                if interactive {
                    let _ = sys::write_all(2, b"\n");
                    buf.clear();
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
                    sh.error(&format!("line {}: syntax error: {}", p.line_of(e.pos), e.message));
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
        p.set_aliases(std::rc::Rc::clone(&sh.aliases));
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

fn main() {
    let argv: Vec<String> = std::env::args_os().map(|a| a.to_string_lossy().into_owned()).collect();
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

    if let Some(cmd) = args.command {
        let mut rest = args.rest.into_iter();
        if let Some(name) = rest.next() {
            sh.arg0 = name;
        }
        sh.positional = rest.collect();
        sh.opts.interactive = args.interactive;
        sh.run_source(&cmd);
    } else if let Some(script) = args.script {
        let src = match std::fs::read(&script) {
            Ok(b) => String::from_utf8_lossy(&b).into_owned(),
            Err(e) => {
                sh.error(&format!("{}: {}", script, e.raw_os_error().map(|_| sys::strerror(&e)).unwrap_or_else(|| e.to_string())));
                std::process::exit(127);
            }
        };
        sh.arg0 = script;
        sh.positional = args.rest;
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
        }
        run_stream(&mut sh, 0, interactive);
    }
    sh.run_exit_trap();
    std::process::exit(sh.final_status());
}
