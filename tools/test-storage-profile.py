#!/usr/bin/env python
"""Local checks for storage report completeness, counters and peaks."""

import json
import tempfile
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from types import SimpleNamespace

from summarize_storage_profile import build_report, counter_delta, validate_samples


def fixture():
    samples = []
    for sample_id in range(1, 5):
        when = datetime(2026, 1, 1) + timedelta(seconds=10 * (sample_id - 1))
        common = {"sample_id": sample_id, "sample_utc": when.isoformat()}
        incarnation = (sample_id - 1) // 2
        for database_id, database in ((1, "master"), (2, "tempdb"), (5, "HeapDoctorTest")):
            for file_id, kind in ((1, "ROWS"), (2, "LOG")):
                samples.append(dict(common, kind="file", database_name=database, database_id=database_id,
                                    database_create_date=f"2025-12-3{incarnation if database_id == 5 else 0}",
                                    file_id=file_id,
                                    file_guid=f"{database_id}-{file_id}-{incarnation if database_id == 5 else 0}",
                                    file_type=kind, logical_name=kind, bytes_written_total=sample_id * file_id * 100,
                                    size_bytes=sample_id * 8192))
            samples.append(dict(common, kind="log", database_name=database, log_size_bytes=400,
                                log_used_bytes=sample_id * 50, log_used_percent=sample_id * 12.5))
        samples.append(dict(common, kind="tempdb", space_in_use_bytes=sample_id * 10000,
                            user_object_bytes=120, internal_object_bytes=60, version_store_bytes=40,
                            persistent_version_store_bytes=50000))
        samples.append(dict(common, kind="memory", physical_memory_in_use_kb=sample_id * 1000))
        for wait_type in ("WRITELOG", "IO_COMPLETION", "PAGEIOLATCH_SH"):
            samples.append(dict(common, kind="wait", wait_type=wait_type, wait_time_ms=sample_id * 10))
    return samples, {
        "kind": "run_end",
        "sample_count": 4,
        "suite_exit_code": 0,
        "first_sample_utc": samples[0]["sample_utc"],
        "last_sample_utc": samples[-1]["sample_utc"],
        "sample_utc": samples[-1]["sample_utc"],
    }


class StorageProfileTests(unittest.TestCase):
    def test_summary_recomputes_from_samples(self):
        samples, end = fixture()
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            args = SimpleNamespace(events=folder / "samples", suite_log=folder / "suite",
                                   monitor_errors=folder / "monitor", output=folder / "result",
                                   profile="typical", started=end["first_sample_utc"], version="2022")
            args.events.write_text("\n".join(json.dumps(row) for row in [*samples, end]), encoding="utf-8")
            args.suite_log.write_text("=== totals: PASS=2 FAIL=0 SKIP=0 Msg=0 ===\n", encoding="utf-8")
            self.assertTrue(build_report(args))
            report = json.loads(args.output.read_text(encoding="utf-8"))
            self.assertEqual(report["samples"], samples)
            self.assertEqual(report["cadence"], {
                "duration_seconds": 30, "mean_interval_seconds": 10, "max_interval_seconds": 10,
            })
            summary = report["summary"]
            self.assertEqual(summary["heapdoctor_test"]["ROWS"]["bytes_written_delta"], 200)
            self.assertEqual(summary["heapdoctor_test"]["LOG"]["bytes_written_delta"], 400)
            self.assertEqual(summary["heapdoctor_test"]["LOG"]["file_incarnations"], 2)
            self.assertEqual(summary["heapdoctor_test"]["ROWS"]["peak_file_size_bytes"], 32768)
            self.assertEqual(summary["tempdb"]["peak_space_in_use_bytes"], 40000)
            self.assertEqual(summary["tempdb"]["peak_persistent_version_store_bytes"], 50000)
            self.assertEqual(summary["wait_time_delta_ms"]["WRITELOG"], 30)
            self.assertEqual(summary["sql_server_process_memory_peak_kb"], 4000)
            args.suite_log.write_text("=== totals: PASS=2 FAIL=1 SKIP=0 Msg=0 ===\n", encoding="utf-8")
            self.assertFalse(build_report(args))
            without_workload_logs = [row for row in samples
                                     if not (row["kind"] == "log" and row["database_name"] == "HeapDoctorTest")]
            args.events.write_text("\n".join(json.dumps(row) for row in [*without_workload_logs, end]),
                                   encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "missing a log row for HeapDoctorTest"):
                build_report(args)

    def test_missing_sample_fails(self):
        samples, end = fixture()
        with self.assertRaisesRegex(ValueError, "incomplete"):
            validate_samples([row for row in samples if row["sample_id"] != 3], end)

    def test_missing_wait_does_not_become_zero(self):
        samples, end = fixture()
        with self.assertRaisesRegex(ValueError, "wait counters"):
            validate_samples([row for row in samples
                              if not (row["sample_id"] == 4 and row.get("wait_type") == "WRITELOG")], end)

    def test_log_has_to_cover_stable_database_or_record_churn(self):
        samples, end = fixture()
        def remove_log(sample_id):
            return [row for row in samples if not (row["sample_id"] == sample_id
                    and row["kind"] == "log" and row["database_name"] == "HeapDoctorTest")]
        with self.assertRaisesRegex(ValueError, "missing a log row for HeapDoctorTest"):
            validate_samples(remove_log(4), end)
        _, _, gaps = validate_samples(remove_log(2), end)
        self.assertEqual(gaps, [{"sample_id": 2, "database_name": "HeapDoctorTest"}])

    def test_system_file_coverage_persists(self):
        samples, end = fixture()
        with self.assertRaisesRegex(ValueError, "changed master or tempdb file coverage"):
            validate_samples([row for row in samples if not (row["sample_id"] == 4 and row["kind"] == "file"
                              and row["database_name"] == "tempdb" and row["file_type"] == "LOG")], end)

    def test_reset_counts_measurable_segments(self):
        self.assertEqual(counter_delta([100, 160, 5, 30]), (85, 1))
        self.assertEqual(counter_delta([100]), (0, 0))


if __name__ == "__main__":
    unittest.main()
