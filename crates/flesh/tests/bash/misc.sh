echo pre{a,b,c}post
echo {1..5} {a..e} {01..03} {10..1..3}
echo {x,y{1,2}}
echo "{a,b}" {single}
cat <<< "here string"
read -r first rest <<< "alpha beta gamma"
echo "$first|$rest"
diff <(printf 'a\nb\n') <(printf 'a\nb\n') && echo same
while read -r l; do echo "got $l"; done < <(printf '1\n2\n')
v=abc
v+=def
echo $v
f() { local x=inner; echo $x; }
x=outer
f
echo $x
g() { local y; y=set; h; }
h() { echo "h sees ${y-unset}"; }
g
echo "after ${y-unset}"
source /dev/null && echo sourced
declare -i num=5
declare -r ro=1
(ro=2) 2>/dev/null || echo "readonly kept"
echo $num $ro
