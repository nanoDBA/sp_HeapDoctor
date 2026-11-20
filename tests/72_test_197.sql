/*
Test 72 for #197: a lock timeout is recorded and execution advances to the next
target.  The blocker heap is made more severe than the continuation heap so it
is ordered first.  Sidecar s2 holds a shared table lock until the procedure call
has returned.
*/
SET NOCOUNT ON;
USE HeapDoctorTest;
GO

IF OBJECT_ID(N'dbo.MultiSession197Signal', N'U') IS NOT NULL
    DROP TABLE dbo.MultiSession197Signal;
IF OBJECT_ID(N'dbo.HeapTimeoutBlocker', N'U') IS NOT NULL DROP TABLE dbo.HeapTimeoutBlocker;
IF OBJECT_ID(N'dbo.HeapTimeoutContinue', N'U') IS NOT NULL DROP TABLE dbo.HeapTimeoutContinue;

CREATE TABLE dbo.MultiSession197Signal
(
    EventName     varchar(20) NOT NULL PRIMARY KEY,
    SessionID     smallint    NULL,
    ErrorNumber   integer     NULL,
    TargetName    sysname     NULL,
    TargetsFound  integer     NULL,
    Succeeded     integer     NULL,
    Failed        integer     NULL,
    ElapsedMs     bigint      NULL
);

CREATE TABLE dbo.HeapTimeoutBlocker
(
    ID       integer      NOT NULL,
    Padding  varchar(4000) NOT NULL
);
CREATE TABLE dbo.HeapTimeoutContinue
(
    ID       integer      NOT NULL,
    Padding  varchar(50)  NOT NULL
);

