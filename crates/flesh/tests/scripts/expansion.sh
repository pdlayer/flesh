echo $((1 + 2 * 3)) $(( (1 + 2) * 3 )) $((10 / 3)) $((10 % 3)) $((-5)) $((1 << 4))
echo $((0x10)) $((010)) $((3 > 2)) $((1 && 0)) $((0 || 2)) $((5 ? 1 : 2))
n=5
echo $((n * 2)) $(( n += 1 )) $n
echo $(echo nested $(echo deep))
echo `echo backtick`
out=$(printf 'a\nb\n\n\n')
echo "[$out]"
d=$(mktemp -d)
cd "$d"
touch b.txt a.txt c.log .hidden
echo *.txt
echo *
echo .h*
echo nomatch*
echo "*.txt"
set -f
echo *.txt
set +f
cd /
rm -r "$d"
x=$(false)
echo "cmdsub status $?"
