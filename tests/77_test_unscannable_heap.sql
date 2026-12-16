/*
One heap must not cost the whole database its scan.

Field report: a plan-only audit with @IncludeHealthyHeaps = 1 died with error 515
(NULL into #Heaps.forwarded_pct) and reported zero targets for a database with 29
heaps.  The trigger was a heap with zero rows that still had pages allocated: the
forwarded percentage divided by a row count of zero.

77A/77B reproduce that report with the reporter's parameters.
77C/77D put a heap on an offline filegroup, which the scan cannot read at all, and
assert that it alone is skipped and that the run says its results are partial.
*/
USE HeapDoctorTest;
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;

/* Fixture: rows in, rows out.  A DELETE without TABLOCK leaves a heap's pages allocated. */
CREATE TABLE dbo.HDEmptyHeap (id integer NOT NULL, payload char(2000) NOT NULL);

INSERT INTO dbo.HDEmptyHeap (id, payload)
SELECT TOP (300) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'a'
FROM sys.all_objects;

DELETE FROM dbo.HDEmptyHeap;

DECLARE
    @empty_pages bigint,
    @empty_rows bigint;

SELECT
    @empty_pages = SUM(ips.page_count),
    @empty_rows = SUM(ips.record_count)
FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.HDEmptyHeap'), 0, NULL, N'SAMPLED') AS ips;

DECLARE
    @status varchar(10),
    @targets integer;

SELECT TOP (0) * INTO #Empty FROM dbo.ResultsTemplate;

INSERT INTO #Empty
EXEC dbo.sp_HeapDoctor
    @Databases = N'HeapDoctorTest',
    @PlanOnly = 1,
    @MinPages = 1,
    @IncludeHealthyHeaps = 1,
    @MinForwardedPct = -1,
    @LogToTable = N'Y',
    @LookbackDays = 1,
    @OnlinePreference = N'OFF',
    @AllowCiSwap = 0,
    @PreferCiSwap = 0,
    @Status = @status OUTPUT,
    @TargetsFound = @targets OUTPUT;

/* The fixture check is part of the assertion: without pages and zero rows, 77A proves nothing. */
IF @empty_pages > 0 AND @empty_rows = 0
   AND EXISTS (SELECT 1 FROM #Empty WHERE table_name = N'HDEmptyHeap' AND forwarded_pct = 0 AND record_count = 0)
    RAISERROR(N'PASS 77A: a heap with pages but zero rows is returned with forwarded_pct = 0.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 77A: the zero-row heap was not returned with forwarded_pct = 0 (fixture pages = %I64d, rows = %I64d).', 10, 1, @empty_pages, @empty_rows) WITH NOWAIT;

IF @status = 'SUCCESS'
   AND @targets > 1
   AND EXISTS (SELECT 1 FROM #Empty WHERE table_name = N'HeapA')
    RAISERROR(N'PASS 77B: the zero-row heap did not cost the database its other heaps.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 77B: the scan lost other heaps or did not report SUCCESS (status = %s, targets = %d).', 10, 1, @status, @targets) WITH NOWAIT;

/*
Fixture: a heap the scan cannot read.  Taking a file offline cannot be undone
short of a restore, which is fine here: setup drops and rebuilds this database
before every test file.  The file name is unique because DROP DATABASE leaves an
offline file on disk, and a fixed name would collide on the next run.
*/
DECLARE
    @data_path nvarchar(400) =
    (
        SELECT LEFT(df.physical_name, LEN(df.physical_name) - CHARINDEX(N'/', REVERSE(REPLACE(df.physical_name, N'\', N'/'))) + 1)
        FROM sys.database_files AS df
        WHERE df.file_id = 1
    ),
    @sql nvarchar(max);

ALTER DATABASE HeapDoctorTest ADD FILEGROUP HD_OFFLINE_FG;

SET @sql = N'ALTER DATABASE HeapDoctorTest ADD FILE (NAME = N''HD_offline_file'', FILENAME = N'''
         + @data_path + N'HD_offline_' + REPLACE(CONVERT(nvarchar(36), NEWID()), N'-', N'')
         + N'.ndf'', SIZE = 1MB) TO FILEGROUP HD_OFFLINE_FG;';
EXEC sys.sp_executesql @sql;

CREATE TABLE dbo.HDOfflineHeap (id integer NOT NULL, payload char(2000) NOT NULL) ON HD_OFFLINE_FG;

INSERT INTO dbo.HDOfflineHeap (id, payload)
SELECT TOP (100) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'a'
FROM sys.all_objects;

CHECKPOINT;

ALTER DATABASE HeapDoctorTest MODIFY FILE (NAME = N'HD_offline_file', OFFLINE);

DECLARE @offline_unreadable integer = 0;

BEGIN TRY
    DECLARE @probe bigint =
    (
        SELECT SUM(ips.page_count)
        FROM sys.dm_db_index_physical_stats(DB_ID(), OBJECT_ID(N'dbo.HDOfflineHeap'), 0, NULL, N'SAMPLED') AS ips
    );
END TRY
BEGIN CATCH
    SET @offline_unreadable = 1;
END CATCH;

SET @status = NULL;
SET @targets = NULL;

SELECT TOP (0) * INTO #Offline FROM dbo.ResultsTemplate;

INSERT INTO #Offline
EXEC dbo.sp_HeapDoctor
    @Databases = N'HeapDoctorTest',
    @PlanOnly = 1,
    @MinPages = 1,
    @IncludeHealthyHeaps = 1,
    @CpuSource = N'NONE',
    @LogToTable = N'N',
    @Status = @status OUTPUT,
    @TargetsFound = @targets OUTPUT;

IF @offline_unreadable = 1
   AND NOT EXISTS (SELECT 1 FROM #Offline WHERE table_name = N'HDOfflineHeap')
   AND EXISTS (SELECT 1 FROM #Offline WHERE table_name = N'HeapA')
   AND EXISTS (SELECT 1 FROM #Offline WHERE table_name = N'HDEmptyHeap')
    RAISERROR(N'PASS 77C: an unreadable heap is skipped alone; the other heaps in its database are kept.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 77C: the unreadable heap was not isolated (fixture unreadable = %d, targets = %d).', 10, 1, @offline_unreadable, @targets) WITH NOWAIT;

IF @status = 'WARNING' AND @targets > 1
    RAISERROR(N'PASS 77D: a run that skipped a heap reports WARNING, not SUCCESS.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 77D: a partial scan did not announce itself (status = %s, targets = %d).', 10, 1, @status, @targets) WITH NOWAIT;
