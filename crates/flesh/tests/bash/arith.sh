for ((i = 0; i < 3; i++)); do echo "i=$i"; done
for ((i = 10, j = 0; i > j; i -= 4, j++)); do echo "$i $j"; done
n=5
((n++))
((n += 10))
echo $n
(( n > 100 )) || echo "small"
echo $(( 2 ** 10 )) $(( 7 % 3 )) $(( 1, 2 ))
x=3
echo $(( x++ )) $x $(( ++x )) $(( x-- )) $x
a=(10 20 30)
echo $(( a[1] + a[2] ))
(( a[0] = 99 ))
echo ${a[0]}
echo $(( 2#1010 ))
(( 0 )); echo "status $?"
