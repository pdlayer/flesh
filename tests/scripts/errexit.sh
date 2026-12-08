set -e
false || true
if false; then :; fi
! true
false && true
echo "still here"
f() { false; echo "not printed"; }
( f )
echo "unreachable"
