unset u
e=
v=value
echo "${u-dflt} ${e-dflt} ${e:-dflt} ${v:-dflt}"
echo "${u+alt} ${e+alt} ${e:+alt} ${v:+alt}"
echo "${u=assigned} $u"
echo "${#v} ${#u}"
f=archive.tar.gz
echo "${f%.*} ${f%%.*} ${f#*.} ${f##*.}"
p=/usr/local/bin
echo "${p##*/} ${p%/*}"
set -- one "two three" four
echo "$# $1 $2 $3"
echo "${10-none}"
for a in "$@"; do echo "[$a]"; done
for a in $*; do echo "<$a>"; done
echo "$*"
IFS=:
echo "$*"
IFS=' 	
'
set --
for a in "$@"; do echo never; done
echo "empty: $#"
( : "${missing?is required}" ) 2>/dev/null
echo "error status: $?"
