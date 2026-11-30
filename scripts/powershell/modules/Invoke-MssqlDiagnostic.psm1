#Requires -Version 5.1
# ============================================================================
# Модуль: Invoke-MssqlDiagnostic.psm1
# ============================================================================
#
# Назначение:
#   Запускает диагностический T-SQL-скрипт для MS SQL Server через sqlcmd или SqlClient
#   и возвращает результаты в виде массива структурированных объектов
#   (совместимых с Show-DiagnosticResults / Export-DiagnosticReport).
#
# Совместимость: Windows PowerShell 5.1, sqlcmd 13.1+ при наличии
#
# Экспортируемые функции:
#   Test-MssqlConnection             — проверка подключения (Windows / SQL Auth)
#   Invoke-MssqlSqlDiagnostic        — запуск T-SQL коллектора, парсинг строк
#   Find-1CDatabasesOnMssql          — поиск баз 1С
#   Get-MssqlLiveActivityPreview     — быстрая проверка активных запросов 1С
#   Invoke-MssqlActivityObservation  — серия замеров активного расчёта 1С
#   New-MssqlObservationParameter    — упаковка серии замеров для отчёта
#
# ============================================================================

# Путь к T-SQL-скрипту относительно папки модуля
$script:SqlScriptRelativePath = '../../sql/Collect-MSSQL-1C-Data.sql'
$script:ActivitySqlPath = Join-Path $PSScriptRoot '../../anamnesis/watcher/Collect-Calculation-Activity.sql'

# Сбор данных по отдельным базам
$script:PerDbSqlScriptRelativePath = '../../sql/Collect-MSSQL-1C-PerDB.sql'

# Стандартные пути установки sqlcmd на Windows
# Порядок: сначала новый go-sqlcmd (из PATH), затем классический sqlcmd 17/15/13
$script:SqlcmdCommonPaths = @(
    'C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\150\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\Client SDK\ODBC\110\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files (x86)\Microsoft SQL Server\Client SDK\ODBC\170\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files (x86)\Microsoft SQL Server\Client SDK\ODBC\150\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files (x86)\Microsoft SQL Server\Client SDK\ODBC\130\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\150\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\140\Tools\Binn\SQLCMD.EXE',
    'C:\Program Files\Microsoft SQL Server\130\Tools\Binn\SQLCMD.EXE'
)

# ---------------------------------------------------------------------------
# Внутренние утилиты
# ---------------------------------------------------------------------------

function Find-SqlcmdExecutable {
    <#
    .SYNOPSIS
        Ищет sqlcmd.exe в PATH и стандартных путях установки.
    .OUTPUTS
        [string] Полный путь к sqlcmd.exe или $null, если не найден.
    #>
    [OutputType([string])]
    param()

    # Сначала ищем в PATH
    $cmd = Get-Command -Name 'sqlcmd' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) {
        return $cmd.Source
    }

    foreach ($path in $script:SqlcmdCommonPaths) {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return $path
        }
    }

    return $null
}

function Get-MssqlServerString {
    <#
    .SYNOPSIS
        Формирует строку сервера для sqlcmd -S из host/instance/port.
    .DESCRIPTION
        Используется единый формат tcp:<host>,<port> когда порт известен —
        он минует SQL Browser и предсказуем для default/named instance.
        Если порт не указан, возвращается host\instance (или host для default).
    .OUTPUTS
        [string]
    #>
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ServerHost,

        [Parameter()]
        [string]$InstanceName,

        [Parameter()]
        [int]$Port = 0
    )

    if ($Port -gt 0) {
        return "tcp:$ServerHost,$Port"
    }

    if ([string]::IsNullOrEmpty($InstanceName) -or $InstanceName -eq 'MSSQLSERVER') {
        return $ServerHost
    }

    return "$ServerHost`\$InstanceName"
}

function Invoke-SqlcmdRaw {
    <#
    .SYNOPSIS
        Низкоуровневый запуск sqlcmd с UTF-16 LE выводом во временный файл.
    .DESCRIPTION
        Все вызовы sqlcmd идут через эту функцию. Особенности:
          - вывод направляется в tempfile через -o (бронебойно по кодировкам);
          - используется ключ -u (UTF-16 LE) — далее читаем Get-Content -Encoding Unicode;
          - -b: ошибки в скрипте поднимают ERRORLEVEL (даёт надёжный $LASTEXITCODE);
          - -l 10: login timeout 10 сек (быстрая ошибка вместо 30-сек висюки);
          - $ErrorActionPreference локально переводится в 'Continue' на время
            native-вызова (PS 5.1 pitfall: 'Stop' + stderr → исключение).
          - Используется call operator `& $exe @args` с splat — на PS 5.1
            Start-Process -ArgumentList с argument'ом, содержащим пробелы или
            точки с запятой (например, "SET NOCOUNT ON; SELECT @@VERSION;"),
            ломается на quoting и sqlcmd видит args как разорванные → отдаёт
            usage (mojibake). Splat через `@allArgs` гарантированно цитирует
            каждый элемент как отдельный arg.
    .OUTPUTS
        [PSCustomObject] @{ ExitCode; Lines; ErrorText }
    #>
    [OutputType([PSCustomObject])]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SqlcmdPath,

        [Parameter(Mandatory = $true)]
        [string[]]$BaseArgs,

        [Parameter()]
        [string]$InputFile,

        [Parameter()]
        [string]$Query
    )

    # Готовим временный файл для stdout (UTF-16). stderr читаем через 2>&1 fan-in.
    $tmpOut = [System.IO.Path]::GetTempFileName()

    # Собираем итоговый список аргументов как НАСТОЯЩИЙ массив (не Generic.List —
    # на PS 5.1 List<string> в качестве splat-аргумента может повести себя
    # неожиданно при цитировании; обычный array надёжнее).
    $allArgs = @()
    foreach ($a in $BaseArgs) { $allArgs += $a }

    # sqlcmd пишет данные в UTF-16 LE, ошибки направляет в stderr.
    $allArgs += '-u'
    $allArgs += '-b'
    $allArgs += '-r'; $allArgs += '1'
    $allArgs += '-l'; $allArgs += '10'
    $allArgs += '-y'; $allArgs += '0'
    $allArgs += '-Y'; $allArgs += '0'
    $allArgs += '-o'; $allArgs += $tmpOut

    # UTF-16 LE с BOM сохраняет кириллицу независимо от кодовой страницы Windows.
    $tmpIn = $null
    if (-not [string]::IsNullOrEmpty($InputFile)) {
        $tmpIn = [System.IO.Path]::GetTempFileName()
        $sqlBytes = [System.IO.File]::ReadAllBytes($InputFile)
        # Снимаем UTF-8 BOM (0xEF 0xBB 0xBF) если есть, остальное декодируем
        # как UTF-8 (наши .sql всегда сохраняем UTF-8 BOM).
        $offset = 0
        if ($sqlBytes.Length -ge 3 -and $sqlBytes[0] -eq 0xEF -and $sqlBytes[1] -eq 0xBB -and $sqlBytes[2] -eq 0xBF) {
            $offset = 3
        }
        $sqlText = [System.Text.Encoding]::UTF8.GetString($sqlBytes, $offset, $sqlBytes.Length - $offset)
        # Запись с UTF-16 LE BOM (Encoding.Unicode по умолчанию пишет с BOM).
        [System.IO.File]::WriteAllText($tmpIn, $sqlText, [System.Text.Encoding]::Unicode)
        $allArgs += '-i'; $allArgs += $tmpIn
    }
    elseif (-not [string]::IsNullOrEmpty($Query)) {
        $allArgs += '-Q'; $allArgs += $Query
    }

    Write-Verbose "Запуск sqlcmd: $SqlcmdPath"

    $exitCode = -1
    $errorText = ''
    $lines = @()

    $savedEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'

    try {
        # Call operator с splat — каждый элемент массива идёт как отдельный
        # quoted arg. Stderr направляем через 2>&1 в общий поток и
        # извлекаем строки с маркером "ERROR:" / non-empty трасировка.
        # Stdout у sqlcmd подавлен ключом -o (направлен в $tmpOut), так что
        # поток PS объекта содержит только stderr.
        $stderrLines = & $SqlcmdPath @allArgs 2>&1 | ForEach-Object { "$_" }
        $exitCode = $LASTEXITCODE
        if ($null -eq $exitCode) { $exitCode = 0 }
        if ($stderrLines) { $errorText = ($stderrLines -join [Environment]::NewLine) }

        # Читаем stdout (sqlcmd запись в -o tmpfile) как UTF-16 LE
        if (Test-Path -LiteralPath $tmpOut) {
            $raw = Get-Content -LiteralPath $tmpOut -Encoding Unicode -ErrorAction SilentlyContinue
            if ($null -ne $raw) { $lines = @($raw) }
        }
    }
    catch {
        $errorText = $_.Exception.Message
    }
    finally {
        $ErrorActionPreference = $savedEAP
        Remove-Item -LiteralPath $tmpOut -ErrorAction SilentlyContinue
        if ($tmpIn) { Remove-Item -LiteralPath $tmpIn -ErrorAction SilentlyContinue }
    }

    return [PSCustomObject]@{
        ExitCode  = $exitCode
        Lines     = $lines
        ErrorText = $errorText
    }
}

