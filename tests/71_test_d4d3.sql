/*
Test 71 for #238: serialize queue schema initialization across two sessions.
The primary session holds the procedure's queue DDL applock.  Sidecar s2 calls
the procedure and publishes its SPID.  The primary releases only after the
lock DMV shows that SPID waiting on the same application lock.
The execution-mode call is direct because the procedure rejects INSERT EXEC.
*/
SET NOCOUNT ON;
USE HeapDoctorTest;
GO

IF OBJECT_ID(N'dbo.MultiSession238Signal', N'U') IS NOT NULL
    DROP TABLE dbo.MultiSession238Signal;
CREATE TABLE dbo.MultiSession238Signal
(
    EventName     varchar(20) NOT NULL PRIMARY KEY,
    SessionID     smallint    NULL,
    ErrorNumber   integer     NULL,
    RunStatus     nvarchar(20) NULL,
    TargetsFound  integer     NULL,
    Succeeded     integer     NULL,
    Failed        integer     NULL
);

DECLARE @lock_result integer;
EXECUTE @lock_result = sys.sp_getapplock
    @Resource = N'sp_HeapDoctor_QueueHeapRebuild_DDL',
    @LockMode = N'Exclusive',
    @LockOwner = N'Session',
    @LockTimeout = 0;

IF @lock_result >= 0
BEGIN
    RAISERROR(N'PASS 71A: primary session acquired the queue DDL application lock.', 10, 1) WITH NOWAIT;
    INSERT dbo.MultiSession238Signal (EventName, SessionID) VALUES ('LOCK_HELD', @@SPID);
END
ELSE
BEGIN
    RAISERROR(N'FAIL 71A: primary session could not acquire the queue DDL application lock.', 10, 1) WITH NOWAIT;
    INSERT dbo.MultiSession238Signal (EventName, SessionID) VALUES ('LOCK_FAILED', @@SPID);
END;

DECLARE @candidate_session smallint = NULL;
DECLARE @deadline datetime2(3) = DATEADD(SECOND, 15, SYSDATETIME());
DECLARE @wait_seen bit = 0;
DECLARE @lock_description nvarchar(256) = NULL;
DECLARE @lock_status nvarchar(20) = NULL;

WHILE @lock_result >= 0
  AND @candidate_session IS NULL
  AND SYSDATETIME() < @deadline
BEGIN
    SELECT @candidate_session = SessionID
    FROM dbo.MultiSession238Signal
    WHERE EventName = 'CALLING';
    IF @candidate_session IS NULL WAITFOR DELAY '00:00:00.100';
END;

SET @deadline = DATEADD(SECOND, 15, SYSDATETIME());
WHILE @candidate_session IS NOT NULL
  AND @wait_seen = 0
  AND SYSDATETIME() < @deadline
BEGIN
    SELECT TOP (1)
        @lock_description = l.resource_description,
        @lock_status = l.request_status
    FROM sys.dm_tran_locks AS l
    WHERE l.request_session_id = @candidate_session
      AND l.resource_type = N'APPLICATION';

    IF EXISTS
    (
        SELECT 1
        FROM sys.dm_tran_locks AS l
        WHERE l.request_session_id = @candidate_session
          AND l.resource_type = N'APPLICATION'
          AND l.request_status = N'WAIT'
          AND l.resource_description LIKE N'%sp_HeapDoctor_QueueHeapRebuild%'
    )
        SET @wait_seen = 1;
    ELSE
        WAITFOR DELAY '00:00:00.100';
END;

IF @candidate_session IS NOT NULL AND @wait_seen = 1
    RAISERROR(N'PASS 71B: procedure session waited on the queue DDL application lock.', 10, 1) WITH NOWAIT;
ELSE
BEGIN
    DECLARE @wait_details nvarchar(512) = N'candidate='
        + COALESCE(CONVERT(nvarchar(20), @candidate_session), N'NULL')
        + N' last resource=' + COALESCE(@lock_description, N'NULL')
        + N' status=' + COALESCE(@lock_status, N'NULL');
    RAISERROR(N'FAIL 71B: no procedure session wait on the queue DDL application lock was observed (%s).',
        10, 1, @wait_details) WITH NOWAIT;
END;

IF @lock_result >= 0
BEGIN
    DECLARE @release_result integer;
    EXECUTE @release_result = sys.sp_releaseapplock
        @Resource = N'sp_HeapDoctor_QueueHeapRebuild_DDL',
        @LockOwner = N'Session';
    IF @release_result >= 0
        RAISERROR(N'PASS 71C: primary session released the queue DDL application lock.', 10, 1) WITH NOWAIT;
    ELSE
        RAISERROR(N'FAIL 71C: primary session could not release the queue DDL application lock.', 10, 1) WITH NOWAIT;
END
ELSE
    RAISERROR(N'FAIL 71C: no application lock was held to release.', 10, 1) WITH NOWAIT;

SET @deadline = DATEADD(SECOND, 45, SYSDATETIME());
WHILE NOT EXISTS (SELECT 1 FROM dbo.MultiSession238Signal WHERE EventName = 'DONE')
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF EXISTS (SELECT 1 FROM dbo.MultiSession238Signal WHERE EventName = 'DONE')
    RAISERROR(N'PASS 71D: sidecar procedure session completed before the deadline.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 71D: sidecar procedure session did not complete before the deadline.', 10, 1) WITH NOWAIT;

DROP TABLE dbo.MultiSession238Signal;
GO
