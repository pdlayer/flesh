# flesh

A friendly shell for Linux that still runs your existing `sh` scripts.

flesh aims to be two things at once:

- a **POSIX shell** you can put in `/bin/sh`, so system scripts keep working
  exactly as they do with dash;
- a **comfortable interactive shell** with syntax highlighting, suggestions
  from your history, completions and a configurable prompt, without plugins
  or frameworks.

> Status: **0.1 / early**. flesh runs scripts and interactive sessions
> with job control. The comfortable parts (line editor, highlighting,
> suggestions, prompt) are not there yet. See
> [What works today](#what-works-today).

## Install

You need Rust 1.80 or newer.

```sh
git clone https://github.com/pdlayer/flesh
cd flesh
cargo build --release
install -Dm755 target/release/flesh ~/.local/bin/flesh
```

Try it without changing anything on your system:

```sh
flesh
```

To make it your login shell, add it to `/etc/shells` and run
`chsh -s ~/.local/bin/flesh`. Wait until the line editor lands before doing
this; for now flesh relies on your terminal's basic line editing.

## Usage

```sh
flesh                         # interactive shell
flesh script.sh arg1 arg2     # run a script
flesh -c 'echo hello'         # run a command string
some-command | flesh -s       # read commands from standard input
flesh -e -x script.sh         # with the usual options (exit on error, trace)
flesh --posix                 # strict POSIX mode
flesh --help
```

When flesh is started under the name `sh` (for example through a symlink),
it runs in strict POSIX mode automatically.

## What works today

The POSIX shell language:

- commands, pipelines, `&&`, `||`, `;`, `&`, `!`
- `if`, `while`, `until`, `for`, `case`, `{ ... }`, `( ... )` and functions
- quoting, variables, `$1 ... $@ $* $# $? $$ $! $- $0`
- parameter expansion: `${x:-default}`, `${x:=value}`, `${x:?error}`,
  `${x:+alt}`, `${#x}`, `${x%suffix}`, `${x##prefix}` and friends
- command substitution `$(...)` and `` `...` ``, arithmetic `$((...))`
- word splitting with `IFS`, wildcards `* ? [...]`, `~` expansion
- redirections `< > >> >| <> <& >&`, here-documents `<<` and `<<-`
- options `set -e -u -x -f -C -a -n -v -m` and `set -o name`
- `trap` for signals and `EXIT`, `getopts`, aliases

Builtin commands: `:` `.` `[` `alias` `bg` `break` `cd` `command` `continue`
`echo` `eval` `exec` `exit` `export` `false` `fg` `getopts` `jobs` `kill`
`printf` `pwd` `read` `readonly` `return` `set` `shift` `test` `times` `trap`
`true` `type` `umask` `unalias` `unset` `wait`.

### Jobs

In an interactive shell:

- `Ctrl+Z` stops the running command; `fg` brings it back, `bg` lets it
  continue in the background
- `jobs` lists what is running or stopped, `%1`, `%+`, `%-` or `%name`
  refer to a job in `fg`, `bg`, `kill` and `wait`
- `command &` prints the job number and pid; flesh tells you when it
  finishes, right before the next prompt
- `Ctrl+C` stops only the command in front of you, never the shell or
  your background jobs
- if you try to leave with stopped jobs, flesh warns once; `exit` again
  really leaves

`echo` behaves like dash's: backslash escapes such as `\n` are always
interpreted and only `-n` is an option. Use `printf` when you need exact
output.

## Not yet

These are planned and missing today, so scripts that use them will not
work yet:

- the line editor, syntax highlighting, suggestions and completions
- the configurable prompt and `~/.fleshrc`
- bash features such as `[[ ]]`, arrays and `local`. They will come as
  opt-in options (`set -o bash` turns them all on)
- character sets other than UTF-8 and plain ASCII

## Configuration

Not yet. flesh will read a single `~/.fleshrc` written in the shell language
itself, so you can use conditions and functions in your settings:

```sh
set -o highlight
set -o suggest

prompt left  cwd git status
prompt right duration:min=2s

if [ -n "$SSH_CONNECTION" ]; then
    prompt left host cwd git status
fi
```

This is a preview of the plan; none of these commands exist yet.

## Reporting problems

If a script behaves differently in flesh than in dash, that is a bug. Please
open an issue with the smallest script that shows the difference and the
output of both shells.

## License

flesh is licensed under the MirOS Licence. See [LICENSE](LICENSE).
