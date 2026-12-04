/*
#239: Resume two targets in parallel after another session disables the second
heap's non-key index.  The first target proves the queue executes successfully.
*/
USE HeapDoctorTest;
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
CREATE TABLE dbo.HD239Signal
(
    phase varchar(16) PRIMARY KEY,
    phase_time datetime2(7) NOT NULL DEFAULT SYSUTCDATETIME(),
    plan_id uniqueidentifier NULL
);
CREATE TABLE dbo.HD239A (id int NOT NULL, payload varchar(3000) NOT NULL);
CREATE TABLE dbo.HD239B (id int NOT NULL, group_id int NOT NULL, payload varchar(3000) NOT NULL);
CREATE UNIQUE INDEX UX_HD239B ON dbo.HD239B(id);
CREATE INDEX IX_HD239B_Group ON dbo.HD239B(group_id);
;WITH N AS
(
    SELECT TOP (2500) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b
)
INSERT INTO dbo.HD239A SELECT n, 'short' FROM N;
UPDATE dbo.HD239A SET payload = REPLICATE('a',2500) WHERE id <= 2200;
;WITH N AS (SELECT TOP (80) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS n FROM sys.all_objects)
INSERT INTO dbo.HD239B SELECT n, n % 5, REPLICATE('b',2500) FROM N;

SELECT * INTO #plan FROM dbo.ResultsTemplate WHERE 1=0;
INSERT INTO #plan EXEC dbo.sp_HeapDoctor
  @Databases=N'HeapDoctorTest', @Tables=N'dbo.HD239A,dbo.HD239B', @PlanOnly=1,
  @CpuSource=N'NONE', @MinPages=0, @IncludeHealthyHeaps=1, @AllowCiSwap=1,
  @PreferCiSwap=1, @OnlinePreference=N'ON', @LogToTable=N'Y';
DECLARE @plan_id uniqueidentifier, @a_order int, @b_order int, @b_action varchar(32),
  @key sysname, @before_sec int, @before_key int, @sec_disabled int, @key_disabled int,
  @after_sec int, @after_key int, @msg nvarchar(1800);
