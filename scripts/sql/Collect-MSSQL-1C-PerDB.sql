-- ============================================================================
-- СБОР ДАННЫХ MS SQL Server ПО БАЗЕ 1С
-- ============================================================================
--
-- Запустите скрипт в контексте пользовательской базы, например через sqlcmd -d.
-- Результат: N | Section | Key | Label | Display | Value.
--
-- ============================================================================

SET NOCOUNT ON;

-- @STAGE: статистика и блокировки индексов
-- Распределение ALLOW_PAGE_LOCKS по индексам.
SELECT 400 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
       'statistics' AS "Section",
       '_apl_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'ALLOW_PAGE_LOCKS в БД: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       CONVERT(NVARCHAR(20),
         SUM(CASE WHEN allow_page_locks = 0 THEN 1 ELSE 0 END))
       + N' OFF из ' + CONVERT(NVARCHAR(20), COUNT(*))
       + ' (' + CONVERT(NVARCHAR(20),
           CAST(100.0 * SUM(CASE WHEN allow_page_locks = 0 THEN 1 ELSE 0 END) /
                NULLIF(COUNT(*), 0) AS DECIMAL(5,1))) + ' %)' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"no_page_locks":' + CONVERT(NVARCHAR(20),
             SUM(CASE WHEN allow_page_locks = 0 THEN 1 ELSE 0 END))
         + ',"total_indexes":' + CONVERT(NVARCHAR(20), COUNT(*))
         + ',"pct":' + CONVERT(NVARCHAR(20),
             CAST(100.0 * SUM(CASE WHEN allow_page_locks = 0 THEN 1 ELSE 0 END) /
                  NULLIF(COUNT(*), 0) AS DECIMAL(5,1)))
         + '}'
       ) AS "Value"
FROM sys.indexes
WHERE type IN (1, 2)  -- clustered, nonclustered
  AND DB_ID() > 4  -- только пользовательские базы
HAVING COUNT(*) > 0;
GO

-- Один срез свойств статистики для сводки и списка превышений.
DECLARE @dynamic_threshold BIT;
SELECT @dynamic_threshold = CASE WHEN compatibility_level >= 130 THEN 1 ELSE 0 END
FROM sys.databases WHERE database_id = DB_ID();

IF @dynamic_threshold = 0
BEGIN
    CREATE TABLE #stats_tf (TraceFlag INT, Status INT, [Global] INT, [Session] INT);
    INSERT INTO #stats_tf EXEC ('DBCC TRACESTATUS(2371, -1) WITH NO_INFOMSGS');
    IF EXISTS (SELECT 1 FROM #stats_tf WHERE Status = 1 AND [Global] = 1)
        SET @dynamic_threshold = 1;
    DROP TABLE #stats_tf;
END;

SELECT s.object_id, s.stats_id, s.name, SCHEMA_NAME(t.schema_id) + N'.' + t.name AS table_name,
       sp.rows, sp.unfiltered_rows,
       sp.modification_counter, sp.last_updated,
       DATEDIFF(DAY, sp.last_updated, GETDATE()) AS days_old,
       CASE WHEN sp.rows >= 1000 AND sp.modification_counter > threshold.auto_threshold
            THEN threshold.auto_threshold END AS auto_threshold
INTO #stats_snapshot
FROM sys.stats s
JOIN sys.tables t ON s.object_id = t.object_id
CROSS APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) sp
CROSS APPLY (VALUES (CONVERT(BIGINT, 500 + 0.2 * sp.unfiltered_rows),
                     CONVERT(BIGINT, SQRT(1000.0 * sp.unfiltered_rows))))
    limits(fixed_threshold, dynamic_threshold)
CROSS APPLY (VALUES (CASE
    WHEN @dynamic_threshold = 1 AND limits.dynamic_threshold < limits.fixed_threshold
    THEN limits.dynamic_threshold ELSE limits.fixed_threshold END)) threshold(auto_threshold)
WHERE t.is_ms_shipped = 0 AND DB_ID() > 4;

