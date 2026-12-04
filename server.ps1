<#
  Tracklane local server
  ----------------------
  A zero-dependency web server for the Tracklane issue tracker.
  Serves the app from ./public and a small JSON REST API backed by ./data/db.json.

  Run:   pwsh -File server.ps1            (opens http://localhost:3000 in your browser)
         pwsh -File server.ps1 -Port 4000 -NoBrowser
#>
param(
  [int]$Port = 3000,
  [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
$Root       = $PSScriptRoot
$Public     = [IO.Path]::GetFullPath((Join-Path $Root 'public')) + [IO.Path]::DirectorySeparatorChar
$DataDir    = Join-Path $Root 'data'
$DbPath     = Join-Path $DataDir 'db.json'
$SeedPath   = Join-Path $Root 'seed.json'
$Collections = @('issues', 'projects', 'comments', 'labels', 'members')
$Tracked     = @('status', 'priority', 'assigneeId', 'projectId')   # issue fields that create activity entries

# ---------- database ----------
if (-not (Test-Path $DbPath)) {
  New-Item -ItemType Directory -Force $DataDir | Out-Null
  Copy-Item $SeedPath $DbPath
}
$script:db = Get-Content $DbPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
foreach ($c in $Collections) { if ($null -eq $script:db[$c]) { $script:db[$c] = @() } }

function Get-Now { [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
function New-Id([string]$prefix) { $prefix + '_' + [guid]::NewGuid().ToString('N').Substring(0, 10) }

function Save-Db {
  $json = ConvertTo-Json -InputObject $script:db -Depth 32
  $tmp = "$DbPath.tmp"
  [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
  Move-Item -LiteralPath $tmp -Destination $DbPath -Force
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

# ---------- API ----------
#   GET    /api/state            whole database
#   PATCH  /api/meta             workspace settings
#   GET    /api/{collection}
#   POST   /api/{collection}
#   GET    /api/{collection}/{id}
#   PATCH  /api/{collection}/{id}
#   DELETE /api/{collection}/{id}
function Invoke-Api($ctx, [string[]]$parts) {
  $req = $ctx.Request
  $method = $req.HttpMethod

  if ($parts.Count -eq 2 -and $parts[1] -eq 'state' -and $method -eq 'GET') {
    return Send-Json $ctx 200 $script:db
  }
  if ($parts.Count -eq 2 -and $parts[1] -eq 'meta' -and $method -eq 'PATCH') {
    $body = Read-Body $req
    foreach ($k in @($body.Keys)) { if ($k -ne 'nextIssueNumber') { $script:db.meta[$k] = $body[$k] } }
    Save-Db
    return Send-Json $ctx 200 $script:db.meta
  }

  $col = $parts[1]
  if ($Collections -notcontains $col) { return Send-Json $ctx 404 @{ error = "Unknown resource '$col'" } }

  if ($parts.Count -eq 2) {
    if ($method -eq 'GET') { return Send-Json $ctx 200 @($script:db[$col]) }
    if ($method -eq 'POST') {
      $item = Read-Body $req
      $t = Get-Now
      $item['id'] = New-Id $col.Substring(0, 1)
      $item['createdAt'] = $t
      $item['updatedAt'] = $t
      if ($col -eq 'issues') {
        if (-not $item['title']) { return Send-Json $ctx 400 @{ error = 'Title is required' } }
        $item['number'] = [int64]$script:db.meta.nextIssueNumber
        $script:db.meta.nextIssueNumber = $item['number'] + 1
        if ($null -eq $item['labelIds']) { $item['labelIds'] = @() }
        if (-not $item['creatorId']) { $item['creatorId'] = $script:db.meta.currentUserId }
      }
      if ($col -eq 'comments' -and -not $item['authorId']) { $item['authorId'] = $script:db.meta.currentUserId }
      $script:db[$col] = @($script:db[$col]) + $item
      Save-Db
      return Send-Json $ctx 201 $item
    }
    return Send-Json $ctx 405 @{ error = 'Method not allowed' }
  }

  $id = $parts[2]
  $list = @($script:db[$col])
  $item = $list | Where-Object { $_['id'] -eq $id } | Select-Object -First 1
  if (-not $item) { return Send-Json $ctx 404 @{ error = 'Not found' } }

  if ($method -eq 'GET') { return Send-Json $ctx 200 $item }

  if ($method -eq 'PATCH') {
    $body = Read-Body $req
    $t = Get-Now
    foreach ($k in @($body.Keys)) {
      if ($k -in @('id', 'number', 'createdAt')) { continue }
      $old = $item[$k]; $new = $body[$k]
      if ($col -eq 'issues' -and $Tracked -contains $k -and "$old" -ne "$new") {
        $script:db.comments = @($script:db.comments) + @{
          id = (New-Id 'c'); kind = 'activity'; issueId = $id; field = $k; from = $old; to = $new
          authorId = $script:db.meta.currentUserId; createdAt = $t; updatedAt = $t
        }
      }
      $item[$k] = $new
    }
    $item['updatedAt'] = $t
    Save-Db
    return Send-Json $ctx 200 $item
  }

  if ($method -eq 'DELETE') {
    $script:db[$col] = @($list | Where-Object { $_['id'] -ne $id })
    if ($col -eq 'issues')   { $script:db.comments = @($script:db.comments | Where-Object { $_['issueId'] -ne $id }) }
    if ($col -eq 'projects') { foreach ($i in $script:db.issues) { if ($i['projectId'] -eq $id) { $i['projectId'] = $null } } }
    if ($col -eq 'members')  { foreach ($i in $script:db.issues) { if ($i['assigneeId'] -eq $id) { $i['assigneeId'] = $null } } }
    if ($col -eq 'labels')   {
      foreach ($i in $script:db.issues) { if ($i['labelIds']) { $i['labelIds'] = @($i['labelIds'] | Where-Object { $_ -ne $id }) } }
    }
    Save-Db
    return Send-Bytes $ctx 204 ([byte[]]@()) $null
  }

  return Send-Json $ctx 405 @{ error = 'Method not allowed' }
}

# ---------- main loop ----------
$listener = [Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() }
catch {
  Write-Host "Could not start on port ${Port}: $($_.Exception.Message)" -ForegroundColor Red
  Write-Host "Try another port:  pwsh -File server.ps1 -Port 4000"
  exit 1
}

$url = "http://localhost:$Port/"
Write-Host ''
Write-Host "  Tracklane is running at $url" -ForegroundColor Green
Write-Host "  Data file: $DbPath"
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
      if ($parts.Count -ge 1 -and $parts[0] -eq 'api') { Invoke-Api $ctx $parts }
      else { Send-Static $ctx $path }
    }
    catch {
      Write-Host "  ! $($ctx.Request.HttpMethod) $path -> $($_.Exception.Message)" -ForegroundColor Yellow
      try { Send-Json $ctx 500 @{ error = $_.Exception.Message } } catch { }
    }
  }
}
finally {
  $listener.Stop()
  $listener.Close()
}
