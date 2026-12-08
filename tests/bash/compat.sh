# bash features bash-completion relies on, compared against bash.
for w in a b c x; do
  case $w in
    a) echo "$w:a" ;&
    b) echo "$w:b" ;;&
    [a-c]) echo "$w:abc" ;;
    *) echo "$w:other" ;;
  esac
done
[[ ab == @(a|x)b ]] && echo dbl-extglob
eval -- 'arr=(1 2 3)'; echo "${#arr[@]}"
type -t cd if type; type -P cd; echo "P=$?"
v="a b"
f() { local x=$v; declare y=$v; echo "[$x][$y]"; }
f
printf -v out '%s-%s' a b; echo "[$out]"
printf -v 'arr[1]' '%03d' 7; echo "${arr[1]}"
declare -F f; declare -F nosuch; echo "F=$?"
mapfile -t lines < <(printf 'l1\nl2\nl3\n'); echo "${#lines[@]} ${lines[2]}"
readarray -t -s 1 -n 1 one < <(printf 'a\nb\nc\n'); echo "${one[*]}"
read -r -a parts <<< "p q r"; echo "${#parts[@]} ${parts[1]}"
printf 'x:y\0rest' | { IFS=: read -r -d '' a b; echo "[$a][$b]"; }
complete -F f foo; compopt -o nospace foo; compopt foo | grep -c -- '-o nospace'
compopt -o nospace 2>/dev/null; echo "outside=$?"
x=$'a\tb\x41\101'; printf '%s\n' "$x"
echo $'it\'s' "$'kept'"
case $'\t' in $'\t') echo tab-case;; esac
g() { echo out; echo err >&2; }
g &>/dev/null; echo "both=$?"
up() { unset -v "$1"; eval "$1=\$2"; }
inner() { local r; up r set-by-inner; }
outer() { local r=orig; inner; echo "outer sees [$r]"; }
outer
sigs=(SIGHUP SIGINT); compgen -W '"${sigs[@]#SIG}"' -- I
if [[ 'x]' =~ [\]] ]]; then echo re-escaped-bracket; fi
if [[ 'a[' =~ a[\]\[b] ]]; then echo re-escaped-bracket2; fi
line='  -A, --catenate, --concatenate   append'
[[ $line =~ ^[[:blank:]]{1,10}(((,[[:blank:]])?(--?([\]\[a-zA-Z0-9?=-]+))(,[[:space:]])?)+).*$ ]] && echo "help [${BASH_REMATCH[1]}]"
declare -i a=2+3; declare -l b=HeLLo; declare -u c=x; declare -ix d=7; declare -p a b c d
a+=4; echo $a; b+=WoRLD; echo $b; a=nosuchvar+1; echo $a; declare +i a; a=2+3; echo $a
declare -l b; declare -u b; b=mix; echo $b; declare -p b
f() { local -i n=10; n+=5; echo "n=$n"; local -u s; s=abc; echo "$s"; }; f; echo "after [${n-unset}][${s-unset}]"
declare -i e; e=7/2; echo $e; declare -i g+=3; echo $g
declare -a arr; declare -u arr; arr=(x y); echo "${arr[@]}"
t() { if [[ $1 =~ $2 ]]; then echo "Y [$2] -> ${BASH_REMATCH[*]}"; else echo "N [$2]"; fi; }
t abcd '(a|ab)(c|bcd)'
t xyz 'x|xy|xyz'
t 'foo=bar=baz' '^([^=]*)=(.*)$'
t abab '(ab|a)(bab)?'
t 'id 42-ab!' '([0-9]+)-([a-z]+)'
t aaa 'a*'
x=1; declare -n r=x; echo "$r"; r=5; echo "$x"; declare -p r
arr=(a b c); declare -n ra=arr; echo "${ra[1]} ${#ra[@]}"; ra[3]=d; echo "${arr[@]}"
f() { local -n out=$1; out="set by f"; }; f res; echo "$res"
g() { local -n list=$1; list+=(z); }; items=(x y); g items; echo "${items[@]}"
unset r; echo "x=[${x-unset}]"; declare -p r 2>&1 | head -1
y=2; declare -n q=y; unset -n q; echo "y=$y q=[${q-unset}]"
kill -l RTMIN+3; kill -l 37; kill -l 50; kill -l SIGRTMAX-2
y=3+4; echo $((y*2)); z=w; w=5; echo $((z+1)); u=""; echo $((u+1))