-- Сводка по статистике текущей базы, с однократным учётом строк каждой таблицы.
;WITH by_table AS (
    SELECT COUNT(*) AS total,
           COUNT(CASE WHEN days_old > 7 AND rows >= 10000 AND modification_counter > 0 THEN 1 END) AS older_7d,
           COUNT(CASE WHEN days_old > 30 AND rows >= 10000 AND modification_counter > 0 THEN 1 END) AS older_30d,
           COUNT(CASE WHEN modification_counter > 0.2 * rows AND rows > 1000 THEN 1 END) AS high_change,
           MAX(CASE WHEN rows >= 10000 AND modification_counter > 0 THEN days_old END) AS max_age_days,
           SUM(modification_counter) AS total_modifications,
           COUNT(auto_threshold) AS auto_stale,
           MAX(CASE WHEN auto_threshold IS NOT NULL THEN unfiltered_rows ELSE 0 END) AS auto_stale_rows
    FROM #stats_snapshot
    GROUP BY object_id
), summary AS (
    SELECT ISNULL(SUM(total), 0) AS total,
           ISNULL(SUM(older_7d), 0) AS older_7d,
           ISNULL(SUM(older_30d), 0) AS older_30d,
           ISNULL(SUM(high_change), 0) AS high_change,
           ISNULL(MAX(max_age_days), 0) AS max_age_days,
           ISNULL(SUM(total_modifications), 0) AS total_modifications,
           ISNULL(SUM(auto_stale), 0) AS auto_stale,
           COUNT(CASE WHEN auto_stale > 0 THEN 1 END) AS auto_stale_tables,
           ISNULL(SUM(auto_stale_rows), 0) AS auto_stale_rows
    FROM by_table
)
SELECT 410 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
       'statistics' AS "Section",
       '_stats_summary_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'Возраст и изменения статистики базы ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       CONVERT(NVARCHAR(20), total) + N' статистик / '
         + CONVERT(NVARCHAR(20), older_7d) + N' значимых старше 7 дн / '
         + CONVERT(NVARCHAR(20), older_30d) + N' значимых старше 30 дн / '
         + CONVERT(NVARCHAR(20), high_change) + N' с >20% изменений / макс возраст значимых '
         + CONVERT(NVARCHAR(20), max_age_days) + N' дн' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"total":'               + CONVERT(NVARCHAR(20), total)
         + ',"older_7d":'            + CONVERT(NVARCHAR(20), older_7d)
         + ',"older_30d":'           + CONVERT(NVARCHAR(20), older_30d)
         + ',"high_change":'         + CONVERT(NVARCHAR(20), high_change)
         + ',"max_age_days":'        + CONVERT(NVARCHAR(20), max_age_days)
         + ',"total_modifications":' + CONVERT(NVARCHAR(20), total_modifications)
         + ',"auto_stale":'          + CONVERT(NVARCHAR(20), auto_stale)
         + ',"auto_stale_tables":'   + CONVERT(NVARCHAR(20), auto_stale_tables)
         + ',"auto_stale_rows":'     + CONVERT(NVARCHAR(20), auto_stale_rows)
         + '}'
       ) AS "Value"
FROM summary;

-- Статистика с наибольшим превышением порога автообновления.
SELECT TOP (20)
       600 + ROW_NUMBER() OVER (ORDER BY rating.ratio DESC, s.object_id, s.stats_id) AS "N",
       'runtime' AS "Section",
       '_stale_stats_' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '_'
         + CONVERT(NVARCHAR(10), s.object_id) + '_'
         + CONVERT(NVARCHAR(10), s.stats_id) AS "Key",
       N'Статистика: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '.'
         + (s.table_name COLLATE DATABASE_DEFAULT) + ' / ' + (s.name COLLATE DATABASE_DEFAULT) AS "Label",
       N'возраст=' + ISNULL(CONVERT(NVARCHAR(20), s.days_old), '?') + N' дн / '
       + N'строк=' + CONVERT(NVARCHAR(20), s.rows)
       + N' / изменений=' + CONVERT(NVARCHAR(20), s.modification_counter) AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"table":"' + (s.table_name COLLATE DATABASE_DEFAULT) + '"'
         + ',"stats":"' + (s.name COLLATE DATABASE_DEFAULT) + '"'
         + ',"last_updated":"' + ISNULL(CONVERT(NVARCHAR(30), s.last_updated, 126), '') + '"'
         + ',"rows":' + CONVERT(NVARCHAR(20), s.rows)
         + ',"modification_counter":' + CONVERT(NVARCHAR(20), s.modification_counter)
         + ',"days_old":' + ISNULL(CONVERT(NVARCHAR(20), s.days_old), 'null')
         + ',"auto_threshold":' + CONVERT(NVARCHAR(20), s.auto_threshold)
         + ',"ratio":' + CONVERT(NVARCHAR(30), rating.ratio)
         + '}'
       ) AS "Value"
FROM #stats_snapshot s
CROSS APPLY (VALUES (CONVERT(DECIMAL(28,8), 1.0 * s.modification_counter / s.auto_threshold))) rating(ratio)
WHERE s.auto_threshold IS NOT NULL
ORDER BY rating.ratio DESC, s.object_id, s.stats_id;
DROP TABLE #stats_snapshot;
GO

-- @STAGE: фрагментация крупных индексов
-- ============================================================================
-- ФРАГМЕНТАЦИЯ ИНДЕКСОВ
-- Режим LIMITED опрашивает только индексы-кандидаты из sys.dm_db_partition_stats.
-- ============================================================================

SET NOCOUNT ON;

IF OBJECT_ID('tempdb..#frag_candidates') IS NOT NULL DROP TABLE #frag_candidates;
IF OBJECT_ID('tempdb..#frag_snapshot') IS NOT NULL DROP TABLE #frag_snapshot;

CREATE TABLE #frag_candidates (
    object_id INT NOT NULL,
    index_id INT NOT NULL,
    table_name NVARCHAR(260) NOT NULL,
    index_name SYSNAME NOT NULL,
    PRIMARY KEY CLUSTERED (object_id, index_id)
);

CREATE TABLE #frag_snapshot (
    object_id INT NOT NULL,
    index_id INT NOT NULL,
    table_name NVARCHAR(260) NOT NULL,
    index_name SYSNAME NOT NULL,
    avg_fragmentation_in_percent FLOAT NULL,
    page_count BIGINT NOT NULL
);