function Get-SqlcmdErrorTail {
    <#
    .SYNOPSIS
        Извлекает диагностический хвост (последние N строк) из stdout sqlcmd
        для случая, когда stderr пуст.
    .DESCRIPTION
        sqlcmd по умолчанию пишет SQL-ошибки (Msg XYZ, Level N, State M, ...)
        в stdout. У нас stdout перенаправлен в UTF-16 tempfile (-o), поэтому
        $ErrorText (stderr) часто пуст. Эта функция возвращает последние 10
        непустых строк из Lines — там и лежит реальный текст ошибки.
    .OUTPUTS
        [string]
    #>
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$Lines,

        [Parameter()]
        [int]$TailCount = 10
    )

    if ($null -eq $Lines -or $Lines.Count -eq 0) { return '' }

    $tail = @($Lines |
        Where-Object { $_ -is [string] -and $_.Trim() -ne '' } |
        Select-Object -Last $TailCount)

    if ($tail.Count -eq 0) { return '' }
    return ($tail -join [Environment]::NewLine)
}

function Get-SqlcmdAuthArgs {
    <#
    .SYNOPSIS
        Готовит аутентификационные аргументы sqlcmd: -E (Windows) либо -U/-P (SQL).
    .OUTPUTS
        [string[]]
    #>
    [OutputType([string[]])]
    param(
        [Parameter()]
        [bool]$UseWindowsAuth = $true,

        [Parameter()]
        [string]$Username,

        [Parameter()]
        [string]$Password
    )

    $authArgs = New-Object System.Collections.Generic.List[string]
    if ($UseWindowsAuth) {
        [void]$authArgs.Add('-E')
    }
    else {
        if ([string]::IsNullOrEmpty($Username)) {
            throw "Для SQL-аутентификации требуется параметр -Username."
        }
        [void]$authArgs.Add('-U'); [void]$authArgs.Add($Username)
        if ($null -ne $Password) {
            [void]$authArgs.Add('-P'); [void]$authArgs.Add($Password)
        }
    }
    return $authArgs.ToArray()
}

function New-MssqlSqlConnection {
    param([hashtable]$Connection, [string]$Database)

    Add-Type -AssemblyName System.Data
    $settings = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $settings['Data Source'] = $Connection.Server
    $settings['Initial Catalog'] = $Database
    $settings['Connect Timeout'] = 10
    $settings['Integrated Security'] = $Connection.UseWindowsAuth
    if (-not $Connection.UseWindowsAuth) {
        $settings['User ID'] = $Connection.Username
        $settings['Password'] = $Connection.Password
    }
    New-Object System.Data.SqlClient.SqlConnection($settings.psbase.ConnectionString)
}

function Invoke-MssqlSqlClientBatches {
    param(
        $Command,
        [string[]]$Batches,
        [bool]$ParsePipeFields = $true
    )

    foreach ($batch in $Batches) {
        if ([string]::IsNullOrWhiteSpace($batch)) { continue }
        $Command.CommandText = $batch
        $reader = $Command.ExecuteReader()
        try {
            do {
                if ($ParsePipeFields -and ($reader.FieldCount -eq 6)) {
                    while ($reader.Read()) {
                        $fields = for ($i = 0; $i -lt 6; $i++) {
                            if ($reader.IsDBNull($i)) { 'NULL' }
                            else { [Convert]::ToString($reader.GetValue($i), [Globalization.CultureInfo]::InvariantCulture) }
                        }
                        ConvertFrom-MssqlResultFields -Fields $fields
                    }
                }
                elseif ((-not $ParsePipeFields) -and ($reader.FieldCount -eq 1)) {
                    while ($reader.Read()) { $reader.GetString(0) }
                }
            } while ($reader.NextResult())
        }
        finally { $reader.Dispose() }
    }
}

function Invoke-MssqlSqlClient {
    param(
        [hashtable]$Connection,
        [string]$Database,
        [string]$Query,
        [string]$InputFile
    )

    $ErrorActionPreference = 'Stop'

    $batches = @($Query)
    if ($InputFile) {
        $sql = [System.IO.File]::ReadAllText($InputFile, [System.Text.Encoding]::UTF8)
        $batches = $sql -split '(?im)^[ \t]*GO[ \t]*(?:--[^\r\n]*)?\r?$'
    }

    $conn = New-MssqlSqlConnection -Connection $Connection -Database $Database
    try {
        $conn.Open()
        $cmd = $conn.CreateCommand()
        try {
            $cmd.CommandTimeout = 0
            # GO разделяет пакеты. Временные таблицы живут до закрытия соединения.
            Invoke-MssqlSqlClientBatches -Command $cmd -Batches $batches -ParsePipeFields ([bool]$InputFile)
        }
        finally { $cmd.Dispose() }
    }
    finally { $conn.Dispose() }
}

function Split-MssqlScriptStages {
    param(
        [Parameter(Mandatory = $true)]
        [string]$InputFile
    )

    $sql = [System.IO.File]::ReadAllText($InputFile, [System.Text.Encoding]::UTF8)
    $stageMatches = [regex]::Matches($sql, '(?im)^[ \t]*--[ \t]*@STAGE:[ \t]*(.+?)\r?$')
    if ((-not $stageMatches) -or ($stageMatches.Count -eq 0)) {
        return @([PSCustomObject]@{
            Title = 'сбор данных'
            Sql   = $sql
        })
    }

    $stages = New-Object System.Collections.Generic.List[PSCustomObject]
    for ($i = 0; $i -lt $stageMatches.Count; $i++) {
        $title = $stageMatches[$i].Groups[1].Value.Trim()
        $start = $stageMatches[$i].Index + $stageMatches[$i].Length
        $end = if (($i + 1) -lt $stageMatches.Count) { $stageMatches[$i + 1].Index } else { $sql.Length }
        $body = $sql.Substring($start, $end - $start).Trim()
        if ([string]::IsNullOrWhiteSpace($body)) { continue }
        if ($body -notmatch '(?is)\A(?:\s|--[^\r\n]*\r?\n)*SET\s+NOCOUNT\s+ON\s*;') {
            $body = "SET NOCOUNT ON;`n" + $body
        }
        [void]$stages.Add([PSCustomObject]@{
            Title = $title
            Sql   = $body
        })
    }

    return $stages.ToArray()
}

