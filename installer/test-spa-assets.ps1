<#
  Tests for installer\spa-assets.ps1 - the app page's own files must ship
  where index.html loads them from - and for build.ps1's use of it.

  Runs under Windows PowerShell 5.1 in CI (the installer-powershell job), the
  engine build.ps1 runs on. Works only in a temp folder it removes afterwards.

  The defect this guards (update 1.4.0, 2026-12-10): build.ps1 copied dist\*
  into a server\wwwroot that did not exist yet, PowerShell flattened
  dist\assets into it, and the hospital got a blank page from a healthy server.

  Run:  powershell -ExecutionPolicy Bypass -File .\installer\test-spa-assets.ps1
#>
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'spa-assets.ps1')

$script:pass = 0
$script:fail = 0
function Assert([bool]$cond, [string]$what) {
  if ($cond) { $script:pass++; Write-Host "  ok   $what" }
  else { $script:fail++; Write-Host "  FAIL $what" -ForegroundColor Red }
}
function Section([string]$t) { Write-Host ""; Write-Host "== $t ==" -ForegroundColor Cyan }

# The shape Vite writes (the real 1.4.0 index.html, trimmed), plus the kinds of
# reference the check must ignore.
$viteIndex = @'
<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <link rel="icon" href="data:image/svg+xml,%3Csvg%3E%3C/svg%3E" />
    <title>AURORA ICU - Mission Control</title>
    <script src="/runtime-config.js"></script>
    <script type="module" crossorigin src="/assets/index-DuH8arCB.js"></script>
    <link rel="stylesheet" crossorigin href="/assets/index-DeGQCiX1.css">
  </head>
  <body><div id="root"></div></body>
</html>
'@

