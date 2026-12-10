# POSIX edge cases verified against dash.

# 1. Single quotes inside double-quoted ${...}
unset x
echo "${x:-don't}"
echo "${x:-'quoted'}"

# 2. Nested subshell inside $( ( ... ) )
echo $( (echo a); (echo b) )

# 3. Single ! in pipelines
! true; echo "not=$?"
! false; echo "notf=$?"

# 4. Double-quoted backticks unescaping \"
echo "`echo \"hi\"`"

# 5. Sequential scalar assignments
a=1 b=$a
echo "seq=$a,$b"

# 6. Command substitution does not clobber $? mid-word-expansion
false
echo "cmdsub=$? $(true) $?"
x=$(false)
echo "assign_cmdsub=$?"

# 7. $* joins with first char of IFS
IFS=:
set -- a b c
x=$*
echo "star=$x"
IFS=""
x=$*
echo "star_empty=$x"
IFS=' 	
'

# 8. Tilde expansion after : in assignments and in patterns
HOME=/tmp/flesh_home_test
p=/bin:~/bin:~/sbin
echo "tilde_assign=$p"
case "$HOME" in ~) echo tilde_case=yes;; *) echo tilde_case=no;; esac
s="$HOME/sub"
echo "tilde_trim=${s#~}"

# 9. Unset variable with export/readonly stays unset
unset UEXP
export UEXP
echo "uexp=${UEXP-unset}"
env | grep -c '^UEXP=' || true

# 10. eval preserves $? before running, returns 0 on empty/comment
false
eval 'echo "eval_st=$?"'
false
eval '# just a comment'
echo "eval_empty=$?"

# 11. set - preserves positional parameters
set -- p1 p2
set -
echo "set_dash=$#:$*"

# 12. trap single-arg reset; a real subshell resets traps (POSIX 2.12).
# A command substitution containing only `trap` is explicitly exempt from that
# rule ("the traps need not be altered"), and dash changed which side of the
# exemption it implements between 0.5.12 and 0.5.13, so use an explicit
# subshell to test the mandated behaviour.
trap 'echo bye' HUP
sub_traps=$( (trap) )
echo "sub_has_hup=$(printf '%s' "$sub_traps" | grep -c HUP)"
trap HUP
echo "after_reset=$(trap | grep -c HUP)"

# 13. read trailing non-whitespace IFS delimiter
IFS=: read r1 <<'EOF'
alpha:
EOF
echo "read_trail=[$r1]"
IFS=: read r2 <<'EOF'
alpha:beta:
EOF
echo "read_keep=[$r2]"
IFS=' 	
'

# 14. printf edge cases
printf 'zero=[%.0d]\n' 0
printf 'negprec=[%.*s]\n' -1 hello
printf -- '-dash\n'

# 15. type resolves builtins and rejects names that are not commands.
# Pathnames that exist but are not executable are covered by a unit test
# instead: dash 0.5.12 accepted them and 0.5.13 fixed that, so the result is
# not stable across the dash versions found on CI runners.
type cd >/dev/null 2>&1 && echo "type_builtin=ok" || echo "type_builtin=BAD"
type nosuch_flesh_cmd_xyz >/dev/null 2>&1 && echo "type_missing=BAD" || echo "type_missing=ok"

# 16. FOO=bar command env exports FOO
unset TMPFOO
TMPFOO=ok command env | grep '^TMPFOO='
echo "after_tmpfoo=${TMPFOO-unset}"

# 17. getopts with OPTERR=0 and shrinking params (no panic)
OPTERR=0
OPTIND=1
getopts "ab" o -ab
echo "go1=$o"
getopts "ab" o -x
echo "go2=$o"
getopts "ab" o
echo "go3=$o"

# 18. Arithmetic: short-circuit and ternary
echo "arith_sc=$(( 0 && 1 / 0 ))"
bad="a b"
echo "arith_sc2=$(( 0 && bad ))"
echo "arith_tern=$(( 1 ? 3 : 4 ))"

# 19. set -e on compound/empty redirect failure
(set -e; { echo hi; } < /nonexistent_flesh_file_xyz 2>/dev/null; echo "should_not_print") && echo "errexit_cc=BAD" || echo "errexit_cc=ok"
(set -e; < /nonexistent_flesh_file_xyz 2>/dev/null; echo "should_not_print") && echo "errexit_empty=BAD" || echo "errexit_empty=ok"

# 21. Heredoc delimiter with ${...}
cat <<${EOF}
heredoc_ok
${EOF}

# 22. `time` is a keyword; its output goes to stderr, so only the status is
# compared by the differential suite.
time true
echo "time_status=$?"
time -p false
echo "time_p_status=$?"
