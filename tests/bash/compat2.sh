# Compatibility features added in 2.2: special variables, printf extensions,
# select, time, wait -n, the directory stack, and {fd} redirections.

# $RANDOM / $SRANDOM / $SECONDS / $EPOCHSECONDS / $EPOCHREALTIME
case $RANDOM in
    *[!0-9]* | '') echo "random: bad" ;;
    *) [ "$RANDOM" -ge 0 ] && [ "$RANDOM" -le 32767 ] && echo "random: ok" ;;
esac
case $SRANDOM in
    *[!0-9]* | '') echo "srandom: bad" ;;
    *) echo "srandom: ok" ;;
esac
case $SECONDS in
    *[!0-9]* | '') echo "seconds: bad" ;;
    *) echo "seconds: ok" ;;
esac
SECONDS=100
[ "$SECONDS" -ge 100 ] && [ "$SECONDS" -le 105 ] && echo "seconds reset: ok"
case $EPOCHSECONDS in
    *[!0-9]* | '') echo "epochseconds: bad" ;;
    *) echo "epochseconds: ok" ;;
esac
[[ $EPOCHREALTIME =~ ^[0-9]+\.[0-9]{6}$ ]] && echo "epochrealtime: ok"

echo -e 'echo\ttab'
echo -E 'echo\ttab'
echo 'echo\ttab'
echo -n 'no newline'; echo
echo -ne 'combined\tflags'; echo
echo -e 'backslash: \\ done'

# printf %q and %(fmt)T
printf '[%q] [%q] [%q]\n' 'a b' "it's" ''
TZ=UTC0
export TZ
printf '%(%Y-%m-%d %H:%M:%S)T\n' 0
printf '%(%s)T\n' 1000000000

# select
printf '2\n9\n1\n' | {
    select x in alpha beta; do
        echo "selected=$x"
        [ "$x" = alpha ] && break
    done
} 2>/dev/null

# time: TIMEFORMAT without conversions is fully deterministic; -p output is
# normalized because the measured values differ between runs.
TIMEFORMAT='timed'
captured=$({ time true; } 2>&1)
echo "time-format=[$captured]"
{ time -p true; } 2>&1 | sed 's/[0-9][0-9]*\.[0-9][0-9]*/N/g'

# wait -n
sleep 0.05 &
sleep 0.05 &
wait -n
echo "wait-n=$?"
wait

# directory stack
cd /tmp
pushd / >/dev/null
dirs
popd >/dev/null
pwd

# exec {fd}>file
f=$(mktemp)
exec {fd}>"$f"
[ "$fd" -ge 10 ] && echo "fd allocated"
echo "written" >&"$fd"
exec {fd}>&-
cat "$f"
rm -f "$f"
