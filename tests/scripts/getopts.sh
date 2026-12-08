parse() {
    OPTIND=1
    while getopts ab:c opt; do
        case $opt in
            a) echo "a" ;;
            b) echo "b=$OPTARG" ;;
            c) echo "c" ;;
            '?') echo "bad" ;;
        esac
    done
    shift $((OPTIND - 1))
    echo "rest: $*"
}
parse -a -b val -c file1 file2
parse -acb x y
parse -bfoo -- -a
parse -x 2>/dev/null
parse
parse plain -a
OPTIND=1
while getopts :q:v o -v -q; do echo "silent: $o ${OPTARG-}"; done
OPTIND=1
while getopts :q o -z; do echo "silent: $o ${OPTARG-}"; done