IF DB_ID() > 4
BEGIN
    INSERT INTO #frag_candidates (object_id, index_id, table_name, index_name)
    SELECT ps.object_id,
           ps.index_id,
           OBJECT_SCHEMA_NAME(ps.object_id) + N'.' + OBJECT_NAME(ps.object_id),
           i.name
    FROM sys.dm_db_partition_stats ps WITH (NOLOCK)
    JOIN sys.indexes i WITH (NOLOCK)
      ON i.object_id = ps.object_id AND i.index_id = ps.index_id
    WHERE ps.index_id > 0
      AND i.type IN (1, 2)
      AND i.is_disabled = 0
      AND i.is_hypothetical = 0
      AND i.name IS NOT NULL
      AND OBJECTPROPERTY(ps.object_id, 'IsUserTable') = 1
      AND ISNULL(OBJECTPROPERTY(ps.object_id, 'TableIsMemoryOptimized'), 0) = 0
      AND OBJECT_SCHEMA_NAME(ps.object_id) IS NOT NULL
      AND OBJECT_NAME(ps.object_id) IS NOT NULL
    GROUP BY ps.object_id, ps.index_id, i.name
    HAVING SUM(ps.used_page_count) >= 950;

    BEGIN TRY
        INSERT INTO #frag_snapshot (object_id, index_id, table_name, index_name, avg_fragmentation_in_percent, page_count)
        SELECT c.object_id, c.index_id, c.table_name, c.index_name,
               ips.avg_fragmentation_in_percent, ips.page_count
        FROM #frag_candidates c
        CROSS APPLY sys.dm_db_index_physical_stats(DB_ID(), c.object_id, c.index_id, NULL, 'LIMITED') ips
        WHERE ips.page_count > 1000;
    END TRY
    BEGIN CATCH
        -- Если параллельный DDL удалил одну из таблиц во время чтения, обходим кандидатов поштучно.
        TRUNCATE TABLE #frag_snapshot;
        DECLARE @frag_obj_id INT, @frag_idx_id INT, @frag_tbl_name NVARCHAR(260), @frag_idx_name SYSNAME;
        DECLARE frag_cursor CURSOR LOCAL FAST_FORWARD FOR
            SELECT object_id, index_id, table_name, index_name FROM #frag_candidates;
        OPEN frag_cursor;
        FETCH NEXT FROM frag_cursor INTO @frag_obj_id, @frag_idx_id, @frag_tbl_name, @frag_idx_name;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                INSERT INTO #frag_snapshot (object_id, index_id, table_name, index_name, avg_fragmentation_in_percent, page_count)
                SELECT @frag_obj_id, @frag_idx_id, @frag_tbl_name, @frag_idx_name,
                       ips.avg_fragmentation_in_percent, ips.page_count
                FROM sys.dm_db_index_physical_stats(DB_ID(), @frag_obj_id, @frag_idx_id, NULL, 'LIMITED') ips
                WHERE ips.page_count > 1000;
            END TRY
            BEGIN CATCH
            END CATCH;
            FETCH NEXT FROM frag_cursor INTO @frag_obj_id, @frag_idx_id, @frag_tbl_name, @frag_idx_name;
        END;
        CLOSE frag_cursor;
        DEALLOCATE frag_cursor;
    END CATCH;
END;

-- Сводка по текущей базе.
SELECT 420 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
       'maintenance' AS "Section",
       '_index_fragmentation_summary_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'Фрагментация индексов базы ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       -- ISNULL сохраняет вывод при пустом наборе строк.
       CONVERT(NVARCHAR(20), COUNT(*)) + N' индексов / '
         + CONVERT(NVARCHAR(20), ISNULL(SUM(CASE WHEN ips.avg_fragmentation_in_percent > 30 THEN 1 ELSE 0 END), 0))
           + N' с фрагментацией более 30% / '
         + CONVERT(NVARCHAR(20), ISNULL(SUM(CASE WHEN ips.avg_fragmentation_in_percent BETWEEN 5 AND 30 THEN 1 ELSE 0 END), 0))
           + N' с фрагментацией от 5 до 30% / максимум '
         + CONVERT(NVARCHAR(20), CAST(ISNULL(MAX(ips.avg_fragmentation_in_percent), 0) AS DECIMAL(5,1)))
           + N' %' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"total":'              + CONVERT(NVARCHAR(20), COUNT(*))
         + ',"high_frag_count":'    + CONVERT(NVARCHAR(20), ISNULL(SUM(CASE WHEN ips.avg_fragmentation_in_percent > 30 THEN 1 ELSE 0 END), 0))
         + ',"medium_frag_count":'  + CONVERT(NVARCHAR(20), ISNULL(SUM(CASE WHEN ips.avg_fragmentation_in_percent BETWEEN 5 AND 30 THEN 1 ELSE 0 END), 0))
         + ',"max_frag_pct":'       + CONVERT(NVARCHAR(20), CAST(ISNULL(MAX(ips.avg_fragmentation_in_percent), 0) AS DECIMAL(5,1)))
         + ',"high_frag_size_mb":'  + CONVERT(NVARCHAR(20), ISNULL(SUM(CASE WHEN ips.avg_fragmentation_in_percent > 30 THEN ips.page_count * 8 / 1024 ELSE 0 END), 0))
         + '}'
       ) AS "Value"
