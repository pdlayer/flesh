//! Builtin commands of the flesh shell.

mod control;
mod fs;
mod io;
mod misc;
mod test;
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
        ("wait", misc::wait),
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
