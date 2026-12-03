#!/usr/bin/env bash
# Simulate create failures without contacting the rig or any SQL Server.
set -euo pipefail

TOOLS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
cleanup() {
    local out
    for out in "$WORK/output/"*; do
        [ -d "$out" ] || continue
        rm -f "$out/"{create_2022.log,destroy_2022.log,verdict_2022,result.json}
        if [ -d "$out/run-state" ]; then rmdir "$out/run-state"; fi
        rmdir "$out"
    done
    rm -f "$WORK/"{calls,output.log,tools/gate.sh,tools/rig-use.sh,bin/git,prior/run-2022}
    rmdir "$WORK/"{output,tools,bin,prior} "$WORK"
}
trap cleanup EXIT
mkdir "$WORK/"{tools,bin,prior,output}
cp "$TOOLS/gate.sh" "$WORK/tools/gate.sh"
printf 'someone else\n' > "$WORK/prior/run-2022"

cat > "$WORK/bin/git" <<'GIT'
#!/usr/bin/env bash
case "$*" in *'rev-parse HEAD') printf '%040d\n' 0 ;; *'status --porcelain') ;; *) exit 98 ;; esac
GIT
cat > "$WORK/tools/rig-use.sh" <<'RIG'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$1" >> "$TEST_CALLS"
case "$1" in
    run-create)
        [ ! -e "$RIG_RUN_STATE_DIR/run-2022" ] || exit 2
        if [ "${TEST_PARTIAL:-0}" = 1 ]; then
            mkdir -p "$RIG_RUN_STATE_DIR"
            echo mine > "$RIG_RUN_STATE_DIR/run-2022"
        fi
        exit 1
        ;;
    run-destroy)
        [ "$(cat "$RIG_RUN_STATE_DIR/run-2022")" = mine ]
        rm "$RIG_RUN_STATE_DIR/run-2022"
        ;;
    *) exit 99 ;;
esac
RIG
chmod +x "$WORK/bin/git"

export PATH="$WORK/bin:$PATH" TEST_CALLS="$WORK/calls"
export RIG_RUN_STATE_DIR="$WORK/prior" GATE_OUT_DIR="$WORK/output" GATE_VERSIONS=2022
rc=0
GATE_VERSIONS='2022 2022' bash "$WORK/tools/gate.sh" full > "$WORK/output.log" 2>&1 || rc=$?
if [ "$rc" -ne 2 ] || [ -e "$TEST_CALLS" ]; then
    echo 'FAIL: duplicate versions must be refused before a rig call.' >&2
    exit 1
fi

for partial in 0 1; do
    : > "$TEST_CALLS"
    rc=0
    TEST_PARTIAL="$partial" bash "$WORK/tools/gate.sh" full > "$WORK/output.log" || rc=$?
    [ "$rc" -eq 1 ]
    [ "$(cat "$WORK/prior/run-2022")" = "someone else" ]
    if [ "$partial" -eq 0 ]; then
        [ "$(cat "$TEST_CALLS")" = run-create ]
    else
        [ "$(cat "$TEST_CALLS")" = $'run-create\nrun-destroy' ]
        ! grep -q 'ENVIRONMENT NOT DESTROYED' "$WORK/output.log"
    fi
done
echo 'PASS: a gate leaves existing run state alone and cleans up only its partial create.'