function Invoke-MssqlPerDbStages {
    param(
        [hashtable]$Connection,
        [string]$Database,
        [PSCustomObject[]]$Stages
    )

    $collectedRows = New-Object System.Collections.Generic.List[PSCustomObject]
    $exitCode = 0
    $err = ''
    $failedStage = ''
    $lineOpen = $false
    $conn = $null
    $cmd = $null
    $currentStageTitle = ''

    try {
        if ((-not $Connection.UseWindowsAuth) -and [string]::IsNullOrEmpty($Connection.Username)) {
            throw 'Для SQL-аутентификации требуется параметр -Username.'
        }

        if (-not $Connection.SqlcmdPath) {
            $conn = New-MssqlSqlConnection -Connection $Connection -Database $Database
            $conn.Open()
            $cmd = $conn.CreateCommand()
            $cmd.CommandTimeout = 0
        }

        $stageTotal = $Stages.Count
        for ($idx = 0; $idx -lt $stageTotal; $idx++) {
            $stage = $Stages[$idx]
            $currentStageTitle = $stage.Title
            $stageNum = $idx + 1
            $stageLabel = if ($stageTotal -gt 1) {
                '    - [{0}/{1}] {2}...' -f $stageNum, $stageTotal, $stage.Title
            }
            else {
                '    - {0}...' -f $stage.Title
            }
            Write-Host $stageLabel -ForegroundColor Gray -NoNewline
            $lineOpen = $true
            $stageClock = [Diagnostics.Stopwatch]::StartNew()

            if ($Connection.SqlcmdPath) {
                $tmpStageFile = [System.IO.Path]::GetTempFileName()
                try {
                    [System.IO.File]::WriteAllText($tmpStageFile, $stage.Sql, [System.Text.Encoding]::UTF8)
                    $stageRes = Invoke-MssqlCommand -Connection $Connection -Database $Database -InputFile $tmpStageFile
                }
                finally {
                    Remove-Item -LiteralPath $tmpStageFile -ErrorAction SilentlyContinue
                }
                if ($stageRes.ExitCode -ne 0) {
                    Write-Host ''
                    $lineOpen = $false
                    $exitCode = $stageRes.ExitCode
                    $err = $stageRes.ErrorText
                    $failedStage = $stage.Title
                    break
                }
                foreach ($r in $stageRes.Rows) {
                    if ($null -ne $r) { [void]$collectedRows.Add($r) }
                }
            }
            else {
                $batches = $stage.Sql -split '(?im)^[ \t]*GO[ \t]*(?:--[^\r\n]*)?\r?$'
                $stageRows = @(Invoke-MssqlSqlClientBatches -Command $cmd -Batches $batches -ParsePipeFields $true)
                foreach ($r in $stageRows) {
                    if ($null -ne $r) { [void]$collectedRows.Add($r) }
                }
            }

            $stageSecs = [int][math]::Round($stageClock.Elapsed.TotalSeconds)
            Write-Host (' {0} сек.' -f $stageSecs) -ForegroundColor Green
            $lineOpen = $false
        }
    }
    catch {
        if ($lineOpen) {
            Write-Host ''
            $lineOpen = $false
        }
        $exitCode = -1
        $err = $_.Exception.GetBaseException().Message
        if ((-not $failedStage) -and $currentStageTitle) {
            $failedStage = $currentStageTitle
        }
    }
    finally {
        if ($null -ne $cmd) { $cmd.Dispose() }
        if ($null -ne $conn) { $conn.Dispose() }
    }

    if ($err -and (-not $Connection.UseWindowsAuth) -and $Connection.Password) {
        $err = $err.Replace($Connection.Password, '***')
    }

    $finalRows = if ($exitCode -eq 0) { $collectedRows.ToArray() } else { @() }
    return [PSCustomObject]@{
        ExitCode    = $exitCode
        Rows        = @($finalRows)
        ErrorText   = $err
        FailedStage = $failedStage
    }
}

function Test-MssqlObservationStop {
    while ([Console]::KeyAvailable) {
        $key = [Console]::ReadKey($true)
        if ($key.Key -eq [ConsoleKey]::C -and ($key.Modifiers -band [ConsoleModifiers]::Control)) {
            return $true
        }
    }
    return $false
}

function Invoke-MssqlObservationBoundary {
    param($Connection, [string]$ActivitySql, [switch]$Start)

    $mode = 3
    $sampleCount = 2
    $select = 'SELECT @activity_context;'
    $create = ''
    if ($Start) {
        $mode = 2
        $sampleCount = 1
        $select = 'SELECT CONVERT(BIT, CASE WHEN EXISTS (SELECT 1 FROM #diag_obs_started) THEN 1 ELSE 0 END);'
        $create = @'
CREATE TABLE #diag_obs_waits (
    sample_no TINYINT, wait_type NVARCHAR(60), wait_time_ms BIGINT, waiting_tasks_count BIGINT
);
CREATE TABLE #diag_obs_files (
    sample_no TINYINT, database_id SMALLINT, file_id SMALLINT, file_guid UNIQUEIDENTIFIER,
    file_handle VARBINARY(8), sample_ms BIGINT, db NVARCHAR(128), name NVARCHAR(128), file_type NVARCHAR(60),
    path NVARCHAR(260), reads BIGINT, writes BIGINT, read_stall_ms BIGINT, write_stall_ms BIGINT
);
CREATE TABLE #diag_obs_started (start_time DATETIME2);
'@
    }

    $command = $Connection.CreateCommand()
    try {
        $command.CommandTimeout = 15
        $command.CommandText = @"
SET NOCOUNT ON;
$create
DECLARE @activity_database INT = CASE WHEN DB_ID() > 4 THEN DB_ID() END;
DECLARE @activity NVARCHAR(MAX), @activity_sample_count TINYINT = $sampleCount;
DECLARE @activity_context NVARCHAR(MAX), @activity_include_context TINYINT = $mode;
DECLARE @activity_error_number INT, @activity_error_message NVARCHAR(4000);
$ActivitySql
IF @activity_error_number IS NOT NULL
    THROW 50000, @activity_error_message, 1;
$select
"@
        $result = $command.ExecuteScalar()
    }
    finally { $command.Dispose() }

    if ($Start) {
        if ($result -ne $true) { throw 'SQL Server не вернул начальные счётчики наблюдения.' }
        return
    }
    if ($null -eq $result -or $result -is [DBNull]) {
        throw 'SQL Server не вернул интервальные счётчики наблюдения.'
    }
    return ($result | ConvertFrom-Json -ErrorAction Stop)
}

function Get-MssqlLiveActivityPreview {
    param(
        [string]$ServerHost, [string]$InstanceName, [int]$Port,
        [string]$Database, [bool]$UseWindowsAuth, [string]$Username, [string]$Password
    )

    $conn = $null
    $cmd = $null
    try {
        if (-not (Test-Path -LiteralPath $script:ActivitySqlPath -PathType Leaf)) { return $null }
        $connection = @{
            Server         = Get-MssqlServerString -ServerHost $ServerHost -InstanceName $InstanceName -Port $Port
            UseWindowsAuth = $UseWindowsAuth
            Username       = $Username
            Password       = $Password
        }
        $sql = @'
SET NOCOUNT ON;
DECLARE @activity_database INT = CASE WHEN DB_ID() > 4 THEN DB_ID() END;
DECLARE @activity NVARCHAR(MAX), @activity_sample_count TINYINT = 1;
DECLARE @activity_context NVARCHAR(MAX), @activity_include_context BIT = 0;
DECLARE @activity_error_number INT, @activity_error_message NVARCHAR(4000);
-- {{CALC_ACTIVITY}}
SELECT CASE WHEN @activity_error_number IS NULL THEN COALESCE(@activity, N'[]') END;
'@
        $activitySql = Get-Content -LiteralPath $script:ActivitySqlPath -Raw -Encoding UTF8 -ErrorAction Stop
        $conn = New-MssqlSqlConnection -Connection $connection -Database $Database
        $conn.Open()
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $sql.Replace('-- {{CALC_ACTIVITY}}', $activitySql)
        $cmd.CommandTimeout = 5
        $raw = $cmd.ExecuteScalar()
        if ($null -eq $raw -or $raw -is [DBNull]) { return $null }
        $reqs = @($raw.ToString() | ConvertFrom-Json -ErrorAction Stop)
        $maxSec = 0
        foreach ($r in $reqs) {
            if ($null -ne $r -and $null -ne $r.elapsed_sec -and [int]$r.elapsed_sec -gt $maxSec) {
                $maxSec = [int]$r.elapsed_sec
            }
        }
        return [pscustomobject]@{ ActiveCount = [int]$reqs.Count; MaxElapsedSec = $maxSec }
    }
    catch {
        return $null
    }
    finally {
        if ($null -ne $cmd) { $cmd.Dispose() }
        if ($null -ne $conn) { $conn.Dispose() }
    }
}

