# Arbitrary non-UTF-8 bytes (Latin-1, CP1251, env, argv, read, heredoc) and C locale.

hex() { od -An -tx1 | tr -s ' \n' ' '; echo; }

# $'\xHH' and printf octal produce exact raw bytes
printf '%s' $'\xe9' | hex
printf '\351' | hex

# Command substitution + variable + env + argv round-trip (CP1251 "привет")
cp1251=$(printf '\357\360\350\342\345\362')
printf '%s' "$cp1251" | hex
export RAW_ENV="$cp1251"
sh -c 'printf "%s" "$RAW_ENV"' | hex
sh -c 'printf "%s" "$1"' _ "$cp1251" | hex

# read and mapfile preserve raw non-UTF-8 bytes
printf 'caf\351\n' | {
  read -r word
  printf '%s' "$word" | hex
}
mapfile -t lines < <(printf 'caf\351\n\357\360\n')
printf '%s' "${lines[0]}" | hex
printf '%s' "${lines[1]}" | hex

# here-string preserves raw non-UTF-8 bytes
cat <<< "$cp1251" | hex

# Non-UTF-8 filenames when the filesystem allows them (skipped on utf8only FS)
dir=$(mktemp -d)
cd "$dir"
fname=$'caf\xe9.txt'
if (echo ok > "$fname") 2>/dev/null; then
  [ -f "$fname" ] && echo "test-f:yes"
  [[ -f $fname ]] && echo "dbracket-f:yes"
  for f in caf*; do
    printf '%s' "$f" | hex
  done
  sub=$'dir_\xff'
  mkdir "$sub"
  cd "$sub"
  pwd | sed "s|^$dir/||" | hex
fi
cd /
rm -rf "$dir"

# C vs UTF-8 locale length, slicing, and read -n
u="привет"
LC_ALL=C
echo "C-len:${#u}"
printf '%s' "${u:0:2}" | hex
printf '%s' "$u" | { read -r -n 2 part; printf '%s' "$part" | hex; }
LC_ALL=C.UTF-8
echo "UTF8-len:${#u}"
echo "UTF8-sub:${u:0:2}"
printf '%s' "$u" | { read -r -n 2 part; echo "UTF8-read:$part"; }
