# flesh

A friendly shell for Linux that still runs your existing `sh` scripts.

flesh aims to be two things at once:

- a **POSIX shell** you can put in `/bin/sh`, so system scripts keep working
  exactly as they do with dash;
- a **comfortable interactive shell** with syntax highlighting, suggestions
  from your history, completions and a configurable prompt, without plugins
  or frameworks.

> Status: **2.0**. flesh is written in Zig 0.17.1 and runs scripts and
> interactive sessions with its own line editor, syntax highlighting,
> shared history with suggestions, a segment prompt, Tab completion and
> job control. See [What works today](#what-works-today).

## Install

You need Zig 0.17.1 or newer.

```sh
git clone https://github.com/pdlayer/flesh
cd flesh
zig build -Doptimize=ReleaseSafe
install -Dm755 zig-out/bin/flesh ~/.local/bin/flesh
```

`zig build install --prefix /usr/local` installs the binary and the
`flesh(1)`/`flesh(5)` man pages together.
```

flesh does not depend on glibc: the release binaries are fully static
musl builds. Build one for any supported Linux architecture from any
Linux system:

```sh
zig build -Doptimize=ReleaseSmall -Dtarget=x86_64-linux-musl
zig build -Doptimize=ReleaseSmall -Dtarget=aarch64-linux-musl
zig build -Doptimize=ReleaseSmall -Dtarget=riscv64-linux-musl
```

Run the unit and differential tests (the latter compare output with the
system `dash` and `bash`):

```sh
zig build test
zig build diff-test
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
flesh --bash script.sh        # run a script that uses bash features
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
`color` `dirs` `disown` `echo` `eval` `exec` `exit` `export` `false` `fg`
`getopts` `fc` `help` `history` `jobs` `kill` `popd` `prompt` `pushd`
`complete` `compgen` `compopt` `shopt` `suspend`, and with bash
features on `local` `declare` `typeset` `source` `mapfile` `readarray`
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
| `Ctrl+W`, `Ctrl+Backspace`, `Alt+Backspace`, `Alt+D` | delete a word |
| `Ctrl+K`, `Ctrl+U` | delete to the end / start of the line |
| `Ctrl+Y` | paste what was last deleted |
| `Ctrl+T` | swap two characters |
| `Up` `Down` / `Ctrl+P` `Ctrl+N` | previous / next command from history |
| `Ctrl+R` | search history |
| `Tab` | complete; opens an interactive menu when several choices match |
| `Ctrl+L` | clear the screen |
| `Ctrl+C` | drop the line |
| `Alt+Enter` | new line without running |

#### vi mode

```sh
set -o vi       # and `set -o emacs` to go back
```

You start each line in insert mode (bar cursor); `Esc` switches to
normal mode (block cursor). Normal mode has the usual vi keys:

- moving: `h` `l` `0` `^` `$` `w` `b` `e` `W` `B` `E`
- inserting: `i` `a` `I` `A`
- changing: `x` `X` `D` `C` `s` `S` `r` `~`, and the operators `d`, `c`,
  `y` with any motion (`dw`, `c$`, `yb`...) or doubled for the whole line
  (`dd`, `cc`, `yy`)
- pasting: `p` `P`; undo: `u`
- counts: `3x`, `2dw`, `d2w`
- `k` / `j` walk through history, `Enter` runs the line

In insert mode the emacs keys above keep working. If you type `Esc` and
the next key very quickly, your terminal sends them as one Alt key; flesh
treats that as `Esc` followed by the key, so nothing is lost.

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
- `Ctrl+R` opens an interactive fuzzy history search below the line:
  type any substring or fuzzy sequence to filter unique commands, move
  through matches with `Up` / `Down` / `Ctrl+R`, press `Enter` to run
  the highlighted command, `Tab` or an arrow key to insert it for
  editing, or `Esc` / `Ctrl+G` to cancel.
- `!!` runs the previous command again. `!n` and `!-n` pick a command by
  number, `!prefix` the last command starting with `prefix`, and
  `!?text?` the last one containing `text`. `!$`, `!^` and `!*` reuse the
  last, first or all words of the previous command, so `sudo !!` or
  `git add !$` work as in bash. History expansion is off in scripts and
  in `--posix`; a `!` inside single quotes or escaped as `\!` is literal.
- Start a command with a space to keep it out of history, for example
  when it contains a password.
- `history` lists saved commands, `history 20` the last twenty.
- `fc` works as in bash and POSIX: `fc -l` lists the last sixteen
  commands (`fc -l -5`, `fc -l 10 20`, `fc -l git`; `-n` without
  numbers, `-r` newest first), `fc -s` runs the previous command again,
  `fc -s old=new git` the last `git` command with `old` replaced, and
  plain `fc` opens the previous command (or a range) in `$FCEDIT`,
  `$EDITOR` or `vi` and runs what you save. What `fc` ran goes into
  history in place of the `fc` line itself.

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
- file and directory names, with spaces and special characters escaped;
  matching ignores case (`rea` completes `README`, `.FLES` completes `.fleshrc`)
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
part is inserted; otherwise an interactive menu opens below the line
where you can pick a match with `Tab`, `Shift+Tab` or the arrow keys,
confirm with `Enter`, or cancel with `Esc`.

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

A `-F` function can answer two ways: print its candidates one per line
(works in every mode), or, with `set -o arrays` (or `bash`), fill the
`COMPREPLY` array exactly as bash completion functions do.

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
| `git` | current branch, read directly from `.git`; `git:dirty` adds `*` for uncommitted changes, checked in the background; `git:status` adds counts: `!` conflicted, `+` staged, `~` modified, `?` untracked, `↑`/`↓` ahead/behind |
| `venv` | active Python virtualenv or conda environment |
| `python` | Python version in a virtualenv (read from `pyvenv.cfg`) or in a `pyproject.toml`/`setup.py`/`Pipfile` directory |
| `node` | Node.js version in a directory with `package.json` |
| `rust` | Rust version in a directory with `Cargo.toml` |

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

The function is called with `key=value` arguments: `status=N` and
`duration_ms=N` for the last command, then the segment's own options
(`prompt right k8s:ns=prod` passes `ns=prod`). If the function exits
non-zero the segment is hidden, whatever it printed. Its output may
contain ANSI colours of its own. `--ttl 5s` asks flesh not to rerun an
async segment more often than that, and `--timeout 2s` kills a run that
takes longer (the default timeout is 3s, `0` disables it).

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

## bash features

flesh speaks POSIX by default, so `/bin/sh` scripts behave exactly as with
dash. The bash features people use every day are there too, but you turn
them on, each with its own option or all at once:

```sh
set -o bash          # everything below
set -o arrays        # just one of them
```

In a script, start it with `#!/usr/bin/flesh --bash`, or put `set -o bash`
on its first line. In `~/.fleshrc`, `set -o bash` makes them available in
your interactive shell.

| Option | Gives you |
|---|---|
| `dbracket` | `[[ ... ]]` with `&&`, `\|\|`, `!`, `( )`, patterns with `==`/`!=`, regular expressions with `=~` (groups land in `BASH_REMATCH`), `<`/`>` on strings |
| `arrays` | `a=(x y z)`, `a[i]=v`, `${a[i]}`, `${a[-1]}`, `"${a[@]}"`, `${#a[@]}`, `${!a[@]}`, `a+=(v)`, `x+=more`, `unset 'a[i]'`, `declare -a` |
| `assoc` | `declare -A m`, `m[key]=v`, `declare -A m=([k]=v ...)`, `${m[$k]}`, `${!m[@]}` |
| `local` | `local` inside functions, `declare`/`typeset` |
| `source` | `source file` as another name for `. file` |
| `brace` | `{a,b,c}`, `{1..10}`, `{01..10}`, `{a..z}`, `{10..1..2}` |
| `herestring` | `cmd <<< "text"` |
| `subst` | `${v:offset:length}`, `${v/pat/rep}`, `${v//pat/rep}`, `${v/#pat/rep}`, `${v/%pat/rep}`, `${v^}`, `${v^^}`, `${v,}`, `${v,,}`, `${v@Q}`/`@U`/`@u`/`@L`, `${!name}`, `${@:2}` |
| `procsubst` | `<(cmd)` and `>(cmd)` |
| `arithfor` | `for ((i = 0; i < n; i++))` and `(( expression ))` |
| `ampredir` | `cmd &> file`, `cmd &>> file` and `cmd1 \|& cmd2` (stdout and stderr together); without it POSIX reads `cmd &>file` as `cmd &` then `>file` |

### shopt

`shopt` sets the bash options that change how patterns work. It is
always available, independent of `set -o bash`:

```sh
shopt -s extglob nullglob    # turn on
shopt -u nullglob            # turn off
shopt -q extglob             # test: status 0 when on
shopt -p                     # print the settings as shopt commands
```

| Option | Effect |
|---|---|
| `extglob` | `?(a\|b)` zero or one, `*(..)` any number, `+(..)` one or more, `@(..)` exactly one, `!(..)` anything else; in wildcards, `case`, `[[ == ]]` and `${v#pat}`-style expansions |
| `nullglob` | a wildcard that matches nothing disappears instead of staying as written |
| `failglob` | a wildcard that matches nothing is an error and the command line is not run |
| `dotglob` | wildcards also match names starting with a dot |
| `nocaseglob` | wildcards ignore case |
| `nocasematch` | `case` and `[[ == ]]` ignore case |
| `globstar` | `**` matches files and directories at any depth: `**/*.rs`, `src/**` |
| `autocd` | typing a directory name alone changes into it (`cd -- dir`); also available as `set -o autocd` |

Other bash option names (`checkwinsize`, `histappend`, `progcomp` and
the like) are accepted and remembered so bash startup files and
completion scripts run, but they change nothing. `shopt -o` works on
`set -o` options.

### Other bash compatibility

These work in every mode, since they cannot change what a valid POSIX
script does:

- `select name in words; do ...; done`
- `time pipeline` and `time -p pipeline`, with `TIMEFORMAT`
- `$RANDOM`, `$SRANDOM`, `$SECONDS`, `$EPOCHSECONDS`, `$EPOCHREALTIME`
- `printf %q` and `printf '%(FORMAT)T'` (the argument is epoch seconds;
  `TZ` is honoured, like in bash)
- `wait -n`, `disown`, `suspend`
- `pushd`, `popd` and `dirs`
- `exec {fd}>file` (and `{fd}>&-`), with the descriptor number in `$fd`
- `help [builtin...]`
- `set -o posix`, `set -o history`, `set -o notify`
- `HISTCONTROL`, `HISTIGNORE` and `HISTSIZE` for interactive history
- `--norc` and `--rcfile FILE` at the command line
- a bad `${...}` is an expansion error, not a parse error: foreign-shell
  syntax in a dead branch or an uncalled function does not stop a script,
  just as in dash and bash
- `case` arms may end in `;&` (also run the next arm) or `;;&` (go on
  testing the following patterns)
- `[[ == ]]` understands extended patterns such as `@(a|b)` even without
  `shopt -s extglob`, as in bash
- `local x=$v`, `declare`, `export` and `readonly` do not split or glob
  the assigned value
- `printf -v name`, `read -a -d -n -N -p -s -t -u`, `mapfile`/`readarray`,
  `type -t -p -P -a -f`, `declare -F`, `eval -- text`
- `.` sets `BASH_SOURCE` to the file being read (with arrays on)
- `declare -i` (assignments are arithmetic, `n+=5` adds), `declare -l`
  and `-u` (values are lower- or upper-cased), also with `local`, and
  shown by `declare -p`
- `declare -n ref=name` (also `local -n`): reads, writes and `unset` of
  `ref` act on `name`, `unset -n ref` removes the reference itself
- `[[ =~ ]]` picks the leftmost-longest match, as POSIX and bash do
- a variable used in arithmetic that holds something other than a number
  or one valid expression is an error, as in bash, not 0
- realtime signals by bash's names: `kill -l RTMIN+3`, `kill -s RTMAX-2`,
  `trap ... RTMIN+1`, also listed by `kill -l`, `trap -l` and
  `compgen -A signal`
- `$'...'` quoting with C escapes (`\n`, `\t`, `\e`, `\x41`, `\101`,
  `\u00e9`, `\cA`), part of POSIX since 2024
- `unset` of a variable that is local to a calling function removes that
  local, so the caller's value shows again, as in bash (the "upvars"
  trick bash-completion uses to return values)
