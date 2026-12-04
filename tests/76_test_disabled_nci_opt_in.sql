/* #239: Discovery, obfuscated serial default, and explicit CI-swap opt-in. */
USE HeapDoctorTest;
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;

CREATE TABLE dbo.HD239OptIn (id integer NOT NULL, group_id integer NOT NULL, payload varchar(3000) NOT NULL);
CREATE UNIQUE INDEX UX_HD239OptIn ON dbo.HD239OptIn(id);
CREATE INDEX IX_HD239OptIn_Group ON dbo.HD239OptIn(group_id);
;WITH N AS (SELECT TOP (80) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects)
INSERT INTO dbo.HD239OptIn SELECT n, n % 5, REPLICATE('a', 2500) FROM N;
ALTER INDEX IX_HD239OptIn_Group ON dbo.HD239OptIn DISABLE;

DECLARE @log_floor integer = ISNULL((SELECT MAX(ID) FROM dbo.CommandLog), 0);
SELECT TOP (0) * INTO #Plan FROM dbo.ResultsTemplate;
INSERT INTO #Plan
EXEC dbo.sp_HeapDoctor
    @Databases = N'HeapDoctorTest', @Tables = N'dbo.HD239OptIn', @PlanOnly = 1,
    @CpuSource = N'NONE', @MinPages = 0, @IncludeHealthyHeaps = 1, @AllowCiSwap = 1,
    @PreferCiSwap = 1, @OnlinePreference = N'ON', @LogToTable = N'Y';

DECLARE @plan_id uniqueidentifier;
SELECT TOP (1) @plan_id = ExtendedInfo.value('(/ScanSummary/RunID)[1]', 'uniqueidentifier')
FROM dbo.CommandLog WHERE ID > @log_floor AND CommandType = N'HEAP_SCAN_SUMMARY' ORDER BY ID DESC;

IF @plan_id IS NOT NULL
   AND EXISTS (SELECT 1 FROM #Plan WHERE table_name = N'HD239OptIn'
               AND action_chosen = N'CI_SWAP_ONLINE' AND key_source_index = N'UX_HD239OptIn')
   AND EXISTS (SELECT 1 FROM dbo.CommandLog
               WHERE ID > @log_floor AND DatabaseName = N'HeapDoctorTest'
                 AND SchemaName = N'dbo' AND ObjectName = N'HD239OptIn'
                 AND CommandType = N'HEAP_DISABLED_INDEX_DISCOVERY'
                 AND ErrorMessage = N'WARNING: DISABLED_INDEX_PRESENT'
                 AND ExtendedInfo.value('(/ExtendedInfo/RunID)[1]', 'uniqueidentifier') = @plan_id
                 AND ExtendedInfo.value('(/ExtendedInfo/DisabledIndexes)[1]', 'int') = 1)
   AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.HD239OptIn')
               AND name = N'IX_HD239OptIn_Group' AND is_disabled = 1)
    RAISERROR(N'PASS 76A: discovery recorded the disabled index against its plan RunID and preserved the target.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 76A: discovery did not report and preserve the target and disabled index.', 10, 1) WITH NOWAIT;

DECLARE @masked_run_id uniqueidentifier, @masked_skipped integer, @masked_status varchar(10);
SET @log_floor = ISNULL((SELECT MAX(ID) FROM dbo.CommandLog), 0);
EXEC dbo.sp_HeapDoctor
    @Databases = N'HeapDoctorTest', @Tables = N'dbo.HD239OptIn', @PlanOnly = 0,
    @CpuSource = N'NONE', @MinPages = 0, @IncludeHealthyHeaps = 1, @AllowCiSwap = 1,
    @PreferCiSwap = 1, @OnlinePreference = N'ON', @LogToTable = N'Y',
    @ObfuscateKey = N'fixture passphrase', @ObfuscateSeed = N'disabled-index-test',
    @AllowDisabledIndexRebuild = NULL, @Skipped = @masked_skipped OUTPUT, @Status = @masked_status OUTPUT;

SELECT TOP (1) @masked_run_id = ExtendedInfo.value('(/Parameters/RunID)[1]', 'uniqueidentifier')
FROM dbo.CommandLog WHERE ID > @log_floor AND CommandType = N'HEAP_REBUILD_START' ORDER BY ID DESC;

