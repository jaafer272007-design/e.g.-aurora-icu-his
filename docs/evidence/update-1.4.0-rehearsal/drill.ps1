# The rehearsal: 1.3.0 running with data -> drilled 1.4.0 update (writes
# attempted in the held window) -> rollback checked -> the real 1.4.0 update.
$ErrorActionPreference = 'Stop'
$R     = $PSScriptRoot
$inst  = Join-Path $R 'install'
$api   = 'http://127.0.0.1:18096'
$pgBin = 'C:\Program Files\PostgreSQL\18\bin'
$repo  = 'E:\ICU\aurora-icu-his'
$oldSha = (git -C $repo rev-parse 2c92e91).Trim()
$newSha = (git -C $repo rev-parse HEAD).Trim()
$script:fails = 0
function Check([string]$what, $expected, $actual) {
  if ("$expected" -eq "$actual") { Write-Host "  ok    $what  (= $actual)" }
  else { $script:fails++; Write-Host "  FAIL  $what  expected [$expected] got [$actual]" }
}
# SQL goes through a FILE: Windows PowerShell strips embedded double quotes from
# native arguments, so "MigrationId" would arrive unquoted.
function Sql([string]$q) {
  $f = Join-Path $R 'q.sql'; Set-Content -Encoding ascii -Path $f -Value $q
  (& "$pgBin\psql.exe" -w -h 127.0.0.1 -p 55432 -U aurora -d aurora_drill -tA -f $f | Out-String).Trim()
}
function Api([string]$method, [string]$path, [string]$token, $body) {
  $req = [Net.HttpWebRequest]::Create("$api$path"); $req.Method = $method; $req.Timeout = 10000
  if ($token) { $req.Headers.Add('Authorization', "Bearer $token") }
  if ($null -ne $body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Compress)); $req.ContentType = 'application/json'
    $s = $req.GetRequestStream(); $s.Write($bytes, 0, $bytes.Length); $s.Close()
  }
  try { $resp = $req.GetResponse() } catch [Net.WebException] { $resp = $_.Exception.Response; if (-not $resp) { return @{ code = 0; body = '' } } }
  $rd = New-Object IO.StreamReader($resp.GetResponseStream()); $text = $rd.ReadToEnd(); $rd.Close()
  $out = @{ code = [int]$resp.StatusCode; body = $text; retryAfter = $resp.Headers['Retry-After'] }; $resp.Close(); return $out
}
function Health { try { Invoke-RestMethod "$api/healthz" -TimeoutSec 2 } catch { $null } }
function Wait-Healthy([string]$sha) { for ($i = 0; $i -lt 90; $i++) { $h = Health; if ($h -and $h.build -eq $sha) { return $h }; Start-Sleep 1 }; throw "no healthz for $sha" }
function Run-Updater([switch]$Drill) {
  $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',"`"$R\run-updater.ps1`"")
  if ($Drill) { $argList += @('-Drill','-HoldSec','25') }
  $p = Start-Process powershell.exe -ArgumentList $argList -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput "$R\updater-$(if ($Drill) {'drill'} else {'real'}).out" -RedirectStandardError "$R\updater-$(if ($Drill) {'drill'} else {'real'}).err"
  $null = $p.Handle   # Windows PowerShell 5.1 reports no ExitCode unless the handle is taken while the process runs
  return $p
}

# ---- 0. the shim functions in THIS process too (to start/stop the old build) ----
. "$R\run-updater-shims.ps1"

Write-Host '== 1. 1.3.0 running, with data =='
Start-Service AuroraServer
$h = Wait-Healthy $oldSha
Check '1.3.0 serving (old build stamp)' $oldSha $h.build
$login = Api POST '/api/auth/login' $null @{ username = 'admin'; password = 'Drill-Boot-7Qx-2026' }
$ct = ($login.body | ConvertFrom-Json).changeToken
$adm = ((Api POST '/api/auth/change-password' $null @{ token = $ct; newPassword = 'Drill-Adm-9x-2026' }).body | ConvertFrom-Json).token
$resp = Api POST '/api/icu/users' $adm @{ username = 'drill.office'; name = 'Drill Office'; roles = @('Hospital Administrator'); initialPassword = 'Drill-Off-9xTmp' }
Check 'office account created on 1.3.0' 200 $resp.code
$ct = ((Api POST '/api/auth/login' $null @{ username = 'drill.office'; password = 'Drill-Off-9xTmp' }).body | ConvertFrom-Json).changeToken
$off = ((Api POST '/api/auth/change-password' $null @{ token = $ct; newPassword = 'Drill-Off-9x-2026' }).body | ConvertFrom-Json).token
$resp = Api POST '/api/icu/adt/beds' $off @{ bedId = 'DRILL-PRE'; area = 'Pod A'; seq = 9301 }
Check 'a record saved on 1.3.0 before the update (bed DRILL-PRE)' 200 $resp.code
$oldHead = Sql 'select "MigrationId" from "__EFMigrationsHistory" order by 1 desc limit 1'
Write-Host "  db head before: $oldHead"
Stop-Service AuroraServer -Force   # hand the process over to the updater's own shims
Start-Service AuroraServer; [void](Wait-Healthy $oldSha)

