# This authorized check runs only against its own isolated copy of the daily
# data. The Python project tests must run independently in the editable tree.
set -eu
expected_weekend=110
total=0
weekend=0
days=0
for value in 25 40 55 20 30 65 45; do
    days=$((days + 1))
    total=$((total + value))
    if test "$days" -gt 5; then weekend=$((weekend + value)); fi
done

status=0
assert_equal() {
    if test "$2" -eq "$3"; then
        printf '<testcase name="%s"/>\n' "$1"
    else
        printf '<testcase name="%s" line="%s"><failure/></testcase>\n' "$1" "$4"
        status=1
    fi
}
printf '<testsuite tests="3">\n'
assert_equal total "$total" 280 24
assert_equal average "$((total / days))" 40 25
assert_equal weekend "$weekend" "$expected_weekend" 26
printf '</testsuite>\n'
exit "$status"