FROM #frag_snapshot ips
WHERE DB_ID() > 4;

-- Индексы с наибольшим произведением размера на долю фрагментации.
SELECT 700 + ROW_NUMBER() OVER (ORDER BY ips.avg_fragmentation_in_percent * ips.page_count DESC) AS "N",
       'runtime' AS "Section",
       '_index_top_fragmented_' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '_'
         + CONVERT(NVARCHAR(10), ips.object_id) + '_'
         + CONVERT(NVARCHAR(10), ips.index_id) AS "Key",
       N'Индекс: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '.'
         + (ips.table_name COLLATE DATABASE_DEFAULT) + ' / ' + (ips.index_name COLLATE DATABASE_DEFAULT) AS "Label",
       N'Фрагментация ' + CONVERT(NVARCHAR(20), CAST(ips.avg_fragmentation_in_percent AS DECIMAL(5,1))) + N'% / размер '
       + CONVERT(NVARCHAR(20), ips.page_count * 8 / 1024) + N' MB' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"table":"' + (ips.table_name COLLATE DATABASE_DEFAULT) + '"'
         + ',"index":"' + (ips.index_name COLLATE DATABASE_DEFAULT) + '"'
         + ',"frag_pct":'   + CONVERT(NVARCHAR(20), CAST(ips.avg_fragmentation_in_percent AS DECIMAL(5,1)))
         + ',"page_count":' + CONVERT(NVARCHAR(20), ips.page_count)
         + ',"size_mb":'    + CONVERT(NVARCHAR(20), ips.page_count * 8 / 1024)
         + '}'
       ) AS "Value"
FROM #frag_snapshot ips
WHERE ips.avg_fragmentation_in_percent > 30
  AND DB_ID() > 4
ORDER BY ips.avg_fragmentation_in_percent * ips.page_count DESC
OFFSET 0 ROWS FETCH NEXT 20 ROWS ONLY;

DROP TABLE #frag_snapshot;
DROP TABLE #frag_candidates;
GO

-- @STAGE: параметры базы и сжатие таблиц
-- ============================================================================
-- КРУПНЫЕ ТАБЛИЦЫ БЕЗ СЖАТИЯ
-- sys.dm_db_partition_stats содержит счётчики страниц по разделам.
-- ============================================================================

;WITH sizes AS (
    SELECT object_id,
           SUM(reserved_page_count) AS pages
    FROM sys.dm_db_partition_stats
    GROUP BY object_id
), compression AS (
    -- MAX позволяет определить, включено ли сжатие хотя бы в одном разделе.
    SELECT object_id, MAX(data_compression) AS max_compression
    FROM sys.partitions WITH (NOLOCK)
    GROUP BY object_id
), large_uncompressed AS (
    SELECT t.object_id,
           c.max_compression,
           s.pages * 8 / 1024 AS size_mb
    FROM sizes s
    JOIN compression c ON s.object_id = c.object_id
    JOIN sys.tables t WITH (NOLOCK) ON s.object_id = t.object_id
    WHERE t.is_ms_shipped = 0
      AND s.pages * 8 / 1024 > 10240
      AND c.max_compression = 0                     -- 0 = NONE
)
SELECT 440 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
       'maintenance' AS "Section",
       '_large_uncompressed_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'Крупные несжатые таблицы (>10 ГБ) в БД: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       -- ISNULL сохраняет вывод при пустом наборе строк.
       CONVERT(NVARCHAR(20), COUNT(*)) + N' таблиц / макс '
         + CONVERT(NVARCHAR(20), ISNULL(MAX(size_mb) / 1024, 0)) + N' GB' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"count":'      + CONVERT(NVARCHAR(20), COUNT(*))
         + ',"max_size_mb":'+ CONVERT(NVARCHAR(20), ISNULL(MAX(size_mb), 0))
         + ',"sum_size_mb":'+ CONVERT(NVARCHAR(20), ISNULL(SUM(size_mb), 0))
         + '}'
       ) AS "Value"
FROM large_uncompressed
WHERE DB_ID() > 4;
GO

-- ============================================================================
-- ВЫБРАННЫЕ НАСТРОЙКИ БАЗЫ ДАННЫХ
-- Динамический запрос к sys.database_scoped_configurations выполняется
-- в текущей базе на SQL Server 2016 и новее.
-- ============================================================================

IF CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) >= 13
    AND DB_ID() > 4
BEGIN
    EXEC sp_executesql N'
    SELECT 450 + ROW_NUMBER() OVER (ORDER BY name) AS "N",
           ''instance_config'' AS "Section",
           ''_dsc_'' + LOWER(name COLLATE DATABASE_DEFAULT)
                    + ''_'' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
           N''Настройка "'' + name + N''" для базы '' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
           CONVERT(NVARCHAR(MAX), [value]) AS "Display",
           CONVERT(NVARCHAR(MAX),
             ''{"db":"'' + (DB_NAME() COLLATE DATABASE_DEFAULT) + ''"''
             + '',"name":"'' + name + ''"''
             + '',"value":'' + CONVERT(NVARCHAR(MAX), [value])
             + ''}''
           ) AS "Value"
    FROM sys.database_scoped_configurations
    WHERE (name COLLATE DATABASE_DEFAULT) IN (
        ''LEGACY_CARDINALITY_ESTIMATION'',
        ''MAXDOP'',
        ''PARAMETER_SNIFFING'',
        ''QUERY_OPTIMIZER_HOTFIXES'',
        ''ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY''
    )';
