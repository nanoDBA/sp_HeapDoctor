# Storage profile

The profile runs the same complete `tests/run_suite.sh` workload as the gate and
samples the SQL Server instance while it runs. It does not create or destroy
containers. A fresh `rig-use` run environment must already exist for each target.
The sampler queries instance counters about every 10 seconds and streams its
samples to the client. It uses a small control table and a reusable log-space
scratch table in tempdb. Their overhead is included in the measured workload.

## What the suite does

For each test file, the runner recreates `HeapDoctorTest`, seeds heap and index
fixtures, enables Query Store, and then runs the test. The suite covers procedure
deployment and source checks, discovery and plan-only behavior, heap rebuilds,
Query Store ranking, resume and obfuscation, recovery and log-space guards,
parallel queues, CI swaps, permissions, and temporal tables. The complete test
list is in `tests/` and its expected assertions are derived by
`tests/run_suite.sh --list`.

The largest write phases are the repeated fixture setup and data changes, then
heap and index rebuilds and CI swaps. Fixture creation and rebuilds write user
database data and log files. Query Store and command logging add further user
database writes. Sort, hash, and rebuild work can use tempdb data and log files;
their actual contribution depends on the SQL Server build and plan choices. The
suite does not intentionally require sort or hash spills. The setup creates a
300 MB data file and a 300 MB log file for `HeapDoctorTest`; these are initial
file sizes, not measured bytes written.

The test setup sets `HeapDoctorTest` to SIMPLE recovery and forced delayed
durability. Test 57 briefly switches to FULL recovery to exercise recovery
behavior, then restores SIMPLE. No test performs log backups. The suite does not
set tempdb file count or sizes. Those values, and the SQL Server memory limit,
come from the rig environment. This project does not encode the supplied 4 GiB
container and 2.5 GiB SQL Server limits.

The gate command is `bash tools/gate.sh full`. It runs one full suite per SQL
Server version, with 2019, 2022, and 2025 environments active concurrently.
A recent three-version full gate took about 17 minutes. Runtime varies with the
rig and storage, and results should be compared on the same configuration.

The local gate cache records 13 full runs, 28 focused runs, and 109 red/green
runs in the seven-day window ending 2026-11-21. This is a maintenance burst, not
a stable weekly schedule. No scheduled test workflow is defined in this
repository, so neither the current nor expected weekly run count can be stated
reliably. A normal developer run is typically a focused test; a typical
storage-profile run here means one full suite on one version. The heaviest
realistic run is the full suite on all three versions concurrently. Target list
and concurrency are the parameters that distinguish those profiles.

The gate uses `tools/rig-use.sh` as its SQL client wrapper. Its ignored local
configuration supplies the rig connection alias, remote control program, and
container naming pattern. The control program returns the SQL password on the
rig, and the wrapper passes it to `sqlcmd` through `SQLCMDPASSWORD` inside the
container. The profile selects a SQL Server version and uses the same wrapper
and credential path. The wrapper connects to the instance inside the leased
container and rejects command-line endpoint overrides. Pass only trusted SQL
input to the wrapper. The profile does not print or save credentials.

The gate creates each fresh run environment from staged seed data and removes
the run-specific environment after the suite. Staged seed data must remain
available for future environment creation. `HeapDoctorTest` and its fixtures
are recreated for each test and need not survive a run. Keep profile result
files outside a container; the containers and their SQL data are disposable.

## Profiles

Both profiles run the full suite without changing tests or their assertions.
They require an already-created fresh run environment for each target version.
Start and stop those environments with the existing `rig-use.sh` workflow when
you have authorization to use the rig.

Typical, one version at a time:

```bash
bash tools/storage-profile.sh --profile typical \
  --target 2022
```

Peak, all three versions concurrently by default:

```bash
bash tools/storage-profile.sh --profile peak --concurrency 3 \
  --target 2019 \
  --target 2022 \
  --target 2025
```

Peak concurrency can be set to 1, 2, or 3. The command defaults to one target
at a time for the typical profile and three for peak. The measured typical run
below took 10m47s. Allow for one full suite plus sampler startup and shutdown,
with runtime depending on rig conditions. The peak profile consumes the
existing per-container limits without raising them.

