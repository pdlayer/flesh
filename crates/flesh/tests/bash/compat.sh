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
