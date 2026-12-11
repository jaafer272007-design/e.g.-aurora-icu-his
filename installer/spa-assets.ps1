<#
  The app page's own files - every script and stylesheet wwwroot\index.html
  loads must exist in the wwwroot that ships, at the path index.html asks for.

  Dot-sourced by build.ps1, which checks twice: once on server\wwwroot right
  after the frontend is copied in, and once on the PUBLISHED payload
  (payload\server\wwwroot), which is what actually reaches a hospital. Pure:
  it reads files and writes nothing. Tests: installer\test-spa-assets.ps1.

  WHY (2026-12-10, update 1.4.0 at the hospital). build.ps1 copied dist\* into
  a server\wwwroot that did not exist yet (wwwroot is gitignored, so every
  fresh checkout lacks it). When Copy-Item -Recurse copies a wildcard into a
  destination that does not exist, PowerShell turns the FIRST directory it
  copies - dist\assets - into the destination itself. The app's JS and CSS
  therefore landed in wwwroot\ while index.html asks for /assets/... . The
  server was healthy, /healthz passed, the updater reported success, and every
  browser showed a blank page. Nothing anywhere checked that the page's own
  files were where the page loads them from. This file is that check.
#>

# The root-relative paths ("/assets/x.js", "/runtime-config.js") that
# index.html loads through <script src> and <link href>. Ignored, because they
# are not files in wwwroot: data: URIs, absolute http(s) URLs, and
# protocol-relative "//host/..." URLs. Query strings and fragments are dropped.
function Get-SpaAssetRefs {
  param([Parameter(Mandatory)][AllowEmptyString()][string]$Html)
  $refs = New-Object System.Collections.Generic.List[string]
  $rx = '<(?:script|link)\b[^>]*?\b(?:src|href)\s*=\s*["''](/[^"''#?]*)'
  foreach ($m in [regex]::Matches($Html, $rx, 'IgnoreCase')) {
    $p = $m.Groups[1].Value
    if ($p.StartsWith('//')) { continue }
    if (-not $refs.Contains($p)) { $refs.Add($p) }
  }
  return $refs.ToArray()
}

# Every way the page in $WwwRoot would fail to load its own files, in words.
# Empty = the page has everything it asks for.
function Get-SpaAssetProblems {
  param([Parameter(Mandatory)][string]$WwwRoot)
  $problems = New-Object System.Collections.Generic.List[string]
  $index = Join-Path $WwwRoot 'index.html'
  if (-not (Test-Path -LiteralPath $index -PathType Leaf)) {
    $problems.Add("index.html is missing from $WwwRoot - the server would not serve the app at all")
    return $problems.ToArray()
  }
  $refs = Get-SpaAssetRefs -Html ([IO.File]::ReadAllText($index))
  # A page that loads no local script is either a broken bundle or an
  # index.html this check no longer understands. Either way, passing would be
  # vacuous - so refuse.
  if (@($refs | Where-Object { $_ -match '\.js$' }).Count -eq 0) {
    $problems.Add("index.html in $WwwRoot loads no local script - either the bundle is broken or this check no longer understands index.html; refusing rather than passing an empty check")
  }
  foreach ($r in $refs) {
    $file = Join-Path $WwwRoot (($r.TrimStart('/')) -replace '/', '\')
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) {
      $problems.Add("index.html loads $r but $file does not exist - the browser would get a 404 and show a blank page")
    }
  }
  return $problems.ToArray()
}

# Throw - failing the build - when the page in $WwwRoot is missing any file it
# loads. $Stage names the copy being checked in the message.
function Assert-SpaAssets {
  param([Parameter(Mandatory)][string]$WwwRoot, [Parameter(Mandatory)][string]$Stage)
  $problems = @(Get-SpaAssetProblems -WwwRoot $WwwRoot)
  if ($problems.Count -gt 0) {
    foreach ($p in $problems) { Write-Host "  $p" -ForegroundColor Red }
    throw "the app page's own files are not where index.html loads them from ($Stage). A build like this opens as a blank page - refusing to continue. See installer\spa-assets.ps1."
  }
  $n = @(Get-SpaAssetRefs -Html ([IO.File]::ReadAllText((Join-Path $WwwRoot 'index.html')))).Count
  Write-Host "   app page files: all $n file(s) index.html loads are present ($Stage)"
}
