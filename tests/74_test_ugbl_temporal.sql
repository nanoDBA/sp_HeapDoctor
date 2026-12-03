/* #237: handled temporal DDL errors must still finalize target and run outcomes. */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
USE HeapDoctorTest;
GO

CREATE TABLE dbo.UGBLParent
(
    ID int NOT NULL PRIMARY KEY CLUSTERED,
    Payload varchar(1200) NOT NULL,
    ValidFrom datetime2(7) GENERATED ALWAYS AS ROW START NOT NULL,
    ValidTo datetime2(7) GENERATED ALWAYS AS ROW END NOT NULL,
    PERIOD FOR SYSTEM_TIME (ValidFrom, ValidTo)
);
CREATE TABLE dbo.UGBLHistory
(
    ID int NOT NULL,
    Payload varchar(1200) NOT NULL,
    ValidFrom datetime2(7) NOT NULL,
    ValidTo datetime2(7) NOT NULL
);
CREATE TABLE dbo.UGBLNext (ID int NOT NULL);
INSERT dbo.UGBLNext VALUES (1);
INSERT dbo.UGBLHistory
SELECT TOP (3000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), REPLICATE('H', 1000),
       CONVERT(datetime2(7), '2020-01-01'), CONVERT(datetime2(7), '2020-01-02')
FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
INSERT dbo.UGBLParent (ID, Payload) VALUES (1, 'parent');
ALTER TABLE dbo.UGBLParent SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dbo.UGBLHistory));
GO

CREATE TRIGGER trUGBLTemporalFailure ON DATABASE FOR ALTER_TABLE
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @cmd nvarchar(max) = EVENTDATA().value(N'(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]', N'nvarchar(max)');
    DECLARE @phase int = CONVERT(int, SESSION_CONTEXT(N'UGBL_phase'));
    IF @phase = 1 AND @cmd LIKE N'%UGBLParent%SYSTEM_VERSIONING = OFF%'
    BEGIN
        EXEC sys.sp_set_session_context @key = N'UGBL_off', @value = 1;
        ROLLBACK TRANSACTION;
        RAISERROR(N'UGBL blocked SYSTEM_VERSIONING OFF.', 16, 1);
    END;
    IF @phase IN (2, 3) AND @cmd LIKE N'%UGBLHistory%REBUILD%'
    BEGIN
        EXEC sys.sp_set_session_context @key = N'UGBL_rebuild', @value = 1;
        ROLLBACK TRANSACTION;
        RAISERROR(N'UGBL blocked history rebuild.', 16, 1);
    END;
    IF @phase IN (2, 3) AND @cmd LIKE N'%UGBLParent%SYSTEM_VERSIONING = ON%UGBLHistory%'
    BEGIN
        EXEC sys.sp_set_session_context @key = N'UGBL_on', @value = 1;
        ROLLBACK TRANSACTION;
        RAISERROR(N'UGBL blocked SYSTEM_VERSIONING ON.', 16, 1);
    END;
END;
GO

DECLARE @phase int = 1, @tables nvarchar(100), @parallel nchar(1), @targets int,
        @succeeded int, @failed int, @skipped int, @status varchar(10), @rc int,
        @queue_before int, @queue_id int, @log_before int, @error nvarchar(2048),
        @history_outcome nvarchar(30), @end_rows int, @finished_rows int,
        @off int, @rebuild int, @restore int, @temporal_type int, @details nvarchar(1100);

