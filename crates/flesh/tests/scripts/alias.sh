alias say='echo said'
say hello
alias say
alias ll='say long '
alias x=world
ll x
alias echo='echo pre'
echo loop
unalias echo
echo plain
unalias say
type say >/dev/null 2>&1 || echo gone
unalias nothing 2>/dev/null || echo "unalias failed"
