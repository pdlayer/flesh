# flesh

A friendly shell for Linux that still runs your existing `sh` scripts.

flesh aims to be two things at once:

- a **POSIX shell** you can put in `/bin/sh`, so system scripts keep working
  exactly as they do with dash;
- a **comfortable interactive shell** with syntax highlighting, suggestions
  from your history, completions and a configurable prompt, without plugins
  or frameworks.

> Status: **0.1 / early**. flesh runs scripts and interactive sessions
> with its own line editor, syntax highlighting, shared history with
> suggestions, a segment prompt, Tab completion and job control. See
> [What works today](#what-works-today).

## Install

You need Rust 1.80 or newer.

```sh
git clone https://github.com/pdlayer/flesh
cd flesh
cargo build --release
install -Dm755 target/release/flesh ~/.local/bin/flesh
```

flesh does not depend on glibc. On musl systems the same commands work,
or build a fully static binary from any Linux system:

```sh
rustup target add x86_64-unknown-linux-musl
cargo build --release --target x86_64-unknown-linux-musl
```

Try it without changing anything on your system:

```sh
flesh
```

To make it your login shell, add it to `/etc/shells` and run
`chsh -s ~/.local/bin/flesh`.

## Usage

```sh
flesh                         # interactive shell
flesh script.sh arg1 arg2     # run a script
flesh -c 'echo hello'         # run a command string
some-command | flesh -s       # read commands from standard input
flesh -e -x script.sh         # with the usual options (exit on error, trace)
flesh --posix                 # strict POSIX mode
flesh -l                      # login shell (also when started as "-flesh")
flesh --dump-history          # show what the history file contains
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
`color` `echo` `eval` `exec` `exit` `export` `false` `fg` `getopts`
`history` `jobs` `kill` `prompt` `complete` `compgen`
`printf` `pwd` `read` `readonly` `return` `set` `shift` `test` `times` `trap`
`true` `type` `umask` `unalias` `unset` `wait`.

### Editing the command line

flesh has its own line editor with the usual readline keys:

| Keys | What they do |
|---|---|
| `Ctrl+A` / `Home`, `Ctrl+E` / `End` | start / end of the line |
| `Ctrl+B` `Ctrl+F` / arrows | one character left / right |
| `Alt+B` `Alt+F` / `Ctrl+Left` `Ctrl+Right` | one word left / right |
| `Backspace`, `Delete`, `Ctrl+D` | delete a character (`Ctrl+D` on an empty line exits) |
| `Ctrl+W`, `Alt+Backspace`, `Alt+D` | delete a word |
| `Ctrl+K`, `Ctrl+U` | delete to the end / start of the line |
| `Ctrl+Y` | paste what was last deleted |
| `Ctrl+T` | swap two characters |
| `Up` `Down` / `Ctrl+P` `Ctrl+N` | previous / next command from history |
| `Ctrl+R` | search history |
| `Tab` | complete; press twice to list the choices |
| `Ctrl+L` | clear the screen |
| `Ctrl+C` | drop the line |
| `Alt+Enter` | new line without running |

Commands can span several lines: if you press Enter on something
unfinished (an open quote, `if` without `fi`, a here-document), flesh
starts a new line instead of running it, and the whole command stays
editable. Pasted text is inserted as is, even if it contains newlines;
it only runs when you press Enter.

### History

Every command you run is saved and shared between all your open flesh
windows: a command typed in one terminal is available in the others at
their next prompt.

- `Up` / `Down` walk through earlier commands. If you typed something
  first, only commands starting with it are shown: type `git` and press
  `Up` to go straight to your git commands.
- `Ctrl+R` searches: type part of a command, `Ctrl+R` again for older
  matches, `Enter` to run it, any arrow key to edit it, `Ctrl+G` or `Esc`
  to cancel.
- Start a command with a space to keep it out of history, for example
  when it contains a password.
- `history` lists saved commands, `history 20` the last twenty.

History lives in `~/.local/share/flesh/history` (or under
`$XDG_DATA_HOME`), readable only by you. It also records where and when
each command ran and whether it worked, which is what makes suggestions
smart. If you prefer a plain text file that other tools can read, set
`HISTFILE`, for example `HISTFILE=~/.flesh_history`; that file keeps only
the commands.

To see exactly what is stored, run `flesh --dump-history`. It prints one
line per command with its time, duration, exit status, session and
directory, and points out damaged or half-written records. Give it a path
to inspect another file: `flesh --dump-history /path/to/history`.

### Tab completion

`Tab` completes what you are typing:

- the command name: aliases, functions, builtins and programs in `PATH`
- file and directory names, with spaces and special characters escaped
  for you (or kept inside the quotes you opened)
- `$VARIABLE` and `${VARIABLE` names
- options of most programs: type `-` or `--` and press `Tab`. flesh reads
  the program's `--help` output the first time you ask (the program runs
  with no input and is stopped after a second) and shows each option with
  its description
- the file name after `>`, `<` and `>>`
- after `sudo`, `env`, `nohup`, `xargs` and similar, the next word is a
  command again

If there is one match it is inserted; if several share a beginning, that
part is inserted; press `Tab` again to see them all.

#### Your own completions

flesh understands bash's `complete` and `compgen`:

```sh
complete -d mkcd                      # directories only
complete -W 'start stop status' svc   # a fixed list
complete -c sudo-like                 # command names

# A function: it receives the command, the current word and the previous
# word, and prints the candidates.
_deploy() { compgen -W "$(ls ~/deploy)" -- "$2"; }
complete -F _deploy deploy
```

`compgen` prints candidates the same way bash does, with the same
options: `-W`, `-A action`, `-a -b -c -d -e -f -g -j -k -u -v`, `-X`,
`-P`, `-S`, `-o nospace|filenames|default|dirnames|plusdirs|nosort`.
`complete -p` lists the specifications, `complete -r name` removes one.

One difference for now: bash completion functions put their answers in
the `COMPREPLY` array, and flesh does not have arrays yet, so a `-F`
function prints its candidates instead, one per line. This also means the
big bash-completion collection does not work in flesh yet; it will once
bash features (arrays, `[[ ]]`, `local`) arrive.

### Suggestions

```sh
set -o suggest
```

As you type, flesh shows in grey how the command could continue, taken
from your history. It prefers commands you used in the same directory,
that worked, and that you use often. `Right` or `End` takes the whole
suggestion, `Alt+F` or `Ctrl+Right` one word of it; just keep typing to
ignore it.

### Highlighting

Turn on syntax highlighting with:

```sh
set -o highlight
```

Commands that exist are green, unknown ones red; keywords, strings,
variables, comments and existing paths have their own styles. Change any
of them with `color`:

```sh
color                       # show all styles
color command brightgreen,bold
color string '#e5c07b'
color path underline
color -r string             # back to the default
```

Roles: `command`, `error`, `keyword`, `operator`, `redirect`, `string`,
`variable`, `substitution`, `comment`, `path`, `argument`, `assignment`,
`suggest`.
Styles: the eight colours and their `bright` variants, `#rrggbb`, a
number from 0 to 255, `bg=colour`, `bold`, `dim`, `italic`, `underline`,
`reverse`, `none`; combine them with commas.

### Prompt

`PS1` understands the familiar escapes: `\u` user, `\h` host, `\w`
current directory (with `~`), `\W` its last part, `\$` (`#` for root),
`\t` / `\A` time, `\j` number of jobs, `\n` new line, `\e` escape for
colours. Variables work too:

```sh
PS1='\e[32m\u@\h\e[0m \w \$ '
```

In strict POSIX mode (`sh`, `--posix`) only variables are expanded.

#### Segment prompt

Instead of writing a PS1 string you can list what the prompt should show:

```sh
prompt left  cwd git:dirty char
prompt right status duration jobs
prompt transient on
```

| Segment | Shows |
|---|---|
| `cwd` | current directory, `~` for home; `cwd:depth=3` keeps the last 3 parts |
| `user`, `host` | user and short host name |
| `char` | `$`, or `#` for root; red after a failed command |
| `status` | exit status of the last command if it failed (`INT` for Ctrl+C) |
| `duration` | how long the last command took, if longer than `duration:min=2s` |
| `jobs` | number of background or stopped jobs |
| `time` | current time; `time:seconds` adds seconds |
| `git` | current branch, read directly from `.git`; `git:dirty` adds `*` for uncommitted changes, checked in the background |
| `venv` | active Python virtualenv or conda environment |

Empty segments disappear. Any segment takes `:color=STYLE` with the same
styles as `color`, and options combine with commas:
`duration:min=5s,color=brightyellow`.

The right prompt sits at the end of the first line and steps aside when
what you type needs the room. `prompt transient on` shrinks the prompt of
every finished command to `$ `, so scrollback shows commands, not
prompts; give your own text with `prompt transient '> '`, or turn it off
with `prompt transient off`.

Your own segments are the output of a shell function:

```sh
k8s() { kubectl config current-context 2>/dev/null; }
prompt segment k8s k8s --async --color cyan
prompt right k8s duration
```

`--async` runs the function in the background: the prompt appears at once
and the segment fills in when the result is ready. Without it the prompt
waits for the function.

`prompt` alone prints the current setup as commands, `prompt reset` goes
back to PS1.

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

- the bash-completion collection (needs arrays, see above)
- `fc`
- vi editing mode
- the segment prompt (`prompt left ...`) and `~/.fleshrc`
- bash features such as `[[ ]]`, arrays and `local`. They will come as
  opt-in options (`set -o bash` turns them all on)
- character sets other than UTF-8 and plain ASCII

## Configuration

Interactive flesh reads `~/.fleshrc` at startup. It is an ordinary shell
script, so conditions, functions and variables all work. The first time
you start flesh, it creates this file with every option commented out;
uncomment what you want:

```sh
set -o highlight
set -o suggest
color command green
PS1='\e[32m\u@\h\e[0m \w \$ '

if [ -n "$SSH_CONNECTION" ]; then
    PS1='\h \w \$ '
fi
```

Startup order:

1. login shells (`flesh -l`, or started as `-flesh` by `login`):
   `/etc/profile`, then `~/.profile`
2. interactive shells: the file named by `$ENV`, if set
3. interactive shells, except in strict POSIX mode: `~/.fleshrc`

Scripts and `flesh -c` never read `~/.fleshrc`, so your settings cannot
change how scripts behave.

## Reporting problems

If a script behaves differently in flesh than in dash, that is a bug. Please
open an issue with the smallest script that shows the difference and the
output of both shells.

## License

flesh is licensed under the MirOS Licence. See [LICENSE](LICENSE).