WHILE @phase <= 3
BEGIN
    SET @tables = CASE WHEN @phase = 2 THEN N'dbo.UGBLHistory' ELSE N'dbo.UGBLHistory,dbo.UGBLNext' END;
    SET @parallel = CASE WHEN @phase = 3 THEN N'N' ELSE N'Y' END;
    SELECT @queue_before = ISNULL(MAX(QueueID), 0) FROM dbo.Queue;
    SELECT @log_before = ISNULL(MAX(ID), 0) FROM dbo.CommandLog;
    SET @error = NULL;
    SET @targets = NULL;
    SET @succeeded = NULL;
    SET @failed = NULL;
    SET @skipped = NULL;
    SET @status = NULL;
    SET @rc = NULL;
    EXEC sys.sp_set_session_context @key = N'UGBL_phase', @value = @phase;
    EXEC sys.sp_set_session_context @key = N'UGBL_off', @value = NULL;
    EXEC sys.sp_set_session_context @key = N'UGBL_rebuild', @value = NULL;
    EXEC sys.sp_set_session_context @key = N'UGBL_on', @value = NULL;

    BEGIN TRY
        EXEC @rc = dbo.sp_HeapDoctor @Databases = N'HeapDoctorTest', @Tables = @tables,
             @CpuSource = N'NONE', @PlanOnly = 0, @LogToTable = N'Y',
             @OnlinePreference = N'OFF', @MinPages = 0, @MinForwardedPct = 0,
             @IncludeTemporalHistory = 1, @IncludeHealthyHeaps = 1,
             @ScanMode = N'DETAILED', @HeapsInParallel = @parallel,
             @TargetsFound = @targets OUTPUT, @Succeeded = @succeeded OUTPUT,
             @Failed = @failed OUTPUT, @Skipped = @skipped OUTPUT, @Status = @status OUTPUT;
    END TRY
    BEGIN CATCH
        SET @error = ERROR_MESSAGE();
    END CATCH;

    SET @off = ISNULL(CONVERT(int, SESSION_CONTEXT(N'UGBL_off')), 0);
    SET @rebuild = ISNULL(CONVERT(int, SESSION_CONTEXT(N'UGBL_rebuild')), 0);
    SET @restore = ISNULL(CONVERT(int, SESSION_CONTEXT(N'UGBL_on')), 0);
    SELECT @temporal_type = temporal_type FROM sys.tables WHERE object_id = OBJECT_ID(N'dbo.UGBLParent');
    SELECT @queue_id = MAX(QueueID) FROM dbo.Queue WHERE QueueID > @queue_before;
    SELECT @finished_rows = COUNT(*), @history_outcome = MAX(CASE WHEN TableName = N'UGBLHistory' THEN Status END)
    FROM dbo.QueueHeapRebuild WHERE QueueID = @queue_id AND TableEndTime IS NOT NULL;
    SELECT @end_rows = COUNT(*) FROM dbo.CommandLog WHERE ID > @log_before AND CommandType = N'HEAP_REBUILD_END';
    SET @details = CONCAT(N'off=', @off, N' rebuild=', @rebuild, N' restore=', @restore, N' parent type=', @temporal_type,
                          N' targets=', @targets, N' succeeded=', @succeeded, N' failed=', @failed, N' skipped=', @skipped,
                          N' status=', @status, N' rc=', @rc, N' queue=', @history_outcome, N' finished=', @finished_rows,
                          N' run-end=', @end_rows, N' error=', @error);

    IF @phase = 1
    BEGIN
        IF @off = 1 AND @temporal_type = 2 AND @error IS NULL AND @rc = 0 AND @status = 'WARNING'
           AND @targets = 2 AND @succeeded = 1 AND @failed = 0 AND @skipped = 1 AND @end_rows = 1
           AND @finished_rows = 2 AND @history_outcome = N'SKIPPED'
           AND EXISTS
           (
               SELECT 1
               FROM dbo.QueueHeapRebuild AS h
               JOIN dbo.QueueHeapRebuild AS n ON n.QueueID = h.QueueID
               WHERE h.QueueID = @queue_id AND h.TableName = N'UGBLHistory' AND n.TableName = N'UGBLNext'
                 AND h.SortOrder < n.SortOrder AND h.TableEndTime <= n.TableStartTime
                 AND h.ErrorMessage LIKE N'%SYSTEM_VERSIONING_DISABLE_FAILED%'
                 AND n.Status = N'SUCCEEDED'
           )
            RAISERROR(N'PASS 74A: failed disable finalized a skipped queue row before the next rebuild.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 74A: failed disable did not preserve queue and run continuation (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @phase = 2
    BEGIN
        IF @rebuild = 1 AND @restore = 1 AND @temporal_type = 0
           AND @error IS NULL AND @rc = 1 AND @status = 'ERROR'
           AND @targets = 1 AND @succeeded = 0 AND @failed = 1 AND @skipped = 0 AND @end_rows = 1
           AND @finished_rows = 1 AND @history_outcome = N'FAILED'
            RAISERROR(N'PASS 74B: failed rebuild and restore finalized the failed queue row and run.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 74B: failed rebuild and restore did not preserve the failed queue outcome and run end (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @phase = 3
    BEGIN
        IF @rebuild = 1 AND @restore = 1 AND @temporal_type = 0
           AND @error IS NULL AND @rc = 1 AND @status = 'ERROR'
           AND @targets = 2 AND @succeeded = 0 AND @failed = 1 AND @skipped = 1 AND @end_rows = 1
           AND APPLOCK_MODE(N'public', N'sp_HeapDoctor', N'Session') = N'NoLock'
           AND EXISTS
           (
               SELECT 1 FROM dbo.CommandLog
               WHERE ID > @log_before AND ObjectName = N'UGBLNext'
                 AND ErrorMessage LIKE N'SKIPPED: DATABASE_STOP_REMAINDER%'
           )
            RAISERROR(N'PASS 74C: serial restore failure recorded the remaining target as skipped and released the lock.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 74C: serial restore failure did not record the remaining skip and release the lock (%s).', 10, 1, @details) WITH NOWAIT;
    END;

    IF APPLOCK_MODE(N'public', N'sp_HeapDoctor', N'Session') <> N'NoLock'
        EXEC sys.sp_releaseapplock @Resource = N'sp_HeapDoctor', @LockOwner = N'Session';
    EXEC sys.sp_set_session_context @key = N'UGBL_phase', @value = NULL;
    IF @temporal_type = 0
        ALTER TABLE dbo.UGBLParent SET (SYSTEM_VERSIONING = ON (HISTORY_TABLE = dbo.UGBLHistory));
    SET @phase += 1;
END;

DROP TRIGGER trUGBLTemporalFailure ON DATABASE;
ALTER TABLE dbo.UGBLParent SET (SYSTEM_VERSIONING = OFF);
DROP TABLE dbo.UGBLParent, dbo.UGBLHistory, dbo.UGBLNext;
GO