function Invoke-MssqlActivityObservation {
    param(
        [string]$ServerHost, [string]$InstanceName, [int]$Port,
        [string]$Database, [bool]$UseWindowsAuth, [string]$Username, [string]$Password,
        [ValidateRange(1, 120)][int]$DurationMinutes = 5,
        [ref]$ObservationContext
    )

    $connection = @{
        Server = Get-MssqlServerString -ServerHost $ServerHost -InstanceName $InstanceName -Port $Port
        UseWindowsAuth = $UseWindowsAuth
        Username = $Username
        Password = $Password
    }
    $sql = @'
SET NOCOUNT ON;
DECLARE @activity_database INT = CASE WHEN DB_ID() > 4 THEN DB_ID() END;
DECLARE @activity NVARCHAR(MAX), @activity_sample_count TINYINT = 1;
DECLARE @activity_context NVARCHAR(MAX), @activity_include_context BIT = 0;
DECLARE @activity_error_number INT, @activity_error_message NVARCHAR(4000);
DECLARE @capture_time DATETIME2 = SYSUTCDATETIME();
-- {{CALC_ACTIVITY}}
DECLARE @capture_end DATETIME2 = SYSUTCDATETIME();
IF @activity IS NULL AND @activity_error_number IS NULL
    THROW 50000, N'Для наблюдения требуется SQL Server 2016 SP1 или новее.', 1;
SELECT (
    SELECT CONVERT(VARCHAR(33), @capture_time, 126) + 'Z' AS captured_at,
           CASE WHEN @capture_end >= @capture_time
                THEN DATEDIFF_BIG(MICROSECOND, @capture_time, @capture_end) / 1000.0 END AS duration_ms,
           JSON_QUERY(COALESCE(@activity, N'[]')) AS requests,
           JSON_QUERY(CASE WHEN @activity_error_number IS NOT NULL THEN
               (SELECT @activity_error_number AS number, @activity_error_message AS message
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)
           END) AS error
    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
);
'@
    $activitySql = Get-Content -LiteralPath $script:ActivitySqlPath -Raw -Encoding UTF8 -ErrorAction Stop
    $sql = $sql.Replace('-- {{CALC_ACTIVITY}}', $activitySql)
    $duration = $DurationMinutes * 60
    $intervalSeconds = if ($DurationMinutes -le 2) { 7 }
        elseif ($DurationMinutes -le 5) { 10 }
        elseif ($DurationMinutes -le 12) { 15 }
        else { [int][Math]::Max(20, [Math]::Ceiling($duration / 90.0)) }
    $total = [int][Math]::Ceiling($duration / $intervalSeconds)
    $nextSample = 0
    $index = 1
    $conn = $null
    $cmd = $null
    $boundaryStarted = $false
    $captured = $false
    if ($null -ne $ObservationContext) { $ObservationContext.Value = $null }
    $previousControlMode = [Console]::TreatControlCAsInput
    try {
        [Console]::TreatControlCAsInput = $true
        Write-Host ("  Серия из {0} замеров каждые {1} сек. (Ctrl+C — остановить с сохранением)" -f `
            $total, $intervalSeconds) -ForegroundColor Gray
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($index -le $total -and $clock.Elapsed.TotalSeconds -lt $duration) {
            if (Test-MssqlObservationStop) { break }
            $started = $clock.Elapsed.TotalSeconds
            if ($started -lt $nextSample) {
                Start-Sleep -Milliseconds 100
                continue
            }

            $capturedAt = [DateTime]::UtcNow.ToString('o')
            $sampleClock = [Diagnostics.Stopwatch]::StartNew()
            try {
                if ($null -eq $conn) {
                    $conn = New-MssqlSqlConnection -Connection $connection -Database $Database
                    $conn.Open()
                    if ($null -ne $ObservationContext) {
                        try {
                            Invoke-MssqlObservationBoundary -Connection $conn -ActivitySql $activitySql -Start
                            $boundaryStarted = $true
                        }
                        catch { Write-Warning 'Начальные счётчики ввода-вывода и ожиданий SQL Server недоступны.' }
                    }
                    $cmd = $conn.CreateCommand()
                    $cmd.CommandText = $sql
                    $cmd.CommandTimeout = 15
                }
                $reader = $cmd.ExecuteReader()
                try {
                    if (-not $reader.Read()) { throw 'SQL Server не вернул данные замера.' }
                    $sample = $reader.GetString(0) | ConvertFrom-Json -ErrorAction Stop
                }
                finally { $reader.Dispose() }
                if (-not $sample.captured_at) { throw 'SQL Server не вернул время замера.' }
                $captured = $true
            }
            catch {
                $failure = $_.Exception.GetBaseException()
                $message = $failure.Message
                if ($Password) { $message = $message.Replace($Password, '***') }
                $sample = [pscustomobject]@{
                    captured_at = $capturedAt
                    duration_ms = $null
                    requests = @()
                    error = @{
                        source = 'client'
                        number = if ($failure -is [System.Data.SqlClient.SqlException]) { $failure.Number } else { -1 }
                        message = $message
                    }
                }
            }
            $sample | Add-Member -NotePropertyName client_duration_ms -NotePropertyValue $sampleClock.ElapsedMilliseconds
            $sample
            Write-Host ("  Замер {0} из {1} · активных запросов 1С: {2} · Ctrl+C — завершить" -f `
                $index, $total, [int]$sample.requests.Count)
            if ($null -eq $cmd -or $conn.State -ne [Data.ConnectionState]::Open) { break }
            $index++
            $nextSample = [Math]::Max($started + $intervalSeconds, $clock.Elapsed.TotalSeconds + 1.0)
        }
    }
    finally {
        try {
            if ($boundaryStarted -and $captured) {
                if ($conn.State -eq [Data.ConnectionState]::Open) {
                    try {
                        $ObservationContext.Value = Invoke-MssqlObservationBoundary -Connection $conn -ActivitySql $activitySql
                    }
                    catch { Write-Warning 'Конечные счётчики ввода-вывода и ожиданий SQL Server недоступны.' }
                }
                else { Write-Warning 'Соединение закрыто до получения конечных счётчиков SQL Server.' }
            }
        }
        finally {
            [Console]::TreatControlCAsInput = $previousControlMode
            if ($null -ne $cmd) { $cmd.Dispose() }
            if ($null -ne $conn) { $conn.Dispose() }
        }
    }
}

function New-MssqlObservationParameter {
    param([object[]]$Samples, $Context)

    $durations = @($Samples | Where-Object { $null -ne $_.duration_ms } |
        ForEach-Object { $_.duration_ms } | Sort-Object)
    $count = $durations.Count
    $timing = @{ count = $count; min_ms = $null; median_ms = $null; max_ms = $null }
    if ($count -gt 0) {
        $lower = [math]::Floor(($count - 1) / 2)
        $upper = [math]::Floor($count / 2)
        $timing.min_ms = $durations[0]
        $timing.median_ms = ($durations[$lower] + $durations[$upper]) / 2
        $timing.max_ms = $durations[-1]
    }

    $parameter = @{
        key = '_calc_activity_series'
        value = $Samples
        timing = $timing
        section = 'runtime'
        label = 'Наблюдение за выполнением запросов 1С'
        display = "Замеров: $($Samples.Count)"
    }
    if ($null -ne $Context) { $parameter.context = $Context }
    $parameter
}