;WITH N AS
(
    SELECT TOP (20000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b
)
INSERT dbo.HeapTimeoutBlocker (ID, Padding)
SELECT n, REPLICATE('a', 10) FROM N;

UPDATE dbo.HeapTimeoutBlocker
SET Padding = REPLICATE('b', 3000)
WHERE ID <= 15000;

;WITH N AS
(
    SELECT TOP (50) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_objects
)
INSERT dbo.HeapTimeoutContinue (ID, Padding)
SELECT n, REPLICATE('c', 10) FROM N;

GO

SELECT * INTO #PlanResults FROM dbo.ResultsTemplate WHERE 1 = 0;
DECLARE @plan_targets integer = NULL;
DECLARE @first_target sysname = NULL, @second_target sysname = NULL;
INSERT INTO #PlanResults
EXECUTE dbo.sp_HeapDoctor
    @Databases = N'HeapDoctorTest',
    @Tables = N'dbo.HeapTimeoutBlocker, dbo.HeapTimeoutContinue',
    @CpuSource = N'NONE',
    @PlanOnly = 1,
    @MinPages = 0,
    @IncludeHealthyHeaps = 1,
    @OnlinePreference = 'OFF',
    @LogToTable = N'N',
    @TargetsFound = @plan_targets OUTPUT;

SELECT TOP (1) @first_target = table_name FROM #PlanResults ORDER BY sort_order, target_id;
SELECT TOP (1) @second_target = table_name
FROM #PlanResults WHERE table_name <> @first_target ORDER BY sort_order, target_id;
INSERT dbo.MultiSession197Signal (EventName, SessionID, TargetName)
VALUES ('READY', @@SPID, @first_target);

DECLARE @blocker_session smallint = NULL;
DECLARE @blocker_held bit = 0;
DECLARE @deadline datetime2(3) = DATEADD(SECOND, 15, SYSDATETIME());

WHILE @blocker_session IS NULL AND SYSDATETIME() < @deadline
BEGIN
    SELECT @blocker_session = SessionID
    FROM dbo.MultiSession197Signal
    WHERE EventName = 'BLOCKER_STARTING';
    IF @blocker_session IS NULL WAITFOR DELAY '00:00:00.100';
END;

SET @deadline = DATEADD(SECOND, 15, SYSDATETIME());
WHILE @blocker_session IS NOT NULL AND @blocker_held = 0 AND SYSDATETIME() < @deadline
BEGIN
    IF EXISTS
    (
        SELECT 1
        FROM sys.dm_tran_locks AS l
        WHERE l.request_session_id = @blocker_session
          AND l.resource_database_id = DB_ID()
          AND l.resource_type = N'OBJECT'
          AND l.resource_associated_entity_id = OBJECT_ID(N'dbo.' + QUOTENAME(@first_target))
          AND l.request_mode = N'S'
          AND l.request_status = N'GRANT'
    )
        SET @blocker_held = 1;
    ELSE
        WAITFOR DELAY '00:00:00.100';
END;

IF @blocker_held = 1
    RAISERROR(N'PASS 72A: sidecar holds a shared lock on the first target heap.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 72A: sidecar did not establish the target heap lock precondition.', 10, 1) WITH NOWAIT;

DECLARE @run_status nvarchar(20), @targets integer, @succeeded integer, @failed integer;
DECLARE @error_number integer = NULL, @error_message nvarchar(2048) = NULL;
DECLARE @start_time datetime2(7) = SYSDATETIME(), @elapsed_ms bigint;

INSERT dbo.MultiSession197Signal (EventName, SessionID) VALUES ('MAIN_CALLING', @@SPID);
BEGIN TRY
    EXECUTE dbo.sp_HeapDoctor
        @Databases = N'HeapDoctorTest',
        @Tables = N'dbo.HeapTimeoutBlocker, dbo.HeapTimeoutContinue',
        @CpuSource = N'NONE',
        @PlanOnly = 0,
        @MinPages = 0,
        @IncludeHealthyHeaps = 1,
        @OnlinePreference = 'OFF',
        @LockTimeoutMs = 1500,
        @LogToTable = N'Y',
        @Status = @run_status OUTPUT,
        @TargetsFound = @targets OUTPUT,
        @Succeeded = @succeeded OUTPUT,
        @Failed = @failed OUTPUT;
END TRY
BEGIN CATCH
    SET @error_number = ERROR_NUMBER();
    SET @error_message = ERROR_MESSAGE();
END CATCH;

SET @elapsed_ms = DATEDIFF_BIG(MILLISECOND, @start_time, SYSDATETIME());
INSERT dbo.MultiSession197Signal
    (EventName, SessionID, ErrorNumber, TargetsFound, Succeeded, Failed, ElapsedMs)
VALUES
    ('MAIN_DONE', @@SPID, @error_number, @targets, @succeeded, @failed, @elapsed_ms);

DECLARE @blocked_log_id integer = NULL, @blocked_error integer = NULL;
DECLARE @blocked_message nvarchar(max) = NULL;
DECLARE @continue_log_id integer = NULL;
DECLARE @blocked_start datetime2(3) = NULL, @continue_start datetime2(3) = NULL;
SELECT TOP (1)
    @blocked_log_id = ID,
    @blocked_error = ErrorNumber,
    @blocked_message = ErrorMessage,
    @blocked_start = StartTime
FROM dbo.CommandLog
WHERE ObjectName = N'HeapTimeoutBlocker'
ORDER BY ID DESC;

SELECT TOP (1) @continue_log_id = ID, @continue_start = StartTime
FROM dbo.CommandLog
WHERE ObjectName = N'HeapTimeoutContinue'
  AND ErrorNumber = 0
ORDER BY ID DESC;

IF @blocked_log_id IS NOT NULL AND @continue_log_id IS NOT NULL AND @blocked_start < @continue_start
    RAISERROR(N'PASS 72B: the failed first target started before the next target.', 10, 1) WITH NOWAIT;
ELSE
BEGIN
    DECLARE @order_details nvarchar(512) = N'blocked start='
        + COALESCE(CONVERT(nvarchar(30), @blocked_start, 121), N'NULL')
        + N' error=' + COALESCE(CONVERT(nvarchar(20), @blocked_error), N'NULL')
        + N' continue start=' + COALESCE(CONVERT(nvarchar(30), @continue_start, 121), N'NULL');
    RAISERROR(N'FAIL 72B: target timestamps do not prove continuation after the blocked target (%s).',
        10, 1, @order_details) WITH NOWAIT;
END;

IF @blocked_error = 1222 AND @blocked_message LIKE N'%Lock request time out period exceeded%'
    RAISERROR(N'PASS 72C: CommandLog records the target lock timeout as error 1222.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 72C: CommandLog does not record error 1222 for the blocked target.', 10, 1) WITH NOWAIT;

IF @error_number IS NULL AND @targets = 2 AND @failed = 1 AND @succeeded = 1 AND @continue_log_id IS NOT NULL
    RAISERROR(N'PASS 72D: the run counted the timeout and rebuilt the next target.', 10, 1) WITH NOWAIT;
ELSE
BEGIN
    DECLARE @run_details nvarchar(512) = N'error=' + COALESCE(CONVERT(nvarchar(20), @error_number), N'NULL')
        + N' message=' + COALESCE(@error_message, N'NULL')
        + N' targets=' + COALESCE(CONVERT(nvarchar(20), @targets), N'NULL')
        + N' failed=' + COALESCE(CONVERT(nvarchar(20), @failed), N'NULL')
        + N' succeeded=' + COALESCE(CONVERT(nvarchar(20), @succeeded), N'NULL');
    RAISERROR(N'FAIL 72D: output counts or the next target do not show continued execution (%s).',
        10, 1, @run_details) WITH NOWAIT;
END;

IF @elapsed_ms >= 1200 AND @elapsed_ms < 15000
    RAISERROR(N'PASS 72E: the run returned near the 1500 ms lock timeout.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 72E: elapsed time was outside the bounded lock-timeout window.', 10, 1) WITH NOWAIT;

SET @deadline = DATEADD(SECOND, 30, SYSDATETIME());
WHILE NOT EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'RELEASED')
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'RELEASED')
    RAISERROR(N'PASS 72F: blocker session rolled back before the test finished.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 72F: blocker session did not release its transaction before the deadline.', 10, 1) WITH NOWAIT;

DROP TABLE dbo.MultiSession197Signal;
DROP TABLE dbo.HeapTimeoutBlocker;
DROP TABLE dbo.HeapTimeoutContinue;
GO
