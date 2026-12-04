/* Wait for the committed plan record before changing the non-key index. */
USE HeapDoctorTest;
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
DECLARE @deadline datetime2(7)=DATEADD(second,55,SYSUTCDATETIME()),@plan uniqueidentifier;
WHILE OBJECT_ID('dbo.HD239Signal','U') IS NULL AND SYSUTCDATETIME()<@deadline
    WAITFOR DELAY '00:00:00.100';
IF OBJECT_ID('dbo.HD239Signal','U') IS NOT NULL
BEGIN
    WHILE NOT EXISTS (SELECT 1 FROM dbo.HD239Signal WHERE phase='PLAN_READY') AND SYSUTCDATETIME()<@deadline
        WAITFOR DELAY '00:00:00.100';
    SELECT @plan=plan_id FROM dbo.HD239Signal WHERE phase='PLAN_READY';
END;
IF @plan IS NULL
BEGIN
    RAISERROR(N'FAIL 239S: no committed discovery run was signaled.',10,1) WITH NOWAIT;
    RETURN;
END;
BEGIN TRY
    ALTER INDEX IX_HD239B_Group ON dbo.HD239B DISABLE;
    INSERT INTO dbo.HD239Signal(phase,plan_id) VALUES ('DISABLED',@plan);
    RAISERROR(N'PASS 239S: sidecar committed the non-key disable and signaled the same plan.',10,1) WITH NOWAIT;
END TRY
BEGIN CATCH
    DECLARE @error int=ERROR_NUMBER();
    RAISERROR(N'FAIL 239S: sidecar could not disable the index (error %d).',10,1,@error) WITH NOWAIT;
END CATCH;
