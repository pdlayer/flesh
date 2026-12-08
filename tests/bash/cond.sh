x=hello
[[ $x == h* ]] && echo glob
[[ $x == "h*" ]] || echo quoted-literal
[[ -n $x && $x != world ]] && echo and
[[ -z "" || $x == nope ]] && echo or
[[ ! -e /nonexistent ]] && echo not
[[ abc < abd ]] && echo less
[[ 10 -gt 9 ]] && echo numeric
[[ ( $x == hello ) && 1 -eq 1 ]] && echo group
re='^([a-z]+)-([0-9]+)$'
if [[ "item-42" =~ $re ]]; then echo "${BASH_REMATCH[0]} ${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"; fi
[[ "a.b" =~ ^a\.b$ ]] && echo escaped
[[ "axb" =~ "a.b" ]] || echo quoted-regex-literal
[[ foo =~ ^(f|g)oo$ ]] && echo alternation
empty=
[[ $empty ]] || echo no-split-needed