Write-Host '== 2. the DRILL: real package, held window, forced rollback =='
$u = Run-Updater -Drill
$seen = $null
for ($i = 0; $i -lt 300 -and -not $u.HasExited; $i++) {
  $h = Health
  if ($h -and $h.build -eq $newSha -and $h.writesPaused -eq $true) { $seen = $h; break }
  Start-Sleep -Milliseconds 500
}
if (-not $seen) { $script:fails++; Write-Host '  FAIL  never saw the new build serving with writesPaused=true' }
else {
  Check 'held window: NEW build serving' $newSha $seen.build
  Check 'held window: healthz writesPaused' 'True' $seen.writesPaused
  $w = Api POST '/api/icu/adt/beds' $off @{ bedId = 'DRILL-WINDOW'; area = 'Pod A'; seq = 9302 }
  Check 'held window: a save is refused' 503 $w.code
  Check 'held window: Retry-After sent' '30' $w.retryAfter
  Write-Host "  refusal text: $(($w.body | ConvertFrom-Json).error)"
  $g = Api GET '/api/icu/adt/beds' $off $null
  Check 'held window: reading still works' 200 $g.code
  $c = Api POST '/api/auth/login' $null @{ username = 'drill.office'; password = 'Drill-Off-9x-2026' }
  Check 'held window: sign-in refused too' 503 $c.code
  Check 'held window: the refused bed is not in the database' 0 (Sql "select count(*) from ""Beds"" where ""BedId"" = 'DRILL-WINDOW'")
  Check 'held window: the migration HAS run on the new build' 'True' ((Sql 'select "MigrationId" from "__EFMigrationsHistory" order by 1 desc limit 1') -ne $oldHead)
}
$u.WaitForExit()
Check 'drill exit code (3 = failed and rolled back)' 3 $u.ExitCode
$h = Wait-Healthy $oldSha
Check 'after the drill: 1.3.0 serving again' $oldSha $h.build
Check 'after the drill: DB migration head restored' $oldHead (Sql 'select "MigrationId" from "__EFMigrationsHistory" order by 1 desc limit 1')
Check 'after the drill: the pre-update record survived' 1 (Sql "select count(*) from ""Beds"" where ""BedId"" = 'DRILL-PRE'")
Check 'after the drill: nothing from the window exists' 0 (Sql "select count(*) from ""Beds"" where ""BedId"" = 'DRILL-WINDOW'")
Check 'after the drill: server.prev moved back' 'False' (Test-Path "$inst\server.prev")
Check 'after the drill: no pause file left in the live build' 'False' (Test-Path "$inst\server\update-validation.pause")
Check 'after the drill: update-state.json phase' 'rolled-back' ((Get-Content -Raw "$inst\update-state.json" | ConvertFrom-Json).phase)
$resp = Api POST '/api/icu/adt/beds' $off @{ bedId = 'DRILL-OLD-OK'; area = 'Pod A'; seq = 9303 }
Check 'after the drill: saving works on 1.3.0' 200 $resp.code

Write-Host '== 3. the REAL update (no drill) =='
$u = Run-Updater
$u.WaitForExit()
Check 'update exit code (0 = applied)' 0 $u.ExitCode
$h = Health
Check 'after the update: 1.4.0 serving' $newSha $h.build
Check 'after the update: changes no longer paused' 'False' $h.writesPaused
Check 'after the update: pause file removed' 'False' (Test-Path "$inst\server\update-validation.pause")
Check 'after the update: DB at the new migration head' '20261015232419_AddOrderNursingSchedule' (Sql 'select "MigrationId" from "__EFMigrationsHistory" order by 1 desc limit 1')
Check 'after the update: earlier records survived the migration' 2 (Sql "select count(*) from ""Beds"" where ""BedId"" in ('DRILL-PRE','DRILL-OLD-OK')")
$resp = Api POST '/api/icu/adt/beds' $off @{ bedId = 'DRILL-POST'; area = 'Pod A'; seq = 9304 }
Check 'after the update: saving works on 1.4.0' 200 $resp.code
Check 'after the update: update-state.json phase' 'complete' ((Get-Content -Raw "$inst\update-state.json" | ConvertFrom-Json).phase)

Stop-Service AuroraServer -Force
Write-Host ''
Write-Host "RESULT: $script:fails failure(s)"
exit $script:fails
