<#
  Ticker local server (the database keeps its original name, Tracklane)
  ----------------------
  Serves the app from ./public and a JSON REST API backed by Microsoft SQL Server.

  Run:   pwsh -File server.ps1                       (opens http://localhost:3000)
         pwsh -File server.ps1 -Port 4000 -NoBrowser
         pwsh -File server.ps1 -SqlServer ".\SQLEXPRESS" -Database Tracklane

  Connection (first match wins):
    1. $env:TRACKLANE_CONNECTION_STRING   full ADO.NET connection string (use for SQL logins)
    2. -SqlServer / -Database parameters   Windows authentication (default: localhost / Tracklane)

  On first start the database is created automatically. Tables come from the numbered files in
  ./migrations, which run once each on every database (see "Database changes" in README.md).
  If ./data/db.json exists (the old file storage) it is imported, otherwise ./seed.json is loaded
  as sample data.
#>
param(
  [int]$Port = 3000,
  [switch]$NoBrowser,
  [string]$SqlServer = ($env:TRACKLANE_SQL_SERVER ?? 'localhost'),
  [string]$Database  = ($env:TRACKLANE_DATABASE ?? 'Tracklane'),
  [ValidateRange(1, 64)][int]$Threads = 8      # requests handled at the same time (TRK-23)
)

$ErrorActionPreference = 'Stop'
# What exists before Ticker defines anything: everything defined after this is copied
# into each worker thread (TRK-23), so the workers see the same functions and settings.
$BuiltinVars = @(Get-Variable -Scope Script | ForEach-Object Name) + 'BuiltinVars', 'BuiltinFns'
$BuiltinFns  = @(Get-ChildItem function: | ForEach-Object Name)
Add-Type -AssemblyName System.Data.SqlClient

$Root     = $PSScriptRoot
$Public   = [IO.Path]::GetFullPath((Join-Path $Root 'public')) + [IO.Path]::DirectorySeparatorChar
$SeedPath = Join-Path $Root 'seed.json'
$Legacy   = Join-Path $Root 'data\db.json'
$Tracked  = @('status', 'priority', 'assigneeId', 'projectId', 'estimate')   # issue fields that create activity entries
$MetaKeys = @('workspace', 'teamKey', 'currentUserId')
$EditableMeta = @('workspace', 'teamKey', 'allowSignup')           # what admins can change via PATCH /api/meta
$MaxPendingSignups = 25                                            # sign-ups waiting for approval, in total...
$SignupsPerHour    = 10                                            # ...and per address per hour (TRK-34)
$Signups      = [hashtable]::Synchronized(@{})                      # address -> recent sign-up times, shared by all worker threads
$WorkdayHours = 8                                                  # a normal day, used to suggest timesheet hours (TRK-38)
$LongWeekHours = 45                                                # burnout radar (TRK-40): a week over this many hours is long...
$LongWeekRun   = 3                                                 # ...and this many long weeks in a row gets flagged
$NoLeaveDays   = 90                                                # ...as does going this many days without a day of leave
$RadarWeeks    = 8                                                 # weeks of history the radar shows
$SessionDays  = 7
$MaxFailures  = 5                                                  # wrong passwords before a username is locked...
$LockMinutes  = 5                                                  # ...for this long
$PwIterations = 210000                                             # PBKDF2-SHA256 work factor (OWASP 2023+)
$Failures     = [hashtable]::Synchronized(@{})                      # username -> @{ Count; Until }, shared by all worker threads

# JSON field name -> SQL column, per resource. id / createdAt / updatedAt are common to all.
$Schema = [ordered]@{
  # Password columns are deliberately not listed, so they can never be read or written through the API.
  members  = @{ Table = 'Members';  Cols = [ordered]@{ name = 'Name'; color = 'Color'; username = 'Username'; role = 'Role'; active = 'Active'; pending = 'ApprovalPending' } }
  labels   = @{ Table = 'Labels';   Cols = [ordered]@{ name = 'Name'; color = 'Color' } }
  projects = @{ Table = 'Projects'; Cols = [ordered]@{ name = 'Name'; description = 'Description'; status = 'Status'; leadId = 'LeadId'; targetDate = 'TargetDate'; color = 'Color' } }
  issues   = @{ Table = 'Issues';   Cols = [ordered]@{ number = 'Number'; title = 'Title'; description = 'Description'; status = 'Status'; priority = 'Priority'; assigneeId = 'AssigneeId'; projectId = 'ProjectId'; dueDate = 'DueDate'; creatorId = 'CreatorId'; estimate = 'EstimateHours' } }
  comments = @{ Table = 'Comments'; Cols = [ordered]@{ kind = 'Kind'; issueId = 'IssueId'; authorId = 'AuthorId'; body = 'Body'; field = 'Field'; from = 'FromValue'; to = 'ToValue'; workDate = 'WorkDate' } }
}

# Database changes live in ./migrations as numbered .sql files (see "Database changes" in README.md).
# Each runs once, in its own transaction, and is recorded in dbo.SchemaVersions.
$MigrationsDir  = Join-Path $Root 'migrations'
$BeforeUpdates  = 'C:\Users\Public\Documents\Tracklane Backups\Before updates'   # backups taken before a migration runs
$KeepBeforeUpdates = 10

# ---------- database access ----------
$ConnStr = $env:TRACKLANE_CONNECTION_STRING
if (-not $ConnStr) {
  $ConnStr = "Server=$SqlServer;Database=$Database;Integrated Security=True;TrustServerCertificate=True;Application Name=Ticker;Connect Timeout=10"
}
$script:conn = $null
$script:tx = $null

function Open-Db {
  if ($script:conn) { try { $script:conn.Dispose() } catch { } }
  $script:conn = [System.Data.SqlClient.SqlConnection]::new($ConnStr)
  try { $script:conn.Open() }
  catch {
    # After a failed login the pool replays the same error for up to a minute
    # ("blocking period"); clear it so the next retry really tries again.
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()
    $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
    throw $e.Message
  }
}

# Makes sure the connection is usable before each API request. A connection can
# still say "Open" after SQL Server restarts, so ping it; if the ping fails,
# throw away the dead pooled connections and reconnect. Pinging first (instead
# of retrying the request) means a write is never sent twice.
function Confirm-Db {
  if ($script:conn -and $script:conn.State -eq [System.Data.ConnectionState]::Open) {
    try {
      $ping = $script:conn.CreateCommand()
      $ping.CommandText = 'SELECT 1'
      $ping.CommandTimeout = 5
      [void]$ping.ExecuteScalar()
      $ping.Dispose()
      return
    }
    catch { [System.Data.SqlClient.SqlConnection]::ClearAllPools() }
  }
  Open-Db
}

# True when the last error broke the database connection (as opposed to a bad query).
function Test-DbLost {
  -not $script:conn -or $script:conn.State -ne [System.Data.ConnectionState]::Open
}

# Runs SQL with named parameters. Returns rows (list of hashtables), a scalar, or nothing.
function Invoke-Sql([string]$Sql, [hashtable]$Params = @{}, [switch]$Scalar, [switch]$NonQuery, [int]$Timeout = 30) {
  $cmd = $script:conn.CreateCommand()
  $cmd.CommandText = $Sql
  $cmd.CommandTimeout = $Timeout
  if ($script:tx) { $cmd.Transaction = $script:tx }
  foreach ($k in $Params.Keys) {
    $v = $Params[$k]
    if ($null -eq $v) { $v = [DBNull]::Value }
    [void]$cmd.Parameters.AddWithValue("@$k", $v)
  }
  try {
    if ($NonQuery) { [void]$cmd.ExecuteNonQuery(); return }
    if ($Scalar) { $s = $cmd.ExecuteScalar(); if ($s -is [DBNull]) { return $null }; return $s }
    $rows = [System.Collections.Generic.List[object]]::new()
    $r = $cmd.ExecuteReader()
    try {
      while ($r.Read()) {
        $row = @{}
        for ($i = 0; $i -lt $r.FieldCount; $i++) {
          $v = $r.GetValue($i)
          if ($v -is [DBNull]) { $v = $null }
          elseif ($v -is [datetime]) { $v = $v.ToString('yyyy-MM-dd') }
          elseif ($v -is [byte]) { $v = [int]$v }
          $row[$r.GetName($i)] = $v
        }
        $rows.Add($row)
      }
    }
    finally { $r.Close() }
    return , $rows
  }
  finally { $cmd.Dispose() }
}

# Runs a script block inside a transaction; rolls back on any error.
function Use-Tx([scriptblock]$TxAction) {
  $script:tx = $script:conn.BeginTransaction()
  try {
    $txOut = & $TxAction
    $script:tx.Commit()
    return $txOut
  }
  catch {
    try { $script:tx.Rollback() } catch { }
    throw
  }
  finally { $script:tx = $null }
}

function Initialize-Database {
  $b = [System.Data.SqlClient.SqlConnectionStringBuilder]::new($ConnStr)
  # The builder is an IDictionary, so PowerShell needs the keyword indexer (not .InitialCatalog)
  $dbName = [string]$b['Initial Catalog']
  if ($dbName -notmatch '^[A-Za-z0-9_]+$') { throw "Invalid database name '$dbName' (letters, digits and _ only)" }
  $b['Initial Catalog'] = 'master'
  $m = [System.Data.SqlClient.SqlConnection]::new($b.ConnectionString)
  $m.Open()
  try {
    $c = $m.CreateCommand()
    $c.CommandText = "IF DB_ID(N'$dbName') IS NULL CREATE DATABASE [$dbName]"
    $c.CommandTimeout = 120   # creating a database can take longer than 30 s on a busy PC
    [void]$c.ExecuteNonQuery()
    # Row versioning (TRK-23): reads see the last saved version instead of waiting for a save
    # in progress, so lists stay quick while others are editing. Needs nobody else connected
    # to the database, so if another program is, carry on without it and try again next start.
    $c.CommandText = "IF EXISTS (SELECT 1 FROM sys.databases WHERE name = N'$dbName' AND is_read_committed_snapshot_on = 0) ALTER DATABASE [$dbName] SET READ_COMMITTED_SNAPSHOT ON WITH NO_WAIT"
    try { [void]$c.ExecuteNonQuery() }
    catch { Write-Host "  Note: row versioning is off because another program is connected to $dbName. Readers may wait for saves until it's on (it's tried again at every start)." -ForegroundColor DarkGray }
  }
  finally { $m.Close() }
  Open-Db
}

# ---------- migrations (TRK-21) ----------
# Lists ./migrations/NNN-some-name.sql in version order, with a checksum of each file.
function Get-Migrations {
  if (-not (Test-Path $MigrationsDir)) { throw "The migrations folder is missing: $MigrationsDir" }
  $seen = @{}
  $list = foreach ($f in Get-ChildItem $MigrationsDir -Filter '*.sql' -File) {
    if ($f.Name -notmatch '^(\d{3,})-[a-z0-9][a-z0-9-]*\.sql$') {
      throw "Migration file '$($f.Name)' must be named like 003-add-something.sql (number, dash, lowercase words)."
    }
    $v = [int]$Matches[1]
    if ($seen.ContainsKey($v)) { throw "Two migration files have number ${v}: $($seen[$v]) and $($f.Name)." }
    $seen[$v] = $f.Name
    # Line endings are normalized so a git CRLF/LF checkout doesn't look like an edit
    $text = [IO.File]::ReadAllText($f.FullName).Replace("`r`n", "`n")
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($text)))
    [pscustomobject]@{ Version = $v; Name = $f.Name; Text = $text; Checksum = $hash }
  }
  @($list | Sort-Object Version)
}

# Splits a script on lines that contain only GO, like SSMS and sqlcmd do.
function Split-SqlBatches([string]$Text) {
  @([regex]::Split($Text, '(?im)^[ \t]*GO[ \t]*;?[ \t]*$') | Where-Object { $_ -match '\S' -and ($_ -replace '(?m)^\s*--.*$', '') -match '\S' })
}

function Get-SchemaVersion { [int](Invoke-Sql 'SELECT ISNULL(MAX(Version), 0) FROM dbo.SchemaVersions' -Scalar) }

# Brings the database up to date. Already-applied files must not change; new files run in
# order, each in its own transaction, after a backup of a database that already holds data.
function Invoke-Migrations {
  Invoke-Sql @'
IF OBJECT_ID(N'dbo.SchemaVersions') IS NULL CREATE TABLE dbo.SchemaVersions (
  Version   int           NOT NULL PRIMARY KEY,
  Name      nvarchar(200) NOT NULL,
  Checksum  char(64)      NOT NULL,
  AppliedAt datetime2(0)  NOT NULL CONSTRAINT DF_SchemaVersions_AppliedAt DEFAULT SYSUTCDATETIME(),
  AppliedBy nvarchar(128) NOT NULL CONSTRAINT DF_SchemaVersions_AppliedBy DEFAULT SUSER_SNAME())
'@ -NonQuery

  # Only one server may update a database at a time
  $got = [int](Invoke-Sql "DECLARE @r int; EXEC @r = sp_getapplock @Resource = 'Tracklane migrations', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 60000; SELECT @r" -Scalar -Timeout 90)
  if ($got -lt 0) { throw 'Another Ticker server is updating this database. Try again in a minute.' }
  try {
    $files   = Get-Migrations
    $applied = @{}
    foreach ($row in (Invoke-Sql 'SELECT Version, Name, Checksum FROM dbo.SchemaVersions')) { $applied[[int]$row.Version] = $row }

    foreach ($v in $applied.Keys) {
      $f = $files | Where-Object Version -eq $v
      if (-not $f) { throw "The database has update $v ($($applied[$v].Name)) but this copy of Ticker doesn't have that file. Use the newer version of the app." }
      if ($f.Checksum -ne $applied[$v].Checksum) {
        throw "$($f.Name) was changed after it ran on this database. Put the change in a new migration file instead, and restore the original file."
      }
    }

    $pending = @($files | Where-Object { -not $applied.ContainsKey($_.Version) })
    if (-not $pending) { return }
    $latest = ($applied.Keys | Measure-Object -Maximum).Maximum
    $early = $pending | Where-Object { $_.Version -lt $latest } | Select-Object -First 1
    if ($early) { throw "$($early.Name) is numbered below update $latest, which already ran. Renumber it above $latest." }

    # Back up first when there is data to lose (not on a brand-new, empty database)
    if ($null -ne (Invoke-Sql "SELECT OBJECT_ID(N'dbo.Members')" -Scalar)) {
      $db = $script:conn.Database
      Write-Host "  Backing up $db before updating the database …" -ForegroundColor DarkGray
      $out = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $Root 'scripts\backup.ps1') -SqlServer $script:conn.DataSource -Database $db -Folder $BeforeUpdates -Keep $KeepBeforeUpdates 2>&1
      if ($LASTEXITCODE -ne 0) {
        throw "The backup before the update failed, so nothing was changed. $(($out | Select-Object -Last 1))"
      }
    }

    foreach ($m in $pending) {
      Write-Host "  Updating database: $($m.Name)" -ForegroundColor DarkGray
      try {
        Use-Tx {
          foreach ($batch in Split-SqlBatches $m.Text) { Invoke-Sql $batch -NonQuery -Timeout 0 }
          Invoke-Sql 'INSERT INTO dbo.SchemaVersions (Version, Name, Checksum) VALUES (@V, @N, @C)' @{ V = $m.Version; N = $m.Name; C = $m.Checksum } -NonQuery
        } | Out-Null
      }
      catch {
        $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
        throw "$($m.Name) failed and was undone: $($e.Message)"
      }
    }
  }
  finally {
    try { Invoke-Sql "EXEC sp_releaseapplock @Resource = 'Tracklane migrations', @LockOwner = 'Session'" -NonQuery } catch { }
  }
}

function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function New-Id([string]$prefix) { $prefix + '_' + [guid]::NewGuid().ToString('N').Substring(0, 10) }

function ConvertTo-DbValue([string]$Column, $Value) {
  if ($null -eq $Value) { return $null }
  if ($Column -in @('TargetDate', 'DueDate')) {
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return $null }
    return [string]$Value
  }
  if ($Column -in @('FromValue', 'ToValue')) { return [string]$Value }
  if ($Value -is [bool]) { return [int]$Value }
  return $Value
}

function ConvertTo-Item([string]$col, $row) {
  $cols = $Schema[$col].Cols
  $o = [ordered]@{ id = $row['Id'] }
  foreach ($k in $cols.Keys) { $o[$k] = $row[$cols[$k]] }
  $o['createdAt'] = $row['CreatedAt']
  $o['updatedAt'] = $row['UpdatedAt']
  if ($col -eq 'issues') {
    $o['labelIds'] = @()
    if ($null -ne $o['estimate']) { $o['estimate'] = [double]$o['estimate'] }   # TRK-39
    $o['logged'] = 0.0
    $o['blockedBy'] = @(); $o['blocks'] = @(); $o['blocked'] = $false   # TRK-45
  }
  if ($col -eq 'members') {
    # Only whether a password exists is shared, never the password data itself
    $o['active'] = [bool]$o['active']
    $o['pending'] = [bool]$o['pending']   # signed up, waiting for an admin to approve (TRK-34)
    $o['hasPassword'] = $null -ne $row['PasswordHash']
    $o['mustChangePassword'] = [bool]$row['MustChangePassword']
  }
  return $o
}

