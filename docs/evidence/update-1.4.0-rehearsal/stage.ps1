# Rehearsal staging: an install-shaped folder running the REAL 1.3.0 build
# (2c92e91) against a scratch database, and an update package built the way
# build.ps1 -UpdateOnly stages one (server\ + version.json + SHA256SUMS +
# aurora-update.ps1) from the committed branch head. Windows PowerShell 5.1.
$ErrorActionPreference = 'Stop'
$R     = $PSScriptRoot
$repo  = 'E:\ICU\aurora-icu-his'
$pgBin = 'C:\Program Files\PostgreSQL\18\bin'
$inst  = Join-Path $R 'install'
$pkg   = Join-Path $R 'pkg'

$oldSha = (git -C $repo rev-parse 2c92e91).Trim()
$newSha = (git -C $repo rev-parse HEAD).Trim()
Write-Host "old $oldSha  new $newSha"

# ---- sources + publishes ----
$oldSrc = Join-Path $R 'old-src'
if (-not (Test-Path $oldSrc)) {
  New-Item -ItemType Directory -Force $oldSrc | Out-Null
  git -C $repo archive --format=tar -o (Join-Path $R 'old.tar') 2c92e91 server installer/aurora-provision.ps1
  tar -xf (Join-Path $R 'old.tar') -C $oldSrc
  Remove-Item (Join-Path $R 'old.tar')
}
dotnet publish (Join-Path $oldSrc 'server\AuroraIcu.Api.csproj') -c Release -o (Join-Path $inst 'server') `
  -p:Version=1.3.0 "-p:SourceRevisionId=$oldSha" --nologo -v q
if ($LASTEXITCODE -ne 0) { throw 'old publish failed' }
dotnet publish (Join-Path $repo 'server\AuroraIcu.Api.csproj') -c Release -o (Join-Path $pkg 'server') `
  -p:Version=1.4.0 "-p:SourceRevisionId=$newSha" --nologo -v q
if ($LASTEXITCODE -ne 0) { throw 'new publish failed' }

function Get-MigHead([string]$dir) {
  Get-ChildItem $dir -Filter '*.cs' | Where-Object { $_.Name -notmatch '\.Designer\.cs$' -and $_.Name -notmatch 'ModelSnapshot\.cs$' } |
    ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.Name) } | Sort-Object | Select-Object -Last 1
}
$required = @('APP_ENV','BACKUP_DIR','BACKUP_KEY_FILE','BACKUP_SCHEDULE','CORS_ORIGINS','DATABASE_URL','FORMULARY_SEED','JWT_SECRET','PG_BIN','PORT')
function Write-VersionJson([string]$path, [string]$ver, [string]$sha, [string]$mig) {
  [ordered]@{ schema='aurora-app-version/1'; version=$ver; major=[int]$ver.Split('.')[0]; commit=$sha
    migrationHead=$mig; environment='production'; requiredEnvKeys=$required
    builtAt=(Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") } |
    ConvertTo-Json | Set-Content -Encoding ascii $path
}
$oldMig = Get-MigHead (Join-Path $oldSrc 'server\Core\Persistence\Migrations')
$newMig = Get-MigHead (Join-Path $repo 'server\Core\Persistence\Migrations')
Write-VersionJson (Join-Path $inst 'server\version.json') '1.3.0' $oldSha $oldMig
Write-VersionJson (Join-Path $pkg 'server\version.json') '1.4.0' $newSha $newMig
Write-Host "migration heads: old $oldMig  new $newMig"

# ---- package: SHA256SUMS + the updater, as build.ps1 stages them ----
$pkgFull = (Resolve-Path $pkg).ProviderPath.TrimEnd('\')
Push-Location $pkg
try {
  Get-ChildItem -Recurse -File 'server' | ForEach-Object {
    "$((Get-FileHash -Algorithm SHA256 -Path $_.FullName).Hash.ToLowerInvariant())  $($_.FullName.Substring($pkgFull.Length + 1))"
  } | Set-Content -Encoding ascii (Join-Path $pkg 'SHA256SUMS')
} finally { Pop-Location }
Copy-Item -Force (Join-Path $repo 'installer\aurora-update.ps1') (Join-Path $pkg 'aurora-update.ps1')

# ---- install layout: pgsql\bin junction, aurora.env, backups, key ----
$pgsql = Join-Path $inst 'pgsql'
New-Item -ItemType Directory -Force $pgsql | Out-Null
if (-not (Test-Path (Join-Path $pgsql 'bin'))) { New-Item -ItemType Junction -Path (Join-Path $pgsql 'bin') -Target $pgBin | Out-Null }
New-Item -ItemType Directory -Force (Join-Path $R 'backups') | Out-Null
$jwt = -join ((1..48) | ForEach-Object { '{0:x}' -f (Get-Random -Maximum 16) })
@(
  'APP_ENV=production'
  'PORT=18096'
  'Kestrel__Endpoints__Local__Url=http://127.0.0.1:18096'
  'DATABASE_URL=postgres://aurora:unused@127.0.0.1:55432/aurora_drill'
  "JWT_SECRET=$jwt"
  'CORS_ORIGINS=https://hospital.aurora.example'
  'FORMULARY_SEED=starter'
  'ADMIN_BOOTSTRAP_PASSWORD=Drill-Boot-7Qx-2026'
  "BACKUP_DIR=$(Join-Path $R 'backups')"
  "BACKUP_KEY_FILE=$(Join-Path $R 'backup.key')"
  'BACKUP_SCHEDULE=daily 02:00'
  "PG_BIN=$pgBin"
  'AI_PROVIDER=none'
  'AURORA_EDITION=icu'
) | Set-Content -Encoding ascii (Join-Path $inst 'server\aurora.env')

# ---- scratch database ----
& "$pgBin\dropdb.exe" -w -h 127.0.0.1 -p 55432 -U aurora --if-exists aurora_drill
& "$pgBin\createdb.exe" -w -h 127.0.0.1 -p 55432 -U aurora aurora_drill
if ($LASTEXITCODE -ne 0) { throw 'createdb failed' }
if (-not (Test-Path (Join-Path $R 'backup.key'))) {
  & (Join-Path $inst 'server\AuroraIcu.Api.exe') init-key
  if ($LASTEXITCODE -ne 0) { throw 'init-key failed' }
}
Write-Host 'STAGED'
