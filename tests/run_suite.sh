#!/usr/bin/env bash
#
# sp_HeapDoctor test suite runner (#193).
#
# A test run that produces no output must not look like a clean pass. This
# runner fails loudly when a run is incomplete, rather than reporting the
# silence as zero failures.
#
# It checks four things:
#
#   1. Every test file emits at least its expected number of assertions.
#   2. No test file emits zero assertions.
#   3. No unhandled "Msg NNNN" error appears in any file's output.
#   4. The SQL instance is still reachable when the suite ends.
#
# Expected counts are DERIVED FROM THE TEST SOURCES, not from a hand-kept
# manifest -- a manifest would go stale on every release, which is the same
# maintenance trap as the hardcoded version strings in #191.
#
# The derivation counts an assertion id when the file gives it BOTH a success
# branch and a non-success branch: "PASS <id>:" plus either "FAIL <id>:" or
# "SKIP <id>:". Such an id always emits something countable.
#
# Guard-only ids that raise at severity 16 and emit nothing on the happy path are
# excluded, but as of #202 none remain: 26-SETUP, the last one, now emits PASS
# when its fixture is sound. The exclusion stays as a safety net for any new one.
#
# SKIP exists because some assertions genuinely do not apply on a given engine
# or data shape (#202). Previously those emitted "INFO", which the counter could
# not see -- so an assertion that quietly stopped asserting was invisible. SKIP
# records that it was reached and deliberately not asserted.
#
# The figure is still a MINIMUM and the comparison is ">=", never "==": a file
# may emit extra PASS lines beyond the ids counted here. An equality check would
# fire spuriously on a perfectly good run.
#
# Usage:
#   bash tests/run_suite.sh -S <server> [-U <user> -P <password>] [-t <file>]
#   bash tests/run_suite.sh --list
#
# Connection handling:
#   With -U/-P, SQL authentication is used. Without them, a trusted connection
#   is used. Set HEAPDOCTOR_SQLCMD to override the client invocation entirely.
#   To run against the shared test environments, take the lease and go through
#   the lease-gated connection, from the repo root:
#
#     bash tools/rig-use.sh use 2022
#     HEAPDOCTOR_SQLCMD='bash tools/rig-use.sh sqlcmd 2022' bash tests/run_suite.sh
#     bash tools/rig-use.sh stop
#
#   Never point this at a raw "docker exec": this runner does not consult the
#   lease, so that would bypass it.
#
# WARNING: each test file starts by running 01_setup_test_data.sql, which DROPS
# and rebuilds the HeapDoctorTest database on the target instance.
#
# No hostnames or credentials are stored in this file.
#
# The repository lives on cloud-synced storage where the executable bit does
# not survive, so invoke this as "bash tests/run_suite.sh", not "./run_suite.sh".
#
# Exit status: 0 all checks passed; 1 a check failed; 2 usage or setup error.

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER=""; USER_NAME=""; PASSWORD=""; ONLY=""; LIST_ONLY=0

while [ $# -gt 0 ]; do
    case "$1" in
        -S) SERVER="${2:-}"; shift 2 ;;
        -U) USER_NAME="${2:-}"; shift 2 ;;
        -P) PASSWORD="${2:-}"; shift 2 ;;
        -t) ONLY="${2:-}"; shift 2 ;;
        --list) LIST_ONLY=1; shift ;;
        -h|--help) sed -n '2,60p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

# The canonical assertion shape (#192): optional leading spaces, PASS or FAIL,
# a test id, then a colon. Anchored, so prose such as "should FAIL with ..."
# and section headers such as "Batch 11 PASS/FAIL Results" cannot match.
ID_RE='[0-9]+[A-Z]?[0-9]*(-[0-9]+)?(-SETUP)?'
PASS_RE="^[[:space:]]*PASS ${ID_RE}:"
FAIL_RE="^[[:space:]]*FAIL ${ID_RE}:"
# SKIP is a countable outcome, not silence (#202). Some assertions genuinely do
# not apply on a given engine or data shape; emitting SKIP records that they were
# reached and deliberately not asserted, which an INFO line could not do.
SKIP_RE="^[[:space:]]*SKIP ${ID_RE}:"

