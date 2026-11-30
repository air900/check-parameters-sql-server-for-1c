-- Сбор счётчиков активных запросов SQL Server.
-- Ошибка среза сохраняется отдельно и не прерывает основной сбор (sqlcmd запускается с -b).
BEGIN TRY
-- Для среза требуются DMV, доступные с SQL Server 2016 SP1.
IF CONVERT(INT, SERVERPROPERTY('ProductMajorVersion')) > 13
   OR (CONVERT(INT, SERVERPROPERTY('ProductMajorVersion')) = 13
       AND CONVERT(INT, SERVERPROPERTY('ProductBuild')) >= 4001)
BEGIN
    EXEC sys.sp_executesql N'
        SET ANSI_WARNINGS ON;
        SET ARITHABORT ON;
        SET LOCK_TIMEOUT 2000;

        DECLARE @requests TABLE (
            session_id SMALLINT, request_id INT, start_time DATETIME, plan_handle VARBINARY(64),
            database_id INT, program_name NVARCHAR(256), status NVARCHAR(120), cpu_time BIGINT,
            logical_reads BIGINT, reads BIGINT, writes BIGINT, blocking_session_id SMALLINT,
            wait_type NVARCHAR(120), wait_time INT, dop INT, wait_resource NVARCHAR(512),
            blocker_program NVARCHAR(256), blocker_host NVARCHAR(256), blocker_status NVARCHAR(120)
        );
        DECLARE @samples TABLE (
            sample_no TINYINT, captured_at DATETIME2, session_id SMALLINT, request_id INT,
            start_time DATETIME, plan_handle VARCHAR(260), db NVARCHAR(256), program_name NVARCHAR(256),
            status NVARCHAR(120), cpu_time BIGINT, logical_reads BIGINT, reads BIGINT, writes BIGINT,
            blocking_session_id SMALLINT, wait_type NVARCHAR(120), wait_ms INT, dop INT,
            elapsed_sec INT, cpu_cores INT, maxdop INT, tempdb_mb DECIMAL(20,1),
            tempdb_total_mb BIGINT, tempdb_internal_mb BIGINT, tempdb_free_mb BIGINT, disk_free_mb BIGINT,
            wait_resource NVARCHAR(512), blocker_program NVARCHAR(256), blocker_host NVARCHAR(256),
            blocker_status NVARCHAR(120), session_waits NVARCHAR(MAX), steps NVARCHAR(MAX)
        );
        DECLARE @server_waits TABLE (
            sample_no TINYINT, wait_type NVARCHAR(60), wait_time_ms BIGINT, waiting_tasks_count BIGINT,
            PRIMARY KEY (sample_no, wait_type)
        );
        DECLARE @files TABLE (
            sample_no TINYINT, database_id SMALLINT, file_id SMALLINT, file_guid UNIQUEIDENTIFIER,
            file_handle VARBINARY(8), sample_ms BIGINT, db NVARCHAR(128), name NVARCHAR(128), file_type NVARCHAR(60),
            path NVARCHAR(260), reads BIGINT, writes BIGINT, read_stall_ms BIGINT, write_stall_ms BIGINT,
            PRIMARY KEY (sample_no, database_id, file_id)
        );
        DECLARE @sample_no TINYINT = CASE WHEN @include_context = 3 THEN 2 ELSE 1 END, @captured_at DATETIME2;
        DECLARE @sample_times TABLE (sample_no TINYINT PRIMARY KEY, captured_at DATETIME2);
        DECLARE @context_start DATETIME2, @context_end DATETIME2;
        DECLARE @total_mb BIGINT, @internal_mb BIGINT, @free_mb BIGINT, @disk_mb BIGINT;

        IF @include_context = 3
        BEGIN
            SELECT @context_start = start_time FROM #diag_obs_started;
            IF @context_start IS NULL RETURN;
            INSERT INTO @server_waits SELECT * FROM #diag_obs_waits;
            INSERT INTO @files SELECT * FROM #diag_obs_files;
        END;

        WHILE @sample_no <= @sample_count
        BEGIN
            SET @captured_at = SYSUTCDATETIME();
            IF @include_context < 2
            BEGIN
                INSERT INTO @requests
                SELECT TOP (5) r.session_id, r.request_id, r.start_time, r.plan_handle, r.database_id,
                       LEFT(s.program_name, 256), LEFT(r.status, 120), r.cpu_time, r.logical_reads, r.reads, r.writes,
                       r.blocking_session_id, LEFT(r.wait_type, 120), r.wait_time, r.dop, LEFT(NULLIF(r.wait_resource, N''''), 512),
                       LEFT(bs.program_name, 256), LEFT(bs.host_name, 256), LEFT(bs.status, 120)
                FROM sys.dm_exec_requests r
                JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
                LEFT JOIN sys.dm_exec_sessions bs ON bs.session_id = r.blocking_session_id
                WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
                  AND (@database IS NULL OR r.database_id = @database)
                  AND ISNULL(r.wait_type, N'''') NOT IN (N''WAITFOR'', N''BROKER_RECEIVE_WAITFOR'')
                  AND DATEDIFF(SECOND, r.start_time, GETDATE()) > 5
                ORDER BY CASE WHEN s.program_name LIKE N''1CV8%'' THEN 0 ELSE 1 END,
                         r.start_time, r.session_id, r.request_id;
                IF @@ROWCOUNT = 0 AND @sample_no = 1 BREAK;
            END;

            IF @include_context = 1
                INSERT INTO @sample_times VALUES (@sample_no, @captured_at);
            IF @include_context IN (2, 3)
                OR (@include_context = 1 AND @sample_count > 1 AND @sample_no IN (1, @sample_count))
            BEGIN
                IF @sample_no = 1 SET @context_start = @captured_at;
                ELSE SET @context_end = @captured_at;

                INSERT INTO @server_waits
                SELECT @sample_no, LEFT(wait_type, 60), wait_time_ms, waiting_tasks_count
                FROM sys.dm_os_wait_stats;

                INSERT INTO @files
                SELECT @sample_no, v.database_id, v.file_id, mf.file_guid, CONVERT(VARBINARY(8), v.file_handle), v.sample_ms,
                       LEFT(DB_NAME(v.database_id), 128), LEFT(mf.name, 128), LEFT(mf.type_desc, 60), LEFT(mf.physical_name, 260),
                       v.num_of_reads, v.num_of_writes, v.io_stall_read_ms, v.io_stall_write_ms
                FROM sys.dm_io_virtual_file_stats(NULL, NULL) v
                JOIN sys.master_files mf ON mf.database_id = v.database_id AND mf.file_id = v.file_id
                WHERE mf.type IN (0, 1);
            END;
            IF EXISTS (SELECT 1 FROM @requests)
            BEGIN
                SELECT @total_mb = SUM(total_page_count) / 128,
                       @internal_mb = SUM(internal_object_reserved_page_count) / 128,
                       @free_mb = SUM(unallocated_extent_page_count) / 128
                FROM tempdb.sys.dm_db_file_space_usage;
                SELECT @disk_mb = MIN(v.available_bytes) / 1048576
                FROM tempdb.sys.database_files f CROSS APPLY sys.dm_os_volume_stats(2, f.file_id) v
                WHERE f.type = 0;
            END;

            INSERT INTO @samples
            SELECT @sample_no, @captured_at, r.session_id, r.request_id, r.start_time,
                   CONVERT(VARCHAR(260), r.plan_handle, 1), LEFT(DB_NAME(r.database_id), 256), r.program_name,
                   r.status, r.cpu_time, r.logical_reads, r.reads, r.writes,
                   r.blocking_session_id, r.wait_type, r.wait_time, r.dop,
                   DATEDIFF(SECOND, r.start_time, GETDATE()),
                   (SELECT cpu_count FROM sys.dm_os_sys_info),
                   (SELECT CONVERT(INT, value_in_use) FROM sys.configurations WHERE name = ''max degree of parallelism''),
                   td.pages / 128.0, @total_mb, @internal_mb, @free_mb, @disk_mb,
                   r.wait_resource, r.blocker_program, r.blocker_host, r.blocker_status,
                   (SELECT TOP (8)
                        w.wait_type, w.wait_time_ms, w.waiting_tasks_count, w.signal_wait_time_ms
                    FROM sys.dm_exec_session_wait_stats w
                    WHERE w.session_id = r.session_id AND w.waiting_tasks_count > 0
                    ORDER BY w.wait_time_ms DESC, w.wait_type FOR JSON PATH, INCLUDE_NULL_VALUES),
                   (SELECT TOP (8) qp.node_id,
                        MAX(qp.physical_operator_name) AS operator,
                        MAX(CASE WHEN qp.object_id <> 0 THEN
                            OBJECT_NAME(qp.object_id, CASE WHEN qp.database_id > 0 THEN qp.database_id ELSE 2 END)
                        END) AS table_name,
                        SUM(qp.row_count) AS actual_rows,
                        MAX(CASE WHEN qp.estimate_row_count > 0 THEN qp.estimate_row_count END) AS estimated_rows,
                        SUM(CONVERT(DECIMAL(38,0), qp.rebind_count) + qp.rewind_count) AS repeats,
                        MIN(qp.rebind_count) AS rebind_min,
                        MIN(qp.rewind_count) AS rewind_min,
                        COUNT_BIG(*) AS threads,
                        SUM(qp.logical_read_count) AS logical_reads
                    FROM sys.dm_exec_query_profiles qp
                    WHERE qp.session_id = r.session_id AND qp.request_id = r.request_id
                      AND qp.plan_handle = r.plan_handle
                      AND EXISTS (SELECT 1 FROM sys.dm_exec_requests active
                                  WHERE active.session_id = r.session_id AND active.request_id = r.request_id
                                    AND active.start_time = r.start_time AND active.plan_handle = r.plan_handle)
                    GROUP BY qp.node_id
                    ORDER BY actual_rows DESC, qp.node_id FOR JSON PATH, INCLUDE_NULL_VALUES)
            FROM @requests r
            OUTER APPLY (SELECT SUM(t.internal_objects_alloc_page_count + t.user_objects_alloc_page_count
                                    - t.internal_objects_dealloc_page_count - t.user_objects_dealloc_page_count) AS pages
                          FROM tempdb.sys.dm_db_task_space_usage t
                          WHERE t.session_id = r.session_id) td;
            DELETE FROM @requests;
            IF @sample_no < @sample_count WAITFOR DELAY ''00:00:07'';
            SET @sample_no += 1;
        END;

        IF @include_context = 2
        BEGIN
            INSERT INTO #diag_obs_waits SELECT * FROM @server_waits;
            INSERT INTO #diag_obs_files SELECT * FROM @files;
            INSERT INTO #diag_obs_started (start_time) VALUES (@context_start);
            RETURN;
        END;
        IF @include_context < 2
        SELECT @result = COALESCE((
            SELECT CASE WHEN @sample_count > 1 THEN s.sample_no END AS sample_no,
                   s.captured_at, s.session_id, s.request_id, s.start_time,
                   s.plan_handle, s.db, s.program_name, s.status, s.cpu_time, s.logical_reads, s.reads, s.writes,
                   s.blocking_session_id, s.wait_type, s.wait_ms, s.dop, s.elapsed_sec, s.cpu_cores, s.maxdop,
                   s.tempdb_mb, s.tempdb_total_mb, s.tempdb_internal_mb, s.tempdb_free_mb, s.disk_free_mb,
                   s.wait_resource, s.blocker_program, s.blocker_host, s.blocker_status,
                   DATEDIFF_BIG(MILLISECOND, p.captured_at, s.captured_at) AS interval_ms,
                   CASE WHEN s.cpu_time >= p.cpu_time THEN s.cpu_time - p.cpu_time END AS cpu_delta_ms,
                   CASE WHEN s.logical_reads >= p.logical_reads THEN s.logical_reads - p.logical_reads END AS logical_reads_delta,
                   CASE WHEN s.reads >= p.reads THEN s.reads - p.reads END AS reads_delta,
                   CASE WHEN s.writes >= p.writes THEN s.writes - p.writes END AS writes_delta,
                   JSON_QUERY(s.session_waits) AS session_waits, JSON_QUERY(s.steps) AS steps
            FROM @samples s
            LEFT JOIN @samples p ON p.sample_no = s.sample_no - 1
              AND p.session_id = s.session_id AND p.request_id = s.request_id AND p.start_time = s.start_time
              AND p.captured_at < s.captured_at
            ORDER BY s.sample_no, s.start_time, s.session_id, s.request_id
            FOR JSON PATH
        ), N''[]'');
        IF @context_end IS NOT NULL
        BEGIN
            SELECT @context = (
                SELECT @context_start AS start_time, @context_end AS end_time,
                    JSON_QUERY((SELECT sample_no, captured_at FROM @sample_times ORDER BY sample_no FOR JSON PATH)) AS sample_times,
                    JSON_QUERY((
                        SELECT TOP (10) w.wait_type, d.wait_time_ms, d.waiting_tasks_count
                        FROM @server_waits w
                        JOIN @server_waits p ON p.sample_no = 1 AND p.wait_type = w.wait_type
                        CROSS APPLY (VALUES (w.wait_time_ms - p.wait_time_ms,
                                             w.waiting_tasks_count - p.waiting_tasks_count)) d(wait_time_ms, waiting_tasks_count)
                        WHERE @context_end > @context_start AND w.sample_no = @sample_count AND d.wait_time_ms > 0
                          AND NOT EXISTS (
                              SELECT 1 FROM @server_waits before_wait
                              LEFT JOIN @server_waits after_wait ON after_wait.sample_no = @sample_count AND after_wait.wait_type = before_wait.wait_type
                              WHERE before_wait.sample_no = 1 AND (after_wait.wait_type IS NULL
                                    OR after_wait.wait_time_ms < before_wait.wait_time_ms
                                    OR after_wait.waiting_tasks_count < before_wait.waiting_tasks_count)
                          )
                          AND w.wait_type NOT IN (N''WAITFOR'', N''SLEEP_SYSTEMTASK'', N''LAZYWRITER_SLEEP'', N''CHECKPOINT_QUEUE'', N''LOGMGR_QUEUE'',
                              N''REQUEST_FOR_DEADLOCK_SEARCH'', N''XE_TIMER_EVENT'', N''XE_DISPATCHER_WAIT'', N''SQLTRACE_INCREMENTAL_FLUSH_SLEEP'',
                              N''SP_SERVER_DIAGNOSTICS_SLEEP'', N''DIRTY_PAGE_POLL'', N''BROKER_TO_FLUSH'', N''BROKER_TASK_STOP'', N''BROKER_EVENTHANDLER'',
                              N''CLR_AUTO_EVENT'', N''CLR_MANUAL_EVENT'', N''DISPATCHER_QUEUE_SEMAPHORE'', N''FT_IFTS_SCHEDULER_IDLE_WAIT'',
                              N''HADR_FILESTREAM_IOMGR_IOCOMPLETION'', N''ONDEMAND_TASK_QUEUE'', N''QDS_PERSIST_TASK_MAIN_LOOP_SLEEP'',
                              N''QDS_ASYNC_QUEUE'', N''SOS_WORK_DISPATCHER'', N''PREEMPTIVE_XE_DISPATCHER'', N''SLEEP_BPOOL_STEAL'')
                        ORDER BY d.wait_time_ms DESC, w.wait_type FOR JSON PATH, INCLUDE_NULL_VALUES
                    )) AS server_waits,
                    JSON_QUERY((
                        SELECT v.db, v.name AS [file], v.file_type, v.path,
                               d.reads, d.writes, d.read_stall_ms, d.write_stall_ms
                        FROM @files v
                        JOIN @files p ON p.sample_no = 1 AND p.database_id = v.database_id AND p.file_id = v.file_id
                          AND (p.file_guid = v.file_guid OR (p.file_guid IS NULL AND v.file_guid IS NULL))
                          AND p.file_handle = v.file_handle AND p.path = v.path AND p.file_type = v.file_type
                        CROSS APPLY (VALUES (v.reads - p.reads, v.writes - p.writes,
                                             v.read_stall_ms - p.read_stall_ms, v.write_stall_ms - p.write_stall_ms))
                            d(reads, writes, read_stall_ms, write_stall_ms)
                        WHERE @context_end > @context_start AND v.sample_no = @sample_count AND v.sample_ms > p.sample_ms
                          AND d.reads >= 0 AND d.writes >= 0 AND d.read_stall_ms >= 0 AND d.write_stall_ms >= 0
                          AND (d.reads > 0 OR d.writes > 0)
                        ORDER BY d.read_stall_ms * 1.0 + d.write_stall_ms DESC, v.database_id, v.file_id
                        FOR JSON PATH, INCLUDE_NULL_VALUES
                    )) AS file_io
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END;',
        N'@database INT, @sample_count TINYINT, @include_context TINYINT, @result NVARCHAR(MAX) OUTPUT,
          @context NVARCHAR(MAX) OUTPUT',
        @activity_database, @activity_sample_count, @activity_include_context, @activity OUTPUT, @activity_context OUTPUT;
END;
END TRY
BEGIN CATCH
    SET @activity = NULL;
    SET @activity_context = NULL;
    SET @activity_error_number = ERROR_NUMBER();
    SET @activity_error_message = ERROR_MESSAGE();
END CATCH;