The script expects an active run-slot environment (the record created
by `tools/rig-use.sh run-create`) for each selected version. It neither creates
nor destroys those environments. The target is the SQL Server version.
The gate keeps its run records separate from the manual run used by the
profile. If a profile is interrupted, destroy only the fresh run created for
that profile through `tools/rig-use.sh run-destroy`.

## Results and limits

The profile writes a unique, timestamped directory under
`~/.cache/sp_HeapDoctor-rig/storage-profile/`. Its `result.json` contains
profile start/end, pass/fail, and one target record per requested version.
Each completed target record contains:

- each sample of file size, VFS cumulative bytes written, approximate log space
  used per database, tempdb user/internal/traditional-version/PVS space, process
  memory, and the relevant cumulative wait counters;
- per-file sampled peak sizes and VFS write deltas, peak log use per database,
  peak tempdb space, peak SQL Server process memory, and the run wait-time
  differences for WRITELOG, PAGEIOLATCH, and IO_COMPLETION;
- the suite counts, measured sample cadence, and names of the per-version
  `.samples.jsonl`, `.suite.log` and `.monitor.log` files.

SQL Server 2025 can keep a persistent version store in tempdb when ADR is enabled
there. The sampler records that PVS separately from the traditional version
store. The tempdb total comes from allocated extents. Log usage from
`DBCC SQLPERF(LOGSPACE)` excludes file headers and is approximate. Use the file
size measurements for the on-disk footprint. See [Microsoft's tempdb documentation](https://learn.microsoft.com/sql/relational-databases/databases/tempdb-database)
and [PVS DMV reference](https://learn.microsoft.com/sql/relational-databases/system-dynamic-management-views/sys-dm-tran-persistent-version-store-stats).

The test suite does not intentionally generate sort or hash spills, so the
profile marks spill counts as not measured. File byte deltas and peaks are
sampled. A short-lived file created and removed between samples, or a peak
between samples, can be missed. Failed targets keep their available raw
diagnostics in the same run directory.

The repeated per-test database recreation means a single initial/final VFS
snapshot would miss work. The sampler instead tracks each observed file
incarnation using database ID, database creation time, file ID and file GUID.
It sums the observed VFS increases within each incarnation and records counter
resets. It cannot count writes before the first or after the last observation,
or across an interval where a counter reset. A file seen once has no observed
write interval. Use sampled peaks and write totals as estimates.

## Measured typical profile

On 2026-12-03 the typical profile ran on a fresh SQL Server 2022 environment
(16.0.4265.3). The suite reported 532 passes, 0 failures, 2 skips, and 0
unhandled messages. An independent readback recomputed the report from the raw
samples. The profile took 10m47s and captured 63 samples over 644.7 seconds.
The mean gap was 10.40 seconds and the longest gap was 11.41 seconds.

| Files | Observed writes | Largest sampled file | File incarnations |
| --- | ---: | ---: | ---: |
| HeapDoctorTest data | 0.979 GiB | 700 MiB | 51 |
| HeapDoctorTest log | 0.804 GiB | 600 MiB | 56 |
| tempdb data | 3.801 GiB | 72 MiB | 8 |
| tempdb log | 0.129 GiB | 8 MiB | 1 |

Across all observed files the sampler counted 5.719 GiB of writes. Peak
HeapDoctorTest log use was about 300 MiB, and peak allocated tempdb data space
was 130.75 MiB. Instance wait deltas were 9,317 ms for WRITELOG, 18,987 ms
across PAGEIOLATCH waits, and 15,247 ms for IO_COMPLETION.

The SQL process memory DMV reported 4 GiB throughout the run, including before
the suite. This is the measured DMV value. It does not establish that the
intended 2.5 GiB SQL memory limit was configured. The profile did not change
memory settings. See [SQL Server memory controls on Linux](https://learn.microsoft.com/sql/linux/configure/performance-best-practices-sql-server-memory).

Three samples saw a HeapDoctorTest file incarnation that did not have a matching
log-space row or persist to the next sample. The file and log snapshots are
separate queries, so dropping and recreating a database can produce these gaps.
They are listed in the report rather than treated as zero log use.

The result directory is `20261203T151309Z-typical.MbE0dQ` under the profile
cache. The peak profile and the SQL Server 2019 and 2025 samplers were not
measured in this run.
