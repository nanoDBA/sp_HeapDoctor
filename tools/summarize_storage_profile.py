#!/usr/bin/env python
"""Build and validate a storage profile from SQL sampler JSON lines."""

import argparse
import json
import re
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path


KINDS = {"file", "log", "tempdb", "memory", "wait"}
SUITE_TOTALS = re.compile(r"^=== totals: PASS=(\d+) FAIL=(\d+) SKIP=(\d+) Msg=(\d+)", re.M)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def file_key(row):
    return (row["database_id"], row["database_create_date"], row["file_id"], row["file_guid"])


def database_key(row):
    return row["database_name"], row["database_id"], row["database_create_date"]


def counter_delta(values):
    """Sum observed increases. An interval crossing a reset has unknown writes."""
    steps = [later - earlier for earlier, later in zip(values, values[1:])]
    return sum(step for step in steps if step >= 0), sum(step < 0 for step in steps)


def load_samples(path):
    events = []
    with Path(path).open(encoding="utf-8-sig") as source:
        for line_number, line in enumerate(source, 1):
            if not line.strip():
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"Sampler line {line_number} is not JSON.") from exc
            require(isinstance(event, dict), f"Sampler line {line_number} is not a JSON object.")
            events.append(event)
    require(events and events[-1].get("kind") == "run_end", "Sampler did not produce a terminal record.")
    return events[:-1], events[-1]


def validate_samples(samples, terminal):
    buckets = defaultdict(lambda: defaultdict(list))
    for row in samples:
        kind = row["kind"]
        sample_id = row["sample_id"]
        require(kind in KINDS and type(sample_id) is int and sample_id > 0, "Invalid sample kind or ID.")
        buckets[sample_id][kind].append(row)
    count = terminal["sample_count"]
    require(type(count) is int and count >= 2 and len(buckets) == count
            and min(buckets) == 1 and max(buckets) == count, "Sample IDs are incomplete.")
    times = []
    missing_logs = []
    wait_types = None
    system_files = None
    for sample_id in range(1, count + 1):
        kinds = buckets[sample_id]
        require(set(kinds) == KINDS, f"Sample {sample_id} is missing a measurement kind.")
        require(len(kinds["tempdb"]) == len(kinds["memory"]) == 1,
                f"Sample {sample_id} has duplicate instance measurements.")
        files = kinds["file"]
        logs = kinds["log"]
        require(len({file_key(row) for row in files}) == len(files)
                and len({row["database_name"] for row in logs}) == len(logs)
                and {"master", "tempdb"} <= {row["database_name"] for row in files}
                and {"master", "tempdb"} <= {row["database_name"] for row in logs},
                f"Sample {sample_id} has duplicate or missing file or log rows.")
        system_rows = [row for row in files if row["database_name"] in ("master", "tempdb")]
        observed_system_files = {file_key(row) for row in system_rows}
        if system_files is None:
            require({(name, kind) for name in ("master", "tempdb") for kind in ("ROWS", "LOG")}
                    <= {(row["database_name"], row["file_type"]) for row in system_rows},
                    "The baseline is missing a master or tempdb data or log file.")
            system_files = observed_system_files
        require(observed_system_files == system_files, f"Sample {sample_id} changed master or tempdb file coverage.")
        log_names = {row["database_name"] for row in logs}
        next_databases = {database_key(row) for row in buckets.get(sample_id + 1, {}).get("file", [])}
        for database in sorted({database_key(row) for row in files}):
            if database[0] not in log_names:
                require(sample_id != count and database not in next_databases,
                        f"Sample {sample_id} is missing a log row for {database[0]}.")
                # A database dropped between the file and log snapshots can disappear.
                missing_logs.append({"sample_id": sample_id, "database_name": database[0]})
        names = {row["wait_type"] for row in kinds["wait"]}
        if wait_types is None:
            wait_types = names
        require(names == wait_types and len(names) == len(kinds["wait"])
                and {"WRITELOG", "IO_COMPLETION"} <= names
                and any(name.startswith("PAGEIOLATCH_") for name in names),
                f"Sample {sample_id} has duplicate or missing wait counters.")
        timestamps = {row["sample_utc"] for rows in kinds.values() for row in rows}
        require(len(timestamps) == 1, f"Sample {sample_id} has inconsistent timestamps.")
        times.append(datetime.fromisoformat(timestamps.pop()))
    require(times[0] == datetime.fromisoformat(terminal["first_sample_utc"])
            and times[-1] == datetime.fromisoformat(terminal["last_sample_utc"])
            and times[-1] <= datetime.fromisoformat(terminal["sample_utc"]),
            "Terminal timestamps do not match the samples.")
    gaps = [(later - earlier).total_seconds() for earlier, later in zip(times, times[1:])]
    require(min(gaps) > 0, "Sample timestamps must increase.")
    return buckets, {
        "duration_seconds": sum(gaps),
        "mean_interval_seconds": sum(gaps) / len(gaps),
        "max_interval_seconds": max(gaps),
    }, missing_logs


def peak(rows, field):
    values = [row[field] for row in rows]
    require(values and all(type(value) in (int, float) and value >= 0 for value in values),
            f"Invalid {field} measurement.")
    return max(values)


def summarize_files(samples):
    by_file = defaultdict(list)
    for row in samples:
        if row["kind"] == "file":
            by_file[file_key(row)].append(row)
    result = []
    for rows in by_file.values():
        rows.sort(key=lambda row: row["sample_id"])
        first, last = rows[0], rows[-1]
        peak(rows, "bytes_written_total")
        delta, resets = counter_delta([row["bytes_written_total"] for row in rows])
        result.append({
            **{key: last[key] for key in ("database_id", "database_name", "database_create_date",
                                         "file_guid", "file_id", "logical_name", "file_type")},
            "first_sample_utc": first["sample_utc"],
            "last_sample_utc": last["sample_utc"],
            "start_bytes_written_total": first["bytes_written_total"],
            "end_bytes_written_total": last["bytes_written_total"],
            "bytes_written_delta": delta,
            "counter_resets": resets,
            "peak_size_bytes": peak(rows, "size_bytes"),
            "sample_count": len(rows),
        })
    return sorted(result, key=lambda row: (row["database_name"], row["file_id"], row["database_create_date"]))


