/*
Amazon RDS for SQL Server compatibility.

RDS never grants sysadmin, so the procedure is installed in a user database and run
by a login with a fixed set of server permissions.  RDS also has an internal rdsadmin
database that appears in sys.databases but is not the customer's to maintain.

This is a simulation.  It uses a login holding the server permissions AWS documents for
the master user that matter here, on an ordinary instance.

78A/78B: rdsadmin is neither scanned nor permission-checked.
78C:     that login can install the procedure in a user database and rebuild with it.
78D:     the sysadmin install in master is still marked as a system object.

Requires: sysadmin (CREATE LOGIN, CREATE DATABASE, IMPERSONATE).
*/
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
USE master;
GO
IF DB_ID(N'rdsadmin') IS NOT NULL DROP DATABASE rdsadmin;
IF DB_ID(N'HDRdsUtility') IS NOT NULL DROP DATABASE HDRdsUtility;
IF SUSER_ID(N'heapdoctor_rdslike') IS NOT NULL DROP LOGIN heapdoctor_rdslike;
GO
CREATE DATABASE rdsadmin;
CREATE DATABASE HDRdsUtility;
CREATE LOGIN heapdoctor_rdslike WITH PASSWORD = N'Rd#2026_HeapDoctor!', CHECK_POLICY = OFF;
GRANT ALTER TRACE, VIEW SERVER STATE, VIEW ANY DATABASE, VIEW ANY DEFINITION TO heapdoctor_rdslike;
GO
USE HDRdsUtility;
CREATE USER heapdoctor_rdslike FOR LOGIN heapdoctor_rdslike;
ALTER ROLE db_owner ADD MEMBER heapdoctor_rdslike;
GO
USE HeapDoctorTest;
CREATE USER heapdoctor_rdslike FOR LOGIN heapdoctor_rdslike;
ALTER ROLE db_owner ADD MEMBER heapdoctor_rdslike;
GO
/* A heap with forwarded records, so a scan of rdsadmin would return a target. */
USE rdsadmin;
CREATE TABLE dbo.RdsInternalHeap (id integer NOT NULL, payload varchar(4000) NOT NULL);
INSERT INTO dbo.RdsInternalHeap (id, payload)
SELECT TOP (3000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'a'
FROM sys.all_objects AS a CROSS JOIN sys.all_objects AS b;
UPDATE dbo.RdsInternalHeap SET payload = REPLICATE('x', 3000);
GO
USE HeapDoctorTest;
GO

/*#region 78A-SCAN*/
SELECT * INTO #Rds78 FROM dbo.ResultsTemplate WHERE 1 = 0;

INSERT INTO #Rds78
EXECUTE dbo.sp_HeapDoctor
    @Databases  = N'HeapDoctorTest, rdsadmin',
    @PlanOnly   = 1,
    @CpuSource  = N'NONE',
    @MinPages   = 1,
    @TopN       = 500,
    @LogToTable = N'N';

IF  EXISTS (SELECT 1 FROM #Rds78 WHERE database_name = N'HeapDoctorTest')
AND NOT EXISTS (SELECT 1 FROM #Rds78 WHERE database_name = N'rdsadmin')
    RAISERROR(N'PASS 78A: rdsadmin is not scanned and the other database still is.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 78A: rdsadmin was scanned, or the other database returned nothing.', 10, 1) WITH NOWAIT;
GO
/*#endregion*/

/*#region 78B-PERMISSION-CHECK*/
CREATE TABLE #Perm78
(
    database_name   sysname       NOT NULL,
    permission_name nvarchar(128) NOT NULL,
    granted         nvarchar(1)   NOT NULL
);

INSERT INTO #Perm78 (database_name, permission_name, granted)
EXECUTE dbo.sp_HeapDoctor
    @CheckPermissionsOnly = 1,
    @Databases            = N'USER_DATABASES';

IF  EXISTS (SELECT 1 FROM #Perm78 WHERE database_name = N'HeapDoctorTest')
AND NOT EXISTS (SELECT 1 FROM #Perm78 WHERE database_name = N'rdsadmin')
    RAISERROR(N'PASS 78B: the permission check skips rdsadmin and covers the other databases.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 78B: the permission check covers rdsadmin, or misses the other databases.', 10, 1) WITH NOWAIT;
GO
/*#endregion*/

/*#region 78C-INSTALL-AND-REBUILD*/
DECLARE
    @definition nvarchar(max) = (SELECT m.definition FROM master.sys.sql_modules AS m
                                 WHERE m.object_id = OBJECT_ID(N'master.dbo.sp_HeapDoctor')),
    @impersonated bit = 0,
    @is_sysadmin integer = NULL,
    @found integer = NULL,
    @succeeded integer = NULL,
    @failed integer = NULL,
    @error nvarchar(2000) = NULL,
    @message nvarchar(2047);

BEGIN TRY
    EXECUTE AS LOGIN = N'heapdoctor_rdslike';
    SET @impersonated = 1;
    SET @is_sysadmin = IS_SRVROLEMEMBER(N'sysadmin');

    EXECUTE HDRdsUtility.sys.sp_executesql @definition;

    EXECUTE HDRdsUtility.dbo.sp_HeapDoctor
        @Databases    = N'HeapDoctorTest',
        @Tables       = N'dbo.HeapA',
        @PlanOnly     = 0,
        @CpuSource    = N'NONE',
        @MinPages     = 1,
        @LogToTable   = N'N',
        @TargetsFound = @found OUTPUT,
        @Succeeded    = @succeeded OUTPUT,
        @Failed       = @failed OUTPUT;

    REVERT;
    SET @impersonated = 0;
END TRY
BEGIN CATCH
    SET @error = LEFT(ERROR_MESSAGE(), 1500);
    IF @impersonated = 1 REVERT;
END CATCH;

IF @error IS NULL AND @is_sysadmin = 0 AND @found = 1 AND @succeeded = 1 AND @failed = 0
    RAISERROR(N'PASS 78C: a login without sysadmin installed the procedure in a user database and rebuilt a heap.', 10, 1) WITH NOWAIT;
ELSE
BEGIN
    SET @message = CONCAT(N'FAIL 78C: found=', @found, N' succeeded=', @succeeded, N' failed=', @failed,
                          N' sysadmin=', @is_sysadmin, N' error=', @error);
    RAISERROR(N'%s', 10, 1, @message) WITH NOWAIT;
END;
GO
/*#endregion*/

/*#region 78D-MASTER-STILL-MARKED*/
IF EXISTS (SELECT 1 FROM master.sys.procedures WHERE name = N'sp_HeapDoctor' AND is_ms_shipped = 1)
    RAISERROR(N'PASS 78D: the copy in master is marked as a system object.', 10, 1) WITH NOWAIT;
ELSE
    RAISERROR(N'FAIL 78D: the copy in master is not marked, so it would read the wrong catalog.', 10, 1) WITH NOWAIT;
GO
/*#endregion*/

USE master;
GO
DROP DATABASE rdsadmin;
DROP DATABASE HDRdsUtility;
GO
USE HeapDoctorTest;
DROP USER heapdoctor_rdslike;
GO
DROP LOGIN heapdoctor_rdslike;
GO