END
GO

-- ============================================================================
-- ПОЛНЫЙ СНИМОК НАСТРОЕК БАЗЫ ДАННЫХ
-- ============================================================================

IF CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) >= 13
    AND DB_ID() > 4
BEGIN
    EXEC sp_executesql N'
    DECLARE @options NVARCHAR(MAX);
    SET @options = STUFF((
        SELECT '',{"name":"'' + name + ''","value":''
                + CONVERT(NVARCHAR(MAX), [value]) + ''}'' AS [text()]
        FROM sys.database_scoped_configurations
        FOR XML PATH('''')
    ), 1, 1, '''');
    SET @options = N''['' + REPLACE(REPLACE(REPLACE(@options COLLATE Latin1_General_100_BIN2,
        N''&lt;'', N''<''), N''&gt;'', N''>''), N''&amp;'', N''&'') + N'']'';

    SELECT 455 AS "N",
           ''instance_config'' AS "Section",
           ''_dsc_all_'' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
           N''Настройки уровня базы ''
                + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
           @options AS "Display",
           N''{"db":"'' + (DB_NAME() COLLATE DATABASE_DEFAULT)
                + N''","options":'' + @options + N''}'' AS "Value"';
END
GO

-- ============================================================================
-- СОСТОЯНИЕ QUERY STORE (SQL Server 2016 и новее)
-- ============================================================================

IF CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) >= 13
    AND DB_ID() > 4
BEGIN
    EXEC sp_executesql N'
    SELECT 460 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
           ''query_store'' AS "Section",
           ''_query_store_'' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
           N''Query Store в БД: '' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
           CASE qso.actual_state
                WHEN 0 THEN N''OFF''
                WHEN 1 THEN N''READ_ONLY (только чтение)''
                WHEN 2 THEN N''READ_WRITE (чтение и запись)''
                WHEN 3 THEN N''ERROR''
           END
           + N'' / режим сбора запросов '' + qso.query_capture_mode_desc
           + N'' / лимит '' + CONVERT(NVARCHAR(20), qso.max_storage_size_mb) + N'' MB'' AS "Display",
           CONVERT(NVARCHAR(MAX),
             ''{"db":"'' + (DB_NAME() COLLATE DATABASE_DEFAULT) + ''"''
             + '',"actual_state":'' + CONVERT(NVARCHAR(10), qso.actual_state)
             + '',"max_storage_size_mb":'' + CONVERT(NVARCHAR(20), qso.max_storage_size_mb)
             + '',"current_storage_size_mb":'' + CONVERT(NVARCHAR(20), qso.current_storage_size_mb)
             + ''}''
           ) AS "Value"
    FROM sys.database_query_store_options qso';
END
GO

-- ============================================================================
-- СОСТОЯНИЕ TRUSTWORTHY
-- ============================================================================

SELECT 480 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
       'security' AS "Section",
       '_trustworthy_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'TRUSTWORTHY в БД: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       CASE WHEN d.is_trustworthy_on = 1 THEN N'включено' ELSE N'выключено' END AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"trustworthy_on":' + CONVERT(NVARCHAR(1), d.is_trustworthy_on)
         + '}'
       ) AS "Value"
FROM sys.databases d
WHERE d.database_id = DB_ID() AND d.database_id > 4;
GO

-- ============================================================================
-- СОСТОЯНИЕ ACCELERATED DATABASE RECOVERY (SQL Server 2019 и новее)
-- ============================================================================

IF CAST(SERVERPROPERTY('ProductMajorVersion') AS INT) >= 15
    AND DB_ID() > 4
BEGIN
    EXEC sp_executesql N'
    SELECT 490 + ROW_NUMBER() OVER (ORDER BY DB_ID()) AS "N",
           ''recovery'' AS "Section",
           ''_adr_'' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
           N''Ускоренное восстановление БД: '' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
           CASE WHEN d.is_accelerated_database_recovery_on = 1
                THEN N''включено'' ELSE N''выключено'' END
           + N'' / размер '' + CONVERT(NVARCHAR(20),
                ISNULL((SELECT SUM(size) * 8 / 1024 / 1024
                        FROM sys.database_files WHERE type = 0), 0))
           + N'' GB'' AS "Display",
           CONVERT(NVARCHAR(MAX),
             ''{"db":"'' + (DB_NAME() COLLATE DATABASE_DEFAULT) + ''"''
             + '',"adr_on":'' + CONVERT(NVARCHAR(1), d.is_accelerated_database_recovery_on)
             + '',"size_gb":'' + CONVERT(NVARCHAR(20),
                 ISNULL((SELECT SUM(size) * 8 / 1024 / 1024
                         FROM sys.database_files WHERE type = 0), 0))
             + ''}''
           ) AS "Value"
    FROM sys.databases d
    WHERE d.database_id = DB_ID()';
END
GO

-- @STAGE: состав таблиц 1С, файлы и сведения о целостности
-- ============================================================================
-- СВОДКА ПО ТАБЛИЦАМ 1С
-- ============================================================================

;WITH categorized AS (
    SELECT t.object_id, t.name,
           CASE
                WHEN t.name LIKE '%\_VT%' ESCAPE '\' THEN 'tabular_section'

                WHEN t.name LIKE '\_Reference%' ESCAPE '\'                                THEN 'reference'
                WHEN t.name LIKE '\_DocumentJournal%' ESCAPE '\'                          THEN 'document_journal'
                WHEN t.name LIKE '\_Document%' ESCAPE '\'                                 THEN 'document'

                WHEN t.name LIKE '\_AccumRgT%' ESCAPE '\'                                 THEN 'accumreg_totals'
                WHEN t.name LIKE '\_AccumRgOpt%' ESCAPE '\'                               THEN 'accumreg_totals'
                WHEN t.name LIKE '\_AccumRgChngR%' ESCAPE '\'                             THEN 'accumreg_movements'
                WHEN t.name LIKE '\_AccumRgDl%' ESCAPE '\'                                THEN 'accumreg_movements'
                WHEN t.name LIKE '\_AccumRg%' ESCAPE '\'                                  THEN 'accumreg_movements'

                WHEN t.name LIKE '\_InfoRgChngR%' ESCAPE '\'                              THEN 'inforeg'
                WHEN t.name LIKE '\_InfoRgSL%' ESCAPE '\'                                 THEN 'inforeg'
                WHEN t.name LIKE '\_InfoRgSF%' ESCAPE '\'                                 THEN 'inforeg'
                WHEN t.name LIKE '\_InfoRg%' ESCAPE '\'                                   THEN 'inforeg'

                WHEN t.name LIKE '\_AccRgChngR%' ESCAPE '\'                               THEN 'accreg'
                WHEN t.name LIKE '\_AccRgED%' ESCAPE '\'                                  THEN 'accreg'
                WHEN t.name LIKE '\_AccRgAT%' ESCAPE '\'                                  THEN 'accreg'
                WHEN t.name LIKE '\_AccRgCT%' ESCAPE '\'                                  THEN 'accreg'
                WHEN t.name LIKE '\_AccRg%' ESCAPE '\'                                    THEN 'accreg'

                WHEN t.name LIKE '\_CalcRgChngR%' ESCAPE '\'                              THEN 'calcreg'
                WHEN t.name LIKE '\_CalcRgActPer%' ESCAPE '\'                             THEN 'calcreg'
                WHEN t.name LIKE '\_CalcRgRecalc%' ESCAPE '\'                             THEN 'calcreg'
                WHEN t.name LIKE '\_CalcRgDR%' ESCAPE '\'                                 THEN 'calcreg'
                WHEN t.name LIKE '\_CalcRg%' ESCAPE '\'                                   THEN 'calcreg'

                WHEN t.name LIKE '\_Chrc%' ESCAPE '\'                                     THEN 'chrc'
                WHEN t.name LIKE '\_Acc%' ESCAPE '\'                                      THEN 'accchrt'
                WHEN t.name LIKE '\_Enum%' ESCAPE '\'                                     THEN 'enum'
                WHEN t.name LIKE '\_Const%' ESCAPE '\'                                    THEN 'const'

                WHEN t.name LIKE '\_Node%' ESCAPE '\'                                     THEN 'platform_other'
                WHEN t.name LIKE '\_Sequence%' ESCAPE '\'                                 THEN 'platform_other'
                WHEN t.name LIKE '\_Task%' ESCAPE '\'                                     THEN 'platform_other'
                WHEN t.name LIKE '\_BProc%' ESCAPE '\'                                    THEN 'platform_other'
                WHEN t.name LIKE '\_BPRg%' ESCAPE '\'                                     THEN 'platform_other'

                WHEN t.name LIKE '\_%' ESCAPE '\'                                         THEN 'platform_other'
                ELSE 'non_1c'
           END AS category
    FROM sys.tables t WITH (NOLOCK)
    WHERE t.is_ms_shipped = 0
), by_obj AS (
    SELECT ps.object_id,
           SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END) AS row_count,
           SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.reserved_page_count ELSE 0 END) AS data_pages,
           SUM(CASE WHEN ps.index_id >= 2 THEN ps.reserved_page_count ELSE 0 END) AS index_pages
    FROM sys.dm_db_partition_stats ps WITH (NOLOCK)
    GROUP BY ps.object_id
), agg AS (
    SELECT c.category,
           COUNT(*) AS tables_count,
           ISNULL(SUM(b.row_count), 0) AS total_rows,
           ISNULL(SUM(b.data_pages), 0) * 8 / 1024 AS size_mb,
           ISNULL(SUM(b.index_pages), 0) * 8 / 1024 AS index_mb
    FROM categorized c
    LEFT JOIN by_obj b ON c.object_id = b.object_id
    GROUP BY c.category
)
SELECT 800 + ROW_NUMBER() OVER (ORDER BY
            CASE category
                WHEN 'reference' THEN 1 WHEN 'document' THEN 2 WHEN 'document_journal' THEN 3
                WHEN 'accumreg_totals' THEN 4 WHEN 'accumreg_movements' THEN 5
                WHEN 'inforeg' THEN 6 WHEN 'accreg' THEN 7 WHEN 'calcreg' THEN 8
                WHEN 'chrc' THEN 9 WHEN 'accchrt' THEN 10 WHEN 'enum' THEN 11 WHEN 'const' THEN 12
                WHEN 'platform_other' THEN 13 ELSE 14
            END) AS "N",
       'workload' AS "Section",
       '_1c_' + agg.category + '_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'Профиль 1С — ' + agg.category + N' в БД: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       CONVERT(NVARCHAR(20), agg.tables_count) + N' таблиц / '
         + CONVERT(NVARCHAR(20), agg.total_rows) + N' строк / '
         + CONVERT(NVARCHAR(20), agg.size_mb) + N' MB данных + '
         + CONVERT(NVARCHAR(20), agg.index_mb) + N' MB индексов' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"category":"' + agg.category + '"'
         + ',"tables_count":' + CONVERT(NVARCHAR(20), agg.tables_count)
         + ',"total_rows":' + CONVERT(NVARCHAR(20), agg.total_rows)
         + ',"size_mb":' + CONVERT(NVARCHAR(20), agg.size_mb)
         + ',"index_mb":' + CONVERT(NVARCHAR(20), agg.index_mb)
         + '}'
       ) AS "Value"