function Get-Items([string]$col, [string]$id) {
  $t = $Schema[$col]
  $p = @{}; $where = ''
  if ($id) { $where = ' WHERE Id = @Id'; $p['Id'] = $id }
  $order = if ($col -eq 'issues') { 'Number' } else { 'CreatedAt, Id' }
  $items = [System.Collections.Generic.List[object]]::new()
  $byId = @{}
  foreach ($r in (Invoke-Sql "SELECT * FROM dbo.$($t.Table)$where ORDER BY $order" $p)) {
    $it = ConvertTo-Item $col $r
    $items.Add($it); $byId[$it['id']] = $it
  }
  if ($col -eq 'issues' -and $items.Count) {
    $lw = ''; $lp = @{}
    if ($id) { $lw = ' WHERE IssueId = @Id'; $lp['Id'] = $id }
    foreach ($l in (Invoke-Sql "SELECT IssueId, LabelId FROM dbo.IssueLabels$lw" $lp)) {
      $x = $byId[$l['IssueId']]
      if ($x) { $x['labelIds'] = @($x['labelIds']) + $l['LabelId'] }
    }
    Add-LoggedHours $items; Add-Blocks $items
  }
  return , $items
}

function Get-Item([string]$col, [string]$id) {
  $l = Get-Items $col $id
  if ($l.Count) { return $l[0] }
  return $null
}

function Get-Meta {
  $m = [ordered]@{}
  foreach ($r in (Invoke-Sql 'SELECT [Key], [Value] FROM dbo.Meta')) { $m[$r['Key']] = $r['Value'] }
  $m['nextIssueNumber'] = [int]($m['nextIssueNumber'] ?? 1)
  return $m
}

function Set-Meta([string]$Key, $Value) {
  Invoke-Sql @'
MERGE dbo.Meta AS t USING (SELECT @K AS [Key], @V AS [Value]) AS s ON t.[Key] = s.[Key]
WHEN MATCHED THEN UPDATE SET [Value] = s.[Value]
WHEN NOT MATCHED THEN INSERT ([Key], [Value]) VALUES (s.[Key], s.[Value]);
'@ @{ K = $Key; V = [string]$Value } -NonQuery
}

function Get-State {
  $s = [ordered]@{ meta = (Get-Meta) }
  foreach ($col in $Schema.Keys) { $s[$col] = Get-Items $col }
  # Timesheets (TRK-37), so the backup download really holds everything
  $s['timeEntries'] = @(foreach ($r in (Invoke-Sql 'SELECT MemberId, IssueId, WorkDate, Hours FROM dbo.TimeEntries ORDER BY WorkDate, MemberId')) {
    [ordered]@{ memberId = $r['MemberId']; issueId = $r['IssueId']; date = $r['WorkDate']; hours = [double]$r['Hours'] } })
  $s['issueBlocks'] = @(foreach ($r in (Invoke-Sql 'SELECT BlockerId, BlockedId, CreatedBy, CreatedAt FROM dbo.IssueBlocks')) { [ordered]@{ blockerId = $r['BlockerId']; blockedId = $r['BlockedId']; createdBy = $r['CreatedBy']; createdAt = $r['CreatedAt'] } })   # TRK-45
  $s['timeLeave'] = @(foreach ($r in (Invoke-Sql 'SELECT MemberId, LeaveDate FROM dbo.TimeLeave ORDER BY LeaveDate')) { [ordered]@{ memberId = $r['MemberId']; date = $r['LeaveDate'] } })
  $s['timeWeeks'] = @(foreach ($r in (Invoke-Sql 'SELECT * FROM dbo.TimeWeeks ORDER BY WeekStart')) {
    [ordered]@{ memberId = $r['MemberId']; weekStart = $r['WeekStart']; status = $r['Status']; submittedAt = $r['SubmittedAt']; approvedBy = $r['ApprovedBy']; approvedAt = $r['ApprovedAt'] } })
  return $s
}

