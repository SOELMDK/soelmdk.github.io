<#
.SYNOPSIS
  Builds a slim patchmypc-catalog.json for the Intune compliance report page,
  from Patch My PC's official SupportedProducts.xml (the "is this app one we
  support" list) plus PatchMyPC.xml (the SCUP/WSUS catalog export, used only
  for version numbers).

.DESCRIPTION
  Previous versions of this script tried to determine both "is this app
  supported" AND "what's the latest version" purely from PatchMyPC.xml's
  applicability rules (nested <lar:And>/<lar:Or>/<lar:Not> around
  <bar:RegSz Value="DisplayName"> conditions). That XML is meant for
  install/upgrade detection, not reporting, is undocumented, and reverse
  engineering it caused several rounds of matcher bugs (impossible AND
  groups, overly-broad standalone conditions from mis-handled nested
  And-inside-Or, etc.).

  Patch My PC publishes a purpose-built feed for exactly this "compare
  inventory against supported products" scenario:
  https://api.patchmypc.com/downloads/xml/supportedproducts.xml — the same
  feed their own community script (Get-PMPCFoundApps.ps1) uses. Each
  <Product> has simple SQL-LIKE-style name patterns (SQLSearchInclude /
  SQLSearchExclude / Exclude, using % and _ wildcards) instead of a nested
  rule tree, so this script now uses THAT as the source of truth for
  "is this app supported" (mirrored client-side in intune-signin.html via
  likeToRegex/matchesLike/matchCatalogProduct — keep both in sync).

  PatchMyPC.xml is now used ONLY to look up a "latest version" per product,
  by matching each WSUS package's full <sdp:Title> against the product's
  <Include>/<Exclude> LIKE patterns, which target Patch My PC's package
  titles (SQLSearchInclude/SQLSearchExclude target installed DisplayNames
  instead, and are only used for detection). Version and release date
  always come from the same matching package. No applicability-rule
  parsing is needed at all anymore.

  NOTE: api.patchmypc.com does not send CORS headers, so the browser can't
  fetch SupportedProducts.xml directly — that's why this pre-processing
  step is still needed. The resulting patchmypc-catalog.json is written
  straight into docs/ (default OutputPath) so it's published as a static
  file by GitHub Pages alongside index.html — same origin, no CORS setup,
  no separate upload step.

  Re-run this script whenever PatchMyPC.xml or SupportedProducts.xml is
  updated/replaced:
    .\build-patchmypc-catalog.ps1

.NOTES
  Output: docs/patchmypc-catalog.json — an array of
    { id, name, vendor, include, excludes: [ ... ], latestVersion, releaseDate }
  `include`/`excludes` are raw SQL-LIKE patterns (% = any chars, _ = any
  single char) — convert with the same likeToRegex() logic as
  intune-signin.html before matching against a detected app's DisplayName.
  `releaseDate` is the ISO 8601 CreationDate (from PatchMyPC.xml's
  <Properties> element) of the WSUS package that matched `latestVersion` —
  i.e. when Patch My PC published that version — or null if latestVersion
  is null.
#>

param(
  [string]$InputPath = (Join-Path $PSScriptRoot "PatchMyPC.xml"),
  [string]$SupportedProductsPath = (Join-Path $PSScriptRoot "supportedproducts.xml"),
  [string]$SupportedProductsUrl = "https://api.patchmypc.com/downloads/xml/supportedproducts.xml",
  [string]$OutputPath = (Join-Path $PSScriptRoot "..\docs\patchmypc-catalog.json"),
  [switch]$SkipDownload
)

if (-not (Test-Path $InputPath)) {
  throw "Could not find $InputPath"
}

if (-not $SkipDownload) {
  Write-Host "Downloading $SupportedProductsUrl ..."
  Invoke-WebRequest -Uri $SupportedProductsUrl -OutFile $SupportedProductsPath -UseBasicParsing
} elseif (-not (Test-Path $SupportedProductsPath)) {
  throw "Could not find $SupportedProductsPath (and -SkipDownload was specified)"
}

