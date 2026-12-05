if false; then echo no; elif true; then echo elif; else echo else; fi
i=0
while [ $i -lt 5 ]; do
    i=$((i + 1))
    [ $i -eq 2 ] && continue
    [ $i -eq 4 ] && break
    echo "while $i"
done
until [ $i -eq 0 ]; do i=$((i - 1)); done
echo "until $i"
for x in a b c; do
    for y in 1 2 3; do
        [ $y = 2 ] && continue 2
        echo "$x$y"
    done
done
for w in apple banana cherry 'x*'; do
    case $w in
        a*) echo "starts with a: $w" ;;
        *an*|*rr*) echo "has an or rr: $w" ;;
        'x*') echo "literal star" ;;
    esac
done
case "" in "") echo empty ;; esac
true && echo and || echo or
false && echo and || echo or
! false && echo negated