# ---------- timesheets and hours report (TRK-37) ----------
# Weeks run Monday to Sunday. Hours are saved one cell (person + issue + day) at a time.
# A submitted week can be withdrawn by its owner; an approved week is locked until an admin reopens it.
function Get-WeekStart([string]$Text) {
  $d = [datetime]::Today
  if ($Text) {
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Text, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$parsed)) { return $null }
    $d = $parsed
  }
  $d.Date.AddDays(-(([int]$d.DayOfWeek + 6) % 7))
}
function Read-Date([string]$Text) {
  $parsed = [datetime]::MinValue
  if ([datetime]::TryParseExact([string]$Text, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$parsed)) { return $parsed.Date }
  return $null
}
# Adds up one field of a list of dictionaries (Measure-Object can't read dictionary keys).
function Get-Sum($List, [string]$Field) { $t = 0.0; foreach ($x in $List) { $t += [double]$x[$Field] }; [Math]::Round($t, 2) }
function Get-WeekState([string]$MemberId, [datetime]$Monday, [switch]$Lock) {
  $hint = if ($Lock) { ' WITH (UPDLOCK, HOLDLOCK)' } else { '' }
  $r = Invoke-Sql "SELECT * FROM dbo.TimeWeeks$hint WHERE MemberId = @M AND WeekStart = @W" @{ M = $MemberId; W = $Monday }
  if (-not $r.Count) { return $null }
  [ordered]@{ status = $r[0]['Status']; submittedAt = $r[0]['SubmittedAt']; approvedBy = $r[0]['ApprovedBy']; approvedAt = $r[0]['ApprovedAt'] }
}
function Get-Timesheet([string]$MemberId, [datetime]$Monday) {
  $p = @{ M = $MemberId; A = $Monday; B = $Monday.AddDays(6) }
  $entries = @(foreach ($r in (Invoke-Sql 'SELECT IssueId, WorkDate, Hours FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate BETWEEN @A AND @B' $p)) {
    [ordered]@{ issueId = $r['IssueId']; date = $r['WorkDate']; hours = [double]$r['Hours'] } })
  $leave = @(foreach ($r in (Invoke-Sql 'SELECT LeaveDate FROM dbo.TimeLeave WHERE MemberId = @M AND LeaveDate BETWEEN @A AND @B' $p)) { $r['LeaveDate'] })
  # Rows: everything with hours this week, plus open issues assigned to this person
  $issues = [System.Collections.Generic.List[object]]::new()
  foreach ($r in (Invoke-Sql @'
SELECT i.* FROM dbo.Issues i
WHERE i.Id IN (SELECT IssueId FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate BETWEEN @A AND @B)
   OR (i.AssigneeId = @M AND i.Status NOT IN ('done', 'canceled'))
ORDER BY CASE i.Priority WHEN 0 THEN 5 ELSE i.Priority END, i.Number
'@ $p)) { $issues.Add((ConvertTo-Item 'issues' $r)) }
  Add-LoggedHours $issues; Add-Blocks $issues
  # Notes this person wrote on the timesheet this week (TRK-47); each is also a comment on its issue
  $notes = @(foreach ($r in (Invoke-Sql "SELECT Id, IssueId, WorkDate, Body, CreatedAt FROM dbo.Comments WHERE Kind = 'comment' AND AuthorId = @M AND WorkDate BETWEEN @A AND @B ORDER BY CreatedAt" $p)) {
    [ordered]@{ id = $r['Id']; issueId = $r['IssueId']; date = $r['WorkDate']; body = $r['Body']; createdAt = $r['CreatedAt'] } })
  [ordered]@{
    weekStart = $Monday.ToString('yyyy-MM-dd'); memberId = $MemberId; notes = $notes
    days = @(0..6 | ForEach-Object { $d = $Monday.AddDays($_).ToString('yyyy-MM-dd'); [ordered]@{ date = $d; leave = ($leave -contains $d) } })
    entries = $entries; issues = $issues; week = (Get-WeekState $MemberId $Monday)
    total = [double](Get-Sum $entries 'hours')
  }
}
# Hours for a date range, grouped by project, person or issue. Everyone can see it (Viewers too).
function Get-HoursReport([datetime]$From, [datetime]$To, [string]$By) {
  $key = @{ project = 'i.ProjectId'; member = 't.MemberId'; issue = 't.IssueId' }[$By]
  if (-not $key) { $By = 'project'; $key = 'i.ProjectId' }
  $rows = @(foreach ($r in (Invoke-Sql @"
SELECT $key AS k, SUM(t.Hours) AS hours,
  SUM(CASE WHEN w.Status = 'approved' THEN t.Hours ELSE 0 END) AS approved,
  COUNT(DISTINCT t.MemberId) AS people, COUNT(DISTINCT t.IssueId) AS issues
FROM dbo.TimeEntries t
JOIN dbo.Issues i ON i.Id = t.IssueId
LEFT JOIN dbo.TimeWeeks w ON w.MemberId = t.MemberId AND w.WeekStart = DATEADD(day, -(DATEDIFF(day, '19000101', t.WorkDate) % 7), t.WorkDate)
WHERE t.WorkDate BETWEEN @A AND @B
GROUP BY $key
ORDER BY SUM(t.Hours) DESC
"@ @{ A = $From; B = $To })) {
    [ordered]@{ key = $r['k']; hours = [double]$r['hours']; approved = [double]$r['approved']; people = [int]$r['people']; issues = [int]$r['issues'] } })
  if ($By -eq 'issue' -and $rows.Count) {
    # The issue rows need titles and numbers; the app has projects and people already
    $p = @{}; $in = Add-InList $p 'i' @($rows | ForEach-Object { $_.key })
    $info = @{}; foreach ($r in (Invoke-Sql "SELECT Id, Number, Title, ProjectId FROM dbo.Issues WHERE Id IN ($in)" $p)) { $info[$r['Id']] = $r }
    foreach ($row in $rows) { $i = $info[$row.key]; if ($i) { $row['number'] = $i['Number']; $row['title'] = $i['Title']; $row['projectId'] = $i['ProjectId'] } }
  }
  $weeks = @(foreach ($r in (Invoke-Sql @'
SELECT DATEADD(day, -(DATEDIFF(day, '19000101', WorkDate) % 7), WorkDate) AS wk, SUM(Hours) AS hours
FROM dbo.TimeEntries WHERE WorkDate BETWEEN @A AND @B
GROUP BY DATEADD(day, -(DATEDIFF(day, '19000101', WorkDate) % 7), WorkDate) ORDER BY wk
'@ @{ A = $From; B = $To })) { [ordered]@{ weekStart = $r['wk']; hours = [double]$r['hours'] } })
  [ordered]@{
    from = $From.ToString('yyyy-MM-dd'); to = $To.ToString('yyyy-MM-dd'); by = $By; rows = $rows; weeks = $weeks
    total = [double](Get-Sum $rows 'hours')
    approved = [double](Get-Sum $rows 'approved')
  }
}
# Weekly recap (TRK-42): one person's week in Ticker. Weeks are Monday to Sunday in local time.
function ConvertTo-Ms([datetime]$Local) { [DateTimeOffset]::new($Local).ToUnixTimeMilliseconds() }
function Get-Recap([string]$MemberId, [datetime]$Monday) {
  $today = [datetime]::Today
  $a = ConvertTo-Ms $Monday; $b = ConvertTo-Ms $Monday.AddDays(7)
  $p = @{ M = $MemberId; A = $a; B = $b; D1 = $Monday; D7 = $Monday.AddDays(6) }
  # Closed = moved to Done this week, by them or while assigned to them, and still Done
  $closed = @(foreach ($r in (Invoke-Sql @'
SELECT i.Id, i.Number, i.Title, i.Priority, i.EstimateHours, MAX(c.CreatedAt) AS At,
       (SELECT ISNULL(SUM(t.Hours), 0) FROM dbo.TimeEntries t WHERE t.IssueId = i.Id) AS Hours
FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId
WHERE c.Kind = 'activity' AND c.Field = 'status' AND c.ToValue = 'done' AND c.CreatedAt >= @A AND c.CreatedAt < @B
  AND (c.AuthorId = @M OR i.AssigneeId = @M) AND i.Status = 'done'
GROUP BY i.Id, i.Number, i.Title, i.Priority, i.EstimateHours
'@ $p)) {
    [ordered]@{ id = $r['Id']; number = [int]$r['Number']; title = $r['Title']; priority = [int]$r['Priority']; estimate = $(if ($r['EstimateHours'] -is [DBNull] -or $null -eq $r['EstimateHours']) { $null } else { [double]$r['EstimateHours'] }); hours = [double]$r['Hours']; at = [long]$r['At'] }
  })
  $closed = @($closed | Sort-Object @{ e = { if ($_.priority -eq 0) { 5 } else { $_.priority } } }, @{ e = { $_.hours }; Descending = $true }, @{ e = { $_.at } })
  $win = $null
  if ($closed.Count) {
    $w = $closed[0]
    $why = switch ($w.priority) { 1 { 'the most urgent thing you closed' } 2 { 'a high-priority issue, done' } default { if ($w.hours) { "$($w.hours) h of work, finished" } else { 'closed this week' } } }
    $win = [ordered]@{ id = $w.id; number = $w.number; title = $w.title; priority = $w.priority; hours = $w.hours; why = $why }
  }
  $created = [int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Issues WHERE CreatorId = @M AND CreatedAt >= @A AND CreatedAt < @B' $p -Scalar)
  $comments = [int](Invoke-Sql "SELECT COUNT(*) FROM dbo.Comments WHERE Kind = 'comment' AND AuthorId = @M AND CreatedAt >= @A AND CreatedAt < @B" $p -Scalar)
  $byDay = [ordered]@{}; foreach ($k in 0..6) { $byDay[$Monday.AddDays($k).ToString('yyyy-MM-dd')] = 0.0 }
  foreach ($r in (Invoke-Sql 'SELECT WorkDate, SUM(Hours) AS h FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate BETWEEN @D1 AND @D7 GROUP BY WorkDate' $p)) { $byDay[$r['WorkDate']] = [double]$r['h'] }
  $top = @(foreach ($r in (Invoke-Sql @'
SELECT TOP 3 i.Id, i.Number, i.Title, SUM(t.Hours) AS h FROM dbo.TimeEntries t JOIN dbo.Issues i ON i.Id = t.IssueId
WHERE t.MemberId = @M AND t.WorkDate BETWEEN @D1 AND @D7 GROUP BY i.Id, i.Number, i.Title ORDER BY SUM(t.Hours) DESC, i.Number
'@ $p)) { [ordered]@{ id = $r['Id']; number = [int]$r['Number']; title = $r['Title']; hours = [double]$r['h'] } })
  $lastWeek = [double](Invoke-Sql 'SELECT ISNULL(SUM(Hours), 0) FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate BETWEEN @X AND @Y' @{ M = $MemberId; X = $Monday.AddDays(-7); Y = $Monday.AddDays(-1) } -Scalar)
  $leave = [int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.TimeLeave WHERE MemberId = @M AND LeaveDate BETWEEN @D1 AND @D7' $p -Scalar)

  # Streaks, counted back from this week. A week that isn't over yet only counts if it already qualifies.
  # On time = submitted by the end of the following Monday.
  $sub = @{}; foreach ($r in (Invoke-Sql 'SELECT WeekStart, SubmittedAt FROM dbo.TimeWeeks WHERE MemberId = @M AND WeekStart <= @D1' $p)) { $sub[$r['WeekStart']] = [long]$r['SubmittedAt'] }
  $closedWeeks = @{}
  foreach ($r in (Invoke-Sql @'
SELECT c.CreatedAt FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId
WHERE c.Kind = 'activity' AND c.Field = 'status' AND c.ToValue = 'done' AND c.CreatedAt >= @Z AND c.CreatedAt < @B AND (c.AuthorId = @M OR i.AssigneeId = @M)
'@ @{ M = $MemberId; B = $b; Z = (ConvertTo-Ms $Monday.AddDays(-7 * 104)) })) {
    $d = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$r['CreatedAt']).LocalDateTime
    $closedWeeks[(Get-WeekStart $d.ToString('yyyy-MM-dd')).ToString('yyyy-MM-dd')] = $true
  }
  $streak = { param($test)
    $n = 0
    for ($k = 0; $k -lt 104; $k++) {
      $wk = $Monday.AddDays(-7 * $k)
      $ok = & $test $wk
      if ($ok) { $n++ } elseif ($k -eq 0 -and $wk.AddDays(7) -gt $today) { continue } else { break }
    }
    $n
  }
  $onTime = & $streak { param($wk) $s = $sub[$wk.ToString('yyyy-MM-dd')]; $null -ne $s -and $s -lt (ConvertTo-Ms $wk.AddDays(8)) }
  $closing = & $streak { param($wk) $closedWeeks.ContainsKey($wk.ToString('yyyy-MM-dd')) }

  [ordered]@{
    week = $Monday.ToString('yyyy-MM-dd'); memberId = $MemberId
    ready = ($today -ge $Monday.AddDays(4))   # from Friday
    closed = $closed; created = $created; comments = $comments
    hours = [double](($byDay.Values | Measure-Object -Sum).Sum); lastWeekHours = $lastWeek
    days = @(foreach ($k in $byDay.Keys) { [ordered]@{ date = $k; hours = $byDay[$k] } }); topIssues = $top; leaveDays = $leave
    win = $win; streaks = [ordered]@{ onTime = $onTime; closing = $closing }
  }
}
# Ticker tape (TRK-41): the latest things that happened, newest first, from the last 30 days:
# issues created, status changes (closed, canceled, moved) and hours logged (one item per person, issue and day).
function Get-Tape([int]$Limit = 25) {
  $since = (Get-Now) - 30L * 86400000
  $items = foreach ($r in (Invoke-Sql @'
SELECT TOP (@N) * FROM (
  SELECT c.CreatedAt AS At, c.AuthorId AS MemberId,
         CASE c.ToValue WHEN 'done' THEN 'closed' WHEN 'canceled' THEN 'canceled' ELSE 'moved' END AS Kind,
         c.ToValue AS ToStatus, CAST(NULL AS decimal(6, 2)) AS Hours, i.Number, i.Title
  FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId
  WHERE c.Kind = 'activity' AND c.Field = 'status' AND c.CreatedAt >= @S
  UNION ALL
  SELECT i.CreatedAt, i.CreatorId, 'created', NULL, NULL, i.Number, i.Title FROM dbo.Issues i WHERE i.CreatedAt >= @S
  UNION ALL
  SELECT MAX(t.UpdatedAt), t.MemberId, 'hours', NULL, SUM(t.Hours), i.Number, i.Title
  FROM dbo.TimeEntries t JOIN dbo.Issues i ON i.Id = t.IssueId
  WHERE t.UpdatedAt >= @S
  GROUP BY t.MemberId, t.IssueId, t.WorkDate, i.Number, i.Title
) x ORDER BY At DESC, Number DESC
'@ @{ N = $Limit; S = $since })) {
    $o = [ordered]@{ at = [long]$r['At']; memberId = $r['MemberId']; kind = $r['Kind']; number = [int]$r['Number']; title = $r['Title'] }
    if ($r['Kind'] -eq 'moved') { $o.to = $r['ToStatus'] }
    if ($r['Kind'] -eq 'hours') { $o.hours = [double]$r['Hours'] }
    $o
  }
  [ordered]@{ items = @($items); at = (Get-Now) }
}
# Burnout radar (TRK-40, admins only): everyone's hours for the last few weeks, flagging long runs of
# long weeks and long stretches without leave. The current week counts only once it's already long.
function Get-BurnoutRadar {
  $today = [datetime]::Today
  $cur = Get-WeekStart ''
  $first = $cur.AddDays(-7 * ($RadarWeeks - 1))
  $weekKeys = @(0..($RadarWeeks - 1) | ForEach-Object { $first.AddDays(7 * $_).ToString('yyyy-MM-dd') })
  $hours = @{}
  foreach ($r in (Invoke-Sql @'
SELECT MemberId, DATEADD(day, -(DATEDIFF(day, '19000101', WorkDate) % 7), WorkDate) AS wk, SUM(Hours) AS hours
FROM dbo.TimeEntries WHERE WorkDate >= @A
GROUP BY MemberId, DATEADD(day, -(DATEDIFF(day, '19000101', WorkDate) % 7), WorkDate)
'@ @{ A = $first })) { $hours["$($r['MemberId'])|$($r['wk'])"] = [double]$r['hours'] }
  $lastLeave = @{}; foreach ($r in (Invoke-Sql 'SELECT MemberId, MAX(LeaveDate) AS d FROM dbo.TimeLeave WHERE LeaveDate <= @T GROUP BY MemberId' @{ T = $today })) { $lastLeave[$r['MemberId']] = $r['d'] }
  $firstDay = @{}; foreach ($r in (Invoke-Sql 'SELECT MemberId, MIN(WorkDate) AS d FROM dbo.TimeEntries GROUP BY MemberId')) { $firstDay[$r['MemberId']] = $r['d'] }
  $people = [System.Collections.Generic.List[object]]::new()
  foreach ($m in (Invoke-Sql "SELECT Id FROM dbo.Members WHERE Active = 1 AND ApprovalPending = 0 AND Role IN ('admin', 'member')")) {
    $id = $m['Id']
    $weeks = @(foreach ($k in $weekKeys) { [ordered]@{ weekStart = $k; hours = [double]($hours["$id|$k"] ?? 0) } })
    $streak = 0
    for ($i = $weeks.Count - 1; $i -ge 0; $i--) {
      if ($weeks[$i].hours -gt $LongWeekHours) { $streak++ }
      elseif ($i -eq $weeks.Count - 1) { continue }   # this week isn't over yet
      else { break }
    }
    # Days without leave, counted from the last leave day, or from their first timesheet day if they never took any
    $since = $lastLeave[$id] ?? $firstDay[$id]
    $sinceDays = if ($since) { [int]($today - [datetime]::ParseExact($since, 'yyyy-MM-dd', $null)).TotalDays } else { $null }
    $recent = ($weeks | Select-Object -Last 4 | Where-Object { $_.hours -gt 0 }).Count -gt 0
    $flags = [System.Collections.Generic.List[string]]::new()
    if ($streak -ge $LongWeekRun) { $flags.Add("$streak weeks in a row over $LongWeekHours h") }
    if ($recent -and $null -ne $sinceDays -and $sinceDays -ge $NoLeaveDays) {
      $flags.Add($(if ($lastLeave[$id]) { "No leave in $sinceDays days" } else { "No leave since starting timesheets $sinceDays days ago" }))
    }
    $worked = @($weeks | Where-Object { $_.hours -gt 0 })
    $people.Add([ordered]@{
      memberId = $id; weeks = $weeks; streak = $streak; lastLeave = $lastLeave[$id]; daysWithoutLeave = $sinceDays
      average = $(if ($worked.Count) { [Math]::Round((Get-Sum $worked 'hours') / $worked.Count, 1) } else { 0.0 })
      flags = @($flags)
    })
  }
  $sorted = @($people | Sort-Object @{ e = { $_.flags.Count }; Descending = $true }, @{ e = { $_.streak }; Descending = $true }, @{ e = { $_.average }; Descending = $true })
  [ordered]@{
    weeks = $weekKeys; people = $sorted; flagged = @($sorted | Where-Object { $_.flags.Count }).Count
    limits = [ordered]@{ weekHours = $LongWeekHours; weeksInARow = $LongWeekRun; daysWithoutLeave = $NoLeaveDays }
  }
}
# Suggested hours for the empty days of a week, from what the person did in Ticker (TRK-38).
# Each status change, comment or issue created counts as one touch on that issue that day. A past
# or current weekday with no hours, not marked as leave, gets a normal day split across the
# issues touched, by touches, in quarter hours. Nothing is saved: the person accepts or ignores it.
function Get-TimeSuggestions([string]$MemberId, [datetime]$Monday) {
  $sheet = Get-Timesheet $MemberId $Monday
  if ($sheet.week) { return [ordered]@{ weekStart = $sheet.weekStart; items = @(); issues = @() } }
  $start = [DateTimeOffset]::new($Monday).ToUnixTimeMilliseconds()
  $end = [DateTimeOffset]::new($Monday.AddDays(7)).ToUnixTimeMilliseconds()
  $p = @{ M = $MemberId; A = $start; B = $end }
  $touches = [System.Collections.Generic.List[object]]::new()
  foreach ($r in (Invoke-Sql 'SELECT IssueId, CreatedAt, Kind, Field FROM dbo.Comments WHERE AuthorId = @M AND CreatedAt >= @A AND CreatedAt < @B' $p)) {
    $touches.Add(@{ issue = $r['IssueId']; at = [int64]$r['CreatedAt']; what = $(if ($r['Kind'] -eq 'comment') { 'comment' } elseif ($r['Field'] -eq 'status') { 'status change' } else { 'change' }) })
  }
  foreach ($r in (Invoke-Sql 'SELECT Id, CreatedAt FROM dbo.Issues WHERE CreatorId = @M AND CreatedAt >= @A AND CreatedAt < @B' $p)) {
    $touches.Add(@{ issue = $r['Id']; at = [int64]$r['CreatedAt']; what = 'created' })
  }
  $logged = @{}; foreach ($e in $sheet.entries) { $logged[$e.date] = $true }
  $leave = @{}; foreach ($d in $sheet.days) { if ($d.leave) { $leave[$d.date] = $true } }
  $today = [datetime]::Today.ToString('yyyy-MM-dd')
  $items = [System.Collections.Generic.List[object]]::new()
  foreach ($day in ($touches | Group-Object { [DateTimeOffset]::FromUnixTimeMilliseconds($_.at).LocalDateTime.ToString('yyyy-MM-dd') })) {
    $date = $day.Name
    $dow = [int]([datetime]::ParseExact($date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)).DayOfWeek
    if ($dow -in 0, 6 -or $date -gt $today -or $logged[$date] -or $leave[$date]) { continue }
    # Split the day in quarter hours by touches (largest remainder, so it always adds up)
    $byIssue = @($day.Group | Group-Object { $_.issue } | Sort-Object Count -Descending)
    $quarters = $WorkdayHours * 4; $all = ($byIssue | Measure-Object Count -Sum).Sum
    $shares = foreach ($g in $byIssue) { $exact = $quarters * $g.Count / $all; [pscustomobject]@{ g = $g; q = [Math]::Floor($exact); rest = $exact - [Math]::Floor($exact) } }
    $left = $quarters - ($shares | Measure-Object q -Sum).Sum
    foreach ($s in ($shares | Sort-Object rest -Descending | Select-Object -First ([int]$left))) { $s.q++ }
    foreach ($s in $shares) {
      if ($s.q -le 0) { continue }
      $why = ($s.g.Group | Group-Object { $_.what } | ForEach-Object { "$($_.Count) $($_.Name)$(if ($_.Count -gt 1 -and $_.Name -ne 'created') { 's' })" }) -join ', '
      $items.Add([ordered]@{ issueId = $s.g.Name; date = $date; hours = $s.q / 4; reason = $why })
    }
  }
  # Issues that aren't rows on the timesheet yet come along so the app can show them
  $have = @{}; foreach ($i in $sheet.issues) { $have[$i['id']] = $true }
  $extra = [System.Collections.Generic.List[object]]::new()
  foreach ($id in @($items | ForEach-Object { $_.issueId } | Select-Object -Unique)) {
    if (-not $have[$id]) { $i = Get-Item 'issues' $id; if ($i) { $extra.Add($i) } }
  }
  [ordered]@{ weekStart = $sheet.weekStart; items = @($items); issues = @($extra) }
}
# Admins: weeks waiting for approval.
function Get-PendingWeeks {
  @(foreach ($r in (Invoke-Sql @'
SELECT w.MemberId, w.WeekStart, w.SubmittedAt,
  (SELECT ISNULL(SUM(t.Hours), 0) FROM dbo.TimeEntries t WHERE t.MemberId = w.MemberId AND t.WorkDate BETWEEN w.WeekStart AND DATEADD(day, 6, w.WeekStart)) AS hours
FROM dbo.TimeWeeks w WHERE w.Status = 'submitted' ORDER BY w.WeekStart, w.SubmittedAt
'@)) { [ordered]@{ memberId = $r['MemberId']; weekStart = $r['WeekStart']; submittedAt = $r['SubmittedAt']; hours = [double]$r['hours'] } })
}
# GET /api/timesheet?week=&member=   GET /api/timesheet/pending   POST /api/timesheet/{hours|leave|submit|withdraw|approve|reopen}
function Invoke-Timesheet([string]$Method, [string]$Action, $qs, $b, $User) {
  $admin = $User.role -eq 'admin'
  if ($Method -eq 'GET') {
    if ($Action -eq 'pending') {
      if (-not $admin) { return New-Result 403 @{ error = 'Only admins approve timesheets.' } }
      return New-Result 200 @{ weeks = @(Get-PendingWeeks) }
    }
    if ($Action -eq 'suggest') {
      $monday = Get-WeekStart ([string]$qs['week'])
      if (-not $monday) { return New-Result 400 @{ error = 'Week must be a date like 2026-12-14.' } }
      return New-Result 200 (Get-TimeSuggestions $User.id $monday)
    }
    if ($Action) { return New-Result 404 @{ error = 'Not found' } }
    $monday = Get-WeekStart ([string]$qs['week'])
    if (-not $monday) { return New-Result 400 @{ error = 'Week must be a date like 2026-12-14.' } }
    $member = [string]$qs['member']; if (-not $member) { $member = $User.id }
    if ($member -ne $User.id -and -not $admin) { return New-Result 403 @{ error = 'You can only see your own timesheet.' } }
    if (-not (Get-Item 'members' $member)) { return New-Result 404 @{ error = 'Person not found' } }
    return New-Result 200 (Get-Timesheet $member $monday)
  }
  if ($Method -ne 'POST') { return New-Result 405 @{ error = 'Method not allowed' } }
  # Everyone keeps their own timesheet, viewers included (TRK-47); only approving is admin-only
  if ($User.role -notin 'admin', 'member', 'viewer') { return New-Result 403 @{ error = "You don't have permission to do that. Ask an admin." } }

  switch ($Action) {
    { $_ -in 'hours', 'leave' } {
      $date = Read-Date $b['date']
      if (-not $date) { return New-Result 400 @{ error = 'Date must look like 2026-12-14.' } }
      $monday = Get-WeekStart $date.ToString('yyyy-MM-dd')
      if ($Action -eq 'hours') {
        $issue = Get-Item 'issues' ([string]$b['issueId'])
        if (-not $issue) { return New-Result 400 @{ error = 'Issue not found.' } }
        $hours = 0.0
        if (-not [double]::TryParse([string]$b['hours'], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$hours) -or $hours -lt 0 -or $hours -gt 24) {
          return New-Result 400 @{ error = 'Hours must be a number from 0 to 24.' }
        }
        $hours = [Math]::Round($hours, 2)
      }
      $res = Use-Tx {
        $w = Get-WeekState $User.id $monday -Lock
        if ($w) {
          $msg = if ($w.status -eq 'approved') { 'This week is approved, so its hours are locked. Ask an admin to reopen it.' } else { 'This week is submitted. Withdraw it first to make changes.' }
          return New-Result 409 @{ error = $msg }
        }
        $p = @{ M = $User.id; D = $date; N = (Get-Now) }
        if ($Action -eq 'leave') {
          if ($b['leave']) { Invoke-Sql 'IF NOT EXISTS (SELECT 1 FROM dbo.TimeLeave WHERE MemberId = @M AND LeaveDate = @D) INSERT INTO dbo.TimeLeave (MemberId, LeaveDate) VALUES (@M, @D)' $p -NonQuery }
          else { Invoke-Sql 'DELETE FROM dbo.TimeLeave WHERE MemberId = @M AND LeaveDate = @D' $p -NonQuery }
          return $null
        }
        $p['I'] = $issue['id']; $p['H'] = [decimal]$hours
        $others = [double](Invoke-Sql 'SELECT ISNULL(SUM(Hours), 0) FROM dbo.TimeEntries WITH (UPDLOCK, HOLDLOCK) WHERE MemberId = @M AND WorkDate = @D AND IssueId <> @I' $p -Scalar)
        if ($others + $hours -gt 24) { return New-Result 400 @{ error = "That makes $($others + $hours) hours on $($date.ToString('ddd d MMM')). A day has 24 at most." } }
        if ($hours -eq 0) { Invoke-Sql 'DELETE FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate = @D AND IssueId = @I' $p -NonQuery }
        else {
          Invoke-Sql @'
UPDATE dbo.TimeEntries SET Hours = @H, UpdatedAt = @N WHERE MemberId = @M AND WorkDate = @D AND IssueId = @I
IF @@ROWCOUNT = 0 INSERT INTO dbo.TimeEntries (MemberId, IssueId, WorkDate, Hours, UpdatedAt) VALUES (@M, @I, @D, @H, @N)
'@ $p -NonQuery
        }
        return $null
      }
      if ($res) { return $res }
      return New-Result 200 (Get-Timesheet $User.id $monday)
    }
    'add' {
      # Focus mode (TRK-43): add time to a cell instead of replacing it. Returns the cell's new total.
      $date = Read-Date $b['date']
      if (-not $date) { return New-Result 400 @{ error = 'Date must look like 2026-12-14.' } }
      $monday = Get-WeekStart $date.ToString('yyyy-MM-dd')
      $issue = Get-Item 'issues' ([string]$b['issueId'])
      if (-not $issue) { return New-Result 400 @{ error = 'Issue not found.' } }
      $hours = 0.0
      if (-not [double]::TryParse([string]$b['hours'], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$hours) -or $hours -le 0 -or $hours -gt 24) {
        return New-Result 400 @{ error = 'Hours must be more than 0 and at most 24.' }
      }
      $hours = [Math]::Round($hours, 2)
      $res = Use-Tx {
        $w = Get-WeekState $User.id $monday -Lock
        if ($w) {
          $msg = if ($w.status -eq 'approved') { 'That week is approved, so its hours are locked. Ask an admin to reopen it.' } else { 'That week is submitted. Withdraw it first, then log the time.' }
          return New-Result 409 @{ error = $msg }
        }
        $p = @{ M = $User.id; D = $date; I = $issue['id']; H = [decimal]$hours; N = (Get-Now) }
        $day = [double](Invoke-Sql 'SELECT ISNULL(SUM(Hours), 0) FROM dbo.TimeEntries WITH (UPDLOCK, HOLDLOCK) WHERE MemberId = @M AND WorkDate = @D' $p -Scalar)
        if ($day + $hours -gt 24) { return New-Result 400 @{ error = "That makes $($day + $hours) hours on $($date.ToString('ddd d MMM')). A day has 24 at most." } }
        Invoke-Sql @'
UPDATE dbo.TimeEntries SET Hours = Hours + @H, UpdatedAt = @N WHERE MemberId = @M AND WorkDate = @D AND IssueId = @I
IF @@ROWCOUNT = 0 INSERT INTO dbo.TimeEntries (MemberId, IssueId, WorkDate, Hours, UpdatedAt) VALUES (@M, @I, @D, @H, @N)
'@ $p -NonQuery
        $cell = [double](Invoke-Sql 'SELECT Hours FROM dbo.TimeEntries WHERE MemberId = @M AND WorkDate = @D AND IssueId = @I' $p -Scalar)
        return New-Result 200 @{ added = $hours; hours = $cell; dayTotal = $day + $hours; date = $date.ToString('yyyy-MM-dd'); issueId = $issue['id'] }
      }
      return $res
    }
    'fill' {
      # Save accepted suggestions in one go (TRK-38). Cells that already have hours are left alone.
      $monday = Get-WeekStart ([string]$b['week'])
      if (-not $monday) { return New-Result 400 @{ error = 'Week must be a date like 2026-12-14.' } }
      $items = @($b['items']); if (-not $items.Count -or $items.Count -gt 200) { return New-Result 400 @{ error = 'Nothing to save.' } }
      # A plain loop, not @(...): 'return' inside @(...) would only leave the brackets, not the request
      $clean = [System.Collections.Generic.List[hashtable]]::new()
      foreach ($it in $items) {
        $date = Read-Date $it['date']; $h = 0.0
        if (-not $date -or $date -lt $monday -or $date -gt $monday.AddDays(6)) { return New-Result 400 @{ error = 'Every suggestion must be in this week.' } }
        if (-not [double]::TryParse([string]$it['hours'], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$h) -or $h -le 0 -or $h -gt 24) { return New-Result 400 @{ error = 'Hours must be more than 0 and at most 24.' } }
        if (-not (Get-Item 'issues' ([string]$it['issueId']))) { return New-Result 400 @{ error = 'Issue not found.' } }
        $clean.Add(@{ I = [string]$it['issueId']; D = $date; H = [decimal][Math]::Round($h, 2) })
      }
      $saved = @{ n = 0 }   # the transaction block runs in its own scope
      $res = Use-Tx {
        if (Get-WeekState $User.id $monday -Lock) { return New-Result 409 @{ error = 'This week is submitted or approved. Withdraw it (or ask an admin to reopen it) first.' } }
        foreach ($c in $clean) {
          $p = @{ M = $User.id; I = $c.I; D = $c.D; H = $c.H; N = (Get-Now) }
          if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.TimeEntries WITH (UPDLOCK, HOLDLOCK) WHERE MemberId = @M AND WorkDate = @D AND IssueId = @I' $p -Scalar)) { continue }
          $day = [double](Invoke-Sql 'SELECT ISNULL(SUM(Hours), 0) FROM dbo.TimeEntries WITH (UPDLOCK, HOLDLOCK) WHERE MemberId = @M AND WorkDate = @D' $p -Scalar)
          if ($day + [double]$c.H -gt 24) { return New-Result 400 @{ error = "That would make more than 24 hours on $($c.D.ToString('ddd d MMM'))." } }
          Invoke-Sql 'INSERT INTO dbo.TimeEntries (MemberId, IssueId, WorkDate, Hours, UpdatedAt) VALUES (@M, @I, @D, @H, @N)' $p -NonQuery
          $saved.n++
        }
        return $null
      }
      if ($res) { return $res }
      $sheet = Get-Timesheet $User.id $monday; $sheet['saved'] = $saved.n
      return New-Result 200 $sheet
    }
    { $_ -in 'submit', 'withdraw' } {
      $monday = Get-WeekStart ([string]$b['week'])
      if (-not $monday) { return New-Result 400 @{ error = 'Week must be a date like 2026-12-14.' } }
      $res = Use-Tx {
        $w = Get-WeekState $User.id $monday -Lock
        if ($Action -eq 'submit') {
          if ($w) { return New-Result 409 @{ error = "This week is already $($w.status)." } }
          Invoke-Sql "INSERT INTO dbo.TimeWeeks (MemberId, WeekStart, Status, SubmittedAt) VALUES (@M, @W, 'submitted', @N)" @{ M = $User.id; W = $monday; N = (Get-Now) } -NonQuery
        }
        else {
          if (-not $w -or $w.status -ne 'submitted') { return New-Result 409 @{ error = $(if ($w) { 'This week is approved. Ask an admin to reopen it.' } else { "This week isn't submitted." }) } }
          Invoke-Sql 'DELETE FROM dbo.TimeWeeks WHERE MemberId = @M AND WeekStart = @W' @{ M = $User.id; W = $monday } -NonQuery
        }
        return $null
      }
      if ($res) { return $res }
      return New-Result 200 (Get-Timesheet $User.id $monday)
    }
    { $_ -in 'approve', 'reopen' } {
      if (-not $admin) { return New-Result 403 @{ error = 'Only admins can approve or reopen timesheets.' } }
      $monday = Get-WeekStart ([string]$b['week'])
      if (-not $monday) { return New-Result 400 @{ error = 'Week must be a date like 2026-12-14.' } }
      $member = [string]$b['memberId']
      if (-not (Get-Item 'members' $member)) { return New-Result 404 @{ error = 'Person not found' } }
      $res = Use-Tx {
        $w = Get-WeekState $member $monday -Lock
        if (-not $w) { return New-Result 409 @{ error = "That week hasn't been submitted." } }
        if ($Action -eq 'approve') {
          if ($w.status -eq 'approved') { return New-Result 409 @{ error = 'That week is already approved.' } }
          Invoke-Sql "UPDATE dbo.TimeWeeks SET Status = 'approved', ApprovedBy = @A, ApprovedAt = @N WHERE MemberId = @M AND WeekStart = @W" @{ M = $member; W = $monday; A = $User.id; N = (Get-Now) } -NonQuery
        }
        else { Invoke-Sql 'DELETE FROM dbo.TimeWeeks WHERE MemberId = @M AND WeekStart = @W' @{ M = $member; W = $monday } -NonQuery }
        return $null
      }
      if ($res) { return $res }
      return New-Result 200 (Get-Timesheet $member $monday)
    }
  }
  return New-Result 404 @{ error = 'Not found' }
}

# ---------- paged reads (TRK-22) ----------
# The app no longer downloads every issue. /api/state is a small workspace summary,
# lists come from Find-Issues a page at a time, and pages ask only for what they show.
$StatusOrder = @('backlog', 'todo', 'in_progress', 'in_review', 'done', 'canceled')
$PageSize = 50; $MaxPageSize = 200
$IssueFrom = 'dbo.Issues i LEFT JOIN dbo.Members am ON am.Id = i.AssigneeId LEFT JOIN dbo.Projects pr ON pr.Id = i.ProjectId'
# How each list grouping orders issues (same order as the app shows the groups), and its group key
$GroupOrderSql = @{
  status   = "CASE i.Status WHEN 'backlog' THEN 0 WHEN 'todo' THEN 1 WHEN 'in_progress' THEN 2 WHEN 'in_review' THEN 3 WHEN 'done' THEN 4 ELSE 5 END"
  priority = 'CASE i.Priority WHEN 0 THEN 5 ELSE i.Priority END'
  assignee = 'CASE WHEN am.Id IS NULL THEN 1 ELSE 0 END, am.CreatedAt, am.Id'
  project  = 'CASE WHEN pr.Id IS NULL THEN 1 ELSE 0 END, pr.CreatedAt, pr.Id'
}
$GroupKeySql = @{
  status   = 'i.Status'
  priority = "'p' + CAST(i.Priority AS nvarchar(10))"
  assignee = "ISNULL(i.AssigneeId, 'none')"
  project  = "ISNULL(i.ProjectId, 'none')"
}

# Adds @prefix0, @prefix1 ... parameters and returns "@prefix0, @prefix1" for an IN (...) list.
function Add-InList([hashtable]$p, [string]$prefix, $vals) {
  $names = [System.Collections.Generic.List[string]]::new(); $n = 0
  foreach ($v in @($vals)) { $k = "$prefix$n"; $n++; $p[$k] = $v; $names.Add("@$k") }
  $names -join ', '
}

# Filters for a reference column where 'none' means "not set".
function Add-RefFilter($where, [hashtable]$p, [string]$col, [string]$prefix, $vals) {
  if (-not @($vals).Count) { return }
  $ids = @($vals | Where-Object { $_ -ne 'none' })
  $or = @()
  if ($ids.Count) { $or += "i.$col IN ($(Add-InList $p $prefix $ids))" }
  if (@($vals) -contains 'none') { $or += "i.$col IS NULL" }
  $where.Add('(' + ($or -join ' OR ') + ')')
}

# Turns the issue filters into a WHERE clause; parameters go into $p.
function Get-IssueWhere($f, [hashtable]$p) {
  $w = [System.Collections.Generic.List[string]]::new()
  if ($f.status.Count) { $w.Add("i.Status IN ($(Add-InList $p 'st' $f.status))") }
  if ($f.priority.Count) { $w.Add("i.Priority IN ($(Add-InList $p 'pr' $f.priority))") }
  Add-RefFilter $w $p 'AssigneeId' 'as' $f.assignee
  Add-RefFilter $w $p 'ProjectId' 'pj' $f.project
  if ($f.label.Count) { $w.Add("EXISTS (SELECT 1 FROM dbo.IssueLabels il WHERE il.IssueId = i.Id AND il.LabelId IN ($(Add-InList $p 'lb' $f.label)))") }
  if ($f.open) { $w.Add("i.Status NOT IN ('done', 'canceled')") }
  if ($f.q) {
    # Escape LIKE wildcards so a search for "50%" means the text "50%"
    $p['q'] = '%' + ($f.q -replace '([\[%_])', '[$1]') + '%'
    $p['tk'] = [string](Get-Meta)['teamKey']
    $w.Add("(i.Title LIKE @q OR i.Description LIKE @q OR CONCAT(@tk, '-', i.Number) LIKE @q)")
  }
  if ($w.Count) { ' WHERE ' + ($w -join ' AND ') } else { '' }
}

# Reads ?status=todo,done&priority=1&assignee=m1,none&label=..&project=..&q=..&open=1 from the URL.
function Read-IssueFilters($qs) {
  $list = { param($name) @(([string]$qs[$name]).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
  @{
    status   = @(& $list 'status' | Where-Object { $_ -in $StatusOrder })
    priority = @(& $list 'priority' | Where-Object { $_ -match '^[0-4]$' } | ForEach-Object { [int]$_ })
    assignee = @(& $list 'assignee')
    label    = @(& $list 'label')
    project  = @(& $list 'project')
    q        = ([string]$qs['q']).Trim()
    open     = $qs['open'] -eq '1'
  }
}

function Add-LabelIds($items) {
  if (-not $items.Count) { return }
  $p = @{}; $by = @{}
  foreach ($it in $items) { $by[$it['id']] = $it }
  $in = Add-InList $p 'i' @($by.Keys)
  foreach ($l in (Invoke-Sql "SELECT IssueId, LabelId FROM dbo.IssueLabels WHERE IssueId IN ($in)" $p)) {
    $x = $by[$l['IssueId']]; $x['labelIds'] = @($x['labelIds']) + $l['LabelId']
  }
}

# Hours logged on each issue by everyone, from timesheets (TRK-39), in one query.
function Add-LoggedHours($items) {
  if (-not $items.Count) { return }
  $p = @{}; $by = @{}
  foreach ($it in $items) { $by[$it['id']] = $it }
  $in = Add-InList $p 'i' @($by.Keys)
  foreach ($r in (Invoke-Sql "SELECT IssueId, SUM(Hours) AS h FROM dbo.TimeEntries WHERE IssueId IN ($in) GROUP BY IssueId" $p)) {
    $by[$r['IssueId']]['logged'] = [double]$r['h']
  }
}
# Dependencies (TRK-45): what blocks each issue and what it blocks, as small {id, number, title, status}
# objects so the app can show them without loading the other issue. "blocked" = any blocker still open.
$ClosedStatuses = @('done', 'canceled')
function Add-Blocks($items) {
  if (-not $items.Count) { return }
  $p = @{}; $by = @{}
  foreach ($it in $items) { $by[$it['id']] = $it }
  $in = Add-InList $p 'i' @($by.Keys)
  $mini = { param($r) [ordered]@{ id = $r['Id']; number = [int]$r['Number']; title = $r['Title']; status = $r['Status'] } }
  foreach ($r in (Invoke-Sql "SELECT b.BlockedId AS Mine, x.Id, x.Number, x.Title, x.Status FROM dbo.IssueBlocks b JOIN dbo.Issues x ON x.Id = b.BlockerId WHERE b.BlockedId IN ($in) ORDER BY x.Number" $p)) {
    $it = $by[$r['Mine']]; $it['blockedBy'] = @($it['blockedBy']) + (& $mini $r)
    if ($r['Status'] -notin $ClosedStatuses) { $it['blocked'] = $true }
  }
  foreach ($r in (Invoke-Sql "SELECT b.BlockerId AS Mine, x.Id, x.Number, x.Title, x.Status FROM dbo.IssueBlocks b JOIN dbo.Issues x ON x.Id = b.BlockedId WHERE b.BlockerId IN ($in) ORDER BY x.Number" $p)) {
    $it = $by[$r['Mine']]; $it['blocks'] = @($it['blocks']) + (& $mini $r)
  }
}
# Would "Blocker blocks Blocked" close a loop? True if Blocker is already (indirectly) waiting on Blocked.
function Test-BlockLoop([string]$Blocker, [string]$Blocked) {
  $seen = @{}; $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue($Blocker)
  while ($todo.Count) {
    $x = $todo.Dequeue()
    if ($x -eq $Blocked) { return $true }
    if ($seen.ContainsKey($x)) { continue }
    $seen[$x] = $true
    foreach ($r in (Invoke-Sql 'SELECT BlockerId FROM dbo.IssueBlocks WHERE BlockedId = @X' @{ X = $x })) { $todo.Enqueue($r['BlockerId']) }
  }
  return $false
}
# POST /api/dependencies { blockerId, blockedId }   DELETE /api/dependencies?blocker=&blocked=
function Invoke-Dependency([string]$Method, $qs, $b, $User) {
  if ($User.role -notin 'admin', 'member') { return New-Result 403 @{ error = 'Viewers can look but not make changes. Ask an admin for Member access.' } }
  $blockerRef = if ($Method -eq 'POST') { [string]$b['blockerId'] } else { [string]$qs['blocker'] }
  $blockedRef = if ($Method -eq 'POST') { [string]$b['blockedId'] } else { [string]$qs['blocked'] }
  $er = Resolve-IssueRef $blockerRef; $ed = Resolve-IssueRef $blockedRef
  if (-not $er -or -not $ed) { return New-Result 400 @{ error = 'Issue not found.' } }
  $key = { param($i) "$((Get-Meta)['teamKey'])-$($i['number'])" }
  $now = Get-Now
  if ($Method -eq 'POST') {
    if ($er['id'] -eq $ed['id']) { return New-Result 400 @{ error = "An issue can't block itself." } }
    $st = @{ exists = $false; loop = $false }   # the transaction block runs in its own scope
    Use-Tx {
      Invoke-Sql 'SELECT 1 FROM dbo.IssueBlocks WITH (UPDLOCK, HOLDLOCK) WHERE BlockerId = @A AND BlockedId = @B' @{ A = $er['id']; B = $ed['id'] } -NonQuery
      if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.IssueBlocks WHERE BlockerId = @A AND BlockedId = @B' @{ A = $er['id']; B = $ed['id'] } -Scalar)) { $st.exists = $true; return }
      if (Test-BlockLoop $er['id'] $ed['id']) { $st.loop = $true; return }
      Invoke-Sql 'INSERT INTO dbo.IssueBlocks (BlockerId, BlockedId, CreatedBy, CreatedAt) VALUES (@A, @B, @U, @N)' @{ A = $er['id']; B = $ed['id']; U = $User.id; N = $now } -NonQuery
      Add-Item 'comments' @{ id = (New-Id 'c'); kind = 'activity'; issueId = $ed['id']; field = 'blockedBy'; from = $null; to = [string]$er['number']; authorId = $User.id; createdAt = $now; updatedAt = $now }
      Invoke-Sql 'UPDATE dbo.Issues SET UpdatedAt = @N WHERE Id IN (@A, @B)' @{ A = $er['id']; B = $ed['id']; N = $now } -NonQuery
    } | Out-Null
    if ($st.loop) { return New-Result 400 @{ error = "$(& $key $ed) already waits on $(& $key $er) (directly or through other issues), so this would make a loop." } }
    return New-Result $(if ($st.exists) { 200 } else { 201 }) @{ blocker = (Get-Item 'issues' $er['id']); blocked = (Get-Item 'issues' $ed['id']) }
  }
  $gone = Use-Tx {
    $n = [int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.IssueBlocks WITH (UPDLOCK, HOLDLOCK) WHERE BlockerId = @A AND BlockedId = @B' @{ A = $er['id']; B = $ed['id'] } -Scalar)
    if (-not $n) { return $false }
    Invoke-Sql 'DELETE FROM dbo.IssueBlocks WHERE BlockerId = @A AND BlockedId = @B' @{ A = $er['id']; B = $ed['id'] } -NonQuery
    Add-Item 'comments' @{ id = (New-Id 'c'); kind = 'activity'; issueId = $ed['id']; field = 'blockedBy'; from = [string]$er['number']; to = $null; authorId = $User.id; createdAt = $now; updatedAt = $now }
    Invoke-Sql 'UPDATE dbo.Issues SET UpdatedAt = @N WHERE Id IN (@A, @B)' @{ A = $er['id']; B = $ed['id']; N = $now } -NonQuery
    return $true
  }
  if (-not $gone) { return New-Result 404 @{ error = 'Those issues are not linked.' } }
  return New-Result 200 @{ blocker = (Get-Item 'issues' $er['id']); blocked = (Get-Item 'issues' $ed['id']) }
}
# Estimate in hours: empty means none; otherwise more than 0 and at most 9999. Returns an error or $null.
function Test-Estimate($fields) {
  if (-not $fields.Contains('estimate')) { return $null }
  $v = $fields['estimate']
  if ($null -eq $v -or "$v".Trim() -eq '') { $fields['estimate'] = $null; return $null }
  $h = 0.0
  if (-not [double]::TryParse("$v", [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$h) -or $h -le 0 -or $h -gt 9999) {
    return 'Estimate must be a number of hours, more than 0.'
  }
  $fields['estimate'] = [Math]::Round($h, 2)
  return $null
}
# Done issues with an estimate, estimate vs actual, grouped by label or project (TRK-39).
function Get-EstimateReport([string]$By) {
  if ($By -notin 'label', 'project') { $By = 'project' }
  $done = @'
SELECT i.Id, i.Number, i.Title, i.ProjectId, i.EstimateHours AS est, ISNULL(t.h, 0) AS actual
FROM dbo.Issues i LEFT JOIN (SELECT IssueId, SUM(Hours) AS h FROM dbo.TimeEntries GROUP BY IssueId) t ON t.IssueId = i.Id
WHERE i.Status = 'done' AND i.EstimateHours IS NOT NULL
'@
  $issues = @(foreach ($r in (Invoke-Sql $done)) { [ordered]@{ id = $r['Id']; number = $r['Number']; title = $r['Title']; projectId = $r['ProjectId']; estimate = [double]$r['est']; actual = [double]$r['actual'] } })
  $groups = [ordered]@{}
  if ($By -eq 'project') { foreach ($i in $issues) { $k = [string]$i.projectId; if (-not $groups.Contains($k)) { $groups[$k] = [System.Collections.Generic.List[object]]::new() }; $groups[$k].Add($i) } }
  else {
    $labels = @{}; foreach ($r in (Invoke-Sql "SELECT il.IssueId, il.LabelId FROM dbo.IssueLabels il JOIN dbo.Issues i ON i.Id = il.IssueId WHERE i.Status = 'done' AND i.EstimateHours IS NOT NULL")) { if (-not $labels.ContainsKey($r['IssueId'])) { $labels[$r['IssueId']] = [System.Collections.Generic.List[object]]::new() }; $labels[$r['IssueId']].Add($r['LabelId']) }
    foreach ($i in $issues) { foreach ($k in @($(if ($labels[$i.id]) { $labels[$i.id] } else { '' }))) { $k = [string]$k; if (-not $groups.Contains($k)) { $groups[$k] = [System.Collections.Generic.List[object]]::new() }; $groups[$k].Add($i) } }
  }
  $rows = @(@(foreach ($k in $groups.Keys) {
    $e = Get-Sum $groups[$k] 'estimate'; $a = Get-Sum $groups[$k] 'actual'
    [ordered]@{ key = $(if ($k) { $k } else { $null }); issues = $groups[$k].Count; estimate = $e; actual = $a; ratio = $(if ($e) { [Math]::Round($a / $e, 2) } else { $null }) }
  }) | Sort-Object { -$_.actual })
  [ordered]@{
    by = $By; rows = $rows; issues = $issues.Count
    estimate = (Get-Sum $issues 'estimate'); actual = (Get-Sum $issues 'actual')
    overruns = @($issues | Where-Object { $_.actual -gt $_.estimate } | Sort-Object { $_.estimate - $_.actual } | Select-Object -First 5)
  }
}

# One page of issues: @{ items; total; offset; limit; counts (per group, for the whole result) }.
function Find-Issues($f, [string]$GroupBy = 'none', [string]$Sort = 'priority', [int]$Offset = 0, [int]$Limit = $PageSize) {
  if (-not $GroupOrderSql.ContainsKey($GroupBy)) { $GroupBy = 'none' }
  $Limit = [Math]::Max(1, [Math]::Min($MaxPageSize, $Limit)); $Offset = [Math]::Max(0, $Offset)
  $p = @{}; $where = Get-IssueWhere $f $p
  $order = if ($Sort -eq 'updated') { 'i.UpdatedAt DESC, i.Number DESC' }
           else { 'CASE i.Priority WHEN 0 THEN 5 ELSE i.Priority END, i.UpdatedAt DESC, i.Number DESC' }
  if ($GroupBy -ne 'none') { $order = "$($GroupOrderSql[$GroupBy]), $order" }
  $p['off'] = $Offset; $p['lim'] = $Limit
  $items = [System.Collections.Generic.List[object]]::new()
  foreach ($r in (Invoke-Sql "SELECT i.* FROM $IssueFrom$where ORDER BY $order OFFSET @off ROWS FETCH NEXT @lim ROWS ONLY" $p)) { $items.Add((ConvertTo-Item 'issues' $r)) }
  Add-LabelIds $items
  Add-LoggedHours $items; Add-Blocks $items
  $res = [ordered]@{ items = $items; total = 0; offset = $Offset; limit = $Limit; counts = [ordered]@{} }
  if ($GroupBy -eq 'none') { $res.total = [int](Invoke-Sql "SELECT COUNT(*) FROM $IssueFrom$where" $p -Scalar) }
  else {
    foreach ($r in (Invoke-Sql "SELECT $($GroupKeySql[$GroupBy]) AS k, COUNT(*) AS n FROM $IssueFrom$where GROUP BY $($GroupKeySql[$GroupBy])" $p)) {
      $res.counts[[string]$r['k']] = [int]$r['n']; $res.total += [int]$r['n']
    }
  }
  return $res
}

# Finds an issue by id or by its key (e.g. TRK-21).
function Resolve-IssueRef([string]$Ref) {
  if ($Ref -match '^([A-Za-z0-9]+)-(\d+)$' -and $Matches[1] -eq [string](Get-Meta)['teamKey']) {
    $id = Invoke-Sql 'SELECT Id FROM dbo.Issues WHERE Number = @N' @{ N = [int]$Matches[2] } -Scalar
    if ($id) { return Get-Item 'issues' $id }
    return $null
  }
  Get-Item 'issues' $Ref
}

# An issue with its comments and change history, for the issue page.
function Get-IssueDetail([string]$Ref) {
  $i = Resolve-IssueRef $Ref
  if (-not $i) { return $null }
  $feed = foreach ($r in (Invoke-Sql 'SELECT * FROM dbo.Comments WHERE IssueId = @Id ORDER BY CreatedAt, Id' @{ Id = $i['id'] })) { ConvertTo-Item 'comments' $r }
  [ordered]@{ issue = $i; comments = @($feed) }
}

# Finish forecast per active project (TRK-44), from the team's real pace:
#  - issues closed in the project over the last 4 and 8 weeks (rolling, ending today) give a range:
#    earliest at the faster of the two paces, latest at the slower, likely at their average;
#  - with too few closures, hours logged per week against the estimates left can stand in;
#  - against the target date: on_track (even the latest date makes it), at_risk (likely does, latest
#    doesn't), behind (likely misses it, or the target has passed with work left).
$ForecastMinClosed = 2
function Get-Forecast {
  $today = [datetime]::Today
  $now = Get-Now; $d28 = $now - 28L * 86400000; $d56 = $now - 56L * 86400000
  $out = [ordered]@{}
  $closed = @{}
  foreach ($r in (Invoke-Sql @'
SELECT i.ProjectId AS k, COUNT(DISTINCT CASE WHEN c.CreatedAt >= @D28 THEN i.Id END) AS c4, COUNT(DISTINCT i.Id) AS c8
FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId
WHERE c.Kind = 'activity' AND c.Field = 'status' AND c.ToValue = 'done' AND c.CreatedAt >= @D56 AND i.Status = 'done' AND i.ProjectId IS NOT NULL
GROUP BY i.ProjectId
'@ @{ D28 = $d28; D56 = $d56 })) { $closed[$r['k']] = @{ c4 = [int]$r['c4']; c8 = [int]$r['c8'] } }
  $hrs = @{}
  foreach ($r in (Invoke-Sql 'SELECT i.ProjectId AS k, SUM(t.Hours) AS h FROM dbo.TimeEntries t JOIN dbo.Issues i ON i.Id = t.IssueId WHERE t.WorkDate > @F AND t.WorkDate <= @T AND i.ProjectId IS NOT NULL GROUP BY i.ProjectId' @{ F = $today.AddDays(-28); T = $today })) { $hrs[$r['k']] = [double]$r['h'] }
  $open = @{}
  foreach ($r in (Invoke-Sql @'
SELECT i.ProjectId AS k, COUNT(*) AS n, SUM(CASE WHEN i.EstimateHours IS NOT NULL THEN 1 ELSE 0 END) AS withEst,
       SUM(CASE WHEN i.EstimateHours IS NULL THEN 0 WHEN i.EstimateHours > ISNULL(t.h, 0) THEN i.EstimateHours - ISNULL(t.h, 0) ELSE 0 END) AS leftH
FROM dbo.Issues i LEFT JOIN (SELECT IssueId, SUM(Hours) AS h FROM dbo.TimeEntries GROUP BY IssueId) t ON t.IssueId = i.Id
WHERE i.Status NOT IN ('done', 'canceled') AND i.ProjectId IS NOT NULL GROUP BY i.ProjectId
'@)) { $open[$r['k']] = @{ n = [int]$r['n']; withEst = [int]$r['withEst']; leftH = [double]$r['leftH'] } }
  $day = { param([double]$weeks) $today.AddDays([Math]::Ceiling($weeks * 7)).ToString('yyyy-MM-dd') }
  foreach ($p in (Invoke-Sql "SELECT Id, TargetDate FROM dbo.Projects WHERE Status IN ('planned', 'in_progress', 'paused')")) {
    $id = $p['Id']; $target = $p['TargetDate']
    $o = $open[$id] ?? @{ n = 0; withEst = 0; leftH = 0.0 }
    $c = $closed[$id] ?? @{ c4 = 0; c8 = 0 }
    $f = [ordered]@{
      remaining = $o.n; closed4 = $c.c4; closed8 = $c.c8; perWeek = [Math]::Round($c.c8 / 8, 2)
      hoursPerWeek = [Math]::Round(($hrs[$id] ?? 0) / 4, 1); hoursLeft = [Math]::Round($o.leftH, 1); estimated = $o.withEst
      basis = $null; earliest = $null; likely = $null; latest = $null; target = $target; status = 'no_history'
    }
    if ($o.n -eq 0) { $f.status = 'done'; $out[$id] = $f; continue }
    if ($c.c8 -ge $ForecastMinClosed) {
      $p4 = [double]$c.c4 / 4; $p8 = [double]$c.c8 / 8   # doubles: [Math]::Max(0, 0.5) on ints would round to 0
      $fast = [Math]::Max($p4, $p8); $slow = [Math]::Min($p4, $p8); if ($slow -lt $p8 / 2) { $slow = $p8 / 2 }
      $f.basis = 'issues'
      $f.earliest = & $day ($o.n / $fast); $f.likely = & $day ($o.n / (($p4 + $p8) / 2)); $f.latest = & $day ($o.n / $slow)
    }
    elseif ($o.withEst * 2 -ge $o.n -and $f.hoursPerWeek -gt 0 -and $o.leftH -gt 0) {
      # Not enough closed issues yet: estimated hours left at the hours-per-week the team is putting in
      $w = $o.leftH / $f.hoursPerWeek
      $f.basis = 'hours'
      $f.earliest = & $day ($w * 0.8); $f.likely = & $day $w; $f.latest = & $day ($w * 1.3)
    }
    if ($f.basis) {
      $t = [string]$target
      $f.status = if (-not $t) { 'no_target' }
                  elseif ($t -lt $today.ToString('yyyy-MM-dd')) { 'behind' }
                  elseif ($f.latest -le $t) { 'on_track' }
                  elseif ($f.likely -le $t) { 'at_risk' }
                  else { 'behind' }
    }
    elseif ($target -and [string]$target -lt $today.ToString('yyyy-MM-dd')) { $f.status = 'behind' }   # target passed, work left
    $out[$id] = $f
  }
  return $out
}
# Small workspace summary the app loads at start and after every change.
function Get-Workspace {
  $s = [ordered]@{ meta = (Get-Meta) }
  foreach ($col in 'members', 'labels', 'projects') { $s[$col] = Get-Items $col }
  $st = [ordered]@{ projects = [ordered]@{}; memberOpen = [ordered]@{}; labelUse = [ordered]@{} }
  foreach ($r in (Invoke-Sql "SELECT ProjectId AS k, SUM(CASE WHEN Status <> 'canceled' THEN 1 ELSE 0 END) AS total, SUM(CASE WHEN Status = 'done' THEN 1 ELSE 0 END) AS done, SUM(CASE WHEN Status <> 'canceled' THEN EstimateHours END) AS est FROM dbo.Issues WHERE ProjectId IS NOT NULL GROUP BY ProjectId")) {
    $st.projects[$r['k']] = @{ total = [int]$r['total']; done = [int]$r['done']; estimate = [double]$r['est']; logged = 0.0 }
  }
  # Hours logged per project (TRK-39)
  foreach ($r in (Invoke-Sql 'SELECT i.ProjectId AS k, SUM(t.Hours) AS h FROM dbo.TimeEntries t JOIN dbo.Issues i ON i.Id = t.IssueId WHERE i.ProjectId IS NOT NULL GROUP BY i.ProjectId')) {
    if ($st.projects.Contains($r['k'])) { $st.projects[$r['k']].logged = [double]$r['h'] }
  }
  $fc = Get-Forecast
  foreach ($k in @($st.projects.Keys)) { if ($fc.Contains($k)) { $st.projects[$k].forecast = $fc[$k] } }
  foreach ($r in (Invoke-Sql "SELECT AssigneeId AS k, COUNT(*) AS n FROM dbo.Issues WHERE AssigneeId IS NOT NULL AND Status NOT IN ('done', 'canceled') GROUP BY AssigneeId")) {
    $st.memberOpen[$r['k']] = [int]$r['n']
  }
  foreach ($r in (Invoke-Sql 'SELECT LabelId AS k, COUNT(*) AS n FROM dbo.IssueLabels GROUP BY LabelId')) { $st.labelUse[$r['k']] = [int]$r['n'] }
  $s['stats'] = $st
  return $s
}

# Numbers and short lists for the Overview page.
function Get-Overview($User) {
  $weekAgo = (Get-Now) - 7 * 86400000
  $t = (Invoke-Sql @'
SELECT COUNT(*) AS total,
  ISNULL(SUM(CASE WHEN Status NOT IN ('done','canceled') THEN 1 ELSE 0 END), 0) AS openN,
  ISNULL(SUM(CASE WHEN Status = 'in_progress' THEN 1 ELSE 0 END), 0) AS inProgress,
  ISNULL(SUM(CASE WHEN Status = 'done' AND UpdatedAt >= @W THEN 1 ELSE 0 END), 0) AS doneWeek,
  ISNULL(SUM(CASE WHEN Status NOT IN ('done','canceled') AND DueDate < CAST(GETDATE() AS date) THEN 1 ELSE 0 END), 0) AS overdue
FROM dbo.Issues
'@ @{ W = $weekAgo })[0]
  $o = [ordered]@{ total = [int]$t['total']; open = [int]$t['openN']; inProgress = [int]$t['inProgress']; doneWeek = [int]$t['doneWeek']; overdue = [int]$t['overdue'] }
  $o.byStatus = [ordered]@{}; $o.byPriority = [ordered]@{}
  foreach ($r in (Invoke-Sql 'SELECT Status AS k, COUNT(*) AS n FROM dbo.Issues GROUP BY Status')) { $o.byStatus[$r['k']] = [int]$r['n'] }
  foreach ($r in (Invoke-Sql "SELECT Priority AS k, COUNT(*) AS n FROM dbo.Issues WHERE Status NOT IN ('done','canceled') GROUP BY Priority")) { $o.byPriority[[string]$r['k']] = [int]$r['n'] }
  $o.mine = (Find-Issues @{ status = @(); priority = @(); assignee = @($User.id); label = @(); project = @(); q = ''; open = $true } 'none' 'priority' 0 6).items
  $o.recent = @(foreach ($r in (Invoke-Sql 'SELECT TOP 8 c.*, i.Number AS IssueNumber, i.Title AS IssueTitle FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId ORDER BY c.CreatedAt DESC, c.Id DESC')) {
    $c = ConvertTo-Item 'comments' $r
    $c['issue'] = [ordered]@{ id = $r['IssueId']; number = $r['IssueNumber']; title = $r['IssueTitle'] }
    $c
  })
  # Unblocked for you (TRK-45): your not-started issues whose blocker was closed in the last week and
  # that nothing else still blocks. Starting one (or it being blocked again) takes it off the list.
  $o.unblocked = @(foreach ($r in (Invoke-Sql @'
SELECT TOP 6 i.Id, MAX(c.CreatedAt) AS At
FROM dbo.Comments c JOIN dbo.Issues i ON i.Id = c.IssueId
WHERE c.Kind = 'activity' AND c.Field = 'unblocked' AND c.CreatedAt >= @W AND i.AssigneeId = @M AND i.Status IN ('backlog', 'todo')
  AND NOT EXISTS (SELECT 1 FROM dbo.IssueBlocks b JOIN dbo.Issues x ON x.Id = b.BlockerId WHERE b.BlockedId = i.Id AND x.Status NOT IN ('done', 'canceled'))
GROUP BY i.Id ORDER BY MAX(c.CreatedAt) DESC
'@ @{ W = $weekAgo; M = $User.id })) {
    $it = Get-Item 'issues' $r['Id']
    if ($it) { $it['unblockedAt'] = [long]$r['At']; $it }
  })
  # Only admins hear about people who may be overworked, and only when someone is (TRK-40)
  if ($User.role -eq 'admin') { $o.watch = @((Get-BurnoutRadar).people | Where-Object { $_.flags.Count }) }
  return $o
}

function Set-IssueLabels([string]$IssueId, $LabelIds) {
  Invoke-Sql 'DELETE FROM dbo.IssueLabels WHERE IssueId = @I' @{ I = $IssueId } -NonQuery
  foreach ($l in @($LabelIds | Where-Object { $_ } | Select-Object -Unique)) {
    Invoke-Sql 'INSERT INTO dbo.IssueLabels (IssueId, LabelId) VALUES (@I, @L)' @{ I = $IssueId; L = [string]$l } -NonQuery
  }
}

function Add-Item([string]$col, $item) {
  $t = $Schema[$col]
  $cols = [System.Collections.Generic.List[string]]::new()
  foreach ($c in 'Id', 'CreatedAt', 'UpdatedAt') { $cols.Add($c) }
  $p = @{ Id = $item['id']; CreatedAt = $item['createdAt']; UpdatedAt = $item['updatedAt'] }
  foreach ($k in $t.Cols.Keys) {
    if ($item.Contains($k)) { $c = $t.Cols[$k]; $cols.Add($c); $p[$c] = ConvertTo-DbValue $c $item[$k] }
  }
  $names = ($cols | ForEach-Object { "[$_]" }) -join ', '
  $vals = ($cols | ForEach-Object { "@$_" }) -join ', '
  Invoke-Sql "INSERT INTO dbo.$($t.Table) ($names) VALUES ($vals)" $p -NonQuery
  if ($col -eq 'issues') { Set-IssueLabels $item['id'] $item['labelIds'] }
}

function Update-Item([string]$col, [string]$id, $patch, [int64]$now) {
  $t = $Schema[$col]
  $sets = [System.Collections.Generic.List[string]]::new()
  $p = @{ Id = $id; UpdatedAt = $now }
  foreach ($k in @($patch.Keys)) {
    if ($k -ne 'number' -and $t.Cols.Contains($k)) { $c = $t.Cols[$k]; $sets.Add("[$c] = @$c"); $p[$c] = ConvertTo-DbValue $c $patch[$k] }
  }
  $sets.Add('[UpdatedAt] = @UpdatedAt')
  Invoke-Sql "UPDATE dbo.$($t.Table) SET $($sets -join ', ') WHERE Id = @Id" $p -NonQuery
  if ($col -eq 'issues' -and $patch.Contains('labelIds')) { Set-IssueLabels $id $patch['labelIds'] }
}

# ---------- sign-in & sessions (TRK-24) ----------
# The leading comma returns the byte[] as one object; without it PowerShell unrolls
# it into object[], which SQL Server parameters can't store.
function Get-Sha256([string]$s) { , [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($s)) }

function Get-PasswordHash([string]$Password, [byte[]]$Salt, [int]$Iterations) {
  , [Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2($Password, $Salt, $Iterations, [Security.Cryptography.HashAlgorithmName]::SHA256, 32)
}

function Test-PasswordRules([string]$Password) {
  if ([string]::IsNullOrEmpty($Password) -or $Password.Length -lt 8) { return 'Password must be at least 8 characters.' }
  if ($Password.Length -gt 200) { return 'Password is too long.' }
  return $null
}

function Test-UsernameRules([string]$Username) {
  if ($Username -notmatch '^[a-z0-9._-]{2,40}$') { return 'Username must be 2-40 characters: lowercase letters, digits, dot, dash or underscore.' }
  return $null
}

function Set-MemberPassword([string]$MemberId, [string]$Password, [bool]$MustChange) {
  $salt = [Security.Cryptography.RandomNumberGenerator]::GetBytes(16)
  # UpdatedAt is left alone on purpose: a password change shouldn't make an admin's
  # next edit of this member look like a conflicting edit (TRK-20).
  Invoke-Sql 'UPDATE dbo.Members SET PasswordHash = @H, PasswordSalt = @S, PasswordIterations = @N, MustChangePassword = @M WHERE Id = @Id' @{
    H = (Get-PasswordHash $Password $salt $PwIterations); S = $salt; N = $PwIterations; M = [int]$MustChange; Id = $MemberId
  } -NonQuery
}

# Public view of the signed-in member (never includes password data).
function Get-Account([string]$MemberId) {
  $r = Invoke-Sql 'SELECT Id, Name, Username, Role, Active, MustChangePassword FROM dbo.Members WHERE Id = @Id' @{ Id = $MemberId }
  if (-not $r.Count) { return $null }
  $r = $r[0]
  [ordered]@{ id = $r['Id']; name = $r['Name']; username = $r['Username']; role = $r['Role']; active = [bool]$r['Active']; mustChangePassword = [bool]$r['MustChangePassword'] }
}

function Test-SetupNeeded { [int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members WHERE PasswordHash IS NOT NULL' -Scalar) -eq 0 }

function Get-SessionToken($req) { $c = $req.Cookies['tl_session']; if ($c) { $c.Value } }

# Returns the signed-in account for this request, or $null.
function Get-SessionUser($req) {
  $token = Get-SessionToken $req
  if (-not $token) { return $null }
  $r = Invoke-Sql 'SELECT s.MemberId FROM dbo.Sessions s JOIN dbo.Members m ON m.Id = s.MemberId WHERE s.TokenHash = @H AND s.ExpiresAt > @Now AND m.Active = 1 AND m.ApprovalPending = 0' @{ H = (Get-Sha256 $token); Now = (Get-Now) }
  if (-not $r.Count) { return $null }
  return Get-Account $r[0]['MemberId']
}

function New-Session($ctx, [string]$MemberId) {
  $token = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).TrimEnd('=').Replace('+', '-').Replace('/', '_')
  $now = Get-Now
  Invoke-Sql 'DELETE FROM dbo.Sessions WHERE ExpiresAt < @Now' @{ Now = $now } -NonQuery   # tidy up old ones
  Invoke-Sql 'INSERT INTO dbo.Sessions (TokenHash, MemberId, CreatedAt, ExpiresAt) VALUES (@H, @M, @C, @E)' @{
    H = (Get-Sha256 $token); M = $MemberId; C = $now; E = $now + $SessionDays * 86400000L
  } -NonQuery
  # HttpOnly: page scripts can't read it. SameSite=Strict: other websites can't send it.
  # Add "; Secure" once Ticker is served over HTTPS (TRK-25).
  $ctx.Response.AddHeader('Set-Cookie', "tl_session=$token; Path=/; HttpOnly; SameSite=Strict; Max-Age=$($SessionDays * 86400)")
}

function Clear-SessionCookie($ctx) { $ctx.Response.AddHeader('Set-Cookie', 'tl_session=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0') }

# Wrong-password lockout, kept in memory (resets when the server restarts).
# Several sign-ins can run at once, so changes to the counter are made under a lock.
function Test-Locked([string]$Username) {
  $f = $Failures[$Username]
  return ($f -and $f.Until -and $f.Until -gt [DateTime]::UtcNow)
}
function Add-Failure([string]$Username) {
  [Threading.Monitor]::Enter($Failures.SyncRoot)
  try {
    $f = $Failures[$Username] ?? @{ Count = 0; Until = $null }
    $f.Count++
    if ($f.Count -ge $MaxFailures) { $f.Until = [DateTime]::UtcNow.AddMinutes($LockMinutes); $f.Count = 0 }
    $Failures[$Username] = $f
  }
  finally { [Threading.Monitor]::Exit($Failures.SyncRoot) }
}

# Sign-up (TRK-34) is on unless an admin switched it off.
function Test-SignupOpen { [string](Get-Meta)['allowSignup'] -ne 'false' }
# Counts a sign-up from this address; false when it has made too many in the last hour.
function Add-SignupAttempt([string]$Address) {
  [Threading.Monitor]::Enter($Signups.SyncRoot)
  try {
    $hourAgo = [DateTime]::UtcNow.AddHours(-1)
    $recent = @(@($Signups[$Address]) | Where-Object { $_ -and $_ -gt $hourAgo })
    if ($recent.Count -ge $SignupsPerHour) { $Signups[$Address] = $recent; return $false }
    $Signups[$Address] = $recent + [DateTime]::UtcNow
    return $true
  }
  finally { [Threading.Monitor]::Exit($Signups.SyncRoot) }
}

#   GET  /api/auth/me        who is signed in (+ whether first-time setup is needed, whether sign-up is open)
#   POST /api/auth/setup     create the first admin (only while no account has a password)
#   POST /api/auth/signup    { name, username, password } ask for an account; an admin must approve it
#   POST /api/auth/login     { username, password }
#   POST /api/auth/logout
#   POST /api/auth/password  { currentPassword, newPassword }
function Invoke-Auth($ctx, [string]$action, $user) {
  $method = $ctx.Request.HttpMethod
  if ($action -eq 'me' -and $method -eq 'GET') {
    if ($user) { return New-Result 200 @{ signedIn = $true; user = $user } }
    $setup = Test-SetupNeeded
    return New-Result 200 @{ signedIn = $false; setupNeeded = $setup; signupOpen = (-not $setup -and (Test-SignupOpen)) }
  }
  if ($method -ne 'POST') { return New-Result 405 @{ error = 'Method not allowed' } }
  $b = Read-Body $ctx.Request

  switch ($action) {
    'setup' {
      if (-not (Test-SetupNeeded)) { return New-Result 403 @{ error = 'Setup has already been done. Sign in instead.' } }
      $name = ([string]$b['name']).Trim(); $username = ([string]$b['username']).Trim().ToLower()
      if (-not $name) { return New-Result 400 @{ error = 'Name is required.' } }
      $err = (Test-UsernameRules $username) ?? (Test-PasswordRules ([string]$b['password']))
      if ($err) { return New-Result 400 @{ error = $err } }
      $now = Get-Now; $id = New-Id 'm'; $st = @{ taken = $false }
      Use-Tx {
        # Check again under a lock: two people opening setup at the same moment must not both become admin
        if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members WITH (UPDLOCK, HOLDLOCK) WHERE PasswordHash IS NOT NULL' -Scalar) -gt 0) { $st.taken = $true; return }
        Add-Item 'members' @{ id = $id; name = $name; color = '#c96442'; username = $username; role = 'admin'; active = $true; createdAt = $now; updatedAt = $now }
        Set-MemberPassword $id ([string]$b['password']) $false
        Set-Meta 'currentUserId' $id
      } | Out-Null
      if ($st.taken) { return New-Result 403 @{ error = 'Setup has already been done. Sign in instead.' } }
      New-Session $ctx $id
      return New-Result 200 @{ signedIn = $true; user = (Get-Account $id) }
    }
    'signup' {
      # Anyone can ask for an account; it can't be used until an admin approves it (TRK-34)
      if ((Test-SetupNeeded) -or -not (Test-SignupOpen)) { return New-Result 403 @{ error = 'Sign-up is switched off. Ask an admin to add you.' } }
      $name = ([string]$b['name']).Trim(); $username = ([string]$b['username']).Trim().ToLower(); $pw = [string]$b['password']
      if (-not $name) { return New-Result 400 @{ error = 'Name is required.' } }
      if ($name.Length -gt 200) { return New-Result 400 @{ error = 'Name is too long.' } }
      $err = (Test-UsernameRules $username) ?? (Test-PasswordRules $pw)
      if ($err) { return New-Result 400 @{ error = $err } }
      if (-not (Add-SignupAttempt $ctx.Request.RemoteEndPoint.Address.ToString())) {
        return New-Result 429 @{ error = 'Too many sign-ups from here. Try again in an hour.' }
      }
      if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members WHERE ApprovalPending = 1' -Scalar) -ge $MaxPendingSignups) {
        return New-Result 429 @{ error = 'Too many sign-ups are waiting for approval. Try again later.' }
      }
      $taken = "The username '$username' is already taken."
      if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members WHERE Username = @U' @{ U = $username } -Scalar) -gt 0) { return New-Result 400 @{ error = $taken } }
      $now = Get-Now; $id = New-Id 'm'
      $colors = '#c96442', '#5b8def', '#3f9f6e', '#a970d6', '#d4932f', '#e5484d', '#3fb5b5', '#8a8780'
      try {
        Use-Tx {
          Add-Item 'members' @{ id = $id; name = $name; color = ($colors | Get-Random); username = $username; role = 'member'; active = $true; pending = $true; createdAt = $now; updatedAt = $now }
          Set-MemberPassword $id $pw $false
        } | Out-Null
      }
      catch {
        # Someone took the same username a moment earlier (the unique index caught it)
        $ex = $_.Exception; while ($ex -and $ex -isnot [System.Data.SqlClient.SqlException]) { $ex = $ex.InnerException }
        if ($ex -and $ex.Number -in 2627, 2601) { return New-Result 400 @{ error = $taken } }
        throw
      }
      return New-Result 201 @{ pending = $true }
    }
    'login' {
      $username = ([string]$b['username']).Trim().ToLower(); $pw = [string]$b['password']
      $bad = New-Result 401 @{ error = 'Wrong username or password.' }
      if (-not $username -or -not $pw) { return $bad }
      if (Test-Locked $username) { return New-Result 429 @{ error = "Too many wrong passwords. Try again in $LockMinutes minutes." } }
      $r = Invoke-Sql 'SELECT Id, PasswordHash, PasswordSalt, PasswordIterations, Active, ApprovalPending FROM dbo.Members WHERE Username = @U' @{ U = $username }
      $ok = $false
      if ($r.Count -and $r[0]['PasswordHash']) {
        $calc = Get-PasswordHash $pw $r[0]['PasswordSalt'] $r[0]['PasswordIterations']
        $ok = [Security.Cryptography.CryptographicOperations]::FixedTimeEquals($calc, $r[0]['PasswordHash'])
      }
      else { [void](Get-PasswordHash $pw ([byte[]]::new(16)) $PwIterations) }   # same delay whether or not the user exists
      if (-not $ok) { Add-Failure $username; return $bad }
      if ($r[0]['ApprovalPending']) { return New-Result 403 @{ error = 'Your account is waiting for an admin to approve it.' } }
      if (-not $r[0]['Active']) { return New-Result 403 @{ error = 'This account has been deactivated. Ask an admin.' } }
      $Failures.Remove($username)
      New-Session $ctx $r[0]['Id']
      return New-Result 200 @{ signedIn = $true; user = (Get-Account $r[0]['Id']) }
    }
    'logout' {
      $token = Get-SessionToken $ctx.Request
      if ($token) { Invoke-Sql 'DELETE FROM dbo.Sessions WHERE TokenHash = @H' @{ H = (Get-Sha256 $token) } -NonQuery }
      Clear-SessionCookie $ctx
      return New-Result 200 @{ signedIn = $false }
    }
    'password' {
      if (-not $user) { return New-Result 401 @{ error = 'Please sign in.' } }
      $r = Invoke-Sql 'SELECT PasswordHash, PasswordSalt, PasswordIterations FROM dbo.Members WHERE Id = @Id' @{ Id = $user.id }
      $calc = Get-PasswordHash ([string]$b['currentPassword']) $r[0]['PasswordSalt'] $r[0]['PasswordIterations']
      if (-not [Security.Cryptography.CryptographicOperations]::FixedTimeEquals($calc, $r[0]['PasswordHash'])) {
        return New-Result 400 @{ error = 'Your current password is not correct.' }
      }
      $new = [string]$b['newPassword']
      $err = Test-PasswordRules $new
      if ($err) { return New-Result 400 @{ error = $err } }
      if ($new -eq [string]$b['currentPassword']) { return New-Result 400 @{ error = 'Choose a password different from the current one.' } }
      Set-MemberPassword $user.id $new $false
      # Sign out every other browser that was using the old password
      Invoke-Sql 'DELETE FROM dbo.Sessions WHERE MemberId = @M AND TokenHash <> @H' @{ M = $user.id; H = (Get-Sha256 (Get-SessionToken $ctx.Request)) } -NonQuery
      return New-Result 200 @{ signedIn = $true; user = (Get-Account $user.id) }
    }
  }
  return New-Result 404 @{ error = 'Not found' }
}

# ---------- permissions (TRK-24) ----------
# Admin: everything. Member: issues, projects (no delete), own comments; read-only members/labels/settings.
# Viewer (TRK-35): can look at everything; since TRK-47 can also comment (own comments only)
# and keep their own timesheet, but can't change issues, projects or anything else.
# Returns an error message when not allowed, $null when allowed.
function Test-Permission($user, [string]$Method, [string]$col, $cur) {
  if ($user.role -eq 'admin' -or $Method -eq 'GET') { return $null }
  if ($user.role -notin 'member', 'viewer') { return "You don't have permission to do that. Ask an admin." }
  if ($col -eq 'comments') {
    if ($Method -eq 'POST') { return $null }
    if ($cur -and $cur['authorId'] -eq $user.id -and $cur['kind'] -eq 'comment') { return $null }
    return 'You can only change your own comments.'
  }
  if ($user.role -eq 'viewer') { return 'Viewers can comment and log their own time, but not make other changes. Ask an admin for Member access.' }
  switch ($col) {
    'issues'   { return $null }
    'projects' { if ($Method -eq 'DELETE') { return 'Only admins can delete projects.' }; return $null }
    default    { return "You don't have permission to do that. Ask an admin." }   # members, labels
  }
}

# Checks (and normalises) username / role / active on a member being added or edited.
function Test-MemberFields($fields, $cur) {
  if ($fields.Contains('username')) {
    $u = ([string]$fields['username']).Trim().ToLower()
    if (-not $u) { $fields['username'] = $null }
    else {
      $err = Test-UsernameRules $u
      if ($err) { return $err }
      $taken = Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members WHERE Username = @U AND Id <> @Id' @{ U = $u; Id = ($cur ? $cur['id'] : '') } -Scalar
      if ($taken -gt 0) { return "The username '$u' is already taken." }
      $fields['username'] = $u
    }
  }
  if ($fields.Contains('role') -and $fields['role'] -notin 'admin', 'member', 'viewer') { return 'Role must be admin, member or viewer.' }
  if ($fields.Contains('active')) { $fields['active'] = [bool]$fields['active'] }
  if ($fields.Contains('pending')) {
    # Only sign-up creates waiting accounts; admins can approve one (pending = false), not make one
    if (-not $cur -or $fields['pending']) { $fields.Remove('pending') } else { $fields['pending'] = $false }
  }
  return $null
}

# Loads a whole workspace (seed.json or the old data/db.json) into an empty database.
function Import-Workspace($data) {
  $now = Get-Now
  Use-Tx {
    foreach ($k in $MetaKeys + 'nextIssueNumber') { if ($data.meta.Contains($k)) { Set-Meta $k $data.meta[$k] } }
    foreach ($col in $Schema.Keys) {
      foreach ($it in @($data[$col])) {
        if (-not $it) { continue }
        if (-not $it['createdAt']) { $it['createdAt'] = $now }
        if (-not $it['updatedAt']) { $it['updatedAt'] = $it['createdAt'] }
        Add-Item $col $it
      }
    }
    # keep the issue counter ahead of the highest existing number
    Invoke-Sql @'
DECLARE @mx int = (SELECT ISNULL(MAX(Number), 0) FROM dbo.Issues);
DECLARE @next nvarchar(50) = CAST(@mx + 1 AS nvarchar(50));
IF NOT EXISTS (SELECT 1 FROM dbo.Meta WHERE [Key] = 'nextIssueNumber' AND TRY_CAST([Value] AS int) > @mx)
BEGIN
  UPDATE dbo.Meta SET [Value] = @next WHERE [Key] = 'nextIssueNumber';
  IF @@ROWCOUNT = 0 INSERT INTO dbo.Meta ([Key], [Value]) VALUES ('nextIssueNumber', @next);
END
'@ -NonQuery
  } | Out-Null
}

# ---------- http helpers ----------
$Mime = @{
  '.html' = 'text/html; charset=utf-8'; '.css' = 'text/css; charset=utf-8'
  '.js'   = 'text/javascript; charset=utf-8'; '.json' = 'application/json; charset=utf-8'
  '.svg'  = 'image/svg+xml'; '.png' = 'image/png'; '.ico' = 'image/x-icon'
}

function Send-Bytes($ctx, [int]$status, [byte[]]$bytes, [string]$type) {
  $res = $ctx.Response
  $res.StatusCode = $status
  if ($type) { $res.ContentType = $type }
  $res.AddHeader('Cache-Control', 'no-store')
  $res.ContentLength64 = $bytes.Length
  if ($bytes.Length -gt 0) { $res.OutputStream.Write($bytes, 0, $bytes.Length) }
  $res.OutputStream.Close()
}

function Send-Json($ctx, [int]$status, $obj) {
  $json = if ($null -eq $obj) { 'null' } else { ConvertTo-Json -InputObject $obj -Depth 32 -Compress }
  Send-Bytes $ctx $status ([Text.Encoding]::UTF8.GetBytes($json)) 'application/json; charset=utf-8'
}

function Read-Body($req) {
  $sr = [IO.StreamReader]::new($req.InputStream, [Text.Encoding]::UTF8)
  $raw = $sr.ReadToEnd(); $sr.Close()
  if ([string]::IsNullOrWhiteSpace($raw)) { return @{} }
  $obj = $raw | ConvertFrom-Json -AsHashtable
  if ($obj -isnot [System.Collections.IDictionary]) { throw 'Request body must be a JSON object' }
  return $obj
}

function Send-Static($ctx, [string]$path) {
  $rel = [Uri]::UnescapeDataString($path).TrimStart('/')
  if ($rel -eq '') { $rel = 'index.html' }
  $full = [IO.Path]::GetFullPath((Join-Path $Public $rel))
  # Block path traversal; unknown paths fall back to the single-page app
  if (-not $full.StartsWith($Public, [StringComparison]::OrdinalIgnoreCase) -or
      -not (Test-Path -LiteralPath $full -PathType Leaf)) {
    $full = Join-Path $Public 'index.html'
  }
  $type = $Mime[[IO.Path]::GetExtension($full).ToLower()]
  if (-not $type) { $type = 'application/octet-stream' }
  Send-Bytes $ctx 200 ([IO.File]::ReadAllBytes($full)) $type
}

# ---------- resource operations ----------
# Shared by the HTTP API routes. Returns @{ Status; Body }.
function New-Result([int]$Status, $Body) { [pscustomobject]@{ Status = $Status; Body = $Body } }

function Invoke-Resource([string]$Method, [string]$col, [string]$id, $Body, $User) {
  if (-not $Schema.Contains($col)) { return New-Result 404 @{ error = "Unknown resource '$col'" } }
  if ($null -eq $Body) { $Body = @{} }
  if (-not $User) { return New-Result 401 @{ error = 'Please sign in.' } }
  if ($Method -ne 'GET' -and -not $id) {
    $deny = Test-Permission $User $Method $col $null
    if ($deny) { return New-Result 403 @{ error = $deny } }
  }

  if (-not $id) {
    if ($Method -eq 'GET') { return New-Result 200 (Get-Items $col) }
    if ($Method -ne 'POST') { return New-Result 405 @{ error = 'Method not allowed' } }

    $item = $Body
    $now = Get-Now
    $item['id'] = New-Id $col.Substring(0, 1)
    $item['createdAt'] = $now
    $item['updatedAt'] = $now
    if ($col -eq 'issues') {
      if ([string]::IsNullOrWhiteSpace([string]$item['title'])) { return New-Result 400 @{ error = 'Title is required' } }
      if (-not $item['status']) { $item['status'] = 'todo' }
      if ($null -eq $item['priority']) { $item['priority'] = 0 }
      $item['creatorId'] = $User.id                       # always the signed-in person
      $err = Test-Estimate $item; if ($err) { return New-Result 400 @{ error = $err } }
    }
    if ($col -eq 'comments') {
      $item['kind'] = 'comment'                          # activity entries are only written by the server
      $item['authorId'] = $User.id
      foreach ($k in 'field', 'from', 'to') { $item.Remove($k) }
      if ([string]::IsNullOrWhiteSpace([string]$item['body'])) { return New-Result 400 @{ error = 'Write something first.' } }
      if (-not (Get-Item 'issues' ([string]$item['issueId']))) { return New-Result 400 @{ error = 'Issue not found.' } }
      if ($item.Contains('workDate') -and $null -ne $item['workDate']) {
        # A note written on the timesheet for that day (TRK-47)
        $wd = Read-Date $item['workDate']
        if (-not $wd) { return New-Result 400 @{ error = 'Date must look like 2026-12-14.' } }
        $item['workDate'] = $wd.ToString('yyyy-MM-dd')
      }
    }
    if ($col -in @('members', 'labels', 'projects') -and [string]::IsNullOrWhiteSpace([string]$item['name'])) {
      return New-Result 400 @{ error = 'Name is required' }
    }
    if ($col -eq 'members') { $err = Test-MemberFields $item $null; if ($err) { return New-Result 400 @{ error = $err } } }
    Use-Tx {
      if ($col -eq 'issues') {
        # Atomically take the next issue number
        $item['number'] = [int](Invoke-Sql "UPDATE dbo.Meta SET [Value] = CAST(CAST([Value] AS int) + 1 AS nvarchar(50)) OUTPUT CAST(deleted.[Value] AS int) WHERE [Key] = 'nextIssueNumber'" -Scalar)
      }
      Add-Item $col $item
    } | Out-Null
    return New-Result 201 (Get-Item $col $item['id'])
  }

  $cur = Get-Item $col $id
  if (-not $cur) { return New-Result 404 @{ error = 'Not found' } }

  if ($Method -eq 'GET') { return New-Result 200 $cur }
  $deny = Test-Permission $User $Method $col $cur
  if ($deny) { return New-Result 403 @{ error = $deny } }

  if ($Method -eq 'PATCH') {
    $b = $Body
    # Conflict check (TRK-20): the client sends the updatedAt it last saw. If the
    # item has been saved since, refuse with 409 and return the current version so
    # the client can ask the user. Clients that don't send it keep last-write-wins.
    # Checked here for a quick answer, and again below with the row locked, because
    # requests run at the same time (TRK-23) and another save could land in between.
    $base = $null
    if ($b.Contains('baseUpdatedAt')) {
      $base = $b['baseUpdatedAt']; $b.Remove('baseUpdatedAt')
      if ($null -ne $base -and [int64]$base -ne [int64]$cur['updatedAt']) {
        return New-Result 409 @{ error = 'This was changed by someone else since you opened it.'; current = $cur }
      }
    }
    if ($col -eq 'issues' -and $b.Contains('title') -and [string]::IsNullOrWhiteSpace([string]$b['title'])) {
      return New-Result 400 @{ error = 'Title is required' }
    }
    if ($col -eq 'issues') { $err = Test-Estimate $b; if ($err) { return New-Result 400 @{ error = $err } } }
    foreach ($k in 'creatorId', 'authorId', 'kind', 'issueId', 'logged', 'blockedBy', 'blocks', 'blocked', 'workDate', 'field', 'from', 'to') { $b.Remove($k) }   # who wrote it / where it lives never changes
    if ($col -eq 'members') {
      $err = Test-MemberFields $b $cur
      if (-not $err -and $cur['id'] -eq $User.id -and (($b.Contains('role') -and $b['role'] -ne 'admin') -or ($b.Contains('active') -and -not $b['active']))) {
        $err = "You can't remove your own admin access or deactivate yourself."
      }
      if ($err) { return New-Result 400 @{ error = $err } }
    }
    $st = @{ conflict = $null; gone = $false }
    Use-Tx {
      # Lock the row until this save commits, then read it again: the version we compare
      # with and record history from is the one we're really replacing.
      Invoke-Sql "SELECT 1 FROM dbo.$($Schema[$col].Table) WITH (UPDLOCK, HOLDLOCK) WHERE Id = @Id" @{ Id = $id } -NonQuery
      $now2 = Get-Item $col $id
      if (-not $now2) { $st.gone = $true; return }
      if ($null -ne $base -and [int64]$base -ne [int64]$now2['updatedAt']) { $st.conflict = $now2; return }
      # Always move updatedAt forward, even for two saves in the same millisecond
      $now = [Math]::Max((Get-Now), [int64]$now2['updatedAt'] + 1)
      if ($col -eq 'issues') {
        $me = $User.id
        foreach ($k in $Tracked) {
          if ($b.Contains($k) -and "$($now2[$k])" -ne "$($b[$k])") {
            Add-Item 'comments' @{ id = (New-Id 'c'); kind = 'activity'; issueId = $id; field = $k; from = $now2[$k]; to = $b[$k]; authorId = $me; createdAt = $now; updatedAt = $now }
          }
        }
        # Closing a blocker tells everyone waiting on it (TRK-45): a note in each open blocked issue's history,
        # which also puts it in its assignee's "Unblocked for you" list
        if ($b.Contains('status') -and $b['status'] -in $ClosedStatuses -and $now2['status'] -notin $ClosedStatuses) {
          foreach ($r in (Invoke-Sql "SELECT i.Id FROM dbo.IssueBlocks x JOIN dbo.Issues i ON i.Id = x.BlockedId WHERE x.BlockerId = @Id AND i.Status NOT IN ('done', 'canceled')" @{ Id = $id })) {
            Add-Item 'comments' @{ id = (New-Id 'c'); kind = 'activity'; issueId = $r['Id']; field = 'unblocked'; from = $null; to = [string]$now2['number']; authorId = $me; createdAt = $now; updatedAt = $now }
          }
        }
      }
      Update-Item $col $id $b $now
      # Deactivated members are signed out everywhere at once
      if ($col -eq 'members' -and $b.Contains('active') -and -not $b['active']) { Invoke-Sql 'DELETE FROM dbo.Sessions WHERE MemberId = @Id' @{ Id = $id } -NonQuery }
    } | Out-Null
    if ($st.gone) { return New-Result 404 @{ error = 'Not found' } }
    if ($st.conflict) { return New-Result 409 @{ error = 'This was changed by someone else since you opened it.'; current = $st.conflict } }
    return New-Result 200 (Get-Item $col $id)
  }

  if ($Method -eq 'DELETE') {
    if ($col -eq 'members' -and $id -eq $User.id) {
      return New-Result 400 @{ error = "You can't remove yourself." }
    }
    # Logged hours are history the hours report depends on, so they block deleting (TRK-37)
    if ($col -in 'issues', 'members') {
      $field = if ($col -eq 'issues') { 'IssueId' } else { 'MemberId' }
      $logged = [double](Invoke-Sql "SELECT ISNULL(SUM(Hours), 0) FROM dbo.TimeEntries WHERE $field = @Id" @{ Id = $id } -Scalar)
      if ($logged -gt 0) {
        $msg = if ($col -eq 'issues') { "This issue has $logged hours logged on it, so it can't be deleted. Mark it Canceled instead." }
               else { "This person has $logged hours logged, so they can't be removed. Deactivate them instead." }
        return New-Result 400 @{ error = $msg }
      }
    }
    Use-Tx {
      if ($col -eq 'projects') { Invoke-Sql 'UPDATE dbo.Issues SET ProjectId = NULL WHERE ProjectId = @Id' @{ Id = $id } -NonQuery }
      if ($col -eq 'members') {
        foreach ($sql in @(
            'UPDATE dbo.Issues SET AssigneeId = NULL WHERE AssigneeId = @Id',
            'UPDATE dbo.Issues SET CreatorId = NULL WHERE CreatorId = @Id',
            'UPDATE dbo.Projects SET LeadId = NULL WHERE LeadId = @Id',
            'UPDATE dbo.Comments SET AuthorId = NULL WHERE AuthorId = @Id',
            'UPDATE dbo.TimeWeeks SET ApprovedBy = NULL WHERE ApprovedBy = @Id')) {
          Invoke-Sql $sql @{ Id = $id } -NonQuery
        }
      }
      if ($col -eq 'issues') { Invoke-Sql 'DELETE FROM dbo.IssueBlocks WHERE BlockerId = @Id OR BlockedId = @Id' @{ Id = $id } -NonQuery }   # TRK-45
      # Issue comments and label links are removed by ON DELETE CASCADE
      Invoke-Sql "DELETE FROM dbo.$($Schema[$col].Table) WHERE Id = @Id" @{ Id = $id } -NonQuery
    } | Out-Null
    return New-Result 204 $null
  }

  return New-Result 405 @{ error = 'Method not allowed' }
}

# ---------- API ----------
#   GET    /api/health           database connection info (details only when signed in)
#   /api/auth/...                sign-in, see Invoke-Auth
#   GET    /api/state            workspace summary: meta, members, labels, projects, counts (no issues)
#   GET    /api/issues           one page of issues: ?status=&priority=&assignee=&label=&project=
#                                &q=&open=1&groupBy=status|priority|assignee|project&sort=updated&offset=&limit=
#   GET    /api/issues/{id|KEY}/full   one issue with its comments and history
#   GET    /api/overview         numbers and short lists for the Overview page
#   GET    /api/export           everything, as one JSON file (Download backup)
#   PATCH  /api/meta             workspace settings (admin)
#   POST   /api/members/{id}/password   set a temporary password (admin)
#   GET    /api/timesheet        one person's week: ?week=YYYY-MM-DD&member= (others: admin only)
#   GET    /api/timesheet/pending       weeks waiting for approval (admin)
#   GET    /api/timesheet/suggest?week=    suggested hours from your activity (TRK-38)
#   POST   /api/timesheet/{hours|leave|fill|submit|withdraw}   change your own week
#   POST   /api/timesheet/{approve|reopen}                 admin
#   GET    /api/hours            hours report: ?from=&to=&by=project|member|issue
#   GET    /api/estimates        done issues with an estimate, estimate vs actual: ?by=project|label
#   GET    /api/{collection}
#   POST   /api/{collection}
#   GET    /api/{collection}/{id}
#   PATCH  /api/{collection}/{id}
#   DELETE /api/{collection}/{id}
# Everything except health and auth needs a signed-in user.
function Invoke-Api($ctx, [string[]]$parts) {
  $req = $ctx.Request
  $method = $req.HttpMethod

  # Changes must come from Ticker's own page, not from another website
  $origin = $req.Headers['Origin']
  if ($method -ne 'GET' -and $origin -and $origin -ne "$($req.Url.Scheme)://$($req.Headers['Host'])") {
    return Send-Json $ctx 403 @{ error = 'Request blocked: it did not come from Ticker.' }
  }

  $user = Get-SessionUser $req

  if ($parts.Count -eq 2 -and $parts[1] -eq 'health') {
    $h = [ordered]@{ ok = $true }
    if ($user) { $h.engine = 'SQL Server'; $h.version = $script:conn.ServerVersion; $h.server = $script:conn.DataSource; $h.database = $script:conn.Database; $h.schemaVersion = Get-SchemaVersion }
    return Send-Json $ctx 200 $h
  }
  if ($parts.Count -eq 3 -and $parts[1] -eq 'auth') {
    $r = Invoke-Auth $ctx $parts[2] $user
    return Send-Json $ctx $r.Status $r.Body
  }

  if (-not $user) { return Send-Json $ctx 401 @{ error = 'Please sign in.' } }
  if ($user.mustChangePassword) { return Send-Json $ctx 403 @{ error = 'Please choose a new password first.' } }

  if ($method -eq 'GET' -and $parts.Count -eq 2) {
    switch ($parts[1]) {
      'state' {
        $s = Get-Workspace
        $s.meta['currentUserId'] = $user.id   # "me" is whoever is signed in
        return Send-Json $ctx 200 $s
      }
      'export' {
        # Everything, for "Download backup"
        $s = Get-State
        $s.meta['currentUserId'] = $user.id
        return Send-Json $ctx 200 $s
      }
      'overview' { return Send-Json $ctx 200 (Get-Overview $user) }
      'issues' {
        $qs = $req.QueryString
        $limit = 0; $offset = 0
        if (-not [int]::TryParse([string]$qs['limit'], [ref]$limit)) { $limit = $PageSize }
        [void][int]::TryParse([string]$qs['offset'], [ref]$offset)
        return Send-Json $ctx 200 (Find-Issues (Read-IssueFilters $qs) ([string]$qs['groupBy']) ([string]$qs['sort']) $offset $limit)
      }
    }
  }
  if ($method -eq 'GET' -and $parts.Count -eq 4 -and $parts[1] -eq 'issues' -and $parts[3] -eq 'full') {
    $d = Get-IssueDetail $parts[2]
    if (-not $d) { return Send-Json $ctx 404 @{ error = 'Issue not found' } }
    return Send-Json $ctx 200 $d
  }
  if ($parts.Count -eq 2 -and $parts[1] -eq 'meta' -and $method -eq 'PATCH') {
    if ($user.role -ne 'admin') { return Send-Json $ctx 403 @{ error = 'Only admins can change workspace settings.' } }
    $b = Read-Body $req
    Use-Tx {
      foreach ($k in @($b.Keys)) {
        if ($k -notin $EditableMeta) { continue }
        $v = if ($k -eq 'allowSignup') { if ("$($b[$k])" -eq 'true') { 'true' } else { 'false' } } else { $b[$k] }
        Set-Meta $k $v
      }
    } | Out-Null
    $m = Get-Meta; $m['currentUserId'] = $user.id
    return Send-Json $ctx 200 $m
  }
  if ($parts.Count -eq 4 -and $parts[1] -eq 'members' -and $parts[3] -eq 'password' -and $method -eq 'POST') {
    if ($user.role -ne 'admin') { return Send-Json $ctx 403 @{ error = 'Only admins can set passwords.' } }
    if ($parts[2] -eq $user.id) { return Send-Json $ctx 400 @{ error = 'Change your own password from "Your account" instead.' } }
    $target = Get-Item 'members' $parts[2]
    if (-not $target) { return Send-Json $ctx 404 @{ error = 'Not found' } }
    if (-not $target['username']) { return Send-Json $ctx 400 @{ error = 'Give this member a username first.' } }
    $b = Read-Body $req
    $err = Test-PasswordRules ([string]$b['password'])
    if ($err) { return Send-Json $ctx 400 @{ error = $err } }
    Use-Tx {
      Set-MemberPassword $target['id'] ([string]$b['password']) $true   # they must pick their own at first sign-in
      Invoke-Sql 'DELETE FROM dbo.Sessions WHERE MemberId = @Id' @{ Id = $target['id'] } -NonQuery
    } | Out-Null
    return Send-Json $ctx 200 (Get-Item 'members' $target['id'])
  }
  if ($parts[1] -eq 'timesheet' -and $parts.Count -le 3) {
    $b = if ($method -eq 'POST') { Read-Body $req } else { @{} }
    $r = Invoke-Timesheet $method $(if ($parts.Count -eq 3) { $parts[2] } else { '' }) $req.QueryString $b $user
    return Send-Json $ctx $r.Status $r.Body
  }
  if ($parts[1] -eq 'hours' -and $parts.Count -eq 2 -and $method -eq 'GET') {
    $from = Read-Date $req.QueryString['from']; $to = Read-Date $req.QueryString['to']
    if (-not $from -or -not $to -or $to -lt $from) { return Send-Json $ctx 400 @{ error = 'Give from and to dates like 2026-12-01, with to on or after from.' } }
    if (($to - $from).TotalDays -gt 400) { return Send-Json $ctx 400 @{ error = 'Choose a range of about a year or less.' } }
    return Send-Json $ctx 200 (Get-HoursReport $from $to ([string]$req.QueryString['by']))
  }
  if ($parts[1] -eq 'estimates' -and $parts.Count -eq 2 -and $method -eq 'GET') {
    return Send-Json $ctx 200 (Get-EstimateReport ([string]$req.QueryString['by']))
  }
  if ($parts[1] -eq 'tape' -and $parts.Count -eq 2 -and $method -eq 'GET') { return Send-Json $ctx 200 (Get-Tape) }
  if ($parts[1] -eq 'dependencies' -and $parts.Count -eq 2 -and $method -in 'POST', 'DELETE') {
    $r = Invoke-Dependency $method $req.QueryString $(if ($method -eq 'POST') { Read-Body $req } else { @{} }) $user
    return Send-Json $ctx $r.Status $r.Body
  }
  if ($parts[1] -eq 'recap' -and $parts.Count -eq 2 -and $method -eq 'GET') {
    $monday = Get-WeekStart ([string]$req.QueryString['week'])
    if (-not $monday) { return Send-Json $ctx 400 @{ error = 'Week must look like 2026-12-14.' } }
    if ($monday -gt [datetime]::Today) { return Send-Json $ctx 400 @{ error = "That week hasn't started yet." } }
    $who = [string]$req.QueryString['member']
    if (-not $who) { $who = $user.id }
    elseif ($who -ne $user.id -and $user.role -ne 'admin') { return Send-Json $ctx 403 @{ error = "Only admins can see someone else's recap." } }
    if (-not (Get-Item 'members' $who)) { return Send-Json $ctx 404 @{ error = 'Person not found.' } }
    return Send-Json $ctx 200 (Get-Recap $who $monday)
  }
  if ($parts[1] -eq 'workload' -and $parts.Count -eq 2 -and $method -eq 'GET') {
    if ($user.role -ne 'admin') { return Send-Json $ctx 403 @{ error = 'Only admins can see the workload radar.' } }
    return Send-Json $ctx 200 (Get-BurnoutRadar)
  }
  if ($parts.Count -gt 3) { return Send-Json $ctx 404 @{ error = 'Not found' } }

  $body = if ($method -in 'POST', 'PATCH') { Read-Body $req }
  $r = Invoke-Resource $method $parts[1] $(if ($parts.Count -eq 3) { $parts[2] }) $body $user
  if ($r.Status -eq 204) { return Send-Bytes $ctx 204 ([byte[]]@()) $null }
  return Send-Json $ctx $r.Status $r.Body
}

# ---------- startup ----------
try {
  Initialize-Database
}
catch {
  Write-Host ''
  Write-Host "  Could not connect to SQL Server: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host '  Check that the SQL Server service is running (services.msc -> SQL Server (MSSQLSERVER)),'
  Write-Host '  or point Ticker at another instance:  pwsh -File server.ps1 -SqlServer ".\SQLEXPRESS"'
  exit 1
}

try {
  Invoke-Migrations
}
catch {
  Write-Host ''
  Write-Host "  Could not update the database: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host '  Ticker did not start, so nothing runs against a half-updated database.'
  Write-Host "  Backups taken before updates are in: $BeforeUpdates"
  exit 1
}

if ([int](Invoke-Sql 'SELECT COUNT(*) FROM dbo.Members' -Scalar) -eq 0) {
  if (Test-Path $Legacy) {
    Write-Host '  Importing existing data from data\db.json …'
    Import-Workspace (Get-Content $Legacy -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable)
    Move-Item $Legacy "$Legacy.migrated" -Force
    Write-Host '  Done. The old file was renamed to data\db.json.migrated' -ForegroundColor DarkGray
  }
  else {
    Import-Workspace (Get-Content $SeedPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable)
  }
}

# ---------- handling one request (runs on a worker thread) ----------
function Invoke-Request($ctx) {
  $path = $ctx.Request.Url.AbsolutePath
  $parts = @()
  try {
    $parts = @($path.Trim('/').Split('/') | Where-Object { $_ })
    if ($parts.Count -ge 1 -and $parts[0] -eq 'api') {
      try { Confirm-Db }
      catch { Send-Json $ctx 503 @{ error = "Database unavailable: $($_.Exception.Message)" }; return }
      Invoke-Api $ctx $parts
    }
    else { Send-Static $ctx $path }
  }
  catch {
    # PowerShell wraps .NET errors; dig out the SqlException if there is one
    $ex = $_.Exception
    while ($ex -and $ex -isnot [System.Data.SqlClient.SqlException]) { $ex = $ex.InnerException }
    $msg = if ($ex) { $ex.Message } else { $_.Exception.Message }
    Write-Host "  ! $($ctx.Request.HttpMethod) $path -> $msg" -ForegroundColor Yellow
    # 547 = constraint violation, 2627/2601 = duplicate key -> client error;
    # connection dropped mid-request -> 503 so the app shows its offline banner
    $code = if ($ex -and $ex.Number -in 547, 2627, 2601) { 400 }
            elseif ($parts.Count -ge 1 -and $parts[0] -eq 'api' -and (Test-DbLost)) { 503 }
            else { 500 }
    if ($code -eq 503) { $msg = "Database unavailable: $msg" }
    try { Send-Json $ctx $code @{ error = $msg } } catch { }
  }
}

# ---------- worker threads (TRK-23) ----------
# Each worker is a PowerShell runspace with copies of Ticker's functions and settings and
# its own database connection, so a slow request no longer holds up everyone else.
$iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
foreach ($f in Get-ChildItem function: | Where-Object { $_.Name -notin $BuiltinFns }) {
  $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new($f.Name, $f.Definition))
}
foreach ($v in Get-Variable -Scope Script | Where-Object { $_.Name -notin $BuiltinVars -and $_.Name -notin 'conn', 'tx', 'iss', 'f', 'v' }) {
  $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new($v.Name, $v.Value, ''))
}
$iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new('ErrorActionPreference', 'Stop', ''))
$pool = [runspacefactory]::CreateRunspacePool(1, $Threads, $iss, $Host)   # $Host: workers can write to this window
$pool.Open()
$running = [System.Collections.Generic.List[object]]::new()

# Collects finished requests (and reports anything that escaped Invoke-Request).
function Complete-Requests([switch]$All) {
  for ($i = $running.Count - 1; $i -ge 0; $i--) {
    $r = $running[$i]
    if (-not $All -and -not $r.Handle.IsCompleted) { continue }
    try { [void]$r.PS.EndInvoke($r.Handle) }
    catch { Write-Host "  ! request failed: $($_.Exception.Message)" -ForegroundColor Yellow }
    finally { $r.PS.Dispose(); $running.RemoveAt($i) }
  }
}

# ---------- main loop ----------
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() }
catch {
  Write-Host "Could not start on port ${Port}: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host 'Try another port:  pwsh -File server.ps1 -Port 4000'
  exit 1
}

$url = "http://localhost:$Port/"
Write-Host ''
Write-Host "  Ticker is running at $url" -ForegroundColor Green
Write-Host "  Database: SQL Server $($script:conn.DataSource) / $($script:conn.Database) (schema version $(Get-SchemaVersion))"
Write-Host "  Handles up to $Threads requests at a time. Press Ctrl+C to stop."
Write-Host ''
if (-not $NoBrowser) { Start-Process $url }

try {
  while ($listener.IsListening) {
    $task = $listener.GetContextAsync()
    while (-not $task.AsyncWaitHandle.WaitOne(250)) { Complete-Requests }   # poll so Ctrl+C works
    $ctx = $task.GetAwaiter().GetResult()
    # Hand the request to a free worker; if all are busy it waits in the pool's queue
    $ps = [powershell]::Create()
    $ps.RunspacePool = $pool
    [void]$ps.AddScript('param($c) Invoke-Request $c').AddArgument($ctx)
    $running.Add([pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() })
    Complete-Requests
  }
}
finally {
  $listener.Stop()
  Complete-Requests -All
  $listener.Close()
  $pool.Close(); $pool.Dispose()
  if ($script:conn) { $script:conn.Dispose() }
}
