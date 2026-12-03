/* #237: a peer probes leaked session locks while the original caller stays connected. */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
USE HeapDoctorTest;
GO

CREATE TABLE dbo.UGBLSignal
(
    StepNumber int NOT NULL PRIMARY KEY,
    CallerReady bit NOT NULL DEFAULT 0,
    PeerResult int NULL,
    CallerDone bit NOT NULL DEFAULT 0,
    PeerDone bit NOT NULL DEFAULT 0
);
INSERT dbo.UGBLSignal (StepNumber) VALUES (1), (2), (3), (4), (5), (6);
GO

CREATE TRIGGER dbo.trUGBLRunStartFailure ON dbo.CommandLog AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM inserted WHERE CommandType = N'HEAP_REBUILD_START')
        RAISERROR(N'UGBL injected run-start failure.', 16, 1);
END;
GO

DECLARE @step int = 1, @error nvarchar(2048), @deadline datetime2(3),
        @peer_result int, @mode nchar(1), @plan bit, @dbs sysname,
        @force bit, @log nchar(1), @targets int, @queue_before int, @tx int,
        @observed_queue_count int, @resource sysname, @details nvarchar(700),
        @caller_row bit, @guard_preserved bit, @script_error nvarchar(2048);
CREATE TABLE #UGBLCallerWork (ID int NOT NULL);

