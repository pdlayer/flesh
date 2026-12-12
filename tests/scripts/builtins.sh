printf '%s-%s\n' a b c d
printf '%5d|%-5d|%05d|%x|%o|%c\n' 42 42 42 255 8 hello
printf '%.2s|%b\n' abcdef 'x\ty'
echo -n "no newline"; echo
echo 'esc\tape'
echo -e "not-an-option-in-posix"
read a b <<EOF
first second third
EOF
echo "$a / $b"
IFS=: read x y <<EOF
1:2:3
EOF
echo "$x / $y"
read -r raw <<'EOF'
back\slash
EOF
echo "$raw"
test 1 -lt 2 && echo lt
[ "abc" = "abc" ] && echo eq
[ -n "" ] || echo empty
[ ! -e /nonexistent ] && echo missing
[ -d / -a -f /nonexistent ] || echo and-false
[ 3 -gt 2 -o 1 -gt 2 ] && echo or-true
export EXPORTED=yes
sh -c 'echo "child sees $EXPORTED"'
NOT=no
sh -c 'echo "child sees [${NOT-}]"'
TEMP=tmp sh -c 'echo "temp $TEMP"'
echo "after [${TEMP-}]"
readonly R=1
(R=2) 2>/dev/null || echo "readonly"
set -- a b c d
shift 2
echo "$@"
eval 'echo eval $1'
command -v echo
unset EXPORTED
echo "[${EXPORTED-unset}]"
cd / && pwd
f=$(mktemp)
echo 'echo sourced $1' > "$f"
. "$f"
rm "$f"
