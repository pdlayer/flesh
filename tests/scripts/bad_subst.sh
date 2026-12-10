# A bad substitution is an expansion error, not a parse error. dash and bash
# only complain when the expansion is performed, so foreign-shell syntax in a
# dead branch or an uncalled function must not stop the script from running.

bad() { echo "${(P)1[1]}"; }

if false; then
    echo "${(P)1[1]}"
fi

echo "parsed=ok"