WHILE @step <= 6
BEGIN
    SET @error = NULL;
    SET @targets = NULL;
    SET @mode = CASE WHEN @step IN (3, 4, 6) THEN N'Y' ELSE N'N' END;
    SET @plan = CASE WHEN @step IN (1, 5) THEN 1 ELSE 0 END;
    SET @dbs = CASE WHEN @step IN (1, 3) THEN N'UGBL_NoSuchDatabase' ELSE N'HeapDoctorTest' END;
    SET @force = CASE WHEN @step = 5 THEN 1 ELSE 0 END;
    SET @log = CASE WHEN @step = 2 THEN N'Y' ELSE N'N' END;
    SET @resource = CASE WHEN @mode = N'Y' THEN N'sp_HeapDoctor_Discovery' ELSE N'sp_HeapDoctor' END;
    SELECT @queue_before = ISNULL(MAX(QueueID), 0) FROM dbo.Queue;

    IF @step >= 4
    BEGIN
        SET @deadline = DATEADD(SECOND, 20, SYSDATETIME());
        WHILE NOT EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step AND PeerResult IS NOT NULL)
          AND SYSDATETIME() < @deadline
            WAITFOR DELAY '00:00:00.100';
    END;

    IF @step = 6
    BEGIN
        BEGIN TRANSACTION;
        INSERT #UGBLCallerWork VALUES (1);
    END;

    BEGIN TRY
        EXEC dbo.sp_HeapDoctor @Databases = @dbs, @Tables = N'dbo.HeapA',
             @PlanOnly = @plan, @HeapsInParallel = @mode, @Force = @force,
             @CpuSource = N'NONE', @LogToTable = @log,
             @IncludeHealthyHeaps = 1, @TargetsFound = @targets OUTPUT;
    END TRY
    BEGIN CATCH
        SET @error = ERROR_MESSAGE();
    END CATCH;

    IF @step = 6
    BEGIN
        SET @guard_preserved = CASE WHEN @@TRANCOUNT = 1 AND EXISTS (SELECT 1 FROM #UGBLCallerWork)
             AND NOT EXISTS (SELECT 1 FROM dbo.Queue WHERE QueueID > @queue_before) THEN 1 ELSE 0 END;

        BEGIN TRY
            EXEC dbo.sp_HeapDoctor @Databases = @dbs, @Tables = N'dbo.HeapA',
                 @PlanOnly = 0, @HeapsInParallel = N'Y', @GenerateScript = 1,
                 @CpuSource = N'NONE', @LogToTable = N'N';
        END TRY
        BEGIN CATCH
            SET @script_error = ERROR_MESSAGE();
        END CATCH;
    END;

    SET @tx = @@TRANCOUNT;
    SET @caller_row = CASE WHEN EXISTS (SELECT 1 FROM #UGBLCallerWork) THEN 1 ELSE 0 END;
    SELECT @observed_queue_count = COUNT(*) FROM dbo.Queue WHERE QueueID > @queue_before;
    IF @tx > 0 ROLLBACK TRANSACTION;

    UPDATE dbo.UGBLSignal SET CallerReady = 1 WHERE StepNumber = @step;
    SET @deadline = DATEADD(SECOND, 20, SYSDATETIME());
    WHILE NOT EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step AND PeerDone = 1)
      AND SYSDATETIME() < @deadline
        WAITFOR DELAY '00:00:00.100';
    SET @peer_result = NULL;
    SELECT @peer_result = PeerResult FROM dbo.UGBLSignal WHERE StepNumber = @step AND PeerDone = 1;
    SET @details = CONCAT(N'error=', COALESCE(@error, N'none'), N' peer=', COALESCE(CONVERT(varchar(12), @peer_result), 'NULL'),
                          N' transaction=', @tx, N' new queue rows=', @observed_queue_count,
                          N' targets=', COALESCE(CONVERT(varchar(12), @targets), 'NULL'), N' caller row=', @caller_row);

    IF @step = 1
    BEGIN
        IF @error = N'No databases matched the @Databases pattern.' AND @peer_result >= 0
            RAISERROR(N'PASS 73A: caller caught the validation error and the peer acquired the serial lock.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73A: expected the validation error and an available serial lock (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @step = 2
    BEGIN
        IF @error = N'UGBL injected run-start failure.' AND @peer_result >= 0
            RAISERROR(N'PASS 73B: the run-start error propagated and the peer acquired the serial lock.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73B: expected the injected error and an available serial lock (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @step = 3
    BEGIN
        IF @error = N'No databases matched the @Databases pattern.' AND @peer_result >= 0
            RAISERROR(N'PASS 73C: the peer acquired the discovery lock after the leader failed validation.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73C: expected the validation error and an available discovery lock (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @step = 4
    BEGIN
        IF @peer_result >= 0 AND @error = N'Could not acquire the discovery lock for parallel initialization.'
           AND @tx = 0 AND @observed_queue_count = 0
            RAISERROR(N'PASS 73D: discovery lock contention rolled back the unpublished leader row.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73D: expected the discovery lock error without a queue row or open transaction (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @step = 5
    BEGIN
        IF @peer_result >= 0 AND @error IS NULL AND @targets = 1
            RAISERROR(N'PASS 73E: a forced run did not try to release the peer-owned lock.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73E: expected a successful forced run while the peer held the serial lock (%s).', 10, 1, @details) WITH NOWAIT;
    END;
    IF @step = 6
    BEGIN
        IF @peer_result >= 0 AND @error LIKE N'sp_HeapDoctor cannot execute while a caller transaction is active%'
           AND @guard_preserved = 1
            RAISERROR(N'PASS 73G: the execution guard preserved the caller transaction and its earlier work.', 10, 1) WITH NOWAIT;
        ELSE
            RAISERROR(N'FAIL 73G: the execution guard must preserve the caller transaction and its earlier work (%s).', 10, 1, @details) WITH NOWAIT;

        IF @peer_result >= 0 AND @script_error LIKE N'%requires execution mode%'
           AND @tx = 1 AND @caller_row = 1 AND @observed_queue_count = 0
            RAISERROR(N'PASS 73H: implicit plan mode rejects parallel election before touching caller work.', 10, 1) WITH NOWAIT;
        ELSE
        BEGIN
            SET @details = CONCAT(@details, N' script error=', COALESCE(@script_error, N'none'));
            RAISERROR(N'FAIL 73H: script generation must reject parallel election before touching caller work (%s).', 10, 1, @details) WITH NOWAIT;
        END;
    END;

    IF (@step < 4 AND APPLOCK_MODE(N'public', @resource, N'Session') <> N'NoLock')
        EXEC sys.sp_releaseapplock @Resource = @resource, @LockOwner = N'Session';
    UPDATE dbo.UGBLSignal SET CallerDone = 1 WHERE StepNumber = @step;
    SET @step += 1;
END;

DROP TRIGGER dbo.trUGBLRunStartFailure;
DROP TABLE #UGBLCallerWork;
IF EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = 6 AND PeerDone = 1)
    DROP TABLE dbo.UGBLSignal;
GO
