# Bash-mode edge cases verified against bash.

# 1. Quoted special tokens inside [[ ... ]]
[[ "#" == "#" ]] && echo "cond_hash=yes"
[[ "-f" == "-f" ]] && echo "cond_dashf=yes"

# 3. [[ =~ ]] with spaces/parens inside [...] and nocasematch and . matching \n
[[ "a b" =~ [a\ b] ]] && echo "re_bracket=yes"
[[ ")" =~ [\)] ]] && echo "re_rparen=yes"
shopt -s nocasematch
[[ "HeLLo" =~ ^hello$ ]] && echo "re_nocase=yes"
[[ "a" == [!a] ]] && echo "pat_neg_nocase=BAD" || echo "pat_neg_nocase=ok"
[[ "A" == [!a] ]] && echo "pat_neg_nocase2=BAD" || echo "pat_neg_nocase2=ok"
[[ "b" == [!a] ]] && echo "pat_neg_nocase3=ok"
shopt -u nocasematch
nl=$'a\nb'
[[ "$nl" =~ a.b ]] && echo "re_dot_nl=yes"
[[ "" =~ ^(a*){2}$ ]] && echo "re_zerowidth=yes"

# 4. Quoted extglob in [[ == ]]
[[ "a" == "@(a|b)" ]] && echo "quoted_extglob=BAD" || echo "quoted_extglob=ok"
[[ "@(a|b)" == "@(a|b)" ]] && echo "quoted_extglob2=ok"

# 5. Subscripts with quotes & brackets
declare -A m
m["]"]=close
m["a b"]=space
echo "assoc=${m["]"]}:${m["a b"]}"
declare -A m2=(["k 1"]=v1 [k2]=v2)
echo "assoc_lit=${m2["k 1"]}:${m2[k2]}"

# 6. Empty "${a[@]}" produces 0 fields
a=()
set -- "${a[@]}"
echo "empty_arr_fields=$#"
set -- "${!a[@]}"
echo "empty_keys_fields=$#"

# 7. Substring edge cases: negative offset past start, sparse array, $@
v=ab
echo "sub_past=[${v: -5:2}]"
set --
echo "sub_at_empty=[${@: -1}]"
sparse=([2]=two [5]=five [8]=eight)
echo "sub_sparse=[${sparse[@]:3}]"
echo "sub_sparse_len=[${sparse[@]:2:2}]"

# 8. ${v//pat/rep} matching empty string
empty=""
echo "rep_empty=[${empty//*/x}]"

# 9. Indirect expansion on invalid name errors
iref="a b"
(echo "${!iref}" 2>/dev/null) && echo "indir_bad=BAD" || echo "indir_bad=ok"

# 10. Brace expansion across WordParts
x=foo y=bar
echo {$x,$y}
echo {"a,b",c}

# 11. local x=* does not glob; local -r a=(1 2) works
f_decl() {
  local pat=*
  echo "local_glob=$pat"
  local -r roa=(1 2)
  echo "local_ro=${roa[*]}"
}
f_decl

# 12. declare +x unexports; declare x="a+=b" assigns; declare -a on empty scalar
declare -x DX=1
env | grep -c '^DX=1$'
declare +x DX
env | grep -c '^DX=1$' || true
declare peq="a+=b"
echo "peq=$peq"
es=""
declare -a es
echo "empty_scalar_arr=${#es[@]}"

# 13. declare -i array element += adds arithmetically
declare -i ia
ia[0]=2
ia[0]+=3
echo "int_arr_add=${ia[0]}"

# 14. [[ -v ... ]] edge cases
empty_a=()
[[ -v empty_a ]] && echo "v_empty_arr=BAD" || echo "v_empty_arr=ok"
idx_a=(x y z)
i=1
[[ -v idx_a[i] ]] && echo "v_idx_arith=ok"
[[ -v idx_a[@] ]] && echo "v_idx_at=ok"
unset UATTR
declare -i UATTR
[[ -v UATTR ]] && echo "v_uattr=BAD" || echo "v_uattr=ok"

# 15. Bash syntax inside $((...)) and unquoted heredoc
arr=(10 20 30)
echo "arith_arr=$(( ${arr[1]} + 5 ))"
cat <<EOF
heredoc_arr=${arr[2]}
EOF

# 16. (( ... )) and $(( ... )) fallback to nested subshell
((echo sub1); (echo sub2))
echo $((echo sub3); (echo sub4))
echo "arith_pow_sc=$(( 0 && 2 ** -1 ))"
echo "arith_tern_comma=$(( 1 ? 2, 3 : 4 ))"
! ! true; echo "notnot=$?"
! ! ! true; echo "notnotnot=$?"

# 17. Arithmetic recursion limit (no crash)
ra=rb; rb=ra
(echo $((ra)) 2>/dev/null) && echo "arith_rec=BAD" || echo "arith_rec=ok"

# 18. Process substitution on compound command (no fd leak)
lines=""
while read -r l; do
  lines="${lines}${l},"
done < <(printf 'one\ntwo\n')
echo "ps_compound=$lines"

# 19. read -u, -N, -n 0
exec 3<<< $'ab\ncd'
read -u 3 -N 4 rN
echo "read_N=[$rN]"
exec 3<&-
read -n 0 r0 <<< "hello"
echo "read_n0=$?"

# 20. mapfile -td '' and -n not draining stream and -O
{
  mapfile -t -n 2 part1
  read -r rest_line
  echo "mf_n=${part1[*]}|$rest_line"
} < <(printf 'l1\nl2\nl3\n')
mapfile -t -O 2 off_arr < <(printf 'x\ny\n')
echo "mf_O=${!off_arr[*]}:${off_arr[*]}"

# 21. unset with arithmetic array index
ua=(10 20 30)
unset 'ua[1+1]'
echo "unset_arith=${ua[*]}"

# 22. read -t timeout (0 and fractional seconds)
read -t 0 <<< "ready"
echo "read_t0_ready=$?"
(sleep 0.2) | { read -t 0.05 rt; st=$?; [ "$st" -gt 128 ] && echo "read_timeout=ok" || echo "read_timeout=BAD($st)"; }

# 23. cd -L nonexistent/.. fails & set -u in arithmetic
(cd /tmp && cd nonexistent_flesh_dir_xyz/.. 2>/dev/null; echo "cd_bad=$?")
(set -u; unset UNSET_ARITH; echo $((UNSET_ARITH)) 2>/dev/null) && echo "arith_u=BAD" || echo "arith_u=ok"


