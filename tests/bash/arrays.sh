a=(one "two three" four)
echo "${#a[@]} ${a[1]} ${a[-1]}"
for x in "${a[@]}"; do echo "[$x]"; done
a+=(five)
a[10]=ten
echo "${!a[@]}"
echo "${a[*]}"
unset 'a[1]'
echo "${#a[@]} ${a[@]}"
b=()
echo "empty: ${#b[@]}"
i=2
echo "${a[i]} ${a[$i]} ${a[i+1]}"
c=(x y z)
echo "${c[@]:1}" "${c[@]:0:2}"
echo "${c[@]^}"
declare -A m
m[apple]=red
m[banana]=yellow
m["key with space"]=v
echo "${m[apple]} ${#m[@]}"
for k in "${!m[@]}"; do echo "$k=${m[$k]}"; done | sort
declare -A n=([x]=1 [y]=2)
echo "${n[x]}${n[y]}"
f() { local -a arr=(l1 l2); echo "${arr[1]}"; }
f
echo "after: ${arr[0]-unset}"
