# pipefail, PIPESTATUS, |&, function keyword, ERR trap / -E, and ${var@Q}.

# --- pipefail and PIPESTATUS ---
false | true; echo "no-pipefail:$? ps:${PIPESTATUS[*]}"
set -o pipefail
false | true; echo "pipefail:$? ps:${PIPESTATUS[*]}"
(exit 2) | (exit 3) | true; echo "rightmost:$? ps:${PIPESTATUS[*]}"
! false | true; echo "neg-pipefail:$? ps:${PIPESTATUS[*]}"
{ (exit 6) | true; }; echo "brace-ps:${PIPESTATUS[*]}"
(exit 7); echo "single-ps:${PIPESTATUS[*]}"
(set -e; false | true; echo "not-reached"); echo "errexit-pipefail:$?"
set +o pipefail
! false | true; echo "neg-no-pipefail:$? ps:${PIPESTATUS[*]}"

# --- |& ---
(echo out; echo err >&2) |& sort

# --- function keyword ---
function f_brace { echo "f_brace:$1"; }
function f_parens() { echo "f_parens:$1"; }
function f_sp () { echo "f_sp:$1"; }
function f_sub ( echo "f_sub:$1" )
function f_redir { echo "hidden"; } >/dev/null
f_brace a
f_parens b
f_sp c
f_sub d
f_redir

# --- trap ERR and set -E ---
trap 'echo err:$?' ERR
trap -p ERR
false
echo "after-err:$?"
! false
false || echo "recovered"
if false; then :; fi
while false; do :; done
f_err() { (exit 7); echo "in-f:$?"; return 3; }
f_err
echo "after-f:$?"
set -E
f_err
echo "after-f-E:$?"
(set +E; set -e; (false; echo nope); echo "no") ; echo "sub-noE:$?"
(set -eE; (false; echo nope); echo "no") ; echo "sub-E:$?"
set +E
trap - ERR
false
echo "cleared:$?"

# --- ${var@Q} and @U/@u/@L ---
a="hello"
b="hello world"
c="it's ok"
d=""
e=$'line1\nline2\t\\x'
printf "a=[%s]\nb=[%s]\nc=[%s]\nd=[%s]\ne=[%s]\nunset=[%s]\n" \
  "${a@Q}" "${b@Q}" "${c@Q}" "${d@Q}" "${e@Q}" "${unset_var@Q}"
eval "rt=${c@Q}"
echo "rt=$rt"
arr=("a b" "c'd" "")
printf "arr:%s\n" "${arr[@]@Q}"
set -- "x y" "z"
printf "pos:%s\n" "${@@Q}"
w="heLLo"
echo "${w@U} ${w@u} ${w@L}"

# --- read preserves partial line across EINTR ---
trap 'echo got-usr1' USR1
fifo=$(mktemp -u)
mkfifo "$fifo"
(printf 'hel'; sleep 0.05; kill -USR1 $$; sleep 0.05; printf 'lo\n') >"$fifo" &
read partial_res <"$fifo"
echo "eintr-read:$?:$partial_res"
wait
rm -f "$fifo"
trap - USR1