# Minimum assertions a file must emit: ids that have BOTH a success branch and a
# non-success branch, so they always emit something countable. That is
# PASS+FAIL (an ordinary assertion) or PASS+SKIP (#202: one that can legitimately
# not apply). An id with only a PASS literal has no other branch to take and is
# excluded -- see the header.
expected_for() {
    local p_ids f_ids s_ids other
    p_ids=$(grep -ohE "PASS ${ID_RE}:" "$@" 2>/dev/null | sed -E 's/^PASS //; s/:$//' | sort -u)
    f_ids=$(grep -ohE "FAIL ${ID_RE}:" "$@" 2>/dev/null | sed -E 's/^FAIL //; s/:$//' | sort -u)
    s_ids=$(grep -ohE "SKIP ${ID_RE}:" "$@" 2>/dev/null | sed -E 's/^SKIP //; s/:$//' | sort -u)
    other=$(printf '%s\n%s\n' "$f_ids" "$s_ids" | grep -v '^$' | sort -u)
    comm -12 <(printf '%s\n' "$p_ids") <(printf '%s\n' "$other") | grep -c '[^[:space:]]'
}

find_session_sources() {
    local test_name="$1" candidate
    SESSION_SOURCES=("$TESTS_DIR/$test_name.sql")
    SESSION_SIDECARS=()
    shopt -s nullglob
    for candidate in "$TESTS_DIR/$test_name".s[0-9]*.sql; do
        [[ "$candidate" =~ \.s[0-9]+\.sql$ ]] && SESSION_SIDECARS+=("$candidate")
    done
    shopt -u nullglob
    for candidate in "${SESSION_SIDECARS[@]}"; do SESSION_SOURCES+=("$candidate"); done
}