SELECT TOP (1) @plan_id = ExtendedInfo.value('(/ScanSummary/RunID)[1]','uniqueidentifier')
FROM dbo.CommandLog WHERE CommandType=N'HEAP_SCAN_SUMMARY' ORDER BY ID DESC;
SELECT @a_order=sort_order FROM #plan WHERE table_name=N'HD239A';
SELECT @b_order=sort_order,@b_action=action_chosen,@key=key_source_index FROM #plan WHERE table_name=N'HD239B';
SELECT @before_sec=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'IX_HD239B_Group';
SELECT @before_key=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'UX_HD239B';
SET @msg=CONCAT(N'plan=',@plan_id,N' A_order=',@a_order,N' B_order=',@b_order,N' B_action=',@b_action,
 N' key=',@key,N' pre_secondary=',@before_sec,N' pre_key=',@before_key,N' targets=',(SELECT COUNT(*) FROM #plan));
RAISERROR(N'EVIDENCE 239 %s',10,1,@msg) WITH NOWAIT;
DECLARE @valid bit = 0;
IF @plan_id IS NOT NULL AND @a_order < @b_order AND @b_action='CI_SWAP_ONLINE' AND @key=N'UX_HD239B'
   AND @before_sec=0 AND @before_key=0 AND (SELECT COUNT(*) FROM #plan)=2
BEGIN
    SET @valid=1;
    RAISERROR(N'PASS 239A: saved two-target discovery with later CI swap and both indexes enabled.',10,1) WITH NOWAIT;
END
ELSE RAISERROR(N'FAIL 239A: saved plan does not identify two ordered targets and the intended enabled key.',10,1) WITH NOWAIT;

INSERT INTO dbo.HD239Signal(phase,plan_id) VALUES ('PLAN_READY',@plan_id);
DECLARE @deadline datetime2(7)=DATEADD(second,35,SYSUTCDATETIME());
WHILE NOT EXISTS (SELECT 1 FROM dbo.HD239Signal WHERE phase='DISABLED') AND SYSUTCDATETIME()<@deadline
    WAITFOR DELAY '00:00:00.100';
SELECT @sec_disabled=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'IX_HD239B_Group';
SELECT @key_disabled=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'UX_HD239B';
DECLARE @before_ddl datetime2(7)=SYSUTCDATETIME(),@ready datetime2(7),@disabled datetime2(7);
SELECT @ready=phase_time FROM dbo.HD239Signal WHERE phase='PLAN_READY';
SELECT @disabled=phase_time FROM dbo.HD239Signal WHERE phase='DISABLED' AND plan_id=@plan_id;
SET @msg=CONCAT(N'plan_ready_utc=',CONVERT(varchar(40),@ready,126),N' disable_committed_utc=',CONVERT(varchar(40),@disabled,126),
 N' before_resume_utc=',CONVERT(varchar(40),@before_ddl,126),N' secondary=',@sec_disabled,N' key=',@key_disabled);
RAISERROR(N'EVIDENCE 239 %s',10,1,@msg) WITH NOWAIT;
IF @sec_disabled=1 AND @key_disabled=0 AND @ready<=@disabled AND @disabled<=@before_ddl
    RAISERROR(N'PASS 239B: separate session disabled only the non-key index after discovery and before execution.',10,1) WITH NOWAIT;
ELSE
BEGIN
    SET @valid=0;
    RAISERROR(N'FAIL 239B: pre-DDL disable timing and index state were not both established.',10,1) WITH NOWAIT;
END;

DECLARE @succeeded int,@failed int,@skipped int,@found int,@status varchar(10),@err int;
DECLARE @log_floor int=(SELECT MAX(ID) FROM dbo.CommandLog);
IF @valid=1
BEGIN TRY
    EXEC dbo.sp_HeapDoctor
      @ResumeRunID=@plan_id, @PlanOnly=0, @LogToTable=N'Y', @HeapsInParallel=N'Y',
      @MinPages=0, @IncludeHealthyHeaps=1, @AllowCiSwap=1, @PreferCiSwap=1, @OnlinePreference=N'ON',
      @TargetsFound=@found OUTPUT,@Succeeded=@succeeded OUTPUT,@Failed=@failed OUTPUT,
      @Skipped=@skipped OUTPUT,@Status=@status OUTPUT;
END TRY
BEGIN CATCH
    SET @err=ERROR_NUMBER();
END CATCH;
DECLARE @run uniqueidentifier,@a_end datetime2(7),@a_status varchar(20),
  @b_start datetime2(7),@b_end datetime2(7),@b_status varchar(20),@b_error nvarchar(2000),@q_key sysname;
SELECT TOP (1) @run=ExtendedInfo.value('(/Parameters/RunID)[1]','uniqueidentifier')
FROM dbo.CommandLog WHERE CommandType='HEAP_REBUILD_START' AND ID>@log_floor ORDER BY ID DESC;
IF OBJECT_ID('dbo.QueueHeapRebuild','U') IS NOT NULL
BEGIN
    SELECT TOP (1) @a_end=TableEndTime,@a_status=Status FROM dbo.QueueHeapRebuild WHERE SchemaName='dbo' AND TableName='HD239A' ORDER BY QueueID DESC;
    SELECT TOP (1) @b_start=TableStartTime,@b_end=TableEndTime,@b_status=Status,@b_error=ErrorMessage,@q_key=KeySourceIndex
    FROM dbo.QueueHeapRebuild WHERE SchemaName='dbo' AND TableName='HD239B' ORDER BY QueueID DESC;
END;
SELECT @after_sec=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'IX_HD239B_Group';
SELECT @after_key=CONVERT(int,is_disabled) FROM sys.indexes WHERE object_id=OBJECT_ID('dbo.HD239B') AND name=N'UX_HD239B';
DECLARE @b_rebuild_commands integer;
SELECT @b_rebuild_commands = COUNT_BIG(*)
FROM dbo.CommandLog
WHERE ID > @log_floor AND ObjectName = N'HD239B'
  AND (CommandType LIKE N'CI_SWAP%' OR CommandType IN (N'HEAP_REBUILD_ONLINE', N'HEAP_REBUILD_OFFLINE'));

SET @msg = CONCAT(N'run=', @run, N' status=', @status, N' found=', @found, N' succeeded=', @succeeded,
    N' failed=', @failed, N' skipped=', @skipped, N' caught=', COALESCE(CONVERT(varchar(12), @err), 'none'),
    N' secondary_final=', @after_sec, N' key_final=', @after_key,
    N' queue=', @b_status, N' queue_error=', @b_error, N' rebuild_log_rows=', @b_rebuild_commands);
RAISERROR(N'EVIDENCE 239 %s', 10, 1, @msg) WITH NOWAIT;

IF @valid = 1 AND @err IS NULL AND @run IS NOT NULL AND @found = 2 AND @a_status = 'SUCCEEDED'
   AND @a_end <= @b_start AND @b_start <= @b_end AND @q_key = N'UX_HD239B'
   AND (@b_status = 'SUCCEEDED' OR @b_status = 'SKIPPED')
    RAISERROR(N'PASS 239C: the queue completed the first target and reached the planned CI-swap target.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 239C: the ordered queue did not reach both targets and record a disposition.', 10, 1) WITH NOWAIT;

IF @after_sec = 1 AND @after_key = 0 AND @b_status = 'SKIPPED' AND @b_end IS NOT NULL
   AND @b_error = N'SKIPPED: DISABLED_INDEX_PRESENT' AND @b_rebuild_commands = 0
   AND @status = 'WARNING' AND @skipped = 1 AND @failed = 0 AND @succeeded = 1
   AND EXISTS
   (
       SELECT 1 FROM dbo.CommandLog
       WHERE ID > @log_floor AND ObjectName = N'HD239B'
         AND CommandType = N'HEAP_DISABLED_INDEX_CHECK'
         AND ErrorMessage = N'SKIPPED: DISABLED_INDEX_PRESENT'
         AND ExtendedInfo.value(N'(/ExtendedInfo/RunID)[1]', N'uniqueidentifier') = @run
         AND ExtendedInfo.value(N'(/ExtendedInfo/DisabledIndexes)[1]', N'int') = 1
   )
    RAISERROR(N'PASS 239D: default preserved the disabled index, ran no rebuild DDL, and recorded a terminal skip.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 239D: default did not protect the disabled index with a durable terminal skip. %s', 10, 1, @msg) WITH NOWAIT;

DROP TABLE dbo.HD239A, dbo.HD239B, dbo.HD239Signal;