function Get-ByLocalName([System.Xml.XmlNode]$Root, [string]$LocalName) {
  $Root.SelectNodes(".//*[local-name()='$LocalName']")
}
function Get-FirstByLocalName([System.Xml.XmlNode]$Root, [string]$LocalName) {
  $Root.SelectSingleNode(".//*[local-name()='$LocalName']")
}

function ConvertTo-CompareParts([string]$Version) {
  if (-not $Version) { return @() }
  $Version.Split(".") | ForEach-Object { [int]($_ -as [int]) }
}
function Compare-Versions([string]$A, [string]$B) {
  if (-not $A) { if ($B) { return -1 } else { return 0 } }
  if (-not $B) { return 1 }
  $pa = ConvertTo-CompareParts $A
  $pb = ConvertTo-CompareParts $B
  $max = [Math]::Max($pa.Count, $pb.Count)
  for ($i = 0; $i -lt $max; $i++) {
    $va = if ($i -lt $pa.Count) { $pa[$i] } else { 0 }
    $vb = if ($i -lt $pb.Count) { $pb[$i] } else { 0 }
    if ($va -ne $vb) { return $va - $vb }
  }
  return 0
}

# Pulls the version out of a WSUS package title like
# "Microsoft OneDrive 26.113.0614.0004 (x64)" -> "26.113.0614.0004".
function Parse-TitleVersion([string]$Title) {
  $s = $Title -replace '\s*\([^)]*\)\s*$', ''
  $s = $s -replace '\s+Rev\d+$', ''
  $tokens = $s -split '\s+'
  for ($i = $tokens.Count - 1; $i -ge 0; $i--) {
    if ($tokens[$i] -match '^\d+(\.\d+){1,4}$') { return $tokens[$i] }
  }
  return $null
}

