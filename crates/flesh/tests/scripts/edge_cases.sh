# POSIX edge cases verified against dash.

# 1. Single quotes inside double-quoted ${...}
unset x
echo "${x:-don't}"
echo "${x:-'quoted'}"

# 2. Nested subshell inside $(( ... ))
echo $((echo a); (echo b))

# 3. Multiple ! in pipelines
! ! true; echo "notnot=$?"
! ! ! true; echo "notnotnot=$?"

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

# 12. trap single-arg reset & $(trap) in subshell
trap 'echo bye' HUP
sub_traps=$(trap)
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

# 15. cd -L nonexistent/.. must fail
(cd /tmp && cd nonexistent_flesh_dir_xyz/.. 2>/dev/null; echo "cd_bad=$?")

# 16. type rejects non-executable / directory with /
type /etc/passwd >/dev/null 2>&1; echo "type_passwd=$?"
type /tmp >/dev/null 2>&1; echo "type_tmp=$?"

# 17. FOO=bar command env exports FOO
unset TMPFOO
TMPFOO=ok command env | grep '^TMPFOO='
echo "after_tmpfoo=${TMPFOO-unset}"

# 18. getopts with OPTERR=0 and shrinking params (no panic)
OPTERR=0
OPTIND=1
getopts "ab" o -ab
echo "go1=$o:$OPTIND"
getopts "ab" o -x
echo "go2=$o:$OPTIND"
getopts "ab" o
echo "go3=$o:$OPTIND"

# 19. Arithmetic: short-circuit, ternary comma, set -u, recursion limit
echo "arith_sc=$(( 0 && 2 ** -1 ))"
bad="a b"
echo "arith_sc2=$(( 0 && bad ))"
echo "arith_tern=$(( 1 ? 2, 3 : 4 ))"
(set -u; unset UNSET_ARITH; echo $((UNSET_ARITH)) 2>/dev/null); echo "arith_u=$?"

# 20. set -e on compound/empty redirect failure
(set -e; { echo hi; } < /nonexistent_flesh_file_xyz 2>/dev/null; echo "should_not_print"); echo "errexit_cc=$?"
(set -e; < /nonexistent_flesh_file_xyz 2>/dev/null; echo "should_not_print"); echo "errexit_empty=$?"

# 21. Heredoc delimiter with ${...}
cat <<${EOF}
heredoc_ok
${EOF}
