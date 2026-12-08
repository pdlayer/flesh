x='  a   b  c  '
set -- $x
echo $#
IFS=:
y='a::b:'
set -- $y
echo $#
for i in $y; do echo "<$i>"; done
IFS=' :'
z='a : b'
set -- $z
echo $# "$1" "$2"
IFS=' 	
'
w="one two"
set -- "$w" $w
echo $#
