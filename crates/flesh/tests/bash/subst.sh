s="Hello World Hello"
echo "${s:6}" "${s:0:5}" "${s: -5}" "${s:6:-6}"
echo "${s/Hello/Bye}" "${s//Hello/Bye}" "${s/#Hello/X}" "${s/%Hello/Y}"
echo "${s//o}"
echo "${s^^}" "${s,,}" "${s^}"
w=world
echo "${w^}"
ref=s
echo "${!ref}"
path=/usr/local/bin/tool
echo "${path//\//:}"
set -- one two three four
echo "${@:2}" "${@:2:2}"
