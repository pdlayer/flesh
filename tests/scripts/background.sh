sleep 0.1 &
pid=$!
[ -n "$pid" ] && echo "have pid"
wait $pid
echo "waited $?"
(exit 5) &
wait $!
echo "bg status $?"
echo done