def build_report(args):
    samples, terminal = load_samples(args.events)
    buckets, cadence, missing_logs = validate_samples(samples, terminal)
    files = summarize_files(samples)
    tempdb = [row for row in samples if row["kind"] == "tempdb"]
    memory = [row for row in samples if row["kind"] == "memory"]
    by_log = defaultdict(list)
    for row in samples:
        if row["kind"] == "log":
            by_log[row["database_name"]].append(row)
    require("HeapDoctorTest" in by_log, "No HeapDoctorTest log-space observations.")
    wait_counters = defaultdict(list)
    for sample_id in sorted(buckets):
        for row in buckets[sample_id]["wait"]:
            wait_counters[row["wait_type"]].append(row)
    waits, wait_resets = {}, {}
    for name, rows in sorted(wait_counters.items()):
        peak(rows, "wait_time_ms")
        waits[name], wait_resets[name] = counter_delta([row["wait_time_ms"] for row in rows])

    workload_files = {}
    for file_type in ("ROWS", "LOG"):
        rows = [row for row in files if row["database_name"] == "HeapDoctorTest" and row["file_type"] == file_type]
        require(rows, f"No HeapDoctorTest {file_type} file observations.")
        workload_files[file_type] = {
            "file_incarnations": len(rows),
            "bytes_written_delta": sum(row["bytes_written_delta"] for row in rows),
            "peak_file_size_bytes": max(row["peak_size_bytes"] for row in rows),
        }

    totals = SUITE_TOTALS.findall(Path(args.suite_log).read_text(encoding="utf-8", errors="replace"))
    suite_totals = dict(zip(("pass", "fail", "skip", "messages"), map(int, totals[0]))) if len(totals) == 1 else None
    suite_exit_code = terminal["suite_exit_code"]
    failures = []
    if suite_exit_code != 0 or not suite_totals or suite_totals["pass"] == 0 or suite_totals["fail"] or suite_totals["messages"]:
        failures.append("The full suite did not report a passing verdict.")
    if cadence["mean_interval_seconds"] > 12 or cadence["max_interval_seconds"] > 30:
        failures.append("The sampler missed its nominal ten-second cadence.")
    if any(row["file_incarnations"] < 2 or row["bytes_written_delta"] <= 0 for row in workload_files.values()):
        failures.append("HeapDoctorTest data and log files must both show writes across multiple incarnations.")

    report = {
        "format_version": 1,
        "profile": args.profile,
        "started_at_utc": args.started,
        "ended_at_utc": terminal["sample_utc"],
        "status": "fail" if failures else "pass",
        "suite_exit_code": suite_exit_code,
        "suite_totals": suite_totals,
        "target": {"version": args.version},
        "sampling_interval_seconds": 10,
        "sample_count": terminal["sample_count"],
        "first_sample_utc": terminal["first_sample_utc"],
        "last_sample_utc": terminal["last_sample_utc"],
        "cadence": cadence,
        "file_observations_without_log": missing_logs,
        "summary": {
            "files": files,
            "heapdoctor_test": workload_files,
            "tempdb": {
                "peak_user_object_bytes": peak(tempdb, "user_object_bytes"),
                "peak_internal_object_bytes": peak(tempdb, "internal_object_bytes"),
                "peak_traditional_version_store_bytes": peak(tempdb, "version_store_bytes"),
                "peak_persistent_version_store_bytes": peak(tempdb, "persistent_version_store_bytes"),
                "peak_space_in_use_bytes": peak(tempdb, "space_in_use_bytes"),
            },
            "database_logs": [
                {
                    "database_name": name,
                    "peak_log_usable_bytes": peak(rows, "log_size_bytes"),
                    "peak_log_used_bytes": peak(rows, "log_used_bytes"),
                    "peak_log_used_percent": peak(rows, "log_used_percent"),
                }
                for name, rows in sorted(by_log.items())
            ],
            "wait_time_delta_ms": waits,
            "wait_counter_resets": wait_resets,
            "sql_server_process_memory_peak_kb": peak(memory, "physical_memory_in_use_kb"),
            "sort_hash_spills": {"measured": False, "reason": "The suite does not intentionally produce these spills."},
        },
        "measurement_notes": [
            "File writes are sampled increases within each incarnation. Intervals before first observation, after last observation, and across a counter reset do not contribute.",
            "A file seen only once has no observed write interval.",
            "Log size and use from DBCC SQLPERF exclude file headers and byte values are approximate.",
            "Tempdb total uses allocated extents and does not add the version-store counters to that total.",
            "Waits are instance-wide. An interval crossing a wait counter reset is not counted.",
        ],
        "samples": samples,
        "artifacts": {
            "suite_log": Path(args.suite_log).name,
            "monitor_log": Path(args.monitor_errors).name,
            "events": Path(args.events).name,
        },
        "failures": failures,
    }
    Path(args.output).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return not failures


def main():
    parser = argparse.ArgumentParser()
    for option in ("events", "monitor-errors", "suite-log", "output", "profile", "started", "version"):
        parser.add_argument(f"--{option}", required=True)
    args = parser.parse_args()
    try:
        return 0 if build_report(args) else 1
    except (KeyError, OSError, TypeError, ValueError) as exc:
        print(f"storage-profile: invalid or incomplete telemetry: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