function Invoke-MssqlCommand {
    param(
        [hashtable]$Connection,
        [string]$Database = 'master',
        [string]$Query,
        [string]$InputFile
    )

    $rows = @()
    $err = ''
    $exitCode = -1
    try {
        if (-not $Connection.UseWindowsAuth -and [string]::IsNullOrEmpty($Connection.Username)) {
            throw 'Для SQL-аутентификации требуется параметр -Username.'
        }

        if ($Connection.SqlcmdPath) {
            if (-not (Test-Path -LiteralPath $Connection.SqlcmdPath -PathType Leaf)) {
                throw "Указанный путь к sqlcmd не существует: $($Connection.SqlcmdPath)"
            }
            $authArgs = Get-SqlcmdAuthArgs -UseWindowsAuth $Connection.UseWindowsAuth -Username $Connection.Username -Password $Connection.Password
            $baseArgs = @('-S', $Connection.Server) + $authArgs + @('-d', $Database)
            if ($InputFile) { $baseArgs += @('-s', '|') }
            $raw = Invoke-SqlcmdRaw -SqlcmdPath $Connection.SqlcmdPath -BaseArgs $baseArgs -Query $Query -InputFile $InputFile

            $exitCode = $raw.ExitCode
            $err = $raw.ErrorText
            if ($exitCode -ne 0 -and -not $err) {
                $err = Get-SqlcmdErrorTail -Lines $raw.Lines
            }
            if ($exitCode -eq 0) {
                $rows = @(
                    if ($InputFile) { ConvertFrom-MssqlPipeOutput -Lines $raw.Lines }
                    else { $raw.Lines }
                )
            }
        }
        else {
            Write-Verbose "Подключение через SqlClient: $($Connection.Server), БД '$Database'"
            $rows = @(Invoke-MssqlSqlClient -Connection $Connection -Database $Database -Query $Query -InputFile $InputFile)
            $exitCode = 0
        }
    }
    catch {
        $exitCode = -1
        $err = $_.Exception.GetBaseException().Message
    }

    if ($err -and -not $Connection.UseWindowsAuth -and $Connection.Password) {
        $err = $err.Replace($Connection.Password, '***')
    }

    return [PSCustomObject]@{
        ExitCode  = $exitCode
        Rows      = @($rows)
        ErrorText = $err
    }
}

# ---------------------------------------------------------------------------
# Публичные функции
# ---------------------------------------------------------------------------

function Test-MssqlConnection {
    <#
    .SYNOPSIS
        Проверяет подключение к экземпляру MS SQL Server.
    .DESCRIPTION
        Выполняет простой запрос SELECT @@VERSION.
        Поддерживает Windows-аутентификацию (по умолчанию) и SQL-аутентификацию
        (передайте -UseWindowsAuth:$false и -Username/-Password).
    .PARAMETER ServerHost
        Имя сервера или IP. По умолчанию: localhost.
    .PARAMETER InstanceName
        Имя экземпляра (MSSQLSERVER для default, либо named instance).
    .PARAMETER Port
        TCP-порт. Если задан — используется tcp:<host>,<port>.
    .PARAMETER UseWindowsAuth
        $true — Windows-аутентификация (-E). По умолчанию.
    .PARAMETER Username
        Логин для SQL-аутентификации.
    .PARAMETER Password
        Пароль для SQL-аутентификации.
    .PARAMETER SqlcmdPath
        Полный путь к sqlcmd.exe. Автопоиск при отсутствии пути, SqlClient при отсутствии sqlcmd.
    .OUTPUTS
        [PSCustomObject] @{ Success; ExitCode; Output; Error }
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [Parameter()]
        [string]$ServerHost = 'localhost',

        [Parameter()]
        [string]$InstanceName,

        [Parameter()]
        [int]$Port = 0,

        [Parameter()]
        [bool]$UseWindowsAuth = $true,

        [Parameter()]
        [string]$Username,

        [Parameter()]
        [string]$Password,

        [Parameter()]
        [string]$SqlcmdPath
    )

    if (-not $SqlcmdPath) { $SqlcmdPath = Find-SqlcmdExecutable }
    $connection = @{
        Server         = Get-MssqlServerString -ServerHost $ServerHost -InstanceName $InstanceName -Port $Port
        SqlcmdPath     = $SqlcmdPath
        UseWindowsAuth = $UseWindowsAuth
        Username       = $Username
        Password       = $Password
    }

    $result = Invoke-MssqlCommand -Connection $connection -Query 'SET NOCOUNT ON; SELECT @@VERSION;'

    return [PSCustomObject]@{
        Success  = ($result.ExitCode -eq 0)
        ExitCode = $result.ExitCode
        Output   = (($result.Rows | Where-Object { $_ -is [string] -and $_.Trim() -ne '' }) -join [Environment]::NewLine)
        Error    = $result.ErrorText
    }
}

function Find-1CDatabasesOnMssql {
    <#
    .SYNOPSIS
        Находит базы 1С на экземпляре MS SQL Server.
    .DESCRIPTION
        Ищет характерные таблицы 1С в доступных пользовательских базах.
        При ошибке доступа к отдельной базе продолжает поиск.

    .PARAMETER ServerHost
        Имя/IP сервера.
    .PARAMETER InstanceName
        Имя экземпляра (для default — MSSQLSERVER).
    .PARAMETER Port
        TCP-порт.
    .PARAMETER UseWindowsAuth
        $true — Windows-аутентификация (по умолчанию).
    .PARAMETER Username
        Логин SQL Auth.
    .PARAMETER Password
        Пароль SQL Auth.
    .PARAMETER SqlcmdPath
        Путь к sqlcmd.exe.
    .OUTPUTS
        [string[]] Имена баз, похожих на 1С.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter()]
        [string]$ServerHost = 'localhost',

        [Parameter()]
        [string]$InstanceName,

        [Parameter()]
        [int]$Port = 0,

        [Parameter()]
        [bool]$UseWindowsAuth = $true,

        [Parameter()]
        [string]$Username,

        [Parameter()]
        [string]$Password,

        [Parameter()]
        [string]$SqlcmdPath
    )

    if (-not $SqlcmdPath) { $SqlcmdPath = Find-SqlcmdExecutable }
    $connection = @{
        Server         = Get-MssqlServerString -ServerHost $ServerHost -InstanceName $InstanceName -Port $Port
        SqlcmdPath     = $SqlcmdPath
        UseWindowsAuth = $UseWindowsAuth
        Username       = $Username
        Password       = $Password
    }

    # --- Список пользовательских ONLINE-баз ---
    # Маркер 'DB:' отличает данные от служебных строк sqlcmd.
    $listQuery = "SET NOCOUNT ON; SELECT 'DB:' + name AS row FROM sys.databases " +
                 "WHERE database_id > 4 " +
                 "AND name NOT IN ('distribution','SSISDB','ReportServer','ReportServerTempDB') " +
                 "AND state_desc = 'ONLINE' " +
                 "ORDER BY name;"

    $listResult = Invoke-MssqlCommand -Connection $connection -Query $listQuery
    if ($listResult.ExitCode -ne 0) {
        Write-Warning "Не удалось получить список баз (код $($listResult.ExitCode)). $($listResult.ErrorText)"
        return @()
    }

    # sqlcmd дополняет строки пробелами до ширины колонки.
    $databases = @($listResult.Rows |
        Where-Object { $_ -is [string] -and $_ -like 'DB:*' } |
        ForEach-Object {
            $dbName = $_.Substring(3)
            if ($SqlcmdPath) { $dbName.TrimEnd() } else { $dbName }
        })

    if ($databases.Count -eq 0) {
        return @()
    }

    # Маркер 'CNT:' отличает данные от служебных строк sqlcmd.
    $probeQuery = "SET NOCOUNT ON; " +
                  "SELECT 'CNT:' + CAST(COUNT(*) AS VARCHAR(10)) AS row FROM sys.tables " +
                  "WHERE name IN ('Config','Params','_users','_yearoffset');"

    $found = New-Object System.Collections.Generic.List[string]

    foreach ($dbName in $databases) {
        $probe = Invoke-MssqlCommand -Connection $connection -Database $dbName -Query $probeQuery

        if ($probe.ExitCode -ne 0) {
            Write-Verbose "Пропущена база '$dbName': $($probe.ErrorText)"
            continue
        }

        $countLine = $probe.Rows | Where-Object { $_ -is [string] -and $_ -like 'CNT:*' } | Select-Object -First 1
        $count = 0
        if ($countLine -and [int]::TryParse($countLine.Substring(4), [ref]$count) -and $count -ge 3) {
            [void]$found.Add($dbName)
        }
    }

    return $found.ToArray()
}

