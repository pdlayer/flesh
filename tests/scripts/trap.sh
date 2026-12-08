trap 'echo "exiting with $?"' EXIT
trap 'echo got usr1' USR1
kill -USR1 $$
echo after usr1
trap - USR1
trap '' TERM
kill -TERM $$
echo survived term
trap
( trap 'echo sub exit' EXIT; echo in sub )
( echo "sub sees: $(trap)" )
f() { return 4; }
f
trap 'echo int trap' INT
kill -INT $$
echo after int
false
