# The three Windows-service cmdlets, replaced by functions that start/stop the
# rehearsal install's exe as a plain process (no administrator rights here).
# Started through ShellExecute (cmd /c ... > log) so the server inherits NO
# handles from whoever called Start-Service - a redirected Start-Process makes
# the child inherit the caller's stdout pipe and holds it open after exit.
$global:RehearsalRoot = $PSScriptRoot
$global:RehearsalInst = Join-Path $PSScriptRoot 'install'
# The updater locks aurora.env to SYSTEM + Administrators - right on a server,
# where it runs elevated and the service runs as SYSTEM. This rehearsal runs as
# an ordinary user, so the same call also keeps the current user on the file.
function global:icacls.exe {
  & "$env:SystemRoot\System32\icacls.exe" @args
  $rc = $LASTEXITCODE
  & "$env:SystemRoot\System32\icacls.exe" $args[0] /grant "$($env:USERNAME):F" | Out-Null
  $global:LASTEXITCODE = $rc
}
function global:Get-Service { if ($args -contains 'AuroraServer') { [pscustomobject]@{ Name = 'AuroraServer'; Status = 'Running' } } }
function global:Start-Service {
  $srv = Join-Path $global:RehearsalInst 'server'
  $log = Join-Path $global:RehearsalRoot ("srv-" + (Get-Date -Format 'HHmmssfff') + ".log")
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = 'cmd.exe'
  $psi.Arguments = '/c ""' + (Join-Path $srv 'AuroraIcu.Api.exe') + '" > "' + $log + '" 2>&1"'
  $psi.WorkingDirectory = $srv
  $psi.UseShellExecute = $true
  $psi.WindowStyle = 'Hidden'
  $p = [Diagnostics.Process]::Start($psi)
  Set-Content -Path (Join-Path $global:RehearsalRoot 'server.pid') -Value $p.Id
  Write-Host "[shim] Start-Service -> cmd pid $($p.Id)"
}
function global:Stop-Service {
  $pf = Join-Path $global:RehearsalRoot 'server.pid'
  if (Test-Path $pf) {
    $id = [int](Get-Content $pf)
    if (Get-Process -Id $id -ErrorAction SilentlyContinue) {
      $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
      & taskkill.exe /PID $id /T /F 2>&1 | Out-Null
      $ErrorActionPreference = $prev
      for ($i = 0; $i -lt 60 -and (Get-Process -Id $id -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
      Write-Host "[shim] Stop-Service -> tree of pid $id stopped"
    }
    Remove-Item -Force $pf
  }
  # the exe must be gone before the updater moves its folder
  for ($i = 0; $i -lt 60 -and (Get-Process -Name 'AuroraIcu.Api' -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$($global:RehearsalInst)*" }); $i++) { Start-Sleep -Milliseconds 500 }
}
