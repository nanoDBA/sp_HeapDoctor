/*
Test 72 sidecar for #197.  The transaction holds a shared table lock while the
primary session runs the target rebuild and observes its Sch-M request.
*/
SET NOCOUNT ON;
USE HeapDoctorTest;
GO

DECLARE @deadline datetime2(3) = DATEADD(SECOND, 30, SYSDATETIME());
WHILE OBJECT_ID(N'dbo.MultiSession197Signal', N'U') IS NULL
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF OBJECT_ID(N'dbo.MultiSession197Signal', N'U') IS NULL
BEGIN
    RAISERROR(N'FAIL 72G: primary session did not create the signal table.', 10, 1) WITH NOWAIT;
    RETURN;
END;

SET @deadline = DATEADD(SECOND, 30, SYSDATETIME());
WHILE NOT EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'READY')
  AND SYSDATETIME() < @deadline
    WAITFOR DELAY '00:00:00.100';

IF NOT EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'READY')
BEGIN
    RAISERROR(N'FAIL 72G: primary session did not finish preparing the heaps.', 10, 1) WITH NOWAIT;
    RETURN;
END;

INSERT dbo.MultiSession197Signal (EventName, SessionID) VALUES ('BLOCKER_STARTING', @@SPID);

DECLARE @dummy integer;
DECLARE @target_name sysname;
DECLARE @main_session smallint = NULL;
DECLARE @wait_seen bit = 0;
DECLARE @main_done bit = 0;
SET @deadline = DATEADD(SECOND, 60, SYSDATETIME());
SELECT @target_name = TargetName
FROM dbo.MultiSession197Signal
WHERE EventName = 'READY';

BEGIN TRY
    BEGIN TRANSACTION;
    DECLARE @lock_sql nvarchar(max) = N'SELECT TOP (1) @value = ID FROM dbo.'
        + QUOTENAME(@target_name) + N' WITH (TABLOCK, HOLDLOCK);';
    EXECUTE sys.sp_executesql @lock_sql, N'@value integer OUTPUT', @value = @dummy OUTPUT;

    WHILE @main_done = 0 AND SYSDATETIME() < @deadline
    BEGIN
        SELECT @main_session = SessionID
        FROM dbo.MultiSession197Signal
        WHERE EventName = 'MAIN_CALLING';

        IF @main_session IS NOT NULL
           AND EXISTS
           (
               SELECT 1
               FROM sys.dm_tran_locks AS l
               WHERE l.request_session_id = @main_session
                 AND l.resource_database_id = DB_ID()
                 AND l.resource_type = N'OBJECT'
                 AND l.resource_associated_entity_id = OBJECT_ID(N'dbo.' + QUOTENAME(@target_name))
                 AND l.request_mode = N'Sch-M'
                 AND l.request_status = N'WAIT'
           )
            SET @wait_seen = 1;

        IF EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'MAIN_DONE')
            SET @main_done = 1;
        ELSE
            WAITFOR DELAY '00:00:00.100';
    END;

    ROLLBACK TRANSACTION;
    INSERT dbo.MultiSession197Signal (EventName, SessionID) VALUES ('RELEASED', @@SPID);

    IF @wait_seen = 1 AND @main_done = 1
        RAISERROR(N'PASS 72G: blocker held the target lock through the rebuild wait and then rolled back.', 10, 1) WITH NOWAIT;
    ELSE
        RAISERROR(N'FAIL 72G: no target Sch-M wait was observed before blocker release.', 10, 1) WITH NOWAIT;
END TRY
BEGIN CATCH
    IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
    IF NOT EXISTS (SELECT 1 FROM dbo.MultiSession197Signal WHERE EventName = 'RELEASED')
        INSERT dbo.MultiSession197Signal (EventName, SessionID) VALUES ('RELEASED', @@SPID);
    RAISERROR(N'FAIL 72G: blocker session raised an unexpected SQL error.', 10, 1) WITH NOWAIT;
END CATCH;
GO
