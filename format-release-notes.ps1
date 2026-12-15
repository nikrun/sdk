<#
.SYNOPSIS
    Renders the compact Markdown release notes matrix table from index.json or Compiler entries.

.DESCRIPTION
    Groups published Free Pascal Compiler entries (index.json key 'compilers') by (fpc.version, git.ref), orders versions newest-first,
    shows only the newest build (by builtAtUtc) per target while index.json also keeps older builds,
    formats repository branch and commit links, and generates the Markdown table used on GitHub
    Releases and GITHUB_STEP_SUMMARY.

.EXAMPLE
    .\format-release-notes.ps1 -IndexPath .\index.json
    .\format-release-notes.ps1 -IndexPath .\index.json -OutputPath .\release-notes.md
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$IndexPath = '',

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]]$Compilers = @(),

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]]$CrossTools = @(),

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]]$Sysroots = @(),

    [Parameter()]
    [AllowEmptyCollection()]
    [object[]]$Docs = @(),

    [Parameter()]
    [string]$Repository = '',

    [Parameter()]
    [string]$ReleaseTag = '',

    [Parameter()]
    [string]$VersionsPath = '',

    [Parameter()]
    [string]$OutputPath = '',

    [Parameter()]
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ScriptRoot = $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($VersionsPath)) {
    $VersionsPath = Join-Path $ScriptRoot 'versions.json'
}
if ([string]::IsNullOrWhiteSpace($Repository) -and -not [string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY)) {
    $Repository = $env:GITHUB_REPOSITORY
}

function Get-PropValue {
    param(
        [Parameter()]
        [object]$InputObject,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter()]
        [object]$Default = $null
    )
    if ($null -eq $InputObject) { return $Default }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name) -and $null -ne $InputObject[$Name]) {
            return $InputObject[$Name]
        }
        return $Default
    }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $prop -and $null -ne $prop.Value) {
        return $prop.Value
    }
    return $Default
}

