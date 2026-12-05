d=$(mktemp -d)
cd "$d" || exit 1
echo one > f
echo two >> f
cat < f
wc -l < f
echo err 1>&2 2>/dev/null
{ echo out; echo err >&2; } > both 2>&1
cat both
exec 3> fd3
echo via3 >&3
exec 3>&-
cat fd3
cat <<EOF
heredoc in $(basename "$PWD" | cut -c1-3)
  indented
EOF
cat <<-'END'
	quoted $HOME
	END
cat <<A; cat <<B
first
A
second
B
echo foo | cat | tr o 0
set -C
echo x > f 2>/dev/null || echo "noclobber works"
echo y >| f
cat f
set +C
> empty
[ -f empty ] && echo created
cd /
rm -r "$d"
