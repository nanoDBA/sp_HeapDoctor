/*
Test 71 sidecar for #238.  Wait for the primary session to hold the queue DDL
lock, then call sp_HeapDoctor and publish the procedure session's SPID.
*/
SET NOCOUNT ON;
USE HeapDoctorTest;
GO

DECLARE @deadline datetime2(3) = DATEADD(SECOND, 30, SYSDATETIME());
WHILE OBJECT_ID(N'dbo.MultiSession238Signal', N'U') IS NULL
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF OBJECT_ID(N'dbo.MultiSession238Signal', N'U') IS NULL
BEGIN
    RAISERROR(N'FAIL 71E: primary session did not create the signal table.', 10, 1) WITH NOWAIT;
    RETURN;
END;

SET @deadline = DATEADD(SECOND, 30, SYSDATETIME());
WHILE NOT EXISTS (SELECT 1 FROM dbo.MultiSession238Signal WHERE EventName IN ('LOCK_HELD', 'LOCK_FAILED'))
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF EXISTS (SELECT 1 FROM dbo.MultiSession238Signal WHERE EventName = 'LOCK_HELD')
BEGIN
    INSERT dbo.MultiSession238Signal (EventName, SessionID) VALUES ('CALLING', @@SPID);

    DECLARE @run_status nvarchar(20), @targets integer, @succeeded integer, @failed integer;
    DECLARE @error_number integer = NULL;
    DECLARE @error_message nvarchar(2048) = NULL;

    BEGIN TRY
        EXECUTE dbo.sp_HeapDoctor
            @Databases = N'HeapDoctorTest',
            @Tables = N'dbo.HeapA',
            @CpuSource = N'NONE',
            @PlanOnly = 0,
            @LogToTable = N'N',
            @HeapsInParallel = N'Y',
            @Status = @run_status OUTPUT,
            @TargetsFound = @targets OUTPUT,
            @Succeeded = @succeeded OUTPUT,
            @Failed = @failed OUTPUT;
    END TRY
    BEGIN CATCH
        SET @error_number = ERROR_NUMBER();
        SET @error_message = ERROR_MESSAGE();
    END CATCH;

    INSERT dbo.MultiSession238Signal
        (EventName, SessionID, ErrorNumber, RunStatus, TargetsFound, Succeeded, Failed)
    VALUES
        ('DONE', @@SPID, @error_number, @run_status, @targets, @succeeded, @failed);

    IF @error_number IS NULL
       AND @targets = 1
       AND @succeeded = 1
       AND @failed = 0
       AND @run_status IN (N'SUCCESS', N'WARNING')
        RAISERROR(N'PASS 71E: parallel procedure call completed one target successfully.', 10, 1) WITH NOWAIT;
    ELSE
    BEGIN
        DECLARE @details nvarchar(2048) = N'error=' + COALESCE(CONVERT(nvarchar(20), @error_number), N'NULL')
            + N' message=' + COALESCE(@error_message, N'NULL')
            + N' status=' + COALESCE(@run_status, N'NULL')
            + N' targets=' + COALESCE(CONVERT(nvarchar(20), @targets), N'NULL')
            + N' succeeded=' + COALESCE(CONVERT(nvarchar(20), @succeeded), N'NULL')
            + N' failed=' + COALESCE(CONVERT(nvarchar(20), @failed), N'NULL');
        RAISERROR(N'FAIL 71E: parallel procedure call did not complete one target successfully (%s).',
            10, 1, @details) WITH NOWAIT;
    END;
END
ELSE
BEGIN
    INSERT dbo.MultiSession238Signal (EventName, SessionID) VALUES ('DONE', @@SPID);
    RAISERROR(N'FAIL 71E: primary session did not acquire the queue DDL application lock.', 10, 1) WITH NOWAIT;
END;
GO
