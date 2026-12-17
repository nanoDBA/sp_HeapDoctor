/*#region 00-HEADER /* License, version history, CREATE PROCEDURE, parameters */ */
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

/*

sp_HeapDoctor - Heap Forwarded Record Mitigation

Copyright (c) 2026 Community Contribution

Purpose:    Find heaps with forwarded records, rank them by CPU impact, and rebuild
            them to eliminate forwarded records and reclaim space.

            Forwarded records occur when a variable-length row on a heap grows beyond
            its original page. SQL Server leaves a forwarding pointer on the old page
            and moves the row to a new page. This doubles the I/O cost for every read
            that hits the forwarding pointer. At scale, forwarded records silently
            degrade scan and seek performance on heaps.

            This procedure automates the detection-and-fix cycle that most DBAs do
            manually: find heaps with forwarded records, decide which matter most
            (by CPU cost), and rebuild them - with online operations where possible.

Based on:   Ola Hallengren's SQL Server Maintenance Solution (MIT License)
            https://ola.hallengren.com
            Patterns: @Databases parameter, CommandLog logging, @TimeLimit

            Erik Darling's sp_QuickieStore
            https://github.com/erikdarlingdata/DarlingData
            Integration: Optional CPU source via sp_QuickieStore output

License:    MIT License

            Permission is hereby granted, free of charge, to any person obtaining a copy
            of this software and associated documentation files (the "Software"), to deal
            in the Software without restriction, including without limitation the rights
            to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
            copies of the Software, and to permit persons to whom the Software is
            furnished to do so, subject to the following conditions:

            The above copyright notice and this permission notice shall be included in all
            copies or substantial portions of the Software.

            THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
            IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
            FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
            AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
            LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
            OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
            SOFTWARE.

Version:    2026.12.16.2 (CalVer: YYYY.MM.DD; same-day patches append .1, .2, etc.)

History:    2026.12.16.2 - Amazon RDS: the install script no longer fails with error 229
                          for a login without sysadmin, and the internal rdsadmin
                          database is never scanned.
            2026.12.16.1 - A heap with zero rows no longer fails discovery with error 515
                          (@IncludeHealthyHeaps = 1). A heap that cannot be scanned is
                          named, skipped and counted as a scan error instead of losing
                          the whole database. Each discovery batch reads only its own
                          heaps, so @MaxRunSeconds can bound the scan.
            2026.12.04.1 - Report disabled nonclustered indexes and skip rebuilds
                          unless @AllowDisabledIndexRebuild = 1 (see #239).
            2026.12.03.1 - Release session application locks on error and preserve
                          temporal queue outcomes (see #237).
            2026.11.20.1 - Parallel skips close their queue row (#222). Targets left after a
                          database-wide stop get a recorded outcome and count as skipped
                          (#225). Query Store CPU attribution counts RID Lookups and
                          matches the database name (#231). Queue table creation is
                          serialized across sessions (see #238). New opt-in parameters
                          @WaitAtLowPriorityMaxDuration and
                          @WaitAtLowPriorityAbortAfterWait (see #235). QUICKIESTORE
                          documentation matches the real procedure (see #230).
            2026.11.19.1 - P2 fixes for queue recovery and claims, repeat runs, selection,
                          collation-safe scans, forced-plan checks, safe CI swap keys,
                          and obfuscation (#220, #221, #223, #224, #226, #227, #228,
                          #229, #232, #233, #236, #240). ALL_DATABASES includes master,
                          model, and msdb; tempdb remains excluded.
            2026.11.17.1 - Address P1 issues #214 through #219
            2026.08.02.1 - Adopt two conventions from sp_StatUpdate's CONSISTENCY_GUIDELINES.md
                          - Output parameter contract: the zero-target exit left @TargetsFound,
                            @Succeeded, @Failed and @Skipped NULL, so a caller testing
                            "IF @TargetsFound = 0" never matched and "nothing to do" was
                            indistinguishable from "never ran". Now set to zero. 38 other exit
                            paths remain unset and are tracked as #204
                          - Text formatting: em dashes removed from the procedure and README per
                            that project's rule (they break PowerShell 5.1 parsing in double-quoted
                            strings, and it is the house style)
            2026.08.01.2 - #199: @LockTimeoutMs now covers the discovery scan, not just the rebuild
                          - dm_db_index_physical_stats needs a shared lock, so an exclusively locked
                            heap stalled DISCOVERY and the run never reached the phase the timeout
                            governed. Measured: a 2s cap produced a 41s run reporting total success
                          - The scan now gives up and the database is reported BLOCKED, with a
                            separate "DISCOVERY WAS PARTIAL" warning so a short target list is never
                            read as a clean bill of health
                          - @LockTimeoutMs defaults to NULL, so a pre-scan advisory names any
                            exclusively locked heaps and says the wait is unbounded
            2026.08.01.1 - #195/#196/#197/#198: make partial results legible, and test the
                            paths that only fail when something else is holding a lock
                          - #198: @MinForwardedPct excluded heaps inside the discovery WHERE
                            clause, so "no heaps qualify" and "everything was filtered" looked
                            identical. Under SAMPLED the counts are estimates, so a borderline
                            heap can be dropped by sampling error alone. The threshold is now
                            applied after materialisation and the excluded count is reported
                            per database. Costs nothing: the rows are already there
                          - #195: sp_QuickieStore reads only the current database's Query Store,
                            so targets elsewhere were ranked with cpu_ms = 0 and sorted below
                            anything with CPU data. That was visible only as a startup WARNING
                            naming no rows. They are now marked ranking_basis = QUICKIE_OTHER_DB
                          - #196: @CheckPermissionsOnly was only ever tested as sysadmin, where
                            HAS_PERMS_BY_NAME grants everything -- an always-granted
                            implementation would have passed every assertion. Now exercised as a
                            principal holding nothing (3 denied of 3), with the sysadmin case
                            asserted too so always-denied cannot pass either
                          - #197: no test ever blocked a rebuild, so the @LockTimeoutMs path
                            never ran. tests/test_lock_timeout.sh holds a conflicting lock from a
                            second session and asserts on elapsed time and disposition. Shown to
                            fail when the timeout is long, so the assertion can actually fail
                          - Found while testing #197 and filed as #199: @LockTimeoutMs wraps only
                            the rebuild, so an exclusively-locked table stalls DISCOVERY
                            indefinitely -- a 2s cap produced a 41s run that reported success
            2026.07.31.4 - #185: Structural churn signals decide whether to warn; footprint scales it
                          - The first warning boundary was footprint-centric: a heap inside a
                            fragile plan ecosystem or a lock-sensitive concurrency surface stayed
                            silent purely because it was small. Size tells you what a rebuild
                            COSTS, not whether the chosen action intersects something delicate.
                          - New warning_severity column: NONE | INFORMATIONAL | CAUTIONARY | SEVERE,
                            decided in ONE place after projections. A structural signal floors the
                            tier at CAUTIONARY; footprint (>1024 MB size, log, or CI-swap overhead)
                            escalates to SEVERE but can never de-escalate.
                          - Qualifying signals, any one sufficient: forced plans, Query Store plan
                            breadth >= @PlanCountWarnThreshold, lock escalation = TABLE, or the CI
                            swap path. Replication/CDC deliberately excluded -- it keeps its own
                            warnings. Live lock exposure is runtime-only and escalates there.
                          - has_forced_plans is now carried onto #Targets. It was computed in
                            discovery solely to gate CI swap and never reached the target list, so
                            half the plan-fragility signal was invisible downstream. Defaults to 0
                            on the resume path, whose XML predates the column.
                          - New per-target advisory naming the reason. All advisories stay at
                            RAISERROR severity 10: severity 16 turns an advisory into a
                            batch-aborting error that TRY/CATCH swallows and Agent steps fail on.
                          - New test file: 36_test_v0731d.sql, plus HeapPlainAuto / HeapCiSwapAuto
                            fixtures with LOCK_ESCALATION = AUTO. Every other fixture defaults to
                            TABLE, which is itself a signal, so none of them can isolate anything.
            2026.07.31.3 - #187: Durable per-target disposition stream
                          - New CommandType 'HEAP_TARGET_EVENT': one durable event per disposed
                            target, keyed by RunID + TargetId at a FIXED ExtendedInfo path in
                            every row, with branch-specific facts confined under <Detail>.
                          - Emitted once, after the execution loop, from #ExecLog rather than at
                            each disposition branch. #ExecLog already holds exactly one row per
                            disposed target, so "exactly one terminal event" is structural, and
                            all six early-CONTINUE skip paths are covered without touching the
                            loop's control flow.
                          - #ExecLog gains recovery_required. A CI swap whose DROP failed leaves
                            the table CLUSTERED and needing manual remediation, yet the success
                            counter still advances -- that outcome was previously indistinguishable
                            from a clean success. It now emits RECOVERY_REQUIRED.
                          - ACTION_CHANGED (non-terminal) records where the executed action differs
                            from the action chosen at discovery, which the durable discovery row
                            cannot express.
                          - Gated on @LogToTable and the CommandLog schema check; wrapped in
                            TRY/CATCH so the stream can never break an otherwise successful run.
                            Names come from #ExecLog, so obfuscation is inherited.
                          - tools/sp_HeapDoctor_TargetEvents.sql shreds the stream into a view.
                            Not created automatically -- the procedure does not install objects in
                            the user's database uninvited.
                          - HEAP_REBUILD_END remains the authoritative run summary.
                          - New test file: 35_test_v0731c.sql
            2026.07.31.2 - #189: Reject @ScanMode = 'LIMITED' instead of failing inside discovery
                          - LIMITED passed validation and then failed with error 515 (NOT NULL
                            violation on #Heaps.forwarded_record_count), surfacing as a
                            per-database scan error plus an empty target list -- easy to misread
                            as "no heaps qualify". The parameter was effectively unusable.
                          - Verified directly: in LIMITED mode dm_db_index_physical_stats returns
                            NULL for record_count, forwarded_record_count, ghost_record_count and
                            avg_page_space_used_in_percent; only page_count and
                            avg_fragmentation_in_percent are populated. This procedure ranks heaps
                            BY forwarded records, so LIMITED cannot serve its purpose. Supporting
                            it would mean a page/fragmentation-only ranking -- a different tool.
                          - Now rejected at validation with a message naming the reason. @Help and
                            the parameter comment no longer offer it; the unreachable banner branch
                            is removed.
                          - Unblocks #188, whose LIMITED acceptance criterion was unreachable.
                          - New test file: 34_test_v0731b.sql
            2026.07.31.1 - #194: Fix QUICKIESTORE - #Quickie DDL selected from a proc, not a TVF
                          - The #Quickie builder read result-set metadata via
                            sys.sp_describe_first_result_set, which is a STORED PROCEDURE and
                            cannot appear in a FROM clause. Every run with
                            @CpuSource = 'QUICKIESTORE' therefore died with
                            Msg 208 - Invalid object name 'sys.sp_describe_first_result_set'.
                            One of the two documented CPU sources was entirely non-functional.
                          - Now uses the table-valued sys.dm_exec_describe_first_result_set.
                          - Why it survived: the only QUICKIESTORE test asserts that OMITTING
                            @QuickieExecSql is rejected, so the builder was never reached. New
                            test 33C supplies a stub @QuickieExecSql shaped like sp_QuickieStore
                            output, reaching the builder without installing sp_QuickieStore.
                          - Failure reporting improved: metadata rows are materialised so a
                            batch that cannot be described reports the underlying reason (which
                            names the missing object) instead of only "returned no columns".
                          - New test file: 33_test_v0731.sql
            2026.07.30.1 - #188: Fix post-rebuild row count validation (false data-loss warning)
                          - The check compared the discovery-time record_count from
                            dm_db_index_physical_stats against a post-rebuild count taken in
                            HARDCODED 'SAMPLED' mode, ignoring @ScanMode. Both sides were
                            extrapolations from a sample of pages, and a rebuild changes page
                            density by design, so the estimates diverged routinely. Result: a
                            false "Investigate potential data loss" WARNING after essentially
                            every successful rebuild, on SQL 2019/2022/2025.
                          - Both counts now come from sys.dm_db_partition_stats.row_count via one
                            shared query, captured immediately before and after the rebuild.
                            Maintained metadata: no scan, no sampling, identical methodology on
                            both sides, so a difference means rows actually changed.
                            index_id IN (0,1) covers the heap and the transient clustered form
                            during a CI swap.
                          - Tolerance dropped from (1% + 10 rows) to exact, now that both sides
                            are exact. Severity reduced WARNING -> NOTE and the wording no longer
                            asserts data loss: an ONLINE rebuild permits concurrent DML, so a
                            delta is reported factually with its sign for the operator to judge.
                          - Not fixed here: @ScanMode = 'LIMITED' remains broken independently -
                            discovery fails with error 515 because LIMITED returns NULL for
                            forwarded_record_count while #Heaps declares it NOT NULL.
                          - New test file: 32_test_v0730.sql
            2026.07.29.1 - #186: Remove causal filtered-statistics warning after heap rebuild
                          - Removed the post-rebuild filtered-NCI staleness WARNING. Its only trigger was
                            "heap has >= 1 filtered NCI AND @UpdateStatsAfterRebuild = 0" -- an existence
                            check carrying no staleness signal -- and it contradicted the adjacent #93 note
                            (which correctly states a rebuild leaves statistics unchanged) in the same run.
                          - Documented engine behavior: creating and dropping a clustered index each rebuild
                            ALL rowstore NCIs, and a rowstore index create/rebuild updates that index's
                            statistics by scanning all rows (FULLSCAN-equivalent). A CI swap therefore leaves
                            filtered NCI statistics FRESHER, not staler. On the ALTER TABLE REBUILD paths the
                            NCIs are either rebuilt (same refresh) or untouched (#93's contract holds), so the
                            causal claim is false either way.
                          - filtered_nci_count is still discovered and still populated; it simply no longer
                            drives a runtime recommendation. No result-set columns changed.
                          - Supersedes #163, which expanded this warning to all rebuild paths on the premise
                            #93 had already disproven. Distinct from #180/#183/#184, which concerned the
                            general branch and were closed as stale-source.
                          - New test file: 31_test_v0729.sql (9 tests). New fixture dbo.HeapFiltered
                            (2 filtered NCIs) in 01_setup_test_data.sql -- no prior fixture had a
                            filtered index, so this branch had never been exercised by a test.
                          - Verified cross-version: SQL 2019 (15.0 CU32-GDR) 9/9, SQL 2022 (16.0 CU26)
                            9/9 + 35/35 regression (test 02), SQL 2025 (17.0 CU7) 9/9 + 35/35.
                            Confirmed in stdout that no rebuild emits a filtered-statistics claim.
            2026.06.08.1 - Doc clarity + advisory warnings
                          - #181: @LockTimeoutMs documentation clarified (acquisition wait, NOT hold cap) in
                            param comment, @Help, and RAISERROR wording. Pure doc change.
                          - #179: @PlanCountWarnThreshold integer = 50 parameter added. Per-target advisory
                            RAISERROR when qs_plan_count >= threshold (recompile storm risk before ALTER TABLE
                            REBUILD invalidates cached plans). Logged to @invocation_command when non-default.
                          - #182: Per-target NOTE during execution loop when usage_hint IN (WRITE_HEAVY,
                            WRITE_ONLY) AND @SkipWriteHeavy = 0. Defaults unchanged. @SkipWriteHeavy = 1
                            still excludes write-heavy heaps entirely.
                          - #180, #183, #184: VERIFIED FALSE POSITIVE. @UpdateStatsAfterRebuild has existed
                            since v0302e; ELSE-branch RAISERROR text was already accurate. No code change.
            2026.05.11.7 - Two changes:
                          1. Publish the test suite. The whitelist .gitignore now allows tests SQL
                             files; all 29 .sql test files are visible in the public repo. They use
                             generic placeholders (YourServer, YourPassword) and were audited for
                             credentials, hostnames, IPs, usernames, SSH keys, and personal info.
                             README_TESTING.md and the bash shell test stay local (they contain
                             environment-specific defaults).
                          2. Identify the actual applock holder when the re-entrancy guard fails.
                             When sp_getapplock returns < 0, the proc now queries sys.dm_tran_locks
                             joined to sys.dm_exec_sessions to find the holder and includes that in
                             the error message: SPID, login, program, host, status, open transactions,
                             and idle time. If the holder is sleeping with no open transaction (the
                             common "leftover SSMS window" case), the error message recommends
                             KILL <spid>;. Otherwise it warns the session looks active and suggests
                             verifying before passing @Force = 1.
            2026.05.11.4 - Parallel mode polish (region 19 gate + dead-worker doc + concurrency test)
                          - Region 19 (result-set SELECT + @OutputTable INSERT) gated on
                            @parallel_worker = 0. Workers have empty #Targets by design (they skipped
                            discovery) so they were emitting empty grids and useless @OutputTable INSERTs.
                          - @Help and README now explicitly warn that a KILLed worker leaves its claimed
                            queue row stuck (TableStartTime NOT NULL, TableEndTime NULL); no other worker
                            will re-claim it. Manual cleanup required until Phase B.
                          - New test: tests/29_test_parallel_concurrency.sh - launches N concurrent
                            sqlcmd processes, asserts >=2 distinct SessionIDs claimed rows. The test that
                            would have caught the v0511.2 regression. PASS on SQL 2019/2022/2025.
            2026.05.11.3 - Fix parallel mode: workers now wait for leader's discovery + actually claim
                          - Discovery applock: leader acquires Exclusive on N'sp_HeapDoctor_Discovery'
                            inside the leader-election TRAN (before COMMIT). Workers attempt Shared
                            (2-minute timeout); blocks until leader releases. Leader releases after
                            INSERT INTO dbo.QueueHeapRebuild completes.
                          - Without this gate, workers raced ahead of the leader's discovery, saw
                            an empty queue, and exited immediately - so only the leader ever did work.
                          - "Zero targets, nothing to do" early-exit (region 15) is now bypassed for
                            workers (they have empty #Targets by design, since they skip discovery).
                          - Verified with 4 concurrent sessions + 50 demo heaps: three distinct
                            SessionIDs claimed rows (36 + 15 + 4 = 55), proving actual overlap.
            2026.05.11.2 - Add @HeapsInParallel parameter (queue-based parallel rebuild - Phase A)
                          - Adopts Ola Hallengren's dbo.Queue parent-table pattern (same as sp_StatUpdate);
                            auto-creates child table dbo.QueueHeapRebuild on first parallel run.
                          - Multiple sessions invoking the same EXECUTE share a QueueID. The first session
                            to INSERT into dbo.Queue is the leader and runs discovery; subsequent sessions
                            are workers and skip discovery. Both then consume from the queue.
                          - Atomic claim via UPDATE OUTPUT with ROWLOCK + READPAST so concurrent workers
                            skip locked rows rather than blocking.
                          - Re-entrancy applock bypassed in parallel mode; @PlanOnly = 1 rejected with
                            parallel mode.
                          - Phase B (dead-worker recovery, mop-up discovery, parameter fingerprint
                            conflict detection, orphan row sweep) intentionally deferred.
                          - @Help ADVANCED PARAMETERS block split into 4 RAISERROR sub-blocks to fit
                            under the Linux sqlcmd ~970-char per-RAISERROR output limit.
            2026.05.11.1 - Add @ExcludeDatabases and @ExcludeTables parameters
                          - Dedicated comma-separated exclusion patterns (no - prefix needed in value).
                          - Merged into @Databases / @Tables as -<pattern> entries before parsing,
                            so the existing recursive-CTE include/exclude parsers are reused.
                          - NULL @Databases + @ExcludeDatabases set implies USER_DATABASES.
                          - NULL @Tables + @ExcludeTables set implies % (all tables).
                          - Both logged to CommandLog via @invocation_command (original user input
                            preserved separately from the merged form).
                          - @Help COMMON PARAMETERS RAISERROR split 3-way to fit new params under
                            the Linux sqlcmd ~970-char per-RAISERROR output limit.
            2026.05.11 - Add @IncludeHealthyHeaps parameter
                          - Bypasses both forwarded-record discovery filters (forwarded_record_count > 0
                            AND @MinForwardedPct) so heaps with zero forwarded records are included.
                          - @MinPages / @MaxPages and all safety guards still apply.
                          - Primary use case: force-rebuild a known heap via @Tables scoping.
                          - @invocation_command logs @IncludeHealthyHeaps = 1 to CommandLog when non-default.
                          - @Help COMMON PARAMETERS RAISERROR split into two blocks (after @TopN) so the
                            added param renders under the Linux sqlcmd ~970-char output limit.
            2026.03.23 - Fix @QsRw undeclared variable bug in CpuSource=NONE and QUICKIESTORE paths
            2026.03.11.1 - Fix 6 reopened issues (#153, #160, #163, #164, #167, #168)
                          - #160: ranking_basis splits QS_NO_DATA into QS_DISABLED vs QS_NO_DATA
                          - #163: Filtered NCI stats warning now fires for all rebuild paths (was CI swap only)
                          - #164: FK child stats update no longer gated on ci_drop_failed
                          - #153: LOG_SPACE_INSUFFICIENT message mentions autogrowth not considered
                          - #167: Pre-flight lock check distinguishes sleeping sessions with open transactions
                          - #168: VLF temp table created once before loop (was CREATE/DROP per iteration)
            2026.03.11 - Fix #149: SYSTEM_VERSIONING re-enable failure now halts database targets
                          - #159: Copy-pasteable @ResumeRunID EXECUTE emitted after plan-only runs
            2026.03.09 - 19 remaining issues across 7 batches (v0302k-v0302q)
            2026.03.06 - Apply Erik Darling T-SQL style guide (~850 changes)
            2026.03.04 - Adopt CalVer versioning (YYYY.MM.DD); prior: 1.0.2026.0302j
            2026.03.04 - Security + correctness fixes (#93, #105, #122, #131, #132, #143)
                          - @OutputTable: PARSENAME+QUOTENAME validation prevents SQL injection (#131, #132)
                          - @UpdateStatsAfterRebuild: USE [db] + 2-part name fixes UPDATE STATISTICS (#143)
                          - @GenerateScript: RAISERROR uses %s format to handle % in object names (#122)
                          - Stale stats note: factually accurate message about modification counter (#93)
                          - CI swap guard: add XML index (type 3) and spatial (type 4) to exclusion (#105)
                          - Docs: @Help CI SWAP RESTRICTIONS block -- partitioned heap and temporal history
                            table CI swap blocks now explicitly documented with rationale (#137, #140)
                          - Fix: @GenerateScript @Help note -- corrected to reflect automatic
                            SYSTEM_VERSIONING wrapper generation for temporal targets (#119)
                          - Docs: CommandLog START ExtendedInfo comment -- clarifies included vs. omitted
                            params for future maintainers (#107)
                          - 19 BY_DESIGN GitHub issues closed with explanations
            1.0.2026.0302i - Resumable CI swap + temporal history (#85, #84)
                          - @UseResumable: RESUMABLE = ON for CI swap CREATE INDEX (SQL 2019+, default ON)
                          - Paused operations auto-detected via sys.index_resumable_operations and resumed
                          - @IncludeTemporalHistory: includes temporal history table heaps in discovery
                          - SYSTEM_VERSIONING disable/enable lifecycle wraps rebuild for history tables
                          - CI swap blocked for temporal history tables (REBUILD only)
                          - New column: is_temporal_history
            1.0.2026.0302h - @OutputTable + @GenerateScript (#16, #23)
            1.0.2026.0302g - IO latch wait stats + cold-start ETA (#22, #88)
            1.0.2026.0302f - Observability (#65, #82, #67)
            1.0.2026.0302e - @UpdateStatsAfterRebuild + stale stats NCI message (#19, #91)
            1.0.2026.0302d - @Debug scheduler/memory, @FillFactor, memory-optimized exclusion (#24, #77, #70, #21)
            1.0.2026.0302c - Safety guards + new parameters (#68, #75, #78, #63, #89, #18)
                          - SQL 2017 version check, INSTEAD OF trigger detection, lock_escalation warning
                          - AG failover check, @AllowReplicationRebuild, @CheckPermissionsOnly
            1.0.2026.0302b - Pre-flight safety checks (#74, #79, #20)
                          - FK reference detection, per-rebuild log space pre-flight, tempdb pre-flight warning
            1.0.2026.0302  - Region markers + @Force + LOB TOCTOU + CommandLog schema validation (#25, #33, #71)
            1.0.2026.0227 - CI swap safety guards (#26, #62, #66, #72, #73, #76, #80, #83)
                          - SET XACT_ABORT OFF at proc start (prevents CATCH block skip when caller sets ON)
                          - Computed columns excluded from CandidateKeys CTE (c.is_computed = 0)
                          - Schema-bound view detection: CI swap blocked, falls back to heap rebuild
                          - Indexed view detection: CI swap blocked, falls back to heap rebuild
                          - CDC-tracked tables: CI swap blocked to protect capture instances
                          - Partitioned heap detection: CI swap blocked (partition_count > 1)
                          - Filegroup-aware CI swap: ON [filegroup] clause preserves heap's data_space
                          - Row count validation after rebuild (warns on > 1% + 10 row variance)
                          - New result set columns: partition_count, has_schema_bound_views, has_indexed_views, filegroup_name
                          - HEAP_SCAN_SUMMARY XML and resume mode updated for new columns
                          - Test runner regex fix for PASS/FAIL counting (#14)
            1.0.2026.0226 - GitHub issues #1-3, #7-12: observability, filtering, HEAP_SCAN_SUMMARY enhancements
                          - Full @invocation_command in CommandLog Command column (fixes truncation)
                          - sqlserver_start_time/uptime_hours in result set and HEAP_SCAN_SUMMARY XML
                          - ranking_algo_version column in result set and HEAP_SCAN_SUMMARY XML
                          - @SkipWriteHeavy parameter to exclude write-heavy heaps entirely
                          - @MinDaysSinceRebuild parameter to skip recently-rebuilt heaps
                          - HEAP_SCAN_SUMMARY written even with zero targets for trending
                          - Churn detection warning (>= 5 rebuilds in 90 days)
                          - Per-database breakdown in HEAP_SCAN_SUMMARY (Databases element)
                          - Resume staleness warning + superseded plan-only run detection
            1.0.2026.0225 - Two-phase ranking + plan_hash dedup for QS XML parsing performance
                          - Structural ranking first (forwarded_fetch_count + forwarded_pct), QS enrichment after
                          - QS XML parsing only for top @TopN targets per database (not all heaps)
                          - plan_hash dedup: TRY_CONVERT(xml) once per unique query_plan_hash, fan out to all plan_ids
                          - LIKE pre-filter checks #Targets instead of #Heaps (~8x fewer string scans)
                          - Global sort_order re-rank after enrichment (matches QUICKIESTORE pattern)
                          - Forced plan check uses lightweight LIKE on sys.query_store_plan (no XML)
            1.0.2026.0224 - @Tables parameter and @ResumeRunID (plan-then-execute workflow)
                          - @Tables: Include/exclude specific tables: @Tables = 'dbo.Orders, -dbo.Staging%'
                          - Schema optional: 'Orders' matches any schema, 'dbo.Orders' matches exact
                          - Wildcards (%), exclusions (-), comma-separated (same syntax as @Databases)
                          - Works with @Databases for cross-database table targeting
                          - @ResumeRunID: execute targets from a prior @PlanOnly=1 scan
                          - Skips discovery + QS analysis; uses commands stored in HEAP_SCAN_SUMMARY
                          - HEAP_SCAN_SUMMARY XML enriched with all #Targets columns for resume
                          - HEAP_REBUILD_START includes ResumedFromRunID for audit trail
                          - Version match and obfuscation checks on resume
                          - @Tables and @TopN applied as post-load filters in resume mode
            1.0.2026.0223 - Throughput/ETA improvements
                          - Per-rebuild ExtendedInfo now includes DurationMs and ActualPagesPerSec
                            (enables post-hoc throughput trending from CommandLog)
                          - Live throughput tracking is now unconditional (not gated on @EstimateTime)
                          - Summary always reports TotalPagesRebuilt and AvgPagesPerSec
                          - Live calibration uses per-action-type rates (ONLINE/OFFLINE/CI_SWAP)
                          - Historical estimation shows sample count for confidence assessment
            1.0.2026.0222 - Cross-environment obfuscation workflow
                          - Plan-only runs now store encrypted mapping in HEAP_SCAN_SUMMARY
                            (enables reveal for plan-only analysis without executing rebuilds)
                          - Reveal mode checks both HEAP_REBUILD_START and HEAP_SCAN_SUMMARY
                          - Enhanced @Help with cross-environment workflow guidance
            1.0.2026.0221 - Batch 11: Enhanced logging and impact projections
                          - Suppress ANSI_WARNINGS noise from DMV aggregation in discovery scan
                          - New columns: size_mb, est_space_savings_mb, est_ci_swap_overhead_mb,
                            est_log_mb, days_since_last_rebuild
                          - Plan-only scan logging: HEAP_SCAN_SUMMARY entry in CommandLog when
                            @LogToTable='Y' enables trending without executing rebuilds
                          - Enhanced per-rebuild ExtendedInfo: RecordCount, NciCount, EstSeconds,
                            DaysSinceLastRebuild
            1.0.2026.0220 - Batch 10: Obfuscation/Reveal
                          - @ObfuscateKey: replace real names with 8-char hex pseudonyms in
                            result sets and CommandLog (database, schema, table, index, commands)
                          - @ObfuscateSeed: optional seed for deterministic pseudonyms across
                            environments (same key+seed = same pseudonyms on any server)
                          - @RevealKey + @RevealRunID: decrypt a prior run's mapping from CommandLog
                          - Encrypted mapping stored in HEAP_REBUILD_START or HEAP_SCAN_SUMMARY ExtendedInfo XML
                          - RAISERROR progress messages use pseudonyms when obfuscation is enabled
                          - Uses HASHBYTES('SHA2_256') for pseudonyms, ENCRYPTBYPASSPHRASE for mapping
            1.0.2026.0219d - Batch 9: Polish and documentation
                          - Sub-second duration formatting, error truncation 1000 chars
                          - Version in all ExtendedInfo XML, MAXRECURSION 0, DATALENGTH in CTE
                          - @Help: permissions, time zones, tiered layout with examples
                          - Ledger table exclusion (SQL 2022+), AG sync-commit warning
                          - Backup running check, trending columns from CommandLog history
            1.0.2026.0219c - Batch 8: Medium-priority improvements
                          - Re-entrancy guard (sp_getapplock), RunID correlation in ExtendedInfo
                          - TOCTOU existence check, graph table guard, output parameters
                          - QS LIKE refinement, CI swap forced plan check, TDE detection
                          - #ExecLog temp table, collation-safe JOINs, verify_command column
                          - Azure DTU warning, statistics invalidation warning
            1.0.2026.0219b - Batch 7: Environmental guards and warnings
                          - Replication awareness: replication_hint column
                          - Lock escalation warning for online rebuilds
                          - Leftover temp CI detection and DROP+CREATE resume
                          - Bulk update (BU) lock detection in pre-flight check
                          - RCSI version store pressure warning
                          - Transaction log impact warning for FULL recovery
                          - @ScanThrottleMs parameter for throttled scanning
            1.0.2026.0219 - Batch 6: Critical bug fixes
                          - GETUTCDATE() for uptime calculation (was GETDATE())
                          - RETURN 1 when rebuilds fail so SQL Agent sees failure
                          - Temporal table exclusion via sys.tables.temporal_type
                          - Always Encrypted column exclusion in CI swap key finder
                          - Partitioned heap aggregation: GROUP BY object_id on dm_db_index_physical_stats
                          - Compression preservation: DATA_COMPRESSION carried through CI swap and ALTER TABLE REBUILD
                          - CI swap key byte limit raised from 900 to 1700
            1.0.2026.0218 - LOG10-normalized weighted ranking algorithm
                          - Replaces raw-sum formula with LOG10-normalized scoring:
                            0.4*LOG10(fetch_rate/hr+1) + 0.4*LOG10(cpu+1) + 0.2*LOG10(fwd_pct+1)
                          - Fetch rate normalization via sqlserver_start_time uptime hours
                          - Write-heavy penalty: score * 0.5 for WRITE_HEAVY, * 0.25 for WRITE_ONLY
                          - Structural severity uses fwd_pct alone (not fwd_pct*page_count) to avoid size bias
                          - ranking_score column exposed in result set and ExtendedInfo XML
            1.0.2026.0217e - forwarded_fetch_count in ranking, XE observability
                          - Ranking formula now incorporates forwarded_fetch_count as
                            runtime impact signal alongside CPU and structural severity.
                            Formula: COALESCE(cpu,0) + ISNULL(fwd_fetch,0)/1000 + fwd_pct*pages
                          - XE observability via sp_trace_generateevent
                          - Raises User Configurable:0 events (event_class 82) at rebuild
                            start, success, failure, and run completion
                          - Monitoring tools (SentryOne, DPA, custom XE sessions) can track
                            progress by capturing user_event filtered on 'sp_HeapDoctor%'
                          - Silently skipped if ALTER TRACE permission is not available
            1.0.2026.0217c - @Execute alias, documentation improvements
                          - @Execute nvarchar(1) parameter: Ola Hallengren convention alias
                            for @PlanOnly (Y=execute, N=plan only). Overrides @PlanOnly when set.
                          - README: heap rebuild side effects, Sch-M lock behavior, Linux awareness,
                            @Databases parser simplification note, online-to-offline limitation
            1.0.2026.0217b - Usage pattern detection, scan phase time check, pre-flight lock check
                          - usage_hint column: flags WRITE_ONLY / WRITE_HEAVY heaps via
                            dm_db_index_usage_stats (staging/ETL identification)
                          - Scan phase elapsed check: stops scanning remaining databases
                            when @MaxRunSeconds is exceeded during discovery
                          - Pre-flight active session check: warns when other sessions hold
                            locks on the target table before attempting Sch-M acquisition
            1.0.2026.0217 - Query Store performance snapshot capture
                          - Before-snapshot of QS runtime stats per heap: logical reads,
                            physical reads, duration, executions, plan/query counts
                          - query_hash list per heap for stable before/after tracking
                            (survives plan recompilation and CI_SWAP DDL changes)
                          - Snapshot data persisted in CommandLog ExtendedInfo XML
                          - Works with both QUERY_STORE and QUICKIESTORE CPU sources
            1.0.2026.0216 - Initial release
                          - Query Store CPU ranking via showplan XML object mapping
                          - sp_QuickieStore integration as alternative CPU source
                          - CI swap: auto-detects safe unique NC key, LOB-aware guard
                          - Online/offline rebuild with edition detection
                          - Ola Hallengren @Databases parameter (USER_DATABASES, wildcards,
                            exclusions, comma-separated)
                          - CommandLog logging (HEAP_REBUILD_START/END bracketing,
                            per-rebuild ExtendedInfo XML)
                          - Per-rebuild LOCK_TIMEOUT (prepend/restore pattern)
                          - MAXDOP on all rebuild paths
                          - @MaxRunSeconds time limit with SKIPPED logging
                          - 3-part names on all generated commands
                          - RAISERROR WITH NOWAIT progress throughout
                          - Azure SQL DB / Managed Instance edition detection
                          - XPath filter: Table Scan RelOps only (no false CPU from index seeks)
                          - QS XML pre-filter: LIKE on plan text before TRY_CONVERT(xml)
                          - Mixed ranking: CPU + (forwarded_pct * page_count)
                          - ranking_basis, nci_count columns in output
                          - Post-rebuild verification via dm_db_index_physical_stats
                          - Memory-optimized table and columnstore index guards
                          - @Debug parameter (database list, target details)
                          - @OnlinePreference='ON' warns on offline fallback
                          - Input validation (@LockTimeoutMs, @MaxRunSeconds, @EstimateLookbackDays)
                          - SKIPPED targets logged to CommandLog with ExtendedInfo
                          - CI swap DROP failure handling, lock timeout restore in CATCH blocks
                          - Remediation time estimation via CommandLog history + live calibration

Key Features:
    - CPU-prioritized rebuilds via Query Store showplan XML
    - sp_QuickieStore integration as alternative CPU source
    - CI swap technique with auto key detection + LOB awareness
    - Online rebuild support (Enterprise/Developer edition detection)
    - Ola Hallengren @Databases and @Tables parameters for targeted scanning
    - CommandLog logging with HEAP_REBUILD_START/END bracketing
    - Per-rebuild lock timeout with session restore
    - @MaxRunSeconds time limit (remaining targets logged as SKIPPED)
    - @PlanOnly dry-run mode (default) with target list + command output
    - Remediation time estimation via CommandLog history + live calibration
    - Query Store performance snapshot (logical reads, duration, executions, query_hashes)
      persisted in ExtendedInfo XML for before/after trending

DROP-IN COMPATIBILITY with Ola Hallengren's SQL Server Maintenance Solution:
    https://ola.hallengren.com

    REQUIRED:
      - dbo.CommandLog table in the current database
        (https://ola.hallengren.com/scripts/CommandLog.sql)
        Set @LogToTable = 'N' if you don't have it.

    NOT REQUIRED:
      - dbo.CommandExecute - this proc handles its own command execution

Requirements:
    - SQL Server 2017+ or later (uses STRING_AGG which requires 2017+;
      also uses TRY_CONVERT, IIF, SYSDATETIME, sp_describe_first_result_set)
    - Enterprise or Developer edition for online rebuilds (Standard uses offline)

Limitations:
    - QUICKIESTORE CPU source works for the current database context only.
      Multi-database CPU ranking requires QUERY_STORE (per-database QS queries).
    - SAMPLED mode for dm_db_index_physical_stats: can be slow on databases with
      many tables/indexes. @MinPages helps skip small heaps.
    - CI swap is a trade-off: nonclustered indexes get rebuilt when a clustered
      index is created and again when dropped.
      Use @AllowCiSwap only when you understand the trade-off (the proc guards
      against LOB columns and requires a safe unique key).
    - AG secondary databases are automatically skipped (read-only, cannot rebuild).

===============================================================================
How to use it
===============================================================================

1) Plan-only for the current database (recommended starting point)

EXECUTE dbo.sp_HeapDoctor
    @PlanOnly          = 1;

2) Scan all user databases

EXECUTE dbo.sp_HeapDoctor
    @Databases         = 'USER_DATABASES',
    @PlanOnly          = 1;

3) Specific databases with exclusions

EXECUTE dbo.sp_HeapDoctor
    @Databases         = 'USER_DATABASES, -ReportingArchive',
    @MinPages          = 5000,
    @PlanOnly          = 1;

3b) Target specific tables

EXECUTE dbo.sp_HeapDoctor
    @Tables            = 'dbo.Orders, dbo.OrderDetails',
    @PlanOnly          = 1;

3c) Target tables by pattern, exclude staging

EXECUTE dbo.sp_HeapDoctor
    @Tables            = 'dbo.%, -dbo.Staging%',
    @Databases         = 'USER_DATABASES',
    @PlanOnly          = 1;

3d) Target tables by name only (any schema)

EXECUTE dbo.sp_HeapDoctor
    @Tables            = 'Heap%',
    @PlanOnly          = 1;

4) Execute online rebuilds with lock timeout

EXECUTE dbo.sp_HeapDoctor
    @PlanOnly          = 0,
    @OnlinePreference  = 'AUTO',
    @LockTimeoutMs     = 5000;

5) QuickieStore integration status

The current public sp_QuickieStore cannot be used by this adapter: SQL Server
cannot describe its first result set (error 11528). Use @CpuSource='QUERY_STORE'
until the adapter is updated and tested against the real procedure.

The current sp_QuickieStore call shape uses @top, @sort_order='cpu', and
@format_output=0. Its total CPU column is total_cpu_time_ms. This is reference
information only; it is not a working sp_HeapDoctor invocation.

6) CI-swap when safe unique key exists (Enterprise/Developer only)

EXECUTE dbo.sp_HeapDoctor
    @AllowCiSwap       = 1,
    @PreferCiSwap      = 1,
    @OnlinePreference  = 'AUTO',
    @PlanOnly          = 1;

7) Execute with time limit and parallelism control

EXECUTE dbo.sp_HeapDoctor
    @PlanOnly          = 0,
    @MaxRunSeconds     = 3600,
    @Maxdop            = 2;

8) Skip CPU ranking entirely (just use forwarded_pct)

EXECUTE dbo.sp_HeapDoctor
    @CpuSource         = 'NONE',
    @Databases         = 'USER_DATABASES',
    @PlanOnly          = 1;

9) Execute without CommandLog logging

EXECUTE dbo.sp_HeapDoctor
    @PlanOnly          = 0,
    @LogToTable        = N'N';

10) Execute using Ola Hallengren convention (@Execute = Y/N)

EXECUTE dbo.sp_HeapDoctor
    @Execute           = N'Y',
    @OnlinePreference  = 'AUTO',
    @LockTimeoutMs     = 5000;

11) Query CommandLog for rebuild history

SELECT *
FROM dbo.CommandLog
WHERE CommandType LIKE 'HEAP_REBUILD%'
ORDER BY StartTime DESC;

/* Recent run summaries: */
SELECT CommandType, StartTime, EndTime, ExtendedInfo
FROM dbo.CommandLog
WHERE CommandType IN ('HEAP_REBUILD_START', 'HEAP_REBUILD_END')
ORDER BY StartTime DESC;

===============================================================================
Notes
===============================================================================

@Databases parameter (Ola Hallengren pattern):
  NULL            = current database only
  USER_DATABASES  = all user databases (excludes master, msdb, model, tempdb)
  ALL_DATABASES   = all databases except tempdb (includes master, model, and msdb)
  SYSTEM_DATABASES = master, msdb, model, and distributor databases (excludes tempdb)
  AVAILABILITY_GROUP_DATABASES = databases in AG
  Wildcards:      'Prod%' matches ProdDB, ProdArchive, etc.
  Exclusions:     'USER_DATABASES, -ReportingArchive' = all user DBs except one
  Comma-separated: 'DB1, DB2, DB3'

@Tables parameter (Ola Hallengren pattern):
  NULL            = all tables (no filter)
  schema.table    = specific table: 'dbo.Orders'
  table only      = any schema: 'Orders' (same as '%.Orders')
  Wildcards:      'dbo.Order%' matches dbo.Orders, dbo.OrderDetails, etc.
  Schema wildcard: 'dbo.%' matches all tables in dbo schema
  Exclusions:     'dbo.%, -dbo.Staging%' = all dbo tables except staging
  Comma-separated: 'dbo.T1, dbo.T2, sales.T3'

CI-swap path:
  Creates a temporary clustered index using a safe unique NC key, then drops it.
  This eliminates forwarded records by physically reordering the data. The DROP
  returns the table to heap structure. CI swap will NOT be attempted if:
  - No suitable unique, non-filtered, non-nullable NC index exists
  - The table contains LOB columns (text, ntext, image, xml, MAX types)
    because DROP INDEX WITH (ONLINE = ON) does not support LOB columns.

Lock timeout:
  @LockTimeoutMs is prepended to each rebuild command so the timeout applies
  within the same execution scope as the rebuild. The original session
  @@LOCK_TIMEOUT is restored after each command.

SAMPLED mode:
  The initial heap scan uses dm_db_index_physical_stats with SAMPLED mode
  per database. This can be slow on databases with many tables. @MinPages
  helps skip small tables.

Commands use 3-part names:
  All generated rebuild commands use [DatabaseName].[SchemaName].[TableName]
  so they execute correctly regardless of the session's current database context.

CommandLog (Ola Hallengren pattern):
  When @LogToTable = 'Y' (default) and dbo.CommandLog exists in the current
  database, each rebuild is logged with: DatabaseName, SchemaName, ObjectName,
  Command, CommandType (HEAP_REBUILD_ONLINE / HEAP_REBUILD_OFFLINE /
  CI_SWAP_ONLINE), StartTime, EndTime, ErrorNumber, ErrorMessage, and
  ExtendedInfo XML containing PageCount, SizeMB, ForwardedRecords, ForwardedPct,
  TotalCpuMs. A HEAP_REBUILD_START and HEAP_REBUILD_END entry bracket the
  overall run.
  Create the CommandLog table from: https://ola.hallengren.com/scripts/CommandLog.sql
*/

CREATE OR ALTER PROCEDURE dbo.sp_HeapDoctor
(
    @Help                    bit            = 0, /* 1 = print parameter documentation and return */

    /* Target selection */
    @Databases               nvarchar(max)  = NULL, /* NULL = current DB. Supports: USER_DATABASES, ALL_DATABASES, */
                                                                /* SYSTEM_DATABASES, AVAILABILITY_GROUP_DATABASES, */
                                                                /* wildcards (%), exclusions (-), comma-separated */
    @ExcludeDatabases        nvarchar(max)  = NULL, /* Comma-separated DB patterns to exclude (wildcards OK; no - prefix needed). */
                                                                /* Merged into @Databases as -<pattern> entries. If @Databases is NULL, implies USER_DATABASES. */
    @Tables                  nvarchar(max)  = NULL, /* NULL = all tables. Supports: schema.table, wildcards (%), */
                                                                /* exclusions (-), comma-separated. Schema optional (defaults to %). */
    @ExcludeTables           nvarchar(max)  = NULL, /* Comma-separated schema.table patterns to exclude (no - prefix needed). */
                                                                /* Merged into @Tables as -<pattern> entries. If @Tables is NULL, implies %. */
    @LookbackDays            integer            = 7,
    @TopN                    integer            = 25, /* per database */
    @MinPages                bigint         = 1000,
    @MaxPages                bigint         = NULL, /* NULL = no cap; else only heaps with page_count <= @MaxPages */
    @MinForwardedPct         decimal(6,2)   = 2.00,
    @IncludeHealthyHeaps     bit            = 0, /* 1 = bypass forwarded-record discovery filters (include heaps with 0 forwarded records / below @MinForwardedPct). Use with @Tables to force-rebuild a specific heap. */
    @SkipWriteHeavy          bit            = 0, /* 1 = exclude WRITE_HEAVY and WRITE_ONLY heaps entirely */
    @MinDaysSinceRebuild     integer            = NULL, /* NULL = no filter; skip heaps rebuilt fewer than N days ago */

    /* CPU source */
    @CpuSource               varchar(20)    = 'QUERY_STORE', /* QUERY_STORE | QUICKIESTORE | NONE */
    @QuickieExecSql          nvarchar(max)  = NULL, /* procedure call text when result metadata can be described */
    @QuickiePlanIdColumn     sysname        = N'plan_id', /* column name in Quickie output */
    @QuickieCpuUsColumn      sysname        = N'avg_cpu_time', /* CPU column in describable output; see @QuickieCpuUnit */
    @QuickieCpuUnit          varchar(10)    = 'us', /* us | ms  (unit of @QuickieCpuUsColumn) */

    /* Actions */
    @OnlinePreference        varchar(10)    = 'AUTO', /* AUTO (use edition), ON (require), OFF (force offline) */
    @AllowCiSwap             bit            = 0, /* enable CI swap path at all */
    @PreferCiSwap            bit            = 0, /* if 1, use CI swap when safe key exists + online allowed */

    /* Execution */
    @PlanOnly                bit            = 1, /* 1 = print commands only, 0 = execute */
    @Execute                 nvarchar(1)    = NULL, /* Ola Hallengren convention: Y = execute (@PlanOnly=0), N = plan only (@PlanOnly=1) */
    @Maxdop                  integer            = NULL, /* optional MAXDOP on index ops (NULL = omit) */
    @LockTimeoutMs           integer            = NULL, /* Lock ACQUISITION wait in ms (SET LOCK_TIMEOUT). Does NOT cap lock hold duration. NULL = don't set. */
    @PlanCountWarnThreshold  integer            = 50,   /* RAISERROR advisory when target's qs_plan_count >= threshold (plan cache invalidation impact) */
    @MaxRunSeconds           integer            = NULL, /* when PlanOnly=0, stop after N seconds (NULL = no limit) */
    @ScanThrottleMs          integer            = NULL, /* NULL = no throttle; ms to WAITFOR between database scans */

    /* Logging */
    @LogToTable              nvarchar(1)    = N'Y', /* Y = log to dbo.CommandLog (current DB), N = no logging */

    /* Parallel execution (Phase A) */
    @HeapsInParallel         nvarchar(1)    = N'N', /* Y = queue-based parallel rebuild via dbo.Queue + dbo.QueueHeapRebuild. */
                                                                /* Run the same EXECUTE from multiple sessions/Agent steps. Requires Ola Hallengren's dbo.Queue. */

    /* Output verbosity */
    @Debug                   bit            = 0,

    /* Discovery scan */
    @ScanMode                nvarchar(20)   = N'SAMPLED', /* #135/#189: dm_db_index_physical_stats mode (SAMPLED/DETAILED; LIMITED cannot see forwarded records) */

    /* Throughput estimation */
    @EstimateTime            bit            = 0, /* 1 = show estimated rebuild time per target */
    @EstimateLookbackDays    integer            = 90, /* CommandLog history window for throughput rates */
    @BaselineRebuildMBPerMin integer            = NULL, /* cold-start: MB/min rate when no CommandLog history exists */

    /* Output parameters (for automation; only populated when provided) */
    @TargetsFound            integer            = NULL OUTPUT,
    @Succeeded               integer            = NULL OUTPUT,
    @Failed                  integer            = NULL OUTPUT,
    @Skipped                 integer            = NULL OUTPUT,

    /* Obfuscation (for sharing diagnostic reports externally) */
    @ObfuscateKey            nvarchar(128)  = NULL, /* when provided, replaces real names with pseudonyms in result sets and CommandLog */
    @ObfuscateSeed           nvarchar(128)  = NULL, /* optional seed for cross-environment consistency; NULL = use @RunID (unique per run) */
    @RevealKey               nvarchar(128)  = NULL, /* decrypt a prior obfuscated run's mapping from CommandLog */
    @RevealRunID             uniqueidentifier = NULL, /* required with @RevealKey; RunID from the run to decrypt */

    /* Resume from prior plan-only scan */
    @ResumeRunID             uniqueidentifier = NULL, /* load targets from a prior @PlanOnly=1 HEAP_SCAN_SUMMARY; skips discovery */

    /* Pre-flight */
    @CheckPermissionsOnly    bit            = 0, /* #18: check required permissions and return (no DDL/DML) */

    /* CI swap options */
    @FillFactor              tinyint        = 0, /* #77: fill factor for CI swap CREATE INDEX (0 = server default) */

    /* Post-rebuild */
    @UpdateStatsAfterRebuild bit            = 0, /* #19: run UPDATE STATISTICS WITH FULLSCAN after each rebuild */

    /* Safety */
    @AllowReplicationRebuild bit            = 0, /* #89: opt-in for published heaps (default: skip) */
    @Force                   bit            = 0, /* bypass re-entrancy guard (use when prior run was KILLed and applock is orphaned) */

    /* Output */
    @OutputTable             nvarchar(256)  = NULL, /* #16: persist results to a table (e.g. 'dbo.HeapDoctorHistory') */
    @GenerateScript          bit            = 0, /* #23: output executable T-SQL script per target */

    /* Temporal */
    @IncludeTemporalHistory  bit            = 0, /* #84: include temporal history heaps in discovery */

    /* Resumable */
    @UseResumable            bit            = 1, /* #85: use RESUMABLE = ON for CI swap (SQL 2019+, default ON) */

    /*
    #203: a machine-readable verdict. @Failed alone is not one -- a run can be
    incomplete while @Failed = 0: discovery blocked (#199), heaps filtered out
    (#198), or a CI swap whose DROP left a table clustered (#187, which even
    advances the success count). Priority: ERROR > WARNING > SUCCESS.

    Appended at the END of the parameter list on purpose. Inserting them beside
    the other OUTPUT parameters would shift every positional argument after that
    point and silently break callers that pass arguments by position.
    */
    @Status                  varchar(10)    = NULL OUTPUT, /* SUCCESS | WARNING | ERROR */
    @StatusMessage           nvarchar(1000) = NULL OUTPUT, /* names the most severe condition, with counts */
    @WaitAtLowPriorityMaxDuration integer = NULL,         /* #235: low-priority lock wait duration in minutes */
    @WaitAtLowPriorityAbortAfterWait nvarchar(10) = NULL, /* #235: NONE, SELF, or BLOCKERS */
    @AllowDisabledIndexRebuild bit = 0 /* #239: opt-in to rebuild heaps with disabled nonclustered indexes */
)
/*#endregion 00-HEADER */

/*#region 01-PREAMBLE /* SET options, version constants, state variables */ */
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT OFF; /* Ensure CATCH blocks execute even if caller set XACT_ABORT ON (#66) */

    /*
    Reject execution while the caller owns a transaction or implicit mode is
    on.  This guard uses raw arguments before execution mode normalization.
    */
    IF ISNULL(@Help, 0) = 0
    AND @RevealKey IS NULL
    AND ISNULL(@CheckPermissionsOnly, 0) = 0
    AND ISNULL(@GenerateScript, 0) = 0
    AND
    (
        (@Execute IS NULL AND ISNULL(@PlanOnly, 1) = 0)
        OR UPPER(@Execute) = N'Y'
    )
    AND
    (
        @@TRANCOUNT > 0
        OR (@@OPTIONS & 2) = 2
    )
    BEGIN
        RAISERROR(N'sp_HeapDoctor cannot execute while a caller transaction is active or IMPLICIT_TRANSACTIONS is ON, or inside INSERT...EXEC. Use @PlanOnly=1 to capture the result set with INSERT...EXEC.', 16, 1);
        RETURN;
    END

    DECLARE @Version nvarchar(20) = N'2026.12.16.2';
    /* Ranking algorithm version: increment only when the ranking formula changes, not on every proc release. */
    /* v1 = LOG10-normalized weighted (0.4*fetch_rate + 0.4*cpu + 0.2*fwd_pct) * write_penalty. Since 2026.0218. */
    DECLARE @RankingAlgoVersion nvarchar(10) = N'v1';
    DECLARE @RunID uniqueidentifier = NEWID();

    /* Obfuscation state */
    DECLARE @obfuscate      bit            = CASE WHEN @ObfuscateKey IS NOT NULL THEN 1 ELSE 0 END;
    DECLARE @passphrase     nvarchar(max)  = NULL;
    DECLARE @effective_seed nvarchar(128)  = NULL;
    DECLARE @logged_invocation_command nvarchar(max) = NULL;
    DECLARE @obfuscated_database_name sysname = NULL;
    DECLARE @WaitAtLowPriorityClause nvarchar(200) = N'';
    DECLARE @WaitAtLowPriorityCreateClause nvarchar(200) = N'';

    /* Reproducible invocation command for CommandLog (built after input validation) */
    DECLARE @invocation_command nvarchar(max) = NULL;

    /* #209: chunked @Debug dump of dynamic SQL (see the loop before each sp_executesql) */
    DECLARE @dbg_len   bigint,
            @dbg_pos   bigint,
            @dbg_chunk nvarchar(2000);

    /*
    #207: default every bit parameter when a caller passes NULL -- an
    uninitialized bit variable, most often. Every downstream test is "= 0" or
    "= 1", and NULL satisfies neither: both branches are UNKNOWN and the guard
    simply does not fire. Today the guards happen to be written so that NULL
    falls to the safe side (IF @PlanOnly = 0 skips execution), but that is
    accidental -- one future "IF @PlanOnly = 1 ... ELSE <execute>" would arm it
    silently, and the symptom is rebuilding when the caller believed it was
    planning.

    This block must run HERE, ahead of every consumer: @Help is read in the
    very next region, @CheckPermissionsOnly and the @Execute alias mapping read
    @PlanOnly during validation, and @Debug gates output everywhere. Each
    ISNULL mirrors the parameter's declared default (@PlanOnly and
    @UseResumable default to 1, everything else to 0), so NULL always means
    "the default", never "whichever branch the IF was not guarding".

    @Execute is deliberately NOT defaulted: NULL there means "not specified,
    defer to @PlanOnly", and collapsing it would erase that distinction.

    Convention from Erik Darling's sp_IndexCleanup, which defaults its bit
    parameters immediately after the version check for exactly this reason.
    */
    SELECT
        @Help                     = ISNULL(@Help, 0),
        @IncludeHealthyHeaps      = ISNULL(@IncludeHealthyHeaps, 0),
        @SkipWriteHeavy           = ISNULL(@SkipWriteHeavy, 0),
        @AllowCiSwap              = ISNULL(@AllowCiSwap, 0),
        @PreferCiSwap             = ISNULL(@PreferCiSwap, 0),
        @PlanOnly                 = ISNULL(@PlanOnly, 1),
        @Debug                    = ISNULL(@Debug, 0),
        @EstimateTime             = ISNULL(@EstimateTime, 0),
        @CheckPermissionsOnly     = ISNULL(@CheckPermissionsOnly, 0),
        @UpdateStatsAfterRebuild  = ISNULL(@UpdateStatsAfterRebuild, 0),
        @AllowReplicationRebuild  = ISNULL(@AllowReplicationRebuild, 0),
        @AllowDisabledIndexRebuild = ISNULL(@AllowDisabledIndexRebuild, 0),
        @Force                    = ISNULL(@Force, 0),
        @GenerateScript           = ISNULL(@GenerateScript, 0),
        @IncludeTemporalHistory   = ISNULL(@IncludeTemporalHistory, 0),
        @UseResumable             = ISNULL(@UseResumable, 1),
        @LogToTable               = ISNULL(@LogToTable, N'Y'),
        @HeapsInParallel          = ISNULL(@HeapsInParallel, N'N');

/*#endregion 01-PREAMBLE */

/*#region 02-HELP /* @Help parameter documentation output */ */
    /*-------------------------------------------------------------------------- */
    /* @Help: print parameter documentation and return */
    /*-------------------------------------------------------------------------- */
    IF @Help = 1
    BEGIN
        RAISERROR(N'
sp_HeapDoctor v%s

Find heaps with forwarded records, rank by CPU impact, rebuild.

COMMON PARAMETERS:
  @Help              bit     = 0       Print this help and return.
  @Databases         nvarchar(max) = NULL  NULL=current DB. USER_DATABASES, ALL_DATABASES,
                                        SYSTEM_DATABASES, AVAILABILITY_GROUP_DATABASES,
                                        wildcards (%%), exclusions (-), comma-separated.
                                        Databases with different collations are supported.
  @ExcludeDatabases  nvarchar(max) = NULL  Patterns to exclude (no - prefix). Combines with @Databases;
                                        implies USER_DATABASES when @Databases is NULL.
', 10, 1, @Version) WITH NOWAIT;

        RAISERROR(N'  @Tables            nvarchar(max) = NULL  NULL=all tables. schema.table format,
                                        wildcards (%%), exclusions (-), comma-separated.
                                        Schema optional (omit = any schema).
  @ExcludeTables     nvarchar(max) = NULL  Patterns to exclude (no - prefix). Combines with @Tables;
                                        implies all tables when @Tables is NULL.
  @PlanOnly          bit     = 1       1=print commands only, 0=execute.
  @Execute           nvarchar(1) = NULL  Ola convention: Y=execute, N=plan only. Overrides @PlanOnly.
  Real execution is refused inside INSERT...EXEC. That pattern opens a transaction.
  Use @PlanOnly=1 to capture the result set with INSERT...EXEC.
  @TopN              integer     = 25      Max targets per database; NULL = no limit.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'  @MinPages          bigint  = 1000    Discovery filter: heaps below this page count are excluded.
  @MinForwardedPct   decimal = 2.00    Min forwarded %% (= forwarded_records / total_rows * 100).
                                        Applied to a SAMPLED estimate by default, so a borderline heap
                                        can be excluded by sampling error. Excluded counts are reported
                                        per database; use @ScanMode = DETAILED to confirm one.
  @IncludeHealthyHeaps bit  = 0       1=bypass forwarded-record filters; include heaps with 0 forwarded
                                        records. Combine with @Tables to force-rebuild a specific heap.
  @SkipWriteHeavy    bit     = 0       1=exclude WRITE_HEAVY and WRITE_ONLY heaps entirely.
  @MinDaysSinceRebuild integer   = NULL    Skip heaps rebuilt fewer than N days ago (requires CommandLog).
  @LogToTable        nvarchar(1) = Y   Y=log to dbo.CommandLog, N=no logging.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'ADVANCED PARAMETERS:
  @CpuSource         varchar = QUERY_STORE  QUERY_STORE | QUICKIESTORE | NONE.
                                        Forced Query Store plans block CI swap for every source.
  @LookbackDays      integer     = 7       Query Store lookback window in days.
  @MaxPages          bigint  = NULL    Skip heaps larger than this (NULL=no cap).
  @OnlinePreference  varchar = AUTO     AUTO | ON (require) | OFF (force offline)
  @AllowCiSwap       bit     = 0       Allow CI swap rebuild path.
  @PreferCiSwap      bit     = 0       Prefer CI swap when a supported key of at most 900 bytes exists.
  @FillFactor        tinyint = 0       Fill factor for CI swap CREATE INDEX (0=server default, 1-100).
  @Maxdop            integer     = NULL    MAXDOP on index ops (NULL=omit, 0=unlimited).
  @LockTimeoutMs     integer     = NULL    Lock ACQUISITION wait per rebuild in ms -- caps the wait to OBTAIN Sch-M, NOT how long the rebuild holds it. NULL=don''t set.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'  @PlanCountWarnThreshold integer = 50   Warn before rebuild if target''s qs_plan_count >= N (recompile storm risk).
  @MaxRunSeconds     integer     = NULL    Stop after N seconds (NULL=no limit).
  @ScanThrottleMs    integer     = NULL    Wait ms between database scans (0-60000, NULL=off).
  @Debug             bit     = 0       Extra diagnostic output.
  @ScanMode          nvarchar(20) = N''SAMPLED'' Discovery scan mode for dm_db_index_physical_stats.
                                        SAMPLED: ~1%% of pages (fast, estimates) -- but ONLY for heaps
                                        of 10,000+ pages. Below that SQL Server silently runs DETAILED
                                        instead (#206), so small heaps get exact counts and a full scan
                                        whether you asked or not. avg_frag_pct is NULL for heaps at or
                                        above 10,000 pages under SAMPLED.
                                        DETAILED: all pages (accurate, slower on large databases).
                                        LIMITED is NOT supported: it cannot see forwarded records (#189).
  @EstimateTime      bit     = 0       Show estimated rebuild time per target.
  @EstimateLookbackDays integer  = 90      CommandLog history window for throughput rates.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'LOW-PRIORITY SCHEMA-LOCK WAIT:
  @WaitAtLowPriorityMaxDuration integer = NULL  Maximum low-priority wait, in minutes (1-10080).
  @WaitAtLowPriorityAbortAfterWait nvarchar(10) = NULL  NONE, SELF, or BLOCKERS.
  Supply both parameters or neither. Applies to online ALTER TABLE REBUILD on SQL Server 2014+.
  CI-swap CREATE INDEX uses this option on SQL Server 2022+; the CI-swap DROP has no low-priority option.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'QUERY STORE CPU ATTRIBUTION:
  Table Scan and RID Lookup objects are matched by database, schema, and table.
  Query Store reports whole-plan CPU, attributed to each matched heap.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'  @BaselineRebuildMBPerMin integer = NULL  Cold-start: assumed MB/min when no CommandLog history
                                        exists. Typical range 100-2000 (SSD vs HDD).
  @UpdateStatsAfterRebuild bit = 0    Run UPDATE STATISTICS WITH FULLSCAN after each rebuild.
  @CheckPermissionsOnly bit  = 0       Check required permissions for the selected databases and return.
                                        Uses @Databases and @ExcludeDatabases; warns when none match.
  @AllowReplicationRebuild bit = 0    Published heaps skipped unless 1 (replication log flood risk).
  @AllowDisabledIndexRebuild bit = 0  Heaps with disabled nonclustered indexes are skipped unless 1.
                                    Rebuilding can re-enable these indexes.
  @Force             bit     = 0       Bypass re-entrancy guard (orphaned applock from KILLed run).
', 10, 1) WITH NOWAIT;

        RAISERROR(N'  @OutputTable       nvarchar(256) = NULL  Persist results to a table (auto-created if missing).
                                        e.g. dbo.HeapDoctorHistory. Includes RunID + CapturedAt.
  @GenerateScript    bit     = 0       Output executable T-SQL script (implies @PlanOnly=1).
                                        Temporal history targets include SYSTEM_VERSIONING
                                        disable/enable wrappers automatically (Steps 1/2/3).
  @IncludeTemporalHistory bit = 0      Include temporal history table heaps in discovery.
                                        Rebuild requires SYSTEM_VERSIONING disable/enable on parent.
                                        CI swap is blocked for history tables (REBUILD only).
', 10, 1) WITH NOWAIT;

        RAISERROR(N'  @UseResumable      bit     = 1       RESUMABLE = ON for CI swap CREATE INDEX (SQL 2019+).
                                        Paused ops auto-resumed on next run.
  @HeapsInParallel   nvarchar(1) = N    Y = queue-based parallel rebuild. Run same EXECUTE from N
                                        sessions/Agent steps. Leader populates dbo.QueueHeapRebuild,
                                        workers consume. Requires Ola Hallengren''s dbo.Queue.
                                        Sessions with the same parameters join an active queue;
                                        a completed invocation starts a fresh queue on the next run.
                                        If a worker is KILLed mid-rebuild, another worker reclaims
                                        its row after the claiming session ends. Live claims are
                                        never stolen. Recovered work is reported as incomplete.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'PARALLEL MODE:
  @HeapsInParallel = N''Y'' claims queue rows atomically with UPDLOCK and skips locked rows.
  A worker retries if unclaimed queue rows still exist but are temporarily locked.
  A worker exits after the queue has no unclaimed rows and no abandoned claim to recover.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'
QUICKIESTORE PARAMETERS:
  The current public sp_QuickieStore is not supported by this adapter: SQL Server cannot
  describe its first result set (error 11528). Use @CpuSource = QUERY_STORE instead.
  Reference call uses @top, @sort_order = cpu, @format_output = 0; total_cpu_time_ms is milliseconds.
  @QuickieExecSql    nvarchar(max) = NULL   EXECUTE statement for a procedure with describable output.
  @QuickiePlanIdColumn sysname = plan_id    Column name in Quickie output.
  @QuickieCpuUsColumn  sysname = avg_cpu_time  CPU column in Quickie output; choose a numeric column.
  @QuickieCpuUnit    varchar = us       Unit of CPU column: us | ms

OBFUSCATION PARAMETERS:
  @ObfuscateKey      nvarchar(128) = NULL   Replace real names with 8-char hex pseudonyms.
  @ObfuscateSeed     nvarchar(128) = NULL   Optional seed for cross-environment consistency.
                                            Same key+seed on different servers = same pseudonyms.
  When obfuscation is enabled, progress messages use pseudonyms. The logged invocation
  retains non-sensitive options while masking database/table filters, output table,
  passphrase, and seed.
  @RevealKey         nvarchar(128) = NULL   Decrypt a prior run''s mapping from CommandLog.
  @RevealRunID       uniqueidentifier = NULL  Required with @RevealKey.

  Cross-environment workflow:
    1. Run with @ObfuscateKey (+ @ObfuscateSeed for multi-server). Note the RunID.
    2. Copy obfuscated result set to analysis machine. All metrics are real; names are pseudonyms.
    3. To decode: EXECUTE sp_HeapDoctor @RevealKey=N''<key>'', @RevealRunID=N''<RunID>'';
  Plan-only runs store mapping in HEAP_SCAN_SUMMARY when @LogToTable=''Y'' (default).

RESUME PARAMETER:
  @ResumeRunID       uniqueidentifier = NULL  Load targets from a prior @PlanOnly=1 scan.
                                              Skips discovery + QS analysis. Uses stored commands.

  Plan-then-execute workflow:
    1. Run with @PlanOnly=1 (default). Note the RunID from output.
    2. Review targets. When ready, execute the same targets:
       EXECUTE sp_HeapDoctor @ResumeRunID=N''<RunID>'', @PlanOnly=0;
  Requires @LogToTable=''Y'' (default) on the plan-only run.
  @Databases and @CpuSource are ignored in resume mode.
  @Tables and @TopN are applied as post-load filters (select a subset to execute).
  Execution params (@MaxRunSeconds, @LockTimeoutMs) are honored.
  Cannot resume obfuscated scans. Version must match.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'EXAMPLES:
  EXECUTE sp_HeapDoctor;
  EXECUTE sp_HeapDoctor @Databases = N''USER_DATABASES'', @PlanOnly = 0;
  EXECUTE sp_HeapDoctor @Databases = N''USER_DATABASES'', @Execute = N''Y'';
  EXECUTE sp_HeapDoctor @Tables = N''dbo.Orders, dbo.OrderDetails'';
  EXECUTE sp_HeapDoctor @Tables = N''dbo.%%, -dbo.Staging%%'';
  EXECUTE sp_HeapDoctor @Tables = N''Heap%%'', @Databases = N''USER_DATABASES'';
  EXECUTE sp_HeapDoctor @ObfuscateKey = N''MySecretKey'';
  EXECUTE sp_HeapDoctor @RevealKey = N''MyKey'', @RevealRunID = N''<RunID-from-output>'';
  /* Plan-then-execute: */
  EXECUTE sp_HeapDoctor @Databases = N''MyDB''; /* plan-only, note RunID */
  EXECUTE sp_HeapDoctor @ResumeRunID = N''<RunID>'', @PlanOnly = 0;
  /* Resume a subset: */
  EXECUTE sp_HeapDoctor @ResumeRunID = N''<RunID>'', @Tables = N''dbo.Orders'', @PlanOnly = 0;

WRITE-HEAVY HEAPS:
  Heaps flagged as WRITE_HEAVY or WRITE_ONLY have more updates than reads. Forwarded
  records will recur quickly after a rebuild because the same update patterns that
  caused the problem will recreate it. The cumulative penalties of doing nothing:
    - I/O amplification: every forwarded fetch is an extra page read per scan
    - Buffer pool waste: forwarding stubs and scattered rows consume more memory
    - Space bloat: original pages retain stubs; the heap grows beyond what data needs
  The best fix is adding a clustered index, which eliminates forwarded records permanently.
  When a CI is not possible (vendor schema, LOB-heavy tables), rebuild periodically on a
  less aggressive schedule. Use @SkipWriteHeavy=1 to focus maintenance windows on heaps
  where rebuilds last longer, then run a separate pass for write-heavy heaps less often.
  The churn warning (>= 5 rebuilds in 90 days) flags heaps that need a CI, not more rebuilds.
  Use @MinDaysSinceRebuild to prevent wasteful back-to-back rebuilds on churning heaps.
', 10, 1) WITH NOWAIT;

        RAISERROR(N'CI SWAP LOCKING:
  Sch-M locks acquired during CI swap block ALL readers, including NOLOCK/READ UNCOMMITTED.
  Applications that rely on NOLOCK for non-blocking reads will queue during CI swap.
  Tables with lock_escalation=TABLE compound this risk. Use @LockTimeoutMs to limit wait.

CI SWAP RESTRICTIONS:
  The following table types are blocked from CI swap and fall back to HEAP_REBUILD:
  - Partitioned heaps (partition_count > 1): creating a CI on a partitioned heap requires
    a matching partition scheme and function. sp_HeapDoctor cannot resolve this dependency
    automatically. Use ALTER TABLE ... REBUILD instead and manage partitioning separately.
  - Temporal history tables (is_temporal_history = 1): SYSTEM_VERSIONING prevents DDL on
    the history table while versioning is active. sp_HeapDoctor disables SYSTEM_VERSIONING,
    performs HEAP_REBUILD, then re-enables it. CI swap is not used for history tables.
  - Tables with LOB columns, schema-bound views, indexed views, CDC tracking, or forced plans.
  The result set columns partition_count and is_temporal_history indicate these conditions.
  FK REFERENCES: CI swap changes row locators in FK child tables from RID to CI key (and back).
  Only same-database FK constraints (sys.foreign_keys) are detected. Cross-database FKs enforced
  via triggers, synonyms, or application logic are invisible to sp_HeapDoctor. (#110)

DISCOVERY FILTERS:
  @MinPages, @MinForwardedPct, and @TopN are discovery-time filters. Heaps that do not
  meet these thresholds are excluded from results entirely, even in @PlanOnly mode.
  Set @MinPages=0, @MinForwardedPct=0 for a complete audit of all heaps.
  @IncludeHealthyHeaps=1 bypasses BOTH forwarded filters (forwarded_record_count > 0
  and @MinForwardedPct) so heaps with zero forwarded records are included. @MinPages and
  @MaxPages still apply. Typical use: force-rebuild a known heap via @Tables. Without
  @Tables scoping, a server-wide run with @IncludeHealthyHeaps=1 will queue every heap
  in the instance; ranking_score collapses toward 0 so sort_order reflects little signal.
  forwarded_pct formula: forwarded_record_count / record_count * 100. The denominator
  is total rows (record_count), not pages. forwarded_record_count counts pointer stubs
  on original pages (one per forwarded row). Example: 1M rows, 50K forwarded = 5.0%%.
  @TopN + CI SWAP: @TopN selects top-N targets by ranking score before action assignment.
  A lower-ranked CI swap candidate (more efficient fix) may be excluded while a higher-ranked
  heap rebuild is included. To ensure CI swap targets are evaluated, use @TopN=NULL or a
  larger value when @AllowCiSwap=1. (#142)

SCOPE:
  Operates within the current SQL Server instance. Linked server tables are out of scope.
  Cross-database heaps are discovered when their database is included in @Databases.
  For multi-instance environments, run sp_HeapDoctor on each instance separately.

MONITORING:
  sp_HeapDoctor emits sp_trace_generateevent (event class 82) per rebuild. SQL Trace
  is deprecated in SQL 2022+. For Extended Events monitoring, see the XE session in
  tools/sp_HeapDoctor_XE_Session.sql. Intra-rebuild progress is not possible for
  atomic DDL operations (ALTER TABLE REBUILD is a single call that returns on completion).

REQUIREMENTS: SQL Server 2017+ (STRING_AGG). Enterprise/Developer for ONLINE.
COMMANDLOG:   dbo.CommandLog (Ola Hallengren). https://ola.hallengren.com/scripts/CommandLog.sql
PERMISSIONS:  VIEW DATABASE STATE, ALTER on target tables, INSERT on dbo.CommandLog,
              ALTER TRACE (optional, for sp_trace_generateevent observability).
TIME ZONES:   CommandLog = local (SYSDATETIME). QS snapshots = UTC (SYSUTCDATETIME).
', 10, 1) WITH NOWAIT;
        /*
        #204: informational modes return cleanly without doing work, so the
        OUTPUT parameters must say "nothing", not NULL. Left NULL, a scripted
        caller cannot tell this from a run that never happened.
        */
        SET @TargetsFound = 0;
        SET @Succeeded    = 0;
        SET @Failed       = 0;
        SET @Skipped      = 0;
        SET @Status       = 'SUCCESS';
        SET @StatusMessage = N'Informational mode: no scan or rebuild was performed.';

        RETURN;
    END

/*#endregion 02-HELP */

/*#region 03-REVEAL /* @RevealKey short-circuit decryption */ */
    /*-------------------------------------------------------------------------- */
    /* @RevealKey: decrypt obfuscated mapping from a prior run's CommandLog */
    /* Short-circuits before re-entrancy guard (read-only, should not block). */
    /*-------------------------------------------------------------------------- */
    IF @RevealKey IS NOT NULL
    BEGIN
        DECLARE @Msg_reveal nvarchar(4000);

        /* @RevealRunID is required */
        IF @RevealRunID IS NULL
        BEGIN
            RAISERROR(N'@RevealKey requires @RevealRunID. Provide the RunID from the obfuscated run.', 16, 1);
            RETURN;
        END

        /* Cannot combine with @ObfuscateKey */
        IF @ObfuscateKey IS NOT NULL
        BEGIN
            RAISERROR(N'@RevealKey and @ObfuscateKey cannot be used together. Choose one mode.', 16, 1);
            RETURN;
        END

        /* CommandLog must exist */
        IF NOT EXISTS (
            SELECT 1 FROM sys.objects o
            JOIN sys.schemas s ON s.schema_id = o.schema_id
            WHERE o.type = N'U' AND s.name = N'dbo' AND o.name = N'CommandLog'
        )
        BEGIN
            RAISERROR(N'@RevealKey requires dbo.CommandLog. The encrypted mapping is stored there.', 16, 1);
            RETURN;
        END

        /* Retrieve the encrypted mapping - check HEAP_REBUILD_START first (exec), then HEAP_SCAN_SUMMARY (plan-only) */
        DECLARE @reveal_xml xml;
        DECLARE @reveal_source nvarchar(30);

        /* 1. Try HEAP_REBUILD_START (execution-mode runs) */
        SELECT TOP (1) @reveal_xml = ExtendedInfo, @reveal_source = N'HEAP_REBUILD_START'
        FROM dbo.CommandLog
        WHERE CommandType = N'HEAP_REBUILD_START'
          AND ExtendedInfo.exist(N'/Parameters/RunID[text()=sql:variable("@RevealRunID")]') = 1
        ORDER BY ID DESC;

        /* 2. Fall back to HEAP_SCAN_SUMMARY (plan-only runs) */
        IF @reveal_xml IS NULL
        BEGIN
            SELECT TOP (1) @reveal_xml = ExtendedInfo, @reveal_source = N'HEAP_SCAN_SUMMARY'
            FROM dbo.CommandLog
            WHERE CommandType = N'HEAP_SCAN_SUMMARY'
              AND ExtendedInfo.exist(N'/ScanSummary/RunID[text()=sql:variable("@RevealRunID")]') = 1
            ORDER BY ID DESC;
        END

        /* A temporal recovery breadcrumb can carry the encrypted recovery DDL when no run summary was stored. */
        IF @reveal_xml IS NULL
        BEGIN
            SELECT TOP (1) @reveal_xml = ExtendedInfo, @reveal_source = N'HEAP_TEMPORAL_VERSIONING_DISABLED'
            FROM dbo.CommandLog
            WHERE CommandType = N'HEAP_TEMPORAL_VERSIONING_DISABLED'
              AND ExtendedInfo.exist(N'/ExtendedInfo/RunID[text()=sql:variable("@RevealRunID")]') = 1
            ORDER BY ID DESC;
        END

        IF @reveal_xml IS NULL
        BEGIN
            SET @Msg_reveal = N'No obfuscated run found for RunID ' + CONVERT(nvarchar(36), @RevealRunID)
                            + N'. Verify the RunID and that the run used @ObfuscateKey.';
            RAISERROR(@Msg_reveal, 16, 1);
            RETURN;
        END

        /* Read the hex-encoded encrypted mapping (XPath depends on source) */
        DECLARE @hex_mapping nvarchar(max);
        DECLARE @stored_seed nvarchar(128);

        IF @reveal_source = N'HEAP_REBUILD_START'
        BEGIN
            SET @hex_mapping = @reveal_xml.value(N'(/Parameters/ObfuscatedMappingHex)[1]', N'nvarchar(max)');
            SET @stored_seed = @reveal_xml.value(N'(/Parameters/ObfuscateSeed)[1]', N'nvarchar(128)');
        END
        ELSE IF @reveal_source = N'HEAP_TEMPORAL_VERSIONING_DISABLED'
        BEGIN
            DECLARE @temporal_recovery_hex nvarchar(max) =
                @reveal_xml.value(N'(/ExtendedInfo/RecoveryDdlHex)[1]', N'nvarchar(max)');
            SET @stored_seed = @reveal_xml.value(N'(/ExtendedInfo/ObfuscateSeed)[1]', N'nvarchar(128)');
            DECLARE @temporal_reveal_passphrase nvarchar(max) =
                @RevealKey + ISNULL(@stored_seed, CONVERT(nvarchar(36), @RevealRunID));
            DECLARE @temporal_recovery_bytes varbinary(max) = DECRYPTBYPASSPHRASE
            (
                @temporal_reveal_passphrase,
                CONVERT(varbinary(max), @temporal_recovery_hex, 2)
            );

            IF @temporal_recovery_bytes IS NULL
            BEGIN
                RAISERROR(N'Temporal recovery DDL decryption failed. The @RevealKey may not match this RunID.', 16, 1);
                RETURN;
            END

            SELECT @RevealRunID AS RunID,
                   CONVERT(nvarchar(max), @temporal_recovery_bytes) AS RecoveryDDL;
            SET @TargetsFound = 0;
            SET @Succeeded = 0;
            SET @Failed = 0;
            SET @Skipped = 0;
            SET @Status = 'SUCCESS';
            SET @StatusMessage = N'Temporal recovery DDL was decrypted.';
            RETURN;
        END
        ELSE
        BEGIN
            SET @hex_mapping = @reveal_xml.value(N'(/ScanSummary/ObfuscatedMappingHex)[1]', N'nvarchar(max)');
            SET @stored_seed = @reveal_xml.value(N'(/ScanSummary/ObfuscateSeed)[1]', N'nvarchar(128)');
        END

        IF @hex_mapping IS NULL
        BEGIN
            RAISERROR(N'RunID found but no encrypted mapping stored. The run may not have used @ObfuscateKey, or @LogToTable was N.', 16, 1);
            RETURN;
        END

        /* If no stored seed, the original run used @RunID as seed */
        DECLARE @reveal_passphrase nvarchar(max) = @RevealKey + ISNULL(@stored_seed, CONVERT(nvarchar(36), @RevealRunID));

        /* New mappings use independently encrypted byte chunks so each passphrase
           input stays below ENCRYPTBYPASSPHRASE's 8,000-byte limit. Keep reading
           the original single-blob format for runs written by older versions. */
        DECLARE @encrypted_blob varbinary(max) = CONVERT(varbinary(max), @hex_mapping, 2);
        DECLARE @chunk_marker varbinary(12) = CONVERT(varbinary(12), N'HDOM2:');
        DECLARE @decrypted_bytes varbinary(max);

        IF SUBSTRING(@encrypted_blob, 1, DATALENGTH(@chunk_marker)) = @chunk_marker
        BEGIN
            DECLARE @chunk_envelope xml = TRY_CONVERT(xml, CONVERT(nvarchar(max),
                SUBSTRING(@encrypted_blob, DATALENGTH(@chunk_marker) + 1,
                    DATALENGTH(@encrypted_blob) - DATALENGTH(@chunk_marker))));
            IF @chunk_envelope IS NULL
            BEGIN
                RAISERROR(N'Encrypted mapping chunk envelope is invalid.', 16, 1);
                RETURN;
            END

            SET @decrypted_bytes = 0x;
            DECLARE @chunk_hex nvarchar(max), @chunk_bytes varbinary(max), @chunk_sequence int;
            DECLARE mapping_chunks CURSOR LOCAL FAST_FORWARD FOR
                SELECT c.value(N'(@Sequence)[1]', N'int'),
                       c.value(N'(text())[1]', N'nvarchar(max)')
                FROM @chunk_envelope.nodes(N'/EncryptedMapping/Chunk') AS chunks(c)
                ORDER BY c.value(N'(@Sequence)[1]', N'int');
            OPEN mapping_chunks;
            FETCH NEXT FROM mapping_chunks INTO @chunk_sequence, @chunk_hex;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @chunk_bytes = DECRYPTBYPASSPHRASE
                    (@reveal_passphrase, CONVERT(varbinary(max), @chunk_hex, 2));
                IF @chunk_bytes IS NULL
                BEGIN
                    CLOSE mapping_chunks;
                    DEALLOCATE mapping_chunks;
                    RAISERROR(N'Encrypted mapping chunk decryption failed. The @RevealKey may not match this RunID.', 16, 1);
                    RETURN;
                END
                SET @decrypted_bytes = @decrypted_bytes + @chunk_bytes;
                FETCH NEXT FROM mapping_chunks INTO @chunk_sequence, @chunk_hex;
            END
            CLOSE mapping_chunks;
            DEALLOCATE mapping_chunks;
        END
        ELSE
            SET @decrypted_bytes = DECRYPTBYPASSPHRASE(@reveal_passphrase, @encrypted_blob);

        IF @decrypted_bytes IS NULL
        BEGIN
            RAISERROR(N'Decryption failed. The @RevealKey does not match the key used for this RunID.', 16, 1);
            RETURN;
        END

        DECLARE @mapping_xml xml;
        SET @mapping_xml = TRY_CONVERT(xml, CONVERT(nvarchar(max), @decrypted_bytes));

        IF @mapping_xml IS NULL
        BEGIN
            RAISERROR(N'Decrypted data is not valid XML. The @RevealKey may be incorrect.', 16, 1);
            RETURN;
        END

        /* Output the pseudonym-to-real-name mapping */
        SELECT
            t.c.value(N'(pseudonym)[1]',   N'nvarchar(20)')  AS pseudonym,
            t.c.value(N'(object_type)[1]', N'varchar(10)')   AS object_type,
            t.c.value(N'(real_name)[1]',   N'sysname')       AS real_name
        FROM @mapping_xml.nodes(N'/ObfuscatedMapping/Object') AS t(c)
        ORDER BY object_type, pseudonym;

        DECLARE @recovery_ddl_hex nvarchar(max);
        SELECT TOP (1) @recovery_ddl_hex = ExtendedInfo.value
            (N'(/ExtendedInfo/RecoveryDdlHex)[1]', N'nvarchar(max)')
        FROM dbo.CommandLog
        WHERE CommandType = N'HEAP_TEMPORAL_VERSIONING_DISABLED'
          AND ExtendedInfo.exist(N'/ExtendedInfo/RunID[text()=sql:variable("@RevealRunID")]') = 1
        ORDER BY ID DESC;

        IF @recovery_ddl_hex IS NOT NULL
        BEGIN
            DECLARE @recovery_ddl_bytes varbinary(max) = DECRYPTBYPASSPHRASE
            (
                @reveal_passphrase,
                CONVERT(varbinary(max), @recovery_ddl_hex, 2)
            );
            IF @recovery_ddl_bytes IS NULL
            BEGIN
                RAISERROR(N'Temporal recovery DDL decryption failed. The @RevealKey may not match this RunID.', 16, 1);
                RETURN;
            END

            SELECT @RevealRunID AS RunID,
                   CONVERT(nvarchar(max), @recovery_ddl_bytes) AS RecoveryDDL;
        END

        /*
        #204: informational modes return cleanly without doing work, so the
        OUTPUT parameters must say "nothing", not NULL. Left NULL, a scripted
        caller cannot tell this from a run that never happened.
        */
        SET @TargetsFound = 0;
        SET @Succeeded    = 0;
        SET @Failed       = 0;
        SET @Skipped      = 0;
        SET @Status       = 'SUCCESS';
        SET @StatusMessage = N'Informational mode: no scan or rebuild was performed.';

        RETURN;
    END

/*#endregion 03-REVEAL */

/*#region 04-VALIDATION /* @Execute alias, lock timeout, input validation */ */
    /*-------------------------------------------------------------------------- */
    /* @Execute alias (Ola Hallengren convention): Y = execute, N = plan only */
    /* When provided, overrides @PlanOnly. */
    /*-------------------------------------------------------------------------- */
    IF @Execute IS NOT NULL
    BEGIN
        SET @Execute = UPPER(@Execute);
        IF @Execute = N'Y'
            SET @PlanOnly = 0;
        ELSE IF @Execute = N'N'
            SET @PlanOnly = 1;
        ELSE
        BEGIN
            RAISERROR(N'Invalid @Execute value. Use Y or N.', 16, 1);
            RETURN;
        END
    END

    /*
    Capture original LOCK_TIMEOUT to restore after each rebuild command.
    @@LOCK_TIMEOUT returns -1 for infinite wait, or timeout in milliseconds.
    */
    DECLARE @OriginalLockTimeout integer = @@LOCK_TIMEOUT;

    /*-------------------------------------------------------------------------- */
    /* Input validation */
    /*-------------------------------------------------------------------------- */
    DECLARE @Msg nvarchar(4000);
    DECLARE @CpuSourceUpper varchar(20) = UPPER(@CpuSource);
    SET @OnlinePreference = UPPER(@OnlinePreference);

    /* #68: SQL Server 2017+ version check (STRING_AGG requires v14+) */
    IF CONVERT(integer, SERVERPROPERTY(N'ProductMajorVersion')) < 14
    BEGIN
        RAISERROR(N'sp_HeapDoctor requires SQL Server 2017 or later. STRING_AGG (used in QS snapshot aggregation) is not available in SQL Server 2016 and earlier.', 16, 1);
        RETURN;
    END

    IF @CpuSourceUpper NOT IN ('QUERY_STORE', 'QUICKIESTORE', 'NONE')
    BEGIN
        RAISERROR(N'Invalid @CpuSource. Use QUERY_STORE, QUICKIESTORE, or NONE.', 16, 1);
        RETURN;
    END

    IF @CpuSourceUpper = 'QUICKIESTORE' AND @QuickieExecSql IS NULL
    BEGIN
        RAISERROR(N'CpuSource=QUICKIESTORE requires @QuickieExecSql.', 16, 1);
        RETURN;
    END

    IF @OnlinePreference NOT IN ('AUTO', 'ON', 'OFF')
    BEGIN
        RAISERROR(N'Invalid @OnlinePreference. Use AUTO, ON, or OFF.', 16, 1);
        RETURN;
    END

    IF (@WaitAtLowPriorityMaxDuration IS NULL AND @WaitAtLowPriorityAbortAfterWait IS NOT NULL)
       OR (@WaitAtLowPriorityMaxDuration IS NOT NULL AND @WaitAtLowPriorityAbortAfterWait IS NULL)
    BEGIN
        RAISERROR(N'Both @WaitAtLowPriorityMaxDuration and @WaitAtLowPriorityAbortAfterWait must be supplied together.', 16, 1);
        RETURN;
    END

    IF @WaitAtLowPriorityMaxDuration IS NOT NULL
       AND (@WaitAtLowPriorityMaxDuration < 1 OR @WaitAtLowPriorityMaxDuration > 10080)
    BEGIN
        RAISERROR(N'@WaitAtLowPriorityMaxDuration must be between 1 and 10080 minutes.', 16, 1);
        RETURN;
    END

    IF @WaitAtLowPriorityAbortAfterWait IS NOT NULL
       AND UPPER(LTRIM(RTRIM(@WaitAtLowPriorityAbortAfterWait))) NOT IN (N'NONE', N'SELF', N'BLOCKERS')
    BEGIN
        RAISERROR(N'@WaitAtLowPriorityAbortAfterWait must be NONE, SELF, or BLOCKERS.', 16, 1);
        RETURN;
    END

    SET @WaitAtLowPriorityAbortAfterWait = UPPER(LTRIM(RTRIM(@WaitAtLowPriorityAbortAfterWait)));
    IF @WaitAtLowPriorityMaxDuration IS NOT NULL
    BEGIN
        /* Safe to concatenate: the duration is an integer validated to 1-10080 and the
           abort action is one of three literals checked above. */
        SET @WaitAtLowPriorityClause = N' (WAIT_AT_LOW_PRIORITY (MAX_DURATION = '
            + CONVERT(nvarchar(10), @WaitAtLowPriorityMaxDuration)
            + N' MINUTES, ABORT_AFTER_WAIT = ' + @WaitAtLowPriorityAbortAfterWait + N'))';
        /* Azure SQL Database and Managed Instance report major version 12 and support it. */
        IF CONVERT(integer, SERVERPROPERTY(N'ProductMajorVersion')) >= 16
           OR CONVERT(integer, SERVERPROPERTY(N'EngineEdition')) IN (5, 8)
            SET @WaitAtLowPriorityCreateClause = @WaitAtLowPriorityClause;
        ELSE
            RAISERROR(N'NOTE: low-priority wait is omitted from CI-swap CREATE INDEX on SQL Server versions before 2022.', 10, 1) WITH NOWAIT;
    END

    /* Parallel mode (Phase A): @HeapsInParallel must be Y or N, and dbo.Queue must exist when Y. */
    IF @HeapsInParallel IS NULL OR UPPER(@HeapsInParallel) NOT IN (N'Y', N'N')
    BEGIN
        RAISERROR(N'@HeapsInParallel must be N''Y'' (queue-based parallel) or N''N'' (serial; default).', 16, 1);
        RETURN;
    END
    SET @HeapsInParallel = UPPER(@HeapsInParallel);

    IF @HeapsInParallel = N'Y'
       AND NOT EXISTS (SELECT 1 FROM sys.objects AS o JOIN sys.schemas AS s ON s.schema_id = o.schema_id
                        WHERE o.type = N'U' AND s.name = N'dbo' AND o.name = N'Queue')
    BEGIN
        RAISERROR(N'@HeapsInParallel = ''Y'' requires Ola Hallengren''s dbo.Queue table in the current database. Download: https://ola.hallengren.com/scripts/Queue.sql', 16, 1);
        RETURN;
    END

    IF @HeapsInParallel = N'Y' AND (@PlanOnly = 1 OR @GenerateScript = 1 OR UPPER(ISNULL(@Execute, N'')) = N'N')
    BEGIN
        RAISERROR(N'@HeapsInParallel = ''Y'' requires execution mode (@PlanOnly = 0, or @Execute = ''Y''). Plan-only parallel runs queue work that nothing consumes.', 16, 1);
        RETURN;
    END

    IF @Maxdop IS NOT NULL AND @Maxdop < 0
    BEGIN
        RAISERROR(N'@Maxdop cannot be negative.', 16, 1);
        RETURN;
    END

    /* #77: @FillFactor validation */
    IF @FillFactor < 0 OR @FillFactor > 100
    BEGIN
        RAISERROR(N'@FillFactor must be between 0 and 100. Use 0 for server default.', 16, 1);
        RETURN;
    END

    IF @LockTimeoutMs IS NOT NULL AND @LockTimeoutMs < 0
    BEGIN
        RAISERROR(N'@LockTimeoutMs cannot be negative. Use NULL for no timeout.', 16, 1);
        RETURN;
    END

    IF @MaxRunSeconds IS NOT NULL AND @MaxRunSeconds < 0
    BEGIN
        RAISERROR(N'@MaxRunSeconds cannot be negative.', 16, 1);
        RETURN;
    END

    IF @ScanThrottleMs IS NOT NULL AND (@ScanThrottleMs < 0 OR @ScanThrottleMs > 60000)
    BEGIN
        RAISERROR(N'@ScanThrottleMs must be between 0 and 60000 (60 seconds). Use NULL for no throttle.', 16, 1);
        RETURN;
    END

    /* #135: @ScanMode validation */
    SET @ScanMode = UPPER(LTRIM(RTRIM(@ScanMode)));
    /*
    #189: LIMITED is deliberately NOT accepted. sys.dm_db_index_physical_stats
    in LIMITED mode reads allocation pages only and returns NULL for
    record_count, forwarded_record_count, ghost_record_count and
    avg_page_space_used_in_percent -- verified directly, only page_count and
    avg_fragmentation_in_percent are populated. This procedure exists to rank
    heaps BY forwarded records, so LIMITED cannot serve its purpose.

    Previously LIMITED passed validation and then failed deep inside discovery
    with error 515 (NOT NULL violation inserting forwarded_record_count into
    #Heaps), which surfaced as a per-database scan error and an empty target
    list -- easy to misread as "no heaps qualify". Rejecting up front, with the
    reason, is the honest behaviour.
    */
    IF @ScanMode NOT IN (N'SAMPLED', N'DETAILED')
    BEGIN
        RAISERROR(N'@ScanMode must be SAMPLED or DETAILED. LIMITED is not supported: in LIMITED mode dm_db_index_physical_stats returns NULL for forwarded_record_count, record_count, ghost_record_count and avg_page_space_used_in_percent, so the forwarded records this procedure exists to find are invisible. Use SAMPLED (default, fast, estimates) or DETAILED (exact, slower).', 16, 1);
        RETURN;
    END

    IF @EstimateLookbackDays IS NOT NULL AND @EstimateLookbackDays <= 0
    BEGIN
        RAISERROR(N'@EstimateLookbackDays must be a positive integer.', 16, 1);
        RETURN;
    END

    IF @BaselineRebuildMBPerMin IS NOT NULL AND @BaselineRebuildMBPerMin <= 0
    BEGIN
        RAISERROR(N'@BaselineRebuildMBPerMin must be a positive integer (typical range: 100-2000 MB/min).', 16, 1);
        RETURN;
    END

    /* #16: @OutputTable validation (#131/#132: PARSENAME+QUOTENAME to prevent SQL injection) */
    IF @OutputTable IS NOT NULL
    BEGIN
        /* Reject spaces (quick guard before PARSENAME) */
        IF CHARINDEX(N' ', @OutputTable) > 0
        BEGIN
            RAISERROR(N'@OutputTable must not contain spaces. Use schema.table format (e.g. dbo.HeapDoctorHistory).', 16, 1);
            RETURN;
        END
        -- #131/#132: Validate via PARSENAME. Only 1-part (table) or 2-part (schema.table) allowed.
        -- 3-part or 4-part names are rejected. PARSENAME returns NULL for invalid identifiers.
        IF PARSENAME(@OutputTable, 1) IS NULL OR PARSENAME(@OutputTable, 3) IS NOT NULL
        BEGIN
            RAISERROR(N'@OutputTable must use 1-part (table) or 2-part (schema.table) format with valid identifiers (e.g. dbo.HeapDoctorHistory).', 16, 1);
            RETURN;
        END
    END

    /* #23: @GenerateScript is mutually exclusive with @PlanOnly=0 when @Execute='Y' */
    IF @GenerateScript = 1
        SET @PlanOnly = 1; /* GenerateScript implies plan-only (no DDL executed) */

    -- #85: RESUMABLE = ON for CREATE INDEX requires SQL Server 2019+ (v15).
    -- Silently downgrade to @UseResumable = 0 on SQL Server 2017 (v14) to avoid error 155.
    IF @UseResumable = 1 AND CAST(SERVERPROPERTY(N'ProductMajorVersion') AS int) < 15
        SET @UseResumable = 0;

    IF @ObfuscateSeed IS NOT NULL AND @ObfuscateKey IS NULL
        RAISERROR(N'WARNING: @ObfuscateSeed is ignored without @ObfuscateKey.', 10, 1) WITH NOWAIT;

    /*-------------------------------------------------------------------------- */
    /* #18: @CheckPermissionsOnly: enumerate required permissions and return */
    /*-------------------------------------------------------------------------- */
    IF @CheckPermissionsOnly = 1
    BEGIN
        CREATE TABLE #PermCheck
        (
            database_name sysname NOT NULL,
            permission_name nvarchar(128) NOT NULL,
            granted nvarchar(1) NOT NULL
        );

        /* Check instance-level permissions */
        INSERT INTO #PermCheck(database_name, permission_name, granted)
        VALUES (N'(server)', N'ALTER TRACE', CASE WHEN HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER TRACE') = 1 THEN N'Y' ELSE N'N' END);

        /* Check per-database permissions (use @Databases if set, otherwise current DB) */
        DECLARE @perm_db sysname;
        DECLARE @perm_sql nvarchar(max);

        IF @Databases IS NULL AND @ExcludeDatabases IS NULL
        BEGIN
            SET @perm_db = DB_NAME();
            INSERT INTO #PermCheck(database_name, permission_name, granted)
            VALUES (@perm_db, N'VIEW DATABASE STATE',
                    CASE WHEN HAS_PERMS_BY_NAME(@perm_db, N'DATABASE', N'VIEW DATABASE STATE') = 1 THEN N'Y' ELSE N'N' END);
            INSERT INTO #PermCheck(database_name, permission_name, granted)
            VALUES (@perm_db, N'ALTER (any table)',
                    CASE WHEN HAS_PERMS_BY_NAME(@perm_db, N'DATABASE', N'ALTER') = 1 THEN N'Y' ELSE N'N' END);

            /* CommandLog check */
            IF @LogToTable = N'Y' AND OBJECT_ID(N'dbo.CommandLog') IS NOT NULL
                INSERT INTO #PermCheck(database_name, permission_name, granted)
                VALUES (@perm_db, N'INSERT on dbo.CommandLog',
                        CASE WHEN HAS_PERMS_BY_NAME(N'dbo.CommandLog', N'OBJECT', N'INSERT') = 1 THEN N'Y' ELSE N'N' END);
        END
        ELSE
        BEGIN
            DECLARE perm_cursor CURSOR LOCAL FAST_FORWARD FOR
                SELECT d.name
                FROM sys.databases AS d
                WHERE d.state_desc = N'ONLINE'
                  AND d.name NOT IN (N'tempdb', N'rdsadmin')   /* same exclusions as the scan */
                  AND HAS_DBACCESS(d.name) = 1
                  AND d.source_database_id IS NULL
                  AND d.is_read_only = 0
                  /* A secondary replica reports READ_ONLY here.  This must not read a
                     DMV: the caller may hold no server or database state permission,
                     and reporting that is the purpose of this mode. */
                  AND CONVERT(nvarchar(128), DATABASEPROPERTYEX(d.name, N'Updateability')) = N'READ_WRITE'
                  AND EXISTS
                  (
                      SELECT 1
                       FROM STRING_SPLIT(ISNULL(@Databases, N'USER_DATABASES'), N',') AS item
                      CROSS APPLY (VALUES (LTRIM(RTRIM(item.value)))) AS parsed(DatabaseItem)
                      WHERE parsed.DatabaseItem <> N''
                        AND LEFT(parsed.DatabaseItem, 1) <> N'-'
                        AND
                        (
                            parsed.DatabaseItem = N'ALL_DATABASES'
                            OR parsed.DatabaseItem = N'SYSTEM_DATABASES'
                               AND (d.database_id <= 4 OR d.is_distributor = 1)
                            OR parsed.DatabaseItem = N'USER_DATABASES'
                               AND d.database_id > 4 AND d.is_distributor = 0
                            OR parsed.DatabaseItem = N'AVAILABILITY_GROUP_DATABASES'
                               AND sys.fn_hadr_is_primary_replica(d.name) = 1
                            OR d.name LIKE REPLACE(REPLACE(parsed.DatabaseItem, N'*', N'%'), N'_', N'[_]')
                        )
                  )
                  AND NOT EXISTS
                  (
                      SELECT 1
                      FROM STRING_SPLIT
                      (
                          CONCAT(@Databases,
                               CASE WHEN @ExcludeDatabases IS NULL THEN N''
                                   ELSE N',-' + REPLACE(@ExcludeDatabases, N',', N',-') END),
                          N','
                      ) AS item
                      CROSS APPLY (VALUES (LTRIM(RTRIM(item.value)))) AS parsed(DatabaseItem)
                      WHERE LEFT(parsed.DatabaseItem, 1) = N'-'
                        AND
                        (
                            STUFF(parsed.DatabaseItem, 1, 1, N'') = N'ALL_DATABASES'
                            OR STUFF(parsed.DatabaseItem, 1, 1, N'') = N'SYSTEM_DATABASES'
                               AND (d.database_id <= 4 OR d.is_distributor = 1)
                            OR STUFF(parsed.DatabaseItem, 1, 1, N'') = N'USER_DATABASES'
                               AND d.database_id > 4 AND d.is_distributor = 0
                            OR STUFF(parsed.DatabaseItem, 1, 1, N'') = N'AVAILABILITY_GROUP_DATABASES'
                               AND sys.fn_hadr_is_primary_replica(d.name) = 1
                            OR d.name LIKE REPLACE(REPLACE(STUFF(parsed.DatabaseItem, 1, 1, N''), N'*', N'%'), N'_', N'[_]')
                        )
                  )
                ORDER BY d.name;
            OPEN perm_cursor;
            FETCH NEXT FROM perm_cursor INTO @perm_db;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                INSERT INTO #PermCheck(database_name, permission_name, granted)
                VALUES (@perm_db, N'VIEW DATABASE STATE',
                        CASE WHEN HAS_PERMS_BY_NAME(@perm_db, N'DATABASE', N'VIEW DATABASE STATE') = 1 THEN N'Y' ELSE N'N' END);
                INSERT INTO #PermCheck(database_name, permission_name, granted)
                VALUES (@perm_db, N'ALTER (any table)',
                        CASE WHEN HAS_PERMS_BY_NAME(@perm_db, N'DATABASE', N'ALTER') = 1 THEN N'Y' ELSE N'N' END);
                FETCH NEXT FROM perm_cursor INTO @perm_db;
            END
            CLOSE perm_cursor;
            DEALLOCATE perm_cursor;
        END

        /* Return result set */
        SELECT database_name, permission_name, granted
        FROM #PermCheck
        ORDER BY CASE WHEN granted = N'N' THEN 0 ELSE 1 END, database_name, permission_name;

        /* Summary */
        DECLARE @missing_count integer, @checked_database_count integer;
        SELECT @missing_count = COUNT_BIG(*) FROM #PermCheck WHERE granted = N'N';
        SELECT @checked_database_count = COUNT(DISTINCT database_name)
        FROM #PermCheck
        WHERE database_name <> N'(server)';
        IF @checked_database_count = 0
            RAISERROR(N'No databases matched @Databases; the permission check is incomplete.', 10, 1) WITH NOWAIT;
        ELSE IF @missing_count > 0
        BEGIN
            SET @Msg = CONVERT(nvarchar(10), @missing_count) + N' missing permission(s) found. See result set above.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
        ELSE
            RAISERROR(N'All required permissions granted.', 10, 1) WITH NOWAIT;

        DROP TABLE #PermCheck;
        /*
        #204: informational modes return cleanly without doing work, so the
        OUTPUT parameters must say "nothing", not NULL. Left NULL, a scripted
        caller cannot tell this from a run that never happened.
        */
        SET @TargetsFound = 0;
        SET @Succeeded    = 0;
        SET @Failed       = 0;
        SET @Skipped      = 0;
        SET @Status       = CASE WHEN @checked_database_count = 0 THEN 'WARNING' ELSE 'SUCCESS' END;
        SET @StatusMessage = CASE WHEN @checked_database_count = 0
            THEN N'Informational mode: permission check incomplete because no databases matched @Databases.'
            ELSE N'Informational mode: no scan or rebuild was performed.' END;

        RETURN;
    END

/*#endregion 04-VALIDATION */

/*#region 05-REENTRY-GUARD /* sp_getapplock, obfuscation passphrase init */ */
    /*-------------------------------------------------------------------------- */
    /* 8B: Re-entrancy guard */
    /* Prevents concurrent executions from interfering with each other. */
    /* Uses sp_getapplock with session-scoped exclusive lock. */
    /*-------------------------------------------------------------------------- */
    DECLARE @lock_result integer = NULL;
    DECLARE @disc_lock_result integer = NULL;
    /* Parallel mode (Phase A) skips the session-exclusive applock so multiple workers may run concurrently.
       Leader election + dead-row coordination happens later via dbo.Queue UPDLOCK,HOLDLOCK. */
    IF @HeapsInParallel = N'N'
    BEGIN
        EXECUTE @lock_result = sp_getapplock
            @Resource = N'sp_HeapDoctor',
            @LockMode = N'Exclusive',
            @LockTimeout = 0,
            @LockOwner = N'Session';

        IF @lock_result < 0 AND @Force = 0
        BEGIN
            /* Diagnose who actually holds the lock so the user can decide: KILL the stale SPID, or
               pass @Force = 1 if they know what they're doing. Common cause of a "false" error: an
               SSMS query window that ran sp_HeapDoctor earlier is still open and idle but its session
               (and its session-scoped applock) is still alive. The user thinks "nothing is running"
               but SQL Server sees an open session that previously took the lock. */
            DECLARE @holder_spid          smallint;
            DECLARE @holder_login         sysname;
            DECLARE @holder_program       nvarchar(128);
            DECLARE @holder_host          nvarchar(128);
            DECLARE @holder_status        nvarchar(30);
            DECLARE @holder_open_txn      integer;
            DECLARE @holder_last_req_end  datetime;
            DECLARE @holder_idle_minutes  integer;
            DECLARE @diag                 nvarchar(2000);

            SELECT TOP (1)
                @holder_spid         = l.request_session_id,
                @holder_login        = s.login_name,
                @holder_program      = s.program_name,
                @holder_host         = s.host_name,
                @holder_status       = s.status,
                @holder_open_txn     = s.open_transaction_count,
                @holder_last_req_end = s.last_request_end_time,
                @holder_idle_minutes = DATEDIFF(MINUTE, s.last_request_end_time, SYSDATETIME())
            FROM sys.dm_tran_locks AS l
            JOIN sys.dm_exec_sessions AS s ON s.session_id = l.request_session_id
            WHERE l.resource_type = N'APPLICATION'
              AND l.resource_description LIKE N'%sp[_]HeapDoctor%'
              AND l.request_mode    = N'X'
              AND l.request_status  = N'GRANT';

            IF @holder_spid IS NOT NULL
            BEGIN
                SET @diag = N'sp_HeapDoctor re-entrancy applock held by SPID ' + CONVERT(nvarchar(10), @holder_spid)
                         + N' (login=' + ISNULL(@holder_login,   N'?')
                         + N', program=' + ISNULL(@holder_program, N'?')
                         + N', host='    + ISNULL(@holder_host,    N'?')
                         + N', status='  + ISNULL(@holder_status,  N'?')
                         + N', open_txn=' + ISNULL(CONVERT(nvarchar(10), @holder_open_txn), N'?')
                         + N', idle_for=' + ISNULL(CONVERT(nvarchar(10), @holder_idle_minutes), N'?') + N'min'
                         + N').';
                IF @holder_status = N'sleeping' AND ISNULL(@holder_open_txn, 0) = 0
                    SET @diag += N' That session is idle with no open transaction - probably a leftover SSMS window from a prior plan-only run. Resolve by: KILL ' + CONVERT(nvarchar(10), @holder_spid) + N'; (releases the applock), then re-run. Or pass @Force = 1 to bypass.';
                ELSE
                    SET @diag += N' That session looks active - sp_HeapDoctor may genuinely be running there. Verify before passing @Force = 1.';
                RAISERROR(@diag, 16, 1);
            END
            ELSE
            BEGIN
                RAISERROR(N'Another instance of sp_HeapDoctor is already running in this SQL Server instance, but the holder could not be identified (insufficient permission for sys.dm_tran_locks? lock just released?). Use @Force = 1 to bypass, or @HeapsInParallel = ''Y'' for concurrent execution.', 16, 1);
            END
            RETURN;
        END
        ELSE IF @lock_result < 0 AND @Force = 1
        BEGIN
            RAISERROR(N'WARNING: Bypassing re-entrancy guard via @Force = 1. Ensure no concurrent instance is actually running.', 10, 1) WITH NOWAIT;
        END
    END

    /* This error boundary owns the locks through discovery and queue publication. */
    BEGIN TRY

    /* Initialize obfuscation passphrase (after re-entrancy guard succeeds) */
    IF @obfuscate = 1
    BEGIN
        SET @effective_seed = ISNULL(@ObfuscateSeed, CONVERT(nvarchar(36), @RunID));
        SET @passphrase     = @ObfuscateKey + @effective_seed;
    END

/*#endregion 05-REENTRY-GUARD */

/*#region 06-ENVIRONMENT /* Edition detection, CommandLog, banner, resume flag */ */
    /*-------------------------------------------------------------------------- */
    /* Environment / capability gating */
    /*-------------------------------------------------------------------------- */
    DECLARE @Edition nvarchar(128) = CONVERT(nvarchar(128), SERVERPROPERTY('Edition'));
    DECLARE @EngineEdition integer = CONVERT(integer, SERVERPROPERTY('EngineEdition'));
    /*
    EngineEdition: 3 = Enterprise/Developer, 5 = Azure SQL Database, 8 = Managed Instance.
    All support online index operations. Edition string check is kept as fallback.
    */
    DECLARE @CanOnline bit = CASE
        WHEN @EngineEdition IN (3, 5, 8) THEN 1
        WHEN @Edition LIKE '%Enterprise%' OR @Edition LIKE '%Developer%' THEN 1
        ELSE 0
    END;

    DECLARE @Online bit =
        CASE
            WHEN @OnlinePreference = 'ON'  THEN IIF(@CanOnline = 1, 1, 0)
            WHEN @OnlinePreference = 'OFF' THEN 0
            ELSE IIF(@CanOnline = 1, 1, 0) /* AUTO */
        END;

    IF @OnlinePreference = 'ON' AND @CanOnline = 0
    BEGIN
        RAISERROR(N'WARNING: @OnlinePreference = ON but this edition does not support online index operations. Falling back to offline rebuilds.', 10, 1) WITH NOWAIT;
    END

    DECLARE @start_time datetime2(3) = SYSDATETIME();

    /*
    CommandLog integration (Ola Hallengren pattern).
    Logs to dbo.CommandLog in the current database if it exists and @LogToTable = 'Y'.
    */
    DECLARE @commandlog_exists bit = 0;
    SET @LogToTable = UPPER(@LogToTable);

    IF @LogToTable = N'Y'
    BEGIN
        IF EXISTS
        (
            SELECT 1
            FROM sys.objects AS o
            JOIN sys.schemas AS s ON s.schema_id = o.schema_id
            WHERE o.type = N'U'
            AND   s.name = N'dbo'
            AND   o.name = N'CommandLog'
        )
        BEGIN
            SET @commandlog_exists = 1;

            /* #71: Validate CommandLog schema compatibility before first write. */
            /* Ola Hallengren's schema has evolved; older versions may lack columns we need. */
            DECLARE @cl_missing nvarchar(max) = NULL;
            SELECT @cl_missing = STRING_AGG(r.col_name, N', ')
            FROM (VALUES
                (N'DatabaseName'), (N'SchemaName'), (N'ObjectName'), (N'ObjectType'),
                (N'IndexName'), (N'IndexType'), (N'Command'), (N'CommandType'),
                (N'StartTime'), (N'EndTime'), (N'ErrorNumber'), (N'ErrorMessage'),
                (N'ExtendedInfo')
            ) AS r(col_name)
            WHERE NOT EXISTS (
                SELECT 1 FROM sys.columns c
                WHERE c.object_id = OBJECT_ID(N'dbo.CommandLog')
                  AND c.name = r.col_name COLLATE DATABASE_DEFAULT
            );

            IF @cl_missing IS NOT NULL
            BEGIN
                SET @Msg = N'WARNING: dbo.CommandLog is missing columns: ' + @cl_missing
                         + N'. Logging disabled. Recreate from https://ola.hallengren.com/scripts/CommandLog.sql';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                SET @commandlog_exists = 0;
            END
            ELSE
            BEGIN
                /* Validate ExtendedInfo is xml type (some shops use nvarchar(max) which breaks XPath) */
                IF NOT EXISTS (
                    SELECT 1 FROM sys.columns c
                    JOIN sys.types t ON t.user_type_id = c.user_type_id
                    WHERE c.object_id = OBJECT_ID(N'dbo.CommandLog')
                      AND c.name = N'ExtendedInfo'
                      AND t.name = N'xml'
                )
                BEGIN
                    RAISERROR(N'WARNING: dbo.CommandLog.ExtendedInfo is not xml type. XPath features disabled. Logging disabled for this run.', 10, 1) WITH NOWAIT;
                    SET @commandlog_exists = 0;
                END
            END
        END
        ELSE
        BEGIN
            RAISERROR(N'WARNING: dbo.CommandLog does not exist in the current database. Set @LogToTable = N''N'' or create the table. Logging disabled for this run.', 10, 1) WITH NOWAIT;
            SET @commandlog_exists = 0;
        END
    END

    /*
    #141: Check for orphaned SYSTEM_VERSIONING breadcrumbs from prior KILLed temporal rebuilds.
    These indicate SYSTEM_VERSIONING was disabled but never re-enabled.
    */
    IF @commandlog_exists = 1
    BEGIN
        DECLARE @orphan_versioning nvarchar(max) = NULL;
        SELECT @orphan_versioning = STRING_AGG(
            N'  ' + DatabaseName + N'.' + SchemaName + N'.' + ObjectName
            + N' -- ' + Command, NCHAR(10))
        FROM dbo.CommandLog
        WHERE CommandType = N'HEAP_TEMPORAL_VERSIONING_DISABLED'
          AND EndTime IS NULL
          AND StartTime >= DATEADD(DAY, -7, SYSDATETIME());

        IF @orphan_versioning IS NOT NULL
        BEGIN
            SET @Msg = N'WARNING: Orphaned SYSTEM_VERSIONING disable detected (prior run may have been KILLed).'
                     + N' The following parent tables may need SYSTEM_VERSIONING re-enabled:';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            RAISERROR(@orphan_versioning, 10, 1) WITH NOWAIT;
            RAISERROR(N'Execute the DDL above to restore temporal versioning.', 10, 1) WITH NOWAIT;
        END
    END

    /* Build reproducible invocation command for CommandLog (all non-default parameters) */
    SET @invocation_command = N'EXECUTE dbo.sp_HeapDoctor @Databases = N''' + REPLACE(ISNULL(@Databases, DB_NAME()), N'''', N'''''') + N'''';
    IF @ExcludeDatabases IS NOT NULL
        SET @invocation_command += N', @ExcludeDatabases = N''' + REPLACE(@ExcludeDatabases, N'''', N'''''') + N'''';
    IF @Tables IS NOT NULL
        SET @invocation_command += N', @Tables = N''' + REPLACE(@Tables, N'''', N'''''') + N'''';
    IF @ExcludeTables IS NOT NULL
        SET @invocation_command += N', @ExcludeTables = N''' + REPLACE(@ExcludeTables, N'''', N'''''') + N'''';
    SET @invocation_command += N', @PlanOnly = ' + CONVERT(nvarchar(1), @PlanOnly);
    /* #107: Always include key filter params for historical audit (even at default values) */
    SET @invocation_command += N', @LookbackDays = ' + CONVERT(nvarchar(10), @LookbackDays);
    SET @invocation_command += N', @TopN = ' + ISNULL(CONVERT(nvarchar(10), @TopN), N'NULL');
    SET @invocation_command += N', @MinPages = ' + CONVERT(nvarchar(20), @MinPages);
    IF @MaxPages IS NOT NULL
        SET @invocation_command += N', @MaxPages = ' + CONVERT(nvarchar(20), @MaxPages);
    SET @invocation_command += N', @MinForwardedPct = ' + CONVERT(nvarchar(10), @MinForwardedPct);
    IF @IncludeHealthyHeaps = 1
        SET @invocation_command += N', @IncludeHealthyHeaps = 1';
    IF @SkipWriteHeavy = 1
        SET @invocation_command += N', @SkipWriteHeavy = 1';
    IF @MinDaysSinceRebuild IS NOT NULL
        SET @invocation_command += N', @MinDaysSinceRebuild = ' + CONVERT(nvarchar(10), @MinDaysSinceRebuild);
    IF @CpuSourceUpper <> N'QUERY_STORE'
        SET @invocation_command += N', @CpuSource = N''' + @CpuSourceUpper + N'''';
    IF UPPER(@OnlinePreference) <> N'AUTO'
        SET @invocation_command += N', @OnlinePreference = N''' + UPPER(@OnlinePreference) + N'''';
    IF @AllowCiSwap = 1
        SET @invocation_command += N', @AllowCiSwap = 1';
    IF @WaitAtLowPriorityMaxDuration IS NOT NULL
        SET @invocation_command += N', @WaitAtLowPriorityMaxDuration = '
            + CONVERT(nvarchar(10), @WaitAtLowPriorityMaxDuration)
            + N', @WaitAtLowPriorityAbortAfterWait = N''' + @WaitAtLowPriorityAbortAfterWait + N'''';
    IF @PreferCiSwap = 1
        SET @invocation_command += N', @PreferCiSwap = 1';
    IF @Maxdop IS NOT NULL
        SET @invocation_command += N', @Maxdop = ' + CONVERT(nvarchar(10), @Maxdop);
    IF @LockTimeoutMs IS NOT NULL
        SET @invocation_command += N', @LockTimeoutMs = ' + CONVERT(nvarchar(10), @LockTimeoutMs);
    IF @PlanCountWarnThreshold <> 50
        SET @invocation_command += N', @PlanCountWarnThreshold = ' + CONVERT(nvarchar(10), @PlanCountWarnThreshold);
    IF @MaxRunSeconds IS NOT NULL
        SET @invocation_command += N', @MaxRunSeconds = ' + CONVERT(nvarchar(10), @MaxRunSeconds);
    IF @ScanThrottleMs IS NOT NULL
        SET @invocation_command += N', @ScanThrottleMs = ' + CONVERT(nvarchar(10), @ScanThrottleMs);
    IF @LogToTable <> N'Y'
        SET @invocation_command += N', @LogToTable = N''' + @LogToTable + N'''';
    IF @HeapsInParallel = N'Y'
        SET @invocation_command += N', @HeapsInParallel = N''Y''';
    IF @EstimateTime = 1
        SET @invocation_command += N', @EstimateTime = 1';
    IF @EstimateLookbackDays <> 90
        SET @invocation_command += N', @EstimateLookbackDays = ' + CONVERT(nvarchar(10), @EstimateLookbackDays);
    IF @ObfuscateKey IS NOT NULL
        SET @invocation_command += N', @ObfuscateKey = N''***''';
    IF @ObfuscateSeed IS NOT NULL
        SET @invocation_command += N', @ObfuscateSeed = N''' + REPLACE(@ObfuscateSeed, N'''', N'''''') + N'''';
    IF @ResumeRunID IS NOT NULL
        SET @invocation_command += N', @ResumeRunID = ''' + CONVERT(nvarchar(36), @ResumeRunID) + N'''';
    IF @FillFactor > 0
        SET @invocation_command += N', @FillFactor = ' + CONVERT(nvarchar(3), @FillFactor);
    IF @UpdateStatsAfterRebuild = 1
        SET @invocation_command += N', @UpdateStatsAfterRebuild = 1';
    IF @AllowReplicationRebuild = 1
        SET @invocation_command += N', @AllowReplicationRebuild = 1';
    IF @AllowDisabledIndexRebuild = 1
        SET @invocation_command += N', @AllowDisabledIndexRebuild = 1';
    IF @CheckPermissionsOnly = 1
        SET @invocation_command += N', @CheckPermissionsOnly = 1';
    IF @BaselineRebuildMBPerMin IS NOT NULL
        SET @invocation_command += N', @BaselineRebuildMBPerMin = ' + CONVERT(nvarchar(10), @BaselineRebuildMBPerMin);
    IF @Force = 1
        SET @invocation_command += N', @Force = 1';
    IF @OutputTable IS NOT NULL
        SET @invocation_command += N', @OutputTable = N''' + REPLACE(@OutputTable, N'''', N'''''') + N'''';
    IF @GenerateScript = 1
        SET @invocation_command += N', @GenerateScript = 1';
    IF @IncludeTemporalHistory = 1
        SET @invocation_command += N', @IncludeTemporalHistory = 1';
    IF @UseResumable = 0
        SET @invocation_command += N', @UseResumable = 0';
    IF @ScanMode <> N'SAMPLED'
        SET @invocation_command += N', @ScanMode = N''' + @ScanMode + N'''';
    SET @invocation_command += N';';

    IF @obfuscate = 1
    BEGIN
        SET @obfuscated_database_name = N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
            (N'SHA2_256', @passphrase + ISNULL(@Databases, DB_NAME())), 2), 8);
        SET @logged_invocation_command = @invocation_command;
        SET @logged_invocation_command = REPLACE(@logged_invocation_command,
            N'@Databases = N''' + REPLACE(ISNULL(@Databases, DB_NAME()), N'''', N'''''') + N'''',
            N'@Databases = N''[obfuscated]''');
        IF @ExcludeDatabases IS NOT NULL
            SET @logged_invocation_command = REPLACE(@logged_invocation_command,
                N'@ExcludeDatabases = N''' + REPLACE(@ExcludeDatabases, N'''', N'''''') + N'''',
                N'@ExcludeDatabases = N''[obfuscated]''');
        IF @Tables IS NOT NULL
            SET @logged_invocation_command = REPLACE(@logged_invocation_command,
                N'@Tables = N''' + REPLACE(@Tables, N'''', N'''''') + N'''',
                N'@Tables = N''[obfuscated]''');
        IF @ExcludeTables IS NOT NULL
            SET @logged_invocation_command = REPLACE(@logged_invocation_command,
                N'@ExcludeTables = N''' + REPLACE(@ExcludeTables, N'''', N'''''') + N'''',
                N'@ExcludeTables = N''[obfuscated]''');
        IF @OutputTable IS NOT NULL
            SET @logged_invocation_command = REPLACE(@logged_invocation_command,
                N'@OutputTable = N''' + REPLACE(@OutputTable, N'''', N'''''') + N'''',
                N'@OutputTable = N''[obfuscated]''');
        IF @ObfuscateSeed IS NOT NULL
            SET @logged_invocation_command = REPLACE(@logged_invocation_command,
                N'@ObfuscateSeed = N''' + REPLACE(@ObfuscateSeed, N'''', N'''''') + N'''',
                N'@ObfuscateSeed = N''***''');
    END

    RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;
    RAISERROR(N' sp_HeapDoctor - Heap Forwarded Record Mitigation', 10, 1) WITH NOWAIT;
    RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;
    RAISERROR(N'', 10, 1) WITH NOWAIT;

    SET @Msg = N'Version:     ' + @Version;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    SET @Msg = N'Edition:     ' + @Edition;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    SET @Msg = N'Online ops:  ' + CASE WHEN @Online = 1 THEN N'YES' ELSE N'NO' END;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    SET @Msg = N'CPU source:  ' + @CpuSourceUpper;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    SET @Msg = N'Mode:        ' + CASE WHEN @PlanOnly = 1 THEN N'PLAN ONLY' ELSE N'EXECUTE' END;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    SET @Msg = N'Scan mode:   ' + @ScanMode
             + CASE @ScanMode
                   WHEN N'SAMPLED' THEN N' (forwarded record counts are estimates)'
                   WHEN N'DETAILED' THEN N' (accurate counts, slower scan)'
                   ELSE N'' END;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

    /* #65: Deprecation advisory for sp_trace_generateevent on SQL 2022+ */
    IF CONVERT(integer, SERVERPROPERTY(N'ProductMajorVersion')) >= 16
        RAISERROR(N'ADVISORY: sp_trace_generateevent (SQL Trace) is deprecated in SQL 2022+. See tools/sp_HeapDoctor_XE_Session.sql for Extended Events monitoring.', 10, 1) WITH NOWAIT;

    /* Resume mode flag (set to 1 when @ResumeRunID loads targets from CommandLog) */
    DECLARE @resume_loaded bit = 0;
    DECLARE @resume_xml xml = NULL;

    /*-------------------------------------------------------------------------- */
    /* Merge @ExcludeDatabases / @ExcludeTables into @Databases / @Tables. */
    /* These are written AFTER @invocation_command so the audit log preserves */
    /* the user's original (separate) param values, while the downstream */
    /* recursive-CTE parsers (regions 07/08) see a single combined list. */
    /*-------------------------------------------------------------------------- */
    IF @ExcludeDatabases IS NOT NULL
    BEGIN
        DECLARE @ExcludeDbTail nvarchar(max) = N'';
        SELECT @ExcludeDbTail = STRING_AGG(N', -' + LTRIM(RTRIM(value)), N'')
        FROM STRING_SPLIT(@ExcludeDatabases, N',')
        WHERE LTRIM(RTRIM(value)) <> N'';
        IF @Databases IS NULL
            SET @Databases = N'USER_DATABASES';
        SET @Databases = @Databases + ISNULL(@ExcludeDbTail, N'');
    END

    IF @ExcludeTables IS NOT NULL
    BEGIN
        DECLARE @ExcludeTblTail nvarchar(max) = N'';
        SELECT @ExcludeTblTail = STRING_AGG(N', -' + LTRIM(RTRIM(value)), N'')
        FROM STRING_SPLIT(@ExcludeTables, N',')
        WHERE LTRIM(RTRIM(value)) <> N'';
        IF @Tables IS NULL
            SET @Tables = N'%';
        SET @Tables = @Tables + ISNULL(@ExcludeTblTail, N'');
    END

    /*-------------------------------------------------------------------------- */
    /* Parallel mode (Phase A): queue init + leader election */
    /* */
    /* Uses Ola Hallengren's dbo.Queue as the parent (one row per unique run) */
    /* and an auto-created dbo.QueueHeapRebuild child holding per-target work. */
    /* All sessions invoking the SAME EXECUTE (same @invocation_command) join the */
    /* same QueueID. The first session to INSERT into dbo.Queue is the leader */
    /* and runs discovery; subsequent sessions are workers and skip discovery. */
    /* */
    /* Deferred to Phase B: dead-worker recovery, mop-up discovery, orphan */
    /* sweep, parameter fingerprint conflict detection. */
    /*-------------------------------------------------------------------------- */
    DECLARE @queue_id           integer = NULL;
    DECLARE @parallel_is_leader bit     = 1;  /* irrelevant unless @HeapsInParallel = 'Y' */
    DECLARE @parallel_worker    bit     = 0;  /* 1 = skip discovery (load targets from queue) */
    DECLARE @parallel_request_id integer = NULL;
    DECLARE @parallel_request_start_time datetime = NULL;

    IF @HeapsInParallel = N'Y'
    BEGIN
        RAISERROR(N'', 10, 1) WITH NOWAIT;
        RAISERROR(N'Parallel mode: Initializing work queue...', 10, 1) WITH NOWAIT;

        DECLARE @queue_schema_lock_result integer;
        EXECUTE @queue_schema_lock_result = sys.sp_getapplock
            @Resource = N'sp_HeapDoctor_QueueHeapRebuild_DDL',
            @LockMode = N'Exclusive',
            @LockOwner = N'Session',
            @LockTimeout = 60000;

        IF @queue_schema_lock_result < 0
        BEGIN
            RAISERROR(N'Could not acquire the queue schema lock for parallel initialization.', 16, 1);
            RETURN 1;
        END

        BEGIN TRY
        /* Auto-create dbo.QueueHeapRebuild if missing (matches sp_StatUpdate pattern) */
        IF OBJECT_ID(N'dbo.QueueHeapRebuild', N'U') IS NULL
        BEGIN
            RAISERROR(N'Creating dbo.QueueHeapRebuild table for parallel processing...', 10, 1) WITH NOWAIT;

            CREATE TABLE dbo.QueueHeapRebuild
            (
                QueueID                integer        NOT NULL,
                DatabaseName           sysname        NOT NULL,
                SchemaName             sysname        NOT NULL,
                TableName              sysname        NOT NULL,
                ObjectID               bigint         NOT NULL,
                SortOrder              integer        NOT NULL DEFAULT 0,
                ActionChosen           varchar(32)    NOT NULL,
                PageCount              bigint         NULL,
                RecordCount            bigint         NULL,
                ForwardedRecordCount   bigint         NULL,
                ForwardedPct           decimal(6,2)   NULL,
                EstLogMB               decimal(18,2)  NULL,
                HeapCompression        tinyint        NULL,
                ReplicationHint        varchar(20)    NULL,
                LockEscalation         tinyint        NULL,
                HasFkReferences        bit            NULL,
                FkRefCount             integer        NULL,
                IsTemporalHistory      bit            NULL,
                TemporalParentSchema   sysname        NULL,
                TemporalParentTable    sysname        NULL,
                KeySourceIndex         sysname        NULL,
                UsageHint              varchar(30)    NULL,
                QsPlanCount            integer        NULL,
                WarningSeverity        varchar(16)    NULL,
                HasForcedPlans         bit            NULL,
                CommandText            nvarchar(max)  NOT NULL,
                CiDropCommand          nvarchar(max)  NULL,
                VerifyCommand          nvarchar(max)  NULL,
                TableStartTime         datetime2(7)   NULL,
                TableEndTime           datetime2(7)   NULL,
                SessionID              smallint       NULL,
                ClaimLoginTime         datetime       NULL,
                Status                 varchar(20)    NULL,
                ErrorMessage           nvarchar(2000) NULL,
                CONSTRAINT PK_QueueHeapRebuild
                    PRIMARY KEY CLUSTERED (QueueID, DatabaseName, SchemaName, TableName),
                CONSTRAINT FK_QueueHeapRebuild_Queue
                    FOREIGN KEY (QueueID) REFERENCES dbo.Queue (QueueID)
            );

            CREATE NONCLUSTERED INDEX IX_QueueHeapRebuild_Unclaimed
                ON dbo.QueueHeapRebuild (QueueID, SortOrder)
                INCLUDE (DatabaseName, SchemaName, TableName, ObjectID, ActionChosen)
                WHERE TableStartTime IS NULL;

            /* ROWLOCK+READPAST hints lose effectiveness if lock escalation kicks in */
            ALTER TABLE dbo.QueueHeapRebuild SET (LOCK_ESCALATION = DISABLE);

            RAISERROR(N'Created dbo.QueueHeapRebuild table and indexes.', 10, 1) WITH NOWAIT;
        END

        /* Add diagnostic and safety fields when upgrading an existing queue table. */
        IF COL_LENGTH(N'dbo.QueueHeapRebuild', N'KeySourceIndex') IS NULL
            ALTER TABLE dbo.QueueHeapRebuild ADD KeySourceIndex sysname NULL;
        IF COL_LENGTH(N'dbo.QueueHeapRebuild', N'UsageHint') IS NULL
            ALTER TABLE dbo.QueueHeapRebuild ADD UsageHint varchar(30) NULL;
        IF COL_LENGTH(N'dbo.QueueHeapRebuild', N'QsPlanCount') IS NULL
            ALTER TABLE dbo.QueueHeapRebuild ADD QsPlanCount integer NULL;
        IF COL_LENGTH(N'dbo.QueueHeapRebuild', N'WarningSeverity') IS NULL
            ALTER TABLE dbo.QueueHeapRebuild ADD WarningSeverity varchar(16) NULL;
        IF COL_LENGTH(N'dbo.QueueHeapRebuild', N'HasForcedPlans') IS NULL
            ALTER TABLE dbo.QueueHeapRebuild ADD HasForcedPlans bit NULL;

            EXECUTE sys.sp_releaseapplock
                @Resource = N'sp_HeapDoctor_QueueHeapRebuild_DDL',
                @LockOwner = N'Session';
        END TRY
        BEGIN CATCH
            EXECUTE sys.sp_releaseapplock
                @Resource = N'sp_HeapDoctor_QueueHeapRebuild_DDL',
                @LockOwner = N'Session';
            THROW;
        END CATCH;

        /* Join only a queue whose discovery or target work still has a live request. */
        SELECT TOP (1) @queue_id = q.QueueID
        FROM dbo.Queue AS q
        WHERE q.SchemaName = N'dbo'
          AND q.ObjectName = N'sp_HeapDoctor'
          AND q.Parameters = @invocation_command
          AND (
              EXISTS
              (
                  SELECT 1
                  FROM sys.dm_exec_requests AS r
                  WHERE r.session_id = q.SessionID
                    AND r.request_id = q.RequestID
                    AND r.start_time = q.RequestStartTime
              )
              OR EXISTS
              (
                  SELECT 1
                  FROM dbo.QueueHeapRebuild AS qhr
                  JOIN sys.dm_exec_requests AS r ON r.session_id = qhr.SessionID
                  JOIN sys.dm_exec_sessions AS s ON s.session_id = qhr.SessionID
                                                AND s.login_time = qhr.ClaimLoginTime
                  WHERE qhr.QueueID = q.QueueID
                    AND qhr.TableStartTime IS NOT NULL
                    AND qhr.TableEndTime IS NULL
              )
          )
        ORDER BY q.QueueID DESC;

        IF @queue_id IS NULL
        BEGIN
            /* Execution validation rejects caller transactions before the queue is initialized. */
            BEGIN TRY
                BEGIN TRANSACTION;

            SELECT TOP (1) @queue_id = q.QueueID
            FROM dbo.Queue AS q WITH (UPDLOCK, HOLDLOCK)
            WHERE q.SchemaName = N'dbo'
              AND q.ObjectName = N'sp_HeapDoctor'
              AND q.Parameters = @invocation_command
              AND (
                  EXISTS
                  (
                      SELECT 1
                      FROM sys.dm_exec_requests AS r
                      WHERE r.session_id = q.SessionID
                        AND r.request_id = q.RequestID
                        AND r.start_time = q.RequestStartTime
                  )
                  OR EXISTS
                  (
                      SELECT 1
                      FROM dbo.QueueHeapRebuild AS qhr
                      JOIN sys.dm_exec_requests AS r ON r.session_id = qhr.SessionID
                      JOIN sys.dm_exec_sessions AS s ON s.session_id = qhr.SessionID
                                                    AND s.login_time = qhr.ClaimLoginTime
                      WHERE qhr.QueueID = q.QueueID
                        AND qhr.TableStartTime IS NOT NULL
                        AND qhr.TableEndTime IS NULL
                  )
              )
            ORDER BY q.QueueID DESC;

            IF @queue_id IS NULL
            BEGIN
                SELECT @parallel_request_id = r.request_id,
                       @parallel_request_start_time = r.start_time
                FROM sys.dm_exec_requests AS r
                WHERE r.session_id = @@SPID;

                INSERT INTO dbo.Queue
                    (SchemaName, ObjectName, Parameters, QueueStartTime, SessionID, RequestID, RequestStartTime)
                SELECT N'dbo', N'sp_HeapDoctor', @invocation_command, SYSDATETIME(), @@SPID,
                       @parallel_request_id, @parallel_request_start_time;

                SET @queue_id = CONVERT(integer, SCOPE_IDENTITY());
                SET @parallel_is_leader = 1;

                /* Acquire Discovery applock BEFORE committing dbo.Queue. This holds workers in
                   their Shared-lock wait until the leader has finished populating the queue.
                   Without this, workers race ahead, see an empty queue, and exit immediately. */
                EXECUTE @disc_lock_result = sp_getapplock
                    @Resource    = N'sp_HeapDoctor_Discovery',
                    @LockMode    = N'Exclusive',
                    @LockOwner   = N'Session',
                    @LockTimeout = 0;

                IF @disc_lock_result < 0
                    RAISERROR(N'Could not acquire the discovery lock for parallel initialization.', 16, 1);

                DECLARE @LeaderMsg nvarchar(200) = N'  This session is the LEADER (QueueID = ' + CONVERT(nvarchar(10), @queue_id) + N'). Running discovery...';
                RAISERROR(@LeaderMsg, 10, 1) WITH NOWAIT;
            END
            ELSE
            BEGIN
                SET @parallel_is_leader = 0;
                SET @parallel_worker    = 1;
            END

                COMMIT TRANSACTION;
            END TRY
            BEGIN CATCH
                IF XACT_STATE() <> 0
                    ROLLBACK TRANSACTION;
                ;THROW;
            END CATCH
        END
        ELSE
        BEGIN
            SET @parallel_is_leader = 0;
            SET @parallel_worker    = 1;
        END

        IF @parallel_worker = 1
        BEGIN
            DECLARE @WorkerMsg nvarchar(200) = N'  This session is a WORKER (joining QueueID = ' + CONVERT(nvarchar(10), @queue_id) + N'). Waiting for leader to populate queue...';
            RAISERROR(@WorkerMsg, 10, 1) WITH NOWAIT;

            /* Wait for leader's Discovery applock to release (Shared mode blocks behind Exclusive).
               Once acquired, leader has finished populating dbo.QueueHeapRebuild. Release immediately. */
            DECLARE @worker_wait_result integer;
            EXECUTE @worker_wait_result = sp_getapplock
                @Resource    = N'sp_HeapDoctor_Discovery',
                @LockMode    = N'Shared',
                @LockOwner   = N'Session',
                @LockTimeout = 120000;  /* 2 minute cap; discovery on huge instances shouldn't exceed this */

            IF @worker_wait_result >= 0
            BEGIN
                EXECUTE sp_releaseapplock @Resource = N'sp_HeapDoctor_Discovery', @LockOwner = N'Session';
                RAISERROR(N'  Leader finished discovery; worker starting consumer loop.', 10, 1) WITH NOWAIT;
            END
            ELSE
            BEGIN
                RAISERROR(N'  WARNING: Worker timed out waiting for leader''s Discovery applock. Proceeding with current queue state.', 10, 1) WITH NOWAIT;
            END
        END
    END

/*#endregion 06-ENVIRONMENT */

/*#region 07-DATABASES-PARSE /* @Databases recursive CTE parser */ */
    /*-------------------------------------------------------------------------- */
    /* Parse @Databases (Ola Hallengren pattern) */
    /* Supports: USER_DATABASES, ALL_DATABASES, SYSTEM_DATABASES, */
    /*           AVAILABILITY_GROUP_DATABASES, wildcards (%), exclusions (-), */
    /*           comma-separated list */
    /*-------------------------------------------------------------------------- */
    DECLARE @SelectedDatabases TABLE
    (
        DatabaseItem          nvarchar(256) NOT NULL,
        DatabaseType          char(1)       NULL, /* S=system, U=user */
        AvailabilityGroup     bit           NULL,
        StartPosition         integer           NOT NULL,
        Selected              bit           NOT NULL
    );

    DECLARE @tmpDatabases TABLE
    (
        ID                    integer           IDENTITY(1,1) NOT NULL PRIMARY KEY,
        DatabaseName          sysname       NOT NULL,
        DatabaseType          char(1)       NOT NULL,
        AvailabilityGroup     bit           NOT NULL DEFAULT 0,
        Selected              bit           NOT NULL DEFAULT 0,
        Completed             bit           NOT NULL DEFAULT 0
    );

    IF @Databases IS NOT NULL
    BEGIN
        SELECT @Databases = LTRIM(RTRIM(REPLACE(REPLACE(@Databases, CHAR(10), N''), CHAR(13), N'')));

        ;WITH DatabaseSplitter AS
        (
            SELECT
                DatabaseItem = LTRIM(RTRIM(
                    CASE
                        WHEN CHARINDEX(N',', @Databases) > 0
                        THEN SUBSTRING(@Databases, 1, CHARINDEX(N',', @Databases) - 1)
                        ELSE @Databases
                    END
                )),
                Remainder =
                    CASE
                        WHEN CHARINDEX(N',', @Databases) > 0
                        THEN SUBSTRING(@Databases, CHARINDEX(N',', @Databases) + 1, LEN(@Databases))
                        ELSE N''
                    END,
                StartPosition = 1

            UNION ALL

            SELECT
                DatabaseItem = LTRIM(RTRIM(
                    CASE
                        WHEN CHARINDEX(N',', Remainder) > 0
                        THEN SUBSTRING(Remainder, 1, CHARINDEX(N',', Remainder) - 1)
                        ELSE Remainder
                    END
                )),
                Remainder =
                    CASE
                        WHEN CHARINDEX(N',', Remainder) > 0
                        THEN SUBSTRING(Remainder, CHARINDEX(N',', Remainder) + 1, DATALENGTH(Remainder))
                        ELSE N''
                    END,
                StartPosition = StartPosition + 1
            FROM DatabaseSplitter
            WHERE DATALENGTH(Remainder) > 0
        ),
        Databases2 AS
        (
            SELECT
                DatabaseItem =
                    CASE
                        WHEN DatabaseItem LIKE N'-%'
                        THEN LTRIM(STUFF(DatabaseItem, 1, 1, N''))
                        ELSE DatabaseItem
                    END,
                StartPosition,
                Selected =
                    CASE
                        WHEN DatabaseItem LIKE N'-%'
                        THEN CONVERT(bit, 0)
                        ELSE CONVERT(bit, 1)
                    END
            FROM DatabaseSplitter
            WHERE DatabaseItem <> N''
        ),
        Databases3 AS
        (
            SELECT
                DatabaseItem =
                    CASE
                        WHEN DatabaseItem IN (N'ALL_DATABASES', N'SYSTEM_DATABASES',
                                              N'USER_DATABASES', N'AVAILABILITY_GROUP_DATABASES')
                        THEN N'%'
                        ELSE DatabaseItem
                    END,
                DatabaseType =
                    CASE
                        WHEN DatabaseItem = N'SYSTEM_DATABASES' THEN 'S'
                        WHEN DatabaseItem = N'USER_DATABASES' THEN 'U'
                        /* ALL_DATABASES has no user/system type restriction. */
                        ELSE NULL
                    END,
                AvailabilityGroup =
                    CASE
                        WHEN DatabaseItem = N'AVAILABILITY_GROUP_DATABASES'
                        THEN CONVERT(bit, 1)
                        ELSE NULL
                    END,
                StartPosition,
                Selected
            FROM Databases2
        )
        INSERT INTO @SelectedDatabases
            (DatabaseItem, DatabaseType, AvailabilityGroup, StartPosition, Selected)
        SELECT DatabaseItem, DatabaseType, AvailabilityGroup, StartPosition, Selected
        FROM Databases3
        OPTION (MAXRECURSION 0);
    END

    INSERT INTO @tmpDatabases (DatabaseName, DatabaseType, AvailabilityGroup, Selected, Completed)
    SELECT
        d.name,
        CASE
            WHEN d.name IN (N'master', N'msdb', N'model') OR d.is_distributor = 1
            THEN 'S'
            ELSE 'U'
        END,
        CASE
            WHEN EXISTS
            (
                SELECT 1
                FROM sys.dm_hadr_database_replica_states AS drs
                WHERE drs.database_id = d.database_id
                AND   drs.is_local = 1
            )
            THEN CONVERT(bit, 1)
            ELSE CONVERT(bit, 0)
        END,
        0, /* Selected */
        0 /* Completed */
    FROM sys.databases AS d
    WHERE d.name NOT IN (N'tempdb', N'rdsadmin')   /* rdsadmin is internal to Amazon RDS */
    AND   d.source_database_id IS NULL
    AND   d.state = 0
    AND   d.is_read_only = 0
    AND   NOT EXISTS
    (
        /* Exclude AG secondary replicas (cannot rebuild on secondary) */
        SELECT 1
        FROM sys.dm_hadr_database_replica_states AS drs
        WHERE drs.database_id = d.database_id
        AND   drs.is_local = 1
        AND   drs.is_primary_replica = 0
    );

    /* Apply inclusions */
    UPDATE td
    SET td.Selected = sd.Selected
    FROM @tmpDatabases AS td
    INNER JOIN @SelectedDatabases AS sd
        ON td.DatabaseName LIKE REPLACE(sd.DatabaseItem, N'_', N'[_]')
        AND (td.DatabaseType = sd.DatabaseType OR sd.DatabaseType IS NULL)
        AND (td.AvailabilityGroup = sd.AvailabilityGroup OR sd.AvailabilityGroup IS NULL)
    WHERE sd.Selected = 1;

    /* Apply exclusions (must come after inclusions) */
    UPDATE td
    SET td.Selected = sd.Selected
    FROM @tmpDatabases AS td
    INNER JOIN @SelectedDatabases AS sd
        ON td.DatabaseName LIKE REPLACE(sd.DatabaseItem, N'_', N'[_]')
        AND (td.DatabaseType = sd.DatabaseType OR sd.DatabaseType IS NULL)
        AND (td.AvailabilityGroup = sd.AvailabilityGroup OR sd.AvailabilityGroup IS NULL)
    WHERE sd.Selected = 0;

    /* Default to current database if @Databases is NULL */
    IF @Databases IS NULL
    BEGIN
        UPDATE @tmpDatabases SET Selected = 1 WHERE DatabaseName = DB_NAME();
    END

    DECLARE @DatabaseCount integer;
    SELECT @DatabaseCount = COUNT_BIG(*) FROM @tmpDatabases WHERE Selected = 1;

    IF @DatabaseCount = 0
    BEGIN
        RAISERROR(N'No databases matched the @Databases pattern.', 16, 1);
    END

    SET @Msg = N'Databases:   ' + CONVERT(nvarchar(10), @DatabaseCount) + N' selected';
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

    IF @Tables IS NOT NULL
    BEGIN
        /* Escape % as %% for RAISERROR format-string safety */
        SET @Msg = N'Tables:      filtered (' + REPLACE(@Tables, N'%', N'%%') + N')';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    END

    IF @Debug = 1
    BEGIN
        RAISERROR(N'', 10, 1) WITH NOWAIT;
        DECLARE @dbg_CanOnline integer = CONVERT(integer, @CanOnline), @dbg_Online integer = CONVERT(integer, @Online);
        RAISERROR(N'[DEBUG] EngineEdition = %d, CanOnline = %d, Online = %d', 10, 1, @EngineEdition, @dbg_CanOnline, @dbg_Online) WITH NOWAIT;

        /* #24: Hardware context for troubleshooting */
        BEGIN TRY
            DECLARE @dbg_schedulers integer, @dbg_memory_gb integer, @dbg_numa integer;
            DECLARE @dbg_uptime_hrs decimal(10,1);
            SELECT @dbg_schedulers = cpu_count,
                   @dbg_memory_gb = CONVERT(integer, physical_memory_kb / 1048576.0),
                   @dbg_numa = ISNULL(numa_node_count, 1),
                   @dbg_uptime_hrs = CONVERT(decimal(10,1), DATEDIFF(MINUTE, sqlserver_start_time, GETUTCDATE()) / 60.0)
            FROM sys.dm_os_sys_info;
            RAISERROR(N'[DEBUG] Schedulers = %d, Physical Memory = %d GB, NUMA nodes = %d', 10, 1, @dbg_schedulers, @dbg_memory_gb, @dbg_numa) WITH NOWAIT;
            SET @Msg = N'[DEBUG] SQL uptime = ' + CONVERT(nvarchar(20), @dbg_uptime_hrs) + N' hours';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END TRY
        BEGIN CATCH
            RAISERROR(N'[DEBUG] Hardware info unavailable.', 10, 1) WITH NOWAIT;
        END CATCH

        RAISERROR(N'[DEBUG] Selected databases:', 10, 1) WITH NOWAIT;

        DECLARE @dbg_cursor sysname;
        DECLARE dbg_db CURSOR LOCAL FAST_FORWARD FOR
            SELECT DatabaseName FROM @tmpDatabases WHERE Selected = 1 ORDER BY ID;
        OPEN dbg_db;
        FETCH NEXT FROM dbg_db INTO @dbg_cursor;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @Msg = N'[DEBUG]   ' + @dbg_cursor;
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            FETCH NEXT FROM dbg_db INTO @dbg_cursor;
        END
        CLOSE dbg_db;
        DEALLOCATE dbg_db;
    END

    RAISERROR(N'', 10, 1) WITH NOWAIT;

/*#endregion 07-DATABASES-PARSE */

/*#region 08-TABLES-PARSE /* @Tables recursive CTE parser, #SelectedTables */ */
    /*-------------------------------------------------------------------------- */
    /* Parse @Tables (Ola Hallengren pattern) */
    /* Supports: schema.table, wildcards (%), exclusions (-), comma-separated. */
    /* Schema is optional; if omitted, defaults to % (any schema). */
    /* #SelectedTables is visible inside sp_executesql discovery SQL. */
    /*-------------------------------------------------------------------------- */
    IF OBJECT_ID('tempdb..#SelectedTables') IS NOT NULL DROP TABLE #SelectedTables;

    CREATE TABLE #SelectedTables
    (
        SchemaPattern   nvarchar(256) NOT NULL,
        TablePattern    nvarchar(256) NOT NULL,
        Selected        bit           NOT NULL
    );

    IF @Tables IS NOT NULL
    BEGIN
        SELECT @Tables = LTRIM(RTRIM(REPLACE(REPLACE(@Tables, CHAR(10), N''), CHAR(13), N'')));

        ;WITH TableSplitter AS
        (
            SELECT
                TableItem = LTRIM(RTRIM(
                    CASE
                        WHEN CHARINDEX(N',', @Tables) > 0
                        THEN SUBSTRING(@Tables, 1, CHARINDEX(N',', @Tables) - 1)
                        ELSE @Tables
                    END
                )),
                Remainder =
                    CASE
                        WHEN CHARINDEX(N',', @Tables) > 0
                        THEN SUBSTRING(@Tables, CHARINDEX(N',', @Tables) + 1, LEN(@Tables))
                        ELSE N''
                    END

            UNION ALL

            SELECT
                TableItem = LTRIM(RTRIM(
                    CASE
                        WHEN CHARINDEX(N',', Remainder) > 0
                        THEN SUBSTRING(Remainder, 1, CHARINDEX(N',', Remainder) - 1)
                        ELSE Remainder
                    END
                )),
                Remainder =
                    CASE
                        WHEN CHARINDEX(N',', Remainder) > 0
                        THEN SUBSTRING(Remainder, CHARINDEX(N',', Remainder) + 1, DATALENGTH(Remainder))
                        ELSE N''
                    END
            FROM TableSplitter
            WHERE DATALENGTH(Remainder) > 0
        ),
        Tables2 AS
        (
            /* Extract exclusion prefix (-) */
            SELECT
                TableItem =
                    CASE
                        WHEN TableItem LIKE N'-%'
                        THEN LTRIM(STUFF(TableItem, 1, 1, N''))
                        ELSE TableItem
                    END,
                Selected =
                    CASE
                        WHEN TableItem LIKE N'-%'
                        THEN CONVERT(bit, 0)
                        ELSE CONVERT(bit, 1)
                    END
            FROM TableSplitter
            WHERE TableItem <> N''
        ),
        Tables3 AS
        (
            /* Split schema.table on dot; default schema to % if not specified */
            SELECT
                SchemaPattern =
                    CASE
                        WHEN CHARINDEX(N'.', TableItem) > 0
                        THEN LEFT(TableItem, CHARINDEX(N'.', TableItem) - 1)
                        ELSE N'%'
                    END,
                TablePattern =
                    CASE
                        WHEN CHARINDEX(N'.', TableItem) > 0
                        THEN SUBSTRING(TableItem, CHARINDEX(N'.', TableItem) + 1, LEN(TableItem))
                        ELSE TableItem
                    END,
                Selected
            FROM Tables2
        )
        INSERT INTO #SelectedTables (SchemaPattern, TablePattern, Selected)
        SELECT SchemaPattern, TablePattern, Selected
        FROM Tables3
        OPTION (MAXRECURSION 0);

        IF @Debug = 1
        BEGIN
            DECLARE @tbl_include_count integer, @tbl_exclude_count integer;
            SELECT @tbl_include_count = SUM(CASE WHEN Selected = 1 THEN 1 ELSE 0 END),
                   @tbl_exclude_count = SUM(CASE WHEN Selected = 0 THEN 1 ELSE 0 END)
            FROM #SelectedTables;
            SET @Msg = N'[DEBUG] @Tables: ' + CONVERT(nvarchar(10), @tbl_include_count) + N' include pattern(s), '
                     + CONVERT(nvarchar(10), @tbl_exclude_count) + N' exclude pattern(s)';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

/*#endregion 08-TABLES-PARSE */

/*#region 09-TEMP-TABLES /* #Targets and #ExecLog creation */ */
    /*-------------------------------------------------------------------------- */
    /* Temp tables (shared across database iterations) */
    /*-------------------------------------------------------------------------- */
    IF OBJECT_ID('tempdb..#Targets') IS NOT NULL DROP TABLE #Targets;

    CREATE TABLE #Targets
    (
        target_id                integer            IDENTITY(1,1) NOT NULL PRIMARY KEY,
        database_name            sysname        NOT NULL,
        object_id                integer            NOT NULL,
        schema_name              sysname        NOT NULL,
        table_name               sysname        NOT NULL,
        page_count               bigint         NOT NULL,
        record_count             bigint         NULL,
        forwarded_record_count   bigint         NOT NULL,
        forwarded_pct            decimal(6,2)   NOT NULL,
        forwarded_fetch_count    bigint         NULL,
        avg_page_space_pct       decimal(5,2)   NULL,
        avg_frag_pct             decimal(5,2)   NULL,
        ghost_record_count       bigint         NULL,
        total_cpu_ms             bigint         NULL,
        ranking_basis            varchar(20)    NOT NULL DEFAULT 'FWD_PCT',
        nci_count                integer            NOT NULL DEFAULT 0,
        disabled_nci_count       integer        NOT NULL DEFAULT 0, /* #239: discovery snapshot only */
        key_source_index         sysname        NULL,
        temp_key_cols            nvarchar(max)  NULL,
        has_lob_columns          bit            NOT NULL DEFAULT 0,
        action_chosen            varchar(32)    NOT NULL,
        command_text             nvarchar(max)  NOT NULL,
        ci_drop_command          nvarchar(max)  NULL,
        est_pages_per_sec        float          NULL,
        est_seconds              integer            NULL,
        est_duration             nvarchar(20)   NULL,
        qs_snapshot_time_utc     datetime2(3)   NULL,
        qs_total_logical_reads   bigint         NULL,
        qs_total_physical_reads  bigint         NULL,
        qs_total_duration_ms     bigint         NULL,
        qs_total_executions      bigint         NULL,
        qs_plan_count            integer            NULL,
        qs_query_count           integer            NULL,
        qs_query_hashes          nvarchar(max)  NULL,
        usage_hint               varchar(30)    NULL,
        ranking_score            decimal(8,4)   NULL,
        heap_compression         tinyint        NOT NULL DEFAULT 0,
        replication_hint         varchar(20)    NULL,
        lock_escalation          tinyint        NOT NULL DEFAULT 0,
        partition_count          integer            NOT NULL DEFAULT 1,
        has_schema_bound_views   bit            NOT NULL DEFAULT 0,
        has_indexed_views        bit            NOT NULL DEFAULT 0,
        data_space_name          sysname        NULL,
        has_fk_references        bit            NOT NULL DEFAULT 0,
        fk_ref_count             integer            NOT NULL DEFAULT 0,
        page_io_latch_wait_count bigint         NULL,
        page_io_latch_wait_ms    bigint         NULL,
        filtered_nci_count       integer            NOT NULL DEFAULT 0, /* #99: filtered NCIs on this heap */
        is_temporal_history      bit            NOT NULL DEFAULT 0, /* #84: temporal history table */
        temporal_parent_schema   sysname        NULL, /* #84: parent versioned table schema */
        temporal_parent_table    sysname        NULL, /* #84: parent versioned table name */
        verify_command           nvarchar(max)  NULL,
        prev_forwarded_pct       decimal(6,2)   NULL,
        rebuilds_in_90d          integer            NULL,
        size_mb                  decimal(18,2)  NULL,
        est_space_savings_mb     decimal(18,2)  NULL,
        est_ci_swap_overhead_mb  decimal(18,2)  NULL,
        est_log_mb               decimal(18,2)  NULL,
        /* #185: advisory severity tier. Structural signals decide WHETHER to warn;
           footprint only decides HOW LOUDLY. See the single decision below. */
        warning_severity         varchar(16)    NULL,
        /* #185: forced plans are a structural churn signal. Computed in discovery
           (it also gates CI swap there) and now carried through so the severity
           decision can see it. Defaults to 0 on the resume path, whose XML
           predates this column. */
        has_forced_plans         bit            NOT NULL DEFAULT 0,
        days_since_last_rebuild  integer            NULL,
        sort_order               integer            NOT NULL DEFAULT 0,
        /* Obfuscation: pseudo_ columns hold pseudonyms when @ObfuscateKey is provided. */
        /* Real columns remain untouched for TOCTOU checks, execution, and RAISERROR. */
        pseudo_database_name     sysname        NULL,
        pseudo_schema_name       sysname        NULL,
        pseudo_table_name        sysname        NULL,
        pseudo_key_index         sysname        NULL,
        pseudo_temp_key_cols     nvarchar(max)  NULL,
        pseudo_filegroup_name    sysname        NULL,
        pseudo_command_text      nvarchar(max)  NULL,
        pseudo_ci_drop           nvarchar(max)  NULL,
        pseudo_verify_cmd        nvarchar(max)  NULL
    );

    CREATE TABLE #ExecLog
    (
        target_id     integer           NOT NULL,
        database_name sysname       NOT NULL,
        full_name     nvarchar(512) NOT NULL,
        action        varchar(32)   NOT NULL,
        start_time    datetime2(3)  NOT NULL,
        end_time      datetime2(3)  NULL,
        succeeded     bit           NULL,
        error_number  integer           NULL,
        error_message nvarchar(4000) NULL,
        /*
        #187: a CI swap whose DROP failed leaves the table CLUSTERED and needing
        manual remediation, yet the success counter still advances. Without this
        flag that outcome is indistinguishable from a clean success.
        */
        recovery_required bit          NOT NULL DEFAULT 0
    );

/*#endregion 09-TEMP-TABLES */

/*#region 10-RESUME-LOAD /* @ResumeRunID loading from HEAP_SCAN_SUMMARY XML */ */
    /*-------------------------------------------------------------------------- */
    /* @ResumeRunID: load targets from a prior plan-only HEAP_SCAN_SUMMARY */
    /*-------------------------------------------------------------------------- */
    IF @ResumeRunID IS NOT NULL
    BEGIN
        /* Mutual exclusivity */
        IF @RevealKey IS NOT NULL
        BEGIN
            RAISERROR(N'@ResumeRunID and @RevealKey cannot be used together.', 16, 1);
        END

        /* CommandLog must exist */
        IF @commandlog_exists = 0
        BEGIN
            RAISERROR(N'@ResumeRunID requires dbo.CommandLog (stores the plan-only scan results).', 16, 1);
        END

        /* Look up HEAP_SCAN_SUMMARY by RunID */
        DECLARE @resume_scan_time datetime2(3);
        SELECT TOP (1) @resume_xml = ExtendedInfo, @resume_scan_time = StartTime
        FROM dbo.CommandLog
        WHERE CommandType = N'HEAP_SCAN_SUMMARY'
          AND ExtendedInfo.exist(N'/ScanSummary/RunID[text()=sql:variable("@ResumeRunID")]') = 1
        ORDER BY ID DESC;

        IF @resume_xml IS NULL
        BEGIN
            /* Check if it's an execution run (helpful error) */
            IF EXISTS (
                SELECT 1 FROM dbo.CommandLog
                WHERE CommandType = N'HEAP_REBUILD_START'
                  AND ExtendedInfo.exist(N'/Parameters/RunID[text()=sql:variable("@ResumeRunID")]') = 1
            )
            BEGIN
                SET @Msg = N'RunID ' + CONVERT(nvarchar(36), @ResumeRunID)
                         + N' is an execution run, not a plan-only scan. Use a RunID from a @PlanOnly=1 run.';
                RAISERROR(@Msg, 16, 1);
            END
            ELSE
            BEGIN
                SET @Msg = N'No plan-only scan found for RunID ' + CONVERT(nvarchar(36), @ResumeRunID)
                         + N'. Run sp_HeapDoctor with @PlanOnly=1, @LogToTable=''Y'' first.';
                RAISERROR(@Msg, 16, 1);
            END
        END

        /* Version match check */
        DECLARE @resume_version nvarchar(20) = @resume_xml.value(N'(/ScanSummary/Version)[1]', N'nvarchar(20)');
        IF @resume_version <> @Version
        BEGIN
            SET @Msg = N'Version mismatch: plan-only scan used v' + ISNULL(@resume_version, N'(unknown)')
                     + N' but current proc is v' + @Version
                     + N'. Re-run with @PlanOnly=1 to generate a compatible scan.';
            RAISERROR(@Msg, 16, 1);
        END

        /* Block obfuscated summaries (pseudo names stored, real names needed for execution) */
        IF @resume_xml.exist(N'/ScanSummary/ObfuscatedMappingHex[text()]') = 1
        BEGIN
            RAISERROR(N'Cannot resume from an obfuscated plan-only scan. Run without @ObfuscateKey first.', 16, 1);
        END

        /* Staleness warning: warn if plan-only scan is > 7 days old */
        IF @resume_scan_time IS NOT NULL AND DATEDIFF(DAY, @resume_scan_time, SYSDATETIME()) > 7
        BEGIN
            SET @Msg = N'WARNING: Resuming RunID ' + CONVERT(nvarchar(36), @ResumeRunID)
                     + N' which was scanned ' + CONVERT(nvarchar(10), DATEDIFF(DAY, @resume_scan_time, SYSDATETIME()))
                     + N' days ago. Forwarded record counts and structural stats may have changed. Consider a fresh scan.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END

        /* Populate #Targets from XML */
        INSERT INTO #Targets WITH (TABLOCK)
        (
            database_name, object_id, schema_name, table_name,
            page_count, record_count, forwarded_record_count, forwarded_pct,
            forwarded_fetch_count, avg_page_space_pct, avg_frag_pct, ghost_record_count,
            total_cpu_ms, ranking_basis, nci_count, key_source_index, has_lob_columns,
            action_chosen, command_text, ci_drop_command, verify_command,
            est_pages_per_sec, est_seconds, est_duration,
            usage_hint, ranking_score,
            heap_compression, replication_hint, lock_escalation,
            partition_count, has_schema_bound_views, has_indexed_views, data_space_name,
            has_fk_references, fk_ref_count,
            page_io_latch_wait_count, page_io_latch_wait_ms,
            is_temporal_history, temporal_parent_schema, temporal_parent_table,
            sort_order,
            prev_forwarded_pct, rebuilds_in_90d,
            size_mb, est_space_savings_mb, est_ci_swap_overhead_mb, est_log_mb,
            days_since_last_rebuild,
            qs_snapshot_time_utc, qs_total_logical_reads, qs_total_physical_reads,
            qs_total_duration_ms, qs_total_executions, qs_plan_count, qs_query_count,
            qs_query_hashes, has_forced_plans
        )
        SELECT
            t.c.value(N'@DatabaseName',          N'sysname'),
            0, /* object_id placeholder (only used during discovery) */
            t.c.value(N'@SchemaName',            N'sysname'),
            t.c.value(N'@TableName',             N'sysname'),
            t.c.value(N'@PageCount',             N'bigint'),
            t.c.value(N'@RecordCount',           N'bigint'),
            t.c.value(N'@ForwardedRecordCount',  N'bigint'),
            t.c.value(N'@ForwardedPct',          N'decimal(6,2)'),
            t.c.value(N'@ForwardedFetchCount',   N'bigint'),
            t.c.value(N'@AvgPageSpacePct',       N'decimal(5,2)'),
            t.c.value(N'@AvgFragPct',            N'decimal(5,2)'),
            t.c.value(N'@GhostRecordCount',      N'bigint'),
            t.c.value(N'@TotalCpuMs',            N'bigint'),
            t.c.value(N'@RankingBasis',          N'varchar(20)'),
            t.c.value(N'@NciCount',              N'int'),
            t.c.value(N'@KeySourceIndex',        N'sysname'),
            t.c.value(N'@HasLobColumns',         N'bit'),
            t.c.value(N'@ActionChosen',          N'varchar(32)'),
            t.c.value(N'@CommandText',           N'nvarchar(max)'),
            t.c.value(N'@CiDropCommand',         N'nvarchar(max)'),
            t.c.value(N'@VerifyCommand',         N'nvarchar(max)'),
            t.c.value(N'@EstPagesPerSec',        N'float'),
            t.c.value(N'@EstSeconds',            N'int'),
            t.c.value(N'@EstDuration',           N'nvarchar(20)'),
            t.c.value(N'@UsageHint',             N'varchar(30)'),
            t.c.value(N'@RankingScore',          N'decimal(8,4)'),
            t.c.value(N'@HeapCompression',       N'tinyint'),
            t.c.value(N'@ReplicationHint',       N'varchar(20)'),
            t.c.value(N'@LockEscalation',        N'tinyint'),
            ISNULL(t.c.value(N'@PartitionCount',       N'int'), 1),
            ISNULL(t.c.value(N'@HasSchemaBoundViews',  N'bit'), 0),
            ISNULL(t.c.value(N'@HasIndexedViews',      N'bit'), 0),
            t.c.value(N'@DataSpaceName',        N'sysname'),
            ISNULL(t.c.value(N'@HasFkReferences',      N'bit'), 0),
            ISNULL(t.c.value(N'@FkRefCount',           N'int'), 0),
            t.c.value(N'@PageIoLatchWaitCount',  N'bigint'),
            t.c.value(N'@PageIoLatchWaitMs',     N'bigint'),
            ISNULL(t.c.value(N'@IsTemporalHistory',    N'bit'), 0),
            t.c.value(N'@TemporalParentSchema',  N'sysname'),
            t.c.value(N'@TemporalParentTable',   N'sysname'),
            t.c.value(N'@SortOrder',             N'int'),
            t.c.value(N'@PrevForwardedPct',      N'decimal(6,2)'),
            t.c.value(N'@RebuildsIn90d',         N'int'),
            t.c.value(N'@SizeMB',               N'decimal(18,2)'),
            t.c.value(N'@EstSpaceSavingsMB',     N'decimal(18,2)'),
            t.c.value(N'@EstCiSwapOverheadMb',   N'decimal(18,2)'),
            t.c.value(N'@EstLogMB',              N'decimal(18,2)'),
            t.c.value(N'@DaysSinceLastRebuild',  N'int'),
            TRY_CONVERT(datetime2(3), t.c.value(N'@QsSnapshotTimeUtc', N'nvarchar(30)'), 126),
            t.c.value(N'@QsTotalLogicalReads',   N'bigint'),
            t.c.value(N'@QsTotalPhysicalReads',  N'bigint'),
            t.c.value(N'@QsTotalDurationMs',     N'bigint'),
            t.c.value(N'@QsTotalExecutions',     N'bigint'),
            t.c.value(N'@QsPlanCount',           N'int'),
            t.c.value(N'@QsQueryCount',          N'int'),
            t.c.value(N'@QsQueryHashes',         N'nvarchar(max)'),
            ISNULL(t.c.value(N'@HasForcedPlans', N'bit'), 0)
        FROM @resume_xml.nodes(N'/ScanSummary/Targets/Target') AS t(c);

        SET @resume_loaded = 1;

        DECLARE @resume_target_count integer = (SELECT COUNT_BIG(*) FROM #Targets);
        DECLARE @resume_cpu_source nvarchar(20) = @resume_xml.value(N'(/ScanSummary/CpuSource)[1]', N'nvarchar(20)');
        DECLARE @resume_db_count integer = @resume_xml.value(N'(/ScanSummary/DatabasesScanned)[1]', N'int');

        RAISERROR(N'', 10, 1) WITH NOWAIT;
        SET @Msg = N'RESUME MODE: loading ' + CONVERT(nvarchar(10), @resume_target_count)
                 + N' target(s) from plan-only RunID=' + CONVERT(nvarchar(36), @ResumeRunID);
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        SET @Msg = N'  Original CPU source: ' + ISNULL(@resume_cpu_source, N'NONE')
                 + N', databases scanned: ' + ISNULL(CONVERT(nvarchar(10), @resume_db_count), N'?');
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

        IF @Databases IS NOT NULL
            RAISERROR(N'  NOTE: @Databases is ignored in resume mode (targets loaded from prior scan).', 10, 1) WITH NOWAIT;

        /* Apply @Tables filter to resumed targets (post-load filter) */
        IF @Tables IS NOT NULL AND EXISTS (SELECT 1 FROM #SelectedTables)
        BEGIN
            DECLARE @pre_filter_count integer = @resume_target_count;

            /* Include filter: keep only targets matching inclusion patterns */
            IF EXISTS (SELECT 1 FROM #SelectedTables WHERE Selected = 1)
            BEGIN
                DELETE t FROM #Targets t
                WHERE NOT EXISTS (
                    SELECT 1 FROM #SelectedTables st
                    WHERE st.Selected = 1
                      AND t.schema_name LIKE REPLACE(st.SchemaPattern, N'_', N'[_]')
                      AND t.table_name  LIKE REPLACE(st.TablePattern,  N'_', N'[_]')
                );
            END

            /* Exclude filter: remove targets matching exclusion patterns */
            DELETE t FROM #Targets t
            WHERE EXISTS (
                SELECT 1 FROM #SelectedTables st
                WHERE st.Selected = 0
                  AND t.schema_name LIKE REPLACE(st.SchemaPattern, N'_', N'[_]')
                  AND t.table_name  LIKE REPLACE(st.TablePattern,  N'_', N'[_]')
            );

            DECLARE @post_filter_count integer = (SELECT COUNT_BIG(*) FROM #Targets);
            IF @post_filter_count < @pre_filter_count
            BEGIN
                DECLARE @tables_safe nvarchar(4000) = REPLACE(@Tables, N'%', N'%%');
                SET @Msg = N'  @Tables filter applied: ' + CONVERT(nvarchar(10), @pre_filter_count)
                         + N' -> ' + CONVERT(nvarchar(10), @post_filter_count)
                         + N' target(s) (' + @tables_safe + N')';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END

        /* Apply @TopN limit to resumed targets (keep top N by sort_order) */
        IF @TopN IS NOT NULL
        BEGIN
            DECLARE @pre_topn_count integer = (SELECT COUNT_BIG(*) FROM #Targets);
            IF @pre_topn_count > @TopN
            BEGIN
                DELETE FROM #Targets
                WHERE sort_order > (
                    SELECT sort_order FROM (
                        SELECT sort_order, ROW_NUMBER() OVER (ORDER BY sort_order) AS rn
                        FROM #Targets
                    ) ranked WHERE rn = @TopN
                );

                SET @Msg = N'  @TopN filter applied: ' + CONVERT(nvarchar(10), @pre_topn_count)
                         + N' -> ' + CONVERT(nvarchar(10), @TopN) + N' target(s)';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END

        /* Apply @MinDaysSinceRebuild to resumed targets (uses days_since_last_rebuild from XML) */
        IF @MinDaysSinceRebuild IS NOT NULL
        BEGIN
            DECLARE @pre_mdsrb_cnt integer = (SELECT COUNT_BIG(*) FROM #Targets);
            DELETE FROM #Targets
            WHERE days_since_last_rebuild IS NOT NULL
              AND days_since_last_rebuild < @MinDaysSinceRebuild;

            DECLARE @post_mdsrb_cnt integer = (SELECT COUNT_BIG(*) FROM #Targets);
            IF @post_mdsrb_cnt < @pre_mdsrb_cnt
            BEGIN
                SET @Msg = N'  @MinDaysSinceRebuild filter applied: ' + CONVERT(nvarchar(10), @pre_mdsrb_cnt)
                         + N' -> ' + CONVERT(nvarchar(10), @post_mdsrb_cnt)
                         + N' target(s) (threshold: ' + CONVERT(nvarchar(10), @MinDaysSinceRebuild) + N' days)';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END

        RAISERROR(N'', 10, 1) WITH NOWAIT;
    END

/*#endregion 10-RESUME-LOAD */

/*#region 11-UPTIME /* sqlserver_start_time, uptime normalization */ */
    /*-------------------------------------------------------------------------- */
    /* Uptime capture (always, for result set context and fetch-rate normalization) */
    /*-------------------------------------------------------------------------- */
    DECLARE @UptimeHours float;
    DECLARE @SqlServerStartTime datetime;
    SELECT @SqlServerStartTime = sqlserver_start_time,
           @UptimeHours = DATEDIFF(SECOND, sqlserver_start_time, GETUTCDATE()) / 3600.0
    FROM sys.dm_os_sys_info;
    /* Guard: minimum 1 hour to avoid division-by-near-zero on fresh restarts */
    SET @UptimeHours = CASE WHEN @UptimeHours < 1.0 THEN 1.0 ELSE @UptimeHours END;

/*#endregion 11-UPTIME */

/*#region 12-DISCOVERY /* Per-database discovery loop (dynamic SQL) */ */
    /*-------------------------------------------------------------------------- */
    /* Per-database discovery loop (skipped in resume mode) */
    /*-------------------------------------------------------------------------- */
    IF @resume_loaded = 0 AND @parallel_worker = 0
    BEGIN
    DECLARE
        @CurrentDatabaseName sysname,
        @CurrentDatabaseID   integer,
        @discovery_sql       nvarchar(max),
        @discovery_collation_clause nvarchar(258),
        @discovery_errors    integer = 0,
        @discovery_blocked   integer = 0,   /* #199: scans that timed out waiting for a lock */
        @heaps_filtered      integer = 0,   /* #198/#203: heaps dropped by @MinForwardedPct, all databases */
        @heaps_filtered_db   integer = 0,   /* per-database, reset before each scan */
        @scan_truncated_db   bit     = 0,   /* #200: this database's scan hit @MaxRunSeconds */
        @heap_scan_errors_db integer = 0,   /* heaps skipped in this database because their scan failed */
        @scans_truncated     integer = 0,   /* #200: databases scanned only partially */
        @scan_phase_start    datetime2(3) = SYSDATETIME();

    /* Per-database scan stats (for HEAP_SCAN_SUMMARY XML) */
    DECLARE @DbScanStats TABLE (
        DatabaseName sysname NOT NULL,
        HeapsFound   integer     NOT NULL DEFAULT 0,
        HeapsQualified integer   NOT NULL DEFAULT 0,
        ScanSeconds  integer     NOT NULL DEFAULT 0
    );
    DECLARE @db_scan_start datetime2(3);
    DECLARE @db_pre_target_count integer;

    WHILE EXISTS (SELECT 1 FROM @tmpDatabases WHERE Selected = 1 AND Completed = 0)
    BEGIN
        SELECT TOP (1)
            @CurrentDatabaseID = ID,
            @CurrentDatabaseName = DatabaseName
        FROM @tmpDatabases
        WHERE Selected = 1 AND Completed = 0
        ORDER BY ID;

        /* ID is local to @tmpDatabases; resolve the collation by database name. */
        SET @discovery_collation_clause = NULL;
        SELECT @discovery_collation_clause = N'COLLATE ' + collation_name
        FROM sys.databases
        WHERE name = @CurrentDatabaseName;

        IF @discovery_collation_clause IS NULL
        BEGIN
            SET @discovery_errors += 1;
            SET @Msg = N'WARNING: database not scanned because its collation could not be resolved: '
                     + @CurrentDatabaseName + N'.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            UPDATE @tmpDatabases SET Completed = 1 WHERE ID = @CurrentDatabaseID;
            INSERT INTO @DbScanStats (DatabaseName, HeapsQualified, ScanSeconds)
            VALUES (@CurrentDatabaseName, 0, 0);
            CONTINUE;
        END

        SET @Msg = N'Scanning database: ' + @CurrentDatabaseName;
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

        SET @db_scan_start = SYSDATETIME();
        SET @heaps_filtered_db = 0;   /* #198: reset so a failed scan cannot carry a stale count */
        SET @scan_truncated_db = 0;   /* #200: likewise for the truncation flag */
        SET @heap_scan_errors_db = 0;
        SET @db_pre_target_count = (SELECT COUNT_BIG(*) FROM #Targets);

        /*
        Build per-database discovery SQL.
        This runs inside the target database context via USE [db] and inserts
        results directly into #Targets (visible from parent scope).

        The discovery query:
        1) Finds heaps with forwarded records via dm_db_index_physical_stats
        2) Optionally reads CPU data from Query Store
        3) Maps plan CPU to heap objects via showplan XML
        4) Finds safe CI swap keys
        5) Checks for LOB columns
        6) Ranks and selects top N targets
        7) Generates rebuild commands
        */
        SET @discovery_sql = N'
USE ' + QUOTENAME(@CurrentDatabaseName) + N';
'
        /*
        #199: bound the DISCOVERY wait, not just the rebuild.

        dm_db_index_physical_stats takes a shared lock in SAMPLED/DETAILED mode,
        so any session holding an exclusive lock on a heap blocks the scan. The
        rebuild-side SET LOCK_TIMEOUT (region 21) never got a chance to apply:
        the procedure stalled here instead. Measured before this fix -- a 40s
        exclusive blocker against @LockTimeoutMs = 2000 produced a 41-second run
        that reported total success.

        Concatenated rather than parameterised because SET LOCK_TIMEOUT does not
        accept a variable. @LockTimeoutMs is an integer parameter, so there is
        nothing to inject; region 21 builds its prefix the same way.

        A timeout raises 1222, which the per-database CATCH below turns into a
        named "scan blocked" error and continues to the next database.
        */
        + CASE WHEN @LockTimeoutMs IS NOT NULL
               THEN N'SET LOCK_TIMEOUT ' + CONVERT(nvarchar(20), @LockTimeoutMs) + N';
'
               ELSE N'' END
        + N'

/* Per-database temp tables (scoped to this sp_executesql call) */
CREATE TABLE #Heaps
(
    object_id              integer           NOT NULL PRIMARY KEY,
    schema_name            sysname       NOT NULL,
    table_name             sysname       NOT NULL,
    page_count             bigint        NOT NULL,
    record_count           bigint        NULL,
    forwarded_record_count bigint        NOT NULL,
    forwarded_pct          decimal(6,2)  NOT NULL,
    avg_page_space_pct     decimal(5,2)  NULL,
    avg_frag_pct           decimal(5,2)  NULL,
    ghost_record_count     bigint        NULL,
    forwarded_fetch_count  bigint        NULL,
    user_seeks             bigint        NULL,
    user_scans             bigint        NULL,
    user_lookups           bigint        NULL,
    user_updates           bigint        NULL,
    heap_compression       tinyint       NOT NULL DEFAULT 0,
    replication_hint       varchar(20)   NULL,
    lock_escalation        tinyint       NOT NULL DEFAULT 0,
    partition_count        integer           NOT NULL DEFAULT 1, /* #62: partitioned heap detection */
    has_schema_bound_views bit           NOT NULL DEFAULT 0, /* #72: schema-bound views block CI swap */
    has_indexed_views      bit           NOT NULL DEFAULT 0, /* #80: indexed views block CI swap */
    data_space_name        sysname       NULL, /* #26: filegroup for CI swap ON clause */
    has_fk_references      bit           NOT NULL DEFAULT 0, /* #74: FKs referencing this heap */
    fk_ref_count           integer           NOT NULL DEFAULT 0, /* #74: count of FK references TO this heap */
    page_io_latch_wait_count bigint      NULL, /* #22: IO latch waits from operational stats */
    page_io_latch_wait_ms  bigint        NULL, /* #22: IO latch wait time ms */
    filtered_nci_count     integer           NOT NULL DEFAULT 0, /* #99: filtered NCIs on this heap */
    is_temporal_history    bit           NOT NULL DEFAULT 0, /* #84: temporal history table flag */
    temporal_parent_schema sysname       NULL, /* #84: parent versioned table schema */
    temporal_parent_table  sysname       NULL /* #84: parent versioned table name */
);

CREATE TABLE #CpuByPlan
(
    plan_id              bigint NOT NULL PRIMARY KEY,
    total_cpu_ms         bigint NOT NULL,
    total_logical_reads  bigint NOT NULL,
    total_physical_reads bigint NOT NULL,
    total_duration_ms    bigint NOT NULL,
    total_executions     bigint NOT NULL
);

CREATE TABLE #CpuByObject
(
    object_id            integer            NOT NULL PRIMARY KEY,
    total_cpu_ms         bigint         NOT NULL,
    total_logical_reads  bigint         NOT NULL DEFAULT 0,
    total_physical_reads bigint         NOT NULL DEFAULT 0,
    total_duration_ms    bigint         NOT NULL DEFAULT 0,
    total_executions     bigint         NOT NULL DEFAULT 0,
    plan_count           integer            NOT NULL DEFAULT 0,
    query_count          integer            NOT NULL DEFAULT 0,
    query_hashes         nvarchar(max)  NULL
);

/* 1) Find heaps with forwarded records */
/* Pre-filter: materialize heap object_ids first, then CROSS APPLY physical stats */
/* only for heaps. This avoids scanning non-heap objects. */
DECLARE @Msg_inner nvarchar(4000);

CREATE TABLE #HeapObjects
(
    object_id   integer NOT NULL PRIMARY KEY,
    schema_name sysname NOT NULL,
    table_name  sysname NOT NULL,
    scanned     bit     NOT NULL DEFAULT 0   /* #200: chunked scan progress */
);

INSERT INTO #HeapObjects (object_id, schema_name, table_name)
SELECT o.object_id, s.name, o.name
FROM sys.tables o
JOIN sys.schemas s ON o.schema_id = s.schema_id
JOIN sys.indexes ix ON ix.object_id = o.object_id AND ix.type = 0
WHERE o.is_memory_optimized = 0
  AND (o.temporal_type = 0 OR (o.temporal_type = 1 AND @IncludeTemporalHistory_param = 1))
  AND o.is_node = 0 AND o.is_edge = 0
  AND NOT EXISTS (SELECT 1 FROM sys.indexes ci WHERE ci.object_id = o.object_id AND ci.type IN (3,4,5,6))  -- #105: block XML (3), spatial (4), columnstore (5,6)
';
        /* 9I: Ledger table exclusion (SQL 2022+ only; column doesn't exist on older versions) */
        IF CONVERT(integer, SERVERPROPERTY('ProductMajorVersion')) >= 16
            SET @discovery_sql += N'  AND o.ledger_type = 0';

        /* @Tables filter: #SelectedTables is populated at outer scope, visible here. */
        /* When #SelectedTables is empty (@Tables IS NULL), both conditions are no-ops. */
        SET @discovery_sql += N'
  /* Table include filter */
  AND (NOT EXISTS (SELECT 1 FROM #SelectedTables WHERE Selected = 1)
       OR EXISTS (SELECT 1 FROM #SelectedTables st
                  WHERE st.Selected = 1
                  AND s.name LIKE REPLACE(st.SchemaPattern COLLATE DATABASE_DEFAULT, N''_'', N''[_]'')
                  AND o.name LIKE REPLACE(st.TablePattern COLLATE DATABASE_DEFAULT, N''_'', N''[_]'')))
  /* Table exclude filter */
  AND NOT EXISTS (SELECT 1 FROM #SelectedTables st
                  WHERE st.Selected = 0
                  AND s.name LIKE REPLACE(st.SchemaPattern COLLATE DATABASE_DEFAULT, N''_'', N''[_]'')
                  AND o.name LIKE REPLACE(st.TablePattern COLLATE DATABASE_DEFAULT, N''_'', N''[_]''))';

        SET @discovery_sql += N';

/* #70: Count memory-optimized tables excluded from discovery */
DECLARE @MemOptCount integer = (SELECT COUNT_BIG(*) FROM sys.tables WHERE is_memory_optimized = 1);
DECLARE @HeapTableCount integer = (SELECT COUNT_BIG(*) FROM #HeapObjects);
SET @Msg_inner = N''  '' + CONVERT(nvarchar(10), @HeapTableCount) + N'' heap table(s) to scan (non-heap objects skipped).'';
IF @MemOptCount > 0
    SET @Msg_inner = @Msg_inner + N'' ('' + CONVERT(nvarchar(10), @MemOptCount) + N'' memory-optimized table(s) excluded)'';
RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;

/*
#199: warn BEFORE the scan when a heap is exclusively locked.

Bounding the wait needs @LockTimeoutMs, which defaults to NULL -- so by default
the scan below still waits indefinitely, and a blocked run looks exactly like a
slow one. This check costs one cheap DMV read and makes the difference visible
either way: it names the tables that will block and says the scan may stall.

Restricted to the heaps actually being scanned, so unrelated locks elsewhere in
the database do not produce noise.
*/
DECLARE @blocking_locks integer;
SELECT @blocking_locks = COUNT_BIG(DISTINCT l.resource_associated_entity_id)
FROM sys.dm_tran_locks l
JOIN #HeapObjects ho ON ho.object_id = l.resource_associated_entity_id
WHERE l.resource_type = ''OBJECT''
  AND l.resource_database_id = DB_ID()
  AND l.request_mode IN (''X'', ''Sch-M'')
  AND l.request_status = ''GRANT''
  AND l.request_session_id <> @@SPID;

IF @blocking_locks > 0
BEGIN
    SET @Msg_inner = N''  WARNING: '' + CONVERT(nvarchar(10), @blocking_locks)
        + N'' heap(s) here are exclusively locked by another session. The scan reads''
        + N'' dm_db_index_physical_stats, which needs a shared lock, so it may block.''
        + CASE WHEN @LockTimeoutMs_param IS NULL
               THEN N'' @LockTimeoutMs is not set, so it will wait indefinitely.''
               ELSE N'' It will give up after @LockTimeoutMs and skip this database.'' END;
    RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
END

SET ANSI_WARNINGS OFF; /* suppress "Null value is eliminated by an aggregate" from DMV aggregation */

/*
#200: scan in batches so @MaxRunSeconds can actually bound discovery.

The limit used to be checked only BETWEEN databases and BETWEEN targets, never
inside either. One database whose scan outran the budget could not be
interrupted -- and in single-database mode there is no between-database boundary
at all, so the check never fired even once.

dm_db_index_physical_stats is the expensive part, so the batch is the unit of
work: after each one the elapsed time is checked and the scan can stop. A
truncated scan sets @ScanTruncated_param, which the caller reports the same way
as a blocked scan (#199) -- the target list is a subset either way.

Batch size is a balance: too small and the per-statement overhead dominates, too
large and the time check is coarse. 200 heaps keeps the check responsive on the
kind of database that motivated this.
*/
DECLARE @scan_batch integer = 200;
DECLARE @scan_more bit = 1;

/*
One heap that cannot be scanned must not cost the whole database. When a batch
fails, its heaps are retried one at a time: the heap responsible is named,
skipped and counted, and the rest are kept. The caller treats any skipped heap
as a scan error, so the result still announces itself as partial.

Not isolated, by design: a lock timeout (1222), which keeps its own BLOCKED
report and would otherwise wait once per heap; anything above severity 16; and
a database where heap after heap fails, which is a database problem.
*/
DECLARE @scan_batch_now integer = @scan_batch;
DECLARE @isolate_left integer = 0;
DECLARE @max_heap_errors integer = 10;
DECLARE @batch_failed bit = 0;
DECLARE @heap_err_no integer;
DECLARE @heap_err_msg nvarchar(1000);

SET @HeapScanErrors_param = 0;

WHILE @scan_more = 1
BEGIN
    IF OBJECT_ID(N''tempdb..#ScanBatch'') IS NOT NULL DROP TABLE #ScanBatch;
    CREATE TABLE #ScanBatch (object_id integer NOT NULL PRIMARY KEY);

    INSERT INTO #ScanBatch (object_id)
    SELECT TOP (@scan_batch_now) ho.object_id
    FROM   #HeapObjects AS ho
    WHERE  ho.scanned = 0
    ORDER BY ho.object_id;

    IF NOT EXISTS (SELECT 1 FROM #ScanBatch)
    BEGIN
        SET @scan_more = 0;
        BREAK;
    END

    SET @batch_failed = 0;

BEGIN TRY
INSERT INTO #Heaps (object_id, schema_name, table_name, page_count, record_count, forwarded_record_count, forwarded_pct, avg_page_space_pct, avg_frag_pct, ghost_record_count, forwarded_fetch_count, user_seeks, user_scans, user_lookups, user_updates, heap_compression, replication_hint, lock_escalation, partition_count, has_schema_bound_views, has_indexed_views, data_space_name, has_fk_references, fk_ref_count, page_io_latch_wait_count, page_io_latch_wait_ms)
SELECT
    ho.object_id,
    ho.schema_name,
    ho.table_name,
    ips.page_count,
    ips.record_count,
    ips.forwarded_record_count,
    /*
    A heap with zero rows (emptied, pages still allocated) has no forwarded
    percentage. It used to yield NULL here, fail the NOT NULL column with error
    515, and take every other heap in the database down with it. Report 0.
    The cap stops an implausible SAMPLED estimate from overflowing decimal(6,2).
    */
    CONVERT(decimal(6,2),
        CASE
            WHEN ips.record_count > 0 AND ips.forwarded_record_count > 0
            THEN CASE
                     WHEN 100.0 * ips.forwarded_record_count / ips.record_count > 9999.99
                     THEN 9999.99
                     ELSE 100.0 * ips.forwarded_record_count / ips.record_count
                 END
            ELSE 0
        END),
    CONVERT(decimal(5,2), ips.avg_page_space_used_in_percent),
    CONVERT(decimal(5,2), ips.avg_fragmentation_in_percent),
    ips.ghost_record_count,
    os.forwarded_fetch_count,
    us.user_seeks,
    us.user_scans,
    us.user_lookups,
    us.user_updates,
    ISNULL(dc.heap_compression, 0),
    /* Replication awareness */
    CASE
        WHEN tp.is_published = 1 AND tp.is_tracked_by_cdc = 1 THEN N''PUBLISHED_CDC''
        WHEN tp.is_merge_published = 1 AND tp.is_tracked_by_cdc = 1 THEN N''MERGE_PUB_CDC''
        WHEN tp.is_published = 1 THEN N''PUBLISHED''
        WHEN tp.is_merge_published = 1 THEN N''MERGE_PUBLISHED''
        WHEN tp.is_tracked_by_cdc = 1 THEN N''CDC''
        ELSE NULL
    END,
    ISNULL(tp.lock_escalation, 0),
    /* #62: Partition count for partitioned heap detection */
    ISNULL(pc.partition_count, 1),
    /* #72: Schema-bound views referencing this heap */
    ISNULL(sbv.has_schema_bound_views, 0),
    /* #80: Indexed views referencing this heap */
    ISNULL(ixv.has_indexed_views, 0),
    /* #26: Filegroup name for CI swap ON clause */
    fg.filegroup_name,
    /* #74: Foreign key references TO this heap */
    ISNULL(fkr.has_fk_references, 0),
    ISNULL(fkr.fk_ref_count, 0),
    /* #22: IO latch wait stats from operational stats */
    os.page_io_latch_wait_count,
    os.page_io_latch_wait_in_ms
FROM #ScanBatch sb   /* #200: this batch only */
JOIN #HeapObjects ho ON ho.object_id = sb.object_id
/*
The two DMV applies below take sb.object_id, not ho.object_id, on purpose.
Correlated to #HeapObjects, the optimizer applied the DMV to EVERY heap and only
then joined the batch (FORCE ORDER does not stop it): each batch re-scanned the
whole database, @MaxRunSeconds could not bound the scan, and a single-heap retry
still failed on some other heap. Correlated to the batch, only its heaps are read.
*/
CROSS APPLY (
    /* Aggregate per-partition rows for partitioned heaps. */
    /* dm_db_index_physical_stats returns one row per partition when partition_number=NULL. */
    SELECT
        /* Total size includes LOB and row-overflow pages; row metrics do not. */
        SUM(page_count) AS page_count,
        SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA'' THEN record_count ELSE 0 END) AS record_count,
        SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA'' THEN forwarded_record_count ELSE 0 END) AS forwarded_record_count,
        SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA''
                 THEN avg_page_space_used_in_percent * page_count END)
            / NULLIF(SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA'' THEN page_count END), 0)
            AS avg_page_space_used_in_percent,
        SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA''
                 THEN avg_fragmentation_in_percent * page_count END)
            / NULLIF(SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA'' THEN page_count END), 0)
            AS avg_fragmentation_in_percent,
        SUM(CASE WHEN alloc_unit_type_desc = N''IN_ROW_DATA'' THEN ghost_record_count ELSE 0 END) AS ghost_record_count
    FROM sys.dm_db_index_physical_stats(DB_ID(), sb.object_id, 0, NULL, @ScanMode_param)
) ips
OUTER APPLY (
    SELECT SUM(forwarded_fetch_count) AS forwarded_fetch_count,
           SUM(page_io_latch_wait_count) AS page_io_latch_wait_count,
           SUM(page_io_latch_wait_in_ms) AS page_io_latch_wait_in_ms
    FROM sys.dm_db_index_operational_stats(DB_ID(), sb.object_id, 0, NULL)
) os
OUTER APPLY (
    SELECT user_seeks, user_scans, user_lookups, user_updates
    FROM sys.dm_db_index_usage_stats
    WHERE database_id = DB_ID() AND object_id = ho.object_id AND index_id = 0
) us
OUTER APPLY (
    /* Heap compression: 0=NONE, 1=ROW, 2=PAGE. */
    /* MAX across partitions for partitioned heaps with mixed compression. */
    SELECT MAX(data_compression) AS heap_compression
    FROM sys.partitions
    WHERE object_id = ho.object_id AND index_id = 0
) dc
OUTER APPLY (
    /* Table properties for replication awareness and lock escalation. */
    SELECT t.is_published, t.is_merge_published, t.is_tracked_by_cdc, t.lock_escalation
    FROM sys.tables t
    WHERE t.object_id = ho.object_id
) tp
OUTER APPLY (
    /* #62: Count partitions for partitioned heap detection. */
    SELECT COUNT_BIG(*) AS partition_count
    FROM sys.partitions
    WHERE object_id = ho.object_id AND index_id = 0
) pc
OUTER APPLY (
    /* #72: Detect schema-bound views referencing this table (CI swap DDL will fail). */
    SELECT CONVERT(bit, CASE WHEN EXISTS (
        SELECT 1 FROM sys.sql_expression_dependencies sed
        JOIN sys.views v ON sed.referencing_id = v.object_id
        WHERE sed.referenced_id = ho.object_id
          AND OBJECTPROPERTY(v.object_id, N''IsSchemaBound'') = 1
    ) THEN 1 ELSE 0 END) AS has_schema_bound_views
) sbv
OUTER APPLY (
    /* #80: Detect indexed views referencing this table (CI swap may fail or be slow). */
    SELECT CONVERT(bit, CASE WHEN EXISTS (
        SELECT 1 FROM sys.sql_expression_dependencies sed
        JOIN sys.views v ON sed.referencing_id = v.object_id
        JOIN sys.indexes i ON i.object_id = v.object_id AND i.type = 1
        WHERE sed.referenced_id = ho.object_id
    ) THEN 1 ELSE 0 END) AS has_indexed_views
) ixv
OUTER APPLY (
    /* #26: Filegroup name for the heap (index_id=0). CI swap must land on same filegroup. */
    SELECT ds.name AS filegroup_name
    FROM sys.indexes i
    JOIN sys.data_spaces ds ON i.data_space_id = ds.data_space_id
    WHERE i.object_id = ho.object_id AND i.index_id = 0
) fg
OUTER APPLY (
    /* #74: Foreign keys referencing this heap (the heap is the referenced/parent table). */
    /* CI swap changes the row locator from RID to CI key; FK lookups may change performance. */
    SELECT
        CONVERT(bit, CASE WHEN COUNT_BIG(*) > 0 THEN 1 ELSE 0 END) AS has_fk_references,
        COUNT_BIG(*) AS fk_ref_count
    FROM sys.foreign_keys fk
    WHERE fk.referenced_object_id = ho.object_id
) fkr
WHERE (@IncludeHealthyHeaps_param = 1 OR ips.forwarded_record_count > 0)
  AND ips.page_count >= @MinPages_param
  AND (@MaxPages_param IS NULL OR ips.page_count <= @MaxPages_param);
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() = 1222
       OR ERROR_SEVERITY() > 16
       OR (@scan_batch_now = 1 AND @HeapScanErrors_param >= @max_heap_errors)
    BEGIN
        ;THROW;
    END

    SET @batch_failed = 1;
    SET @heap_err_no = ERROR_NUMBER();
    SET @heap_err_msg = LEFT(ERROR_MESSAGE(), 1000);
END CATCH

    IF @batch_failed = 1 AND @scan_batch_now > 1
    BEGIN
        /* Retry this batch one heap at a time to find the heap responsible. */
        SELECT @isolate_left = COUNT_BIG(*) FROM #ScanBatch;
        SET @scan_batch_now = 1;
        CONTINUE;
    END

    IF @batch_failed = 1
    BEGIN
        SET @HeapScanErrors_param += 1;

        SELECT @Msg_inner = N''  SKIPPED '' + QUOTENAME(ho.schema_name) + N''.'' + QUOTENAME(ho.table_name)
                          + N'': error '' + CONVERT(nvarchar(10), @heap_err_no) + N'' - '' + @heap_err_msg
                          + N''  This heap could not be scanned and is missing from the results.''
        FROM   #HeapObjects AS ho
        JOIN   #ScanBatch   AS sb ON sb.object_id = ho.object_id;

        RAISERROR(N''%s'', 10, 1, @Msg_inner) WITH NOWAIT;
    END

    UPDATE ho
    SET    ho.scanned = 1
    FROM   #HeapObjects AS ho
    JOIN   #ScanBatch   AS sb ON sb.object_id = ho.object_id;

    IF @isolate_left > 0
    BEGIN
        SET @isolate_left -= 1;
        IF @isolate_left = 0 SET @scan_batch_now = @scan_batch;
    END

    /*
    #200: the time check that makes @MaxRunSeconds mean something during
    discovery. Stopping here leaves the target list a SUBSET, so it is reported
    rather than returned quietly -- same contract as a blocked scan (#199).
    */
    IF @MaxRunSeconds_param IS NOT NULL
       AND DATEDIFF(SECOND, @RunStart_param, SYSDATETIME()) >= @MaxRunSeconds_param
    BEGIN
        DECLARE @unscanned integer = (SELECT COUNT_BIG(*) FROM #HeapObjects AS ho2 WHERE ho2.scanned = 0);

        IF @unscanned > 0
        BEGIN
            SET @ScanTruncated_param = 1;
            SET @Msg_inner = N''  SCAN TRUNCATED: @MaxRunSeconds reached with ''
                + CONVERT(nvarchar(10), @unscanned)
                + N'' heap(s) not yet scanned in this database. The target list is a subset.'';
            RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        END

        SET @scan_more = 0;
        BREAK;
    END
END

IF OBJECT_ID(N''tempdb..#ScanBatch'') IS NOT NULL DROP TABLE #ScanBatch;

SET ANSI_WARNINGS ON;

/*
#198: @MinForwardedPct is applied HERE rather than in the WHERE above, so the
sub-threshold heaps can be counted before they are discarded.

Why it matters: under the default SAMPLED scan mode, forwarded_record_count is
extrapolated from a page sample, so a heap whose true percentage sits near the
threshold can be dropped by sampling error alone. Filtering silently made "no
heaps qualify" indistinguishable from "everything was filtered out".

Counting here costs nothing extra -- the rows are already materialised. Doing it
by re-querying dm_db_index_physical_stats would double the expensive scan.
*/
IF @IncludeHealthyHeaps_param = 0
BEGIN
    DECLARE @below_threshold integer;

    /* NOT (pct >= @Min) rather than (pct < @Min): record_count = 0 yields NULL
       through NULLIF, and the original predicate excluded those rows too. */
    SELECT @below_threshold = COUNT_BIG(*)
    FROM #Heaps
    WHERE NOT ((100.0 * forwarded_record_count / NULLIF(record_count, 0)) >= @MinForwardedPct_param);

    /*
    #206: of those, how many are big enough for SAMPLED to have actually run?
    dm_db_index_physical_stats silently substitutes DETAILED below 10,000 pages,
    so for smaller heaps the counts are EXACT and telling the operator to
    "re-run with DETAILED to confirm" is advice to repeat the scan they just did.
    */
    DECLARE @below_large integer;
    SELECT @below_large = COUNT_BIG(*)
    FROM #Heaps
    WHERE NOT ((100.0 * forwarded_record_count / NULLIF(record_count, 0)) >= @MinForwardedPct_param)
      AND page_count >= 10000;

    DELETE FROM #Heaps
    WHERE NOT ((100.0 * forwarded_record_count / NULLIF(record_count, 0)) >= @MinForwardedPct_param);

    SET @BelowThreshold_param = @below_threshold;

    IF @below_threshold > 0
    BEGIN
        /* No literal "%" anywhere in this message: it becomes the RAISERROR
           format string, which interprets % as a specifier even with no args. */
        SET @Msg_inner = N''  '' + CONVERT(nvarchar(10), @below_threshold)
                       + N'' heap(s) excluded: forwarded pct below @MinForwardedPct = ''
                       + CONVERT(nvarchar(20), @MinForwardedPct_param)
                       + CASE
                             WHEN @ScanMode_param COLLATE DATABASE_DEFAULT = N''SAMPLED'' AND @below_large > 0
                                 THEN N''. For '' + CONVERT(nvarchar(10), @below_large)
                                    + N'' heap(s) at or above 10,000 pages the counts are SAMPLED estimates;''
                                    + N'' use @ScanMode = DETAILED to confirm a borderline one.''
                                    + N'' Below 10,000 pages DETAILED ran automatically and counts are exact.''
                             WHEN @ScanMode_param COLLATE DATABASE_DEFAULT = N''SAMPLED''
                                 THEN N''. Counts are exact: every excluded heap is under 10,000 pages,''
                                    + N'' where SQL Server runs DETAILED regardless of the requested SAMPLED mode.''
                             ELSE N''.''
                         END;
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
    END
END

/* #84: Populate temporal parent info for history table heaps */
IF @IncludeTemporalHistory_param = 1
BEGIN
    UPDATE h SET
        h.is_temporal_history = 1,
        h.temporal_parent_schema = ps.name,
        h.temporal_parent_table = pt.name
    FROM #Heaps h
    JOIN sys.tables ht ON ht.object_id = h.object_id AND ht.temporal_type = 1
    JOIN sys.tables pt ON pt.history_table_id = h.object_id AND pt.temporal_type = 2
    JOIN sys.schemas ps ON pt.schema_id = ps.schema_id;
END

DROP TABLE #HeapObjects;

DECLARE @HeapCount_inner integer = (SELECT COUNT_BIG(*) FROM #Heaps);
SET @Msg_inner = N''  Found '' + CONVERT(nvarchar(10), @HeapCount_inner) + N'' heap(s) with forwarded records.'';
RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;

IF @HeapCount_inner = 0 RETURN;

/* Create #PlanObjMap unconditionally (referenced in Ranked CTE and forced plan cursors). */
/* Only populated when CpuSource = QUERY_STORE. */
CREATE TABLE #PlanObjMap
(
    plan_id      bigint   NOT NULL,
    query_id     bigint   NOT NULL,
    query_hash   binary(8) NOT NULL,
    database_name sysname NOT NULL,
    schema_name  sysname  NOT NULL,
    table_name   sysname  NOT NULL
);
';

        /* 2) CPU source (conditional) */
        /* Two-phase approach: structural ranking first, QS enrichment after INSERT INTO #Targets. */
        /* QS state detection runs before the Ranked CTE (cheap), heavy XML parsing runs after. */
        IF @CpuSourceUpper = 'QUERY_STORE'
        BEGIN
            SET @discovery_sql += N'
/* 2) QS state detection (lightweight, before ranking) */
DECLARE @QsActualState nvarchar(60);
DECLARE @QsDesiredState nvarchar(60);
DECLARE @QsRetentionDays integer;
DECLARE @QsRw bit = 0;

SELECT
    @QsActualState  = actual_state_desc,
    @QsDesiredState = desired_state_desc,
    @QsRetentionDays = stale_query_threshold_days
FROM sys.database_query_store_options;

SET @QsRw = CASE WHEN @QsActualState = ''READ_WRITE'' THEN 1 ELSE 0 END;

IF @QsActualState = ''READ_ONLY'' AND @QsDesiredState = ''READ_WRITE''
BEGIN
    RAISERROR(N''  WARNING: Query Store is READ_ONLY (desired READ_WRITE). Data may be stale - check MAX_STORAGE_SIZE_MB.'', 10, 1) WITH NOWAIT;
    SET @QsRw = 1;
END
ELSE IF @QsActualState NOT IN (''READ_WRITE'', ''READ_ONLY'')
BEGIN
    RAISERROR(N''  WARNING: Query Store is not active (state: %s). CPU data unavailable.'', 10, 1, @QsActualState) WITH NOWAIT;
END

IF @QsRw = 1 AND @QsRetentionDays IS NOT NULL AND @LookbackDays_param > @QsRetentionDays
BEGIN
    DECLARE @QsRetMsg nvarchar(200) = N''  WARNING: @LookbackDays ('' + CONVERT(nvarchar(10), @LookbackDays_param)
        + N'') exceeds QS retention ('' + CONVERT(nvarchar(10), @QsRetentionDays) + N'' days). Results limited to actual retention.'';
    RAISERROR(@QsRetMsg, 10, 1) WITH NOWAIT;
END

IF @QsRw = 0
    RAISERROR(N''  Query Store not READ_WRITE; ranking by forwarded_pct only.'', 10, 1) WITH NOWAIT;
/* Heavy QS XML parsing deferred to after INSERT INTO #Targets (two-phase ranking) */
';
        END
        ELSE IF @CpuSourceUpper = 'NONE'
        BEGIN
            SET @discovery_sql += N'
/* 2) No CPU source; ranking by forwarded_pct only */
DECLARE @QsRw bit = 0;
';
        END
        ELSE /* QUICKIESTORE is handled separately below (not per-database dynamic SQL) */
        BEGIN
            SET @discovery_sql += N'
/* 2) QUICKIESTORE: CPU handled outside loop; structural ranking only */
DECLARE @QsRw bit = 0;
';
        END

        /* 4-7) Key finder, LOB check, ranking, target generation */
        SET @discovery_sql += N'
/* 4) Build target list: key finder + LOB check + ranking + command generation */
;WITH LobTables AS
(
    SELECT DISTINCT c.object_id
    FROM sys.columns c
    JOIN sys.types t ON c.user_type_id = t.user_type_id
    WHERE t.name IN (N''text'', N''ntext'', N''image'', N''xml'')
       OR c.max_length = -1
),
CandidateKeys AS
(
    SELECT
        i.object_id,
        i.name AS index_name,
        STRING_AGG(QUOTENAME(c.name), N'','') WITHIN GROUP (ORDER BY ic.key_ordinal) AS key_cols,
        SUM(CASE WHEN c.max_length < 0 THEN 99999 ELSE c.max_length END) AS key_bytes,
        COUNT_BIG(*) AS key_col_count
    FROM sys.indexes i
    JOIN sys.index_columns ic ON i.object_id = ic.object_id AND i.index_id = ic.index_id AND ic.is_included_column = 0
    JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    JOIN sys.types t ON c.user_type_id = t.user_type_id
    WHERE i.type = 2
      AND i.is_unique = 1
      AND i.has_filter = 0
      AND i.is_disabled = 0
      AND i.is_hypothetical = 0
      AND ic.key_ordinal > 0
    GROUP BY i.object_id, i.name
    HAVING SUM(CASE WHEN c.is_nullable = 1
                         OR ISNULL(c.encryption_type, 0) <> 0
                         OR c.is_computed = 1
                         OR c.max_length = -1
                         OR t.name IN (N''text'', N''ntext'', N''image'', N''xml'')
                    THEN 1 ELSE 0 END) = 0
       AND SUM(CASE WHEN c.max_length < 0 THEN 99999 ELSE c.max_length END) <= 900
),
BestKey AS
(
    SELECT *, ROW_NUMBER() OVER (PARTITION BY object_id ORDER BY key_col_count ASC, key_bytes ASC, index_name ASC) AS rn
    FROM CandidateKeys
),
NciCounts AS
(
    SELECT object_id, COUNT_BIG(*) AS nci_count,
        SUM(CONVERT(integer, is_disabled)) AS disabled_nci_count
    FROM sys.indexes
    WHERE type = 2
    GROUP BY object_id
),
FilteredNciCounts AS
(
    /*
    #99/#186: Count filtered NCIs per object. Informational discovery column only.
    This must NOT drive a post-rebuild statistics recommendation -- see #186.
    */
    SELECT object_id, CONVERT(integer, COUNT_BIG(*)) AS filtered_nci_count
    FROM sys.indexes
    WHERE type = 2
      AND has_filter = 1
    GROUP BY object_id
),
Ranked AS
(
    SELECT
        h.object_id, h.schema_name, h.table_name,
        h.page_count, h.record_count, h.forwarded_record_count, h.forwarded_pct,
        h.avg_page_space_pct, h.avg_frag_pct, h.ghost_record_count,
        h.forwarded_fetch_count,
        cbo.total_cpu_ms,
        CASE
            WHEN @CpuSource_param COLLATE DATABASE_DEFAULT = ''NONE'' THEN ''FWD_PCT''
            WHEN cbo.total_cpu_ms IS NOT NULL THEN ''QS_CPU''
            WHEN @QsRw = 0 THEN ''QS_DISABLED''
            ELSE ''QS_NO_DATA''
        END AS ranking_basis,
        ISNULL(nc.nci_count, 0) AS nci_count,
        ISNULL(nc.disabled_nci_count, 0) AS disabled_nci_count,
        bk.index_name AS key_source_index,
        bk.key_cols AS temp_key_cols,
        CASE WHEN lt.object_id IS NOT NULL THEN 1 ELSE 0 END AS has_lob_columns,
        h.heap_compression,
        h.replication_hint,
        h.lock_escalation,
        h.partition_count,
        h.has_schema_bound_views,
        h.has_indexed_views,
        h.data_space_name,
        h.has_fk_references,
        h.fk_ref_count,
        h.page_io_latch_wait_count,
        h.page_io_latch_wait_ms,
        ISNULL(fnc.filtered_nci_count, 0) AS filtered_nci_count,
        h.is_temporal_history,
        h.temporal_parent_schema,
        h.temporal_parent_table,
        /* Leftover temp CI from failed previous run */
        CASE WHEN EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = h.object_id
             AND name = N''CX__Temp__'' + LEFT(h.table_name COLLATE DATABASE_DEFAULT, 108)) THEN 1 ELSE 0 END AS has_leftover_ci,
        /* 8I: Forced plan check - CI swap invalidates forced plans */
        /* Escape LIKE metacharacters and include schema to avoid false positives. */
        /* sys.query_store_plan is safe to query when QS is OFF (returns empty set). */
        CASE WHEN EXISTS (SELECT 1 FROM sys.query_store_plan fp
                         WHERE fp.is_forced_plan = 1
                         AND fp.query_plan LIKE N''%Schema="[[]''
                             + REPLACE(REPLACE(REPLACE(h.schema_name COLLATE DATABASE_DEFAULT, N''['', N''[[]''), N''%'', N''[%]''), N''_'', N''[_]'')
                             + N'']" Table="[[]''
                             + REPLACE(REPLACE(REPLACE(h.table_name COLLATE DATABASE_DEFAULT, N''['', N''[[]''), N''%'', N''[%]''), N''_'', N''[_]'')
                             + N'']%'')
        THEN 1 ELSE 0 END AS has_forced_plans,
        /* QS performance snapshot (NULL when CpuSource=NONE or QS not available) */
        CASE WHEN cbo.object_id IS NOT NULL THEN SYSUTCDATETIME() ELSE NULL END AS qs_snapshot_time_utc,
        cbo.total_logical_reads  AS qs_total_logical_reads,
        cbo.total_physical_reads AS qs_total_physical_reads,
        cbo.total_duration_ms    AS qs_total_duration_ms,
        cbo.total_executions     AS qs_total_executions,
        cbo.plan_count           AS qs_plan_count,
        cbo.query_count          AS qs_query_count,
        cbo.query_hashes         AS qs_query_hashes,
        /* Usage pattern hint (identify staging/ETL heaps) */
        CASE
            WHEN h.user_scans IS NULL AND h.user_seeks IS NULL AND h.user_updates IS NULL THEN NULL
            WHEN ISNULL(h.user_updates, 0) > 0
                 AND (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0)) = 0
                THEN ''WRITE_ONLY''
            WHEN ISNULL(h.user_updates, 0) > (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0))
                THEN ''WRITE_HEAVY''
            ELSE NULL
        END AS usage_hint,
        /* LOG10-normalized ranking score: compresses all signals to comparable ~0-10 range. */
        /* Weights: 0.4 fetch_rate + 0.4 CPU + 0.2 structural severity. */
        /* Write-heavy penalty: 0.5 for WRITE_HEAVY, 0.25 for WRITE_ONLY (rebuild ROI is poor). */
        CONVERT(decimal(8,4),
            (0.4 * LOG10(ISNULL(h.forwarded_fetch_count, 0) / @UptimeHours_param + 1)
           + 0.4 * LOG10(COALESCE(cbo.total_cpu_ms, 0) + 1)
           + 0.2 * LOG10(h.forwarded_pct + 1))
          * CASE
                WHEN ISNULL(h.user_updates, 0) > 0
                     AND (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0)) = 0
                    THEN 0.25
                WHEN ISNULL(h.user_updates, 0) > (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0))
                    THEN 0.5
                ELSE 1.0
            END
        ) AS ranking_score,
        ROW_NUMBER() OVER (ORDER BY
            /* LOG10-normalized weighted score (higher = more impactful) */
            (0.4 * LOG10(ISNULL(h.forwarded_fetch_count, 0) / @UptimeHours_param + 1)
           + 0.4 * LOG10(COALESCE(cbo.total_cpu_ms, 0) + 1)
           + 0.2 * LOG10(h.forwarded_pct + 1))
          * CASE
                WHEN ISNULL(h.user_updates, 0) > 0
                     AND (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0)) = 0
                    THEN 0.25
                WHEN ISNULL(h.user_updates, 0) > (ISNULL(h.user_scans, 0) + ISNULL(h.user_seeks, 0) + ISNULL(h.user_lookups, 0))
                    THEN 0.5
                ELSE 1.0
            END
        DESC) AS target_rank
    FROM #Heaps h
    LEFT JOIN #CpuByObject cbo ON h.object_id = cbo.object_id
    LEFT JOIN BestKey bk ON h.object_id = bk.object_id AND bk.rn = 1
    LEFT JOIN LobTables lt ON h.object_id = lt.object_id
    LEFT JOIN NciCounts nc ON h.object_id = nc.object_id
    LEFT JOIN FilteredNciCounts fnc ON h.object_id = fnc.object_id
)
INSERT INTO #Targets
(
    database_name, object_id, schema_name, table_name, page_count, record_count,
    forwarded_record_count, forwarded_pct, forwarded_fetch_count,
    avg_page_space_pct, avg_frag_pct, ghost_record_count,
    total_cpu_ms, ranking_basis, nci_count,
    key_source_index, temp_key_cols, has_lob_columns, heap_compression,
    replication_hint, lock_escalation,
    partition_count, has_schema_bound_views, has_indexed_views, data_space_name,
    has_fk_references, fk_ref_count,
    page_io_latch_wait_count, page_io_latch_wait_ms,
    filtered_nci_count, disabled_nci_count,
    is_temporal_history, temporal_parent_schema, temporal_parent_table,
    action_chosen, command_text, ci_drop_command,
    qs_snapshot_time_utc, qs_total_logical_reads, qs_total_physical_reads,
    qs_total_duration_ms, qs_total_executions, qs_plan_count, qs_query_count, qs_query_hashes,
    usage_hint, ranking_score, verify_command,
    has_forced_plans   /* #185 */
)
/* NULL means no per-database cap; TOP cannot accept NULL (issue #224). */
SELECT TOP (ISNULL(@TopN_param, 2147483647))
    DB_NAME(),
    r.object_id, r.schema_name, r.table_name,
    r.page_count, r.record_count, r.forwarded_record_count, r.forwarded_pct,
    r.forwarded_fetch_count,
    r.avg_page_space_pct, r.avg_frag_pct, r.ghost_record_count, r.total_cpu_ms,
    r.ranking_basis, r.nci_count,
    r.key_source_index, r.temp_key_cols, r.has_lob_columns, r.heap_compression,
    r.replication_hint, r.lock_escalation,
    r.partition_count, r.has_schema_bound_views, r.has_indexed_views, r.data_space_name,
    r.has_fk_references, r.fk_ref_count,
    r.page_io_latch_wait_count, r.page_io_latch_wait_ms,
    r.filtered_nci_count, r.disabled_nci_count,
    r.is_temporal_history, r.temporal_parent_schema, r.temporal_parent_table,
    /* action_chosen (8I: forced plans prevent CI swap; #83: CDC blocks CI swap; #62: partitioned heaps skip CI swap; #84: temporal history blocks CI swap) */
    CASE
        WHEN @AllowCiSwap_param = 1 AND @PreferCiSwap_param = 1 AND @Online_param = 1
             AND r.temp_key_cols IS NOT NULL AND r.has_lob_columns = 0
             AND r.has_forced_plans = 0
             AND (r.replication_hint IS NULL OR r.replication_hint NOT LIKE N''%%CDC%%'') /* #83: CDC breaks capture instance */
             AND r.partition_count <= 1 /* #62: partitioned heaps cannot CI swap */
             AND r.has_schema_bound_views = 0 /* #72: schema-bound views block CI swap */
             AND r.has_indexed_views = 0 /* #80: indexed views block CI swap */
             AND r.is_temporal_history = 0 /* #84: temporal history blocks CI swap */
            THEN ''CI_SWAP_ONLINE''
        WHEN @Online_param = 1 THEN ''HEAP_REBUILD_ONLINE''
        ELSE ''HEAP_REBUILD_OFFLINE''
    END,
    /* command_text: preserve heap compression in CI swap and ALTER TABLE REBUILD */
    CASE
        WHEN @AllowCiSwap_param = 1 AND @PreferCiSwap_param = 1 AND @Online_param = 1
             AND r.temp_key_cols IS NOT NULL AND r.has_lob_columns = 0
             AND r.has_forced_plans = 0
             AND (r.replication_hint IS NULL OR r.replication_hint NOT LIKE N''%%CDC%%'')
             AND r.partition_count <= 1
             AND r.has_schema_bound_views = 0
             AND r.has_indexed_views = 0
             AND r.is_temporal_history = 0
        THEN
            /* Leftover temp CI cleanup: prepend DROP if a previous run left a temp CI */
            CASE WHEN r.has_leftover_ci = 1
                THEN N''DROP INDEX '' + QUOTENAME(N''CX__Temp__'' + LEFT(r.table_name, 108))
                   + N'' ON '' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) + N''; ''
                ELSE N'''' END +
            N''CREATE CLUSTERED INDEX '' +
            QUOTENAME(N''CX__Temp__'' + LEFT(r.table_name, 108)) +
            N'' ON '' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) +
            N'' ('' + r.temp_key_cols + N'') WITH (ONLINE = ON/*WAIT_AT_LOW_PRIORITY_CREATE*/'' +
            CASE WHEN r.heap_compression = 1 THEN N'', DATA_COMPRESSION = ROW''
                 WHEN r.heap_compression = 2 THEN N'', DATA_COMPRESSION = PAGE''
                 ELSE N'''' END +
            CASE WHEN @FillFactor_param > 0 THEN N'', FILLFACTOR = '' + CONVERT(nvarchar(3), @FillFactor_param) ELSE N'''' END +
            COALESCE(N'', MAXDOP = '' + CONVERT(nvarchar(10), @Maxdop_param), N'''') +
            CASE WHEN @UseResumable_param = 1 THEN N'', RESUMABLE = ON'' ELSE N'''' END + N'')'' +
            /* #26: CI swap must land on same filegroup as the heap */
            CASE WHEN r.data_space_name IS NOT NULL AND r.data_space_name <> N''PRIMARY''
                 THEN N'' ON '' + QUOTENAME(r.data_space_name) ELSE N'''' END + N'';''
        WHEN @Online_param = 1
        THEN
            N''ALTER TABLE '' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) +
            N'' REBUILD WITH (ONLINE = ON/*WAIT_AT_LOW_PRIORITY_ALTER*/'' +
            CASE WHEN r.heap_compression = 1 THEN N'', DATA_COMPRESSION = ROW''
                 WHEN r.heap_compression = 2 THEN N'', DATA_COMPRESSION = PAGE''
                 ELSE N'''' END +
            COALESCE(N'', MAXDOP = '' + CONVERT(nvarchar(10), @Maxdop_param), N'''') + N'');''
        ELSE
            N''ALTER TABLE '' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) +
            N'' REBUILD'' +
            CASE WHEN r.heap_compression > 0 OR @Maxdop_param IS NOT NULL
                THEN N'' WITH ('' +
                    CASE WHEN r.heap_compression = 1 THEN N''DATA_COMPRESSION = ROW''
                         WHEN r.heap_compression = 2 THEN N''DATA_COMPRESSION = PAGE''
                         ELSE N'''' END +
                    CASE WHEN r.heap_compression > 0 AND @Maxdop_param IS NOT NULL THEN N'', '' ELSE N'''' END +
                    COALESCE(N''MAXDOP = '' + CONVERT(nvarchar(10), @Maxdop_param), N'''') +
                    N'')''
                ELSE N'''' END +
            N'';''
    END,
    /* ci_drop_command */
    CASE
        WHEN @AllowCiSwap_param = 1 AND @PreferCiSwap_param = 1 AND @Online_param = 1
             AND r.temp_key_cols IS NOT NULL AND r.has_lob_columns = 0
             AND r.has_forced_plans = 0
             AND (r.replication_hint IS NULL OR r.replication_hint NOT LIKE N''%%CDC%%'')
             AND r.partition_count <= 1
             AND r.has_schema_bound_views = 0
             AND r.has_indexed_views = 0
             AND r.is_temporal_history = 0
        THEN
            N''DROP INDEX '' +
            QUOTENAME(N''CX__Temp__'' + LEFT(r.table_name, 108)) +
            N'' ON '' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) +
            N'' WITH (ONLINE = ON'' +
            COALESCE(N'', MAXDOP = '' + CONVERT(nvarchar(10), @Maxdop_param), N'''') + N'');''
        ELSE NULL
    END,
    /* QS performance snapshot */
    r.qs_snapshot_time_utc,
    r.qs_total_logical_reads,
    r.qs_total_physical_reads,
    r.qs_total_duration_ms,
    r.qs_total_executions,
    r.qs_plan_count,
    r.qs_query_count,
    r.qs_query_hashes,
    r.usage_hint,
    r.ranking_score,
    /* 8O: Verification command for change management */
    N''SELECT forwarded_record_count FROM sys.dm_db_index_physical_stats(DB_ID('' + QUOTENAME(DB_NAME(), '''''''') + N''), OBJECT_ID(N'''''' + QUOTENAME(DB_NAME()) + N''.'' + QUOTENAME(r.schema_name) + N''.'' + QUOTENAME(r.table_name) + N''''''), 0, NULL, N''''SAMPLED'''');'',
    r.has_forced_plans   /* #185 */
FROM Ranked r
ORDER BY r.target_rank;

SET @Msg_inner = N''  Selected '' + CONVERT(nvarchar(10), ROWCOUNT_BIG()) + N'' target(s).'';
RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;

/* Replication awareness warnings */
IF EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME() AND replication_hint IS NOT NULL)
BEGIN
    DECLARE repl_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT schema_name, table_name, replication_hint FROM #Targets
        WHERE database_name = DB_NAME() AND replication_hint IS NOT NULL;
    DECLARE @repl_schema sysname, @repl_table sysname, @repl_hint varchar(20);
    OPEN repl_cursor;
    FETCH NEXT FROM repl_cursor INTO @repl_schema, @repl_table, @repl_hint;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  WARNING: '' + QUOTENAME(@repl_schema) + N''.'' + QUOTENAME(@repl_table)
            + N'' is '' + @repl_hint + N''. Rebuild will generate replication log traffic.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM repl_cursor INTO @repl_schema, @repl_table, @repl_hint;
    END
    CLOSE repl_cursor;
    DEALLOCATE repl_cursor;
END

/* 8I: Warn about forced plans that blocked a requested CI swap, for any CPU source. */
IF @AllowCiSwap_param = 1 AND @PreferCiSwap_param = 1 AND @Online_param = 1
   AND EXISTS (SELECT 1 FROM #Targets t
               WHERE t.database_name = DB_NAME()
                 AND t.action_chosen <> ''CI_SWAP_ONLINE''
                 AND t.has_forced_plans = 1
                 AND t.temp_key_cols IS NOT NULL
                 AND t.has_lob_columns = 0)
BEGIN
    DECLARE fp_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT t.schema_name, t.table_name FROM #Targets t
        WHERE t.database_name = DB_NAME()
          AND t.action_chosen <> ''CI_SWAP_ONLINE''
          AND t.has_forced_plans = 1
          AND t.temp_key_cols IS NOT NULL
          AND t.has_lob_columns = 0;
    DECLARE @fp_schema sysname, @fp_table sysname;
    OPEN fp_cursor;
    FETCH NEXT FROM fp_cursor INTO @fp_schema, @fp_table;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  WARNING: '' + QUOTENAME(@fp_schema) + N''.'' + QUOTENAME(@fp_table)
            + N'' has forced QS plans. Using heap rebuild instead of CI swap to avoid plan invalidation.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM fp_cursor INTO @fp_schema, @fp_table;
    END
    CLOSE fp_cursor;
    DEALLOCATE fp_cursor;
END

/* #83: CDC CI swap guard warnings */
IF EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME()
           AND action_chosen <> ''CI_SWAP_ONLINE''
           AND replication_hint LIKE N''%%CDC%%''
           AND temp_key_cols IS NOT NULL AND has_lob_columns = 0)
BEGIN
    DECLARE cdc_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT schema_name, table_name FROM #Targets
        WHERE database_name = DB_NAME()
          AND action_chosen <> ''CI_SWAP_ONLINE''
          AND replication_hint LIKE N''%%CDC%%''
          AND temp_key_cols IS NOT NULL AND has_lob_columns = 0;
    DECLARE @cdc_schema sysname, @cdc_table sysname;
    OPEN cdc_cursor;
    FETCH NEXT FROM cdc_cursor INTO @cdc_schema, @cdc_table;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  WARNING: '' + QUOTENAME(@cdc_schema) + N''.'' + QUOTENAME(@cdc_table)
            + N'' is CDC-tracked. Using heap rebuild instead of CI swap to protect capture instance.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM cdc_cursor INTO @cdc_schema, @cdc_table;
    END
    CLOSE cdc_cursor;
    DEALLOCATE cdc_cursor;
END

/* #62: Partitioned heap warnings */
IF EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME()
           AND partition_count > 1
           AND temp_key_cols IS NOT NULL AND has_lob_columns = 0)
BEGIN
    DECLARE pt_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT schema_name, table_name, partition_count FROM #Targets
        WHERE database_name = DB_NAME() AND partition_count > 1
          AND temp_key_cols IS NOT NULL AND has_lob_columns = 0;
    DECLARE @pt_schema sysname, @pt_table sysname, @pt_cnt integer;
    OPEN pt_cursor;
    FETCH NEXT FROM pt_cursor INTO @pt_schema, @pt_table, @pt_cnt;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  WARNING: '' + QUOTENAME(@pt_schema) + N''.'' + QUOTENAME(@pt_table)
            + N'' has '' + CONVERT(nvarchar(10), @pt_cnt) + N'' partitions. Using heap rebuild instead of CI swap.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM pt_cursor INTO @pt_schema, @pt_table, @pt_cnt;
    END
    CLOSE pt_cursor;
    DEALLOCATE pt_cursor;
END

/* #72/#80: Schema-bound/indexed view warnings */
IF EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME()
           AND (has_schema_bound_views = 1 OR has_indexed_views = 1)
           AND temp_key_cols IS NOT NULL AND has_lob_columns = 0)
BEGIN
    DECLARE sv_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT schema_name, table_name, has_schema_bound_views, has_indexed_views FROM #Targets
        WHERE database_name = DB_NAME()
          AND (has_schema_bound_views = 1 OR has_indexed_views = 1)
          AND temp_key_cols IS NOT NULL AND has_lob_columns = 0;
    DECLARE @sv_schema sysname, @sv_table sysname, @sv_sb bit, @sv_ix bit;
    OPEN sv_cursor;
    FETCH NEXT FROM sv_cursor INTO @sv_schema, @sv_table, @sv_sb, @sv_ix;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  WARNING: '' + QUOTENAME(@sv_schema) + N''.'' + QUOTENAME(@sv_table)
            + N'' has '' + CASE WHEN @sv_sb = 1 AND @sv_ix = 1 THEN N''schema-bound and indexed views''
                                WHEN @sv_sb = 1 THEN N''schema-bound views''
                                ELSE N''indexed views'' END
            + N''. Using heap rebuild instead of CI swap.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM sv_cursor INTO @sv_schema, @sv_table, @sv_sb, @sv_ix;
    END
    CLOSE sv_cursor;
    DEALLOCATE sv_cursor;
END

/* #74: FK reference warnings (informational -- FK relationships survive CI swap, but lookup paths change) */
IF EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME() AND has_fk_references = 1
           AND action_chosen = ''CI_SWAP_ONLINE'')
BEGIN
    DECLARE fk_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT schema_name, table_name, fk_ref_count FROM #Targets
        WHERE database_name = DB_NAME() AND has_fk_references = 1
          AND action_chosen = ''CI_SWAP_ONLINE'';
    DECLARE @fk_schema sysname, @fk_table sysname, @fk_cnt integer;
    OPEN fk_cursor;
    FETCH NEXT FROM fk_cursor INTO @fk_schema, @fk_table, @fk_cnt;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Msg_inner = N''  INFO: '' + QUOTENAME(@fk_schema) + N''.'' + QUOTENAME(@fk_table)
            + N'' has '' + CONVERT(nvarchar(10), @fk_cnt) + N'' foreign key(s) referencing it. ''
            + N''CI swap will change FK lookup path from RID to CI key. Verify FK query performance after rebuild.'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;
        FETCH NEXT FROM fk_cursor INTO @fk_schema, @fk_table, @fk_cnt;
    END
    CLOSE fk_cursor;
    DEALLOCATE fk_cursor;
END
';

        /* QS enrichment: after structural ranking + INSERT INTO #Targets, enrich with CPU data. */
        /* Two-phase approach: structural ranking first (fast), QS XML parsing only for targets (bounded). */
        /* plan_hash dedup: TRY_CONVERT once per unique query_plan_hash, fan out to all plan_ids. */
        IF @CpuSourceUpper = 'QUERY_STORE'
        BEGIN
            SET @discovery_sql += N'
/* QS enrichment phase (two-phase ranking: structural first, CPU enrichment second) */
IF @QsRw = 1 AND EXISTS (SELECT 1 FROM #Targets WHERE database_name = DB_NAME())
BEGIN
    ;WITH CpuByPlan AS
    (
        SELECT
            rs.plan_id,
            total_cpu_us = SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_cpu_time)),
            total_logical_reads = SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_logical_io_reads)),
            total_physical_reads = SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_physical_io_reads)),
            total_duration_us = SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_duration)),
            total_executions = SUM(CONVERT(bigint, rs.count_executions))
        FROM sys.query_store_runtime_stats rs
        JOIN sys.query_store_runtime_stats_interval rsi
          ON rs.runtime_stats_interval_id = rsi.runtime_stats_interval_id
        WHERE rsi.start_time >= DATEADD(DAY, -@LookbackDays_param, SYSUTCDATETIME())
        GROUP BY rs.plan_id
    )
    INSERT INTO #CpuByPlan(plan_id, total_cpu_ms, total_logical_reads, total_physical_reads, total_duration_ms, total_executions)
    SELECT plan_id,
        CONVERT(bigint, total_cpu_us / 1000),
        total_logical_reads,
        total_physical_reads,
        CONVERT(bigint, total_duration_us / 1000),
        total_executions
    FROM CpuByPlan
    WHERE total_cpu_us > 0;
';

            SET @discovery_sql += N'
    IF EXISTS (SELECT 1 FROM #CpuByPlan)
    BEGIN
        /* plan_hash dedup: parse XML once per unique query_plan_hash. */
        /* LIKE pre-filter checks #Targets (max @TopN per db) instead of #Heaps (all heaps). */
        CREATE TABLE #ParsedPlans (query_plan_hash binary(8) NOT NULL PRIMARY KEY, plan_xml xml NULL);

        INSERT INTO #ParsedPlans (query_plan_hash, plan_xml)
        SELECT sub.query_plan_hash, TRY_CONVERT(xml, sub.query_plan)
        FROM (
            SELECT p.query_plan_hash, p.query_plan,
                ROW_NUMBER() OVER (PARTITION BY p.query_plan_hash ORDER BY p.plan_id) AS rn
            FROM sys.query_store_plan p
            JOIN #CpuByPlan cp ON cp.plan_id = p.plan_id
            WHERE EXISTS (SELECT 1 FROM #Targets t
                          WHERE t.database_name = DB_NAME()
                          AND p.query_plan LIKE N''%Table="[[]'' + t.table_name COLLATE DATABASE_DEFAULT + N'']%'')
        ) sub
        WHERE sub.rn = 1;

        /* XPath extraction: fan out parsed plans to all plan_ids sharing each plan_hash */
        ;WITH XMLNAMESPACES (DEFAULT ''http://schemas.microsoft.com/sqlserver/2004/07/showplan'')
        INSERT INTO #PlanObjMap (plan_id, query_id, query_hash, database_name, schema_name, table_name)
        SELECT DISTINCT
            p.plan_id,
            p.query_id,
            q.query_hash,
            REPLACE(REPLACE(COALESCE(obj.value(''(@Database)[1]'', ''sysname''), DB_NAME()), N''['', N''''), N'']'', N'''') AS database_name,
            REPLACE(REPLACE(obj.value(''@Schema'',''sysname''), N''['', N''''), N'']'', N'''') AS schema_name,
            REPLACE(REPLACE(obj.value(''@Table'', ''sysname''), N''['', N''''), N'']'', N'''') AS table_name
        FROM #ParsedPlans pp
        CROSS APPLY pp.plan_xml.nodes(''//RelOp[@PhysicalOp="Table Scan" or @PhysicalOp="RID Lookup"]/*/Object[@Schema and @Table]'') AS n(obj)
        JOIN sys.query_store_plan p ON p.query_plan_hash = pp.query_plan_hash
        JOIN #CpuByPlan cp ON cp.plan_id = p.plan_id
        JOIN sys.query_store_query q ON p.query_id = q.query_id
        WHERE pp.plan_xml IS NOT NULL;
';

            SET @discovery_sql += N'
        /* CPU from Query Store is whole-plan CPU attributed to each referenced heap. */
        INSERT INTO #CpuByObject(object_id, total_cpu_ms, total_logical_reads, total_physical_reads, total_duration_ms, total_executions, plan_count, query_count)
        SELECT h.object_id,
            SUM(cp.total_cpu_ms),
            SUM(cp.total_logical_reads),
            SUM(cp.total_physical_reads),
            SUM(cp.total_duration_ms),
            SUM(cp.total_executions),
            COUNT_BIG(DISTINCT pm.plan_id),
            COUNT_BIG(DISTINCT pm.query_id)
        FROM #Heaps h
        JOIN #PlanObjMap pm ON pm.database_name COLLATE DATABASE_DEFAULT = DB_NAME() COLLATE DATABASE_DEFAULT
                           AND pm.schema_name COLLATE DATABASE_DEFAULT = h.schema_name COLLATE DATABASE_DEFAULT
                           AND pm.table_name  COLLATE DATABASE_DEFAULT = h.table_name  COLLATE DATABASE_DEFAULT
        JOIN #CpuByPlan cp ON cp.plan_id = pm.plan_id
        GROUP BY h.object_id;

        /* Collect distinct query_hash values per heap object */
        ;WITH DistinctHashes AS
        (
            SELECT DISTINCT h.object_id, pm.query_hash
            FROM #Heaps h
            JOIN #PlanObjMap pm ON pm.database_name COLLATE DATABASE_DEFAULT = DB_NAME() COLLATE DATABASE_DEFAULT
                               AND pm.schema_name COLLATE DATABASE_DEFAULT = h.schema_name COLLATE DATABASE_DEFAULT
                               AND pm.table_name  COLLATE DATABASE_DEFAULT = h.table_name  COLLATE DATABASE_DEFAULT
        )
        UPDATE cbo
        SET cbo.query_hashes = sub.query_hashes
        FROM #CpuByObject cbo
        JOIN (
            SELECT object_id, STRING_AGG(CONVERT(varchar(18), query_hash, 1), '','') AS query_hashes
            FROM DistinctHashes
            GROUP BY object_id
        ) sub ON cbo.object_id = sub.object_id;
';

            SET @discovery_sql += N'
        /* Enrich #Targets with CPU data from QS */
        UPDATE t
        SET t.total_cpu_ms          = cbo.total_cpu_ms,
            t.ranking_basis         = N''QS_CPU'',
            t.qs_snapshot_time_utc  = SYSUTCDATETIME(),
            t.qs_total_logical_reads  = cbo.total_logical_reads,
            t.qs_total_physical_reads = cbo.total_physical_reads,
            t.qs_total_duration_ms    = cbo.total_duration_ms,
            t.qs_total_executions     = cbo.total_executions,
            t.qs_plan_count           = cbo.plan_count,
            t.qs_query_count          = cbo.query_count,
            t.qs_query_hashes         = cbo.query_hashes
        FROM #Targets t
        JOIN #CpuByObject cbo ON t.object_id = cbo.object_id
        WHERE t.database_name = DB_NAME();

        /* Report coverage */
        DECLARE @qs_total_plans integer = (SELECT COUNT_BIG(*) FROM #CpuByPlan);
        DECLARE @qs_unique_hashes integer = (SELECT COUNT_BIG(*) FROM #ParsedPlans);
        DECLARE @qs_matched_plans integer = (SELECT COUNT_BIG(DISTINCT plan_id) FROM #PlanObjMap);
        DECLARE @qs_targets_enriched integer = (SELECT COUNT_BIG(*) FROM #Targets WHERE database_name = DB_NAME() AND ranking_basis = N''QS_CPU'');
        DECLARE @qs_targets_total integer = (SELECT COUNT_BIG(*) FROM #Targets WHERE database_name = DB_NAME());

        SET @Msg_inner = N''  QS enrichment: '' + CONVERT(nvarchar(10), @qs_targets_enriched)
            + N''/'' + CONVERT(nvarchar(10), @qs_targets_total) + N'' targets enriched with CPU data (''
            + CONVERT(nvarchar(10), @qs_unique_hashes) + N'' unique plans parsed from ''
            + CONVERT(nvarchar(10), @qs_total_plans) + N'' total).'';
        RAISERROR(@Msg_inner, 10, 1) WITH NOWAIT;

        DROP TABLE #ParsedPlans;
    END
END
';
        END

        /* Replace DATABASE_DEFAULT with the target database collation. The procedure
           runs in master and temp table columns inherit tempdb's collation. */
        SET @discovery_sql = REPLACE(@discovery_sql, N'COLLATE DATABASE_DEFAULT', @discovery_collation_clause);
        SET @discovery_sql = REPLACE(@discovery_sql, N'/*WAIT_AT_LOW_PRIORITY_ALTER*/', @WaitAtLowPriorityClause);
        SET @discovery_sql = REPLACE(@discovery_sql, N'/*WAIT_AT_LOW_PRIORITY_CREATE*/', @WaitAtLowPriorityCreateClause);

        /*
        #209: dynamic SQL must be printable before execution. Without this, a broken
        fragment in the builder surfaces only as "Msg 102 ... near X" with a line
        number relative to a batch the operator cannot see -- which cost real time
        twice during #199/#200 development. LEN is reported so silent nvarchar
        truncation in the builder is visible too.
        */
        IF @Debug = 1
        BEGIN
            SET @dbg_len = LEN(@discovery_sql);
            SET @Msg = CASE WHEN @obfuscate = 1 THEN N'-- @Debug: obfuscated discovery SQL omitted.'
                            ELSE N'-- @Debug: discovery SQL for ' + QUOTENAME(@CurrentDatabaseName) + N', LEN = '
                               + CONVERT(nvarchar(20), @dbg_len) + N' chars, in 2000-char chunks:' END;
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            SET @dbg_pos = 1;
            WHILE @obfuscate = 0 AND @dbg_pos <= @dbg_len
            BEGIN
                SET @dbg_chunk = SUBSTRING(@discovery_sql, @dbg_pos, 2000);
                /* Print via the '%s' ARGUMENT, never as the format string itself:
                   a format string interprets every '%' in the dumped SQL. */
                RAISERROR(N'%s', 10, 1, @dbg_chunk) WITH NOWAIT;
                SET @dbg_pos += 2000;
            END
        END

        /*
        Execute the per-database discovery.
        All parameters are passed in to avoid SQL injection from @Databases input.
        */
        BEGIN TRY
            EXECUTE sys.sp_executesql
                @discovery_sql,
                N'@MinPages_param bigint, @MaxPages_param bigint, @MinForwardedPct_param decimal(6,2),
                  @IncludeHealthyHeaps_param bit,
                  @LookbackDays_param integer, @TopN_param integer,
                  @AllowCiSwap_param bit, @PreferCiSwap_param bit, @Online_param bit,
                  @Maxdop_param integer, @FillFactor_param tinyint, @CpuSource_param varchar(20), @UptimeHours_param float,
                  @UseResumable_param bit, @IncludeTemporalHistory_param bit,
                  @ScanMode_param nvarchar(20), @LockTimeoutMs_param integer,
                  @BelowThreshold_param integer OUTPUT,
                  @MaxRunSeconds_param integer, @RunStart_param datetime2(3),
                  @ScanTruncated_param bit OUTPUT,
                  @HeapScanErrors_param integer OUTPUT',
                @MinPages_param = @MinPages,
                @MaxPages_param = @MaxPages,
                @MinForwardedPct_param = @MinForwardedPct,
                @IncludeHealthyHeaps_param = @IncludeHealthyHeaps,
                @LookbackDays_param = @LookbackDays,
                @TopN_param = @TopN,
                @AllowCiSwap_param = @AllowCiSwap,
                @PreferCiSwap_param = @PreferCiSwap,
                @Online_param = @Online,
                @Maxdop_param = @Maxdop,
                @FillFactor_param = @FillFactor,
                @CpuSource_param = @CpuSourceUpper,
                @UptimeHours_param = @UptimeHours,
                @UseResumable_param = @UseResumable,
                @IncludeTemporalHistory_param = @IncludeTemporalHistory,
                @ScanMode_param = @ScanMode,
                @LockTimeoutMs_param = @LockTimeoutMs,
                @BelowThreshold_param = @heaps_filtered_db OUTPUT,
                @MaxRunSeconds_param = @MaxRunSeconds,
                @RunStart_param = @scan_phase_start,
                @ScanTruncated_param = @scan_truncated_db OUTPUT,
                @HeapScanErrors_param = @heap_scan_errors_db OUTPUT;
        END TRY
        BEGIN CATCH
            SET @discovery_errors += 1;

            /*
            #199: 1222 here means the scan could not get its shared lock, not
            that the database is broken. Naming it matters: the generic wording
            sent operators looking for corruption when the real answer is
            "something else holds an exclusive lock on a heap".
            */
            IF ERROR_NUMBER() = 1222
            BEGIN
                SET @discovery_blocked += 1;
                SET @Msg = N'  BLOCKED scanning ' + @CurrentDatabaseName
                         + N': could not acquire a shared lock within @LockTimeoutMs = '
                         + CONVERT(nvarchar(20), @LockTimeoutMs) + N' ms.'
                         + N' Another session holds an exclusive lock on a heap here.'
                         + N' This database was NOT scanned; its heaps are missing from the results.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
            ELSE
            BEGIN
                SET @Msg = N'  ERROR scanning ' + @CurrentDatabaseName + N': '
                         + CONVERT(nvarchar(10), ERROR_NUMBER()) + N' - ' + LEFT(ERROR_MESSAGE(), 1000);
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END CATCH;

        SET @heaps_filtered += ISNULL(@heaps_filtered_db, 0);
        IF ISNULL(@scan_truncated_db, 0) = 1 SET @scans_truncated += 1;

        /*
        A database that lost individual heaps is a database with scan errors:
        its target list is a subset, and the same warnings must fire. When the
        whole scan threw instead, the CATCH above already counted it and the
        OUTPUT value never came back, so this cannot count it twice.
        */
        IF ISNULL(@heap_scan_errors_db, 0) > 0 SET @discovery_errors += 1;

        /* Set sort_order = target_id for newly inserted rows */
        UPDATE #Targets SET sort_order = target_id WHERE sort_order = 0;

        /* Mark database as completed */
        UPDATE @tmpDatabases SET Completed = 1 WHERE ID = @CurrentDatabaseID;

        /* Track per-database scan stats */
        INSERT INTO @DbScanStats (DatabaseName, HeapsQualified, ScanSeconds)
        VALUES (
            @CurrentDatabaseName,
            (SELECT COUNT_BIG(*) FROM #Targets) - @db_pre_target_count,
            DATEDIFF(SECOND, @db_scan_start, SYSDATETIME())
        );

        /* Scan throttle: WAITFOR between database scans */
        /* Reduces dm_db_index_physical_stats latch contention on busy servers. */
        IF @ScanThrottleMs IS NOT NULL AND @ScanThrottleMs > 0
        BEGIN
            DECLARE @ThrottleDelay varchar(12);
            SET @ThrottleDelay = '00:00:'
                + RIGHT('00' + CONVERT(varchar(2), @ScanThrottleMs / 1000), 2)
                + '.' + RIGHT('000' + CONVERT(varchar(3), @ScanThrottleMs % 1000), 3);
            WAITFOR DELAY @ThrottleDelay;
        END

        /* Scan phase time check: stop scanning if @MaxRunSeconds is exceeded */
        /* Preserve execution time when scan phase is slow */
        IF @MaxRunSeconds IS NOT NULL
           AND DATEDIFF(SECOND, @start_time, SYSDATETIME()) >= @MaxRunSeconds
        BEGIN
            DECLARE @scan_remaining_dbs integer;
            SELECT @scan_remaining_dbs = COUNT_BIG(*) FROM @tmpDatabases WHERE Selected = 1 AND Completed = 0;

            IF @scan_remaining_dbs > 0
            BEGIN
                SET @Msg = N'Time limit reached during scan phase. Skipping '
                         + CONVERT(nvarchar(10), @scan_remaining_dbs) + N' remaining database(s).';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
            BREAK;
        END
    END

/*#endregion 12-DISCOVERY */

/*#region 13-QS-RERANK /* QUERY_STORE global re-rank after discovery */ */
    /*
    QUERY_STORE re-rank: after per-database discovery + enrichment, recalculate
    ranking_score with updated CPU data and reassign sort_order globally.
    This mirrors the QUICKIESTORE re-rank pattern below.
    */
    IF @CpuSourceUpper = 'QUERY_STORE'
       AND EXISTS (SELECT 1 FROM #Targets WHERE ranking_basis = 'QS_CPU')
    BEGIN
        /* Recalculate ranking_score with updated CPU */
        UPDATE #Targets
        SET ranking_score = CONVERT(decimal(8,4),
            (0.4 * LOG10(ISNULL(forwarded_fetch_count, 0) / @UptimeHours + 1)
           + 0.4 * LOG10(COALESCE(total_cpu_ms, 0) + 1)
           + 0.2 * LOG10(forwarded_pct + 1))
          * CASE usage_hint
                WHEN 'WRITE_ONLY' THEN 0.25
                WHEN 'WRITE_HEAVY' THEN 0.5
                ELSE 1.0
            END
        );

        /* Global re-rank sort_order by updated ranking_score */
        ;WITH Reranked AS
        (
            SELECT
                target_id,
                sort_order,
                ROW_NUMBER() OVER (
                    ORDER BY ranking_score DESC
                ) AS new_rank
            FROM #Targets
        )
        UPDATE Reranked SET sort_order = new_rank;
    END

/*#endregion 13-QS-RERANK */

/*#region 14-QUICKIESTORE /* sp_QuickieStore path (single-database) */ */
    /*
    QUICKIESTORE: handled outside the database loop because sp_QuickieStore
    typically runs in the current database context and returns cross-database results.
    TODO: This path needs design thought for multi-database scenarios.
    For now, it only works with single-database mode.
    */
    IF @CpuSourceUpper = 'QUICKIESTORE'
    BEGIN
        RAISERROR(N'Reading CPU data from sp_QuickieStore...', 10, 1) WITH NOWAIT;

        IF @DatabaseCount > 1
        BEGIN
            RAISERROR(N'WARNING: QUICKIESTORE CPU source only applies to the current database context. Targets in other databases are ranked without CPU data and are marked ranking_basis = QUICKIE_OTHER_DB in the result set (#195).', 10, 1) WITH NOWAIT;
        END

        /*
        Build the CREATE TABLE DDL from sp_describe_first_result_set metadata.
        */
        IF OBJECT_ID('tempdb..#CpuByPlan') IS NOT NULL DROP TABLE #CpuByPlan;

        CREATE TABLE #CpuByPlan
        (
            plan_id              bigint NOT NULL PRIMARY KEY,
            total_cpu_ms         bigint NOT NULL,
            total_logical_reads  bigint NOT NULL DEFAULT 0,
            total_physical_reads bigint NOT NULL DEFAULT 0,
            total_duration_ms    bigint NOT NULL DEFAULT 0,
            total_executions     bigint NOT NULL DEFAULT 0
        );

        DECLARE @ddl nvarchar(max) = N'CREATE TABLE #Quickie(';
        DECLARE @ColCount integer = 0;

        /*
        #194: sys.sp_describe_first_result_set is a STORED PROCEDURE and cannot be
        selected FROM. The SELECT-able form is the table-valued function
        sys.dm_exec_describe_first_result_set. The previous name made every
        QUICKIESTORE run fail outright with:
            Msg 208 - Invalid object name 'sys.sp_describe_first_result_set'.
        It went unnoticed because the only QUICKIESTORE test asserts that OMITTING
        @QuickieExecSql is rejected, so this builder was never reached.

        Metadata rows are materialised first so the failure path can report WHY
        the batch could not be described -- "returned no columns" alone does not
        tell the operator that, say, sp_QuickieStore is not installed.
        */
        IF OBJECT_ID('tempdb..#QuickieMeta') IS NOT NULL DROP TABLE #QuickieMeta;

        CREATE TABLE #QuickieMeta
        (
            column_ordinal   integer        NULL,
            name             sysname        NULL,
            system_type_name nvarchar(256)  NULL,
            is_nullable      bit            NULL,
            error_number     integer        NULL,
            error_message    nvarchar(max)  NULL
        );

        BEGIN TRY
            INSERT INTO #QuickieMeta WITH (TABLOCK)
                (column_ordinal, name, system_type_name, is_nullable, error_number, error_message)
            SELECT column_ordinal, name, system_type_name, is_nullable, error_number, error_message
            FROM sys.dm_exec_describe_first_result_set(@QuickieExecSql, NULL, 0);
        END TRY
        BEGIN CATCH
            SET @Msg = N'Could not describe @QuickieExecSql: ' + LEFT(ERROR_MESSAGE(), 800);
            RAISERROR(@Msg, 16, 1);
        END CATCH

        SELECT
            @ddl = @ddl + QUOTENAME(name) + N' ' + system_type_name + N' ' +
                   CASE WHEN is_nullable = 1 THEN N'NULL' ELSE N'NOT NULL' END + N',' + CHAR(10),
            @ColCount = @ColCount + 1
        FROM #QuickieMeta
        WHERE error_number IS NULL
          AND name IS NOT NULL
        ORDER BY column_ordinal;

        IF @ColCount = 0
        BEGIN
            /* Surface the describe error itself -- it names the missing object. */
            DECLARE @QuickieMetaErr nvarchar(max) =
                (SELECT TOP (1) error_message FROM #QuickieMeta
                 WHERE error_number IS NOT NULL ORDER BY column_ordinal);

            SET @Msg = N'Could not determine the result shape of @QuickieExecSql, so #Quickie cannot be built.'
                     + ISNULL(N' Reason: ' + LEFT(@QuickieMetaErr, 800), N'')
                     + N' Check that @QuickieExecSql runs standalone and that sp_QuickieStore is installed.';
            RAISERROR(@Msg, 16, 1);
        END

        SET @ddl = LEFT(@ddl, DATALENGTH(@ddl) / 2 - 2) + N');';

        IF CHARINDEX(QUOTENAME(@QuickiePlanIdColumn), @ddl) = 0
        OR CHARINDEX(QUOTENAME(@QuickieCpuUsColumn), @ddl) = 0
        BEGIN
            RAISERROR(N'Quickie output metadata does not contain required columns. Check @QuickiePlanIdColumn / @QuickieCpuUsColumn.', 16, 1);
        END

        DECLARE @QuickieBatch nvarchar(max) =
            @ddl + N'
INSERT INTO #Quickie EXECUTE sys.sp_executesql @InnerSql;

INSERT INTO #CpuByPlan(plan_id, total_cpu_ms)
SELECT
    CONVERT(bigint, ' + QUOTENAME(@QuickiePlanIdColumn) + N') AS plan_id,
    CONVERT(bigint,
        CASE
            WHEN @Unit = ''ms'' THEN ' + QUOTENAME(@QuickieCpuUsColumn) + N'
            ELSE ' + QUOTENAME(@QuickieCpuUsColumn) + N' / 1000.0
        END
    ) AS total_cpu_ms
FROM #Quickie
WHERE ' + QUOTENAME(@QuickiePlanIdColumn) + N' IS NOT NULL;
';

        /*
        #209: dynamic SQL must be printable before execution. Without this, a broken
        fragment in the builder surfaces only as "Msg 102 ... near X" with a line
        number relative to a batch the operator cannot see -- which cost real time
        twice during #199/#200 development. LEN is reported so silent nvarchar
        truncation in the builder is visible too.
        */
        IF @Debug = 1
        BEGIN
            SET @dbg_len = LEN(@QuickieBatch);
            SET @Msg = CASE WHEN @obfuscate = 1 THEN N'-- @Debug: obfuscated QUICKIESTORE batch omitted.'
                            ELSE N'-- @Debug: QUICKIESTORE batch, LEN = '
                               + CONVERT(nvarchar(20), @dbg_len) + N' chars, in 2000-char chunks:' END;
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            SET @dbg_pos = 1;
            WHILE @obfuscate = 0 AND @dbg_pos <= @dbg_len
            BEGIN
                SET @dbg_chunk = SUBSTRING(@QuickieBatch, @dbg_pos, 2000);
                /* Print via the '%s' ARGUMENT, never as the format string itself:
                   a format string interprets every '%' in the dumped SQL. */
                RAISERROR(N'%s', 10, 1, @dbg_chunk) WITH NOWAIT;
                SET @dbg_pos += 2000;
            END
        END

        EXECUTE sys.sp_executesql
            @QuickieBatch,
            N'@InnerSql nvarchar(max), @Unit varchar(10)',
            @InnerSql = @QuickieExecSql,
            @Unit = @QuickieCpuUnit;

        SET @Msg = N'Loaded ' + CONVERT(nvarchar(10), (SELECT COUNT_BIG(*) FROM #CpuByPlan)) + N' plan(s) with CPU data from QuickieStore.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

        /* Update #Targets with CPU data for the current database */
        /* (QuickieStore CPU mapping via plan XML) */
        DECLARE @QueryStoreRW bit =
            CASE WHEN EXISTS (SELECT 1 FROM sys.database_query_store_options WHERE actual_state_desc = 'READ_WRITE')
                 THEN 1 ELSE 0 END;

        IF @QueryStoreRW = 1 AND EXISTS (SELECT 1 FROM #CpuByPlan)
        BEGIN
            /* Enrich #CpuByPlan with full QS metrics for QUICKIESTORE path */
            /* (QUICKIESTORE only provides CPU; we supplement from QS runtime stats) */
            ;WITH PlanMetrics AS
            (
                SELECT
                    rs.plan_id,
                    SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_logical_io_reads)) AS total_logical_reads,
                    SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_physical_io_reads)) AS total_physical_reads,
                    SUM(CONVERT(bigint, rs.count_executions) * CONVERT(bigint, rs.avg_duration)) / 1000 AS total_duration_ms,
                    SUM(CONVERT(bigint, rs.count_executions)) AS total_executions
                FROM sys.query_store_runtime_stats rs
                JOIN sys.query_store_runtime_stats_interval rsi
                  ON rs.runtime_stats_interval_id = rsi.runtime_stats_interval_id
                WHERE rsi.start_time >= DATEADD(DAY, -@LookbackDays, SYSUTCDATETIME())
                  AND rs.plan_id IN (SELECT plan_id FROM #CpuByPlan)
                GROUP BY rs.plan_id
            )
            UPDATE cp
            SET cp.total_logical_reads  = ISNULL(pm.total_logical_reads, 0),
                cp.total_physical_reads = ISNULL(pm.total_physical_reads, 0),
                cp.total_duration_ms    = ISNULL(pm.total_duration_ms, 0),
                cp.total_executions     = ISNULL(pm.total_executions, 0)
            FROM #CpuByPlan cp
            LEFT JOIN PlanMetrics pm ON cp.plan_id = pm.plan_id;

            ;WITH XMLNAMESPACES (DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan'),
            HeapPlans AS
            (
                /* Pre-filter: only parse plans whose text contains a target table name */
                SELECT p.plan_id, p.query_id, q.query_hash,
                    TRY_CONVERT(xml, p.query_plan) AS plan_xml
                FROM sys.query_store_plan p
                JOIN #CpuByPlan cp ON cp.plan_id = p.plan_id
                JOIN sys.query_store_query q ON p.query_id = q.query_id
                WHERE EXISTS (SELECT 1 FROM #Targets t2 WHERE t2.database_name = DB_NAME()
                              AND p.query_plan LIKE N'%Table="[[]' + t2.table_name COLLATE DATABASE_DEFAULT + N']%')
            ),
            PlanObj AS
            (
                /* Filter to Table Scan RelOps only */
                SELECT DISTINCT
                    hp.plan_id,
                    hp.query_id,
                    hp.query_hash,
                    REPLACE(REPLACE(obj.value('@Schema','sysname'), N'[', N''), N']', N'') AS schema_name,
                    REPLACE(REPLACE(obj.value('@Table','sysname'),  N'[', N''), N']', N'') AS table_name
                FROM HeapPlans hp
                CROSS APPLY hp.plan_xml.nodes('//RelOp[@PhysicalOp="Table Scan"]/*/Object[@Schema and @Table]') AS n(obj)
                WHERE hp.plan_xml IS NOT NULL
            )
            UPDATE t
            SET t.total_cpu_ms          = sub.total_cpu_ms,
                t.ranking_basis         = 'QS_CPU',
                t.qs_snapshot_time_utc  = SYSUTCDATETIME(),
                t.qs_total_logical_reads  = sub.total_logical_reads,
                t.qs_total_physical_reads = sub.total_physical_reads,
                t.qs_total_duration_ms    = sub.total_duration_ms,
                t.qs_total_executions     = sub.total_executions,
                t.qs_plan_count           = sub.plan_count,
                t.qs_query_count          = sub.query_count,
                t.qs_query_hashes         = sub.query_hashes
            FROM #Targets t
            JOIN (
                SELECT t2.target_id,
                    SUM(cp.total_cpu_ms) AS total_cpu_ms,
                    SUM(cp.total_logical_reads) AS total_logical_reads,
                    SUM(cp.total_physical_reads) AS total_physical_reads,
                    SUM(cp.total_duration_ms) AS total_duration_ms,
                    SUM(cp.total_executions) AS total_executions,
                    COUNT_BIG(DISTINCT po.plan_id) AS plan_count,
                    COUNT_BIG(DISTINCT po.query_id) AS query_count,
                    (
                        SELECT STRING_AGG(CONVERT(varchar(18), dh.query_hash, 1), ',')
                        FROM (SELECT DISTINCT po2.query_hash
                              FROM PlanObj po2
                              WHERE po2.schema_name = t2.schema_name AND po2.table_name = t2.table_name) dh
                    ) AS query_hashes
                FROM #Targets t2
                JOIN PlanObj po ON po.schema_name = t2.schema_name AND po.table_name = t2.table_name
                JOIN #CpuByPlan cp ON cp.plan_id = po.plan_id
                WHERE t2.database_name = DB_NAME()
                GROUP BY t2.target_id, t2.schema_name, t2.table_name
            ) sub ON t.target_id = sub.target_id;
        END

        DROP TABLE #CpuByPlan;

        /*
        Re-rank targets after QUICKIESTORE CPU update. The execution loop iterates
        by sort_order, so we reassign sort_order to reflect the updated ranking.
        */
        /* Recalculate ranking_score with updated CPU from QUICKIESTORE */
        UPDATE #Targets
        SET ranking_score = CONVERT(decimal(8,4),
            (0.4 * LOG10(ISNULL(forwarded_fetch_count, 0) / @UptimeHours + 1)
           + 0.4 * LOG10(COALESCE(total_cpu_ms, 0) + 1)
           + 0.2 * LOG10(forwarded_pct + 1))
          * CASE usage_hint
                WHEN 'WRITE_ONLY' THEN 0.25
                WHEN 'WRITE_HEAVY' THEN 0.5
                ELSE 1.0
            END
        );

        /*
        #195: sp_QuickieStore reads the Query Store of the CURRENT database only,
        so targets in any other database were never eligible for CPU enrichment.
        They keep total_cpu_ms = 0 and therefore sort below anything that did get
        CPU data, regardless of real impact.

        That was previously visible only as one startup WARNING, which is easy to
        miss in a long run and says nothing about WHICH rows are affected. Marking
        the rows makes the partial ranking legible per target.
        */
        UPDATE #Targets
        SET ranking_basis = 'QUICKIE_OTHER_DB'
        WHERE database_name <> DB_NAME()
          AND ranking_basis <> 'QS_CPU';

        DECLARE @quickie_unranked bigint = ROWCOUNT_BIG();

        IF @quickie_unranked > 0
        BEGIN
            SET @Msg = N'  ' + CONVERT(nvarchar(10), @quickie_unranked)
                     + N' target(s) outside ' + QUOTENAME(DB_NAME())
                     + N' ranked without CPU data (ranking_basis = QUICKIE_OTHER_DB).'
                     + N' sp_QuickieStore only reads the current database''s Query Store.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END

        ;WITH Reranked AS
        (
            SELECT
                target_id,
                sort_order,
                ROW_NUMBER() OVER (
                    ORDER BY ranking_score DESC
                ) AS new_rank
            FROM #Targets
        )
        UPDATE Reranked SET sort_order = new_rank;
    END

    END /* IF @resume_loaded = 0 AND @parallel_worker = 0 (skip discovery + QUICKIESTORE in resume mode) */

/*#endregion 14-QUICKIESTORE */

/*#region 15-POST-DISCOVERY /* Target count, warnings, zero-target exit */ */
    /*-------------------------------------------------------------------------- */
    /* Final target count */
    /*-------------------------------------------------------------------------- */
    DECLARE @TargetCount integer = (SELECT COUNT_BIG(*) FROM #Targets);

    RAISERROR(N'', 10, 1) WITH NOWAIT;
    SET @Msg = N'Total targets across all databases: ' + CONVERT(nvarchar(10), @TargetCount);
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

    IF @resume_loaded = 0 AND @parallel_worker = 0 AND @discovery_errors > 0
    BEGIN
        SET @Msg = N'WARNING: ' + CONVERT(nvarchar(10), @discovery_errors)
                 + N' database(s) had errors during discovery scan. Check messages above.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    END

    /*
    #199: a blocked scan makes the target list INCOMPLETE, which is a different
    claim from "some database errored". Said separately and in those words, so
    an empty or short result set is never read as "nothing needs rebuilding".
    */
    IF @resume_loaded = 0 AND @parallel_worker = 0 AND @discovery_blocked > 0
    BEGIN
        SET @Msg = N'WARNING: DISCOVERY WAS PARTIAL. '
                 + CONVERT(nvarchar(10), @discovery_blocked)
                 + N' database(s) could not be scanned because another session held an exclusive lock.'
                 + N' Heaps in those databases are absent from these results -- this is not a clean bill of health.'
                 + N' Re-run when the lock clears, or raise @LockTimeoutMs to wait longer.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    END

    /* 8A: Usage_hint uptime warning */
    /*
    #211: dm_db_index_usage_stats accumulates since instance start, so on a
    young instance the WRITE_HEAVY/WRITE_ONLY classification reflects days of
    data, not the workload -- a table read by a weekly report and written daily
    looks WRITE_ONLY for its first week after a restart. usage_hint is not
    advisory here: it multiplies the ranking (x0.5 / x0.25) and, with
    @SkipWriteHeavy = 1, excludes targets entirely. The threshold is 7 days
    (168 hours), the established practice for usage-based recommendations
    (Erik Darling's sp_IndexCleanup refuses them below that). The guard was
    previously 24 hours, which said nothing at hour 48.
    */
    IF @UptimeHours < 168.0
       AND EXISTS (SELECT 1 FROM #Targets WHERE usage_hint IS NOT NULL)
    BEGIN
        SET @Msg = N'WARNING: SQL Server has been up only '
                 + CONVERT(nvarchar(20), CONVERT(decimal(6,1), @UptimeHours))
                 + N' hours. usage_hint (WRITE_HEAVY/WRITE_ONLY) is built from dm_db_index_usage_stats,'
                 + N' which resets at restart -- below 7 days of uptime the classification is low-confidence,'
                 + N' and the write-heavy ranking penalty is being applied to it anyway.'
                 + N' A table whose reads are periodic (weekly reports) may be misclassified WRITE_ONLY.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
    END

    /* @SkipWriteHeavy: remove write-heavy heaps entirely when requested */
    IF @SkipWriteHeavy = 1
    BEGIN
        DECLARE @skip_wh_cnt integer;
        SELECT @skip_wh_cnt = COUNT_BIG(*) FROM #Targets WHERE usage_hint IN (N'WRITE_HEAVY', N'WRITE_ONLY');

        IF @skip_wh_cnt > 0
        BEGIN
            DECLARE @skip_wh_name nvarchar(512);
            DECLARE skip_wh_cursor CURSOR LOCAL FAST_FORWARD FOR
                SELECT QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name)
                FROM #Targets WHERE usage_hint IN (N'WRITE_HEAVY', N'WRITE_ONLY') ORDER BY sort_order;
            OPEN skip_wh_cursor;
            FETCH NEXT FROM skip_wh_cursor INTO @skip_wh_name;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @Msg = N'SKIPPED (write-heavy): ' + @skip_wh_name + N' -- @SkipWriteHeavy = 1';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                FETCH NEXT FROM skip_wh_cursor INTO @skip_wh_name;
            END
            CLOSE skip_wh_cursor;
            DEALLOCATE skip_wh_cursor;

            DELETE FROM #Targets WHERE usage_hint IN (N'WRITE_HEAVY', N'WRITE_ONLY');
            SET @TargetCount = (SELECT COUNT_BIG(*) FROM #Targets);

            SET @Msg = CONVERT(nvarchar(10), @skip_wh_cnt) + N' write-heavy heap(s) excluded by @SkipWriteHeavy = 1.'
                     + CASE
                           WHEN @UptimeHours < 168.0
                               THEN N' NOTE: uptime is under 7 days, so these exclusions rest on'
                                  + N' LOW-CONFIDENCE usage data (#211). Re-check after a week of uptime.'
                           ELSE N''
                       END;
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* RCSI version store pressure warning */
    /* Online rebuilds on RCSI databases generate version store data in tempdb. */
    BEGIN
        DECLARE @rcsi_dbs nvarchar(max);
        SELECT @rcsi_dbs = STRING_AGG(sub.database_name, N', ')
        FROM (SELECT DISTINCT t.database_name
              FROM #Targets t
              JOIN sys.databases d ON d.name = t.database_name COLLATE DATABASE_DEFAULT
              WHERE d.is_read_committed_snapshot_on = 1
                AND t.page_count > 100000) sub;

        IF @rcsi_dbs IS NOT NULL
        BEGIN
            SET @Msg = N'WARNING: RCSI enabled on [' + @rcsi_dbs
                     + N']. Online rebuild of large heaps will generate version store data in tempdb.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* Transaction log impact warning */
    /* FULL recovery databases generate significant log for rebuilds. */
    BEGIN
        DECLARE @full_recovery_dbs nvarchar(max);
        DECLARE @total_est_log_gb decimal(10,2);

        SELECT @full_recovery_dbs = STRING_AGG(sub.database_name, N', ')
        FROM (SELECT DISTINCT t.database_name
              FROM #Targets t
              JOIN sys.databases d ON d.name = t.database_name COLLATE DATABASE_DEFAULT
              WHERE d.recovery_model_desc = N'FULL') sub;

        SELECT @total_est_log_gb = CONVERT(decimal(10,2), SUM(t.page_count) * 8192.0 / 1073741824)
        FROM #Targets t
        JOIN sys.databases d ON d.name = t.database_name COLLATE DATABASE_DEFAULT
        WHERE d.recovery_model_desc = N'FULL';

        IF @full_recovery_dbs IS NOT NULL AND @total_est_log_gb > 1.0
        BEGIN
            SET @Msg = N'WARNING: Database(s) [' + @full_recovery_dbs
                     + N'] use FULL recovery. Estimated ~'
                     + CONVERT(nvarchar(20), @total_est_log_gb)
                     + N' GB of transaction log will be generated. Ensure frequent log backups.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* 8N: TDE detection and throughput warning */
    BEGIN
        DECLARE @tde_dbs nvarchar(max);
        SELECT @tde_dbs = STRING_AGG(sub.database_name, N', ')
        FROM (SELECT DISTINCT t.database_name
              FROM #Targets t
              WHERE EXISTS (
                  SELECT 1
                  FROM sys.dm_database_encryption_keys dek
                  WHERE dek.database_id = DB_ID(t.database_name)
                    AND dek.encryption_state >= 3
              )) sub;

        IF @tde_dbs IS NOT NULL
        BEGIN
            SET @Msg = N'WARNING: Database(s) [' + @tde_dbs
                     + N'] have TDE enabled. Rebuild throughput may be 30-50%% lower than unencrypted databases.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* 9J: AG sync-commit warning */
    BEGIN
        DECLARE @ag_sync_dbs nvarchar(max);
        SELECT @ag_sync_dbs = STRING_AGG(sub.database_name, N', ')
        FROM (SELECT DISTINCT t.database_name
              FROM #Targets t
              WHERE EXISTS (
                  SELECT 1
                  FROM sys.dm_hadr_database_replica_states drs
                  WHERE drs.database_id = DB_ID(t.database_name)
                    AND drs.is_local = 0
                    AND drs.synchronization_state = 1 /* SYNCHRONIZED (sync commit) */
              )) sub;

        IF @ag_sync_dbs IS NOT NULL
        BEGIN
            DECLARE @ag_large_pages bigint;
            SELECT @ag_large_pages = SUM(t.page_count)
            FROM #Targets t
            WHERE EXISTS (
                SELECT 1
                FROM sys.dm_hadr_database_replica_states drs
                WHERE drs.database_id = DB_ID(t.database_name)
                  AND drs.is_local = 0
                  AND drs.synchronization_state = 1
            );

            IF @ag_large_pages > 100000 /* Only warn for large rebuilds (>800 MB) */
            BEGIN
                SET @Msg = N'WARNING: Database(s) [' + @ag_sync_dbs
                         + N'] use synchronous AG commit. Rebuild throughput may be limited by secondary replica I/O.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END
    END

    /* 9K: Backup running check */
    BEGIN
        DECLARE @backup_dbs nvarchar(max);
        SELECT @backup_dbs = STRING_AGG(sub.database_name, N', ')
        FROM (SELECT DISTINCT t.database_name
              FROM #Targets t
              WHERE EXISTS (
                  SELECT 1
                  FROM sys.dm_exec_requests r
                  WHERE r.database_id = DB_ID(t.database_name)
                    AND r.command LIKE N'BACKUP%'
              )) sub;

        IF @backup_dbs IS NOT NULL
        BEGIN
            SET @Msg = N'WARNING: Backup operation active on database(s) [' + @backup_dbs
                     + N']. Rebuild will increase backup duration.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /*
    #145: VLF count advisory for FULL recovery databases with large targets.
    High VLF counts increase log operation overhead. DBCC LOGINFO row count = VLF count.
    Warn when VLF count > 1000 for databases containing rebuild targets.
    */
    BEGIN
        DECLARE @vlf_db sysname, @vlf_count integer, @vlf_sql nvarchar(max);
        DECLARE @vlf_warnings nvarchar(max) = N'';

        CREATE TABLE #VlfInfo (
            RecoveryUnitId integer NULL, FileId integer NULL, FileSize bigint NULL,
            StartOffset bigint NULL, FSeqNo integer NULL, Status integer NULL,
            Parity tinyint NULL, CreateLSN numeric(25,0) NULL
        );

        DECLARE vlf_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT DISTINCT t.database_name
            FROM #Targets t
            JOIN sys.databases d ON d.name = t.database_name COLLATE DATABASE_DEFAULT
            WHERE d.recovery_model_desc = N'FULL'
              AND t.page_count > 10000; /* only check for non-trivial targets */
        OPEN vlf_cursor;
        FETCH NEXT FROM vlf_cursor INTO @vlf_db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                TRUNCATE TABLE #VlfInfo;
                SET @vlf_sql = N'USE ' + QUOTENAME(@vlf_db) + N'; DBCC LOGINFO WITH NO_INFOMSGS;';
                INSERT INTO #VlfInfo EXECUTE sys.sp_executesql @vlf_sql;
                SET @vlf_count = ROWCOUNT_BIG();

                IF @vlf_count > 1000
                BEGIN
                    SET @vlf_warnings += CASE WHEN @vlf_warnings = N'' THEN N'' ELSE N', ' END
                                       + @vlf_db + N' (' + CONVERT(nvarchar(10), @vlf_count) + N' VLFs)';
                END
            END TRY
            BEGIN CATCH
                /* Silently skip VLF check for this database */
            END CATCH
            FETCH NEXT FROM vlf_cursor INTO @vlf_db;
        END
        CLOSE vlf_cursor;
        DEALLOCATE vlf_cursor;
        DROP TABLE #VlfInfo;

        IF @vlf_warnings <> N''
        BEGIN
            SET @Msg = N'WARNING: High VLF count on [' + @vlf_warnings
                     + N']. Log-intensive rebuilds may be slower. Consider shrinking and re-growing the log file.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* #20: Tempdb free space pre-flight check for CI swap targets */
    IF EXISTS (SELECT 1 FROM #Targets WHERE action_chosen = 'CI_SWAP_ONLINE')
    BEGIN
        DECLARE @tempdb_free_mb decimal(18,2) = NULL;
        DECLARE @largest_ci_swap_mb decimal(18,2);
        DECLARE @largest_ci_swap_table sysname;

        BEGIN TRY
            SELECT @tempdb_free_mb = SUM(unallocated_extent_page_count) * 8.0 / 1024.0
            FROM tempdb.sys.dm_db_file_space_usage;
        END TRY
        BEGIN CATCH
            SET @tempdb_free_mb = NULL;
        END CATCH

        /* Estimate tempdb sort space: page_count * 8KB * 1.2 (20% buffer) converted to MB */
        SELECT TOP (1)
            @largest_ci_swap_mb = CONVERT(decimal(18,2), page_count * 8.0 * 1.2 / 1024.0),
            @largest_ci_swap_table = QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name)
        FROM #Targets
        WHERE action_chosen = 'CI_SWAP_ONLINE'
        ORDER BY page_count DESC;

        IF @tempdb_free_mb IS NOT NULL AND @largest_ci_swap_mb IS NOT NULL
           AND @largest_ci_swap_mb > @tempdb_free_mb
        BEGIN
            SET @Msg = N'WARNING: Tempdb has ' + CONVERT(nvarchar(20), CONVERT(integer, @tempdb_free_mb))
                     + N' MB free. Largest CI swap target (' + @largest_ci_swap_table
                     + N') requires approximately ' + CONVERT(nvarchar(20), CONVERT(integer, @largest_ci_swap_mb))
                     + N' MB for sort space. Consider reducing concurrent maintenance jobs or increasing tempdb.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /* #115: Post-discovery summary of CI swap targets with FK references */
    IF EXISTS (SELECT 1 FROM #Targets WHERE has_fk_references = 1 AND action_chosen = 'CI_SWAP_ONLINE')
    BEGIN
        DECLARE @fk_summary_list nvarchar(max);
        SELECT @fk_summary_list = STRING_AGG(
            N'  ' + QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name)
            + N' (' + CONVERT(nvarchar(10), fk_ref_count) + N' FK ref(s))',
            NCHAR(10))
        FROM #Targets
        WHERE has_fk_references = 1 AND action_chosen = 'CI_SWAP_ONLINE';

        SET @Msg = N'WARNING: The following CI swap targets have foreign key references. '
                 + N'After CI swap, FK child table NCI row locators change from RID to CI key. '
                 + N'Query plans referencing FK child NCIs may need recompilation.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        RAISERROR(@fk_summary_list, 10, 1) WITH NOWAIT;
    END

    /*
    #97: Per-database orphaned CI detection.
    Scan for CX__Temp__ clustered indexes left behind by prior failed CI swap DROP operations.
    These tables are invisible to discovery (index_id = 1, not 0) and require manual cleanup.
    Only scan databases in scope (not all databases on the server).
    */
    IF @resume_loaded = 0 AND @parallel_worker = 0
    BEGIN
        DECLARE @orphan_db sysname, @orphan_sql nvarchar(max), @orphan_results nvarchar(max);
        DECLARE orphan_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT DatabaseName FROM @tmpDatabases WHERE Selected = 1 AND Completed = 1;
        OPEN orphan_cursor;
        FETCH NEXT FROM orphan_cursor INTO @orphan_db;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @orphan_results = NULL;
            BEGIN TRY
                SET @orphan_sql = N'SELECT @out = STRING_AGG(
                    N''  '' + QUOTENAME(s.name) + N''.'' + QUOTENAME(t.name)
                    + N'' -- '' + N''DROP INDEX '' + QUOTENAME(i.name)
                    + N'' ON '' + QUOTENAME(@db_param) + N''.'' + QUOTENAME(s.name) + N''.'' + QUOTENAME(t.name) + N'';'',
                    NCHAR(10))
                FROM ' + QUOTENAME(@orphan_db) + N'.sys.indexes i
                JOIN ' + QUOTENAME(@orphan_db) + N'.sys.tables t ON t.object_id = i.object_id
                JOIN ' + QUOTENAME(@orphan_db) + N'.sys.schemas s ON s.schema_id = t.schema_id
                WHERE i.name LIKE N''CX!_!_Temp!_!_%'' ESCAPE N''!''
                  AND i.type = 1
                  AND NOT EXISTS (
                    SELECT 1 FROM #Targets tgt
                    WHERE tgt.database_name = @db_param COLLATE DATABASE_DEFAULT
                      AND tgt.schema_name = s.name COLLATE DATABASE_DEFAULT
                      AND tgt.table_name = t.name COLLATE DATABASE_DEFAULT
                  );';
                EXECUTE sys.sp_executesql @orphan_sql,
                    N'@db_param sysname, @out nvarchar(max) OUTPUT',
                    @db_param = @orphan_db, @out = @orphan_results OUTPUT;
            END TRY
            BEGIN CATCH
                SET @orphan_results = NULL; /* don't block on metadata errors */
            END CATCH

            IF @orphan_results IS NOT NULL
            BEGIN
                SET @Msg = N'WARNING: Orphaned temp clustered index(es) found in [' + @orphan_db
                         + N'] from a prior failed CI swap DROP. These tables are no longer heaps and need manual cleanup:';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                RAISERROR(@orphan_results, 10, 1) WITH NOWAIT;
            END

            FETCH NEXT FROM orphan_cursor INTO @orphan_db;
        END
        CLOSE orphan_cursor;
        DEALLOCATE orphan_cursor;
    END

    RAISERROR(N'', 10, 1) WITH NOWAIT;

    IF @TargetCount = 0 AND @parallel_worker = 0
    BEGIN
        RAISERROR(N'No heaps met thresholds in any database. Nothing to do.', 10, 1) WITH NOWAIT;

        /* Write HEAP_SCAN_SUMMARY even for zero targets (confirms "proc ran, found nothing") */
        IF @PlanOnly = 1 AND @LogToTable = 'Y' AND @commandlog_exists = 1 AND @resume_loaded = 0
        BEGIN
            INSERT INTO dbo.CommandLog
                (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType,
                 StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
            VALUES
            (
                CASE WHEN @obfuscate = 1 THEN @obfuscated_database_name ELSE ISNULL(@Databases, DB_NAME()) END,
                N'dbo',
                N'sp_HeapDoctor',
                N'P',
                CASE WHEN @obfuscate = 1 THEN @logged_invocation_command ELSE @invocation_command END,
                N'HEAP_SCAN_SUMMARY',
                @start_time,
                SYSDATETIME(),
                0,
                NULL,
                (
                    SELECT
                        @Version AS Version,
                        @RankingAlgoVersion AS RankingAlgoVersion,
                        @RunID AS RunID,
                        0 AS TargetCount,
                        @DatabaseCount AS DatabasesScanned,
                        0 AS TotalPageCount,
                        CONVERT(decimal(18,2), 0) AS TotalSizeMB,
                        @CpuSourceUpper AS CpuSource,
                        DATEDIFF(SECOND, @start_time, SYSDATETIME()) AS ElapsedSeconds,
                        CONVERT(nvarchar(30), @SqlServerStartTime, 126) AS SqlServerStartTime,
                        CONVERT(decimal(10,1), @UptimeHours) AS UptimeHours,
                        0 AS DatabasesWithTargets,
                        CONVERT(bigint, 0) AS TotalCpuMs,
                        CONVERT(bigint, 0) AS TotalForwardedRecordCount,
                        CONVERT(bigint, 0) AS TotalForwardedFetchCount,
                        (
                            SELECT
                                CASE WHEN @obfuscate = 1
                                     THEN N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                          (N'SHA2_256', @passphrase + DatabaseName), 2), 8)
                                     ELSE DatabaseName END AS [Name],
                                HeapsQualified,
                                ScanSeconds
                            FROM @DbScanStats
                            ORDER BY DatabaseName
                            FOR XML RAW(N'Database'), TYPE
                        ) AS Databases
                    FOR XML RAW(N'ScanSummary'), ELEMENTS, TYPE
                )
            );
        END

        /*
        Output parameter contract: set them on this exit path too, not only on
        normal completion. This return previously left all four NULL, so a
        caller doing

            EXECUTE dbo.sp_HeapDoctor @TargetsFound = @t OUTPUT ...
            IF @t = 0 ...

        got NULL, the comparison was never true, and "nothing needed rebuilding"
        was indistinguishable from "the procedure never ran". Zero is the honest
        answer: discovery completed and qualified nothing.

        Convention adopted from sp_StatUpdate (CONSISTENCY_GUIDELINES.md,
        "Output Parameter Contract"), which sets OUTPUT parameters on both its
        early-return and main-summary paths for exactly this reason.
        */
        SET @TargetsFound = 0;
        SET @Succeeded    = 0;
        SET @Failed       = 0;
        SET @Skipped      = 0;

        /*
        #203: this path returns before the cleanup region, so the verdict is
        decided here as well. "No targets" is NOT automatically SUCCESS: if the
        scan was blocked or heaps were filtered out, an empty list is a subset,
        not a clean bill of health.
        */
        IF @discovery_blocked > 0 OR @discovery_errors > 0 OR @heaps_filtered > 0 OR @scans_truncated > 0
        BEGIN
            SET @Status = 'WARNING';
            SET @StatusMessage = N'No targets, but the scan was incomplete: '
                + CASE
                      WHEN @discovery_blocked > 0
                          THEN CONVERT(nvarchar(10), @discovery_blocked) + N' database(s) not scanned (locked); '
                      ELSE N''
                  END
                + CASE
                      WHEN @discovery_errors > @discovery_blocked
                          THEN CONVERT(nvarchar(10), @discovery_errors - @discovery_blocked) + N' database(s) errored; '
                      ELSE N''
                  END
                + CASE
                      WHEN @heaps_filtered > 0
                          THEN CONVERT(nvarchar(10), @heaps_filtered) + N' heap(s) below @MinForwardedPct; '
                      ELSE N''
                  END
                + CASE
                      WHEN @scans_truncated > 0
                          THEN CONVERT(nvarchar(10), @scans_truncated) + N' database(s) scanned only partially (@MaxRunSeconds); '
                      ELSE N''
                  END
                + N'absence of targets does not mean absence of problems.';
        END
        ELSE
        BEGIN
            SET @Status = 'SUCCESS';
            SET @StatusMessage = N'No heaps met the thresholds. Nothing to do.';
        END

        SET @Msg = N'Status: ' + @Status + N' - ' + @StatusMessage;
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

        IF @disc_lock_result >= 0
            EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor_Discovery', @LockOwner = N'Session';
        IF @lock_result >= 0
            EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor', @LockOwner = N'Session';
        RETURN;
    END

    IF @Debug = 1
    BEGIN
        RAISERROR(N'[DEBUG] Target details:', 10, 1) WITH NOWAIT;
        DECLARE @dbg_tid integer, @dbg_db sysname, @dbg_tbl sysname, @dbg_action varchar(32),
                @dbg_pages bigint, @dbg_fwd decimal(6,2), @dbg_cpu bigint, @dbg_basis varchar(20),
                @dbg_score decimal(8,4);
        DECLARE dbg_tgt CURSOR LOCAL FAST_FORWARD FOR
            SELECT target_id, database_name, table_name, action_chosen,
                   page_count, forwarded_pct, total_cpu_ms, ranking_basis, ranking_score
            FROM #Targets ORDER BY sort_order;
        OPEN dbg_tgt;
        FETCH NEXT FROM dbg_tgt INTO @dbg_tid, @dbg_db, @dbg_tbl, @dbg_action,
                                     @dbg_pages, @dbg_fwd, @dbg_cpu, @dbg_basis, @dbg_score;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @Msg = N'[DEBUG]   #' + CONVERT(nvarchar(10), @dbg_tid)
                     + N' ' + @dbg_db + N'.' + @dbg_tbl
                     + N' | ' + @dbg_action
                     + N' | pages=' + CONVERT(nvarchar(20), @dbg_pages)
                     + N' fwd=' + CONVERT(nvarchar(10), @dbg_fwd) + N'%%'
                     + N' cpu=' + ISNULL(CONVERT(nvarchar(20), @dbg_cpu), N'NULL')
                     + N' basis=' + @dbg_basis
                     + N' score=' + ISNULL(CONVERT(nvarchar(20), @dbg_score), N'NULL');
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            FETCH NEXT FROM dbg_tgt INTO @dbg_tid, @dbg_db, @dbg_tbl, @dbg_action,
                                         @dbg_pages, @dbg_fwd, @dbg_cpu, @dbg_basis, @dbg_score;
        END
        CLOSE dbg_tgt;
        DEALLOCATE dbg_tgt;
    END

/*#endregion 15-POST-DISCOVERY */

/*#region 16-THROUGHPUT /* History-based throughput estimation */ */
    /*-------------------------------------------------------------------------- */
    /* Throughput estimation (history-based) */
    /*-------------------------------------------------------------------------- */
    DECLARE @hist_online_pps    float = NULL;
    DECLARE @hist_offline_pps   float = NULL;
    DECLARE @hist_ciswap_pps    float = NULL;
    DECLARE @hist_any_pps       float = NULL;
    DECLARE @hist_source        varchar(20) = 'NONE';
    DECLARE @hist_sample_count  integer = 0;

    IF @EstimateTime = 1 AND @commandlog_exists = 1
    BEGIN
        ;WITH HistRates AS
        (
            SELECT
                CommandType,
                AVG(
                    CONVERT(float, ExtendedInfo.value('(/ExtendedInfo/PageCount)[1]', 'bigint'))
                    / NULLIF(DATEDIFF(MILLISECOND, StartTime, EndTime) / 1000.0, 0)
                ) AS avg_pps,
                COUNT_BIG(*) AS sample_count
            FROM dbo.CommandLog
            WHERE CommandType IN ('HEAP_REBUILD_ONLINE', 'HEAP_REBUILD_OFFLINE', 'CI_SWAP_ONLINE')
              AND ISNULL(ErrorNumber, 0) = 0
              AND EndTime IS NOT NULL
              AND DATEDIFF(MILLISECOND, StartTime, EndTime) > 100
              AND DATEDIFF(DAY, StartTime, SYSDATETIME()) <= @EstimateLookbackDays
              AND ExtendedInfo.value('(/ExtendedInfo/PageCount)[1]', 'bigint') IS NOT NULL
            GROUP BY CommandType
        )
        SELECT
            @hist_online_pps  = MAX(CASE WHEN CommandType = 'HEAP_REBUILD_ONLINE'  THEN avg_pps END),
            @hist_offline_pps = MAX(CASE WHEN CommandType = 'HEAP_REBUILD_OFFLINE' THEN avg_pps END),
            @hist_ciswap_pps  = MAX(CASE WHEN CommandType = 'CI_SWAP_ONLINE'       THEN avg_pps END),
            @hist_any_pps     = SUM(avg_pps * sample_count) / NULLIF(SUM(sample_count), 0),
            @hist_sample_count = SUM(sample_count)
        FROM HistRates;

        IF @hist_any_pps IS NOT NULL
            SET @hist_source = 'HISTORY';
    END

    IF @EstimateTime = 1
    BEGIN
        IF @hist_source = 'NONE'
        BEGIN
            /* #88: Cold-start baseline when no CommandLog history */
            IF @BaselineRebuildMBPerMin IS NOT NULL
            BEGIN
                /* Convert MB/min to pages/sec: (MB/min * 128 pages/MB) / 60 sec/min */
                SET @hist_any_pps = @BaselineRebuildMBPerMin * 128.0 / 60.0;
                SET @hist_source = 'BASELINE';

                SET @Msg = N'EstimateTime: Using baseline rate ' + CONVERT(nvarchar(10), @BaselineRebuildMBPerMin) + N' MB/min ('
                         + CONVERT(nvarchar(20), CONVERT(integer, @hist_any_pps)) + N' pages/sec). Calibrate with prior rebuild observations.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
            ELSE
            BEGIN
                RAISERROR(N'EstimateTime: No historical rebuild data found in CommandLog. Use @BaselineRebuildMBPerMin for cold-start estimates or run with @LogToTable=''Y''.', 10, 1) WITH NOWAIT;
            END
        END
        ELSE
        BEGIN
            SET @Msg = N'EstimateTime: Historical throughput (pages/sec):'
                     + CASE WHEN @hist_online_pps  IS NOT NULL THEN N'  ONLINE='  + CONVERT(nvarchar(20), CONVERT(integer, @hist_online_pps )) ELSE N'' END
                     + CASE WHEN @hist_offline_pps IS NOT NULL THEN N'  OFFLINE=' + CONVERT(nvarchar(20), CONVERT(integer, @hist_offline_pps)) ELSE N'' END
                     + CASE WHEN @hist_ciswap_pps  IS NOT NULL THEN N'  CI_SWAP=' + CONVERT(nvarchar(20), CONVERT(integer, @hist_ciswap_pps )) ELSE N'' END
                     + N'  (' + CONVERT(nvarchar(10), @hist_sample_count) + N' sample' + CASE WHEN @hist_sample_count <> 1 THEN N's' ELSE N'' END + N')';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;

            IF @hist_sample_count < 3
            BEGIN
                RAISERROR(N'EstimateTime: WARNING - estimate based on fewer than 3 samples. Run a few more rebuilds to improve accuracy.', 10, 1) WITH NOWAIT;
            END
        END

        /* Populate estimate columns on #Targets (runs for both HISTORY and BASELINE) */
        IF @hist_any_pps IS NOT NULL
        BEGIN
            UPDATE #Targets
            SET est_pages_per_sec = CASE action_chosen
                    WHEN 'HEAP_REBUILD_ONLINE'  THEN COALESCE(@hist_online_pps,  @hist_any_pps)
                    WHEN 'HEAP_REBUILD_OFFLINE' THEN COALESCE(@hist_offline_pps, @hist_any_pps)
                    WHEN 'CI_SWAP_ONLINE'       THEN COALESCE(@hist_ciswap_pps,  @hist_any_pps)
                    ELSE @hist_any_pps
                END;

            UPDATE #Targets
            SET est_seconds = CEILING(page_count / NULLIF(est_pages_per_sec, 0))
            WHERE est_pages_per_sec IS NOT NULL;

            UPDATE #Targets
            SET est_duration = CASE WHEN est_seconds / 3600 < 10
                                    THEN '0' + CONVERT(varchar(10), est_seconds / 3600)
                                    ELSE CONVERT(varchar(10), est_seconds / 3600)
                               END + ':'
                             + RIGHT('00' + CONVERT(varchar(2), (est_seconds % 3600) / 60), 2) + ':'
                             + RIGHT('00' + CONVERT(varchar(2), est_seconds % 60), 2)
            WHERE est_seconds IS NOT NULL;

            /* Print total estimate summary */
            DECLARE @total_est_sec integer;
            SELECT @total_est_sec = SUM(est_seconds) FROM #Targets WHERE est_seconds IS NOT NULL;

            IF @total_est_sec IS NOT NULL
            BEGIN
                SET @Msg = N'EstimateTime: Total estimated remediation: '
                         + CASE WHEN @total_est_sec / 3600 < 10
                                THEN '0' + CONVERT(varchar(10), @total_est_sec / 3600)
                                ELSE CONVERT(varchar(10), @total_est_sec / 3600)
                           END + ':'
                         + RIGHT('00' + CONVERT(varchar(2), (@total_est_sec % 3600) / 60), 2) + ':'
                         + RIGHT('00' + CONVERT(varchar(2), @total_est_sec % 60), 2)
                         + N' (' + CONVERT(nvarchar(20), @total_est_sec) + N's) based on '
                         + CASE @hist_source WHEN 'BASELINE' THEN N'baseline rate' ELSE CONVERT(nvarchar(10), @EstimateLookbackDays) + N'-day history' END;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END
        RAISERROR(N'', 10, 1) WITH NOWAIT;
    END

/*#endregion 16-THROUGHPUT */

/*#region 17-FILTERS-PROJECTIONS /* Write-heavy, trending, impact projections, churn */ */
    /* Warn about write-heavy heaps (rebuilding is a band-aid for staging/ETL tables) */
    IF EXISTS (SELECT 1 FROM #Targets WHERE usage_hint IS NOT NULL)
    BEGIN
        DECLARE @write_cnt integer = (SELECT COUNT_BIG(*) FROM #Targets WHERE usage_hint IS NOT NULL);
        SET @Msg = N'WARNING: ' + CONVERT(nvarchar(10), @write_cnt)
                 + N' target(s) flagged as write-heavy (more updates than reads). '
                 + N'Forwarded records may recur. Consider adding a clustered index.';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        RAISERROR(N'', 10, 1) WITH NOWAIT;
    END

    /* Azure SQL Database DTU/vCore warning */
    IF @EngineEdition = 5
    BEGIN
        RAISERROR(N'WARNING: Azure SQL Database detected. Online rebuilds consume significant DTU/vCore resources. Consider running during off-peak hours.', 10, 1) WITH NOWAIT;
        RAISERROR(N'', 10, 1) WITH NOWAIT;
    END

    /* 9L: Trending columns from CommandLog history (skip in resume mode: already in XML) */
    IF @resume_loaded = 0 AND @parallel_worker = 0 AND @commandlog_exists = 1
    BEGIN
        UPDATE t
        SET
            t.prev_forwarded_pct = hist.prev_fwd_pct,
            t.rebuilds_in_90d = hist.rebuild_count,
            t.days_since_last_rebuild = hist.days_since
        FROM #Targets t
        OUTER APPLY (
            SELECT TOP 1
                CASE WHEN cl.ExtendedInfo IS NOT NULL
                     THEN cl.ExtendedInfo.value('(/ExtendedInfo/ForwardedPct)[1]', 'decimal(6,2)')
                     ELSE NULL END AS prev_fwd_pct,
                NULL AS rebuild_count, /* placeholder, computed separately */
                DATEDIFF(DAY, cl.EndTime, SYSDATETIME()) AS days_since
            FROM dbo.CommandLog cl
            WHERE cl.DatabaseName = t.database_name
              AND cl.ObjectName = t.table_name
              AND cl.SchemaName = t.schema_name
              AND cl.CommandType IN ('HEAP_REBUILD_ONLINE', 'HEAP_REBUILD_OFFLINE', 'CI_SWAP_ONLINE')
              AND cl.ErrorNumber = 0
            ORDER BY cl.EndTime DESC
        ) hist;

        UPDATE t
        SET t.rebuilds_in_90d = cnt.rebuild_count
        FROM #Targets t
        CROSS APPLY (
            SELECT COUNT_BIG(*) AS rebuild_count
            FROM dbo.CommandLog cl
            WHERE cl.DatabaseName = t.database_name
              AND cl.ObjectName = t.table_name
              AND cl.SchemaName = t.schema_name
              AND cl.CommandType IN ('HEAP_REBUILD_ONLINE', 'HEAP_REBUILD_OFFLINE', 'CI_SWAP_ONLINE')
              AND cl.ErrorNumber = 0
              AND cl.EndTime >= DATEADD(DAY, -90, SYSDATETIME())
        ) cnt;
    END

    /*-------------------------------------------------------------------------- */
    /* Size and impact projections (skip in resume mode: already in XML) */
    /*-------------------------------------------------------------------------- */
    IF @resume_loaded = 0 AND @parallel_worker = 0
    BEGIN
        UPDATE #Targets
        SET
            size_mb = CONVERT(decimal(18,2), page_count) / 128.0,
            est_ci_swap_overhead_mb = CASE
                WHEN action_chosen = 'CI_SWAP_ONLINE'
                THEN CONVERT(decimal(18,2), page_count) / 128.0
                ELSE NULL END,
            est_space_savings_mb = CASE
                WHEN avg_page_space_pct IS NOT NULL AND avg_page_space_pct < 75.0
                THEN CONVERT(decimal(18,2), page_count) * (1.0 - avg_page_space_pct / 100.0) / 128.0
                ELSE NULL END;

        /* est_log_mb: per-target log estimate for FULL recovery databases */
        UPDATE t
        SET t.est_log_mb = CONVERT(decimal(18,2), t.page_count) * 8192.0 / 1048576.0
        FROM #Targets t
        JOIN sys.databases d ON d.name = t.database_name COLLATE DATABASE_DEFAULT
        WHERE d.recovery_model_desc = N'FULL';
    END

    /*
    #185: decide the advisory severity tier for every target, in ONE place.

    The old boundary was footprint-centric: a heap sitting inside a fragile plan
    ecosystem or a lock-sensitive concurrency surface stayed silent purely because
    it was small. Size tells you what a rebuild COSTS; it does not tell you whether
    the chosen action intersects something delicate.

    So structural signals decide WHETHER to warn, and footprint decides HOW LOUDLY:

        structural signal present                      -> CAUTIONARY (floor)
        structural signal present + large footprint    -> SEVERE
        large footprint only, no structural signal     -> INFORMATIONAL
        neither                                        -> NONE

    Footprint can escalate but never de-escalate: a structural signal is never
    merely informational, however small the heap.

    Qualifying structural signals, any one sufficient on its own:
      - plan-ecosystem fragility: forced plans, or Query Store plan breadth at or
        above @PlanCountWarnThreshold (a rebuild invalidates cached plans)
      - concurrency surface: lock escalation set to TABLE
      - the CI swap path was chosen (two NCI rebuilds, tempdb sort space, Sch-M at
        both ends, and a failure mode that leaves the table clustered)

    Replication/CDC is deliberately NOT a qualifying signal; it keeps its own
    dedicated warnings. Live lock exposure is a runtime signal from the pre-flight
    lock check and cannot be known here, so it escalates at execution time instead.
    */
    UPDATE #Targets
    SET warning_severity =
        CASE
            WHEN (has_forced_plans = 1
                  OR (qs_plan_count IS NOT NULL AND qs_plan_count >= @PlanCountWarnThreshold)
                  OR lock_escalation = 0   /* 0 = TABLE */
                  OR action_chosen = 'CI_SWAP_ONLINE')
                 AND (ISNULL(size_mb, 0) > 1024
                      OR ISNULL(est_log_mb, 0) > 1024
                      OR ISNULL(est_ci_swap_overhead_mb, 0) > 1024)
                THEN 'SEVERE'
            WHEN has_forced_plans = 1
                 OR (qs_plan_count IS NOT NULL AND qs_plan_count >= @PlanCountWarnThreshold)
                 OR lock_escalation = 0   /* 0 = TABLE */
                 OR action_chosen = 'CI_SWAP_ONLINE'
                THEN 'CAUTIONARY'
            WHEN ISNULL(size_mb, 0) > 1024
                 OR ISNULL(est_log_mb, 0) > 1024
                 OR ISNULL(est_ci_swap_overhead_mb, 0) > 1024
                THEN 'INFORMATIONAL'
            ELSE 'NONE'
        END;

    /* Churn detection: warn about heaps rebuilt 5+ times in 90 days */
    IF EXISTS (SELECT 1 FROM #Targets WHERE rebuilds_in_90d >= 5)
    BEGIN
        DECLARE @churn_name nvarchar(512);
        DECLARE @churn_cnt integer;
        DECLARE churn_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name),
                   rebuilds_in_90d
            FROM #Targets WHERE rebuilds_in_90d >= 5 ORDER BY sort_order;
        OPEN churn_cursor;
        FETCH NEXT FROM churn_cursor INTO @churn_name, @churn_cnt;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @Msg = N'WARNING: ' + @churn_name + N' has been rebuilt '
                     + CONVERT(nvarchar(10), @churn_cnt)
                     + N' times in the last 90 days. Consider investigating root cause (ETL pattern, row expansion) rather than repeated rebuilds.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            FETCH NEXT FROM churn_cursor INTO @churn_name, @churn_cnt;
        END
        CLOSE churn_cursor;
        DEALLOCATE churn_cursor;
    END

    /* @MinDaysSinceRebuild: skip recently-rebuilt heaps */
    IF @MinDaysSinceRebuild IS NOT NULL
    BEGIN
        IF @commandlog_exists = 0
        BEGIN
            RAISERROR(N'WARNING: @MinDaysSinceRebuild requires dbo.CommandLog for rebuild history. Filter cannot be applied without CommandLog.', 10, 1) WITH NOWAIT;
        END
        ELSE
        BEGIN
            DECLARE @skip_recent_cnt integer;
            SELECT @skip_recent_cnt = COUNT_BIG(*)
            FROM #Targets
            WHERE days_since_last_rebuild IS NOT NULL
              AND days_since_last_rebuild < @MinDaysSinceRebuild;

            IF @skip_recent_cnt > 0
            BEGIN
                DECLARE @skip_recent_name nvarchar(512);
                DECLARE @skip_recent_days integer;
                DECLARE skip_recent_cursor CURSOR LOCAL FAST_FORWARD FOR
                    SELECT QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name),
                           days_since_last_rebuild
                    FROM #Targets
                    WHERE days_since_last_rebuild IS NOT NULL
                      AND days_since_last_rebuild < @MinDaysSinceRebuild
                    ORDER BY sort_order;
                OPEN skip_recent_cursor;
                FETCH NEXT FROM skip_recent_cursor INTO @skip_recent_name, @skip_recent_days;
                WHILE @@FETCH_STATUS = 0
                BEGIN
                    SET @Msg = N'SKIPPED (recently rebuilt): ' + @skip_recent_name
                             + N' -- rebuilt ' + CONVERT(nvarchar(10), @skip_recent_days)
                             + N' day(s) ago (threshold: ' + CONVERT(nvarchar(10), @MinDaysSinceRebuild) + N')';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    FETCH NEXT FROM skip_recent_cursor INTO @skip_recent_name, @skip_recent_days;
                END
                CLOSE skip_recent_cursor;
                DEALLOCATE skip_recent_cursor;

                DELETE FROM #Targets
                WHERE days_since_last_rebuild IS NOT NULL
                  AND days_since_last_rebuild < @MinDaysSinceRebuild;
                SET @TargetCount = (SELECT COUNT_BIG(*) FROM #Targets);

                SET @Msg = CONVERT(nvarchar(10), @skip_recent_cnt)
                         + N' recently-rebuilt heap(s) excluded by @MinDaysSinceRebuild = '
                         + CONVERT(nvarchar(10), @MinDaysSinceRebuild) + N'.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END
    END

/*#endregion 17-FILTERS-PROJECTIONS */

/*#region 18-OBFUSCATION /* Encrypted mapping, pseudo_ columns */ */
    /*-------------------------------------------------------------------------- */
    /* Obfuscation: build encrypted mapping, then populate pseudo_ columns. */
    /* Must build mapping FIRST (needs real names), then populate pseudonyms. */
    /*-------------------------------------------------------------------------- */
    DECLARE @obfu_mapping_encrypted varbinary(max) = NULL;

    IF @obfuscate = 1
    BEGIN
        /* 8a: Build encrypted mapping (stored in HEAP_REBUILD_START or HEAP_SCAN_SUMMARY) */
        IF @commandlog_exists = 1
        BEGIN
            DECLARE @obfu_mapping_xml nvarchar(max);
            SET @obfu_mapping_xml = CONVERT(nvarchar(max), (
                SELECT object_type, real_name, pseudonym
                FROM (
                    SELECT DISTINCT
                        N'DB' AS object_type,
                        database_name AS real_name,
                        N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + database_name), 2), 8) AS pseudonym
                    FROM #Targets
                    UNION ALL
                    SELECT DISTINCT
                        N'Schema',
                        schema_name,
                        N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + schema_name), 2), 8)
                    FROM #Targets
                    UNION ALL
                    SELECT DISTINCT
                        N'Table',
                        table_name,
                        N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + table_name), 2), 8)
                    FROM #Targets
                    UNION ALL
                    SELECT DISTINCT
                        N'Index',
                        key_source_index,
                        N'I_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + key_source_index), 2), 8)
                    FROM #Targets
                    WHERE key_source_index IS NOT NULL
                ) objs
                FOR XML RAW(N'Object'), ROOT(N'ObfuscatedMapping'), ELEMENTS
            ));

            DECLARE @obfu_mapping_bytes varbinary(max) = CONVERT(varbinary(max), @obfu_mapping_xml);
            DECLARE @obfu_mapping_chunks TABLE
            (
                ChunkNumber integer NOT NULL PRIMARY KEY,
                EncryptedHex nvarchar(max) NOT NULL
            );
            DECLARE @mapping_offset bigint = 1, @mapping_chunk_number integer = 1;
            DECLARE @mapping_chunk varbinary(max), @mapping_chunk_encrypted varbinary(max);

            WHILE @mapping_offset <= DATALENGTH(@obfu_mapping_bytes)
            BEGIN
                SET @mapping_chunk = SUBSTRING(@obfu_mapping_bytes, @mapping_offset, 7800);
                SET @mapping_chunk_encrypted = ENCRYPTBYPASSPHRASE(@passphrase, @mapping_chunk);
                IF @mapping_chunk_encrypted IS NULL
                    RAISERROR(N'Obfuscated name mapping encryption returned NULL.', 16, 1);

                INSERT INTO @obfu_mapping_chunks (ChunkNumber, EncryptedHex)
                VALUES (@mapping_chunk_number, CONVERT(nvarchar(max), @mapping_chunk_encrypted, 2));
                SET @mapping_offset += DATALENGTH(@mapping_chunk);
                SET @mapping_chunk_number += 1;
            END

            DECLARE @obfu_mapping_envelope nvarchar(max) = CONVERT(nvarchar(max),
            (
                SELECT ChunkNumber AS [@Sequence], EncryptedHex AS [text()]
                FROM @obfu_mapping_chunks
                ORDER BY ChunkNumber
                FOR XML PATH(N'Chunk'), ROOT(N'EncryptedMapping'), TYPE
            ));
            SET @obfu_mapping_encrypted = CONVERT(varbinary(max), N'HDOM2:' + @obfu_mapping_envelope);
        END

        /* 8b: Populate pseudo_ columns using #ObfuMap for atomic real->pseudo transformation */
        IF OBJECT_ID('tempdb..#ObfuMap') IS NOT NULL DROP TABLE #ObfuMap;

        CREATE TABLE #ObfuMap
        (
            target_id          integer            NOT NULL PRIMARY KEY,
            real_db_quoted     nvarchar(258)  NOT NULL,
            real_schema_quoted nvarchar(258)  NOT NULL,
            real_table_quoted  nvarchar(258)  NOT NULL,
            pseudo_db          sysname        NOT NULL,
            pseudo_schema      sysname        NOT NULL,
            pseudo_table       sysname        NOT NULL,
            real_index         sysname        NULL,
            pseudo_index       sysname        NULL,
            real_table_name    sysname        NOT NULL
        );

        CREATE TABLE #ObfuKeyMap
        (
            target_id        integer   NOT NULL,
            key_ordinal      smallint  NOT NULL,
            real_column_name sysname   NOT NULL,
            PRIMARY KEY (target_id, key_ordinal)
        );

        INSERT INTO #ObfuMap WITH (TABLOCK)
        SELECT
            target_id,
            QUOTENAME(database_name),
            QUOTENAME(schema_name),
            QUOTENAME(table_name),
            N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + database_name), 2), 8),
            N'S_'  + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + schema_name), 2), 8),
            N'T_'  + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + table_name), 2), 8),
            key_source_index,
            CASE WHEN key_source_index IS NOT NULL
                 THEN N'I_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + key_source_index), 2), 8)
                 ELSE NULL END,
            table_name
        FROM #Targets;

        UPDATE t
        SET pseudo_filegroup_name = CASE WHEN data_space_name IS NOT NULL
            THEN N'FG_' + LEFT(CONVERT(nvarchar(64), HASHBYTES(N'SHA2_256', @passphrase + data_space_name), 2), 8)
            ELSE NULL END
        FROM #Targets AS t;

        /* Render key-column pseudonyms from catalog rows, so commas and escaped brackets stay unambiguous. */
        DECLARE @obfu_database_name sysname,
                @obfu_key_columns_sql nvarchar(max);
        DECLARE obfu_database_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT DISTINCT database_name
            FROM #Targets
            WHERE key_source_index IS NOT NULL;

        OPEN obfu_database_cursor;
        FETCH NEXT FROM obfu_database_cursor INTO @obfu_database_name;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @obfu_key_columns_sql = N'
                USE ' + QUOTENAME(@obfu_database_name) + N';
                UPDATE target
                SET target.object_id = CASE WHEN target.object_id = 0
                                            THEN COALESCE(table_metadata.object_id, 0) ELSE target.object_id END,
                    target.temp_key_cols = COALESCE(target.temp_key_cols, key_columns.real_key_cols),
                    target.pseudo_temp_key_cols = key_columns.pseudo_key_cols
                FROM #Targets AS target
                OUTER APPLY
                (
                    SELECT TOP (1) table_row.object_id
                    FROM sys.tables AS table_row
                    INNER JOIN sys.schemas AS schema_row
                        ON schema_row.schema_id = table_row.schema_id
                    WHERE table_row.name = target.table_name COLLATE DATABASE_DEFAULT
                      AND schema_row.name = target.schema_name COLLATE DATABASE_DEFAULT
                ) AS table_metadata
                OUTER APPLY
                (
                    SELECT
                        STRING_AGG
                        (
                            CONVERT(nvarchar(max), QUOTENAME(column_metadata.name)),
                            N'',''
                        ) WITHIN GROUP (ORDER BY index_column.key_ordinal) AS real_key_cols,
                        STRING_AGG
                    (
                        CONVERT(nvarchar(max), QUOTENAME
                        (
                            N''C_'' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                            (
                                N''SHA2_256'', @passphrase + column_metadata.name
                            ), 2), 8)
                        )),
                        N'',''
                    ) WITHIN GROUP (ORDER BY index_column.key_ordinal) AS pseudo_key_cols
                    FROM sys.indexes AS source_index
                    INNER JOIN sys.index_columns AS index_column
                        ON index_column.object_id = source_index.object_id
                       AND index_column.index_id = source_index.index_id
                    INNER JOIN sys.columns AS column_metadata
                        ON column_metadata.object_id = index_column.object_id
                       AND column_metadata.column_id = index_column.column_id
                    WHERE source_index.object_id = COALESCE(NULLIF(target.object_id, 0), table_metadata.object_id)
                      AND source_index.name = target.key_source_index COLLATE DATABASE_DEFAULT
                      AND index_column.key_ordinal > 0
                      AND index_column.is_included_column = 0
                ) AS key_columns
                WHERE target.database_name = @database_name COLLATE DATABASE_DEFAULT
                  AND target.key_source_index IS NOT NULL;

                INSERT INTO #ObfuKeyMap (target_id, key_ordinal, real_column_name)
                SELECT target.target_id, index_column.key_ordinal, column_metadata.name
                FROM #Targets AS target
                INNER JOIN sys.indexes AS source_index
                    ON source_index.object_id = target.object_id
                   AND source_index.name = target.key_source_index COLLATE DATABASE_DEFAULT
                INNER JOIN sys.index_columns AS index_column
                    ON index_column.object_id = source_index.object_id
                   AND index_column.index_id = source_index.index_id
                INNER JOIN sys.columns AS column_metadata
                    ON column_metadata.object_id = index_column.object_id
                   AND column_metadata.column_id = index_column.column_id
                WHERE target.database_name = @database_name COLLATE DATABASE_DEFAULT
                  AND target.key_source_index IS NOT NULL
                  AND index_column.key_ordinal > 0
                  AND index_column.is_included_column = 0;';

            EXECUTE sys.sp_executesql
                @obfu_key_columns_sql,
                N'@passphrase nvarchar(max), @database_name sysname',
                @passphrase = @passphrase,
                @database_name = @obfu_database_name;

            FETCH NEXT FROM obfu_database_cursor INTO @obfu_database_name;
        END
        CLOSE obfu_database_cursor;
        DEALLOCATE obfu_database_cursor;

        UPDATE t
        SET pseudo_command_text = CASE
            WHEN t.temp_key_cols IS NOT NULL AND t.pseudo_temp_key_cols IS NOT NULL
                THEN REPLACE(t.command_text,
                    N'(' + t.temp_key_cols + N')',
                    N'(' + t.pseudo_temp_key_cols + N')')
            ELSE t.command_text
        END
        FROM #Targets AS t;

        UPDATE t
        SET pseudo_command_text = CASE
            WHEN t.data_space_name IS NOT NULL
             AND t.data_space_name <> N'PRIMARY'
             AND t.pseudo_filegroup_name IS NOT NULL
                THEN REPLACE(t.pseudo_command_text,
                    N' ON ' + QUOTENAME(t.data_space_name),
                    N' ON ' + QUOTENAME(t.pseudo_filegroup_name))
            ELSE t.pseudo_command_text
        END
        FROM #Targets AS t;

        /* Apply pseudonyms to pseudo_ columns + REPLACE real names in command strings */
        UPDATE t
        SET
            t.pseudo_database_name = m.pseudo_db,
            t.pseudo_schema_name   = m.pseudo_schema,
            t.pseudo_table_name    = m.pseudo_table,
            t.pseudo_key_index     = m.pseudo_index,
            t.pseudo_command_text  = REPLACE(REPLACE(REPLACE(
                                        REPLACE(t.pseudo_command_text,
                                            N'CX__Temp__' + LEFT(m.real_table_name, 108),
                                            N'CX__Temp__' + LEFT(m.pseudo_table, 108)),
                                        m.real_db_quoted,     QUOTENAME(m.pseudo_db)),
                                        m.real_schema_quoted, QUOTENAME(m.pseudo_schema)),
                                        m.real_table_quoted,  QUOTENAME(m.pseudo_table)),
            t.pseudo_ci_drop       = CASE WHEN t.ci_drop_command IS NOT NULL
                                     THEN REPLACE(REPLACE(REPLACE(
                                            REPLACE(t.ci_drop_command,
                                                N'CX__Temp__' + LEFT(m.real_table_name, 108),
                                                N'CX__Temp__' + LEFT(m.pseudo_table, 108)),
                                            m.real_db_quoted,     QUOTENAME(m.pseudo_db)),
                                            m.real_schema_quoted, QUOTENAME(m.pseudo_schema)),
                                            m.real_table_quoted,  QUOTENAME(m.pseudo_table))
                                     ELSE NULL END,
            t.pseudo_verify_cmd    = CASE WHEN t.verify_command IS NOT NULL
                                      THEN REPLACE(REPLACE(REPLACE(REPLACE(t.verify_command,
                                             N'DB_ID(' + QUOTENAME(t.database_name, N'''') + N')',
                                             N'DB_ID(' + QUOTENAME(m.pseudo_db, N'''') + N')'),
                                            m.real_db_quoted,     QUOTENAME(m.pseudo_db)),
                                            m.real_schema_quoted, QUOTENAME(m.pseudo_schema)),
                                            m.real_table_quoted,  QUOTENAME(m.pseudo_table))
                                     ELSE NULL END
        FROM #Targets t
        JOIN #ObfuMap m ON m.target_id = t.target_id;

        UPDATE target
        SET pseudo_command_text = N'-- Obfuscated command omitted because identifier metadata could not be verified.',
            pseudo_ci_drop = CASE WHEN ci_drop_command IS NULL THEN NULL
                                  ELSE N'-- Obfuscated command omitted because identifier metadata could not be verified.' END,
            pseudo_verify_cmd = CASE WHEN verify_command IS NULL THEN NULL
                                     ELSE N'-- Obfuscated command omitted because identifier metadata could not be verified.' END
        FROM #Targets AS target
        JOIN #ObfuMap AS mapping ON mapping.target_id = target.target_id
        WHERE EXISTS
        (
            SELECT 1
            FROM (VALUES
                (target.pseudo_command_text),
                (target.pseudo_ci_drop),
                (target.pseudo_verify_cmd)
            ) AS commands(command_text)
            WHERE commands.command_text IS NOT NULL
              AND
              (
                    CHARINDEX(mapping.real_db_quoted, commands.command_text) > 0
                  OR CHARINDEX(N'DB_ID(' + QUOTENAME(target.database_name, N'''') + N')', commands.command_text) > 0
                 OR CHARINDEX(mapping.real_schema_quoted, commands.command_text) > 0
                 OR CHARINDEX(mapping.real_table_quoted, commands.command_text) > 0
                 OR CHARINDEX(N'CX__Temp__' + LEFT(mapping.real_table_name, 108), commands.command_text) > 0
                 OR EXISTS
                    (
                        SELECT 1
                        FROM #ObfuKeyMap AS key_mapping
                        WHERE key_mapping.target_id = target.target_id
                          AND CHARINDEX(QUOTENAME(key_mapping.real_column_name), commands.command_text) > 0
                    )
              )
        )
        OR
        (
            target.action_chosen = 'CI_SWAP_ONLINE'
            AND
            (
                target.pseudo_temp_key_cols IS NULL
                OR CHARINDEX(N'(' + target.temp_key_cols + N')', target.pseudo_command_text) > 0
            )
        );

        DROP TABLE #ObfuMap;

        /* 8c: Emit obfuscation notice */
        DECLARE @obfu_target_count integer = (SELECT COUNT_BIG(*) FROM #Targets);
        SET @Msg = N'Obfuscation applied to ' + CONVERT(nvarchar(10), @obfu_target_count)
                 + N' targets. RunID=' + CONVERT(nvarchar(36), @RunID)
                 + N' (provide with @RevealKey to decrypt).';
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

        IF ISNULL(@LogToTable, N'N') <> N'Y'
            RAISERROR(N'NOTE: @ObfuscateKey used with @LogToTable<>Y - encrypted mapping not stored. Set @LogToTable=Y to enable reveal.', 10, 1) WITH NOWAIT;
        ELSE IF @commandlog_exists = 0
            RAISERROR(N'WARNING: @ObfuscateKey used but dbo.CommandLog table not found. Encrypted mapping will not be stored; reveal mode unavailable for this run.', 10, 1) WITH NOWAIT;

        RAISERROR(N'', 10, 1) WITH NOWAIT;
    END

/*#endregion 18-OBFUSCATION */

/*#region 19-OUTPUT /* Result set SELECT */ */
    /* #239: Report discovery findings after pseudonyms have been assigned. */
    IF EXISTS (SELECT 1 FROM #Targets WHERE disabled_nci_count > 0)
    BEGIN
        DECLARE @disabled_discovery_db sysname, @disabled_discovery_schema sysname,
                @disabled_discovery_table sysname, @disabled_discovery_count integer;
        DECLARE disabled_discovery_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_schema_name ELSE schema_name END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_table_name ELSE table_name END,
                   disabled_nci_count
            FROM #Targets
            WHERE disabled_nci_count > 0
            ORDER BY sort_order;

        OPEN disabled_discovery_cursor;
        FETCH NEXT FROM disabled_discovery_cursor INTO @disabled_discovery_db,
            @disabled_discovery_schema, @disabled_discovery_table, @disabled_discovery_count;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @Msg = N'WARNING: DISABLED_INDEX_PRESENT ' + QUOTENAME(@disabled_discovery_db)
                + N'.' + QUOTENAME(@disabled_discovery_schema) + N'.' + QUOTENAME(@disabled_discovery_table)
                + N' has ' + CONVERT(nvarchar(10), @disabled_discovery_count)
                + N' disabled nonclustered index(es). A rebuild can re-enable them.';
            RAISERROR(N'%s', 10, 1, @Msg) WITH NOWAIT;

            IF @commandlog_exists = 1
            BEGIN
                INSERT INTO dbo.CommandLog
                    (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType,
                     StartTime, EndTime, ErrorMessage, ExtendedInfo)
                VALUES (@disabled_discovery_db, @disabled_discovery_schema, @disabled_discovery_table,
                        N'U', N'Disabled nonclustered indexes found during discovery',
                        N'HEAP_DISABLED_INDEX_DISCOVERY', SYSDATETIME(), SYSDATETIME(),
                        N'WARNING: DISABLED_INDEX_PRESENT',
                        (SELECT @RunID AS RunID, @disabled_discovery_count AS DisabledIndexes
                         FOR XML RAW(N'ExtendedInfo'), ELEMENTS));
            END;

            FETCH NEXT FROM disabled_discovery_cursor INTO @disabled_discovery_db,
                @disabled_discovery_schema, @disabled_discovery_table, @disabled_discovery_count;
        END;
        CLOSE disabled_discovery_cursor;
        DEALLOCATE disabled_discovery_cursor;
    END;

    /*-------------------------------------------------------------------------- */
    /* Output: target list + commands (single result set for INSERT...EXECUTE compatibility) */
    /* Workers in parallel mode have an empty #Targets (they skipped discovery), */
    /* so suppress both the result set and @OutputTable persistence to avoid an */
    /* empty grid in SSMS and a useless @OutputTable INSERT. */
    /*-------------------------------------------------------------------------- */
    IF @parallel_worker = 0
    BEGIN
    SELECT
        @Version AS version,
        target_id,
        sort_order,
        CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END AS database_name,
        CASE WHEN @obfuscate = 1 THEN pseudo_schema_name   ELSE schema_name   END AS schema_name,
        CASE WHEN @obfuscate = 1 THEN pseudo_table_name    ELSE table_name    END AS table_name,
        page_count,
        record_count,
        forwarded_record_count,
        forwarded_pct,
        forwarded_fetch_count,
        avg_page_space_pct,
        avg_frag_pct,
        ghost_record_count,
        total_cpu_ms,
        ranking_basis,
        nci_count,
        CASE WHEN @obfuscate = 1 THEN pseudo_key_index     ELSE key_source_index END AS key_source_index,
        action_chosen,
        est_pages_per_sec,
        est_seconds,
        est_duration,
        qs_snapshot_time_utc,
        qs_total_logical_reads,
        qs_total_physical_reads,
        qs_total_duration_ms,
        qs_total_executions,
        qs_plan_count,
        qs_query_count,
        usage_hint,
        ranking_score,
        @RankingAlgoVersion AS ranking_algo_version,
        CASE heap_compression WHEN 1 THEN 'ROW' WHEN 2 THEN 'PAGE' ELSE 'NONE' END AS heap_compression,
        replication_hint,
        CASE lock_escalation WHEN 0 THEN 'TABLE' WHEN 1 THEN 'DISABLE' WHEN 2 THEN 'AUTO' ELSE 'UNKNOWN' END AS lock_escalation,
        partition_count,
        CONVERT(integer, has_schema_bound_views) AS has_schema_bound_views,
        CONVERT(integer, has_indexed_views) AS has_indexed_views,
        CONVERT(integer, has_fk_references) AS has_fk_references,
        fk_ref_count,
        CASE WHEN @obfuscate = 1 THEN pseudo_filegroup_name ELSE data_space_name END AS filegroup_name,
        CASE WHEN @obfuscate = 1 THEN pseudo_command_text   ELSE command_text   END AS command_text,
        CASE WHEN @obfuscate = 1 THEN pseudo_ci_drop        ELSE ci_drop_command END AS ci_drop_command,
        CASE WHEN @obfuscate = 1 THEN pseudo_verify_cmd     ELSE verify_command  END AS verify_command,
        prev_forwarded_pct,
        rebuilds_in_90d,
        size_mb,
        est_space_savings_mb,
        est_ci_swap_overhead_mb,
        est_log_mb,
        days_since_last_rebuild,
        warning_severity,   /* #185: NONE | INFORMATIONAL | CAUTIONARY | SEVERE */
        @SqlServerStartTime AS sqlserver_start_time,
        CONVERT(decimal(10,1), @UptimeHours) AS uptime_hours,
        page_io_latch_wait_count,
        page_io_latch_wait_ms,
        is_temporal_history,
        /* #94: Machine-readable recommended action */
        CASE
            WHEN action_chosen = 'CI_SWAP_ONLINE' THEN 'CI_SWAP'
            WHEN action_chosen LIKE 'HEAP_REBUILD%' THEN 'REBUILD'
            ELSE 'MONITOR'
        END AS recommended_action
    FROM #Targets
    ORDER BY sort_order;

    /* #16: @OutputTable - persist results to a user-specified table */
    IF @OutputTable IS NOT NULL
    BEGIN
        DECLARE @output_sql nvarchar(max);
        DECLARE @output_table_exists bit = 0;
        -- #131/#132: Construct safe (injection-proof) table name using PARSENAME+QUOTENAME.
        DECLARE @ot_schema sysname = ISNULL(PARSENAME(@OutputTable, 2), N'dbo');
        DECLARE @ot_table  sysname = PARSENAME(@OutputTable, 1);
        DECLARE @safe_OutputTable nvarchar(512) = QUOTENAME(@ot_schema) + N'.' + QUOTENAME(@ot_table);

        /* Check if table exists */
        SET @output_sql = N'IF OBJECT_ID(' + QUOTENAME(@safe_OutputTable, N'''') + N') IS NOT NULL SET @exists = 1;';
        EXECUTE sp_executesql @output_sql, N'@exists bit OUTPUT', @exists = @output_table_exists OUTPUT;

        /* Create table if it doesn't exist */
        IF @output_table_exists = 0
        BEGIN
            SET @output_sql = N'CREATE TABLE ' + @safe_OutputTable + N' (
                run_id               uniqueidentifier NOT NULL,
                captured_at          datetime2(3)     NOT NULL DEFAULT SYSUTCDATETIME(),
                version              nvarchar(20)     NULL,
                target_id            integer              NOT NULL,
                sort_order           integer              NOT NULL,
                database_name        sysname          NOT NULL,
                schema_name          sysname          NOT NULL,
                table_name           sysname          NOT NULL,
                page_count           bigint           NOT NULL,
                record_count         bigint           NULL,
                forwarded_record_count bigint         NOT NULL,
                forwarded_pct        decimal(6,2)     NOT NULL,
                forwarded_fetch_count bigint          NULL,
                avg_page_space_pct   decimal(5,2)     NULL,
                avg_frag_pct         decimal(5,2)     NULL,
                ghost_record_count   bigint           NULL,
                total_cpu_ms         bigint           NULL,
                ranking_basis        varchar(20)      NOT NULL,
                nci_count            integer              NOT NULL,
                key_source_index     sysname          NULL,
                action_chosen        varchar(32)      NOT NULL,
                est_pages_per_sec    float            NULL,
                est_seconds          integer              NULL,
                est_duration         nvarchar(20)     NULL,
                usage_hint           varchar(30)      NULL,
                ranking_score        decimal(8,4)     NULL,
                ranking_algo_version nvarchar(10)     NULL,
                heap_compression     varchar(4)       NULL,
                replication_hint     varchar(20)      NULL,
                lock_escalation      varchar(10)      NULL,
                partition_count      integer              NULL,
                has_fk_references    integer              NULL,
                fk_ref_count         integer              NULL,
                filegroup_name       sysname          NULL,
                command_text         nvarchar(max)    NULL,
                size_mb              decimal(18,2)    NULL,
                est_log_mb           decimal(18,2)    NULL,
                days_since_last_rebuild integer           NULL,
                page_io_latch_wait_count bigint       NULL,
                page_io_latch_wait_ms bigint          NULL,
                is_temporal_history   bit             NULL,
                recommended_action    varchar(50)     NULL
            );';
            BEGIN TRY
                EXECUTE sp_executesql @output_sql;
                SET @Msg = N'Created output table ' + @OutputTable + N'.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END TRY
            BEGIN CATCH
                SET @Msg = N'WARNING: Could not create output table ' + @OutputTable + N': ' + LEFT(ERROR_MESSAGE(), 500);
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END CATCH
        END
        ELSE
        BEGIN
            /*
            #134: Schema drift detection for existing @OutputTable.
            When the table already exists from a prior version, new columns may be missing.
            Auto-ADD missing columns with NULL defaults to prevent INSERT failures.
            */
            DECLARE @drift_sql nvarchar(max);
            DECLARE @drift_cols nvarchar(max) = N'';
            DECLARE @drift_count integer = 0;

            /* Check each expected column; ALTER TABLE ADD if missing */
            DECLARE @expected_cols TABLE (col_name sysname NOT NULL, col_def nvarchar(100) NOT NULL);
            INSERT INTO @expected_cols (col_name, col_def) VALUES
                (N'run_id', N'uniqueidentifier NULL'),
                (N'captured_at', N'datetime2(3) NULL'),
                (N'version', N'nvarchar(20) NULL'),
                (N'target_id', N'integer NULL'),
                (N'sort_order', N'integer NULL'),
                (N'database_name', N'sysname NULL'),
                (N'schema_name', N'sysname NULL'),
                (N'table_name', N'sysname NULL'),
                (N'page_count', N'bigint NULL'),
                (N'record_count', N'bigint NULL'),
                (N'forwarded_record_count', N'bigint NULL'),
                (N'forwarded_pct', N'decimal(6,2) NULL'),
                (N'forwarded_fetch_count', N'bigint NULL'),
                (N'avg_page_space_pct', N'decimal(5,2) NULL'),
                (N'avg_frag_pct', N'decimal(5,2) NULL'),
                (N'ghost_record_count', N'bigint NULL'),
                (N'total_cpu_ms', N'bigint NULL'),
                (N'ranking_basis', N'varchar(20) NULL'),
                (N'nci_count', N'integer NULL'),
                (N'key_source_index', N'sysname NULL'),
                (N'action_chosen', N'varchar(32) NULL'),
                (N'est_pages_per_sec', N'float NULL'),
                (N'est_seconds', N'integer NULL'),
                (N'est_duration', N'nvarchar(20) NULL'),
                (N'usage_hint', N'varchar(30) NULL'),
                (N'ranking_score', N'decimal(8,4) NULL'),
                (N'ranking_algo_version', N'nvarchar(10) NULL'),
                (N'heap_compression', N'varchar(4) NULL'),
                (N'replication_hint', N'varchar(20) NULL'),
                (N'lock_escalation', N'varchar(10) NULL'),
                (N'partition_count', N'integer NULL'),
                (N'has_fk_references', N'integer NULL'),
                (N'fk_ref_count', N'integer NULL'),
                (N'filegroup_name', N'sysname NULL'),
                (N'command_text', N'nvarchar(max) NULL'),
                (N'size_mb', N'decimal(18,2) NULL'),
                (N'est_log_mb', N'decimal(18,2) NULL'),
                (N'days_since_last_rebuild', N'integer NULL'),
                (N'page_io_latch_wait_count', N'bigint NULL'),
                (N'page_io_latch_wait_ms', N'bigint NULL'),
                (N'is_temporal_history', N'bit NULL'),
                (N'recommended_action', N'varchar(50) NULL');

            DECLARE @ec_name sysname, @ec_def nvarchar(100);
            DECLARE drift_cursor CURSOR LOCAL FAST_FORWARD FOR
                SELECT ec.col_name, ec.col_def
                FROM @expected_cols ec
                WHERE NOT EXISTS (
                    SELECT 1
                    FROM sys.columns c
                    JOIN sys.objects o ON o.object_id = c.object_id
                    JOIN sys.schemas s ON s.schema_id = o.schema_id
                    WHERE s.name = @ot_schema
                      AND o.name = @ot_table
                      AND c.name = ec.col_name COLLATE DATABASE_DEFAULT
                );
            OPEN drift_cursor;
            FETCH NEXT FROM drift_cursor INTO @ec_name, @ec_def;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                BEGIN TRY
                    SET @drift_sql = N'ALTER TABLE ' + @safe_OutputTable
                                   + N' ADD ' + QUOTENAME(@ec_name) + N' ' + @ec_def + N';';
                    EXECUTE sp_executesql @drift_sql;
                    SET @drift_count += 1;
                    SET @drift_cols += CASE WHEN @drift_cols = N'' THEN N'' ELSE N', ' END + @ec_name;
                END TRY
                BEGIN CATCH
                    /* Silently skip columns that can't be added (type conflict, etc.) */
                END CATCH
                FETCH NEXT FROM drift_cursor INTO @ec_name, @ec_def;
            END
            CLOSE drift_cursor;
            DEALLOCATE drift_cursor;

            IF @drift_count > 0
            BEGIN
                SET @Msg = N'NOTE: Added ' + CONVERT(nvarchar(10), @drift_count)
                         + N' missing column(s) to ' + @OutputTable + N': ' + @drift_cols;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END

        /* Insert results into output table */
        BEGIN TRY
            SET @output_sql = N'INSERT INTO ' + @safe_OutputTable + N' (
                run_id, version, target_id, sort_order,
                database_name, schema_name, table_name,
                page_count, record_count, forwarded_record_count, forwarded_pct,
                forwarded_fetch_count, avg_page_space_pct, avg_frag_pct,
                ghost_record_count, total_cpu_ms, ranking_basis, nci_count,
                key_source_index, action_chosen, est_pages_per_sec, est_seconds, est_duration,
                usage_hint, ranking_score, ranking_algo_version, heap_compression,
                replication_hint, lock_escalation, partition_count,
                has_fk_references, fk_ref_count, filegroup_name,
                command_text, size_mb, est_log_mb, days_since_last_rebuild,
                page_io_latch_wait_count, page_io_latch_wait_ms,
                is_temporal_history,
                recommended_action
            )
            SELECT
                @RunID, @Version, target_id, sort_order,
                CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END,
                CASE WHEN @obfuscate = 1 THEN pseudo_schema_name   ELSE schema_name   END,
                CASE WHEN @obfuscate = 1 THEN pseudo_table_name    ELSE table_name    END,
                page_count, record_count, forwarded_record_count, forwarded_pct,
                forwarded_fetch_count, avg_page_space_pct, avg_frag_pct,
                ghost_record_count, total_cpu_ms, ranking_basis, nci_count,
                CASE WHEN @obfuscate = 1 THEN pseudo_key_index ELSE key_source_index END,
                action_chosen, est_pages_per_sec, est_seconds, est_duration,
                usage_hint, ranking_score, @RankingAlgoVersion,
                CASE heap_compression WHEN 1 THEN ''ROW'' WHEN 2 THEN ''PAGE'' ELSE ''NONE'' END,
                replication_hint,
                CASE lock_escalation WHEN 0 THEN ''TABLE'' WHEN 1 THEN ''DISABLE'' WHEN 2 THEN ''AUTO'' ELSE ''UNKNOWN'' END,
                partition_count,
                CONVERT(integer, has_fk_references), fk_ref_count,
                CASE WHEN @obfuscate = 1 THEN pseudo_filegroup_name ELSE data_space_name END,
                CASE WHEN @obfuscate = 1 THEN pseudo_command_text ELSE command_text END,
                size_mb, est_log_mb, days_since_last_rebuild,
                page_io_latch_wait_count, page_io_latch_wait_ms,
                is_temporal_history,
                CASE
                    WHEN action_chosen = ''CI_SWAP_ONLINE'' THEN ''CI_SWAP''
                    WHEN action_chosen LIKE ''HEAP_REBUILD%%'' THEN ''REBUILD''
                    ELSE ''MONITOR''
                END
            FROM #Targets
            ORDER BY sort_order;';
            EXECUTE sp_executesql @output_sql,
                N'@RunID uniqueidentifier, @Version nvarchar(20), @RankingAlgoVersion nvarchar(10), @obfuscate bit',
                @RunID = @RunID, @Version = @Version, @RankingAlgoVersion = @RankingAlgoVersion, @obfuscate = @obfuscate;

            DECLARE @output_row_count integer = ROWCOUNT_BIG();
            SET @Msg = N'Inserted ' + CONVERT(nvarchar(10), @output_row_count) + N' row(s) into ' + @OutputTable
                     + N'. RunID=' + CONVERT(nvarchar(36), @RunID);
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END TRY
        BEGIN CATCH
            SET @Msg = N'WARNING: Could not insert into output table ' + @OutputTable + N': ' + LEFT(ERROR_MESSAGE(), 500);
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END CATCH
    END

    /* #23: @GenerateScript - output executable T-SQL script per target */
    IF @GenerateScript = 1 AND EXISTS (SELECT 1 FROM #Targets)
    BEGIN
        RAISERROR(N'', 10, 1) WITH NOWAIT;
        RAISERROR(N'-- Generated rebuild script (paste into SSMS to execute):', 10, 1) WITH NOWAIT;
        RAISERROR(N'-- ================================================================', 10, 1) WITH NOWAIT;

        DECLARE @script_target_id integer;
        DECLARE @script_db sysname;
        DECLARE @script_schema sysname;
        DECLARE @script_table sysname;
        DECLARE @script_action varchar(32);
        DECLARE @script_cmd nvarchar(max);
        DECLARE @script_ci_drop nvarchar(max);
        DECLARE @script_verify nvarchar(max);
        DECLARE @script_est nvarchar(20);
        DECLARE @script_size decimal(18,2);
        DECLARE @script_sort integer;
        DECLARE @script_line nvarchar(4000);
        /* #119/#146: Temporal history fields for SYSTEM_VERSIONING wrappers */
        DECLARE @script_is_temporal bit;
        DECLARE @script_parent_schema sysname;
        DECLARE @script_parent_table sysname;
        DECLARE @script_versioning_off nvarchar(max);
        DECLARE @script_versioning_on nvarchar(max);

        DECLARE script_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT sort_order, target_id,
                   CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_schema_name   ELSE schema_name   END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_table_name    ELSE table_name    END,
                   action_chosen,
                   CASE WHEN @obfuscate = 1 THEN pseudo_command_text  ELSE command_text  END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_ci_drop       ELSE ci_drop_command END,
                   CASE WHEN @obfuscate = 1 THEN pseudo_verify_cmd    ELSE verify_command  END,
                   est_duration, size_mb,
                   ISNULL(is_temporal_history, 0),
                   CASE WHEN @obfuscate = 1 AND temporal_parent_schema IS NOT NULL
                        THEN N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                             (N'SHA2_256', @passphrase + temporal_parent_schema), 2), 8)
                        ELSE temporal_parent_schema END,
                   CASE WHEN @obfuscate = 1 AND temporal_parent_table IS NOT NULL
                        THEN N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                             (N'SHA2_256', @passphrase + temporal_parent_table), 2), 8)
                        ELSE temporal_parent_table END
            FROM #Targets
            ORDER BY sort_order;
        OPEN script_cursor;
        FETCH NEXT FROM script_cursor INTO @script_sort, @script_target_id, @script_db, @script_schema, @script_table,
              @script_action, @script_cmd, @script_ci_drop, @script_verify, @script_est, @script_size,
              @script_is_temporal, @script_parent_schema, @script_parent_table;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @script_line = N'-- [' + CONVERT(nvarchar(10), @script_sort) + N'] '
                             + REPLACE(REPLACE(@script_db + N'.' + @script_schema + N'.' + @script_table, N'%', N'%%'), N'''', N'''''')
                             + N'  (' + @script_action
                             + CASE WHEN @script_size IS NOT NULL THEN N', ' + CONVERT(nvarchar(20), @script_size) + N' MB' ELSE N'' END
                             + CASE WHEN @script_est IS NOT NULL THEN N', est ' + @script_est ELSE N'' END
                             + N')';
            -- #122: Use %s format to safely emit commands that may contain % in object names.
            RAISERROR(N'%s', 10, 1, @script_line) WITH NOWAIT;

            /* #119/#146: Wrap temporal history targets with SYSTEM_VERSIONING OFF/ON */
            IF @script_is_temporal = 1 AND @script_parent_schema IS NOT NULL
            BEGIN
                SET @script_versioning_off = N'ALTER TABLE ' + QUOTENAME(@script_db) + N'.'
                    + QUOTENAME(@script_parent_schema) + N'.' + QUOTENAME(@script_parent_table)
                    + N' SET (SYSTEM_VERSIONING = OFF);';
                SET @script_versioning_on = N'ALTER TABLE ' + QUOTENAME(@script_db) + N'.'
                    + QUOTENAME(@script_parent_schema) + N'.' + QUOTENAME(@script_parent_table)
                    + N' SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = '
                    + QUOTENAME(@script_db) + N'.' + QUOTENAME(@script_schema) + N'.' + QUOTENAME(@script_table)
                    + N', DATA_CONSISTENCY_CHECK = OFF));';

                RAISERROR(N'-- Step 1: Disable SYSTEM_VERSIONING on parent table', 10, 1) WITH NOWAIT;
                RAISERROR(N'%s', 10, 1, @script_versioning_off) WITH NOWAIT;
                RAISERROR(N'GO', 10, 1) WITH NOWAIT;
                RAISERROR(N'-- Step 2: Rebuild history table', 10, 1) WITH NOWAIT;
            END

            RAISERROR(N'%s', 10, 1, @script_cmd) WITH NOWAIT;

            IF @script_ci_drop IS NOT NULL
                RAISERROR(N'%s', 10, 1, @script_ci_drop) WITH NOWAIT;

            IF @script_is_temporal = 1 AND @script_parent_schema IS NOT NULL
            BEGIN
                RAISERROR(N'GO', 10, 1) WITH NOWAIT;
                RAISERROR(N'-- Step 3: Re-enable SYSTEM_VERSIONING', 10, 1) WITH NOWAIT;
                RAISERROR(N'%s', 10, 1, @script_versioning_on) WITH NOWAIT;
            END

            IF @script_verify IS NOT NULL
            BEGIN
                SET @script_line = N'-- Verify: ' + @script_verify;
                RAISERROR(N'%s', 10, 1, @script_line) WITH NOWAIT;
            END

            RAISERROR(N'GO', 10, 1) WITH NOWAIT;

            FETCH NEXT FROM script_cursor INTO @script_sort, @script_target_id, @script_db, @script_schema, @script_table,
                  @script_action, @script_cmd, @script_ci_drop, @script_verify, @script_est, @script_size,
                  @script_is_temporal, @script_parent_schema, @script_parent_table;
        END
        CLOSE script_cursor;
        DEALLOCATE script_cursor;

        RAISERROR(N'-- ================================================================', 10, 1) WITH NOWAIT;
        RAISERROR(N'-- End of generated script.', 10, 1) WITH NOWAIT;
    END
    END /* IF @parallel_worker = 0 (skip output result set + @OutputTable for workers) */

/*#endregion 19-OUTPUT */

/*#region 20-SCAN-SUMMARY /* HEAP_SCAN_SUMMARY CommandLog entry */ */
    /*-------------------------------------------------------------------------- */
    /* Plan-only scan logging: persist discovery results to CommandLog */
    /*-------------------------------------------------------------------------- */
    IF @PlanOnly = 1 AND @LogToTable = 'Y' AND @commandlog_exists = 1 AND @resume_loaded = 0
    BEGIN
        /* Detect unconsumed (superseded) plan-only scans for overlapping databases */
        BEGIN
            DECLARE @superseded_cnt integer = 0;
            DECLARE @superseded_info nvarchar(max) = N'';

            SELECT @superseded_cnt = COUNT_BIG(*),
                   @superseded_info = STRING_AGG(
                       N'  RunID ' + CONVERT(nvarchar(36), sub.RunID)
                       + N' (' + CONVERT(nvarchar(10), sub.ScanTime, 120)
                       + N', ' + CONVERT(nvarchar(10), sub.TargetCount) + N' targets)',
                       NCHAR(13) + NCHAR(10))
            FROM (
                SELECT
                    cl.ExtendedInfo.value(N'(/ScanSummary/RunID)[1]', N'uniqueidentifier') AS RunID,
                    cl.StartTime AS ScanTime,
                    cl.ExtendedInfo.value(N'(/ScanSummary/TargetCount)[1]', N'int') AS TargetCount
                FROM dbo.CommandLog cl
                WHERE cl.CommandType = N'HEAP_SCAN_SUMMARY'
                  AND cl.StartTime >= DATEADD(DAY, -30, SYSDATETIME())
                  AND cl.ExtendedInfo.value(N'(/ScanSummary/TargetCount)[1]', N'int') > 0
            ) sub
            /* Not consumed by a resume execution */
            WHERE NOT EXISTS (
                SELECT 1 FROM dbo.CommandLog cl2
                WHERE cl2.CommandType = N'HEAP_REBUILD_START'
                  AND cl2.ExtendedInfo.value(N'(/Parameters/ResumedFromRunID)[1]', N'uniqueidentifier') = sub.RunID
            );

            IF @superseded_cnt > 0
            BEGIN
                SET @Msg = N'INFO: Found ' + CONVERT(nvarchar(10), @superseded_cnt)
                         + N' previous plan-only scan(s) from the last 30 days that were never executed:';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                /* Print details (truncate if too long for RAISERROR) */
                IF LEN(@superseded_info) > 3900
                    SET @superseded_info = LEFT(@superseded_info, 3900) + N'...';
                RAISERROR(@superseded_info, 10, 1) WITH NOWAIT;
                RAISERROR(N'  These are now superseded by the current scan.', 10, 1) WITH NOWAIT;
            END
        END

        INSERT INTO dbo.CommandLog
            (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType,
             StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
        VALUES
        (
            CASE WHEN @obfuscate = 1 THEN @obfuscated_database_name ELSE ISNULL(@Databases, DB_NAME()) END,
            N'dbo',
            N'sp_HeapDoctor',
            N'P',
            CASE WHEN @obfuscate = 1 THEN @logged_invocation_command ELSE @invocation_command END,
            N'HEAP_SCAN_SUMMARY',
            @start_time,
            SYSDATETIME(),
            0,
            NULL,
            (
                SELECT
                    @Version AS Version,
                    @RankingAlgoVersion AS RankingAlgoVersion,
                    @RunID AS RunID,
                    @TargetCount AS TargetCount,
                    @DatabaseCount AS DatabasesScanned,
                    (SELECT SUM(page_count) FROM #Targets) AS TotalPageCount,
                    CONVERT(decimal(18,2), (SELECT SUM(page_count) FROM #Targets)) / 128.0 AS TotalSizeMB,
                    @CpuSourceUpper AS CpuSource,
                    DATEDIFF(SECOND, @start_time, SYSDATETIME()) AS ElapsedSeconds,
                    CONVERT(nvarchar(30), @SqlServerStartTime, 126) AS SqlServerStartTime,
                    CONVERT(decimal(10,1), @UptimeHours) AS UptimeHours,
                    (SELECT COUNT_BIG(DISTINCT database_name) FROM #Targets) AS DatabasesWithTargets,
                    (SELECT SUM(ISNULL(total_cpu_ms, 0)) FROM #Targets) AS TotalCpuMs,
                    (SELECT SUM(ISNULL(forwarded_record_count, 0)) FROM #Targets) AS TotalForwardedRecordCount,
                    (SELECT SUM(ISNULL(forwarded_fetch_count, 0)) FROM #Targets) AS TotalForwardedFetchCount,
                    CASE WHEN @obfuscate = 1 THEN @effective_seed ELSE NULL END AS ObfuscateSeed,
                    CASE WHEN @obfuscate = 1 THEN CONVERT(nvarchar(max), @obfu_mapping_encrypted, 2) ELSE NULL END AS ObfuscatedMappingHex,
                    (
                        SELECT
                            CASE WHEN @obfuscate = 1
                                 THEN N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                      (N'SHA2_256', @passphrase + DatabaseName), 2), 8)
                                 ELSE DatabaseName END AS [Name],
                            HeapsQualified,
                            ScanSeconds
                        FROM @DbScanStats
                        ORDER BY DatabaseName
                        FOR XML RAW(N'Database'), TYPE
                    ) AS Databases,
                    (
                        SELECT
                            CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END AS DatabaseName,
                            CASE WHEN @obfuscate = 1 THEN pseudo_schema_name   ELSE schema_name   END AS SchemaName,
                            CASE WHEN @obfuscate = 1 THEN pseudo_table_name    ELSE table_name    END AS TableName,
                            page_count AS PageCount,
                            size_mb AS SizeMB,
                            record_count AS RecordCount,
                            forwarded_record_count AS ForwardedRecordCount,
                            forwarded_pct AS ForwardedPct,
                            forwarded_fetch_count AS ForwardedFetchCount,
                            avg_page_space_pct AS AvgPageSpacePct,
                            avg_frag_pct AS AvgFragPct,
                            ghost_record_count AS GhostRecordCount,
                            total_cpu_ms AS TotalCpuMs,
                            ranking_score AS RankingScore,
                            ranking_basis AS RankingBasis,
                            action_chosen AS ActionChosen,
                            CASE WHEN @obfuscate = 1 THEN pseudo_command_text ELSE command_text END AS CommandText,
                            CASE WHEN @obfuscate = 1 THEN pseudo_ci_drop      ELSE ci_drop_command END AS CiDropCommand,
                            CASE WHEN @obfuscate = 1 THEN pseudo_verify_cmd   ELSE verify_command END AS VerifyCommand,
                            CASE WHEN @obfuscate = 1 THEN pseudo_key_index    ELSE key_source_index END AS KeySourceIndex,
                            CONVERT(integer, has_lob_columns) AS HasLobColumns,
                            usage_hint AS UsageHint,
                            nci_count AS NciCount,
                            heap_compression AS HeapCompression,
                            replication_hint AS ReplicationHint,
                            lock_escalation AS LockEscalation,
                            partition_count AS PartitionCount,
                            CONVERT(integer, has_schema_bound_views) AS HasSchemaBoundViews,
                            CONVERT(integer, has_indexed_views) AS HasIndexedViews,
                            CASE WHEN @obfuscate = 1 THEN pseudo_filegroup_name ELSE data_space_name END AS DataSpaceName,
                            CONVERT(integer, has_fk_references) AS HasFkReferences,
                            fk_ref_count AS FkRefCount,
                            page_io_latch_wait_count AS PageIoLatchWaitCount,
                            page_io_latch_wait_ms AS PageIoLatchWaitMs,
                            CONVERT(integer, is_temporal_history) AS IsTemporalHistory,
                            CASE WHEN @obfuscate = 1 AND temporal_parent_schema IS NOT NULL
                                 THEN N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                      (N'SHA2_256', @passphrase + temporal_parent_schema), 2), 8)
                                 ELSE temporal_parent_schema END AS TemporalParentSchema,
                            CASE WHEN @obfuscate = 1 AND temporal_parent_table IS NOT NULL
                                 THEN N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                      (N'SHA2_256', @passphrase + temporal_parent_table), 2), 8)
                                 ELSE temporal_parent_table END AS TemporalParentTable,
                            sort_order AS SortOrder,
                            est_pages_per_sec AS EstPagesPerSec,
                            est_seconds AS EstSeconds,
                            est_duration AS EstDuration,
                            est_log_mb AS EstLogMB,
                            est_space_savings_mb AS EstSpaceSavingsMB,
                            est_ci_swap_overhead_mb AS EstCiSwapOverheadMb,
                            days_since_last_rebuild AS DaysSinceLastRebuild,
                            prev_forwarded_pct AS PrevForwardedPct,
                            rebuilds_in_90d AS RebuildsIn90d,
                            CONVERT(nvarchar(30), qs_snapshot_time_utc, 126) AS QsSnapshotTimeUtc,
                            qs_total_logical_reads AS QsTotalLogicalReads,
                            qs_total_physical_reads AS QsTotalPhysicalReads,
                            qs_total_duration_ms AS QsTotalDurationMs,
                            qs_total_executions AS QsTotalExecutions,
                            qs_plan_count AS QsPlanCount,
                            qs_query_count AS QsQueryCount,
                            qs_query_hashes AS QsQueryHashes,
                            has_forced_plans AS HasForcedPlans,
                            CASE
                                WHEN action_chosen = 'CI_SWAP_ONLINE' THEN 'CI_SWAP'
                                WHEN action_chosen LIKE 'HEAP_REBUILD%' THEN 'REBUILD'
                                ELSE 'MONITOR'
                            END AS RecommendedAction
                        FROM #Targets
                        ORDER BY sort_order
                        FOR XML RAW(N'Target'), TYPE
                    ) AS Targets
                FOR XML RAW(N'ScanSummary'), ELEMENTS, TYPE
            )
        );

        /* #159: Emit copy-pasteable resume EXECUTE so the operator can execute without re-scanning */
        IF @TargetCount > 0
        BEGIN
            RAISERROR(N'', 10, 1) WITH NOWAIT;
            SET @Msg = N'To execute these targets without re-scanning, run:';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            SET @Msg = N'  EXECUTE dbo.sp_HeapDoctor @ResumeRunID = '''
                     + CONVERT(nvarchar(36), @RunID) + N''', @PlanOnly = 0;';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

/*#endregion 20-SCAN-SUMMARY */

    /*-------------------------------------------------------------------------- */
    /* Parallel mode (Phase A): leader populates dbo.QueueHeapRebuild from #Targets */
    /* before any worker tries to claim. Workers skip this block. */
    /*-------------------------------------------------------------------------- */
    IF @HeapsInParallel = N'Y' AND @parallel_is_leader = 1 AND @PlanOnly = 0
    BEGIN
        INSERT INTO dbo.QueueHeapRebuild
            (QueueID, DatabaseName, SchemaName, TableName, ObjectID, SortOrder, ActionChosen,
             PageCount, RecordCount, ForwardedRecordCount, ForwardedPct, EstLogMB,
             HeapCompression, ReplicationHint, LockEscalation,
             HasFkReferences, FkRefCount,
             IsTemporalHistory, TemporalParentSchema, TemporalParentTable,
             KeySourceIndex, UsageHint, QsPlanCount, WarningSeverity, HasForcedPlans,
             CommandText, CiDropCommand, VerifyCommand)
        SELECT
            @queue_id, database_name, schema_name, table_name, object_id, sort_order, action_chosen,
            page_count, record_count, forwarded_record_count, forwarded_pct, est_log_mb,
            heap_compression, replication_hint, lock_escalation,
            has_fk_references, fk_ref_count,
            is_temporal_history, temporal_parent_schema, temporal_parent_table,
            key_source_index, usage_hint, qs_plan_count, warning_severity, has_forced_plans,
            command_text, ci_drop_command, verify_command
        FROM #Targets;

        DECLARE @QueuedCountMsg nvarchar(200) = N'  Parallel mode: queued ' + CONVERT(nvarchar(10), ROWCOUNT_BIG()) + N' target(s) to dbo.QueueHeapRebuild (QueueID = ' + CONVERT(nvarchar(10), @queue_id) + N').';
        RAISERROR(@QueuedCountMsg, 10, 1) WITH NOWAIT;

    END

    /* Discovery and publication are complete.  Let waiting workers enter the consumer loop. */
    IF @disc_lock_result >= 0
        EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor_Discovery', @LockOwner = N'Session';
    END TRY
    BEGIN CATCH
        IF @disc_lock_result >= 0
            EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor_Discovery', @LockOwner = N'Session';
        IF @lock_result >= 0
            EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor', @LockOwner = N'Session';
        ;THROW;
    END CATCH;

/*#region 21-EXECUTION /* WHILE loop with rebuilds */ */
    /* Only the serial lock can still be owned in this phase. */
    BEGIN TRY
    /*-------------------------------------------------------------------------- */
    /* Execute if requested */
    /*-------------------------------------------------------------------------- */
    IF @PlanOnly = 0
    BEGIN
        RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;
        RAISERROR(N' Executing Rebuilds', 10, 1) WITH NOWAIT;
        RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;
        RAISERROR(N'', 10, 1) WITH NOWAIT;

        DECLARE
            @i              integer = 0,
            @cur_sort       integer,
            @tid            integer,
            @db             sysname,
            @schema         sysname,
            @tbl            sysname,
            @full           nvarchar(512),
            @action         varchar(32),
            @cmd            nvarchar(max),
            @ci_drop        nvarchar(max),
            @exec_cmd       nvarchar(max),
            @start          datetime2(3),
            @end            datetime2(3),
            @RunStart       datetime2(3) = SYSDATETIME(),
            @stranded_reclaimed integer = 0,   /* #201: queue rows recovered from dead workers */
            @succeeded_cnt  integer = 0,
            @failed_cnt     integer = 0,
            @skipped_cnt    integer = 0,
            @elapsed_ms     integer,
            @elapsed_fmt    nvarchar(20),
            @cur_page_count      bigint,
            @cur_fwd_count       bigint,
            @cur_fwd_pct         decimal(6,2),
            @cur_fwd_fetch_count bigint,
            @cur_page_space_pct  decimal(5,2),
            @cur_frag_pct        decimal(5,2),
            @cur_ghost_count     bigint,
            @cur_cpu_ms          bigint,
            @extended_info       xml,
            @err_number          integer,
            @err_message         nvarchar(4000),
            @verify_sql          nvarchar(max),
            @post_fwd_count      bigint,
            @post_row_count      bigint, /* #73: row count validation */
            @pre_row_count       bigint, /* #188: pre-rebuild count, same source as @post_row_count */
            @rowcount_sql        nvarchar(max), /* #188: shared row-count probe */
            @ci_drop_failed      bit,
            @ci_drop_error_number integer,
            @ci_drop_error_message nvarchar(1000),
            @versioning_reenable_failed bit,
            @target_success_log_id integer,
            @cur_index_name      sysname,
            /* QS performance snapshot (per-target, from #Targets) */
            @cur_qs_snapshot_utc    datetime2(3),
            @cur_qs_logical_reads   bigint,
            @cur_qs_physical_reads  bigint,
            @cur_qs_duration_ms     bigint,
            @cur_qs_executions      bigint,
            @cur_qs_plan_count      integer,
            @cur_qs_query_count     integer,
            @cur_qs_query_hashes    nvarchar(max),
            @cur_usage_hint         varchar(30),
            @cur_ranking_score      decimal(8,4),
            @cur_replication_hint   varchar(20),
            @cur_lock_escalation    tinyint,
            @cur_record_count       bigint,
            @cur_nci_count          integer,
            @cur_est_seconds        integer,
            @cur_days_since_rebuild integer,
            @cur_is_temporal_history bit,
            @cur_temporal_parent_schema sysname,
            @cur_temporal_parent_table  sysname,
            @cur_key_source_index sysname, /* #129: NCI disabled TOCTOU check */
            @cur_nci_disabled     bit,     /* #129: NCI disabled TOCTOU check */
            @cur_has_fk_references bit,    /* #130: FK child stats after CI swap */
            @cur_fk_ref_count     integer,         /* #130: FK ref count for stats update */
            @cur_filtered_nci_count integer,       /* #99/#186: filtered NCI count. Populated but not read since #186 removed the false staleness warning; retained for a future measured advisory. Do not delete as 'unused'. */
            @cur_warning_severity   varchar(16),   /* #185: advisory tier for this target */
            @cur_has_forced_plans   bit,           /* #185: structural churn signal */
            @versioning_sql         nvarchar(max),
            @versioning_reenable_ddl nvarchar(max), /* #218: one valid target-context re-enable statement */
            @versioning_log_id      integer,       /* #141: CommandLog breadcrumb for temporal versioning */
            @has_paused_op          bit,
            @preflight_sessions     integer,
            @preflight_bu_sessions  integer,
            @trace_msg              nvarchar(128),
            /* Live calibration for throughput (always tracked; used for estimates when @EstimateTime=1) */
            @live_pages_rebuilt   bigint = 0,
            @live_elapsed_ms     bigint = 0,
            @live_pps            float  = NULL,
            /* Per-action-type live calibration */
            @live_online_pages   bigint = 0,
            @live_online_ms      bigint = 0,
            @live_offline_pages  bigint = 0,
            @live_offline_ms     bigint = 0,
            @live_ciswap_pages   bigint = 0,
            @live_ciswap_ms      bigint = 0,
            @remaining_pages     bigint,
            @remaining_est_sec   integer,
            @rebuild_elapsed_ms  bigint,
            /* Obfuscation: pseudo values for CommandLog/ExecLog (real values stay for RAISERROR/execution) */
            @pseudo_db              sysname,
            @pseudo_schema          sysname,
            @pseudo_tbl             sysname,
            @display_full           nvarchar(512),
            @pseudo_cmd             nvarchar(max),
            @pseudo_ci_drop         nvarchar(max),
            @pseudo_cur_index_name  sysname,
            /* #33: LOB re-check at execution time */
            @cur_heap_compression   tinyint,
            @cur_has_lob            bit,
            /* #79: Log space pre-flight check */
            @cur_log_free_mb        decimal(18,2),
            @cur_est_log_mb         decimal(18,2);

        /*
        Build LOCK_TIMEOUT prefix/suffix to prepend/append to each command.
        Ensures the timeout applies within the same sp_executesql scope as the
        rebuild, and restores the original session value afterward.
        */
        DECLARE @LockPrefix nvarchar(200) = N'';
        DECLARE @LockSuffix nvarchar(200) = N'';

        IF @LockTimeoutMs IS NOT NULL
        BEGIN
            SET @LockPrefix = N'SET LOCK_TIMEOUT ' + CONVERT(nvarchar(20), @LockTimeoutMs) + N'; ';
            SET @LockSuffix = N' SET LOCK_TIMEOUT ' + CONVERT(nvarchar(20), @OriginalLockTimeout) + N';';

            SET @Msg = N'Lock acquisition timeout: ' + CONVERT(nvarchar(20), @LockTimeoutMs) + N' ms (caps wait to obtain Sch-M; hold duration = full rebuild duration).';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END

        /*
        Log run START to CommandLog
        */
        IF @commandlog_exists = 1
        BEGIN
            -- CommandLog START ExtendedInfo: includes invocation params (@Database, @MinPages, @MinForwardedPct,
            -- @PlanOnly, @Execute, @CpuSource, @LogToTable, @TopN, @Tables, @MaxPages, @LookbackDays,
            -- @AllowCiSwap, @PreferCiSwap, @EstimateTime, @Maxdop, @LockTimeoutMs, @MaxRunSeconds).
            -- @BaselineRebuildMBPerMin, @UpdateStatsAfterRebuild, @Force intentionally omitted from START
            -- entry (available in per-rebuild entries and invocation_command). RunID included for correlation.
            INSERT INTO dbo.CommandLog
                (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType, StartTime, ExtendedInfo)
            VALUES
            (
                CASE WHEN @obfuscate = 1 THEN @obfuscated_database_name ELSE ISNULL(@Databases, DB_NAME()) END,
                N'dbo',
                N'sp_HeapDoctor',
                N'P',
                CASE WHEN @obfuscate = 1 THEN @logged_invocation_command ELSE @invocation_command END,
                N'HEAP_REBUILD_START',
                @start_time,
                (
                    SELECT
                        @Version AS Version,
                        @TargetCount AS TargetCount,
                        @CpuSourceUpper AS CpuSource,
                        CASE WHEN @Online = 1 THEN N'ON' ELSE N'OFF' END AS OnlineMode,
                        @LookbackDays AS LookbackDays,
                        @TopN AS TopN,
                        @MinPages AS MinPages,
                        @MaxPages AS MaxPages,
                        @MinForwardedPct AS MinForwardedPct,
                        @Maxdop AS Maxdop,
                        @LockTimeoutMs AS LockTimeoutMs,
                        @MaxRunSeconds AS MaxRunSeconds,
                        CASE WHEN @obfuscate = 1 THEN N'[obfuscated]' ELSE @Tables END AS Tables,
                        CASE WHEN @AllowCiSwap = 1 THEN N'Y' ELSE N'N' END AS AllowCiSwap,
                        CASE WHEN @PreferCiSwap = 1 THEN N'Y' ELSE N'N' END AS PreferCiSwap,
                        CASE WHEN @EstimateTime = 1 THEN N'Y' ELSE N'N' END AS EstimateTime,
                        @RunID AS RunID,
                        CONVERT(nvarchar(30), @SqlServerStartTime, 126) AS SqlServerStartTime,
                        CONVERT(decimal(10,1), @UptimeHours) AS UptimeHours,
                        CASE WHEN @resume_loaded = 1 THEN @ResumeRunID ELSE NULL END AS ResumedFromRunID,
                        CASE WHEN @obfuscate = 1 THEN @effective_seed ELSE NULL END AS ObfuscateSeed,
                        CASE WHEN @obfuscate = 1 THEN CONVERT(nvarchar(max), @obfu_mapping_encrypted, 2) ELSE NULL END AS ObfuscatedMappingHex
                    FOR XML RAW(N'Parameters'), ELEMENTS
                )
            );
        END

        /*
        Parallel mode (Phase A): table variable for atomic UPDATE OUTPUT claim
        from dbo.QueueHeapRebuild. Columns mirror what we need for the rebuild
        body; the queue carries the safety and advisory fields needed by the
        rebuild body and preserves them when a worker claims a target.
        */
        DECLARE @ClaimedTarget TABLE
        (
            DatabaseName           sysname        NOT NULL,
            SchemaName             sysname        NOT NULL,
            TableName              sysname        NOT NULL,
            ObjectID               bigint         NOT NULL,
            SortOrder              integer        NOT NULL,
            ActionChosen           varchar(32)    NOT NULL,
            PageCount              bigint         NULL,
            RecordCount            bigint         NULL,
            ForwardedRecordCount   bigint         NULL,
            ForwardedPct           decimal(6,2)   NULL,
            EstLogMB               decimal(18,2)  NULL,
            HeapCompression        tinyint        NULL,
            ReplicationHint        varchar(20)    NULL,
            LockEscalation         tinyint        NULL,
            HasFkReferences        bit            NULL,
            FkRefCount             integer        NULL,
            IsTemporalHistory      bit            NULL,
            TemporalParentSchema   sysname        NULL,
            TemporalParentTable    sysname        NULL,
            KeySourceIndex         sysname        NULL,
            UsageHint              varchar(30)    NULL,
            QsPlanCount            integer        NULL,
            WarningSeverity        varchar(16)    NULL,
            HasForcedPlans         bit            NULL,
            CommandText            nvarchar(max)  NOT NULL,
            CiDropCommand          nvarchar(max)  NULL,
            VerifyCommand          nvarchar(max)  NULL
        );

        DECLARE @claim_login_time datetime =
            (SELECT s.login_time FROM sys.dm_exec_sessions AS s WHERE s.session_id = @@SPID);

        /*
        WHILE loop - iterate by sort_order in serial mode, or claim atomically
        from dbo.QueueHeapRebuild in parallel mode. Commands use 3-part names
        (db.schema.table) so no USE statement is needed.

        Parallel mode (Phase A): each iteration atomically claims a queue row,
        DELETEs+INSERTs that row into #Targets (so the existing per-target SELECT
        and rebuild body work unchanged), then UPDATEs the queue row with
        TableEndTime after the rebuild. Workers consume from the same QueueID
        concurrently; ROWLOCK+READPAST ensures each row is claimed by exactly one.
        */
        WHILE 1 = 1
        BEGIN
            IF @HeapsInParallel = N'Y'
            BEGIN
                /* Reset claim buffer */
                DELETE FROM @ClaimedTarget;

                /* Atomic claim: UPDATE TOP (1) with ROWLOCK+READPAST so concurrent workers skip locked rows. */
                ;WITH NextUnclaimed AS
                (
                    SELECT TOP (1) qhr.*
                    FROM dbo.QueueHeapRebuild AS qhr WITH (UPDLOCK, ROWLOCK, READPAST)
                    WHERE qhr.QueueID = @queue_id
                      AND qhr.TableStartTime IS NULL
                    ORDER BY qhr.SortOrder
                )
                UPDATE NextUnclaimed
                SET TableStartTime = SYSDATETIME(),
                    SessionID      = @@SPID,
                    ClaimLoginTime = @claim_login_time
                OUTPUT inserted.DatabaseName, inserted.SchemaName, inserted.TableName,
                       inserted.ObjectID, inserted.SortOrder, inserted.ActionChosen,
                       inserted.PageCount, inserted.RecordCount, inserted.ForwardedRecordCount,
                       inserted.ForwardedPct, inserted.EstLogMB, inserted.HeapCompression,
                       inserted.ReplicationHint, inserted.LockEscalation,
                       inserted.HasFkReferences, inserted.FkRefCount,
                       inserted.IsTemporalHistory, inserted.TemporalParentSchema, inserted.TemporalParentTable,
                       inserted.KeySourceIndex, inserted.UsageHint, inserted.QsPlanCount,
                       inserted.WarningSeverity, inserted.HasForcedPlans,
                       inserted.CommandText, inserted.CiDropCommand, inserted.VerifyCommand
                INTO @ClaimedTarget;

                /*
                #201: dead-worker recovery.

                A worker killed mid-rebuild leaves TableStartTime set and
                TableEndTime NULL. READPAST skips locked rows and nothing looked
                at claimed-but-unfinished ones, so that row was never picked up
                again -- by any worker, on any later run. The run still reported
                success, because a heap that was never rebuilt simply is not
                mentioned.

                The liveness test pairs SessionID with ClaimLoginTime. session_id
                alone is not enough: SPIDs are reused, so a live unrelated session
                could make a genuinely dead claim look alive. login_time pins the
                claim to one specific session, which is exactly why the column was
                added in Phase A.

                Only reached when nothing unclaimed remains, so a live worker's
                row is never stolen while ordinary work is still available.
                */
                IF NOT EXISTS (SELECT 1 FROM @ClaimedTarget)
                BEGIN
                    ;WITH Stranded AS
                    (
                        SELECT TOP (1) qhr.*
                        FROM dbo.QueueHeapRebuild AS qhr WITH (UPDLOCK, ROWLOCK, READPAST)
                        WHERE qhr.QueueID = @queue_id
                          AND qhr.TableStartTime IS NOT NULL
                          AND qhr.TableEndTime IS NULL
                          AND NOT EXISTS (
                                  SELECT 1
                                  FROM sys.dm_exec_sessions AS des
                                  WHERE des.session_id = qhr.SessionID
                                    AND des.login_time = qhr.ClaimLoginTime
                              )
                        ORDER BY qhr.SortOrder
                    )
                    UPDATE Stranded
                    SET TableStartTime = SYSDATETIME(),
                        SessionID      = @@SPID,
                        ClaimLoginTime = @claim_login_time,
                        Status         = NULL,
                        ErrorMessage   = NULL
                    OUTPUT inserted.DatabaseName, inserted.SchemaName, inserted.TableName,
                           inserted.ObjectID, inserted.SortOrder, inserted.ActionChosen,
                           inserted.PageCount, inserted.RecordCount, inserted.ForwardedRecordCount,
                           inserted.ForwardedPct, inserted.EstLogMB, inserted.HeapCompression,
                           inserted.ReplicationHint, inserted.LockEscalation,
                           inserted.HasFkReferences, inserted.FkRefCount,
                           inserted.IsTemporalHistory, inserted.TemporalParentSchema, inserted.TemporalParentTable,
                           inserted.KeySourceIndex, inserted.UsageHint, inserted.QsPlanCount,
                           inserted.WarningSeverity, inserted.HasForcedPlans,
                           inserted.CommandText, inserted.CiDropCommand, inserted.VerifyCommand
                    INTO @ClaimedTarget;

                    IF EXISTS (SELECT 1 FROM @ClaimedTarget)
                    BEGIN
                        SET @stranded_reclaimed += 1;
                        SELECT TOP (1) @Msg = N'  RECLAIMED a queue row abandoned by a dead worker: '
                                            + CASE WHEN @obfuscate = 1 THEN N'[obfuscated target]'
                                                   ELSE QUOTENAME(DatabaseName) + N'.' + QUOTENAME(SchemaName) + N'.' + QUOTENAME(TableName) END
                                            + N'. Its claiming session no longer exists.'
                        FROM @ClaimedTarget;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END
                END

                IF NOT EXISTS (SELECT 1 FROM @ClaimedTarget)
                   AND EXISTS
                       (SELECT 1 FROM dbo.QueueHeapRebuild AS qhr
                        WHERE qhr.QueueID = @queue_id AND qhr.TableStartTime IS NULL)
                BEGIN
                    WAITFOR DELAY '00:00:00.100';
                    CONTINUE;
                END

                IF NOT EXISTS (SELECT 1 FROM @ClaimedTarget) BREAK;

                /* Replace #Targets contents with this single claimed row so the
                   existing SELECT below picks it up. IDENTITY auto-assigns target_id. */
                DELETE FROM #Targets;
                INSERT INTO #Targets
                    (database_name, object_id, schema_name, table_name,
                     page_count, record_count, forwarded_record_count, forwarded_pct,
                     action_chosen, command_text, ci_drop_command, verify_command,
                     est_log_mb, heap_compression, replication_hint, lock_escalation,
                     has_fk_references, fk_ref_count,
                     is_temporal_history, temporal_parent_schema, temporal_parent_table,
                     key_source_index, usage_hint, qs_plan_count, warning_severity, has_forced_plans,
                     sort_order)
                SELECT
                    DatabaseName, ObjectID, SchemaName, TableName,
                    ISNULL(PageCount, 0), RecordCount, ISNULL(ForwardedRecordCount, 0), ISNULL(ForwardedPct, 0),
                    ActionChosen, CommandText, CiDropCommand, VerifyCommand,
                    EstLogMB, ISNULL(HeapCompression, 0), ReplicationHint, ISNULL(LockEscalation, 0),
                    ISNULL(HasFkReferences, 0), ISNULL(FkRefCount, 0),
                    ISNULL(IsTemporalHistory, 0), TemporalParentSchema, TemporalParentTable,
                    KeySourceIndex, UsageHint, QsPlanCount, WarningSeverity, ISNULL(HasForcedPlans, 0),
                    ISNULL(SortOrder, 0)
                FROM @ClaimedTarget;

                /* Reset @i so the SELECT below finds the freshly inserted row */
                SET @i = -1;
            END

            /* Pick next target from #Targets - same SELECT for serial AND parallel modes. */
            SET @ci_drop_failed = 0;
            SET @ci_drop_error_number = NULL;
            SET @ci_drop_error_message = NULL;
            SET @versioning_reenable_failed = 0;
            SET @target_success_log_id = NULL;

            SELECT TOP (1)
                @cur_sort       = sort_order,
                @tid            = target_id,
                @db             = database_name,
                @schema         = schema_name,
                @tbl            = table_name,
                @full           = QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name),
                @action         = action_chosen,
                @cmd            = command_text,
                @ci_drop        = ci_drop_command,
                @cur_page_count    = page_count,
                @cur_fwd_count     = forwarded_record_count,
                @cur_fwd_pct       = forwarded_pct,
                @cur_fwd_fetch_count = forwarded_fetch_count,
                @cur_page_space_pct = avg_page_space_pct,
                @cur_frag_pct      = avg_frag_pct,
                @cur_ghost_count   = ghost_record_count,
                @cur_cpu_ms        = total_cpu_ms,
                @cur_qs_snapshot_utc   = qs_snapshot_time_utc,
                @cur_qs_logical_reads  = qs_total_logical_reads,
                @cur_qs_physical_reads = qs_total_physical_reads,
                @cur_qs_duration_ms    = qs_total_duration_ms,
                @cur_qs_executions     = qs_total_executions,
                @cur_qs_plan_count     = qs_plan_count,
                @cur_qs_query_count    = qs_query_count,
                @cur_qs_query_hashes   = qs_query_hashes,
                @cur_usage_hint        = usage_hint,
                @cur_warning_severity  = warning_severity,   /* #185 */
                @cur_has_forced_plans  = has_forced_plans,   /* #185 */
                @cur_ranking_score     = ranking_score,
                @cur_replication_hint  = replication_hint,
                @cur_lock_escalation   = lock_escalation,
                @cur_record_count      = record_count,
                @cur_nci_count         = nci_count,
                @cur_est_seconds       = est_seconds,
                @cur_days_since_rebuild = days_since_last_rebuild,
                @cur_heap_compression  = heap_compression,
                @cur_est_log_mb        = est_log_mb,
                @cur_is_temporal_history      = is_temporal_history,
                @cur_temporal_parent_schema   = temporal_parent_schema,
                @cur_temporal_parent_table    = temporal_parent_table,
                @cur_key_source_index         = key_source_index,
                @cur_has_fk_references        = has_fk_references,
                @cur_fk_ref_count             = fk_ref_count,
                @cur_filtered_nci_count       = filtered_nci_count,
                /* Obfuscation: pseudo values (NULL when not obfuscating) */
                @pseudo_db             = pseudo_database_name,
                @pseudo_schema         = pseudo_schema_name,
                @pseudo_tbl            = pseudo_table_name,
                @pseudo_cmd            = pseudo_command_text,
                @pseudo_ci_drop        = pseudo_ci_drop
            FROM #Targets
            WHERE sort_order > @i
            ORDER BY sort_order;

            IF ROWCOUNT_BIG() = 0 BREAK;

            /* Queue rows predate the in-memory pseudonym columns. Resolve safe
               display values at the execution boundary before any messages or
               log rows can expose their real identifiers. */
            IF @obfuscate = 1
            BEGIN
                SET @pseudo_db = COALESCE(@pseudo_db, N'DB_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                    (N'SHA2_256', @passphrase + @db), 2), 8));
                SET @pseudo_schema = COALESCE(@pseudo_schema, N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                    (N'SHA2_256', @passphrase + @schema), 2), 8));
                SET @pseudo_tbl = COALESCE(@pseudo_tbl, N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                    (N'SHA2_256', @passphrase + @tbl), 2), 8));
                SET @pseudo_cmd = COALESCE(@pseudo_cmd,
                    N'-- Obfuscated command omitted because this target came from the parallel queue.');
                SET @pseudo_ci_drop = COALESCE(@pseudo_ci_drop,
                    N'-- Obfuscated remediation command omitted because this target came from the parallel queue.');
            END
            SET @display_full = CASE WHEN @obfuscate = 1
                THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                ELSE @full END;

            SET @i = @cur_sort;

            SET @cur_index_name = CASE WHEN @action = 'CI_SWAP_ONLINE'
                                       THEN N'CX__Temp__' + LEFT(@tbl, 108)
                                       ELSE NULL END;
            SET @pseudo_cur_index_name = CASE WHEN @action = 'CI_SWAP_ONLINE' AND @obfuscate = 1
                                              THEN N'CX__Temp__' + LEFT(@pseudo_tbl, 108)
                                              ELSE @cur_index_name END;

            /*
            TOCTOU check: verify object still exists before rebuild.
            Table may have been dropped between discovery and execution.
            */
            IF OBJECT_ID(@full) IS NULL
            BEGIN
                SET @Msg = N'  SKIPPED: ' + @display_full + N' no longer exists.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                SET @skipped_cnt += 1;
                INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                VALUES (@tid,
                    CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                    CASE WHEN @obfuscate = 1
                         THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                         ELSE @full END,
                    @action, SYSDATETIME(), SYSDATETIME(), NULL, N'SKIPPED: Object no longer exists.');
                IF @HeapsInParallel = N'Y'
                BEGIN
                    UPDATE qhr
                    SET qhr.TableEndTime = SYSDATETIME(),
                        qhr.Status = N'SKIPPED',
                        qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                    FROM dbo.QueueHeapRebuild AS qhr
                    WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                      AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                END
                CONTINUE;
            END

            /*
            #63: AG failover safety - check database is still writable before each rebuild.
            If a failover occurred mid-run, the database becomes read-only on the new secondary.
            DATABASEPROPERTYEX is fast (no DMV scan) and catches failover + other read-only states.
            */
            IF DATABASEPROPERTYEX(@db, N'Updateability') <> N'READ_WRITE'
            BEGIN
                SET @Msg = N'  SKIPPED: Database [' + CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END + N'] is no longer READ_WRITE'
                         + N' (possible AG failover). Skipping remaining targets in this database.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                /* Skip all remaining targets for this database */
                UPDATE #Targets SET sort_order = -1
                WHERE database_name = @db AND sort_order > @i;
                SET @skipped_cnt += 1;
                INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                VALUES (@tid,
                    CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                    CASE WHEN @obfuscate = 1
                         THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                         ELSE @full END,
                    @action, SYSDATETIME(), SYSDATETIME(), NULL, N'SKIPPED: DATABASE_READONLY (AG failover suspected)');
                IF @HeapsInParallel = N'Y'
                BEGIN
                    UPDATE qhr
                    SET qhr.TableEndTime = SYSDATETIME(),
                        qhr.Status = N'SKIPPED',
                        qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                    FROM dbo.QueueHeapRebuild AS qhr
                    WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                      AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                END
                CONTINUE;
            END

            /*
            #33: LOB column re-check for CI swap targets (TOCTOU defense).
            Schema may have changed since discovery (especially with @ResumeRunID).
            If LOB columns were added after discovery, fall back to heap rebuild.
            */
            SET @cur_has_lob = 0;
            IF @action = 'CI_SWAP_ONLINE'
            BEGIN
                SET @verify_sql = N'SELECT @has_lob = CASE WHEN EXISTS (
                    SELECT 1 FROM ' + QUOTENAME(@db) + N'.sys.columns c
                    WHERE c.object_id = OBJECT_ID(@full_param)
                      AND c.is_computed = 0
                      AND (c.max_length = -1 OR c.system_type_id IN (34, 35, 99, 241))
                ) THEN 1 ELSE 0 END;';
                BEGIN TRY
                    EXECUTE sys.sp_executesql @verify_sql,
                        N'@full_param nvarchar(512), @has_lob bit OUTPUT',
                        @full_param = @full, @has_lob = @cur_has_lob OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @cur_has_lob = 0; /* don't block on metadata errors */
                END CATCH

                IF @cur_has_lob = 1
                BEGIN
                    SET @Msg = N'  WARNING: LOB column detected on ' + @display_full + N' at execution time (schema changed since discovery). Falling back to heap rebuild.';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                    /* Generate fallback ALTER TABLE REBUILD command */
                    SET @action = CASE WHEN @Online = 1 THEN 'HEAP_REBUILD_ONLINE' ELSE 'HEAP_REBUILD_OFFLINE' END;
                    SET @cmd = N'ALTER TABLE ' + @full + N' REBUILD'
                        + CASE WHEN @Online = 1 OR @cur_heap_compression > 0 OR @Maxdop IS NOT NULL
                            THEN N' WITH ('
                                + CASE WHEN @Online = 1 THEN N'ONLINE = ON' + @WaitAtLowPriorityClause ELSE N'' END
                                + CASE WHEN @Online = 1 AND (@cur_heap_compression > 0 OR @Maxdop IS NOT NULL) THEN N', ' ELSE N'' END
                                + CASE WHEN @cur_heap_compression = 1 THEN N'DATA_COMPRESSION = ROW'
                                       WHEN @cur_heap_compression = 2 THEN N'DATA_COMPRESSION = PAGE'
                                       ELSE N'' END
                                + CASE WHEN @cur_heap_compression > 0 AND @Maxdop IS NOT NULL THEN N', ' ELSE N'' END
                                + ISNULL(N'MAXDOP = ' + CONVERT(nvarchar(10), @Maxdop), N'')
                                + N')'
                            ELSE N'' END
                        + N';';
                    SET @ci_drop = NULL;
                    SET @cur_index_name = NULL;
                    SET @pseudo_cur_index_name = NULL;

                    /* Update #Targets so ExecLog/CommandLog reflect the fallback */
                    UPDATE #Targets
                    SET action_chosen = @action,
                        command_text = @cmd,
                        ci_drop_command = NULL,
                        has_lob_columns = 1
                    WHERE target_id = @tid;
                END
            END

            /*
            #129: NCI disabled TOCTOU check for CI swap targets.
            The candidate NCI could be disabled between discovery and execution.
            If the key source NCI is now disabled, fall back to heap rebuild.
            */
            IF @action = 'CI_SWAP_ONLINE'
            BEGIN
                /* A legacy queue row without the safety input cannot prove the
                   candidate index is usable, so choose the safe heap rebuild. */
                SET @cur_nci_disabled = CASE WHEN @cur_key_source_index IS NULL THEN 1 ELSE 0 END;
                IF @cur_key_source_index IS NOT NULL
                BEGIN
                    BEGIN TRY
                        SET @verify_sql = N'SELECT @is_disabled = is_disabled
                            FROM ' + QUOTENAME(@db) + N'.sys.indexes
                            WHERE object_id = OBJECT_ID(@full_param)
                              AND name = @idx_name;';
                        EXECUTE sys.sp_executesql @verify_sql,
                            N'@full_param nvarchar(512), @idx_name sysname, @is_disabled bit OUTPUT',
                            @full_param = @full, @idx_name = @cur_key_source_index, @is_disabled = @cur_nci_disabled OUTPUT;
                    END TRY
                    BEGIN CATCH
                        SET @cur_nci_disabled = 0; /* don't block on metadata errors */
                    END CATCH
                END

                IF @cur_nci_disabled = 1
                BEGIN
                    SET @Msg = N'  WARNING: CI swap key source index ['
                             + CASE WHEN @obfuscate = 1 THEN N'[obfuscated]'
                                    ELSE ISNULL(@cur_key_source_index, N'unknown') END
                             + N'] on ' + @display_full
                             + CASE WHEN @cur_key_source_index IS NULL
                                    THEN N' is unavailable from the parallel queue. Falling back to heap rebuild.'
                                    ELSE N' has been disabled since discovery. Falling back to heap rebuild.' END;
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                    /* Generate fallback ALTER TABLE REBUILD command (same pattern as LOB fallback) */
                    SET @action = CASE WHEN @Online = 1 THEN 'HEAP_REBUILD_ONLINE' ELSE 'HEAP_REBUILD_OFFLINE' END;
                    SET @cmd = N'ALTER TABLE ' + @full + N' REBUILD'
                        + CASE WHEN @Online = 1 OR @cur_heap_compression > 0 OR @Maxdop IS NOT NULL
                            THEN N' WITH ('
                                + CASE WHEN @Online = 1 THEN N'ONLINE = ON' + @WaitAtLowPriorityClause ELSE N'' END
                                + CASE WHEN @Online = 1 AND (@cur_heap_compression > 0 OR @Maxdop IS NOT NULL) THEN N', ' ELSE N'' END
                                + CASE WHEN @cur_heap_compression = 1 THEN N'DATA_COMPRESSION = ROW'
                                       WHEN @cur_heap_compression = 2 THEN N'DATA_COMPRESSION = PAGE'
                                       ELSE N'' END
                                + CASE WHEN @cur_heap_compression > 0 AND @Maxdop IS NOT NULL THEN N', ' ELSE N'' END
                                + ISNULL(N'MAXDOP = ' + CONVERT(nvarchar(10), @Maxdop), N'')
                                + N')'
                            ELSE N'' END
                        + N';';
                    SET @ci_drop = NULL;
                    SET @cur_index_name = NULL;
                    SET @pseudo_cur_index_name = NULL;

                    UPDATE #Targets
                    SET action_chosen = @action,
                        command_text = @cmd,
                        ci_drop_command = NULL
                    WHERE target_id = @tid;
                END
            END

            /*
            #79: Log space pre-flight check before rebuild.
            Compare est_log_mb against available log free space.
            Skip rebuild if estimated log consumption exceeds available free space.
            */
            IF @cur_est_log_mb IS NOT NULL AND @cur_est_log_mb > 0
            BEGIN
                SET @cur_log_free_mb = NULL;
                SET @verify_sql = N'USE ' + QUOTENAME(@db) + N';
                    SELECT @free = SUM(CONVERT(bigint, size) * 8.0 / 1024.0
                                     - CONVERT(bigint, FILEPROPERTY(name, N''SpaceUsed'')) * 8.0 / 1024.0)
                    FROM sys.database_files WHERE type = 1;';
                BEGIN TRY
                    EXECUTE sys.sp_executesql @verify_sql,
                        N'@free decimal(18,2) OUTPUT',
                        @free = @cur_log_free_mb OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @cur_log_free_mb = NULL; /* can't determine, proceed */
                END CATCH

                IF @cur_log_free_mb IS NOT NULL AND @cur_est_log_mb > @cur_log_free_mb
                BEGIN
                    SET @Msg = N'  SKIPPED: ' + @display_full + N' - estimated log consumption ('
                        + CONVERT(nvarchar(20), CONVERT(integer, @cur_est_log_mb)) + N' MB) exceeds current log free space ('
                        + CONVERT(nvarchar(20), CONVERT(integer, @cur_log_free_mb)) + N' MB). '
                        + N'Autogrowth is not considered; disk may have sufficient space. '
                        + N'Pre-grow the log file or verify disk space before rebuilding.';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    SET @skipped_cnt += 1;
                    INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                    VALUES (@tid,
                        CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                        CASE WHEN @obfuscate = 1
                             THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                             ELSE @full END,
                        @action, SYSDATETIME(), SYSDATETIME(), NULL,
                        N'SKIPPED: LOG_SPACE_INSUFFICIENT (est=' + CONVERT(nvarchar(20), CONVERT(integer, @cur_est_log_mb))
                            + N'MB, free=' + CONVERT(nvarchar(20), CONVERT(integer, @cur_log_free_mb)) + N'MB)');

                    IF @commandlog_exists = 1
                    BEGIN
                        INSERT INTO dbo.CommandLog
                            (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                             Command, CommandType,
                             StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                        VALUES
                        (
                            CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                            CASE WHEN @obfuscate = 1 THEN @pseudo_schema ELSE @schema END,
                            CASE WHEN @obfuscate = 1 THEN @pseudo_tbl ELSE @tbl END,
                            N'U',
                            @cur_index_name,
                            0,
                            CASE WHEN @obfuscate = 1 THEN @pseudo_cmd ELSE @cmd END,
                            @action,
                            SYSDATETIME(),
                            SYSDATETIME(),
                            NULL,
                            N'SKIPPED: LOG_SPACE_INSUFFICIENT',
                            (
                                SELECT
                                    @Version AS Version,
                                    @cur_est_log_mb AS EstLogMB,
                                    @cur_log_free_mb AS LogFreeMB,
                                    @RunID AS RunID
                                FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                            )
                        );
                    END
                    IF @HeapsInParallel = N'Y'
                    BEGIN
                        UPDATE qhr
                        SET qhr.TableEndTime = SYSDATETIME(),
                            qhr.Status = N'SKIPPED',
                            qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                        FROM dbo.QueueHeapRebuild AS qhr
                        WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                          AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                    END
                    CONTINUE;
                END
            END

            /*
            Time limit check
            */
            IF @MaxRunSeconds IS NOT NULL
               AND DATEDIFF(SECOND, @RunStart, SYSDATETIME()) >= @MaxRunSeconds
            BEGIN
                RAISERROR(N'', 10, 1) WITH NOWAIT;
                SET @Msg = N'Time limit (' + CONVERT(nvarchar(10), @MaxRunSeconds) + N' seconds) reached. Stopping gracefully.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                /* Log all remaining targets as SKIPPED (both in-memory and CommandLog) */
                INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                SELECT
                    target_id,
                    CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END,
                    CASE WHEN @obfuscate = 1
                         THEN QUOTENAME(pseudo_database_name) + N'.' + QUOTENAME(pseudo_schema_name) + N'.' + QUOTENAME(pseudo_table_name)
                         ELSE QUOTENAME(database_name) + N'.' + QUOTENAME(schema_name) + N'.' + QUOTENAME(table_name) END,
                    action_chosen,
                    SYSDATETIME(),
                    SYSDATETIME(),
                    NULL,
                    N'SKIPPED: @MaxRunSeconds reached.'
                FROM #Targets
                WHERE sort_order >= @cur_sort;

                SET @skipped_cnt += (SELECT COUNT_BIG(*) FROM #Targets WHERE sort_order >= @cur_sort);

                /* Persist SKIPPED entries to CommandLog */
                IF @commandlog_exists = 1
                BEGIN
                    INSERT INTO dbo.CommandLog
                        (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                         Command, CommandType,
                         StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                    SELECT
                        CASE WHEN @obfuscate = 1 THEN pseudo_database_name ELSE database_name END,
                        CASE WHEN @obfuscate = 1 THEN pseudo_schema_name   ELSE schema_name   END,
                        CASE WHEN @obfuscate = 1 THEN pseudo_table_name    ELSE table_name    END,
                        N'U',
                        CASE WHEN action_chosen = 'CI_SWAP_ONLINE'
                             THEN N'CX__Temp__' + LEFT(CASE WHEN @obfuscate = 1 THEN pseudo_table_name ELSE table_name END, 108)
                             ELSE NULL END,
                        0,
                        CASE WHEN @obfuscate = 1 THEN pseudo_command_text ELSE command_text END,
                        action_chosen,
                        SYSDATETIME(),
                        SYSDATETIME(),
                        NULL,
                        N'SKIPPED: @MaxRunSeconds reached.',
                        (
                            SELECT
                                @Version AS Version,
                                page_count AS PageCount,
                                CONVERT(decimal(18,2), page_count) / 128.0 AS SizeMB,
                                forwarded_record_count AS ForwardedRecords,
                                forwarded_pct AS ForwardedPct,
                                forwarded_fetch_count AS ForwardedFetchCount,
                                avg_page_space_pct AS AvgPageSpacePct,
                                avg_frag_pct AS AvgFragPct,
                                ghost_record_count AS GhostRecordCount,
                                total_cpu_ms AS TotalCpuMs,
                                qs_snapshot_time_utc AS QsSnapshotTimeUtc,
                                qs_total_logical_reads AS QsTotalLogicalReads,
                                qs_total_physical_reads AS QsTotalPhysicalReads,
                                qs_total_duration_ms AS QsTotalDurationMs,
                                qs_total_executions AS QsTotalExecutions,
                                qs_plan_count AS QsPlanCount,
                                qs_query_count AS QsQueryCount,
                                qs_query_hashes AS QsQueryHashes,
                                usage_hint AS UsageHint,
                                ranking_score AS RankingScore,
                                replication_hint AS ReplicationHint,
                                lock_escalation AS LockEscalation,
                                record_count AS RecordCount,
                                nci_count AS NciCount,
                                est_seconds AS EstSeconds,
                                days_since_last_rebuild AS DaysSinceLastRebuild,
                                @RunID AS RunID
                            FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                        )
                    FROM #Targets
                    WHERE sort_order >= @cur_sort;
                END

                IF @HeapsInParallel = N'Y'
                BEGIN
                    UPDATE qhr
                    SET qhr.TableEndTime = SYSDATETIME(),
                        qhr.Status = N'SKIPPED',
                        qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                    FROM dbo.QueueHeapRebuild AS qhr
                    WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                      AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                END

                BREAK;
            END

            /*
            Progress message
            */
            SET @Msg = N'[' + CONVERT(nvarchar(10), @succeeded_cnt + @failed_cnt + 1) + N'/' + CONVERT(nvarchar(10), @TargetCount) + N'] '
                     + @action + N' on ' + @display_full;

            /* Append per-target estimate if available */
            IF @EstimateTime = 1
            BEGIN
                SET @remaining_est_sec = NULL;
                SELECT @remaining_est_sec = est_seconds FROM #Targets WHERE target_id = @tid;

                IF @remaining_est_sec IS NOT NULL
                    SET @Msg = @Msg + N'  (est: ' + CONVERT(nvarchar(10), @remaining_est_sec) + N's)';
            END

            RAISERROR(@Msg, 10, 1) WITH NOWAIT;

            /* XE observability: raise user event with key metrics */
            BEGIN TRY
                SET @trace_msg = LEFT(
                    N'sp_HeapDoctor: [' + CONVERT(nvarchar(10), @succeeded_cnt + @failed_cnt + 1)
                    + N'/' + CONVERT(nvarchar(10), @TargetCount) + N'] '
                    + @action + N' ' + @display_full
                    + N' ' + CONVERT(nvarchar(10), @cur_page_count) + N'p'
                    + N' ' + CONVERT(nvarchar(10), @cur_fwd_pct) + N'%fwd'
                    + ISNULL(N' fc=' + CONVERT(nvarchar(15), @cur_fwd_fetch_count), N'')
                    + ISNULL(N' cpu=' + CONVERT(nvarchar(15), @cur_cpu_ms), N''), 128);
                EXECUTE sp_trace_generateevent @event_class = 82, @userinfo = @trace_msg;
            END TRY
            BEGIN CATCH
                /* #113: Surface XE trace errors at debug level */
                IF @Debug = 1
                BEGIN
                    SET @Msg = N'  [DEBUG] sp_trace_generateevent failed: ' + LEFT(ERROR_MESSAGE(), 500);
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END
            END CATCH

            SET @start = SYSDATETIME();
            INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time)
            VALUES (@tid,
                CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                CASE WHEN @obfuscate = 1
                     THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                     ELSE @full END,
                @action, @start);

            /*
            Pre-flight: check for active sessions with locks on the target table.
            Sch-M acquisition will block (and be blocked by) these sessions.
            Warn before wasting a lock timeout cycle.
            */
            SET @preflight_sessions = 0;
            DECLARE @preflight_sleeping integer = 0;
            BEGIN TRY
                SET @verify_sql = N'SELECT
                        @cnt = COUNT_BIG(DISTINCT l.request_session_id),
                        @sleeping = ISNULL(SUM(CASE WHEN s.status = N''sleeping'' AND s.open_transaction_count > 0 THEN 1 ELSE 0 END), 0)
                    FROM sys.dm_tran_locks l
                    JOIN sys.dm_exec_sessions s ON s.session_id = l.request_session_id
                    WHERE l.resource_database_id = DB_ID(@db_param)
                      AND l.resource_type = N''OBJECT''
                      AND l.resource_associated_entity_id = OBJECT_ID(@full_param)
                      AND l.request_session_id <> @@SPID
                      AND l.request_status = N''GRANT'';';
                EXECUTE sys.sp_executesql @verify_sql,
                    N'@db_param sysname, @full_param nvarchar(512), @cnt integer OUTPUT, @sleeping integer OUTPUT',
                    @db_param = @db, @full_param = @full, @cnt = @preflight_sessions OUTPUT, @sleeping = @preflight_sleeping OUTPUT;
            END TRY
            BEGIN CATCH
                SET @preflight_sessions = 0; /* don't block on pre-flight errors */
            END CATCH

            IF ISNULL(@preflight_sessions, 0) > 0
            BEGIN
                SET @Msg = N'  NOTE: ' + CONVERT(nvarchar(10), @preflight_sessions)
                         + N' session(s) hold locks on ' + @display_full
                         + CASE WHEN @preflight_sleeping > 0
                                THEN N' (' + CONVERT(nvarchar(10), @preflight_sleeping) + N' sleeping with open transactions)'
                                ELSE N'' END
                         + N'. Sch-M acquisition may block or be blocked.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /* Bulk update (BU) lock detection */
            SET @preflight_bu_sessions = 0;
            BEGIN TRY
                SET @verify_sql = N'SELECT @cnt = COUNT_BIG(DISTINCT request_session_id)
                    FROM sys.dm_tran_locks
                    WHERE resource_database_id = DB_ID(@db_param)
                      AND resource_type = N''OBJECT''
                      AND resource_associated_entity_id = OBJECT_ID(@full_param)
                      AND request_session_id <> @@SPID
                      AND request_mode = N''BU''
                      AND request_status = N''GRANT'';';
                EXECUTE sys.sp_executesql @verify_sql,
                    N'@db_param sysname, @full_param nvarchar(512), @cnt integer OUTPUT',
                    @db_param = @db, @full_param = @full, @cnt = @preflight_bu_sessions OUTPUT;
            END TRY
            BEGIN CATCH
                SET @preflight_bu_sessions = 0;
            END CATCH

            IF ISNULL(@preflight_bu_sessions, 0) > 0
            BEGIN
                SET @Msg = N'  WARNING: Active bulk insert detected on ' + @display_full
                         + N'. Rebuild will block until bulk operation completes.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /*
            #185: structural churn advisory.

            This is the warning the old footprint-centric boundary could not
            produce: it fires because the target is operationally delicate, not
            because it is big. Footprint only decides how loudly -- see the
            single tier decision in the projections region.

            Reported at RAISERROR severity 10 like every other advisory. Severity
            16 would turn an advisory into a batch-aborting error that TRY/CATCH
            can swallow and that fails SQL Agent steps.
            */
            IF @cur_warning_severity IS NOT NULL AND @cur_warning_severity <> 'NONE'
            BEGIN
                DECLARE @ws_reason nvarchar(400) = N'';

                IF @cur_has_forced_plans = 1
                    SET @ws_reason += N'forced plans; ';
                IF @cur_qs_plan_count IS NOT NULL AND @cur_qs_plan_count >= @PlanCountWarnThreshold
                    SET @ws_reason += N'Query Store plan breadth ('
                                    + CONVERT(nvarchar(10), @cur_qs_plan_count) + N' plans); ';
                IF @cur_lock_escalation = 0   /* 0 = TABLE */
                    SET @ws_reason += N'lock escalation is TABLE; ';
                IF @action = N'CI_SWAP_ONLINE'
                    SET @ws_reason += N'CI swap path; ';

                SET @Msg = N'  '
                    + CASE @cur_warning_severity
                           WHEN 'SEVERE'      THEN N'CRITICAL'
                           WHEN 'CAUTIONARY'  THEN N'WARNING'
                           ELSE N'NOTE' END
                    + N' [' + @cur_warning_severity + N']: ' + @display_full
                    + CASE WHEN LEN(@ws_reason) > 0
                           THEN N' is operationally delicate -- ' + LEFT(@ws_reason, LEN(@ws_reason) - 1)
                           ELSE N' has a large footprint' END
                    + CASE WHEN @cur_warning_severity = 'SEVERE'
                           THEN N'. Footprint raises this to SEVERE.'
                           ELSE N'.' END;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /* Lock escalation warning for online rebuilds (#78: compound CI swap risk) */
            IF @cur_lock_escalation = 0 AND @action IN ('HEAP_REBUILD_ONLINE', 'CI_SWAP_ONLINE')
            BEGIN
                IF @action = 'CI_SWAP_ONLINE'
                    SET @Msg = N'  WARNING: lock_escalation=TABLE on ' + @display_full
                             + N'. CI swap acquires Sch-M which blocks ALL readers (including NOLOCK).'
                             + N' Combined with TABLE escalation, blocking may persist for the full CI build duration.'
                             + N' Consider scheduling in off-peak window or using @LockTimeoutMs.';
                ELSE
                    SET @Msg = N'  NOTE: lock_escalation=TABLE on ' + @display_full
                             + N'. Online rebuild may escalate to table lock.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /* #75: INSTEAD OF trigger awareness for CI swap targets */
            IF @action = 'CI_SWAP_ONLINE'
            BEGIN
                DECLARE @trigger_names nvarchar(1000) = NULL;
                BEGIN TRY
                    SET @verify_sql = N'SELECT @names = STRING_AGG(t.name, N'', '')
                        FROM ' + QUOTENAME(@db) + N'.sys.triggers t
                        WHERE t.parent_id = OBJECT_ID(@full_param)
                          AND t.is_instead_of_trigger = 1;';
                    EXECUTE sys.sp_executesql @verify_sql,
                        N'@full_param nvarchar(512), @names nvarchar(1000) OUTPUT',
                        @full_param = @full, @names = @trigger_names OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @trigger_names = NULL; /* don't block on lookup errors */
                END CATCH

                IF @trigger_names IS NOT NULL
                BEGIN
                    SET @Msg = N'  NOTE: ' + @display_full + N' has INSTEAD OF trigger(s): '
                             + CASE WHEN @obfuscate = 1 THEN N'[obfuscated]' ELSE @trigger_names END
                             + N'. DDL operations (CREATE INDEX, ALTER TABLE REBUILD) do not fire DML triggers.';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END
            END

            /* #89: Replication guard - skip published heaps unless opt-in */
            IF @cur_replication_hint IS NOT NULL AND @cur_replication_hint <> N'CDC'
               AND @AllowReplicationRebuild = 0
            BEGIN
                SET @Msg = N'  SKIPPED: ' + @display_full + N' is ' + @cur_replication_hint
                         + N'. Rebuild generates ~' + CONVERT(nvarchar(20), ISNULL(@cur_record_count, 0) * 2)
                         + N' replication events (DELETE+INSERT per row).'
                         + N' Use @AllowReplicationRebuild=1 to rebuild published heaps.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                SET @skipped_cnt += 1;
                INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                VALUES (@tid,
                    CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                    CASE WHEN @obfuscate = 1
                         THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                         ELSE @full END,
                    @action, SYSDATETIME(), SYSDATETIME(), NULL,
                    N'SKIPPED: REPLICATION_PUBLISHED (use @AllowReplicationRebuild=1)');
                IF @HeapsInParallel = N'Y'
                BEGIN
                    UPDATE qhr
                    SET qhr.TableEndTime = SYSDATETIME(),
                        qhr.Status = N'SKIPPED',
                        qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                    FROM dbo.QueueHeapRebuild AS qhr
                    WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                      AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                END
                CONTINUE;
            END

            /* Replication warning during execution (opt-in confirmed or CDC-only) */
            IF @cur_replication_hint IS NOT NULL
            BEGIN
                SET @Msg = N'  NOTE: ' + @display_full + N' is ' + @cur_replication_hint
                         + N'. Rebuild generates replication log traffic'
                         + CASE WHEN @cur_replication_hint <> N'CDC'
                                THEN N' (~' + CONVERT(nvarchar(20), ISNULL(@cur_record_count, 0) * 2) + N' distributor events)'
                                ELSE N'' END
                         + N'.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                /* CDC + CI swap specific warning */
                IF @cur_replication_hint LIKE '%CDC%' AND @action = 'CI_SWAP_ONLINE'
                BEGIN
                    SET @Msg = N'  WARNING: CDC-tracked table with CI swap. DDL may require capture instance recreation.';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END
            END

            /* #182: Write-heavy advisory - remind operator that forwarded records will recur quickly */
            IF @cur_usage_hint IN (N'WRITE_HEAVY', N'WRITE_ONLY') AND @SkipWriteHeavy = 0
            BEGIN
                SET @Msg = N'  NOTE: ' + @display_full + N' usage_hint = ' + @cur_usage_hint
                         + N'. Forwarded records recur fast on write-heavy heaps; rebuild ROI may be hours, not weeks. '
                         + N'Use @SkipWriteHeavy = 1 to exclude entirely.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /* #179: Plan cache recompile storm advisory */
            IF @cur_qs_plan_count IS NOT NULL AND @cur_qs_plan_count >= @PlanCountWarnThreshold
            BEGIN
                SET @Msg = N'  WARNING: ' + @display_full + N' has ' + CONVERT(nvarchar(10), @cur_qs_plan_count)
                         + N' cached plan(s) in Query Store. ALTER TABLE REBUILD invalidates ALL cached plans for this table; '
                         + N'expect a recompile spike when post-rebuild traffic resumes.';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END

            /*
            #85: Resumable index resume detection.
            If @UseResumable=1 and this is a CI_SWAP_ONLINE, check sys.index_resumable_operations
            for a PAUSED operation on this temp index. If found, RESUME instead of re-creating.
            */
            IF @UseResumable = 1 AND @action = 'CI_SWAP_ONLINE' AND @cur_index_name IS NOT NULL
            BEGIN
                SET @has_paused_op = 0;
                BEGIN TRY
                    /* #103: Filter by exact temp index name to avoid resuming unrelated paused operations */
                    SET @verify_sql = N'SELECT @has_paused = CASE WHEN EXISTS (
                        SELECT 1 FROM ' + QUOTENAME(@db) + N'.sys.index_resumable_operations iro
                        WHERE iro.object_id = OBJECT_ID(@full_param)
                          AND iro.state = 1 /* PAUSED */
                          AND iro.name = @idx_name
                    ) THEN 1 ELSE 0 END;';
                    EXECUTE sys.sp_executesql @verify_sql,
                        N'@full_param nvarchar(512), @idx_name sysname, @has_paused bit OUTPUT',
                        @full_param = @full, @idx_name = @cur_index_name, @has_paused = @has_paused_op OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @has_paused_op = 0; /* don't block on metadata errors (e.g., DMV unavailable) */
                END CATCH

                IF @has_paused_op = 1
                BEGIN
                    SET @Msg = N'  Resuming paused resumable index operation on ' + @display_full + N'...';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    /* Replace the CREATE command with ALTER INDEX ... RESUME */
                    SET @cmd = N'ALTER INDEX ' + QUOTENAME(@cur_index_name)
                             + N' ON ' + @full + N' RESUME'
                             + COALESCE(N' WITH (MAXDOP = ' + CONVERT(nvarchar(10), @Maxdop) + N')', N'') + N';';
                END
            END

            /*
            #239: Serial, resumed and parallel targets use this catalog check before rebuild DDL.
            The discovery count is advisory.  The recheck and the DDL are separate operations.
            */
            DECLARE @disabled_index_count bigint = NULL, @disabled_index_check_error integer = NULL;
            BEGIN TRY
                SET @verify_sql = N'SELECT @disabled_count = disabled.index_count
                    FROM ' + QUOTENAME(@db) + N'.sys.tables AS t
                    INNER JOIN ' + QUOTENAME(@db) + N'.sys.schemas AS s ON s.schema_id = t.schema_id
                    CROSS APPLY
                    (
                        SELECT COUNT_BIG(*) AS index_count
                        FROM ' + QUOTENAME(@db) + N'.sys.indexes AS i
                        WHERE i.object_id = t.object_id AND i.type = 2 AND i.is_disabled = 1
                    ) AS disabled
                    WHERE s.name = @schema_name AND t.name = @table_name;';
                EXECUTE sys.sp_executesql @verify_sql,
                    N'@schema_name sysname, @table_name sysname, @disabled_count bigint OUTPUT',
                    @schema_name = @schema, @table_name = @tbl, @disabled_count = @disabled_index_count OUTPUT;
            END TRY
            BEGIN CATCH
                SET @disabled_index_count = NULL;
                SET @disabled_index_check_error = ERROR_NUMBER();
            END CATCH;

            /* No catalog row leaves the count NULL.  Treat it as an incomplete check. */
            IF @disabled_index_count IS NULL OR @disabled_index_count > 0
            BEGIN
                DECLARE @disabled_index_reason nvarchar(80) =
                    CASE WHEN @disabled_index_count IS NULL THEN N'SKIPPED: DISABLED_INDEX_CHECK_FAILED'
                         WHEN @AllowDisabledIndexRebuild = 0 THEN N'SKIPPED: DISABLED_INDEX_PRESENT'
                         ELSE N'WARNING: DISABLED_INDEX_REBUILD_OPT_IN' END;
                DECLARE @disabled_index_time datetime2(7) = SYSDATETIME();
                SET @Msg = @disabled_index_reason + N' ' + @display_full
                    + CASE WHEN @disabled_index_check_error IS NOT NULL
                           THEN N' (SQL error ' + CONVERT(nvarchar(10), @disabled_index_check_error) + N').'
                           WHEN @disabled_index_count IS NULL THEN N'. Target could not be resolved in the catalog.'
                           WHEN @AllowDisabledIndexRebuild = 1 THEN N'. Rebuilding can re-enable disabled indexes.'
                           ELSE N'. Use @AllowDisabledIndexRebuild = 1 to proceed.' END;
                RAISERROR(N'%s', 10, 1, @Msg) WITH NOWAIT;

                IF @commandlog_exists = 1
                BEGIN
                    INSERT INTO dbo.CommandLog
                        (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType,
                         StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                    VALUES (CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                            CASE WHEN @obfuscate = 1 THEN @pseudo_schema ELSE @schema END,
                            CASE WHEN @obfuscate = 1 THEN @pseudo_tbl ELSE @tbl END,
                            N'U', N'Disabled index catalog check', N'HEAP_DISABLED_INDEX_CHECK',
                            @disabled_index_time, @disabled_index_time, @disabled_index_check_error,
                            @disabled_index_reason,
                            (SELECT @RunID AS RunID, @disabled_index_count AS DisabledIndexes
                             FOR XML RAW(N'ExtendedInfo'), ELEMENTS));
                END;

                IF @AllowDisabledIndexRebuild = 0 OR @disabled_index_count IS NULL
                BEGIN
                    SET @skipped_cnt += 1;
                    INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time,
                                         succeeded, error_number, error_message)
                    VALUES (@tid, CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                        @display_full, @action, @disabled_index_time, @disabled_index_time, NULL,
                        @disabled_index_check_error, @disabled_index_reason);

                    IF @HeapsInParallel = N'Y'
                    BEGIN
                        UPDATE dbo.QueueHeapRebuild
                        SET TableEndTime = @disabled_index_time, Status = N'SKIPPED',
                            ErrorMessage = @disabled_index_reason
                        WHERE QueueID = @queue_id AND DatabaseName = @db AND SchemaName = @schema AND TableName = @tbl;
                    END;
                    CONTINUE;
                END;
            END;

            /*
            #84: Temporal history table - disable SYSTEM_VERSIONING on parent before rebuild.
            #141: Write CommandLog breadcrumb before disabling (recovery aid if session is KILLed).
            */
            SET @versioning_log_id = NULL;
            IF @cur_is_temporal_history = 1 AND @cur_temporal_parent_schema IS NOT NULL
            BEGIN
                SET @Msg = N'  Disabling SYSTEM_VERSIONING on '
                         + CASE WHEN @obfuscate = 1
                                THEN QUOTENAME(@pseudo_db) + N'.'
                                   + QUOTENAME(N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                       (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)) + N'.'
                                   + QUOTENAME(N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                       (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8))
                                ELSE QUOTENAME(@db) + N'.' + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table) END
                         + N'...';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                SET @versioning_sql = N'ALTER TABLE ' + QUOTENAME(@db) + N'.'
                    + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table)
                    + N' SET (SYSTEM_VERSIONING = OFF);';

                /* #218: SYSTEM_VERSIONING requires a two-part history name inside its target database. */
                SET @versioning_reenable_ddl = N'USE ' + QUOTENAME(@db) + N'; ALTER TABLE '
                    + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table)
                    + N' SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = '
                    + QUOTENAME(@schema) + N'.' + QUOTENAME(@tbl) + N'));';

                /* #141: Breadcrumb with re-enable DDL in Command column (recovery if KILLed) */
                IF @commandlog_exists = 1
                BEGIN
                    INSERT INTO dbo.CommandLog
                        (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType, StartTime, ExtendedInfo)
                    VALUES
                    (
                        CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                        CASE WHEN @obfuscate = 1
                             THEN N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                  (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)
                             ELSE @cur_temporal_parent_schema END,
                        CASE WHEN @obfuscate = 1
                             THEN N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                  (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8)
                             ELSE @cur_temporal_parent_table END,
                        N'U',
                        CASE WHEN @obfuscate = 1
                             THEN N'-- Recovery DDL is encrypted. Use @RevealKey with @RevealRunID = '''
                                  + CONVERT(nvarchar(36), @RunID) + N'''.'
                             ELSE @versioning_reenable_ddl END,
                        N'HEAP_TEMPORAL_VERSIONING_DISABLED',
                        SYSDATETIME(),
                        CASE WHEN @obfuscate = 1 THEN
                        (
                            SELECT
                                @RunID AS RunID,
                                @effective_seed AS ObfuscateSeed,
                                CONVERT(nvarchar(max), ENCRYPTBYPASSPHRASE
                                (
                                    @passphrase,
                                    CONVERT(varbinary(max), @versioning_reenable_ddl)
                                ), 2) AS RecoveryDdlHex
                            FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                        ) ELSE NULL END
                    );
                    SET @versioning_log_id = SCOPE_IDENTITY();
                END

                BEGIN TRY
                    EXECUTE sys.sp_executesql @versioning_sql;
                END TRY
                BEGIN CATCH
                    SET @Msg = N'  ERROR disabling SYSTEM_VERSIONING'
                             + CASE WHEN @obfuscate = 1
                                    THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                    ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) + N'.' END
                             + N' Skipping temporal history rebuild.';
                    /* This is a target disposition.  Finish its queue row before continuing. */
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    SET @skipped_cnt += 1;
                    INSERT INTO #ExecLog(target_id, database_name, full_name, action, start_time, end_time, succeeded, error_message)
                    VALUES (@tid,
                        CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END,
                        CASE WHEN @obfuscate = 1
                             THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                             ELSE @full END,
                        @action, SYSDATETIME(), SYSDATETIME(), NULL,
                        N'SKIPPED: SYSTEM_VERSIONING_DISABLE_FAILED');
                    IF @HeapsInParallel = N'Y'
                    BEGIN
                        UPDATE qhr
                        SET qhr.TableEndTime = SYSDATETIME(),
                            qhr.Status = N'SKIPPED',
                            qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog AS el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                        FROM dbo.QueueHeapRebuild AS qhr
                        WHERE qhr.QueueID = @queue_id AND qhr.DatabaseName = @db
                          AND qhr.SchemaName = @schema AND qhr.TableName = @tbl;
                    END
                    CONTINUE;
                END CATCH
            END

            /*
            #188: Capture the pre-rebuild row count from sys.dm_db_partition_stats,
            the same source used for the post-rebuild count below.

            The previous implementation compared the discovery-time record_count
            from dm_db_index_physical_stats against a post-rebuild count taken in
            hardcoded SAMPLED mode. Both sides were extrapolations from a sample of
            pages, and a rebuild changes page density by design, so the two
            estimates diverged routinely -- producing a false "potential data loss"
            warning after essentially every successful rebuild.

            partition_stats.row_count is maintained metadata: no scan, no sampling,
            and identical methodology on both sides, so a difference now means rows
            actually changed. index_id IN (0, 1) covers the heap and the transient
            clustered form during a CI swap.
            */
            SET @rowcount_sql = N'SELECT @rows_out = SUM(ps.row_count)
                FROM ' + QUOTENAME(@db) + N'.sys.dm_db_partition_stats AS ps
                WHERE ps.object_id = OBJECT_ID(@full_param)
                AND   ps.index_id IN (0, 1);';

            SET @pre_row_count = NULL;
            BEGIN TRY
                EXECUTE sys.sp_executesql @rowcount_sql,
                    N'@full_param nvarchar(512), @rows_out bigint OUTPUT',
                    @full_param = @full, @rows_out = @pre_row_count OUTPUT;
            END TRY
            BEGIN CATCH
                SET @pre_row_count = NULL; /* probe failed; validation is skipped below */
            END CATCH

            /*
            Execute the main command (with lock timeout prefix/suffix)
            */
            SET @exec_cmd = @LockPrefix + @cmd + @LockSuffix;
            /* #209: printable before execution -- see the discovery dump for why. */
            IF @Debug = 1
            BEGIN
                SET @dbg_len = LEN(@exec_cmd);
                SET @Msg = CASE WHEN @obfuscate = 1 THEN N'-- @Debug: obfuscated rebuild command omitted.'
                                ELSE N'-- @Debug: rebuild command, LEN = ' + CONVERT(nvarchar(20), @dbg_len) + N' chars:' END;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                SET @dbg_pos = 1;
                WHILE @obfuscate = 0 AND @dbg_pos <= @dbg_len
                BEGIN
                    SET @dbg_chunk = SUBSTRING(@exec_cmd, @dbg_pos, 2000);
                    RAISERROR(N'%s', 10, 1, @dbg_chunk) WITH NOWAIT;
                    SET @dbg_pos += 2000;
                END
            END


            BEGIN TRY
                EXECUTE sys.sp_executesql @exec_cmd;

                /*
                #138: @end is captured here, BEFORE post-rebuild stats update.
                This ensures CommandLog EndTime, #ExecLog, elapsed_ms, and live
                calibration all reflect pure rebuild duration, not stats overhead.
                */
                SET @end = SYSDATETIME();
                SET @elapsed_ms = DATEDIFF(MILLISECOND, @start, @end);
                SET @elapsed_fmt = CASE WHEN @elapsed_ms < 1000
                    THEN CONVERT(nvarchar(10), CONVERT(decimal(5,1), @elapsed_ms) / 1000) + N's'
                    ELSE CONVERT(nvarchar(10), @elapsed_ms / 1000) + N's'
                END;

                UPDATE #ExecLog
                  SET end_time = @end, succeeded = 1
                WHERE target_id = @tid;

                SET @Msg = N'  OK (' + @elapsed_fmt + N')';
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                /*
                CI swap step 2: DROP the temp clustered index to return to heap.
                If DROP fails, the table is left clustered. The nested handler logs
                the dedicated failure and raises to the outer CATCH, which records
                one failed, recovery-required outcome; success logging is bypassed.
                */
                IF @ci_drop IS NOT NULL
                BEGIN
                    SET @Msg = N'  Dropping temp clustered index on ' + @display_full + N'...';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                    BEGIN TRY
                        SET @exec_cmd = @LockPrefix + @ci_drop + @LockSuffix;
                        /* #209: printable before execution -- see the discovery dump for why. */
                        IF @Debug = 1
                        BEGIN
                            SET @dbg_len = LEN(@exec_cmd);
                            SET @Msg = CASE WHEN @obfuscate = 1 THEN N'-- @Debug: obfuscated CI drop command omitted.'
                                            ELSE N'-- @Debug: CI drop command, LEN = ' + CONVERT(nvarchar(20), @dbg_len) + N' chars:' END;
                            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                            SET @dbg_pos = 1;
                            WHILE @obfuscate = 0 AND @dbg_pos <= @dbg_len
                            BEGIN
                                SET @dbg_chunk = SUBSTRING(@exec_cmd, @dbg_pos, 2000);
                                RAISERROR(N'%s', 10, 1, @dbg_chunk) WITH NOWAIT;
                                SET @dbg_pos += 2000;
                            END
                        END

                        EXECUTE sys.sp_executesql @exec_cmd;

                        SET @Msg = N'  DROP OK';
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END TRY
                    BEGIN CATCH
                        SET @ci_drop_failed = 1;
                        SET @ci_drop_error_number = ERROR_NUMBER();
                        SET @ci_drop_error_message = CASE WHEN @obfuscate = 1
                            THEN N'CI swap drop failed (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                            ELSE LEFT(ERROR_MESSAGE(), 1000) END;
                        DECLARE @ci_drop_display_full nvarchar(512) = CASE WHEN @obfuscate = 1
                            THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                            ELSE @full END;
                        DECLARE @ci_drop_display_ddl nvarchar(max) = CASE WHEN @obfuscate = 1
                            THEN @pseudo_ci_drop ELSE NULL END;

                        /* #102: Include exact remediation DROP DDL in warning */
                        DECLARE @ci_drop_ddl nvarchar(max) = N'DROP INDEX ' + QUOTENAME(@cur_index_name)
                            + N' ON ' + @full + N';';
                        IF @obfuscate = 0
                            SET @ci_drop_display_ddl = @ci_drop_ddl;
                        SET @Msg = N'  WARNING: CI swap CREATE succeeded but DROP FAILED on ' + @ci_drop_display_full
                                 + N'. Error ' + CONVERT(nvarchar(10), @ci_drop_error_number)
                                 + N': ' + @ci_drop_error_message
                                 + N'. The table is now a clustered table, NOT a heap.'
                                 + N' Forwarded records are eliminated.'
                                 + N' To restore heap: ' + @ci_drop_display_ddl;
                        /* #102: Log CI_SWAP_DROP_FAILED to CommandLog with remediation DDL */
                        IF @commandlog_exists = 1
                        BEGIN
                            INSERT INTO dbo.CommandLog
                                (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                                 Command, CommandType,
                                 StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                            VALUES
                            (
                                CASE WHEN @obfuscate = 1 THEN @pseudo_db     ELSE @db     END,
                                CASE WHEN @obfuscate = 1 THEN @pseudo_schema ELSE @schema END,
                                CASE WHEN @obfuscate = 1 THEN @pseudo_tbl    ELSE @tbl    END,
                                N'U',
                                CASE WHEN @obfuscate = 1 THEN @pseudo_cur_index_name ELSE @cur_index_name END,
                                0,
                                CASE WHEN @obfuscate = 1 THEN @pseudo_ci_drop ELSE @ci_drop_ddl END,
                                N'CI_SWAP_DROP_FAILED',
                                @start,
                                SYSDATETIME(),
                                @ci_drop_error_number,
                                @ci_drop_error_message,
                                (
                                    SELECT
                                        @Version AS Version,
                                        @RunID AS RunID,
                                        @ci_drop_display_ddl AS RemediationDDL
                                    FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                                )
                            );
                        END

                        /* Restore lock timeout (prefix ran but suffix did not due to error) */
                        IF @LockTimeoutMs IS NOT NULL
                            EXECUTE sys.sp_executesql @LockSuffix;

                        /* Persist remediation and restore session settings before
                           propagating the target failure to the outer CATCH. */
                        RAISERROR(@Msg, 16, 1) WITH NOWAIT;
                    END CATCH
                END

                /*
                Post-rebuild verification sums forwarded records in IN_ROW_DATA
                across all heap partitions, using the configured @ScanMode. A
                SAMPLED scan can estimate counts on large heaps. CI swap DROP
                failure raises to the outer CATCH before this heap-only check.
                */
                SET @post_fwd_count = NULL;
                BEGIN TRY
                    SET @verify_sql = N'SELECT @fwd_out = SUM(forwarded_record_count)
                            FROM sys.dm_db_index_physical_stats(DB_ID(@db_param), OBJECT_ID(@full_param), 0, NULL, @scan_mode_param)
                            WHERE index_id = 0
                              AND alloc_unit_type_desc = N''IN_ROW_DATA'';';
                    EXECUTE sys.sp_executesql @verify_sql,
                            N'@db_param sysname, @full_param nvarchar(512), @scan_mode_param nvarchar(20), @fwd_out bigint OUTPUT',
                            @db_param = @db, @full_param = @full, @scan_mode_param = @ScanMode,
                            @fwd_out = @post_fwd_count OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @post_fwd_count = NULL; /* verification failed, don't block */
                END CATCH

                IF @post_fwd_count IS NOT NULL AND @post_fwd_count > 0
                BEGIN
                    SET @Msg = N'  WARNING: Post-rebuild check found ' + CONVERT(nvarchar(20), @post_fwd_count)
                                 + N' forwarded records still present on ' + @display_full
                                 + N' (scan mode: ' + @ScanMode + N').';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END
                ELSE IF @post_fwd_count = 0
                BEGIN
                    SET @Msg = N'  Verified: 0 forwarded records (scan mode: ' + @ScanMode + N').';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END

                /*
                #73/#188: Row count validation after rebuild.

                Both counts come from sys.dm_db_partition_stats, captured with the
                same query immediately before and after the rebuild, so the
                comparison is exact rather than estimate-versus-estimate. Any
                difference therefore reflects real row changes.

                An ONLINE rebuild permits concurrent DML, so a difference is not by
                itself evidence of loss -- the message states what changed and lets
                the operator judge, rather than asserting data loss.
                */
                IF @pre_row_count IS NOT NULL
                BEGIN
                    SET @post_row_count = NULL;
                    BEGIN TRY
                        EXECUTE sys.sp_executesql @rowcount_sql,
                            N'@full_param nvarchar(512), @rows_out bigint OUTPUT',
                            @full_param = @full, @rows_out = @post_row_count OUTPUT;
                    END TRY
                    BEGIN CATCH
                        SET @post_row_count = NULL; /* verification failed, don't block */
                    END CATCH

                    IF @post_row_count IS NULL
                    BEGIN
                        /*
                        Do not fail silently. A NULL post-count means the probe could
                        not resolve the object, so validation did not happen -- which
                        must not be mistaken for "no change detected".
                        */
                        SET @Msg = N'  NOTE: Row count validation SKIPPED on ' + @display_full
                                 + N' (post-rebuild row count probe returned no value).';
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END
                    ELSE IF @post_row_count <> @pre_row_count
                    BEGIN
                        /*
                        The explanation depends on the rebuild mode. An ONLINE rebuild
                        permits concurrent DML, so a delta is usually benign. An OFFLINE
                        rebuild holds Sch-M for its duration, so no other session could
                        have changed the row count -- there a delta is exactly the
                        condition #73 exists to catch, and must not be explained away.
                        */
                        SET @Msg = CASE WHEN @action LIKE N'%ONLINE%'
                                        THEN N'  NOTE: ' ELSE N'  WARNING: ' END
                            + N'Row count changed from '
                            + CONVERT(nvarchar(20), @pre_row_count) + N' to '
                            + CONVERT(nvarchar(20), @post_row_count) + N' on ' + @display_full
                            + N' during the rebuild (delta '
                            + CASE WHEN @post_row_count >= @pre_row_count THEN N'+' ELSE N'' END
                            + CONVERT(nvarchar(20), @post_row_count - @pre_row_count) + N').'
                            + CASE WHEN @action LIKE N'%ONLINE%'
                                   THEN N' An ONLINE rebuild permits concurrent DML, which is the'
                                      + N' usual explanation; investigate only if this table was'
                                      + N' expected to be quiescent.'
                                   ELSE N' This was an OFFLINE rebuild holding a Sch-M lock, so no'
                                      + N' other session could modify the table during it.'
                                      + N' Investigate.'
                              END;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END
                END
                ELSE IF @pre_row_count IS NULL
                BEGIN
                    /* Same reasoning as above, for a pre-rebuild probe that yielded nothing. */
                    SET @Msg = N'  NOTE: Row count validation SKIPPED on ' + @display_full
                             + N' (pre-rebuild row count probe returned no value).';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END

                /* #19/#91: Post-rebuild statistics handling */
                IF @UpdateStatsAfterRebuild = 1
                BEGIN
                    BEGIN TRY
                        -- #143: UPDATE STATISTICS does not support 3-part names; use USE [db] + 2-part name.
                        DECLARE @stats_sql nvarchar(max) = N'USE ' + QUOTENAME(@db) + N'; UPDATE STATISTICS '
                            + QUOTENAME(@schema) + N'.' + QUOTENAME(@tbl) + N' WITH FULLSCAN;';
                        DECLARE @stats_start datetime2(3) = SYSDATETIME();
                        EXECUTE sys.sp_executesql @stats_sql;
                        DECLARE @stats_ms integer = DATEDIFF(MILLISECOND, @stats_start, SYSDATETIME());
                        SET @Msg = N'  Statistics updated on ' + @display_full
                                 + N' (' + CONVERT(nvarchar(10), @cur_nci_count) + N' NCI(s), '
                                 + CONVERT(nvarchar(10), @stats_ms) + N'ms).';
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END TRY
                    BEGIN CATCH
                        SET @Msg = N'  WARNING: UPDATE STATISTICS failed on ' + @display_full
                                 + CASE WHEN @obfuscate = 1
                                        THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END CATCH
                END
                ELSE
                BEGIN
                    /* #93: Heap rebuild holds Sch-M lock; no DML occurs, so modification_counter is unchanged. */
                    /* Statistics are no more stale after rebuild than before. Auto-update threshold is */
                    /* modification-based and will NOT trigger from the rebuild itself. */
                    SET @Msg = N'  Note: Statistics on ' + @display_full + N' (heap + '
                             + CONVERT(nvarchar(10), @cur_nci_count) + N' NCI(s)) are unchanged by rebuild.'
                             + N' Use @UpdateStatsAfterRebuild=1 to update statistics explicitly.';
                    RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                END

                /*
                #130: After CI swap with FK references, UPDATE STATISTICS on FK child table NCIs.
                CI swap changes the base table from heap (RID locators) to clustered (key locators),
                then back. FK child table NCIs reference the parent via row locators that change.
                Auto-statistics may not fire due to low modification counts on child tables.
                */
                IF @action = N'CI_SWAP_ONLINE'
                   AND @cur_has_fk_references = 1
                   AND @UpdateStatsAfterRebuild = 1
                BEGIN
                    BEGIN TRY
                        DECLARE @fk_child_stats_sql nvarchar(max);
                        DECLARE @fk_child_count integer = 0;
                        DECLARE @fk_child_start datetime2(3) = SYSDATETIME();

                        /* Build dynamic SQL to update stats on all FK child table NCIs */
                        SET @fk_child_stats_sql = N'USE ' + QUOTENAME(@db) + N';
DECLARE @child_schema sysname, @child_table sysname, @child_full nvarchar(512);
DECLARE fk_child_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT DISTINCT s.name, t.name
    FROM sys.foreign_keys fk
    JOIN sys.tables t ON t.object_id = fk.parent_object_id
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    WHERE fk.referenced_object_id = OBJECT_ID(@ref_full)
      AND EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = t.object_id AND i.type = 2);
OPEN fk_child_cursor;
FETCH NEXT FROM fk_child_cursor INTO @child_schema, @child_table;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @child_full = QUOTENAME(@child_schema) + N''.'' + QUOTENAME(@child_table);
    EXECUTE(N''UPDATE STATISTICS '' + @child_full + N'' WITH FULLSCAN;'');
    SET @cnt = @cnt + 1;
    FETCH NEXT FROM fk_child_cursor INTO @child_schema, @child_table;
END
CLOSE fk_child_cursor;
DEALLOCATE fk_child_cursor;';
                        EXECUTE sys.sp_executesql @fk_child_stats_sql,
                            N'@ref_full nvarchar(512), @cnt integer OUTPUT',
                            @ref_full = @full, @cnt = @fk_child_count OUTPUT;

                        IF @fk_child_count > 0
                        BEGIN
                            DECLARE @fk_stats_ms integer = DATEDIFF(MILLISECOND, @fk_child_start, SYSDATETIME());
                            SET @Msg = N'  Statistics updated on ' + CONVERT(nvarchar(10), @fk_child_count)
                                     + N' FK child table(s) (' + CONVERT(nvarchar(10), @fk_stats_ms) + N'ms).';
                            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                        END
                    END TRY
                    BEGIN CATCH
                        SET @Msg = N'  WARNING: FK child table statistics update failed'
                                 + CASE WHEN @obfuscate = 1
                                        THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END CATCH
                END

                /*
                #186: The post-rebuild filtered-NCI staleness WARNING was removed here.
                Do NOT reintroduce it. A rebuild does not make filtered index statistics stale:
                creating and dropping a clustered index each rebuild all rowstore NCIs, and a
                rowstore index create/rebuild updates that index's statistics by scanning all
                rows. On ALTER TABLE REBUILD the NCIs are either rebuilt the same way or left
                untouched, in which case the #93 note above already states the correct contract.
                filtered_nci_count remains available as a discovery column. Any future filtered
                statistics advisory must be driven by a measured signal (for example
                sys.dm_db_stats_properties modification_counter / last_updated), never by the
                mere existence of a filtered index. History: #99 -> #163 -> #186.
                */

                /* XE observability: rebuild succeeded with key metrics */
                BEGIN TRY
                    SET @trace_msg = LEFT(N'sp_HeapDoctor: OK ' + @display_full
                        + N' ' + @elapsed_fmt
                        + N' ' + CONVERT(nvarchar(10), @cur_page_count) + N'p'
                        + ISNULL(N' fc=' + CONVERT(nvarchar(15), @cur_fwd_fetch_count), N'')
                        + N' post=' + ISNULL(CONVERT(nvarchar(10), @post_fwd_count), N'?'), 128);
                    EXECUTE sp_trace_generateevent @event_class = 82, @userinfo = @trace_msg;
                END TRY
                BEGIN CATCH
                    /* #113: Surface XE trace errors at debug level */
                    IF @Debug = 1
                    BEGIN
                    SET @Msg = N'  [DEBUG] sp_trace_generateevent failed'
                             + CASE WHEN @obfuscate = 1 THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                    ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END
                END CATCH

                /*
                Live calibration: accumulate throughput data from this rebuild.
                Always tracked (not gated on @EstimateTime) so Summary always has throughput.
                Only counts rebuilds that took > 100ms for rate calc (sub-100ms too noisy).
                */
                SET @rebuild_elapsed_ms = @elapsed_ms; /* reuse from line above (same @start/@end) */

                /* Always count pages rebuilt (not gated on timing threshold) */
                SET @live_pages_rebuilt += @cur_page_count;

                IF @rebuild_elapsed_ms > 100
                BEGIN
                    /* Accumulate timing for rate calculation (sub-100ms too noisy for meaningful rate) */
                    SET @live_elapsed_ms   += @rebuild_elapsed_ms;

                    /* Per-action-type rates for more accurate estimates */
                    IF @action = N'HEAP_REBUILD_ONLINE'
                    BEGIN
                        SET @live_online_pages += @cur_page_count;
                        SET @live_online_ms    += @rebuild_elapsed_ms;
                    END
                    ELSE IF @action = N'HEAP_REBUILD_OFFLINE'
                    BEGIN
                        SET @live_offline_pages += @cur_page_count;
                        SET @live_offline_ms    += @rebuild_elapsed_ms;
                    END
                    ELSE IF @action = N'CI_SWAP_ONLINE'
                    BEGIN
                        SET @live_ciswap_pages += @cur_page_count;
                        SET @live_ciswap_ms    += @rebuild_elapsed_ms;
                    END

                    /* Combined rate uses only timed pages (not @live_pages_rebuilt which includes sub-500ms) */
                    SET @live_pps = CONVERT(float, (@live_online_pages + @live_offline_pages + @live_ciswap_pages))
                                  / NULLIF(@live_elapsed_ms / 1000.0, 0);

                    /* Update remaining target estimates with per-action-type live rates */
                    IF @EstimateTime = 1
                    BEGIN
                        UPDATE #Targets
                        SET est_pages_per_sec = CASE action_chosen
                                WHEN N'HEAP_REBUILD_ONLINE'  THEN COALESCE(
                                    CASE WHEN @live_online_ms > 0 THEN CONVERT(float, @live_online_pages) / (@live_online_ms / 1000.0) END,
                                    @live_pps)
                                WHEN N'HEAP_REBUILD_OFFLINE' THEN COALESCE(
                                    CASE WHEN @live_offline_ms > 0 THEN CONVERT(float, @live_offline_pages) / (@live_offline_ms / 1000.0) END,
                                    @live_pps)
                                WHEN N'CI_SWAP_ONLINE'       THEN COALESCE(
                                    CASE WHEN @live_ciswap_ms > 0 THEN CONVERT(float, @live_ciswap_pages) / (@live_ciswap_ms / 1000.0) END,
                                    @live_pps)
                                ELSE @live_pps
                            END,
                            est_seconds = CEILING(page_count / NULLIF(
                                CASE action_chosen
                                    WHEN N'HEAP_REBUILD_ONLINE'  THEN COALESCE(
                                        CASE WHEN @live_online_ms > 0 THEN CONVERT(float, @live_online_pages) / (@live_online_ms / 1000.0) END,
                                        @live_pps)
                                    WHEN N'HEAP_REBUILD_OFFLINE' THEN COALESCE(
                                        CASE WHEN @live_offline_ms > 0 THEN CONVERT(float, @live_offline_pages) / (@live_offline_ms / 1000.0) END,
                                        @live_pps)
                                    WHEN N'CI_SWAP_ONLINE'       THEN COALESCE(
                                        CASE WHEN @live_ciswap_ms > 0 THEN CONVERT(float, @live_ciswap_pages) / (@live_ciswap_ms / 1000.0) END,
                                        @live_pps)
                                    ELSE @live_pps
                                END, 0))
                        WHERE sort_order > @i;

                        UPDATE #Targets
                        SET est_duration = CASE WHEN est_seconds / 3600 < 10
                                                THEN '0' + CONVERT(varchar(10), est_seconds / 3600)
                                                ELSE CONVERT(varchar(10), est_seconds / 3600)
                                           END + ':'
                                         + RIGHT('00' + CONVERT(varchar(2), (est_seconds % 3600) / 60), 2) + ':'
                                         + RIGHT('00' + CONVERT(varchar(2), est_seconds % 60), 2)
                        WHERE sort_order > @i AND est_seconds IS NOT NULL;

                        /* Compute and display remaining time estimate using per-target estimates */
                        SELECT @remaining_est_sec = SUM(est_seconds) FROM #Targets WHERE sort_order > @i AND est_seconds IS NOT NULL;

                        IF @remaining_est_sec IS NOT NULL AND @remaining_est_sec > 0
                        BEGIN

                            SET @Msg = N'  Live rate: ' + CONVERT(nvarchar(20), CONVERT(integer, @live_pps)) + N' pages/sec'
                                     + N'  |  Remaining: ~'
                                     + CASE WHEN @remaining_est_sec / 3600 < 10
                                            THEN '0' + CONVERT(varchar(10), @remaining_est_sec / 3600)
                                            ELSE CONVERT(varchar(10), @remaining_est_sec / 3600)
                                       END + ':'
                                     + RIGHT('00' + CONVERT(varchar(2), (@remaining_est_sec % 3600) / 60), 2) + ':'
                                     + RIGHT('00' + CONVERT(varchar(2), @remaining_est_sec % 60), 2);
                            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                        END
                    END
                END

                /* #67: Cumulative progress after each successful rebuild */
                SET @Msg = N'  Progress: '
                         + CONVERT(nvarchar(10), @succeeded_cnt + @failed_cnt + @skipped_cnt) + N'/' + CONVERT(nvarchar(10), @TargetCount)
                         + N' (' + CONVERT(nvarchar(10), CONVERT(decimal(5,1), (@succeeded_cnt + @failed_cnt + @skipped_cnt) * 100.0 / NULLIF(@TargetCount, 0))) + N'%%)'
                         + N'  |  Pages rebuilt: ' + CONVERT(nvarchar(20), @live_pages_rebuilt)
                         + CASE WHEN @live_pps IS NOT NULL
                                THEN N'  |  Avg: ' + CONVERT(nvarchar(20), CONVERT(integer, @live_pps)) + N' pages/sec'
                                ELSE N'' END;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                /*
                Log success to CommandLog
                */
                IF @commandlog_exists = 1
                BEGIN
                    SET @extended_info = (
                        SELECT
                            @Version AS Version,
                            @cur_page_count AS PageCount,
                            CONVERT(decimal(18,2), @cur_page_count) / 128.0 AS SizeMB,
                            @cur_fwd_count AS ForwardedRecords,
                            @cur_fwd_pct AS ForwardedPct,
                            @cur_fwd_fetch_count AS ForwardedFetchCount,
                            @cur_page_space_pct AS AvgPageSpacePct,
                            @cur_frag_pct AS AvgFragPct,
                            @cur_ghost_count AS GhostRecordCount,
                            @cur_cpu_ms AS TotalCpuMs,
                            @post_fwd_count AS PostRebuildForwardedRecords,
                            @ScanMode AS RequestedPostRebuildScanMode,
                            @elapsed_ms AS DurationMs,
                            CASE WHEN @elapsed_ms > 100
                                 THEN CONVERT(integer, CONVERT(float, @cur_page_count) / (@elapsed_ms / 1000.0))
                            END AS ActualPagesPerSec,
                            @cur_qs_snapshot_utc AS QsSnapshotTimeUtc,
                            @cur_qs_logical_reads AS QsTotalLogicalReads,
                            @cur_qs_physical_reads AS QsTotalPhysicalReads,
                            @cur_qs_duration_ms AS QsTotalDurationMs,
                            @cur_qs_executions AS QsTotalExecutions,
                            @cur_qs_plan_count AS QsPlanCount,
                            @cur_qs_query_count AS QsQueryCount,
                            @cur_qs_query_hashes AS QsQueryHashes,
                            @cur_usage_hint AS UsageHint,
                            @cur_ranking_score AS RankingScore,
                            @cur_replication_hint AS ReplicationHint,
                            @cur_lock_escalation AS LockEscalation,
                            @cur_record_count AS RecordCount,
                            @cur_nci_count AS NciCount,
                            @cur_est_seconds AS EstSeconds,
                            @cur_days_since_rebuild AS DaysSinceLastRebuild,
                            @RunID AS RunID
                        FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                    );

                    INSERT INTO dbo.CommandLog
                        (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                         Command, CommandType,
                         StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                    VALUES
                        (CASE WHEN @obfuscate = 1 THEN @pseudo_db     ELSE @db     END,
                         CASE WHEN @obfuscate = 1 THEN @pseudo_schema ELSE @schema END,
                         CASE WHEN @obfuscate = 1 THEN @pseudo_tbl    ELSE @tbl    END,
                         N'U',
                         CASE WHEN @obfuscate = 1 THEN @pseudo_cur_index_name ELSE @cur_index_name END,
                         0,
                         CASE WHEN @obfuscate = 1 THEN @pseudo_cmd ELSE @cmd END, @action,
                         @start, @end, 0, NULL, @extended_info);
                    SET @target_success_log_id = CONVERT(integer, SCOPE_IDENTITY());
                END

                /* #84: Re-enable SYSTEM_VERSIONING after successful temporal history rebuild */
                IF @cur_is_temporal_history = 1 AND @cur_temporal_parent_schema IS NOT NULL
                BEGIN
                    BEGIN TRY
                        EXECUTE sys.sp_executesql @versioning_reenable_ddl;
                        SET @Msg = N'  Re-enabled SYSTEM_VERSIONING on '
                                 + CASE WHEN @obfuscate = 1
                                        THEN QUOTENAME(@pseudo_db) + N'.'
                                           + QUOTENAME(N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)) + N'.'
                                           + QUOTENAME(N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8))
                                        ELSE QUOTENAME(@db) + N'.' + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table) END
                                 + N'.';
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                        /* #141: Clear breadcrumb - versioning successfully restored */
                        IF @versioning_log_id IS NOT NULL AND @commandlog_exists = 1
                            UPDATE dbo.CommandLog SET EndTime = SYSDATETIME(), ErrorNumber = 0
                            WHERE ID = @versioning_log_id;
                    END TRY
                    BEGIN CATCH
                        SET @versioning_reenable_failed = 1;
                        SET @Msg = N'  CRITICAL: Failed to re-enable SYSTEM_VERSIONING on '
                                 + CASE WHEN @obfuscate = 1
                                        THEN QUOTENAME(@pseudo_db) + N'.'
                                           + QUOTENAME(N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)) + N'.'
                                           + QUOTENAME(N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8))
                                        ELSE QUOTENAME(@db) + N'.' + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table) END
                                 + CASE WHEN @obfuscate = 1
                                        THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END
                                 + N'. MANUAL RE-ENABLE REQUIRED. Skipping remaining targets in ['
                                 + CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END + N'].';
                        /* Skip remaining targets in this database - temporal table is in unsafe state */
                        UPDATE #Targets SET sort_order = -1
                        WHERE database_name = @db AND sort_order > @i;
                        RAISERROR(@Msg, 16, 1) WITH NOWAIT;
                    END CATCH
                END

                SET @succeeded_cnt += 1;
            END TRY
            BEGIN CATCH
                SET @end = SYSDATETIME();
                SET @elapsed_ms = DATEDIFF(MILLISECOND, @start, @end);
                SET @elapsed_fmt = CASE WHEN @elapsed_ms < 1000
                    THEN CONVERT(nvarchar(10), CONVERT(decimal(5,1), @elapsed_ms) / 1000) + N's'
                    ELSE CONVERT(nvarchar(10), @elapsed_ms / 1000) + N's'
                END;

                SET @err_number = CASE WHEN @ci_drop_failed = 1
                                             THEN COALESCE(@ci_drop_error_number, ERROR_NUMBER())
                                       ELSE ERROR_NUMBER() END;
                SET @err_message = CASE WHEN @versioning_reenable_failed = 1 AND @obfuscate = 1
                                             THEN N'SYSTEM_VERSIONING_REENABLE_FAILED (SQL error '
                                                  + CONVERT(nvarchar(10), @err_number) + N'). Manual re-enable required.'
                                        WHEN @versioning_reenable_failed = 1
                                             THEN N'SYSTEM_VERSIONING_REENABLE_FAILED: ' + LEFT(ERROR_MESSAGE(), 1000)
                                        WHEN @ci_drop_failed = 1
                                             THEN COALESCE(@ci_drop_error_message, N'CI swap drop failed.')
                                       WHEN @obfuscate = 1
                                             THEN N'Heap rebuild failed (SQL error ' + CONVERT(nvarchar(10), @err_number) + N').'
                                       ELSE ERROR_MESSAGE() END;

                /* Restore lock timeout (prefix ran but suffix did not due to error) */
                IF @LockTimeoutMs IS NOT NULL
                    EXECUTE sys.sp_executesql @LockSuffix;

                UPDATE #ExecLog
                  SET end_time = @end,
                      succeeded = 0,
                      error_number = @err_number,
                      error_message = @err_message,
                      recovery_required = CASE WHEN @ci_drop_failed = 1 THEN 1 ELSE recovery_required END
                WHERE target_id = @tid;

                SET @Msg = N'  FAILED (' + @elapsed_fmt + N'): '
                         + N'Error ' + CONVERT(nvarchar(10), @err_number) + N' - '
                         + LEFT(@err_message, 300);
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                /* XE observability: rebuild failed */
                BEGIN TRY
                    SET @trace_msg = LEFT(N'sp_HeapDoctor: FAILED '
                        + CASE WHEN @obfuscate = 1
                               THEN QUOTENAME(@pseudo_db) + N'.' + QUOTENAME(@pseudo_schema) + N'.' + QUOTENAME(@pseudo_tbl)
                               ELSE @full END
                        + N' E' + CONVERT(nvarchar(10), @err_number), 128);
                    EXECUTE sp_trace_generateevent @event_class = 82, @userinfo = @trace_msg;
                END TRY
                BEGIN CATCH
                    /* #113: Surface XE trace errors at debug level */
                    IF @Debug = 1
                    BEGIN
                        SET @Msg = N'  [DEBUG] sp_trace_generateevent failed'
                                 + CASE WHEN @obfuscate = 1 THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END;
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                    END
                END CATCH

                SET @failed_cnt += 1;

                /*
                Log failure to CommandLog
                */
                IF @commandlog_exists = 1
                BEGIN
                    IF @versioning_reenable_failed = 1 AND @target_success_log_id IS NOT NULL
                    BEGIN
                        UPDATE dbo.CommandLog
                        SET EndTime = @end,
                            ErrorNumber = @err_number,
                            ErrorMessage = @err_message
                        WHERE ID = @target_success_log_id;
                    END
                    ELSE
                    BEGIN
                        SET @extended_info = (
                            SELECT
                                @Version AS Version,
                                @cur_page_count AS PageCount,
                                CONVERT(decimal(18,2), @cur_page_count) / 128.0 AS SizeMB,
                                @cur_fwd_count AS ForwardedRecords,
                                @cur_fwd_pct AS ForwardedPct,
                                @cur_fwd_fetch_count AS ForwardedFetchCount,
                                @cur_page_space_pct AS AvgPageSpacePct,
                                @cur_frag_pct AS AvgFragPct,
                                @cur_ghost_count AS GhostRecordCount,
                                @cur_cpu_ms AS TotalCpuMs,
                                @elapsed_ms AS DurationMs,
                                @cur_qs_snapshot_utc AS QsSnapshotTimeUtc,
                                @cur_qs_logical_reads AS QsTotalLogicalReads,
                                @cur_qs_physical_reads AS QsTotalPhysicalReads,
                                @cur_qs_duration_ms AS QsTotalDurationMs,
                                @cur_qs_executions AS QsTotalExecutions,
                                @cur_qs_plan_count AS QsPlanCount,
                                @cur_qs_query_count AS QsQueryCount,
                                @cur_qs_query_hashes AS QsQueryHashes,
                                @cur_usage_hint AS UsageHint,
                                @cur_ranking_score AS RankingScore,
                                @cur_replication_hint AS ReplicationHint,
                                @cur_lock_escalation AS LockEscalation,
                                @cur_record_count AS RecordCount,
                                @cur_nci_count AS NciCount,
                                @cur_est_seconds AS EstSeconds,
                                @cur_days_since_rebuild AS DaysSinceLastRebuild,
                                @RunID AS RunID
                            FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                        );

                        INSERT INTO dbo.CommandLog
                            (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                             Command, CommandType,
                             StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                        VALUES
                            (CASE WHEN @obfuscate = 1 THEN @pseudo_db     ELSE @db     END,
                             CASE WHEN @obfuscate = 1 THEN @pseudo_schema ELSE @schema END,
                             CASE WHEN @obfuscate = 1 THEN @pseudo_tbl    ELSE @tbl    END,
                             N'U',
                             CASE WHEN @obfuscate = 1 THEN @pseudo_cur_index_name ELSE @cur_index_name END,
                             0,
                             CASE WHEN @obfuscate = 1 THEN @pseudo_cmd ELSE @cmd END, @action,
                             @start, @end, @err_number, @err_message, @extended_info);
                    END
                END

                /* #84: Re-enable SYSTEM_VERSIONING after failed temporal history rebuild */
                IF @cur_is_temporal_history = 1
                   AND @cur_temporal_parent_schema IS NOT NULL
                   AND @versioning_reenable_failed = 0
                BEGIN
                    BEGIN TRY
                        EXECUTE sys.sp_executesql @versioning_reenable_ddl;
                        SET @Msg = N'  Re-enabled SYSTEM_VERSIONING on '
                                 + CASE WHEN @obfuscate = 1
                                        THEN QUOTENAME(@pseudo_db) + N'.'
                                           + QUOTENAME(N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)) + N'.'
                                           + QUOTENAME(N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8))
                                        ELSE QUOTENAME(@db) + N'.' + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table) END
                                 + N' (rebuild failed, but versioning restored).';
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;

                        /* #141: Clear breadcrumb - versioning successfully restored */
                        IF @versioning_log_id IS NOT NULL AND @commandlog_exists = 1
                            UPDATE dbo.CommandLog SET EndTime = SYSDATETIME(), ErrorNumber = 0
                            WHERE ID = @versioning_log_id;
                    END TRY
                    BEGIN CATCH
                        SET @Msg = N'  CRITICAL: Failed to re-enable SYSTEM_VERSIONING on '
                                 + CASE WHEN @obfuscate = 1
                                        THEN QUOTENAME(@pseudo_db) + N'.'
                                           + QUOTENAME(N'S_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_schema), 2), 8)) + N'.'
                                           + QUOTENAME(N'T_' + LEFT(CONVERT(nvarchar(64), HASHBYTES
                                               (N'SHA2_256', @passphrase + @cur_temporal_parent_table), 2), 8))
                                        ELSE QUOTENAME(@db) + N'.' + QUOTENAME(@cur_temporal_parent_schema) + N'.' + QUOTENAME(@cur_temporal_parent_table) END
                                 + CASE WHEN @obfuscate = 1
                                        THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END
                                 + N'. MANUAL RE-ENABLE REQUIRED. Skipping remaining targets in ['
                                 + CASE WHEN @obfuscate = 1 THEN @pseudo_db ELSE @db END + N'].';
                        /* The rebuild already failed.  Continue to the safety stop and final outcome. */
                        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
                        /* Do NOT increment @failed_cnt here - outer CATCH already counted this rebuild as failed */
                        /* Skip remaining targets in this database - temporal table is in unsafe state */
                        UPDATE #Targets SET sort_order = -1
                        WHERE database_name = @db AND sort_order > @i;
                    END CATCH
                END
            END CATCH;

            /* Parallel mode: mark queue row complete (success or failure) so workers won't re-claim it. */
            IF @HeapsInParallel = N'Y'
            BEGIN
                UPDATE qhr
                SET qhr.TableEndTime = SYSDATETIME(),
                    qhr.Status = CASE
                                     WHEN EXISTS (SELECT 1 FROM #ExecLog el WHERE el.target_id = @tid AND el.recovery_required = 1)
                                         THEN N'RECOVERY_REQUIRED'
                                     WHEN EXISTS (SELECT 1 FROM #ExecLog el WHERE el.target_id = @tid AND el.succeeded = 1)
                                         THEN N'SUCCEEDED'
                                     WHEN EXISTS (SELECT 1 FROM #ExecLog el WHERE el.target_id = @tid AND el.succeeded = 0 AND el.error_number IS NOT NULL)
                                         THEN N'FAILED'
                                     ELSE N'SKIPPED'
                                 END,
                    qhr.ErrorMessage = LEFT((SELECT TOP (1) error_message FROM #ExecLog el WHERE el.target_id = @tid ORDER BY el.start_time DESC), 2000)
                FROM dbo.QueueHeapRebuild AS qhr
                WHERE qhr.QueueID     = @queue_id
                  AND qhr.DatabaseName = @db
                  AND qhr.SchemaName   = @schema
                  AND qhr.TableName    = @tbl;
            END
        END

        /*
        #225: materialize unattempted database-stop targets before deriving
        the durable events and final skipped count from #ExecLog.
        */
        DECLARE @database_stop_remaining integer = 0;
        SELECT @database_stop_remaining = COUNT_BIG(*)
        FROM #Targets AS t
        WHERE t.sort_order = -1
          AND NOT EXISTS (SELECT 1 FROM #ExecLog AS el WHERE el.target_id = t.target_id);

        IF @database_stop_remaining > 0
        BEGIN
            INSERT INTO #ExecLog
                (target_id, database_name, full_name, action, start_time, end_time,
                 succeeded, error_number, error_message, recovery_required)
            SELECT
                t.target_id,
                CASE WHEN @obfuscate = 1 THEN t.pseudo_database_name ELSE t.database_name END,
                CASE WHEN @obfuscate = 1
                     THEN QUOTENAME(t.pseudo_database_name) + N'.' + QUOTENAME(t.pseudo_schema_name) + N'.' + QUOTENAME(t.pseudo_table_name)
                     ELSE QUOTENAME(t.database_name) + N'.' + QUOTENAME(t.schema_name) + N'.' + QUOTENAME(t.table_name) END,
                t.action_chosen,
                SYSDATETIME(),
                SYSDATETIME(),
                NULL,
                NULL,
                N'SKIPPED: DATABASE_STOP_REMAINDER (a prior database-level safety condition stopped this scan).',
                0
            FROM #Targets AS t
            WHERE t.sort_order = -1
              AND NOT EXISTS (SELECT 1 FROM #ExecLog AS el WHERE el.target_id = t.target_id);

            SET @skipped_cnt += @database_stop_remaining;

            IF @LogToTable = N'Y' AND @commandlog_exists = 1
            BEGIN
                INSERT INTO dbo.CommandLog
                    (DatabaseName, SchemaName, ObjectName, ObjectType, IndexName, IndexType,
                     Command, CommandType, StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                SELECT
                    el.database_name,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_schema_name ELSE t.schema_name END,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_table_name ELSE t.table_name END,
                    N'U',
                    CASE WHEN t.action_chosen = 'CI_SWAP_ONLINE'
                         THEN N'CX__Temp__' + LEFT(CASE WHEN @obfuscate = 1 THEN t.pseudo_table_name ELSE t.table_name END, 108)
                         ELSE NULL END,
                    0,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_command_text ELSE t.command_text END,
                    el.action,
                    el.start_time,
                    el.end_time,
                    NULL,
                    el.error_message,
                    (
                        SELECT @Version AS Version, @RunID AS RunID, el.target_id AS TargetId
                        FOR XML RAW(N'ExtendedInfo'), ELEMENTS
                    )
                FROM #ExecLog AS el
                JOIN #Targets AS t ON t.target_id = el.target_id
                WHERE el.error_message = N'SKIPPED: DATABASE_STOP_REMAINDER (a prior database-level safety condition stopped this scan).';
            END
        END

        /*
        #187: durable per-target disposition stream.

        Emitted here, once, from #ExecLog -- deliberately NOT at each disposition
        branch. #ExecLog already holds exactly one row per disposed target (skip
        branches insert a terminal row; the rebuild path inserts a started row and
        updates it), so driving the stream from it makes "exactly one terminal
        event per target" structural rather than something tests must police, and
        it covers every early-CONTINUE path for free.

        CommandLog has no target_id column, so identity lives in ExtendedInfo. That
        is only acceptable if the shape is rigid: RunID and TargetId sit at the SAME
        fixed path in EVERY event row, with branch-specific detail confined under
        <Detail> so it can never collide with the fixed fields.
        tools/sp_HeapDoctor_TargetEvents.sql shreds these into a relational view.

        Names come from #ExecLog, which already stores pseudonymised values when
        @ObfuscateKey is set, so the stream inherits obfuscation.

        Outcome mapping:
            recovery_required = 1                 -> RECOVERY_REQUIRED
            succeeded = 1                           -> SUCCEEDED
            succeeded = 0                           -> FAILED
            succeeded IS NULL                       -> SKIPPED
        */
        IF @LogToTable = N'Y' AND @commandlog_exists = 1 AND EXISTS (SELECT 1 FROM #ExecLog)
        BEGIN
            BEGIN TRY
                INSERT INTO dbo.CommandLog
                    (DatabaseName, SchemaName, ObjectName, ObjectType, IndexType,
                     Command, CommandType, StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                SELECT
                    el.database_name,
                    /* #187: identify the object like every other durable row does */
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_schema_name ELSE t.schema_name END,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_table_name  ELSE t.table_name  END,
                    N'U',
                    0,
                    N'Target disposition for target_id ' + CONVERT(nvarchar(20), el.target_id),
                    N'HEAP_TARGET_EVENT',
                    el.start_time,
                    ISNULL(el.end_time, el.start_time),
                    el.error_number,
                    el.error_message,
                    (
                        SELECT
                            @Version                           AS Version,
                            @RunID                             AS RunID,
                            el.target_id                       AS TargetId,
                            ISNULL(el.end_time, el.start_time) AS EventTime,
                            N'TARGET_DISPOSITION'              AS EventCode,
                            CONVERT(bit, 1)                    AS IsTerminalEvent,
                            CASE WHEN el.recovery_required = 1 THEN N'RECOVERY_REQUIRED'
                                 WHEN el.succeeded IS NULL     THEN N'SKIPPED'
                                 WHEN el.succeeded = 0         THEN N'FAILED'
                                 ELSE N'SUCCEEDED' END         AS OutcomeCode,
                            ISNULL(el.error_message, N'')      AS MessageText,
                            @@SPID                             AS SessionId,
                            (
                                SELECT
                                    el.action            AS ActionExecuted,
                                    el.error_number      AS ErrorNumber,
                                    el.recovery_required AS RecoveryRequired
                                FOR XML PATH(N'Detail'), TYPE
                            )
                        FOR XML PATH(N'TargetEvent'), TYPE
                    )
                FROM #ExecLog AS el
                LEFT JOIN #Targets AS t ON t.target_id = el.target_id;

                /*
                Non-terminal event: the action actually executed differs from the
                action chosen at discovery (a LOB column appeared, or the key-source
                NCI was disabled). The durable discovery row still records the
                original, so without this the change is unrecoverable.
                */
                INSERT INTO dbo.CommandLog
                    (DatabaseName, SchemaName, ObjectName, ObjectType, IndexType,
                     Command, CommandType, StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
                SELECT
                    el.database_name,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_schema_name ELSE t.schema_name END,
                    CASE WHEN @obfuscate = 1 THEN t.pseudo_table_name  ELSE t.table_name  END,
                    N'U', 0,
                    N'Action changed for target_id ' + CONVERT(nvarchar(20), el.target_id),
                    N'HEAP_TARGET_EVENT',
                    el.start_time, ISNULL(el.end_time, el.start_time), NULL, NULL,
                    (
                        SELECT
                            @Version          AS Version,
                            @RunID            AS RunID,
                            el.target_id      AS TargetId,
                            el.start_time     AS EventTime,
                            N'ACTION_CHANGED' AS EventCode,
                            CONVERT(bit, 0)   AS IsTerminalEvent,
                            N'ACTION_CHANGED' AS OutcomeCode,
                            N'Action changed after discovery.' AS MessageText,
                            @@SPID            AS SessionId,
                            (
                                SELECT t.action_chosen AS ActionAtDiscovery,
                                       el.action       AS ActionExecuted
                                FOR XML PATH(N'Detail'), TYPE
                            )
                        FOR XML PATH(N'TargetEvent'), TYPE
                    )
                FROM #ExecLog AS el
                JOIN #Targets AS t ON t.target_id = el.target_id
                WHERE t.action_chosen <> el.action;
            END TRY
            BEGIN CATCH
                /* Never let the event stream break a run that otherwise succeeded. */
                SET @Msg = N'WARNING: Could not write target disposition events: ' + LEFT(ERROR_MESSAGE(), 400);
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END CATCH
        END

        /*
        Summary
        */
        RAISERROR(N'', 10, 1) WITH NOWAIT;
        RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;
        SET @Msg = N' Done. Succeeded: ' + CONVERT(nvarchar(10), @succeeded_cnt)
                 + N'  Failed: ' + CONVERT(nvarchar(10), @failed_cnt)
                 + N'  Skipped: ' + CONVERT(nvarchar(10), @skipped_cnt)
                 + CASE WHEN @discovery_errors > 0
                        THEN N'  ScanErrors: ' + CONVERT(nvarchar(10), @discovery_errors)
                        ELSE N'' END
                 + N'  Elapsed: ' + CONVERT(nvarchar(10), DATEDIFF(SECOND, @RunStart, SYSDATETIME())) + N's'
                 + CASE WHEN @live_pps IS NOT NULL
                        THEN N'  AvgRate: ' + CONVERT(nvarchar(20), CONVERT(integer, @live_pps)) + N' pages/sec'
                        ELSE N'' END;
        RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        RAISERROR(N'===============================================================================', 10, 1) WITH NOWAIT;

        /* XE observability: run complete */
        BEGIN TRY
            SET @trace_msg = LEFT(N'sp_HeapDoctor: Done S=' + CONVERT(nvarchar(10), @succeeded_cnt)
                + N' F=' + CONVERT(nvarchar(10), @failed_cnt)
                + N' K=' + CONVERT(nvarchar(10), @skipped_cnt)
                + N' ' + CONVERT(nvarchar(10), DATEDIFF(SECOND, @RunStart, SYSDATETIME())) + N's', 128);
            EXECUTE sp_trace_generateevent @event_class = 82, @userinfo = @trace_msg;
        END TRY
        BEGIN CATCH
            /* #113: Surface XE trace errors at debug level */
            IF @Debug = 1
            BEGIN
                        SET @Msg = N'  [DEBUG] sp_trace_generateevent failed'
                                 + CASE WHEN @obfuscate = 1 THEN N' (SQL error ' + CONVERT(nvarchar(10), ERROR_NUMBER()) + N').'
                                        ELSE N': ' + LEFT(ERROR_MESSAGE(), 500) END;
                RAISERROR(@Msg, 10, 1) WITH NOWAIT;
            END
        END CATCH

        /*
        Log run END to CommandLog
        */
        IF @commandlog_exists = 1
        BEGIN
            INSERT INTO dbo.CommandLog
                (DatabaseName, SchemaName, ObjectName, ObjectType, Command, CommandType,
                 StartTime, EndTime, ErrorNumber, ErrorMessage, ExtendedInfo)
            VALUES
            (
                CASE WHEN @obfuscate = 1 THEN @obfuscated_database_name ELSE ISNULL(@Databases, DB_NAME()) END,
                N'dbo',
                N'sp_HeapDoctor',
                N'P',
                CASE WHEN @obfuscate = 1 THEN @logged_invocation_command ELSE @invocation_command END,
                N'HEAP_REBUILD_END',
                @start_time,
                SYSDATETIME(),
                0,
                NULL,
                (
                    SELECT
                        @Version AS Version,
                        @succeeded_cnt AS Succeeded,
                        @failed_cnt AS Failed,
                        @skipped_cnt AS Skipped,
                        @discovery_errors AS ScanErrors,
                        @TargetCount AS TotalTargets,
                        DATEDIFF(SECOND, @RunStart, SYSDATETIME()) AS ElapsedSeconds,
                        /*
                        #203: StopReason enum. DISCOVERY_BLOCKED is evaluated
                        before the generic scan-error value because a blocked
                        scan means the target list is a SUBSET -- a different
                        claim from "a database errored", and the one a consumer
                        must not read as a complete run.
                        */
                        CASE
                            WHEN @failed_cnt > 0
                                THEN N'COMPLETED_WITH_ERRORS'
                            WHEN @discovery_blocked > 0
                                THEN N'DISCOVERY_BLOCKED'
                            WHEN @discovery_errors > 0
                                THEN N'COMPLETED_WITH_SCAN_ERRORS'
                            WHEN @heaps_filtered > 0
                                THEN N'COMPLETED_WITH_FILTERED_HEAPS'
                            WHEN @skipped_cnt > 0
                                THEN N'COMPLETED_WITH_SKIPS'
                            ELSE N'SUCCESS'
                        END AS StopReason,
                        @live_pages_rebuilt AS TotalPagesRebuilt,
                        CONVERT(integer, @live_pps) AS AvgPagesPerSec,
                        @RunID AS RunID
                    FOR XML RAW(N'Summary'), ELEMENTS
                )
            );
        END

        SELECT * FROM #ExecLog ORDER BY start_time, target_id;
    END

/*#endregion 21-EXECUTION */

/*#region 22-CLEANUP /* Output parameters, sp_releaseapplock, RETURN */ */
    /* Populate output parameters for automation */
    SET @TargetsFound = @TargetCount;
    IF @PlanOnly = 0
    BEGIN
        SET @Succeeded = @succeeded_cnt;
        SET @Failed = @failed_cnt;
        SET @Skipped = @skipped_cnt;
    END
    ELSE
    BEGIN
        /*
        #204: plan-only runs used to leave these three NULL. Nothing executed, so
        zero is the honest answer; NULL made "planned, executed nothing" look the
        same as "never ran".
        */
        SET @Succeeded = 0;
        SET @Failed    = 0;
        SET @Skipped   = 0;

        /*
        The counters themselves are DECLAREd inside the IF @PlanOnly = 0 block.
        T-SQL scopes DECLARE to the batch but runs the initialiser only when the
        block executes, so in plan-only they are NULL here -- and NULL > 0 is
        UNKNOWN, which would silently disable the WARNING arm of the verdict.
        */
        SET @succeeded_cnt = 0;
        SET @failed_cnt    = 0;
        SET @skipped_cnt   = 0;
    END

    /*
    #201: report dead-worker recovery, and anything still stranded.

    Reclaiming silently would trade one invisible failure for another: the
    operator would never learn that a worker died. A row still stranded at the
    end belongs to a session that was alive when we looked, so it is reported
    rather than seized.
    */
    IF @HeapsInParallel = N'Y'
    BEGIN
        IF @stranded_reclaimed > 0
        BEGIN
            SET @Msg = N'NOTE: recovered ' + CONVERT(nvarchar(10), @stranded_reclaimed)
                     + N' queue row(s) abandoned by dead worker(s). Investigate why those sessions ended.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END

        DECLARE @still_stranded integer = 0;

        SELECT @still_stranded = COUNT_BIG(*)
        FROM   dbo.QueueHeapRebuild AS qhr
        WHERE  qhr.QueueID = @queue_id
          AND  qhr.TableStartTime IS NOT NULL
          AND  qhr.TableEndTime IS NULL;

        IF @still_stranded > 0
        BEGIN
            SET @Msg = N'WARNING: ' + CONVERT(nvarchar(10), @still_stranded)
                     + N' queue row(s) are claimed but unfinished. Their sessions were alive when checked,'
                     + N' so they were left alone. If a worker has since died, re-run to reclaim them.';
            RAISERROR(@Msg, 10, 1) WITH NOWAIT;
        END
    END

    /*
    #203: the run verdict.

    @Failed on its own is not a verdict. Every one of these leaves it at 0 while
    the run is materially incomplete:

      - discovery was blocked on a locked database (#199)
      - heaps were dropped by @MinForwardedPct, so the target list is a subset (#198)
      - a CI swap succeeded but its DROP failed, leaving a table CLUSTERED and
        needing manual remediation (#187) -- which even advances the success count

    Priority is ERROR > WARNING > SUCCESS, and the message names the most severe
    condition rather than the first one found.
    */
    DECLARE @recovery_cnt bigint = 0;

    IF OBJECT_ID(N'tempdb..#ExecLog') IS NOT NULL
        SELECT @recovery_cnt = COUNT_BIG(*)
        FROM   #ExecLog AS el
        WHERE  el.recovery_required = 1;

    IF @failed_cnt > 0 OR @recovery_cnt > 0
    BEGIN
        SET @Status = 'ERROR';
        SET @StatusMessage = CASE WHEN @recovery_cnt > 0
                                  THEN CONVERT(nvarchar(10), @recovery_cnt)
                                     + N' target(s) need MANUAL RECOVERY (CI swap left the table clustered). '
                                  ELSE N'' END
                           + CONVERT(nvarchar(10), @failed_cnt) + N' rebuild(s) failed.';
    END
    ELSE IF @discovery_blocked > 0 OR @discovery_errors > 0 OR @skipped_cnt > 0 OR @heaps_filtered > 0 OR @scans_truncated > 0
    BEGIN
        SET @Status = 'WARNING';
        SET @StatusMessage = N'Run incomplete: '
            + CASE
                  WHEN @discovery_blocked > 0
                      THEN CONVERT(nvarchar(10), @discovery_blocked) + N' database(s) not scanned (locked); '
                  ELSE N''
              END
            + CASE
                  WHEN @discovery_errors > @discovery_blocked
                      THEN CONVERT(nvarchar(10), @discovery_errors - @discovery_blocked) + N' database(s) errored; '
                  ELSE N''
              END
            + CASE
                  WHEN @skipped_cnt > 0
                      THEN CONVERT(nvarchar(10), @skipped_cnt) + N' target(s) skipped; '
                  ELSE N''
              END
            + CASE
                  WHEN @heaps_filtered > 0
                      THEN CONVERT(nvarchar(10), @heaps_filtered) + N' heap(s) below @MinForwardedPct; '
                  ELSE N''
              END
            + CASE
                  WHEN @scans_truncated > 0
                      THEN CONVERT(nvarchar(10), @scans_truncated) + N' database(s) scanned only partially (@MaxRunSeconds); '
                  ELSE N''
              END
            + N'results are a subset.';
    END
    ELSE
    BEGIN
        SET @Status = 'SUCCESS';
        SET @StatusMessage = N'Completed. ' + CONVERT(nvarchar(10), @TargetCount) + N' target(s) found'
            + CASE WHEN @PlanOnly = 0 THEN N', ' + CONVERT(nvarchar(10), @succeeded_cnt) + N' rebuilt.' ELSE N' (plan only).' END;
    END

    SET @Msg = N'Status: ' + @Status + N' - ' + @StatusMessage;
    RAISERROR(@Msg, 10, 1) WITH NOWAIT;

    END TRY
    BEGIN CATCH
        IF @lock_result >= 0
            EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor', @LockOwner = N'Session';
        ;THROW;
    END CATCH;

    IF @lock_result >= 0
        EXECUTE sys.sp_releaseapplock @Resource = N'sp_HeapDoctor', @LockOwner = N'Session';

    /* Return non-zero so SQL Agent jobs see failure */
    IF @failed_cnt > 0
        RETURN 1;
END
GO

/*
Installed in master, the procedure must be marked as a system object, or its catalog
lookups resolve to master instead of the caller's database.  Marking needs sysadmin.
Amazon RDS never grants sysadmin, and there the procedure is installed in a user
database, where marking serves no purpose.  Calling it there would fail the install
with error 229 after the procedure was already created.
*/
IF IS_SRVROLEMEMBER(N'sysadmin') = 1
    EXECUTE sys.sp_MS_marksystemobject N'sp_HeapDoctor';
GO
/*#endregion 22-CLEANUP */