function New-Tree([string]$dir, [hashtable]$files) {
  foreach ($k in $files.Keys) {
    $p = Join-Path $dir $k
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $p) | Out-Null
    [IO.File]::WriteAllText($p, [string]$files[$k])
  }
}

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('aurora-spa-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
  # ------------------------------------------------------------ parsing ----
  Section 'Get-SpaAssetRefs'
  $refs = @(Get-SpaAssetRefs -Html $viteIndex)
  Assert ($refs.Count -eq 3) "the Vite page loads 3 local files (got $($refs.Count): $($refs -join ', '))"
  Assert ($refs -contains '/runtime-config.js') 'finds the runtime config script'
  Assert ($refs -contains '/assets/index-DuH8arCB.js') 'finds the module script under /assets'
  Assert ($refs -contains '/assets/index-DeGQCiX1.css') 'finds the stylesheet under /assets'
  Assert (-not ($refs | Where-Object { $_ -like 'data:*' })) 'ignores the data: icon'
  $other = @(Get-SpaAssetRefs -Html @'
<script src="https://cdn.example/x.js"></script>
<script src="//cdn.example/y.js"></script>
<script SRC='/a.js?v=2'></script>
<script src="/a.js"></script>
<link href="/b.css#top" rel="stylesheet">
'@)
  Assert ($other.Count -eq 2) "ignores absolute and protocol-relative URLs, de-duplicates (got $($other -join ', '))"
  Assert (($other -contains '/a.js') -and ($other -contains '/b.css')) 'drops query strings and fragments, any attribute case or quote style'
  Assert (@(Get-SpaAssetRefs -Html '').Count -eq 0) 'an empty page loads nothing'

  # ------------------------------------------------------------ layouts ----
  Section 'Get-SpaAssetProblems'
  $good = Join-Path $tmp 'good'
  New-Tree $good @{ 'index.html' = $viteIndex; 'runtime-config.js' = 'x'
                    'assets\index-DuH8arCB.js' = 'x'; 'assets\index-DeGQCiX1.css' = 'x' }
  Assert (@(Get-SpaAssetProblems -WwwRoot $good).Count -eq 0) 'the correct layout has no problems'

  # exactly what update 1.4.0 shipped: the assets one level up
  $flat = Join-Path $tmp 'flat'
  New-Tree $flat @{ 'index.html' = $viteIndex; 'runtime-config.js' = 'x'
                    'index-DuH8arCB.js' = 'x'; 'index-DeGQCiX1.css' = 'x' }
  $fp = @(Get-SpaAssetProblems -WwwRoot $flat)
  Assert ($fp.Count -eq 2) "the 1.4.0 flattened layout is refused with 2 problems (got $($fp.Count))"
  Assert (($fp -join ' ') -match '/assets/index-DuH8arCB\.js') 'the refusal names the missing script'
  Assert (($fp -join ' ') -match '/assets/index-DeGQCiX1\.css') 'the refusal names the missing stylesheet'

  $noIndex = Join-Path $tmp 'noindex'
  New-Tree $noIndex @{ 'assets\index-DuH8arCB.js' = 'x' }
  $np = @(Get-SpaAssetProblems -WwwRoot $noIndex)
  Assert (($np.Count -eq 1) -and ($np[0] -match 'index\.html is missing')) 'a wwwroot with no index.html is refused'

  $noScript = Join-Path $tmp 'noscript'
  New-Tree $noScript @{ 'index.html' = '<html><head><link rel="stylesheet" href="/s.css"></head></html>'; 's.css' = 'x' }
  Assert ((@(Get-SpaAssetProblems -WwwRoot $noScript) -join ' ') -match 'loads no local script') 'a page with no local script is refused, not passed vacuously'

  Section 'Assert-SpaAssets'
  $threw = $false; try { Assert-SpaAssets -WwwRoot $flat -Stage 'test' 6>$null } catch { $threw = $true }
  Assert $threw 'throws on the 1.4.0 layout (fails the build)'
  $threw = $false; try { Assert-SpaAssets -WwwRoot $good -Stage 'test' 6>$null } catch { $threw = $true }
  Assert (-not $threw) 'does not throw on the correct layout'

  # ------------------------------------------- the real cmdlet behaviour ---
  # The root cause, reproduced with the real Copy-Item on this engine: the OLD
  # build.ps1 sequence into a missing folder flattens; the NEW sequence (create
  # the folder first) does not. If the old sequence ever stops flattening, the
  # fix is still right - but this test says so, so the comment in build.ps1
  # can be revisited.
  Section 'Copy-Item into wwwroot, old sequence vs fixed sequence'
  $dist = Join-Path $tmp 'dist'
  New-Tree $dist @{ 'index.html' = $viteIndex; 'runtime-config.js' = 'x'
                    'assets\index-DuH8arCB.js' = 'x'; 'assets\index-DeGQCiX1.css' = 'x' }
  $oldDest = Join-Path $tmp 'old-wwwroot'          # does not exist, as on a fresh checkout
  Copy-Item -Recurse -Force (Join-Path $dist '*') $oldDest
  Assert (@(Get-SpaAssetProblems -WwwRoot $oldDest).Count -gt 0) 'the OLD sequence into a missing wwwroot produces a broken page, and the check catches it'
  $newDest = Join-Path $tmp 'new-wwwroot'
  Remove-Item -Recurse -Force $newDest -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path $newDest | Out-Null
  Copy-Item -Recurse -Force (Join-Path $dist '*') $newDest
  Assert (@(Get-SpaAssetProblems -WwwRoot $newDest).Count -eq 0) 'the FIXED sequence (create the folder, then copy) keeps assets\ intact'

  # ------------------------------------------------------- build.ps1 pins ---
  Section 'build.ps1 keeps the fix'
  $build = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'build.ps1'))
  Assert ($build -match "(?m)^\s*\.\s*\(Join-Path\s+\`$here\s+'spa-assets\.ps1'\)") 'build.ps1 dot-sources spa-assets.ps1'
  $mk = $build.IndexOf('New-Item -ItemType Directory -Force -Path $wwwroot')
  $cp = $build.IndexOf("Copy-Item -Recurse -Force (Join-Path `$root 'dist\*') `$wwwroot")
  Assert (($mk -ge 0) -and ($cp -gt $mk)) 'build.ps1 creates wwwroot BEFORE copying the frontend into it'
  Assert ($build -notmatch "server\\wwwroot\\assets'\)\s*-ErrorAction") 'the old remove-only-assets line is gone'
  $calls = [regex]::Matches($build, '(?m)^[ \t]*Assert-SpaAssets[ \t]+-WwwRoot[ \t]+(.+)$')
  $targets = @($calls | ForEach-Object { $_.Groups[1].Value })
  Assert (@($targets | Where-Object { $_ -match '^\$wwwroot\s' }).Count -eq 1) 'build.ps1 checks server\wwwroot after the copy'
  Assert (@($targets | Where-Object { $_ -match "^\(Join-Path \`$payload 'server\\wwwroot'\)" }).Count -eq 1) 'build.ps1 checks the PUBLISHED payload wwwroot, which is what ships'
  $pub = $build.IndexOf('dotnet publish failed')
  $payloadCheck = $build.IndexOf("Assert-SpaAssets -WwwRoot (Join-Path `$payload")
  Assert (($pub -ge 0) -and ($payloadCheck -gt $pub)) 'the payload check runs after the publish'
} finally {
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "passed $script:pass, failed $script:fail"
if ($script:fail -gt 0) { exit 1 }
exit 0
