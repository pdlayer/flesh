# The same bad substitution, but actually performed: both dash and flesh
# must run the preceding command and then exit with status 2 at expansion
# time. The diagnostic itself is not compared by the differential suite.

bad() { echo "${(P)1}"; }

echo "before=ok"
bad
echo "after=BAD"
