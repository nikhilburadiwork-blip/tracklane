<#
  Tracklane local server
  ----------------------
  Serves the app from ./public and a JSON REST API backed by Microsoft SQL Server.

  Run:   pwsh -File server.ps1                       (opens http://localhost:3000)
         pwsh -File server.ps1 -Port 4000 -NoBrowser
         pwsh -File server.ps1 -SqlServer ".\SQLEXPRESS" -Database Tracklane

  Connection (first match wins):
    1. $env:TRACKLANE_CONNECTION_STRING   full ADO.NET connection string (use for SQL logins)
    2. -SqlServer / -Database parameters   Windows authentication (default: localhost / Tracklane)

  On first start the database and tables are created automatically. If ./data/db.json exists
  (the old file storage) it is imported, otherwise ./seed.json is loaded as sample data.
#>
param(
  [int]$Port = 3000,
  [switch]$NoBrowser,
  [string]$SqlServer = ($env:TRACKLANE_SQL_SERVER ?? 'localhost'),
  [string]$Database  = ($env:TRACKLANE_DATABASE ?? 'Tracklane')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data.SqlClient

$Root     = $PSScriptRoot
$Public   = [IO.Path]::GetFullPath((Join-Path $Root 'public')) + [IO.Path]::DirectorySeparatorChar
$SeedPath = Join-Path $Root 'seed.json'
$Legacy   = Join-Path $Root 'data\db.json'
$Tracked  = @('status', 'priority', 'assigneeId', 'projectId')   # issue fields that create activity entries
$MetaKeys = @('workspace', 'teamKey', 'currentUserId')

# JSON field name -> SQL column, per resource. id / createdAt / updatedAt are common to all.
$Schema = [ordered]@{
  members  = @{ Table = 'Members';  Cols = [ordered]@{ name = 'Name'; color = 'Color' } }
  labels   = @{ Table = 'Labels';   Cols = [ordered]@{ name = 'Name'; color = 'Color' } }
  projects = @{ Table = 'Projects'; Cols = [ordered]@{ name = 'Name'; description = 'Description'; status = 'Status'; leadId = 'LeadId'; targetDate = 'TargetDate'; color = 'Color' } }
  issues   = @{ Table = 'Issues';   Cols = [ordered]@{ number = 'Number'; title = 'Title'; description = 'Description'; status = 'Status'; priority = 'Priority'; assigneeId = 'AssigneeId'; projectId = 'ProjectId'; dueDate = 'DueDate'; creatorId = 'CreatorId' } }
  comments = @{ Table = 'Comments'; Cols = [ordered]@{ kind = 'Kind'; issueId = 'IssueId'; authorId = 'AuthorId'; body = 'Body'; field = 'Field'; from = 'FromValue'; to = 'ToValue' } }
}

$SchemaSql = @(
  @'
IF OBJECT_ID(N'dbo.Meta') IS NULL CREATE TABLE dbo.Meta (
  [Key]   nvarchar(50)  NOT NULL PRIMARY KEY,
  [Value] nvarchar(400) NULL)
'@,
  @'
IF OBJECT_ID(N'dbo.Members') IS NULL CREATE TABLE dbo.Members (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Name      nvarchar(200) NOT NULL,
  Color     nvarchar(20)  NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL)
'@,
  @'
IF OBJECT_ID(N'dbo.Labels') IS NULL CREATE TABLE dbo.Labels (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Name      nvarchar(100) NOT NULL,
  Color     nvarchar(20)  NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL)
'@,
  @'
IF OBJECT_ID(N'dbo.Projects') IS NULL CREATE TABLE dbo.Projects (
  Id          nvarchar(40)  NOT NULL PRIMARY KEY,
  Name        nvarchar(200) NOT NULL,
  Description nvarchar(max) NULL,
  Status      nvarchar(20)  NOT NULL CONSTRAINT DF_Projects_Status DEFAULT 'planned'
              CONSTRAINT CK_Projects_Status CHECK (Status IN ('planned','in_progress','paused','completed')),
  LeadId      nvarchar(40)  NULL CONSTRAINT FK_Projects_Lead REFERENCES dbo.Members(Id),
  TargetDate  date          NULL,
  Color       nvarchar(20)  NULL,
  CreatedAt   bigint        NOT NULL,
  UpdatedAt   bigint        NOT NULL)
'@,
  @'
IF OBJECT_ID(N'dbo.Issues') IS NULL CREATE TABLE dbo.Issues (
  Id          nvarchar(40)  NOT NULL PRIMARY KEY,
  Number      int           NOT NULL CONSTRAINT UQ_Issues_Number UNIQUE,
  Title       nvarchar(500) NOT NULL,
  Description nvarchar(max) NULL,
  Status      nvarchar(20)  NOT NULL CONSTRAINT DF_Issues_Status DEFAULT 'todo'
              CONSTRAINT CK_Issues_Status CHECK (Status IN ('backlog','todo','in_progress','in_review','done','canceled')),
  Priority    tinyint       NOT NULL CONSTRAINT DF_Issues_Priority DEFAULT 0
              CONSTRAINT CK_Issues_Priority CHECK (Priority BETWEEN 0 AND 4),
  AssigneeId  nvarchar(40)  NULL CONSTRAINT FK_Issues_Assignee REFERENCES dbo.Members(Id),
  ProjectId   nvarchar(40)  NULL CONSTRAINT FK_Issues_Project  REFERENCES dbo.Projects(Id),
  DueDate     date          NULL,
  CreatorId   nvarchar(40)  NULL CONSTRAINT FK_Issues_Creator  REFERENCES dbo.Members(Id),
  CreatedAt   bigint        NOT NULL,
  UpdatedAt   bigint        NOT NULL,
  INDEX IX_Issues_Status (Status),
  INDEX IX_Issues_Assignee (AssigneeId),
  INDEX IX_Issues_Project (ProjectId))
'@,
  @'
IF OBJECT_ID(N'dbo.IssueLabels') IS NULL CREATE TABLE dbo.IssueLabels (
  IssueId nvarchar(40) NOT NULL CONSTRAINT FK_IssueLabels_Issue REFERENCES dbo.Issues(Id) ON DELETE CASCADE,
  LabelId nvarchar(40) NOT NULL CONSTRAINT FK_IssueLabels_Label REFERENCES dbo.Labels(Id) ON DELETE CASCADE,
  CONSTRAINT PK_IssueLabels PRIMARY KEY (IssueId, LabelId))
'@,
  @'
IF OBJECT_ID(N'dbo.Comments') IS NULL CREATE TABLE dbo.Comments (
  Id        nvarchar(40)  NOT NULL PRIMARY KEY,
  Kind      nvarchar(20)  NOT NULL CONSTRAINT DF_Comments_Kind DEFAULT 'comment'
            CONSTRAINT CK_Comments_Kind CHECK (Kind IN ('comment','activity')),
  IssueId   nvarchar(40)  NOT NULL CONSTRAINT FK_Comments_Issue  REFERENCES dbo.Issues(Id) ON DELETE CASCADE,
  AuthorId  nvarchar(40)  NULL CONSTRAINT FK_Comments_Author REFERENCES dbo.Members(Id),
  Body      nvarchar(max) NULL,
  Field     nvarchar(40)  NULL,
  FromValue nvarchar(200) NULL,
  ToValue   nvarchar(200) NULL,
  CreatedAt bigint        NOT NULL,
  UpdatedAt bigint        NOT NULL,
  INDEX IX_Comments_Issue (IssueId))
'@
)

# ---------- database access ----------
$ConnStr = $env:TRACKLANE_CONNECTION_STRING
if (-not $ConnStr) {
  $ConnStr = "Server=$SqlServer;Database=$Database;Integrated Security=True;TrustServerCertificate=True;Application Name=Tracklane;Connect Timeout=10"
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
function Invoke-Sql([string]$Sql, [hashtable]$Params = @{}, [switch]$Scalar, [switch]$NonQuery) {
  $cmd = $script:conn.CreateCommand()
  $cmd.CommandText = $Sql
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
    [void]$c.ExecuteNonQuery()
  }
  finally { $m.Close() }
  Open-Db
  foreach ($stmt in $SchemaSql) { Invoke-Sql $stmt -NonQuery }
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
  if ($col -eq 'issues') { $o['labelIds'] = @() }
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
  return $s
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

function Invoke-Resource([string]$Method, [string]$col, [string]$id, $Body) {
  if (-not $Schema.Contains($col)) { return New-Result 404 @{ error = "Unknown resource '$col'" } }
  if ($null -eq $Body) { $Body = @{} }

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
      if (-not $item['creatorId']) { $item['creatorId'] = (Get-Meta)['currentUserId'] }
    }
    if ($col -eq 'comments') {
      if (-not $item['kind']) { $item['kind'] = 'comment' }
      if (-not $item['authorId']) { $item['authorId'] = (Get-Meta)['currentUserId'] }
    }
    if ($col -in @('members', 'labels', 'projects') -and [string]::IsNullOrWhiteSpace([string]$item['name'])) {
      return New-Result 400 @{ error = 'Name is required' }
    }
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

  if ($Method -eq 'PATCH') {
    $b = $Body
    # Conflict check (TRK-20): the client sends the updatedAt it last saw. If the
    # item has been saved since, refuse with 409 and return the current version so
    # the client can ask the user. Clients that don't send it keep last-write-wins.
    # (The listener handles one request at a time, so check-then-update can't race.)
    if ($b.Contains('baseUpdatedAt')) {
      $base = $b['baseUpdatedAt']; $b.Remove('baseUpdatedAt')
      if ($null -ne $base -and [int64]$base -ne [int64]$cur['updatedAt']) {
        return New-Result 409 @{ error = 'This was changed by someone else since you opened it.'; current = $cur }
      }
    }
    if ($col -eq 'issues' -and $b.Contains('title') -and [string]::IsNullOrWhiteSpace([string]$b['title'])) {
      return New-Result 400 @{ error = 'Title is required' }
    }
    $now = Get-Now
    Use-Tx {
      if ($col -eq 'issues') {
        $me = (Get-Meta)['currentUserId']
        foreach ($k in $Tracked) {
          if ($b.Contains($k) -and "$($cur[$k])" -ne "$($b[$k])") {
            Add-Item 'comments' @{ id = (New-Id 'c'); kind = 'activity'; issueId = $id; field = $k; from = $cur[$k]; to = $b[$k]; authorId = $me; createdAt = $now; updatedAt = $now }
          }
        }
      }
      Update-Item $col $id $b $now
    } | Out-Null
    return New-Result 200 (Get-Item $col $id)
  }

  if ($Method -eq 'DELETE') {
    if ($col -eq 'members' -and $id -eq (Get-Meta)['currentUserId']) {
      return New-Result 400 @{ error = "You can't remove the current user" }
    }
    Use-Tx {
      if ($col -eq 'projects') { Invoke-Sql 'UPDATE dbo.Issues SET ProjectId = NULL WHERE ProjectId = @Id' @{ Id = $id } -NonQuery }
      if ($col -eq 'members') {
        foreach ($sql in @(
            'UPDATE dbo.Issues SET AssigneeId = NULL WHERE AssigneeId = @Id',
            'UPDATE dbo.Issues SET CreatorId = NULL WHERE CreatorId = @Id',
            'UPDATE dbo.Projects SET LeadId = NULL WHERE LeadId = @Id',
            'UPDATE dbo.Comments SET AuthorId = NULL WHERE AuthorId = @Id')) {
          Invoke-Sql $sql @{ Id = $id } -NonQuery
        }
      }
      # Issue comments and label links are removed by ON DELETE CASCADE
      Invoke-Sql "DELETE FROM dbo.$($Schema[$col].Table) WHERE Id = @Id" @{ Id = $id } -NonQuery
    } | Out-Null
    return New-Result 204 $null
  }

  return New-Result 405 @{ error = 'Method not allowed' }
}

# ---------- API ----------
#   GET    /api/health           database connection info
#   GET    /api/state            whole workspace
#   PATCH  /api/meta             workspace settings
#   GET    /api/{collection}
#   POST   /api/{collection}
#   GET    /api/{collection}/{id}
#   PATCH  /api/{collection}/{id}
#   DELETE /api/{collection}/{id}
function Invoke-Api($ctx, [string[]]$parts) {
  $req = $ctx.Request
  $method = $req.HttpMethod

  if ($parts.Count -eq 2 -and $parts[1] -eq 'health') {
    return Send-Json $ctx 200 ([ordered]@{
        ok = $true; engine = 'SQL Server'; version = $script:conn.ServerVersion
        server = $script:conn.DataSource; database = $script:conn.Database
      })
  }
  if ($parts.Count -eq 2 -and $parts[1] -eq 'state' -and $method -eq 'GET') {
    return Send-Json $ctx 200 (Get-State)
  }
  if ($parts.Count -eq 2 -and $parts[1] -eq 'meta' -and $method -eq 'PATCH') {
    $b = Read-Body $req
    Use-Tx { foreach ($k in @($b.Keys)) { if ($k -in $MetaKeys) { Set-Meta $k $b[$k] } } } | Out-Null
    return Send-Json $ctx 200 (Get-Meta)
  }
  if ($parts.Count -gt 3) { return Send-Json $ctx 404 @{ error = 'Not found' } }

  $body = if ($method -in 'POST', 'PATCH') { Read-Body $req }
  $r = Invoke-Resource $method $parts[1] $(if ($parts.Count -eq 3) { $parts[2] }) $body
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
  Write-Host '  or point Tracklane at another instance:  pwsh -File server.ps1 -SqlServer ".\SQLEXPRESS"'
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
Write-Host "  Tracklane is running at $url" -ForegroundColor Green
Write-Host "  Database: SQL Server $($script:conn.DataSource) / $($script:conn.Database)"
Write-Host '  Press Ctrl+C to stop.'
Write-Host ''
if (-not $NoBrowser) { Start-Process $url }

try {
  while ($listener.IsListening) {
    $task = $listener.GetContextAsync()
    while (-not $task.AsyncWaitHandle.WaitOne(250)) { }   # poll so Ctrl+C works
    $ctx = $task.GetAwaiter().GetResult()
    $path = $ctx.Request.Url.AbsolutePath
    try {
      $parts = @($path.Trim('/').Split('/') | Where-Object { $_ })
      if ($parts.Count -ge 1 -and $parts[0] -eq 'api') {
        try { Confirm-Db }
        catch { Send-Json $ctx 503 @{ error = "Database unavailable: $($_.Exception.Message)" }; continue }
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
}
finally {
  $listener.Stop()
  $listener.Close()
  if ($script:conn) { $script:conn.Dispose() }
}
