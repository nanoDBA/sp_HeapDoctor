/* The peer probes after errors and deliberately holds the lock in steps 4 and 5. */
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
USE HeapDoctorTest;
GO

DECLARE @deadline datetime2(3) = DATEADD(SECOND, 20, SYSDATETIME()),
        @step int = 1, @lock_result int, @release_result int, @resource sysname;
WHILE OBJECT_ID(N'dbo.UGBLSignal', N'U') IS NULL AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF OBJECT_ID(N'dbo.UGBLSignal', N'U') IS NULL
BEGIN
    RAISERROR(N'FAIL 73F: caller did not create the signal table.', 10, 1) WITH NOWAIT;
    RETURN;
END;

WHILE @step <= 6
BEGIN
    IF @step > 1
    BEGIN
        SET @deadline = DATEADD(SECOND, 20, SYSDATETIME());
        WHILE NOT EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step - 1 AND CallerDone = 1)
          AND SYSDATETIME() < @deadline
            WAITFOR DELAY '00:00:00.100';
    END;

    SET @resource = CASE WHEN @step IN (3, 4, 6) THEN N'sp_HeapDoctor_Discovery' ELSE N'sp_HeapDoctor' END;
    IF @step < 4
    BEGIN
        SET @deadline = DATEADD(SECOND, 30, SYSDATETIME());
        WHILE NOT EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step AND CallerReady = 1)
          AND SYSDATETIME() < @deadline
            WAITFOR DELAY '00:00:00.100';
    END;

    EXEC @lock_result = sys.sp_getapplock @Resource = @resource,
         @LockMode = N'Exclusive', @LockOwner = N'Session', @LockTimeout = 0;
    UPDATE dbo.UGBLSignal SET PeerResult = @lock_result WHERE StepNumber = @step;

    IF @step >= 4
    BEGIN
        SET @deadline = DATEADD(SECOND, 30, SYSDATETIME());
        WHILE NOT EXISTS (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step AND CallerReady = 1)
          AND SYSDATETIME() < @deadline
            WAITFOR DELAY '00:00:00.100';
    END;

    SET @release_result = 0;
    IF @lock_result >= 0
        EXEC @release_result = sys.sp_releaseapplock @Resource = @resource, @LockOwner = N'Session';
    IF @release_result < 0 OR NOT EXISTS
        (SELECT 1 FROM dbo.UGBLSignal WHERE StepNumber = @step AND CallerReady = 1)
    BEGIN
        RAISERROR(N'FAIL 73F: peer did not finish its lock probe for step %d.', 10, 1, @step) WITH NOWAIT;
        RETURN;
    END;

    UPDATE dbo.UGBLSignal SET PeerDone = 1 WHERE StepNumber = @step;
    SET @step += 1;
END;

RAISERROR(N'PASS 73F: peer completed every probe while the caller stayed connected.', 10, 1) WITH NOWAIT;
GO
