nonexistent_command_xyz 2>/dev/null
echo $?
(exit 42)
echo $?
true | false
echo $?
sh -c 'kill -TERM $$'
echo $?
exit 3
