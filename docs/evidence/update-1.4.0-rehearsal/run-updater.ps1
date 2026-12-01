# Runs the REAL aurora-update.ps1 from the staged package, with the service
# cmdlets shimmed (run-updater-shims.ps1).
param([switch]$Drill, [int]$HoldSec = 25)
. (Join-Path $PSScriptRoot 'run-updater-shims.ps1')
$pkg = Join-Path $PSScriptRoot 'pkg'
$a = @{ PackageDir = $pkg; InstallDir = $global:RehearsalInst; HealthTimeoutSec = 120 }
if ($Drill) { $a.DrillFailHealth = $true; $a.DrillHoldSec = $HoldSec }
& (Join-Path $pkg 'aurora-update.ps1') @a
exit $LASTEXITCODE