IF @masked_skipped = 1 AND @masked_status = 'WARNING'
   AND EXISTS
   (
       SELECT 1
       FROM dbo.CommandLog AS discovery
       INNER JOIN dbo.CommandLog AS execution
           ON discovery.DatabaseName = execution.DatabaseName AND discovery.SchemaName = execution.SchemaName
          AND discovery.ObjectName = execution.ObjectName
       WHERE discovery.ID > @log_floor AND execution.ID > @log_floor
         AND discovery.CommandType = N'HEAP_DISABLED_INDEX_DISCOVERY'
         AND discovery.ErrorMessage = N'WARNING: DISABLED_INDEX_PRESENT'
         AND execution.CommandType = N'HEAP_DISABLED_INDEX_CHECK'
         AND execution.ErrorMessage = N'SKIPPED: DISABLED_INDEX_PRESENT'
         AND discovery.DatabaseName LIKE N'DB[_]%' AND discovery.SchemaName LIKE N'S[_]%'
         AND discovery.ObjectName LIKE N'T[_]%'
         AND discovery.ExtendedInfo.value('(/ExtendedInfo/RunID)[1]', 'uniqueidentifier') = @masked_run_id
         AND execution.ExtendedInfo.value('(/ExtendedInfo/RunID)[1]', 'uniqueidentifier') = @masked_run_id
   )
   AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.HD239OptIn')
               AND name = N'IX_HD239OptIn_Group' AND is_disabled = 1)
    RAISERROR(N'PASS 76B: serial execution treated NULL as the default and kept both disabled-index records obfuscated.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 76B: the obfuscated serial default did not preserve the index or record a matching pseudonym and RunID.', 10, 1) WITH NOWAIT;

DECLARE @found integer, @succeeded integer, @failed integer, @skipped integer,
        @run_id uniqueidentifier, @invocation nvarchar(max);
SET @log_floor = ISNULL((SELECT MAX(ID) FROM dbo.CommandLog), 0);
IF @plan_id IS NOT NULL
    EXEC dbo.sp_HeapDoctor
        @ResumeRunID = @plan_id, @PlanOnly = 0, @LogToTable = N'Y', @AllowDisabledIndexRebuild = 1,
        @MinPages = 0, @IncludeHealthyHeaps = 1, @AllowCiSwap = 1, @PreferCiSwap = 1, @OnlinePreference = N'ON',
        @TargetsFound = @found OUTPUT, @Succeeded = @succeeded OUTPUT, @Failed = @failed OUTPUT, @Skipped = @skipped OUTPUT;

SELECT TOP (1) @run_id = ExtendedInfo.value('(/Parameters/RunID)[1]', 'uniqueidentifier'), @invocation = Command
FROM dbo.CommandLog WHERE ID > @log_floor AND CommandType = N'HEAP_REBUILD_START' ORDER BY ID DESC;

IF @found = 1 AND @succeeded = 1 AND @failed = 0 AND @skipped = 0
   AND CHARINDEX(N'@AllowDisabledIndexRebuild = 1', @invocation) > 0
   AND EXISTS (SELECT 1 FROM dbo.CommandLog
               WHERE ID > @log_floor AND ObjectName = N'HD239OptIn'
                 AND CommandType = N'HEAP_DISABLED_INDEX_CHECK'
                 AND ErrorMessage = N'WARNING: DISABLED_INDEX_REBUILD_OPT_IN'
                 AND ExtendedInfo.value('(/ExtendedInfo/RunID)[1]', 'uniqueidentifier') = @run_id
                 AND ExtendedInfo.value('(/ExtendedInfo/DisabledIndexes)[1]', 'int') = 1)
   AND EXISTS (SELECT 1 FROM dbo.CommandLog
               WHERE ID > @log_floor AND ObjectName = N'HD239OptIn'
                 AND CommandType LIKE N'CI[_]SWAP%' AND Command LIKE N'CREATE CLUSTERED INDEX%')
   AND EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(N'dbo.HD239OptIn')
               AND name = N'IX_HD239OptIn_Group' AND is_disabled = 0)
    RAISERROR(N'PASS 76C: explicit opt-in completed CI swap and recorded its advisory and invocation under the same execution RunID.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 76C: opt-in did not complete CI swap or record its RunID-linked advisory and invocation.', 10, 1) WITH NOWAIT;

DROP TABLE dbo.HD239OptIn;