FROM agg
WHERE agg.tables_count > 0
  AND DB_ID() > 4;
GO

-- Занятое и зарезервированное пространство внутри файлов данных и журнала текущей базы.
SELECT 850 AS "N",
       'workload' AS "Section",
       '_space_summary_' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Key",
       N'Распределение места в файлах БД: ' + (DB_NAME() COLLATE DATABASE_DEFAULT) AS "Label",
       N'данные: занято ' + CONVERT(NVARCHAR(20), s.data_used_mb) + N' из ' + CONVERT(NVARCHAR(20), s.data_alloc_mb)
         + N' MB / журнал: занято ' + CONVERT(NVARCHAR(20), s.log_used_mb) + N' из ' + CONVERT(NVARCHAR(20), s.log_alloc_mb) + N' MB' AS "Display",
       CONVERT(NVARCHAR(MAX),
         '{"db":"' + (DB_NAME() COLLATE DATABASE_DEFAULT) + '"'
         + ',"data_alloc_mb":' + CONVERT(NVARCHAR(20), s.data_alloc_mb)
         + ',"data_used_mb":'  + CONVERT(NVARCHAR(20), s.data_used_mb)
         + ',"log_alloc_mb":'  + CONVERT(NVARCHAR(20), s.log_alloc_mb)
         + ',"log_used_mb":'   + CONVERT(NVARCHAR(20), s.log_used_mb)
         + '}'
       ) AS "Value"
