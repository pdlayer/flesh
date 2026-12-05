//! Builtin commands of the flesh shell.

mod color;
pub mod complete;
mod control;
mod declare;
mod fs;
mod history;
mod io;
mod jobs;
mod misc;
mod opts;
pub mod prompt;
mod test;
mod trap;
mod vars;

use flesh_exec::Shell;

/// Installs every builtin into the shell.
pub fn register(sh: &mut Shell) {
    let special: &[(&str, flesh_exec::BuiltinFn)] = &[
        (":", control::colon),
        ("break", control::break_),
        ("continue", control::continue_),
        (".", control::dot),
        ("eval", control::eval),
        ("exec", control::exec),
        ("exit", control::exit),
        ("export", vars::export),
        ("readonly", vars::readonly),
        ("return", control::return_),
        ("set", vars::set),
        ("shift", vars::shift),
        ("times", misc::times),
        ("trap", trap::trap),
        ("unset", vars::unset),
    ];
    let regular: &[(&str, flesh_exec::BuiltinFn)] = &[
        ("true", control::true_),
        ("false", control::false_),
        ("echo", io::echo),
        ("printf", io::printf),
        ("read", io::read),
        ("cd", fs::cd),
        ("pwd", fs::pwd),
        ("umask", fs::umask),
        ("test", test::test),
        ("[", test::bracket),
        ("type", misc::type_),
        ("command", misc::command),
        ("wait", jobs::wait),
        ("jobs", jobs::jobs),
        ("fg", jobs::fg),
        ("bg", jobs::bg),
        ("kill", jobs::kill),
        ("getopts", opts::getopts),
        ("alias", opts::alias),
        ("unalias", opts::unalias),
        ("color", color::color),
        ("history", history::history),
        ("prompt", prompt::prompt),
        ("complete", complete::complete),
        ("local", declare::local),
        ("declare", declare::declare),
        ("typeset", declare::declare),
        ("source", control::dot),
        ("compgen", complete::compgen),
        ("shopt", opts::shopt),
        ("fc", history::fc),
        ("compopt", complete::compopt),
        ("mapfile", io::mapfile),
        ("readarray", io::mapfile),
    ];
    for (name, f) in special {
        sh.register_builtin(name, *f, true);
    }
    for (name, f) in regular {
        sh.register_builtin(name, *f, false);
    }
}

pub(crate) fn usage(sh: &Shell, name: &str, msg: &str) -> i32 {
    sh.error(&format!("{}: {}", name, msg));
    2
}

pub(crate) fn sys_is_executable(p: &str) -> bool {
    flesh_exec::sys::is_executable(p)
}