# Test files are every tests/*.sql except the shared setup (01_) and the
# teardown / demo helpers (99_). Discovered, not listed, so a new test file is
# picked up without editing this runner.
TEST_FILES=()
for _f in "$TESTS_DIR"/*.sql; do
    [ -e "$_f" ] || continue
    _b=$(basename "$_f" .sql)
    case "$_b" in 01_*|99_*|*.s[0-9]*) continue ;; esac
    TEST_FILES+=("$_b")
done

if [ "${#TEST_FILES[@]}" -eq 0 ]; then
    echo "error: no test files found in $TESTS_DIR" >&2
    exit 2
fi

if [ -n "$ONLY" ]; then
    TEST_FILES=("${ONLY%.sql}")
fi

if [ "$LIST_ONLY" -eq 1 ]; then
    total=0
    for t in "${TEST_FILES[@]}"; do
        find_session_sources "$t"
        e=$(expected_for "${SESSION_SOURCES[@]}"); total=$((total + e))
        printf '%-40s %3d\n' "$t" "$e"
    done
    printf '%-40s %3d\n' "TOTAL (minimum)" "$total"
    exit 0
fi

# Build the sqlcmd invocation. HEAPDOCTOR_SQLCMD wins outright so the suite can
# be pointed at a container, a remote host, or any other client wrapper. This is
# deliberately after --list, which is pure static analysis and needs no server.
if [ -n "${HEAPDOCTOR_SQLCMD:-}" ]; then
    SQLCMD="$HEAPDOCTOR_SQLCMD"
elif [ -n "$SERVER" ]; then
    SQLCMD="sqlcmd -S $SERVER -C"
    if [ -n "$USER_NAME" ]; then
        SQLCMD="$SQLCMD -U $USER_NAME -P $PASSWORD"
    else
        SQLCMD="$SQLCMD -E"
    fi
else
    echo "error: give -S <server>, or set HEAPDOCTOR_SQLCMD." >&2
    exit 2
fi

SETUP="$TESTS_DIR/01_setup_test_data.sql"
[ -f "$SETUP" ] || { echo "error: missing $SETUP" >&2; exit 2; }

reachable() { eval "$SQLCMD" -Q "\"SET NOCOUNT ON; SELECT 1\"" >/dev/null 2>&1; }

# Emit a script for piping into sqlcmd, stripping a leading UTF-8 BOM.
# sqlcmd strips the BOM itself when it opens a file with -i, but not when the
# script arrives on stdin -- there the BOM reaches the parser and the batch dies
# with "Msg 102 ... Incorrect syntax near '<BOM>'". sp_HeapDoctor.sql is stored
# with a BOM, so without this the procedure silently fails to deploy.
feed() {
    if [ "$(head -c 3 "$1" | od -An -tx1 | tr -d ' \n')" = "efbbbf" ]; then
        tail -c +4 "$1"
    else
        cat "$1"
    fi
}

SESSION_CEILING_SECONDS="${HEAPDOCTOR_SESSION_CEILING_SECONDS:-180}"

run_session_source() {
    local source="$1"
    feed "$source" | timeout -k 5s "$SESSION_CEILING_SECONDS" \
        bash -c 'eval "$1" -d HeapDoctorTest' _ "$SQLCMD"
}

# Check 4a: the instance must be reachable before we start, so an unreachable
# server is reported as such rather than as 33 empty test files.
if ! reachable; then
    echo "FATAL: SQL instance is not reachable. Nothing was run." >&2
    exit 2
fi

# Deploy the procedure under test. Without this the suite would run against
# whatever build happens to be installed, and a green result would say nothing
# about the working tree.
# HEAPDOCTOR_PROC overrides the file, so tools/gate.sh can prove a test fails
# against an older build of the procedure.
PROC="${HEAPDOCTOR_PROC:-$(dirname "$TESTS_DIR")/sp_HeapDoctor.sql}"
if [ -f "$PROC" ]; then
    if feed "$PROC" | eval "$SQLCMD" -d master -b >/dev/null 2>&1; then
        echo "deployed: $PROC"
    else
        echo "FATAL: sp_HeapDoctor.sql failed to deploy. Nothing was run." >&2
        exit 2
    fi
else
    echo "warning: $PROC not found; testing whatever build is already installed" >&2
fi

echo "=== sp_HeapDoctor test suite: ${#TEST_FILES[@]} file(s) ==="

fail_total=0; pass_total=0; skip_total=0; msg_total=0; expected_total=0
problems=()

for t in "${TEST_FILES[@]}"; do
    src="$TESTS_DIR/$t.sql"
    [ -f "$src" ] || { problems+=("$t: file not found"); continue; }

    find_session_sources "$t"
    session_sources=("${SESSION_SOURCES[@]}")
    sidecars=("${SESSION_SIDECARS[@]}")
    expected=$(expected_for "${session_sources[@]}")

    # A .sql file that defines no assertions at all is not a test file -- it is
    # a stray script sharing the directory. Skip it rather than report it as a
    # file that emitted nothing, which would be a false alarm.
    if [ "$expected" -eq 0 ]; then
        printf '%-40s %s\n' "$t" "skipped (defines no assertions)"
        continue
    fi

    expected_total=$((expected_total + expected))

    # Scripts are fed on stdin rather than with -i, so the client never needs to
    # resolve a path. That is what lets HEAPDOCTOR_SQLCMD be a "docker exec -i"
    # wrapper: the files stay on the host, and only their contents cross over.
    #
    # Every file starts from a freshly built database, so files stay independent.
    # A failed setup must stop this file: its assertions would otherwise run against
    # whatever the last file left behind, and could pass.
    if ! feed "$SETUP" | eval "$SQLCMD" -d master -b >/dev/null 2>&1; then
        printf '%-40s %s\n' "$t" "SETUP FAILED"
        problems+=("$t: 01_setup_test_data.sql failed, so this file was not run")
        continue
    fi

    session_rc_failure=0
    if [ "${#sidecars[@]}" -eq 0 ]; then
        out=$(feed "$src" | eval "$SQLCMD" -d HeapDoctorTest 2>&1)
    else
        if ! [[ "$SESSION_CEILING_SECONDS" =~ ^[1-9][0-9]*$ ]]; then
            out=""
            problems+=("$t: HEAPDOCTOR_SESSION_CEILING_SECONDS must be a positive integer")
            session_rc_failure=1
        elif ! command -v timeout >/dev/null 2>&1; then
            out=""
            problems+=("$t: timeout is required to bound multi-session tests")
            session_rc_failure=1
        else
            session_dir=$(mktemp -d) || {
                out=""
                problems+=("$t: could not create temporary session output directory")
                continue
            }
            session_pids=()
            session_logs=()
            session_labels=("primary")
            for _sidecar in "${sidecars[@]}"; do session_labels+=("$(basename "$_sidecar")"); done
            for _idx in "${!session_sources[@]}"; do
                _log="$session_dir/session_$_idx.log"
                session_logs+=("$_log")
                run_session_source "${session_sources[$_idx]}" >"$_log" 2>&1 &
                session_pids+=("$!")
            done

            for _idx in "${!session_pids[@]}"; do
                if wait "${session_pids[$_idx]}"; then
                    _session_rc=0
                else
                    _session_rc=$?
                fi
                if [ "$_session_rc" -ne 0 ]; then
                    session_rc_failure=1
                    if [ "$_session_rc" -eq 124 ] || [ "$_session_rc" -eq 137 ]; then
                        problems+=("$t: ${session_labels[$_idx]} exceeded the ${SESSION_CEILING_SECONDS}-second session ceiling")
                    else
                        problems+=("$t: ${session_labels[$_idx]} exited with status $_session_rc")
                    fi
                fi
            done

            out=""
            for _log in "${session_logs[@]}"; do
                out+="$(cat "$_log")"$'\n'
                rm -f "$_log"
            done
            rmdir "$session_dir" 2>/dev/null || true
        fi
    fi

    # Exclude the "Review PASS/FAIL results above" style summary lines before counting.
    body=$(printf '%s\n' "$out" | grep -av 'PASS/FAIL')
    p=$(printf '%s\n' "$body" | grep -acE "$PASS_RE")
    f=$(printf '%s\n' "$body" | grep -acE "$FAIL_RE")
    k=$(printf '%s\n' "$body" | grep -acE "$SKIP_RE")
    m=$(printf '%s\n' "$body" | grep -acE '^Msg [0-9]+')

    pass_total=$((pass_total + p)); fail_total=$((fail_total + f))
    skip_total=$((skip_total + k)); msg_total=$((msg_total + m))

    status="ok"
    # Check 2: silence is not success.
    if [ "$((p + f + k))" -eq 0 ]; then
        status="NO ASSERTIONS"; problems+=("$t: emitted no assertions at all (expected >= $expected)")
    # Check 1: a short run is an incomplete run.
    elif [ "$((p + f + k))" -lt "$expected" ]; then
        status="SHORT"; problems+=("$t: emitted $((p + f + k)) assertions, expected >= $expected")
    fi
    [ "$f" -gt 0 ] && problems+=("$t: $f assertion(s) FAILED")
    # Check 3: an unhandled engine error means the file did not run as written.
    [ "$m" -gt 0 ] && problems+=("$t: $m unhandled Msg error(s)")
    [ "$session_rc_failure" -gt 0 ] && problems+=("$t: one or more SQL sessions did not finish successfully")

    printf '%-40s PASS=%-4d FAIL=%-3d SKIP=%-3d Msg=%-3d expected>=%-4d %s\n' \
        "$t" "$p" "$f" "$k" "$m" "$expected" "$status"

    if [ "$f" -gt 0 ] || [ "$m" -gt 0 ]; then
        printf '%s\n' "$body" | grep -aE "$FAIL_RE|^Msg [0-9]+" | sed 's/^/    /' | head -20
    fi
done

echo
echo "=== totals: PASS=$pass_total FAIL=$fail_total SKIP=$skip_total Msg=$msg_total (expected >= $expected_total) ==="

# Check 4b: the instance must have survived the run. A suite whose target
# vanished mid-run otherwise reports zero failures, which is indistinguishable
# from success -- the exact defect this runner exists to prevent.
if reachable; then
    echo "LIVENESS: SQL instance still reachable"
else
    echo "LIVENESS: SQL INSTANCE BECAME UNREACHABLE MID-RUN"
    problems+=("the SQL instance became unreachable during the run; results are incomplete")
fi

if [ "$((pass_total + skip_total))" -lt "$expected_total" ]; then
    problems+=("suite total $((pass_total + skip_total)) is below the expected minimum $expected_total")
fi

if [ "${#problems[@]}" -gt 0 ]; then
    echo
    echo "SUITE FAILED:"
    printf '  - %s\n' "${problems[@]}"
    exit 1
fi

echo "SUITE PASSED"
exit 0