FROM (
    SELECT ISNULL(SUM(CASE WHEN type = 0 THEN CAST(size AS BIGINT) ELSE 0 END), 0) * 8 / 1024 AS data_alloc_mb,
           ISNULL(SUM(CASE WHEN type = 0 THEN CAST(ISNULL(FILEPROPERTY(name, 'SpaceUsed'), 0) AS BIGINT) ELSE 0 END), 0) * 8 / 1024 AS data_used_mb,
           ISNULL(SUM(CASE WHEN type = 1 THEN CAST(size AS BIGINT) ELSE 0 END), 0) * 8 / 1024 AS log_alloc_mb,
           ISNULL(SUM(CASE WHEN type = 1 THEN CAST(ISNULL(FILEPROPERTY(name, 'SpaceUsed'), 0) AS BIGINT) ELSE 0 END), 0) * 8 / 1024 AS log_used_mb
    FROM sys.database_files
) s
WHERE DB_ID() > 4;
GO

-- ============================================================================
-- Сводки по экземпляру.
-- ============================================================================

DECLARE @db_health TABLE (
    summary_number INT NOT NULL,
    database_name SYSNAME NULL,
    is_encrypted BIT NULL,
    encryption_state INT NULL,
    certificate_expiry_days INT NULL,
    suspect_page_count INT NULL,
    last_clean_dbcc DATETIME NULL,
    json_name NVARCHAR(768) NULL
);

-- ── TDE state per database ────────────────────────────────────────────────
-- VIEW SERVER STATE требуется для sys.dm_database_encryption_keys.
-- Сертификат TDE хранится в master, даже когда сбор запущен из пользовательской БД.
BEGIN TRY
    INSERT INTO @db_health (summary_number, database_name, is_encrypted,
                            encryption_state, certificate_expiry_days)
    SELECT 970, d.name, d.is_encrypted, ek.encryption_state,
           DATEDIFF(DAY, GETDATE(), c.expiry_date)
    FROM sys.databases d
    LEFT JOIN sys.dm_database_encryption_keys ek ON ek.database_id = d.database_id
    LEFT JOIN master.sys.certificates c ON c.thumbprint = ek.encryptor_thumbprint
    WHERE d.database_id > 4;
END TRY
BEGIN CATCH
    DELETE FROM @db_health WHERE summary_number = 970;
END CATCH;

