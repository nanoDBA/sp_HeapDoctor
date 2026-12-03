SET NOCOUNT ON;
SET XACT_ABORT ON;
SET DEADLOCK_PRIORITY LOW;
IF DB_ID() <> 2
    THROW 50000, N'The storage sampler must connect directly to tempdb.', 1;

/* The launcher waits for the initial sample before starting the suite. */
CREATE TABLE ##HD_PROFILE_CONTROL##
(
    ready bit NOT NULL,
    stop_requested bit NOT NULL,
    suite_exit_code integer NULL
);
INSERT INTO ##HD_PROFILE_CONTROL## (ready, stop_requested, suite_exit_code)
VALUES (0, 0, NULL);

CREATE TABLE #LogStage
(
    database_name sysname NULL,
    log_size_mb float NULL,
    log_space_used_percent float NULL,
    status integer NULL
);

DECLARE @sample_id integer = 0;
DECLARE @sample_utc datetime2(3);
DECLARE @first_sample_utc datetime2(3);
DECLARE @deadline datetime2(3) = DATEADD(MINUTE, 155, SYSUTCDATETIME());
DECLARE @suite_exit_code integer;
DECLARE @final_sample bit;

WHILE 1 = 1
BEGIN
    /* Read the stop marker first. The last sample must be after suite exit. */
    SELECT @final_sample = stop_requested, @suite_exit_code = suite_exit_code
    FROM ##HD_PROFILE_CONTROL##;
    IF SYSUTCDATETIME() >= @deadline
        THROW 50000, N'Storage sampler exceeded its time budget.', 1;

    SET @sample_utc = SYSUTCDATETIME();
    SET @sample_id += 1;
    IF @sample_id = 1 SET @first_sample_utc = @sample_utc;

    /* Each SELECT emits complete, bounded JSON lines without buffering them in tempdb. */
    ;WITH current_files AS
    (
        SELECT database_id, file_id, file_guid, name, type_desc, size, state
        FROM sys.master_files
        WHERE database_id <> DB_ID()
        UNION ALL
        SELECT DB_ID(), file_id, file_guid, name, type_desc, size, state
        FROM sys.database_files
    )
    SELECT CONVERT(nvarchar(4000), (SELECT N'file' AS kind, @sample_id AS sample_id, @sample_utc AS sample_utc,
             d.name AS database_name, d.create_date AS database_create_date, f.database_id, f.file_id,
             f.file_guid, f.name AS logical_name, f.type_desc AS file_type, CONVERT(bigint, f.size) * 8192 AS size_bytes,
             vfs.num_of_bytes_written AS bytes_written_total
             FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)) AS profile_json
    FROM current_files AS f
    INNER JOIN sys.databases AS d ON d.database_id = f.database_id
    INNER JOIN sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
        ON vfs.database_id = f.database_id AND vfs.file_id = f.file_id
    WHERE f.state = 0 AND f.type_desc IN (N'ROWS', N'LOG')
    ORDER BY d.name, f.file_id;

    /* One pass across database logs. Individual per-database DMVs would need separate context switches. */
    TRUNCATE TABLE #LogStage;
    INSERT INTO #LogStage (database_name, log_size_mb, log_space_used_percent, status)
    EXECUTE (N'DBCC SQLPERF(LOGSPACE) WITH NO_INFOMSGS');
    SELECT CONVERT(nvarchar(4000), (SELECT N'log' AS kind, @sample_id AS sample_id, @sample_utc AS sample_utc,
             l.database_name, CONVERT(bigint, l.log_size_mb * 1048576.0) AS log_size_bytes,
             CONVERT(bigint, l.log_size_mb * 1048576.0 * l.log_space_used_percent / 100.0) AS log_used_bytes,
             l.log_space_used_percent AS log_used_percent
             FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS profile_json
    FROM #LogStage AS l
    WHERE l.database_name IS NOT NULL
    ORDER BY l.database_name;

    ;WITH space_used AS
    (
        SELECT SUM(CONVERT(bigint, user_object_reserved_page_count)) * 8192 AS user_object_bytes,
               SUM(CONVERT(bigint, internal_object_reserved_page_count)) * 8192 AS internal_object_bytes,
               SUM(CONVERT(bigint, version_store_reserved_page_count)) * 8192 AS version_store_bytes,
               SUM(CONVERT(bigint, unallocated_extent_page_count)) * 8192 AS unallocated_bytes,
               SUM(CONVERT(bigint, allocated_extent_page_count)) * 8192 AS space_in_use_bytes
        FROM sys.dm_db_file_space_usage
    )
    SELECT CONVERT(nvarchar(4000), (SELECT N'tempdb' AS kind, @sample_id AS sample_id, @sample_utc AS sample_utc,
             t.user_object_bytes, t.internal_object_bytes, t.version_store_bytes, t.unallocated_bytes,
             t.space_in_use_bytes,
             COALESCE((SELECT SUM(CONVERT(bigint, persistent_version_store_size_kb)) * 1024
                       FROM sys.dm_tran_persistent_version_store_stats
                       WHERE database_id = DB_ID()), 0) AS persistent_version_store_bytes
             FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS profile_json
    FROM space_used AS t;

    SELECT CONVERT(nvarchar(4000), (SELECT N'memory' AS kind, @sample_id AS sample_id, @sample_utc AS sample_utc,
             m.physical_memory_in_use_kb, m.memory_utilization_percentage AS memory_utilization_percent,
             m.available_commit_limit_kb,
             m.process_physical_memory_low, m.process_virtual_memory_low
             FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS profile_json
    FROM sys.dm_os_process_memory AS m;

    SELECT CONVERT(nvarchar(4000), (SELECT N'wait' AS kind, @sample_id AS sample_id, @sample_utc AS sample_utc,
             w.wait_type, w.wait_time_ms
             FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS profile_json
    FROM sys.dm_os_wait_stats AS w
    WHERE w.wait_type = N'WRITELOG'
       OR w.wait_type LIKE N'PAGEIOLATCH[_]%'
       OR w.wait_type = N'IO_COMPLETION'
    ORDER BY w.wait_type;

    IF @sample_id = 1 UPDATE ##HD_PROFILE_CONTROL## SET ready = 1;
    IF @final_sample = 1 BREAK;

    WAITFOR DELAY '00:00:10';
END;

SELECT CONVERT(nvarchar(4000), (SELECT N'run_end' AS kind, SYSUTCDATETIME() AS sample_utc,
         @suite_exit_code AS suite_exit_code, @sample_id AS sample_count,
         @first_sample_utc AS first_sample_utc, @sample_utc AS last_sample_utc
         FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS profile_json;
GO