# Sortable UTC form of builtAtUtc: ISO strings, [DateTime] from pwsh 7 ConvertFrom-Json and the
# MM/dd/yyyy HH:mm:ss text of older index.json files; a time without zone counts as UTC.
function Get-BuiltAtSortKey {
    param([object]$Value)
    if ($null -eq $Value) { return '' }
    $utc = $null
    if ($Value -is [DateTime]) {
        $utc = if ($Value.Kind -eq [DateTimeKind]::Unspecified) { [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc) } else { $Value.ToUniversalTime() }
    } else {
        $parsed = [DateTimeOffset]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
        if (-not [DateTimeOffset]::TryParse(([string]$Value).Trim(), [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
            return ([string]$Value).Trim()
        }
        $utc = $parsed.UtcDateTime
    }
    return $utc.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-FpcVersionSortKey {
    param([string]$Version)
    if ($Version -match '^(\d+)\.(\d+)\.(\d+)(.*)$') {
        $maj     = [int]$Matches[1]
        $min     = [int]$Matches[2]
        $pat     = [int]$Matches[3]
        $suf     = $Matches[4].Trim()
        $isFinal = if ([string]::IsNullOrWhiteSpace($suf)) { 1 } else { 0 }
        return ('{0:D6}.{1:D6}.{2:D6}.{3}.{4}' -f $maj, $min, $pat, $isFinal, $suf)
    }
    return "000000.000000.000000.0.$Version"
}

function Format-RepoWebLink {
    param(
        [string]$RepoUrl,
        [string]$Kind,
        [string]$Target
    )
    if ([string]::IsNullOrWhiteSpace($RepoUrl) -or [string]::IsNullOrWhiteSpace($Target)) {
        return $null
    }
    $base = ($RepoUrl.Trim() -replace '\.git$', '').TrimEnd('/')
    if ($base -notmatch '^https?://') {
        return $null
    }
    if ($base -match '^https?://github\.com/') {
        return "$base/$Kind/$Target"
    }
    return "$base/-/$Kind/$Target"
}

$sdkEntries = @($Compilers)
$crossToolsEntries = @($CrossTools)
$sysrootEntries = @($Sysroots)
$docsEntries = @($Docs)
$effectiveReleaseTag = $ReleaseTag

if (-not [string]::IsNullOrWhiteSpace($IndexPath)) {
    if (-not (Test-Path $IndexPath)) {
        throw "index.json not found at $IndexPath"
    }
    $indexDoc = Get-Content -Path $IndexPath -Raw | ConvertFrom-Json
    if ($sdkEntries.Count -eq 0) {
        $sdkEntries = @(Get-PropValue $indexDoc 'compilers' @())
    }
    if ($crossToolsEntries.Count -eq 0) {
        $crossToolsEntries = @(Get-PropValue $indexDoc 'crossTools' @())
    }
    if ($sysrootEntries.Count -eq 0) {
        $sysrootEntries = @(Get-PropValue $indexDoc 'sysroots' @())
    }
    if ($docsEntries.Count -eq 0) {
        $docsEntries = @(Get-PropValue $indexDoc 'docs' @())
    }
    if ([string]::IsNullOrWhiteSpace($effectiveReleaseTag)) {
        $effectiveReleaseTag = [string](Get-PropValue $indexDoc 'releaseTag' '')
    }
}

if ([string]::IsNullOrWhiteSpace($effectiveReleaseTag)) {
    $effectiveReleaseTag = 'latest'
}

# Infer Repository from an entry downloadUrl when running locally without -Repository
if ([string]::IsNullOrWhiteSpace($Repository)) {
    foreach ($s in $sdkEntries) {
        $dlUrl = [string](Get-PropValue $s 'downloadUrl' '')
        if ($dlUrl -match '^https://github\.com/([^/]+/[^/]+)/releases/download/') {
            $Repository = $Matches[1]
            break
        }
    }
}

$versionsCfg = if (Test-Path $VersionsPath) {
    Get-Content -Path $VersionsPath -Raw | ConvertFrom-Json
} else {
    $null
}

$branchOrder = @{}
if ($null -ne $versionsCfg) {
    $branchesObj = Get-PropValue $versionsCfg 'branches' $null
    if ($null -ne $branchesObj) {
        $bIdx = 0
        foreach ($bName in $branchesObj.PSObject.Properties.Name) {
            $branchOrder[$bName] = $bIdx
            $bIdx++
        }
    }
}

# index.json keeps older builds for nik.lock pins; the table shows the newest per (version, branch, host)
$newestByHost = [ordered]@{}
foreach ($s in $sdkEntries) {
    $sFpc  = Get-PropValue $s 'fpc' $null
    $sGit  = Get-PropValue $s 'git' $null
    $sHost = Get-PropValue $s 'host' $null
    $cellKey = ('{0}|{1}|{2}' -f [string](Get-PropValue $sFpc 'version' ''), [string](Get-PropValue $sGit 'ref' ''),
        [string](Get-PropValue $sHost 'triplet' '')).ToLowerInvariant()
    if ($newestByHost.Contains($cellKey)) {
        $current = $newestByHost[$cellKey]
        $cmp = [string]::CompareOrdinal((Get-BuiltAtSortKey (Get-PropValue $s 'builtAtUtc' '')),
            (Get-BuiltAtSortKey (Get-PropValue $current 'builtAtUtc' '')))
        if ($cmp -le 0) { continue }
    }
    $newestByHost[$cellKey] = $s
}

$sortedSdks = @(
    $newestByHost.Values | Sort-Object `
        @{ Expression = { [string](Get-PropValue (Get-PropValue $_ 'fpc' $null) 'version' '') } }, `
        @{ Expression = { [string](Get-PropValue (Get-PropValue $_ 'host' $null) 'os' '') } }, `
        @{ Expression = { [string](Get-PropValue (Get-PropValue $_ 'host' $null) 'cpu' '') } }, `
        @{ Expression = { [string](Get-PropValue $_ 'id' '') } }
)

$sdkGroupsMap   = @{}
$presentTargets = @{}
foreach ($s in $sortedSdks) {
    $sFpc  = Get-PropValue $s 'fpc' $null
    $sGit  = Get-PropValue $s 'git' $null
    $sHost = Get-PropValue $s 'host' $null
    $triplet = [string](Get-PropValue $sHost 'triplet' '')
    if (-not [string]::IsNullOrWhiteSpace($triplet)) {
        $presentTargets[$triplet] = $true
    }
    $ver  = [string](Get-PropValue $sFpc 'version' '')
    $ref  = [string](Get-PropValue $sGit 'ref' '')
    $gKey = "$ver|$ref"
    if (-not $sdkGroupsMap.ContainsKey($gKey)) {
        $bRank = if (-not [string]::IsNullOrWhiteSpace($ref) -and $branchOrder.ContainsKey($ref)) {
            $branchOrder[$ref]
        } else {
            -1
        }
        $sdkGroupsMap[$gKey] = [PSCustomObject]@{
            FpcVersion = $ver
            GitRef     = $ref
            BranchRank = $bRank
            Items      = [System.Collections.Generic.List[object]]::new()
        }
    }
    $sdkGroupsMap[$gKey].Items.Add($s)
}

$coreTargets = @(
    'x86_64-win64',
    'x86_64-linux',
    'x86_64-darwin',
    'aarch64-linux',
    'aarch64-darwin'
)
$targetColumns = [System.Collections.Generic.List[string]]::new()
foreach ($ct in $coreTargets) {
    if ($ct -eq 'aarch64-linux' -and $presentTargets.ContainsKey('aarch64-win64')) {
        $targetColumns.Add('aarch64-win64')
    }
    $targetColumns.Add($ct)
}
foreach ($pt in ($presentTargets.Keys | Sort-Object)) {
    if (-not $targetColumns.Contains($pt)) {
        $targetColumns.Add($pt)
    }
}

$orderedGroups = @(
    $sdkGroupsMap.Values | Sort-Object `
        @{ Expression = { Get-FpcVersionSortKey $_.FpcVersion }; Descending = $true }, `
        @{ Expression = { $_.BranchRank }; Descending = $true }, `
        @{ Expression = { $_.GitRef }; Ascending = $true }
)

$indexRef = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
    "[``index.json``](https://github.com/$Repository/releases/download/$effectiveReleaseTag/index.json)"
} else {
    "``index.json``"
}
$invCulture = [System.Globalization.CultureInfo]::InvariantCulture

$targetHeaders = @($targetColumns | ForEach-Object { ($_ -split '-', 2) -join '<br>' })
$headerCells   = @('Version', 'Channel', 'Date', 'Git') + $targetHeaders
$alignCells    = @(':---', ':---', ':---', ':---') + @($targetColumns | ForEach-Object { '---:' })

$notesLines = @(
    "Prebuilt, zero-config Free Pascal SDK components: Compiler archives (``nikrun-fpc-sdk-*.zip``) including compiler, companion cross-compiler, binutils, precompiled ``.ppu`` units, and clean ``rtl`` & ``packages`` source trees, host-independent Target Units (``nikrun-fpc-target-*.zip``) for cross-compilation, and Documentation archives (``nikrun-fpc-docs-*.zip``). Machine-readable registry with SHA-256 checksums: $indexRef. The table lists the newest Compiler build per platform; ``index.json`` also keeps Target Units, Documentation, and earlier builds, so compilers pinned in ``nik.lock`` stay installable."
    ''
    "| $($headerCells -join ' | ') |"
    "| $($alignCells -join ' | ') |"
)

foreach ($grp in $orderedGroups) {
    $ver   = $grp.FpcVersion
    $ref   = $grp.GitRef
    $items = @($grp.Items)

    $branchesObj = if ($null -ne $versionsCfg) { Get-PropValue $versionsCfg 'branches' $null } else { $null }
    $branchCfg   = if (-not [string]::IsNullOrWhiteSpace($ref) -and $null -ne $branchesObj) {
        Get-PropValue $branchesObj $ref $null
    } else {
        $null
    }

    $repoUrl = ''
    foreach ($it in $items) {
        $itGit = Get-PropValue $it 'git' $null
        $candidateRepo = [string](Get-PropValue $itGit 'repo' '')
        if (-not [string]::IsNullOrWhiteSpace($candidateRepo)) {
            $repoUrl = $candidateRepo
            break
        }
    }
    if ([string]::IsNullOrWhiteSpace($repoUrl)) {
        $cfgBranchRepo = if ($null -ne $branchCfg) { [string](Get-PropValue $branchCfg 'gitRepo' '') } else { '' }
        $cfgDefRepo    = if ($null -ne $versionsCfg) { [string](Get-PropValue $versionsCfg 'defaultRepository' '') } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($cfgBranchRepo)) {
            $repoUrl = $cfgBranchRepo
        } elseif (-not [string]::IsNullOrWhiteSpace($cfgDefRepo)) {
            $repoUrl = $cfgDefRepo
        }
    }

    $gitLines = @()
    if (-not [string]::IsNullOrWhiteSpace($ref)) {
        $refUrl = Format-RepoWebLink -RepoUrl $repoUrl -Kind 'tree' -Target $ref
        if ($refUrl) {
            $gitLines += "[``$ref``]($refUrl)"
        } else {
            $gitLines += "``$ref``"
        }
    }

    $commitBadges = @()
    $seenCommits  = @{}
    foreach ($it in $items) {
        $itGit  = Get-PropValue $it 'git' $null
        $shortC = ([string](Get-PropValue $itGit 'commitShort' '')).Trim()
        $fullC  = ([string](Get-PropValue $itGit 'commit' '')).Trim()
        if ([string]::IsNullOrWhiteSpace($shortC) -and $fullC.Length -ge 8) {
            $shortC = $fullC.Substring(0, 8)
        }
        if (-not [string]::IsNullOrWhiteSpace($shortC) -and -not $seenCommits.ContainsKey($shortC)) {
            $seenCommits[$shortC] = $true
            $linkTarget = if (-not [string]::IsNullOrWhiteSpace($fullC)) { $fullC } else { $shortC }
            $commitUrl  = Format-RepoWebLink -RepoUrl $repoUrl -Kind 'commit' -Target $linkTarget
            if ($commitUrl) {
                $commitBadges += "[``$shortC``]($commitUrl)"
            } else {
                $commitBadges += "``$shortC``"
            }
        }
    }
    if ($commitBadges.Count -gt 0) {
        $gitLines += ($commitBadges -join ', ')
    }

    $gitCell = if ($gitLines.Count -gt 0) { $gitLines -join '<br>' } else { '-' }

    $commitDateShort = ''
    foreach ($it in $items) {
        $itGit = Get-PropValue $it 'git' $null
        $rawCd = ([string](Get-PropValue $itGit 'commitDate' '')).Trim()
        if (-not [string]::IsNullOrWhiteSpace($rawCd)) {
            try {
                $commitDateShort = [DateTimeOffset]::Parse($rawCd, $invCulture).UtcDateTime.ToString('yyyy-MM-dd', $invCulture)
            } catch {
                if ($rawCd.Length -ge 10) { $commitDateShort = $rawCd.Substring(0, 10) }
            }
            if (-not [string]::IsNullOrWhiteSpace($commitDateShort)) { break }
        }
    }

    $dateCell = if (-not [string]::IsNullOrWhiteSpace($commitDateShort)) { $commitDateShort } else { '-' }

    $byTarget = @{}
    foreach ($it in $items) {
        $itHost = Get-PropValue $it 'host' $null
        $t = [string](Get-PropValue $itHost 'triplet' '')
        if (-not [string]::IsNullOrWhiteSpace($t)) {
            $byTarget[$t] = $it
        }
    }

    $channelVal = ''
    foreach ($it in $items) {
        $candChannel = ([string](Get-PropValue $it 'channel' '')).Trim().ToLowerInvariant()
        if ($candChannel -in @('stable', 'insider')) {
            $channelVal = $candChannel
            break
        }
    }
    if ([string]::IsNullOrWhiteSpace($channelVal) -and $null -ne $branchCfg) {
        $cfgChan = ([string](Get-PropValue $branchCfg 'channel' '')).Trim().ToLowerInvariant()
        if ($cfgChan -in @('stable', 'insider')) {
            $channelVal = $cfgChan
        }
    }
    $channelCell = if (-not [string]::IsNullOrWhiteSpace($channelVal)) { "``$channelVal``" } else { '-' }

    $rowCells = @("**$ver**", $channelCell, $dateCell, $gitCell)
    foreach ($col in $targetColumns) {
        if ($byTarget.ContainsKey($col)) {
            $s      = $byTarget[$col]
            $bytes  = [double](Get-PropValue $s 'sizeBytes' 0)
            $dlUrl  = [string](Get-PropValue $s 'downloadUrl' '')
            $sizeMb = [string]::Format($invCulture, '{0:N2} MB', ($bytes / 1MB))
            if (-not [string]::IsNullOrWhiteSpace($dlUrl)) {
                $rowCells += "[$sizeMb]($dlUrl)"
            } else {
                $rowCells += $sizeMb
            }
        } else {
            $rowCells += '-'
        }
    }

    $notesLines += "| $($rowCells -join ' | ') |"
}

if ($crossToolsEntries.Count -gt 0 -or $sysrootEntries.Count -gt 0) {
    $notesLines += ''
    $notesLines += "Cross-compilation components indexed: **$($crossToolsEntries.Count)** Cross-Tools, **$($sysrootEntries.Count)** Sysroot(s)."
}
if ($docsEntries.Count -gt 0) {
    $notesLines += ''
    $notesLines += "Documentation components indexed: **$($docsEntries.Count)** Documentation archive(s)."
}

$markdown = ($notesLines -join "`n") + "`n"

if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $parentDir = Split-Path -Parent $OutputPath
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and -not (Test-Path $parentDir)) {
        New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
    }
    [System.IO.File]::WriteAllText($OutputPath, $markdown, [System.Text.UTF8Encoding]::new($false))
}

if ([string]::IsNullOrWhiteSpace($OutputPath) -or $PassThru) {
    return $markdown
}