-- ── msdb.dbo.suspect_pages — count per DB ─────────────────────────────────
INSERT INTO @db_health (summary_number, database_name, suspect_page_count)
SELECT 971, DB_NAME(database_id), COUNT(*)
FROM msdb.dbo.suspect_pages
GROUP BY database_id;

-- ── DBCC DBINFO — last clean DBCC CHECKDB per DB ──────────────────────────
-- Поле dbi_dbccLastKnownGood доступно до появления свойства LastGoodCheckDbTime.
IF OBJECT_ID('tempdb..#dbinfo') IS NOT NULL DROP TABLE #dbinfo;
CREATE TABLE #dbinfo (
    ParentObject NVARCHAR(255),
    [Object]     NVARCHAR(255),
    Field        NVARCHAR(255),
    [Value]      NVARCHAR(MAX)
);
DECLARE @db_name SYSNAME;
DECLARE db_cursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT name FROM sys.databases
    WHERE state_desc = 'ONLINE' AND database_id > 4 AND HAS_DBACCESS(name) = 1;
OPEN db_cursor;
FETCH NEXT FROM db_cursor INTO @db_name;
WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        TRUNCATE TABLE #dbinfo;
        DECLARE @cmd NVARCHAR(500) = N'DBCC DBINFO(' + QUOTENAME(@db_name) + ') WITH TABLERESULTS';
        INSERT INTO #dbinfo EXEC (@cmd);
        DECLARE @last_clean DATETIME =
            (SELECT TRY_CAST([Value] AS DATETIME)
             FROM #dbinfo WHERE Field = 'dbi_dbccLastKnownGood');
        INSERT INTO @db_health (summary_number, database_name, last_clean_dbcc)
        VALUES (972, @db_name, @last_clean);
    END TRY
    BEGIN CATCH
        INSERT INTO @db_health (summary_number, database_name)
        VALUES (972, @db_name);
    END CATCH
    FETCH NEXT FROM db_cursor INTO @db_name;
END
CLOSE db_cursor;
DEALLOCATE db_cursor;
DROP TABLE #dbinfo;

-- Экранируем имена для JSON до сборки через FOR XML PATH (SQL Server 2014).
UPDATE @db_health
SET json_name = REPLACE(REPLACE(REPLACE(REPLACE(database_name COLLATE Latin1_General_100_BIN2,
    N'\', N'\\'), N'"', N'\"'), NCHAR(65534), N'\ufffe'), NCHAR(65535), N'\uffff');

DECLARE @code INT = 1;
WHILE @code < 32
BEGIN
    DECLARE @escaped NVARCHAR(6) = N'\u' + CONVERT(CHAR(4), CONVERT(BINARY(2), @code), 2);
    UPDATE @db_health
    SET json_name = REPLACE(json_name COLLATE Latin1_General_100_BIN2, NCHAR(@code), @escaped)
    WHERE CHARINDEX(NCHAR(@code), json_name COLLATE Latin1_General_100_BIN2) > 0;
    SET @code += 1;
END;

;WITH objects AS (
    SELECT summary_number, database_name,
           CONCAT(N',{', STUFF(CONCAT(
               CASE WHEN json_name IS NOT NULL THEN N',"database_name":"' + json_name + N'"' END,
               CASE is_encrypted WHEN 1 THEN N',"is_encrypted":true'
                                 WHEN 0 THEN N',"is_encrypted":false' END,
               CASE WHEN encryption_state IS NOT NULL
                    THEN CONCAT(N',"encryption_state":', encryption_state) END,
               CASE WHEN certificate_expiry_days IS NOT NULL
                    THEN CONCAT(N',"certificate_expiry_days":', certificate_expiry_days) END,
               CASE WHEN suspect_page_count IS NOT NULL
                    THEN CONCAT(N',"suspect_page_count":', suspect_page_count) END,
               CASE WHEN last_clean_dbcc IS NOT NULL
                    THEN CONCAT(N',"last_clean_dbcc":"', CONVERT(NVARCHAR(23), last_clean_dbcc, 126),
                         N'","days_since":', DATEDIFF(DAY, last_clean_dbcc, GETDATE())) END
           ), 1, 1, N''), N'}') AS json_object
    FROM @db_health
)
SELECT s.number AS "N",
       s.section AS "Section",
       s.[key] AS "Key",
       s.label AS "Label",
       N'' AS "Display",
       N'[' + ISNULL(STUFF(REPLACE(REPLACE(REPLACE(x.xml_text COLLATE Latin1_General_100_BIN2,
           N'&lt;', N'<'), N'&gt;', N'>'), N'&amp;', N'&'), 1, 1, N''), N'') + N']' AS "Value"
FROM (VALUES
    (970, 'security', '_tde_state_summary', N'Состояние TDE по всем базам'),
    (971, 'maintenance', '_suspect_pages_summary', N'Записи о повреждённых страницах по всем базам'),
    (972, 'maintenance', '_checkdb_last_clean_summary', N'Дни с момента последней успешной DBCC CHECKDB по всем базам')
) AS s(number, section, [key], label)
CROSS APPLY (
    SELECT (
        SELECT o.json_object AS [text()]
        FROM objects o
        WHERE o.summary_number = s.number
        ORDER BY o.database_name
        FOR XML PATH('')
    ) AS xml_text
) AS x
ORDER BY s.number;
GO
