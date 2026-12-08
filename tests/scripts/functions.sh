greet() {
    echo "hello $1 ($#)"
    return 7
}
greet world extra
echo "status $?"
count() { echo $#; }
count
count a "b c"
outer() { inner() { echo inner; }; inner; }
outer
inner
x=global
change() { x=changed; }
change
echo $x
args() { echo "$@"; }
set -- a b
args 1 2
echo "$@"
v=1 count a
fact() {
    if [ $1 -le 1 ]; then echo 1; return; fi
    echo $(( $1 * $(fact $(( $1 - 1 ))) ))
}
fact 6
