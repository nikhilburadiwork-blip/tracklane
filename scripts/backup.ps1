<#
.SYNOPSIS
  Back up Ticker's database (named Tracklane) to a .bak file, verify it, and keep the newest copies.

.EXAMPLE
  pwsh -File scripts\backup.ps1
  pwsh -File scripts\backup.ps1 -Keep 30 -CopyTo "D:\Backups\Tracklane"

.NOTES
  Runs the backup with Windows authentication. The SQL Server service account
  (NT Service\MSSQLSERVER) writes the file, so -Folder must be a folder that
  account can write to. The default, under C:\Users\Public\Documents, works
  without changing any permissions.
  Register a nightly run with scripts\register-backup-task.ps1.
#>
param(
  [string]$SqlServer = ($env:TRACKLANE_SQL_SERVER ?? 'localhost'),
  [string]$Database  = ($env:TRACKLANE_DATABASE ?? 'Tracklane'),
  [string]$Folder    = 'C:\Users\Public\Documents\Tracklane Backups',
  [ValidateRange(1, 365)][int]$Keep = 14,
  [string]$CopyTo    # optional second location, e.g. another drive or a synced folder
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data.SqlClient

$log = Join-Path $Folder 'backup.log'
function Write-Log([string]$Message) {
  $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
  Write-Host $line
  try { Add-Content -Path $log -Value $line } catch { }
}

function Invoke-Sql([System.Data.SqlClient.SqlConnection]$Conn, [string]$Sql, [hashtable]$Params = @{}) {
  $cmd = $Conn.CreateCommand()
  $cmd.CommandText = $Sql
  $cmd.CommandTimeout = 0          # backups can take longer than the 30 s default
  foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue("@$k", $Params[$k]) }
  [void]$cmd.ExecuteNonQuery()
}

try {
  New-Item -ItemType Directory -Force -Path $Folder | Out-Null

  $file = Join-Path $Folder ('{0}_{1:yyyyMMdd_HHmmss}.bak' -f $Database, (Get-Date))
  $connStr = $env:TRACKLANE_CONNECTION_STRING ??
    "Server=$SqlServer;Database=master;Integrated Security=True;TrustServerCertificate=True;Application Name=Ticker Backup;Connect Timeout=15"

  $conn = [System.Data.SqlClient.SqlConnection]::new($connStr)
  $conn.Open()
  try {
    # BACKUP doesn't accept a parameter for the database name, so quote it safely.
    $db = '[' + $Database.Replace(']', ']]') + ']'
    Invoke-Sql $conn "BACKUP DATABASE $db TO DISK = @file WITH INIT, CHECKSUM, NAME = @name" @{
      file = $file; name = "$Database full backup"
    }
    Invoke-Sql $conn 'RESTORE VERIFYONLY FROM DISK = @file WITH CHECKSUM' @{ file = $file }
  } finally { $conn.Dispose() }

  $size = (Get-Item $file).Length / 1MB
  Write-Log ('OK     {0} ({1:N1} MB, verified)' -f $file, $size)

  if ($CopyTo) {
    New-Item -ItemType Directory -Force -Path $CopyTo | Out-Null
    Copy-Item $file -Destination $CopyTo -Force
    Write-Log "COPY   $CopyTo"
  }

  # Keep only the newest $Keep backups in each location.
  foreach ($dir in @($Folder, $CopyTo) | Where-Object { $_ }) {
    Get-ChildItem -Path $dir -Filter "${Database}_*.bak" |
      Sort-Object LastWriteTime -Descending |
      Select-Object -Skip $Keep |
      ForEach-Object { Remove-Item $_.FullName -Force; Write-Log "PRUNE  $($_.FullName)" }
  }
  exit 0
}
catch {
  $e = $_.Exception
  while ($e.InnerException) { $e = $e.InnerException }
  Write-Log "FAILED $($e.Message)"
  exit 1
}
