#!/usr/bin/env bash
# Run the real test suite with a SQL Server storage sampler.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RIG="$ROOT/tools/rig-use.sh"
MONITOR_TEMPLATE="$ROOT/tools/storage_profile_monitor.sql"
SUMMARIZER="$ROOT/tools/summarize_storage_profile.py"
CACHE="$HOME/.cache/sp_HeapDoctor-rig"
PROFILE=typical
CONCURRENCY=
declare -a YEARS=()

usage() {
    cat <<'USAGE'
Usage:
  bash tools/storage-profile.sh --profile typical --target 2022
  bash tools/storage-profile.sh --profile peak --concurrency 3 \
    --target 2019 --target 2022 --target 2025

Each SQL Server version needs a fresh environment created with rig-use.sh.
The profile uses the leased container's SQL Server instance and writes its
results under ~/.cache/sp_HeapDoctor-rig/storage-profile/.

Options:
  --profile typical|peak  Defaults to typical.
  --target YEAR           Repeat for each SQL Server version.
  --concurrency N         Simultaneous target runs, 1 through 3.
  -h, --help              Show this help.
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --profile) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; PROFILE="$2"; shift 2 ;;
        --target)
            case "${2:-}" in 2019|2022|2025) ;; *) echo "Target must be 2019, 2022 or 2025." >&2; exit 2 ;; esac
            for year in ${YEARS[@]+"${YEARS[@]}"}; do
                [ "$2" != "$year" ] || { echo "Duplicate target version: $year." >&2; exit 2; }
            done
            YEARS+=("$2")
            shift 2
            ;;
        --concurrency) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; CONCURRENCY="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown storage-profile argument." >&2; usage >&2; exit 2 ;;
    esac
done

case "$PROFILE" in
    typical) : "${CONCURRENCY:=1}"; expected=1 ;;
    peak) : "${CONCURRENCY:=3}"; expected=3 ;;
    *) echo "Profile must be typical or peak." >&2; exit 2 ;;
esac
case "$CONCURRENCY" in 1|2|3) ;; *) echo "Concurrency must be 1, 2 or 3." >&2; exit 2 ;; esac
[ -n "${YEARS[0]:-}" ] && [ "${#YEARS[@]}" -eq "$expected" ] \
    || { echo "The $PROFILE profile requires $expected distinct version target(s)." >&2; exit 2; }

command -v python >/dev/null && command -v timeout >/dev/null \
    || { echo "storage-profile: python and GNU timeout are required." >&2; exit 2; }
mkdir -p "$CACHE/storage-profile" || exit 2
STAMP="$(date -u +%Y%m%dT%H%M%SZ)" || exit 2
OUTPUT_DIR="$(mktemp -d "$CACHE/storage-profile/$STAMP-$PROFILE.XXXXXX")" || exit 2
FINAL_RESULT="$OUTPUT_DIR/result.json"
STARTED="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" || exit 2

