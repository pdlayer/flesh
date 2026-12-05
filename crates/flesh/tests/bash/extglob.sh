# shopt options and extended patterns, compared against bash.
shopt -s extglob
for w in abc ab a aaa xyz "" 0012 foo.c foo.h; do
  case $w in
    @(abc|xyz)) echo "$w: at" ;;
    +(a)) echo "$w: plus" ;;
    ?(a)b) echo "$w: opt" ;;
    !(*.c|*.h|+(0)*)) echo "$w: not" ;;
    *) echo "$w: other" ;;
  esac
done
n=000120; echo "${n##+(0)}" "${n%%*(0)}"
v="aXbXc"; echo "${v//@(X)/-}"
[[ foo.rs == *.@(rs|c) ]] && echo dbl-yes
[[ foo.py == *.@(rs|c) ]] || echo dbl-no

dir=$(mktemp -d)
cd "$dir"
mkdir -p d/e/f
touch a.txt b.TXT c.rs .hidden d/x.rs d/e/y.rs d/e/f/z.rs
echo !(a.txt|c.rs)
echo *.@(rs|txt)
shopt -s nocaseglob; echo *.txt; shopt -u nocaseglob
shopt -s dotglob; echo *; shopt -u dotglob
shopt -s nullglob; echo "[" *.none "]"; shopt -u nullglob
echo "[" *.none "]"
shopt -s globstar; echo **/*.rs; echo d/**; echo **/; shopt -u globstar
shopt -s nocasematch; case ABC in abc) echo ci-yes;; esac; [[ XY == x? ]] && echo ci-dbl; shopt -u nocasematch
case ABC in abc) echo ci-wrong;; *) echo ci-off;; esac
shopt -q extglob && echo q-on
shopt -q nullglob || echo q-off
shopt -p extglob nullglob
out=$(shopt extglob dotglob); st=$?; printf '%s\n' "$out" | tr -s ' \t' ' '; echo "st=$st"
shopt -s progcomp; echo "compat=$?"
shopt nosuch 2>/dev/null; echo "bad=$?"
shopt -s failglob
echo *.none; echo "not reached"
echo "after failglob $?"
shopt -u failglob
cd /
rm -rf "$dir"
echo end
