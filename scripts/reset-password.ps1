<#
.SYNOPSIS
  Set a temporary password for a Tracklane account, e.g. when the only admin is locked out.

.DESCRIPTION
  Connects to SQL Server with your Windows account (so only people who can already change
  the database can use it), asks for a temporary password without echoing it, stores it as a
  PBKDF2 hash, and signs that account out everywhere. The person must choose a new password
  the next time they sign in.

.EXAMPLE
  pwsh -File scripts\reset-password.ps1 -Username alex
  pwsh -File scripts\reset-password.ps1 -Username alex -SqlServer ".\SQLEXPRESS"
  pwsh -File scripts\reset-password.ps1 -List                # show accounts and roles
#>
param(
  [string]$Username,
  [switch]$List,
  [securestring]$Password,          # optional, for automation; otherwise you are asked to type it
  [string]$SqlServer = ($env:TRACKLANE_SQL_SERVER ?? 'localhost'),
  [string]$Database  = ($env:TRACKLANE_DATABASE ?? 'Tracklane')
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Data.SqlClient

$cs = $env:TRACKLANE_CONNECTION_STRING
if (-not $cs) { $cs = "Server=$SqlServer;Database=$Database;Integrated Security=True;TrustServerCertificate=True;Application Name=Tracklane reset-password" }
$conn = [System.Data.SqlClient.SqlConnection]::new($cs)
$conn.Open()
try {
  if ($List -or -not $Username) {
    $cmd = $conn.CreateCommand()
    $cmd.CommandText = "SELECT Name, ISNULL(Username, '-') AS Username, Role, CASE WHEN Active = 1 THEN 'yes' ELSE 'no' END AS Active, CASE WHEN PasswordHash IS NULL THEN 'no' ELSE 'yes' END AS HasPassword FROM dbo.Members ORDER BY Role, Name"
    $r = $cmd.ExecuteReader()
    $rows = while ($r.Read()) { [pscustomobject]@{ Name = $r['Name']; Username = $r['Username']; Role = $r['Role']; Active = $r['Active']; HasPassword = $r['HasPassword'] } }
    $r.Close()
    $rows | Format-Table -AutoSize | Out-String | Write-Host
    if (-not $Username) { Write-Host 'Run again with -Username <name> to reset a password.'; return }
  }

  $Username = $Username.Trim().ToLower()
  $find = $conn.CreateCommand()
  $find.CommandText = 'SELECT Id, Name FROM dbo.Members WHERE Username = @U'
  [void]$find.Parameters.AddWithValue('@U', $Username)
  $r = $find.ExecuteReader()
  if (-not $r.Read()) { $r.Close(); throw "No account with username '$Username'. Use -List to see accounts." }
  $id = $r['Id']; $name = $r['Name']; $r.Close()

  if ($Password) { $pw = [Net.NetworkCredential]::new('', $Password).Password }
  else {
    $p1 = Read-Host "Temporary password for $name ($Username)" -AsSecureString
    $p2 = Read-Host 'Repeat it' -AsSecureString
    $pw  = [Net.NetworkCredential]::new('', $p1).Password
    if ($pw -ne [Net.NetworkCredential]::new('', $p2).Password) { throw "The two passwords don't match." }
  }
  if ($pw.Length -lt 8) { throw 'Password must be at least 8 characters.' }

  # Same scheme as server.ps1: PBKDF2-SHA256, 16-byte salt, 210 000 iterations, 32-byte hash
  $iter = 210000
  $salt = [Security.Cryptography.RandomNumberGenerator]::GetBytes(16)
  $hash = [Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2($pw, $salt, $iter, [Security.Cryptography.HashAlgorithmName]::SHA256, 32)

  $tx = $conn.BeginTransaction()
  $upd = $conn.CreateCommand(); $upd.Transaction = $tx
  $upd.CommandText = 'UPDATE dbo.Members SET PasswordHash = @H, PasswordSalt = @S, PasswordIterations = @N, MustChangePassword = 1, Active = 1 WHERE Id = @Id; DELETE FROM dbo.Sessions WHERE MemberId = @Id;'
  [void]$upd.Parameters.Add('@H', [Data.SqlDbType]::VarBinary, 64); $upd.Parameters['@H'].Value = $hash
  [void]$upd.Parameters.Add('@S', [Data.SqlDbType]::VarBinary, 32); $upd.Parameters['@S'].Value = $salt
  [void]$upd.Parameters.AddWithValue('@N', $iter)
  [void]$upd.Parameters.AddWithValue('@Id', $id)
  [void]$upd.ExecuteNonQuery()
  $tx.Commit()
  Write-Host "Done. $name can sign in as '$Username' with the temporary password and will be asked to choose a new one." -ForegroundColor Green
}
finally { $conn.Close() }