run_target() (
    local year="$1" control="##HDProfile_${STAMP}_$$_${RANDOM}_$1"
    local raw="$OUTPUT_DIR/$year.samples.jsonl" errors="$OUTPUT_DIR/$year.monitor.log"
    local suite_log="$OUTPUT_DIR/$year.suite.log" target_result="$OUTPUT_DIR/$year.json"
    local profile_lock="$CACHE/profile-$year.lock"
    local monitor_pid= suite_pid= monitor_rc=0 suite_rc=1 baseline_ready=0 started
    local suite_sqlcmd

    mkdir "$profile_lock" 2>/dev/null || { echo "storage-profile: version $year already has a local profile." >&2; return 1; }
    trap '
        for pid in "$suite_pid" "$monitor_pid"; do
            [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
        done
        for pid in "$suite_pid" "$monitor_pid"; do
            [ -z "$pid" ] || wait "$pid" 2>/dev/null || true
        done
        rmdir "$profile_lock"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    started="$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)" || return 1

    echo "storage-profile: starting SQL Server $year; results in $OUTPUT_DIR"
    sed "s/##HD_PROFILE_CONTROL##/$control/g" "$MONITOR_TEMPLATE" \
        | timeout -k 5s 155m bash "$RIG" run-sqlcmd "$year" -d tempdb -b -r0 -h-1 -W -w 8192 \
            > "$raw" 2> "$errors" &
    monitor_pid=$!
    for ((attempt=0; attempt<120; attempt++)); do
        if grep -Fq '"kind":"wait","sample_id":1,' "$raw"; then
            baseline_ready=1
            break
        fi
        if ! kill -0 "$monitor_pid" 2>/dev/null; then break; fi
        sleep 0.25
    done
    if [ "$baseline_ready" -ne 1 ]; then
        echo "storage-profile: $year sampler did not complete a baseline; see $errors." >&2
        return 1
    fi

    printf -v suite_sqlcmd 'bash %q run-sqlcmd %q' "$RIG" "$year"
    HEAPDOCTOR_SQLCMD="$suite_sqlcmd" timeout -k 10s 145m bash "$ROOT/tests/run_suite.sh" > "$suite_log" 2>&1 </dev/null &
    suite_pid=$!
    wait "$suite_pid"; suite_rc=$?
    suite_pid=

    if ! timeout -k 5s 30s bash "$RIG" run-sqlcmd "$year" -b -Q \
        "SET NOCOUNT ON; UPDATE tempdb..[$control] SET stop_requested = 1, suite_exit_code = $suite_rc WHERE ready = 1 AND stop_requested = 0; IF @@ROWCOUNT <> 1 THROW 50000, N'Expected one sampler control row.', 1;" \
        </dev/null >/dev/null 2>> "$errors"; then
        echo "storage-profile: $year sampler stop failed; see $errors." >&2
        return 1
    fi

    for ((attempt=0; attempt<45; attempt++)); do
        kill -0 "$monitor_pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$monitor_pid" 2>/dev/null; then
        echo "storage-profile: $year sampler did not finish after stop." >&2
        return 1
    fi
    wait "$monitor_pid" || monitor_rc=$?
    monitor_pid=
    if [ "$monitor_rc" -ne 0 ]; then
        echo "storage-profile: $year sampler exited $monitor_rc; see $errors." >&2
        return 1
    fi

    python "$SUMMARIZER" --events "$raw" --monitor-errors "$errors" --suite-log "$suite_log" \
        --output "$target_result" --profile "$PROFILE" --started "$started" --version "$year"
)

overall_rc=0
pids=()
stop_workers() {
    local pid
    for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
    for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
}
trap 'stop_workers; exit 130' INT
trap 'stop_workers; exit 143' TERM
for ((offset=0; offset<${#YEARS[@]}; offset+=CONCURRENCY)); do
    pids=()
    stop=$((offset + CONCURRENCY))
    [ "$stop" -le "${#YEARS[@]}" ] || stop="${#YEARS[@]}"
    for ((index=offset; index<stop; index++)); do
        run_target "${YEARS[$index]}" &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid" || overall_rc=1; done
    pids=()
done

python - "$FINAL_RESULT" "$PROFILE" "$STARTED" "$overall_rc" "${YEARS[@]}" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

output, profile, started, status, *years = sys.argv[1:]
target_directory = Path(output).parent
targets = []
for year in years:
    target_path = target_directory / f"{year}.json"
    if target_path.is_file():
        targets.append(json.loads(target_path.read_text(encoding="utf-8")))
    else:
        targets.append({"target": {"version": year}, "status": "fail", "error": "No complete target report."})
finished = datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
passed = status == "0" and all(target["status"] == "pass" for target in targets)
report = {
    "format_version": 1,
    "profile": profile,
    "started_at_utc": started,
    "ended_at_utc": finished,
    "status": "pass" if passed else "fail",
    "target_count": len(targets),
    "targets": targets,
}
Path(output).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
print(f"storage-profile: {report['status']} profile={profile} results={output}")
raise SystemExit(0 if passed else 1)
PY