function ConvertFrom-MssqlResultFields {
    param([string[]]$Fields)

    if ($Fields.Count -ne 6 -or $Fields[0].Trim() -notmatch '^\d+$') { return }

    return [PSCustomObject]@{
        N            = $Fields[0].Trim()
        Section      = $Fields[1].Trim()
        Key          = $Fields[2].Trim()
        Problem      = $Fields[3].Trim()
        CurrentValue = $Fields[4].Trim()
        Value        = $Fields[5].Trim()
        Status       = ''
        Detected     = ''
        Impact       = ''
    }
}

function ConvertFrom-MssqlPipeOutput {
    param([string[]]$Lines)

    foreach ($line in $Lines) {
        if ($line -notlike '*|*') { continue }
        # Value может содержать '|' внутри JSON.
        ConvertFrom-MssqlResultFields -Fields ($line -split '\|', 6)
    }
}

function Invoke-MssqlSqlDiagnostic {
    <#
    .SYNOPSIS
        Запускает T-SQL коллектор Collect-MSSQL-1C-Data.sql и возвращает результаты.
    .DESCRIPTION
        Использует sqlcmd при наличии или встроенный в Windows PowerShell SqlClient.
        Оба варианта сохраняют кириллицу в результатах коллектора.

        База подключения по умолчанию: master (коллектор сам читает по серверу
        и tempdb; при необходимости можно указать -Database).
    .PARAMETER ServerHost
        Имя/IP сервера.
    .PARAMETER InstanceName
        Имя экземпляра (MSSQLSERVER для default).
    .PARAMETER Port
        TCP-порт; если указан — приоритетнее instance.
    .PARAMETER Database
        База для подключения (по умолчанию master).
    .PARAMETER UseWindowsAuth
        $true — Windows-аутентификация. По умолчанию.
    .PARAMETER Username
        Логин SQL Auth.
    .PARAMETER Password
        Пароль SQL Auth.
    .PARAMETER SqlcmdPath
        Путь к sqlcmd.exe.
    .PARAMETER SqlScriptPath
        Путь к T-SQL файлу. По умолчанию — Collect-MSSQL-1C-Data.sql рядом.
    .OUTPUTS
        [PSCustomObject[]]
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param(
        [Parameter()]
        [string]$ServerHost = 'localhost',

        [Parameter()]
        [string]$InstanceName,

        [Parameter()]
        [int]$Port = 0,

        [Parameter()]
        [string]$Database = 'master',

        [Parameter()]
        [bool]$UseWindowsAuth = $true,

        [Parameter()]
        [string]$Username,

        [Parameter()]
        [string]$Password,

        [Parameter()]
        [string]$SqlcmdPath,

        [Parameter()]
        [string]$SqlScriptPath
    )

    if (-not $SqlcmdPath) { $SqlcmdPath = Find-SqlcmdExecutable }
    $connection = @{
        Server         = Get-MssqlServerString -ServerHost $ServerHost -InstanceName $InstanceName -Port $Port
        SqlcmdPath     = $SqlcmdPath
        UseWindowsAuth = $UseWindowsAuth
        Username       = $Username
        Password       = $Password
    }

    if ([string]::IsNullOrEmpty($SqlScriptPath)) {
        $moduleDir = $PSScriptRoot
        $SqlScriptPath = Join-Path -Path $moduleDir -ChildPath $script:SqlScriptRelativePath
        $SqlScriptPath = [System.IO.Path]::GetFullPath($SqlScriptPath)
    }
    if (-not (Test-Path -LiteralPath $SqlScriptPath -PathType Leaf)) {
        throw "Файл сбора данных SQL Server не найден: $SqlScriptPath"
    }
    Write-Verbose "T-SQL скрипт: $SqlScriptPath"

    $SqlScriptPath = (Get-Item -LiteralPath $SqlScriptPath).FullName
    $sql = Get-Content -LiteralPath $SqlScriptPath -Raw -Encoding UTF8
    $activityMarker = '-- {{CALC_ACTIVITY}}'
    $assembledPath = $null
    $instanceClock = [Diagnostics.Stopwatch]::StartNew()
    $instanceLineOpen = $false
    Write-Host '    - общие настройки сервера, память, ожидания и диски...' -ForegroundColor Gray -NoNewline
    $instanceLineOpen = $true
    try {
        if ($sql -and $sql.Contains($activityMarker)) {
            $activitySql = Get-Content -LiteralPath $script:ActivitySqlPath -Raw -Encoding UTF8 -ErrorAction Stop
            $assembledPath = [IO.Path]::GetTempFileName()
            [IO.File]::WriteAllText($assembledPath, $sql.Replace($activityMarker, $activitySql), [Text.Encoding]::UTF8)
            $SqlScriptPath = $assembledPath
        }
        $result = Invoke-MssqlCommand -Connection $connection -Database $Database -InputFile $SqlScriptPath
    }
    catch {
        if ($instanceLineOpen) {
            Write-Host ''
            $instanceLineOpen = $false
        }
        throw
    }
    finally {
        if ($assembledPath) { Remove-Item -LiteralPath $assembledPath }
    }
    if ($result.ExitCode -ne 0) {
        if ($instanceLineOpen) { Write-Host '' }
        throw "SQL Server не вернул данные (код $($result.ExitCode)). $($result.ErrorText)"
    }
    Write-Host (' {0} сек.' -f [int][math]::Round($instanceClock.Elapsed.TotalSeconds)) -ForegroundColor Green
    $instanceLineOpen = $false

    $parsed = $result.Rows
    if ($parsed.Count -eq 0) {
        throw "В ответе SQL Server нет записей в ожидаемом формате."
    }
    Write-Verbose "Получено записей: $($parsed.Count)"

    $sqlMajor = 0
    $majorRow = $parsed | Where-Object Key -eq '_info_sql_major' | Select-Object -First 1
    if ($majorRow) { [void][int]::TryParse($majorRow.Value, [ref]$sqlMajor) }

    # Per-DB коллектор дополняет основной сбор данными выбранной базы или найденных 1С-баз.
    $systemDbs = @('master', 'tempdb', 'model', 'msdb')
    $dbScopeCount = [int]($systemDbs -notcontains $Database)
    $emptyAplDbCount = 0
    $perDbScriptPath = $null
    try {
        $perDbScriptPath = Join-Path -Path $PSScriptRoot -ChildPath $script:PerDbSqlScriptRelativePath
        $perDbScriptPath = [System.IO.Path]::GetFullPath($perDbScriptPath)
    }
    catch {
        $perDbScriptPath = $null
    }

    if ($null -ne $perDbScriptPath -and (Test-Path -LiteralPath $perDbScriptPath -PathType Leaf)) {
        Write-Verbose "Per-DB скрипт: $perDbScriptPath"

        $oneCDatabases = @()

        if ($systemDbs -notcontains $Database.ToLower()) {
            # Указана конкретная пользовательская БД — итерируем только её.
            $oneCDatabases = @($Database)
            Write-Verbose "Per-DB iteration: scope=selected → только '$Database' (как PostgreSQL-подход)"
        }
        else {
            # При запуске из системной базы сначала ищем базы 1С.
            try {
                $oneCDatabases = @(Find-1CDatabasesOnMssql `
                    -ServerHost $ServerHost `
                    -InstanceName $InstanceName `
                    -Port $Port `
                    -UseWindowsAuth $UseWindowsAuth `
                    -Username $Username `
                    -Password $Password `
                    -SqlcmdPath $SqlcmdPath)
            }
            catch {
                Write-Warning "Не удалось найти базы 1С для сбора данных. $($_.Exception.Message)"
                $oneCDatabases = @()
            }
            Write-Verbose "Per-DB iteration: scope=discovery (master mode) → найдено 1С-баз: $($oneCDatabases.Count)"
        }

        $dbScopeCount = $oneCDatabases.Count
        if ($dbScopeCount -gt 0) {
            $perDbStages = @(Split-MssqlScriptStages -InputFile $perDbScriptPath)
            Write-Host ''
            Write-Host ('  Проверка баз данных 1С (всего: {0})' -f $oneCDatabases.Count) -ForegroundColor Cyan
            Write-Host '  На крупных базах проверка индексов может занять несколько минут.' -ForegroundColor Gray

            # Уже собранные ключи (после основного коллектора), чтобы не делать
            # дубликаты, если основной коллектор уже эмитил _apl_<db> для этой
            # же базы (сценарий: -Database указали явно на 1С-базу).
            $existingKeys = New-Object System.Collections.Generic.HashSet[string]
            foreach ($r in $parsed) {
                if (($null -ne $r) -and (-not [string]::IsNullOrEmpty($r.Key))) {
                    [void]$existingKeys.Add($r.Key)
                }
            }

            $perDbRows = New-Object System.Collections.Generic.List[PSCustomObject]
            $dbIdx = 0

            foreach ($dbName in $oneCDatabases) {
                if ([string]::IsNullOrEmpty($dbName)) { continue }
                $dbIdx++
                $dbClock = [Diagnostics.Stopwatch]::StartNew()
                Write-Host ('  [{0}/{1}] База {2}' -f $dbIdx, $oneCDatabases.Count, $dbName) -ForegroundColor White
                $perDbResult = Invoke-MssqlPerDbStages -Connection $connection -Database $dbName -Stages $perDbStages
                if ($perDbResult.ExitCode -ne 0) {
                    $stageInfo = if ($perDbResult.FailedStage) { " на шаге '$($perDbResult.FailedStage)'" } else { '' }
                    $codeInfo = if ($perDbResult.ExitCode -gt 0) { " (код $($perDbResult.ExitCode))" } else { '' }
                    Write-Warning "Не удалось собрать данные базы '$dbName'$stageInfo$codeInfo. $($perDbResult.ErrorText)"
                    continue
                }

                foreach ($row in $perDbResult.Rows) {
                    if ($null -eq $row) { continue }
                    if ([string]::IsNullOrEmpty($row.Key)) { continue }
                    # Основной коллектор может уже вернуть _apl_<db>.
                    if ($existingKeys.Contains($row.Key)) { continue }
                    [void]$existingKeys.Add($row.Key)
                    [void]$perDbRows.Add($row)
                }
                # Запрос APL не возвращает строки, если в базе нет индексов.
                if (-not $existingKeys.Contains(('_apl_' + $dbName).TrimEnd())) { $emptyAplDbCount++ }
                $dbSecs = [int][math]::Round($dbClock.Elapsed.TotalSeconds)
                Write-Host ('    База проверена за {0} сек.' -f $dbSecs) -ForegroundColor Green
            }

            if ($perDbRows.Count -gt 0) {
                Write-Verbose "Per-DB iteration: добавлено $($perDbRows.Count) строк по $($oneCDatabases.Count) базам."
                $parsed = @($parsed) + $perDbRows.ToArray()
            }
        }
    }
    else {
        Write-Verbose "Per-DB скрипт не найден: $perDbScriptPath — итерация пропущена."
    }

    # Рассчитываем сводные показатели по измерениям из отдельных баз.
    $maxMetrics = @(
        @{ N = 750; Section = 'statistics'; Key = 'worst_stats_high_change_count'; Source = '_stats_summary_'; Field = 'high_change'
           Label = 'Макс. количество статистик с >20% изменений (по всем БД)' }
        @{ N = 751; Section = 'statistics'; Key = 'worst_stats_max_age_days'; Source = '_stats_summary_'; Field = 'max_age_days'
           Label = 'Макс. возраст статистик (по всем БД), дн' }
        @{ N = 752; Section = 'statistics'; Key = 'worst_stats_older_7d_count'; Source = '_stats_summary_'; Field = 'older_7d'
           Label = 'Макс. количество статистик старше 7 дней (по всем БД)' }
        @{ N = 753; Section = 'statistics'; Key = 'worst_stats_older_30d_count'; Source = '_stats_summary_'; Field = 'older_30d'
           Label = 'Макс. количество статистик старше 30 дней (по всем БД)' }
        @{ N = 766; Section = 'statistics'; Key = 'worst_stats_auto_stale_count'; Source = '_stats_summary_'; Field = 'auto_stale'
           Label = 'Макс. количество статистик выше порога автообновления (по всем БД)'
           Related = @(
               @{ N = 767; Key = 'worst_stats_auto_stale_tables'; Field = 'auto_stale_tables'; Label = 'Затронутые таблицы в той же базе' }
               @{ N = 768; Key = 'worst_stats_auto_stale_rows'; Field = 'auto_stale_rows'; Label = 'Строки в затронутых таблицах той же базы' }
               @{ N = 769; Key = 'worst_stats_auto_stale_db_high_change_count'; Field = 'high_change'; Label = 'Статистики с долей изменений свыше 20 % в той же базе' }
           ) }
        @{ N = 754; Section = 'statistics'; Key = 'worst_allow_page_locks_off_pct'; Source = '_apl_'; Field = 'pct'; Format = 'F3'
           Label = 'Макс. % индексов без ALLOW_PAGE_LOCKS=ON (по всем БД)' }
        @{ N = 755; Section = 'maintenance'; Key = 'worst_index_high_frag_count'; Source = '_index_fragmentation_summary_'; Field = 'high_frag_count'
           Label = 'Макс. количество индексов с фрагментацией > 30% (по всем БД)' }
        @{ N = 756; Section = 'maintenance'; Key = 'worst_index_max_frag_pct'; Source = '_index_fragmentation_summary_'; Field = 'max_frag_pct'; Format = 'F1'
           Label = 'Макс. % фрагментации индекса (по всем БД)' }
        @{ N = 770; Section = 'maintenance'; Key = 'worst_index_high_frag_size_mb'; Source = '_index_fragmentation_summary_'; Field = 'high_frag_size_mb'
           Label = 'Макс. суммарный объём индексов с фрагментацией > 30% (по всем БД), МБ' }
        @{ N = 757; Section = 'maintenance'; Key = 'worst_large_uncompressed_table_count'; Source = '_large_uncompressed_'; Field = 'count'
           Label = 'Макс. количество несжатых таблиц > 10 ГБ (по всем БД)' }
    )
    foreach ($metric in $maxMetrics) {
        $metric.Maximum = 0.0
        $metric.Observed = if ($metric.Source -eq '_apl_') { $emptyAplDbCount } else { 0 }
    }
    $totalLegacyCeOnCount       = 0
    $totalDscMaxdopOverride     = 0
    $totalDscParamSniffingOff   = 0
    $totalQsOffCount            = 0
    $totalQsReadOnlyCount       = 0
    $totalTrustworthyOnCount    = 0
    $totalAdrDisabledLargeCount = 0
    $observed = @{ LegacyCe = 0; Maxdop = 0; Sniffing = 0; QueryStore = 0; Trustworthy = 0; Adr = 0 }
    foreach ($r in $parsed) {
        if ($null -eq $r -or [string]::IsNullOrEmpty($r.Key)) { continue }
        try {
            if ($r.Key -match '^(_stats_summary_|_apl_|_index_fragmentation_summary_|_large_uncompressed_)') {
                $source = $Matches[1]
                # SUM над пустым набором статистик даёт SQL NULL во всей строке JSON.
                $emptyStats = $source -eq '_stats_summary_' -and
                    ([string]::IsNullOrEmpty($r.Value) -or $r.Value -ceq 'NULL')
                $j = if (-not $emptyStats) { ConvertFrom-Json $r.Value -ErrorAction Stop }
                foreach ($metric in $maxMetrics) {
                    if ($metric.Source -ne $source) { continue }
                    $sample = if (-not $emptyStats) { $j.PSObject.Properties[$metric.Field].Value }
                              elseif (-not $metric.Related) { 0 }
                    if ($null -eq $sample) { continue }
                    if ($metric.Observed -eq 0 -or [double]$sample -gt $metric.Maximum) {
                        $metric.Maximum = [double]$sample
                        $metric.AtMaximum = $j
                    }
                    $metric.Observed++
                }
            }
            elseif ($r.Key -like '_dsc_*') {
                $j = ConvertFrom-Json $r.Value -ErrorAction Stop
                $value = 0
                if (-not [int]::TryParse([string]$j.value, [ref]$value)) { continue }
                switch ($j.name) {
                    'LEGACY_CARDINALITY_ESTIMATION' {
                        $observed.LegacyCe++
                        if ($value -eq 1) { $totalLegacyCeOnCount++ }
                    }
                    'MAXDOP' {
                        $observed.Maxdop++
                        if ($value -ne 0) { $totalDscMaxdopOverride++ }
                    }
                    'PARAMETER_SNIFFING' {
                        $observed.Sniffing++
                        if ($value -eq 0) { $totalDscParamSniffingOff++ }
                    }
                }
            }
            elseif ($r.Key -like '_query_store_*') {
                $j = ConvertFrom-Json $r.Value -ErrorAction Stop
                $state = 0
                if ([int]::TryParse([string]$j.actual_state, [ref]$state)) {
                    $observed.QueryStore++
                    if ($state -eq 0) { $totalQsOffCount++ }
                    elseif ($state -eq 1) { $totalQsReadOnlyCount++ }
                }
            }
            elseif ($r.Key -like '_trustworthy_*') {
                $j = ConvertFrom-Json $r.Value -ErrorAction Stop
                $trustworthy = 0
                if ([int]::TryParse([string]$j.trustworthy_on, [ref]$trustworthy)) {
                    $observed.Trustworthy++
                    if ($trustworthy -eq 1) { $totalTrustworthyOnCount++ }
                }
            }
            elseif ($r.Key -like '_adr_*') {
                $j = ConvertFrom-Json $r.Value -ErrorAction Stop
                $adrOn = 0
                $sizeGb = 0
                if ([int]::TryParse([string]$j.adr_on, [ref]$adrOn) -and
                    [int]::TryParse([string]$j.size_gb, [ref]$sizeGb)) {
                    $observed.Adr++
                    if ($adrOn -eq 0 -and $sizeGb -ge 100) { $totalAdrDisabledLargeCount++ }
                }
            }
        } catch { }
    }

    # Десятичный разделитель чисел в данных не зависит от локали.
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($maxMetrics | Where-Object { $_.Observed -lt $dbScopeCount }) {
        Write-Warning 'По части показателей есть данные только для отдельных баз. Общие значения по этим показателям пропущены.'
    }
    $aggRows = @(
        foreach ($metric in $maxMetrics) {
            if ($metric.Observed -eq 0 -or $metric.Observed -ne $dbScopeCount) { continue }
            $value = $metric.Maximum.ToString($metric.Format, $inv)
            $display = if ($metric.Format) { $metric.Maximum.ToString('F1', $inv) + ' %' } else { $value }
            [PSCustomObject]@{
                N = $metric.N; Section = $metric.Section; Key = $metric.Key
                Label = $metric.Label; Problem = $metric.Label
                Display = $display; CurrentValue = $display; Value = $value
            }
            foreach ($related in $metric.Related) {
                $sample = $metric.AtMaximum.PSObject.Properties[$related.Field].Value
                if ($null -eq $sample) { continue }
                $value = $sample.ToString($inv)
                [PSCustomObject]@{
                    N = $related.N; Section = $metric.Section; Key = $related.Key
                    Label = $related.Label; Problem = $related.Label
                    Display = $value; CurrentValue = $value; Value = $value
                }
            }
        }
    )

    if ($dbScopeCount -gt 0) {
        $dbCounts = @(
            @{ N = 758; Section = 'instance_config'; Key = 'legacy_cardinality_estimator_db_count';
                Label = 'Баз 1С с устаревшим оценщиком количества строк (LEGACY_CE = ON)';
                Count = $totalLegacyCeOnCount; Observed = $observed.LegacyCe; MinMajor = 13 },
            @{ N = 760; Section = 'instance_config'; Key = 'dsc_maxdop_override_db_count';
                Label = 'Баз 1С с собственным лимитом параллелизма (MAXDOP)';
                Count = $totalDscMaxdopOverride; Observed = $observed.Maxdop; MinMajor = 13 },
            @{ N = 761; Section = 'instance_config'; Key = 'dsc_parameter_sniffing_off_db_count';
                Label = 'Баз 1С с выключенным parameter sniffing';
                Count = $totalDscParamSniffingOff; Observed = $observed.Sniffing; MinMajor = 13 },
            @{ N = 762; Section = 'query_store'; Key = 'query_store_off_db_count';
                Label = 'Баз 1С с выключенным Query Store';
                Count = $totalQsOffCount; Observed = $observed.QueryStore; MinMajor = 13 },
            @{ N = 763; Section = 'query_store'; Key = 'query_store_read_only_db_count';
                Label = 'Баз 1С с переполненным Query Store (READ_ONLY)';
                Count = $totalQsReadOnlyCount; Observed = $observed.QueryStore; MinMajor = 13 },
            @{ N = 764; Section = 'security'; Key = 'trustworthy_on_db_count';
                Label = 'Баз 1С с включённым режимом доверия (TRUSTWORTHY = ON)';
                Count = $totalTrustworthyOnCount; Observed = $observed.Trustworthy; MinMajor = 0 },
            @{ N = 765; Section = 'recovery'; Key = 'adr_disabled_large_db_count';
                Label = 'Крупных 1С-баз (>=100 ГБ) без ускоренного восстановления';
                Count = $totalAdrDisabledLargeCount; Observed = $observed.Adr; MinMajor = 15 }
        )

        foreach ($metric in $dbCounts) {
            if ($sqlMajor -gt 0 -and $sqlMajor -lt $metric.MinMajor) { continue }
            $incomplete = $metric.Observed -ne $dbScopeCount
            if ($incomplete -and $metric.Count -eq 0) { continue }

            $display = [string]$metric.Count
            if ($incomplete) { $display = "Не менее $display" }
            $aggRows += [PSCustomObject]@{
                N = $metric.N
                Section = $metric.Section
                Key = $metric.Key
                Label = $metric.Label
                Problem = $metric.Label
                Display = $display
                CurrentValue = $display
                Value = [string]$metric.Count
            }
        }
    }
    $parsed = @($parsed) + $aggRows
    Write-Verbose "Сводные показатели по выборке из $dbScopeCount баз: $($aggRows.Count)"

    return $parsed
}

# ---------------------------------------------------------------------------
# Экспорт
# ---------------------------------------------------------------------------

Export-ModuleMember -Function 'Test-MssqlConnection', 'Invoke-MssqlSqlDiagnostic', 'Find-1CDatabasesOnMssql',
    'Get-MssqlLiveActivityPreview', 'Invoke-MssqlActivityObservation', 'New-MssqlObservationParameter'