# Converts a SQL LIKE pattern (% = any run of chars, _ = any single char)
# into an anchored, case-insensitive regex. Mirrors likeToRegex() in
# intune-signin.html — keep both in sync.
function Convert-LikeToRegex([string]$Pattern) {
  $escaped = [regex]::Escape($Pattern.Trim())
  $escaped = $escaped -replace '%', '.*' -replace '_', '.'
  return New-Object System.Text.RegularExpressions.Regex("^$escaped`$", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

Write-Host "Loading $InputPath ..."
[xml]$wsusXml = Get-Content $InputPath -Raw
$titleNodes = Get-ByLocalName $wsusXml "Title"
Write-Host "Found $($titleNodes.Count) WSUS package titles. Parsing versions..."

# One entry per WSUS package, keeping the full title (including its
# "(EXE-x64)"-style variant suffix) so each product's title patterns below
# can tell variants apart, and the version + CreationDate of that same
# package so they always belong together.
$packages = [System.Collections.Generic.List[object]]::new()
foreach ($titleEl in $titleNodes) {
  $title = $titleEl.InnerText.Trim()
  if (-not $title) { continue }
  $version = Parse-TitleVersion $title
  if (-not $version) { continue }

  # CreationDate lives on the ancestor package's <Properties> element —
  # this is when Patch My PC published this specific package/version,
  # which we surface in the report as each product's "release date".
  $pkg = $titleEl.ParentNode.ParentNode
  $props = $pkg.SelectSingleNode("*[local-name()='Properties']")
  $releaseDate = if ($props -and $props.CreationDate) { $props.CreationDate } else { $null }

  $packages.Add([PSCustomObject]@{ Title = $title; Version = $version; ReleaseDate = $releaseDate })
}
Write-Host "Found $($packages.Count) WSUS packages with a parseable version."

# Buckets packages by the first 3 characters of their title (lower-cased),
# so each product only tests its title regex against packages that can
# share its pattern's literal prefix instead of every package.
$PrefixLength = 3
$packagesByPrefix = @{}
foreach ($p in $packages) {
  if ($p.Title.Length -lt $PrefixLength) { continue }
  $key = $p.Title.Substring(0, $PrefixLength).ToLowerInvariant()
  if (-not $packagesByPrefix.ContainsKey($key)) { $packagesByPrefix[$key] = [System.Collections.Generic.List[object]]::new() }
  $packagesByPrefix[$key].Add($p)
}
function Get-CandidatePackages([string]$Pattern) {
  $literal = ($Pattern.Trim() -split '[%_]', 2)[0]
  if ($literal.Length -lt $PrefixLength) { return $packages }
  $bucket = $packagesByPrefix[$literal.Substring(0, $PrefixLength).ToLowerInvariant()]
  if ($bucket) { return $bucket } else { return @() }
}

Write-Host "Loading $SupportedProductsPath ..."
[xml]$spXml = Get-Content $SupportedProductsPath -Raw
$catalog = [System.Collections.Generic.List[object]]::new()

foreach ($vendor in $spXml.SupportedProducts.Vendor) {
  foreach ($product in $vendor.Product) {
    # Products with a <ProductSplit> are a generic "parent" entry replaced
    # by separate arch-specific <Product> children (which do have their
    # own id/vendorid) — skip the parent to avoid double-counting, same as
    # Patch My PC's own Get-PMPCFoundApps.ps1 community script does.
    if ($product.ProductSplit) { continue }
    if (-not $product.SQLSearchInclude -or [string]::IsNullOrWhiteSpace($product.SQLSearchInclude)) { continue }

    $includePattern = $product.SQLSearchInclude.Trim()
    $excludes = @($product.SQLSearchExclude, $product.Exclude) |
      Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace($_) } |
      ForEach-Object { $_.Trim() }

    $catalog.Add([PSCustomObject]@{
        id            = $product.id
        name          = $product.Name
        vendor        = $vendor.name
        include       = $includePattern
        excludes      = @($excludes)
        latestVersion = $null
        releaseDate   = $null
        # <Include>/<Exclude> are LIKE patterns over Patch My PC's own
        # package titles (e.g. "Google Chrome%x64%" excluding "%EXE%"
        # matches "Google Chrome 153.0.8010.53 (x64)"), unlike
        # SQLSearchInclude/SQLSearchExclude, which target the installed
        # app's DisplayName. Used only for the version lookup below.
        titleInclude  = if ($product.Include) { $product.Include.Trim() } else { $null }
        titleExclude  = if ($product.Exclude) { $product.Exclude.Trim() } else { $null }
      })
  }
}
Write-Host "Found $($catalog.Count) supported products (after skipping ProductSplit parents / products with no SQLSearchInclude)."

Write-Host "Matching WSUS package titles against each product's <Include>/<Exclude> title patterns for version info..."
$matchedCount = 0
foreach ($product in $catalog) {
  if (-not $product.titleInclude) { continue }
  $includeRx = Convert-LikeToRegex $product.titleInclude
  $excludeRx = if ($product.titleExclude) { Convert-LikeToRegex $product.titleExclude } else { $null }

  $best = $null
  foreach ($p in (Get-CandidatePackages $product.titleInclude)) {
    if (-not $includeRx.IsMatch($p.Title)) { continue }
    if ($excludeRx -and $excludeRx.IsMatch($p.Title)) { continue }
    if (-not $best -or (Compare-Versions $p.Version $best.Version) -gt 0) { $best = $p }
  }
  if ($best) {
    $product.latestVersion = $best.Version
    $product.releaseDate = $best.ReleaseDate
    $matchedCount++
  }
}
Write-Host "Found a latest version for $matchedCount of $($catalog.Count) products."

# Drop the helper-only fields (titleInclude/titleExclude) before serializing.
$output = $catalog | ForEach-Object {
  [PSCustomObject]@{
    id            = $_.id
    name          = $_.name
    vendor        = $_.vendor
    include       = $_.include
    excludes      = $_.excludes
    latestVersion = $_.latestVersion
    releaseDate   = $_.releaseDate
  }
}

Write-Host "Writing $($output.Count) products to $OutputPath ..."
$output | ConvertTo-Json -Depth 6 -Compress | Set-Content -Path $OutputPath -Encoding utf8 -NoNewline

$rawSize = (Get-Item $InputPath).Length + (Get-Item $SupportedProductsPath).Length
$outSize = (Get-Item $OutputPath).Length
Write-Host ("Done. {0:N1} MB -> {1:N1} KB ({2}% of original)." -f ($rawSize/1MB), ($outSize/1KB), [Math]::Round(100.0*$outSize/$rawSize,1))