- in a `[[ =~ ]]` regex written in place, a backslash-escaped character
  inside `[...]` is a plain member (`[\]\[a-z]`), as in bash
- `compgen -W` and `complete -W` expand the word list (quotes, `$var`,
  `"${a[@]}"`, `$(...)`) before splitting it
- `set -o pipefail` (and `PIPESTATUS` when arrays are on)
- `function name { ... }` and `function name() { ... }`
- `trap ... ERR` and `set -E` (`set -o errtrace`)

Arithmetic understands `++`, `--`, `**`, `,`, `base#number` and array
elements in every mode, since none of them changes a valid POSIX
expression.

With `arrays` on, completion functions written for bash work as in bash:
they get `COMP_WORDS` and `COMP_CWORD` and answer in `COMPREPLY`, can
change their options with `compopt -o nospace` and the like, and a
`complete -D` function may load a completion on demand and return 124,
after which the new completion is used (this is how bash-completion loads
its per-command scripts).

When bash features are on (`set -o bash` in `~/.fleshrc`), an interactive
flesh loads the bash-completion collection if it is installed
(`/usr/share/bash-completion/bash_completion` and the usual other places,
or the file named by `$BASH_COMPLETION_PATH`). Put `set +o bashcomp` in
`~/.fleshrc` to skip it.

Known differences from bash: arrays are not exported to programs (bash
does not either), and `declare -f` prints a function as it was written
rather than reformatted.

Arbitrary non-UTF-8 byte sequences (such as Latin-1 or CP1251 data,
filenames, arguments and environment variables) are preserved losslessly
across variables, `read`, `mapfile`, `printf`, command substitutions,
redirections and globbing. Under `LC_ALL=C` / `LC_CTYPE=C`, `${#v}`,
`${v:off:len}` and `read -n` operate on bytes rather than UTF-8
characters.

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

## Errors

A mistake typed at the prompt is shown with the line and a mark under
the problem:

```text
flesh: syntax error: unexpected 'fi'
  |
1 | echo hi; fi
  |          ^^
```

Errors in scripts and `flesh -c` name the line they come from, for
example `flesh: line 12: foo: not found`, and `$LINENO` holds the line
of the running command.

## Reporting problems

If a script behaves differently in flesh than in dash, that is a bug. Please
open an issue with the smallest script that shows the difference and the
output of both shells.

## License

flesh is licensed under the MirOS Licence. See [LICENSE](LICENSE).
