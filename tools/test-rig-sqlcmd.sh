#!/usr/bin/env bash
# Local regression for both lease-gated sqlcmd entry points.  Never reaches SSH.
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -f "$WORK/"{ssh,test-control,rig-use.sh,rig.local.env,remote,stdin,run-2022,control}; rmdir "$WORK"' EXIT
cp "$TOOLS/rig-use.sh" "$WORK/rig-use.sh"
printf 'RIG_RUN_STATE_DIR=%q\n' "$WORK/unused-config-state" > "$WORK/rig.local.env"

cat > "$WORK/ssh" <<'SSH'
#!/usr/bin/env bash
printf '%s\n' "${@: -1}" > "$RIG_TEST_CAPTURE/remote"
cat > "$RIG_TEST_CAPTURE/stdin"
if [ "${RIG_TEST_REFUSE:-0}" = 1 ]; then
    bash -c "${@: -1}" < "$RIG_TEST_CAPTURE/stdin"
    exit $?
fi
exit 47
SSH
cat > "$WORK/test-control" <<'CONTROL'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RIG_TEST_CAPTURE/control"
case "$*" in
    "lock status") echo free ;;
    *) exit 99 ;;
esac
CONTROL
chmod +x "$WORK/ssh" "$WORK/test-control"
export PATH="$WORK:$PATH" RIG_TEST_CAPTURE="$WORK"
export RIG_SSH_HOST=synthetic-test-value RIG_CONTROL=test-control
export RIG_CONTAINER_PATTERN='test-container-%s' RIG_RUN_STATE_DIR="$WORK"
printf '%032d %s\n' 0 test-fresh-container > "$WORK/run-2022"

check_status() {
    local expected="$1" status=0
    shift
    rm -f "$WORK/remote" "$WORK/stdin"
    printf 'SELECT 1;\n' | "$@" 2>/dev/null || status=$?
    if [ "$status" -ne "$expected" ]; then
        echo "FAIL: expected exit $expected, received $status." >&2
        exit 1
    fi
}

for mode in sqlcmd run-sqlcmd; do
    for endpoint in '-S' '-Soutside-lease' '-Slocalhost'; do
        check_status 2 bash "$WORK/rig-use.sh" "$mode" 2022 "$endpoint" outside-lease
        [ ! -e "$WORK/remote" ]
    done
    check_status 2 bash "$WORK/rig-use.sh" "$mode" 2022 -D
    [ ! -e "$WORK/remote" ]
    check_status 47 bash "$WORK/rig-use.sh" "$mode" 2022
    grep -q -- ' -S localhost -U sa -C$' "$WORK/remote"
    grep -qx 'SELECT 1;' "$WORK/stdin"
    check_status 47 bash "$WORK/rig-use.sh" "$mode" 2022 -Q -S -h-1 -d master
    grep -q -- ' -S localhost -U sa -C -Q-S -h-1 -dmaster$' "$WORK/remote"
    rm -f "$WORK/control"
    RIG_TEST_REFUSE=1 check_status 3 bash "$WORK/rig-use.sh" "$mode" 2022
    [ "$(cat "$WORK/control")" = 'lock status' ]
done

# Keep both connection modes on the same option parser.
[ "$(grep -Fc 'args=$(sqlcmd_quoted_args "$@") || return $?' "$TOOLS/rig-use.sh")" -eq 2 ]

check_status 2 bash "$TOOLS/storage-profile.sh" --target '2022,OUTSIDE,1433'
[ ! -e "$WORK/remote" ]
echo 'PASS: both clients pin the endpoint and preserve stdin and option values.'
