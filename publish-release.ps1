<#
.SYNOPSIS
    Generates index.json and release-notes.md and publishes Free Pascal SDK component archives to GitHub Releases.

.DESCRIPTION
    Merges newly built SDK component archives (Compiler nikrun-fpc-sdk-*.zip, Target Units nikrun-fpc-target-*.zip,
    Cross-Tools nikrun-cross-tools-*.zip, Sysroot nikrun-sysroot-*.zip, Documentation nikrun-fpc-docs-*.zip), reading component.json directly from each
    ZIP and dispatching on its 'kind' (compiler | targetunits | crosstools | sysroot | docs), with an existing index.json from GitHub Releases (or -ExistingIndexPath), writes the updated
    index.json and Markdown release notes (via format-release-notes.ps1), uploads assets via 'gh',
    and removes the assets of pruned builds. Use -DryRun to test index and release-notes generation locally
    without modifying GitHub Releases.

    A new build does not replace older builds of the same FPC version and target triplet: index.json keeps
    the newest -KeepBuilds builds (by builtAtUtc) of each version and triplet, so a build that nik.lock pins
    stays installable after the next rebuild. Each archive name carries its commit, so its download URL stays
    valid until the build is pruned. Only a rebuild of the same commit (same id) replaces its entry.

.EXAMPLE
    .\publish-release.ps1 -InputDir .\dist -Repository nikrun/sdk -DryRun
    .\publish-release.ps1 -InputDir .\release-input -Repository nikrun/sdk
    .\publish-release.ps1 -Repository nikrun/sdk -RefreshNotesOnly
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$InputDir = '',

    [Parameter()]
    [string]$Repository = '',

    [Parameter()]
    [string]$ReleaseTag = 'latest',

    [Parameter()]
    [string]$ExistingIndexPath = '',

    [Parameter()]
    [string]$VersionsPath = '',

    [Parameter()]
    [string]$IndexOutputPath = '',

    [Parameter()]
    [string]$NotesOutputPath = '',

    # Builds kept per FPC version and target triplet. A branch is rebuilt only for a new upstream commit
    # (nightly, or on a manual run), so 10 keeps a pin installable across the next nine rebuilds, about a
    # week and a half of daily changes on main. With about 20 version/triplet pairs and one asset per
    # build (.zip) the release stays near 200 assets.
    [Parameter()]
    [ValidateRange(1, 100)]
    [int]$KeepBuilds = 10,

    [Parameter()]
    [switch]$RefreshNotesOnly,

    [Parameter()]
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$ScriptRoot = $PSScriptRoot
$RepoRoot   = $ScriptRoot

if ([string]::IsNullOrWhiteSpace($InputDir)) {
    $InputDir = Join-Path $RepoRoot 'dist'
}
if ([string]::IsNullOrWhiteSpace($VersionsPath)) {
    $VersionsPath = Join-Path $ScriptRoot 'versions.json'
}
if ([string]::IsNullOrWhiteSpace($Repository) -and -not [string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY)) {
    $Repository = $env:GITHUB_REPOSITORY
}
if ([string]::IsNullOrWhiteSpace($IndexOutputPath)) {
    $IndexOutputPath = Join-Path $InputDir 'index.json'
}
if ([string]::IsNullOrWhiteSpace($NotesOutputPath)) {
    $NotesOutputPath = Join-Path $PWD 'release-notes.md'
}

if ((-not $DryRun.IsPresent) -and [string]::IsNullOrWhiteSpace($Repository)) {
    throw "Parameter -Repository (or GITHUB_REPOSITORY) is required when publishing to GitHub Releases."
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

# ISO 8601 UTC ('yyyy-MM-ddTHH:mm:ssZ'), the form nik compares builtAtUtc in as plain text. pwsh 7 turns
# ISO strings into [DateTime] in ConvertFrom-Json, and casting that to [string] gives 'MM/dd/yyyy HH:mm:ss',
# which older index.json files contain; both are read back here. A time without zone counts as UTC.
function ConvertTo-IsoUtc {
    param(
        [Parameter()]
        [object]$Value
    )
    if ($null -eq $Value) { return '' }
    $utc = $null
    if ($Value -is [DateTimeOffset]) {
        $utc = $Value.UtcDateTime
    } elseif ($Value -is [DateTime]) {
        $utc = if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        } else {
            $Value.ToUniversalTime()
        }
    } else {
        $text = ([string]$Value).Trim()
        if ($text -eq '') { return '' }
        $parsed = [DateTimeOffset]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
        if (-not [DateTimeOffset]::TryParse($text, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
            return $text
        }
        $utc = $parsed.UtcDateTime
    }
    return $utc.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
}

# SDK component kinds: 'kind' value in component.json -> prose label
$ComponentKindLabels = [ordered]@{
    compiler    = 'Compiler'
    targetunits = 'Target Units'
    crosstools  = 'Cross-Tools'
    sysroot     = 'Sysroot'
    docs        = 'Documentation'
}

# Archive file name prefix -> component kind it must contain (names are unchanged; the kind decides)
$ComponentArchivePatterns = [ordered]@{
    'nikrun-fpc-sdk-*.zip'     = 'compiler'
    'nikrun-fpc-target-*.zip'  = 'targetunits'
    'nikrun-cross-tools-*.zip' = 'crosstools'
    'nikrun-sysroot-*.zip'     = 'sysroot'
    'nikrun-fpc-docs-*.zip'    = 'docs'
}

# Reads component.json from the archive root (or from its single top-level directory).
function Read-ZipComponentJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ZipPath
    )
    $zipName = [System.IO.Path]::GetFileName($ZipPath)
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $archive.GetEntry('component.json')
        if ($null -eq $entry) {
            $topLevel = @(
                $archive.Entries |
                    ForEach-Object { ($_.FullName -replace '\\', '/').Split('/')[0] } |
                    Where-Object { $_ -ne '' } |
                    Select-Object -Unique
            )
            if ($topLevel.Count -eq 1) {
                $nestedPath = "$($topLevel[0])/component.json"
                $entry = $archive.Entries |
                    Where-Object { ($_.FullName -replace '\\', '/') -eq $nestedPath } |
                    Select-Object -First 1
            }
        }
        if ($null -eq $entry) {
            throw "component.json missing inside $zipName"
        }
        $stream = $entry.Open()
        try {
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8)
            try {
                $rawJson = $reader.ReadToEnd()
                $manifest = $rawJson | ConvertFrom-Json
            } finally {
                $reader.Dispose()
            }
        } finally {
            $stream.Dispose()
        }
    } finally {
        $archive.Dispose()
    }

    $schemaVersion = [string](Get-PropValue $manifest 'schemaVersion' '')
    if ($schemaVersion -ne '1') {
        throw "component.json in $zipName has unsupported schemaVersion '$schemaVersion' (expected 1)."
    }
    $kind = [string](Get-PropValue $manifest 'kind' '')
    if ([string]::IsNullOrWhiteSpace($kind)) {
        throw "component.json in $zipName has no kind (expected one of: $($ComponentKindLabels.Keys -join ', '))."
    }
    if (-not $ComponentKindLabels.Contains($kind)) {
        throw "component.json in $zipName has unknown kind '$kind' (expected one of: $($ComponentKindLabels.Keys -join ', '))."
    }
    if ($kind -in @('compiler', 'targetunits', 'docs')) {
        $channel = ([string](Get-PropValue $manifest 'channel' '')).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($channel)) {
            throw "component.json in $zipName has no channel (expected 'stable' or 'insider')."
        }
        if ($channel -notin @('stable', 'insider')) {
            throw "component.json in $zipName has invalid channel '$channel' (expected 'stable' or 'insider')."
        }
    }
    return $manifest
}

function Prune-BuildGroupMap {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$Map,
        [Parameter()]
        [string]$PlatformKey = '',
        [Parameter(Mandatory = $true)]
        [int]$KeepCount,
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$SupersededList
    )
    $groups = [ordered]@{}
    foreach ($candidate in $Map.Values) {
        if ([string]::IsNullOrWhiteSpace($PlatformKey)) {
            $groupKey = ([string]$candidate.fpc.version).ToLowerInvariant()
        } else {
            $platObj = $candidate[$PlatformKey]
            $groupKey = ('{0}|{1}' -f $candidate.fpc.version, $platObj.triplet).ToLowerInvariant()
        }
        if (-not $groups.Contains($groupKey)) {
            $groups[$groupKey] = [System.Collections.Generic.List[object]]::new()
        }
        $groups[$groupKey].Add($candidate)
    }
    $groupScope = if ([string]::IsNullOrWhiteSpace($PlatformKey)) { 'version' } else { "version and $PlatformKey" }
    foreach ($groupKey in $groups.Keys) {
        $newestFirst = @(
            $groups[$groupKey] | Sort-Object `
                @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
                @{ Expression = { [string]$_.id }; Ascending = $true }
        )
        for ($i = $KeepCount; $i -lt $newestFirst.Count; $i++) {
            $pruned = $newestFirst[$i]
            Write-Host " [-] Pruned $($pruned.id) (built $($pruned.builtAtUtc); keeping $KeepCount per $groupScope)" -ForegroundColor DarkGray
            if (-not [string]::IsNullOrWhiteSpace($pruned.fileName)) {
                $SupersededList.Add($pruned.fileName)
            }
            $Map.Remove([string]$pruned.id)
        }
    }
}

if (-not $RefreshNotesOnly.IsPresent) {
    New-Item -ItemType Directory -Force -Path $InputDir | Out-Null
}

# Every component archive is read once; its component.json kind decides where it is indexed.
$componentArchives = @{
    compiler    = [System.Collections.Generic.List[object]]::new()
    targetunits = [System.Collections.Generic.List[object]]::new()
    crosstools  = [System.Collections.Generic.List[object]]::new()
    sysroot     = [System.Collections.Generic.List[object]]::new()
    docs        = [System.Collections.Generic.List[object]]::new()
}
if ((-not $RefreshNotesOnly.IsPresent) -and (Test-Path $InputDir)) {
    foreach ($pattern in $ComponentArchivePatterns.Keys) {
        $expectedKind = $ComponentArchivePatterns[$pattern]
        foreach ($zip in @(Get-ChildItem -Path $InputDir -Filter $pattern -ErrorAction SilentlyContinue)) {
            $manifest = Read-ZipComponentJson -ZipPath $zip.FullName
            $kind     = [string]$manifest.kind
            if ($kind -ne $expectedKind) {
                throw "component.json in $($zip.Name) describes $($ComponentKindLabels[$kind]), expected $($ComponentKindLabels[$expectedKind])."
            }
            $componentArchives[$kind].Add([PSCustomObject]@{ Zip = $zip; Manifest = $manifest })
        }
    }
}
$compilerArchives    = @($componentArchives['compiler'])
$targetUnitsArchives = @($componentArchives['targetunits'])
$crossToolsArchives  = @($componentArchives['crosstools'])
$sysrootArchives     = @($componentArchives['sysroot'])
$docsArchives        = @($componentArchives['docs'])

if ((-not $RefreshNotesOnly.IsPresent) -and ($compilerArchives.Count -eq 0) -and ($targetUnitsArchives.Count -eq 0) -and ($crossToolsArchives.Count -eq 0) -and ($sysrootArchives.Count -eq 0) -and ($docsArchives.Count -eq 0)) {
    throw "No Compiler, Target Units, Cross-Tools, Sysroot or Documentation archives were found in '$InputDir' to publish."
}

$repoDisplay = if (-not [string]::IsNullOrWhiteSpace($Repository)) { $Repository } else { 'local' }
if ($RefreshNotesOnly.IsPresent) {
    Write-Host "==> Refreshing release notes for '$ReleaseTag' ($repoDisplay) from existing index.json..." -ForegroundColor Cyan
} else {
    Write-Host "==> Preparing release '$ReleaseTag' ($repoDisplay) with $($compilerArchives.Count) Compiler(s), $($targetUnitsArchives.Count) Target Units, $($crossToolsArchives.Count) Cross-Tools, $($sysrootArchives.Count) Sysroot(s), $($docsArchives.Count) Documentation..." -ForegroundColor Cyan
}

# Load existing index.json from local file or GitHub Release so partial branch/target runs merge cleanly
$sdkMap              = [ordered]@{}
$targetMap           = [ordered]@{}
$crossToolsMap       = [ordered]@{}
$sysrootMap          = [ordered]@{}
$docsMap             = [ordered]@{}
$tempDownloadedIndex = $null
$indexSourcePath     = $ExistingIndexPath

if ([string]::IsNullOrWhiteSpace($indexSourcePath) -and -not [string]::IsNullOrWhiteSpace($Repository)) {
    if (Get-Command gh -ErrorAction SilentlyContinue) {
        $tempDownloadedIndex = Join-Path ([System.IO.Path]::GetTempPath()) ("nikrun-release-index-{0}.json" -f [guid]::NewGuid().ToString('N'))
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & gh release download $ReleaseTag --repo $Repository --pattern 'index.json' --output $tempDownloadedIndex --clobber 2>$null
        $dlExit = $LASTEXITCODE
        $ErrorActionPreference = $prevErr
        if ($dlExit -eq 0 -and (Test-Path $tempDownloadedIndex)) {
            $indexSourcePath = $tempDownloadedIndex
        }
    }
}

function Convert-IndexEntryGit {
    param([object]$GitObj)
    $gitRepoVal        = [string](Get-PropValue $GitObj 'repo' '')
    $gitCommitVal      = [string](Get-PropValue $GitObj 'commit' '')
    $gitCommitShortVal = [string](Get-PropValue $GitObj 'commitShort' '')
    if ([string]::IsNullOrWhiteSpace($gitCommitShortVal) -and $gitCommitVal.Length -ge 8) {
        $gitCommitShortVal = $gitCommitVal.Substring(0, 8)
    }
    return [ordered]@{
        repo        = $gitRepoVal
        ref         = [string](Get-PropValue $GitObj 'ref' '')
        commit      = $gitCommitVal
        commitShort = $gitCommitShortVal
        commitDate  = ConvertTo-IsoUtc (Get-PropValue $GitObj 'commitDate' '')
    }
}

try {
    if (-not [string]::IsNullOrWhiteSpace($indexSourcePath) -and (Test-Path $indexSourcePath)) {
        try {
            $existingIdx = Get-Content -Path $indexSourcePath -Raw | ConvertFrom-Json
            foreach ($entry in @(Get-PropValue $existingIdx 'compilers' @())) {
                $fpcObj       = Get-PropValue $entry 'fpc' $null
                $gitObj       = Get-PropValue $entry 'git' $null
                $hostObj      = Get-PropValue $entry 'host' $null
                if ($null -eq $hostObj) { continue }
                $entrySdkId   = [string](Get-PropValue $entry 'id' '')
                if ([string]::IsNullOrWhiteSpace($entrySdkId)) { continue }
                $entryChannel = ([string](Get-PropValue $entry 'channel' '')).Trim().ToLowerInvariant()
                if ($entryChannel -notin @('stable', 'insider')) { continue }
                $crossCpus    = @(Get-PropValue $entry 'crossCpus' @() | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)

                $sdkMap[$entrySdkId] = [ordered]@{
                    id          = $entrySdkId
                    channel     = $entryChannel
                    fpc         = [ordered]@{
                        version = [string](Get-PropValue $fpcObj 'version' '')
                    }
                    git         = Convert-IndexEntryGit -GitObj $gitObj
                    host        = [ordered]@{
                        os      = [string](Get-PropValue $hostObj 'os' '')
                        cpu     = [string](Get-PropValue $hostObj 'cpu' '')
                        triplet = [string](Get-PropValue $hostObj 'triplet' '')
                    }
                    crossCpus   = $crossCpus
                    builtAtUtc  = ConvertTo-IsoUtc (Get-PropValue $entry 'builtAtUtc' '')
                    fileName    = [string](Get-PropValue $entry 'fileName' '')
                    sizeBytes   = [int64](Get-PropValue $entry 'sizeBytes' 0)
                    sha256      = [string](Get-PropValue $entry 'sha256' '')
                    downloadUrl = [string](Get-PropValue $entry 'downloadUrl' '')
                }
            }
            foreach ($entry in @(Get-PropValue $existingIdx 'targetUnits' @())) {
                $fpcObj        = Get-PropValue $entry 'fpc' $null
                $gitObj        = Get-PropValue $entry 'git' $null
                $targetObj     = Get-PropValue $entry 'target' $null
                if ($null -eq $targetObj) { continue }
                $entryTargetId = [string](Get-PropValue $entry 'id' '')
                if ([string]::IsNullOrWhiteSpace($entryTargetId)) { continue }
                $entryChannel  = ([string](Get-PropValue $entry 'channel' '')).Trim().ToLowerInvariant()
                if ($entryChannel -notin @('stable', 'insider')) { continue }

                $targetMap[$entryTargetId] = [ordered]@{
                    id          = $entryTargetId
                    channel     = $entryChannel
                    fpc         = [ordered]@{
                        version = [string](Get-PropValue $fpcObj 'version' '')
                    }
                    git         = Convert-IndexEntryGit -GitObj $gitObj
                    target      = [ordered]@{
                        os      = [string](Get-PropValue $targetObj 'os' '')
                        cpu     = [string](Get-PropValue $targetObj 'cpu' '')
                        triplet = [string](Get-PropValue $targetObj 'triplet' '')
                    }
                    builtAtUtc  = ConvertTo-IsoUtc (Get-PropValue $entry 'builtAtUtc' '')
                    fileName    = [string](Get-PropValue $entry 'fileName' '')
                    sizeBytes   = [int64](Get-PropValue $entry 'sizeBytes' 0)
                    sha256      = [string](Get-PropValue $entry 'sha256' '')
                    downloadUrl = [string](Get-PropValue $entry 'downloadUrl' '')
                }
            }
            foreach ($entry in @(Get-PropValue $existingIdx 'crossTools' @())) {
                $hostObj = Get-PropValue $entry 'host' $null
                if ($null -eq $hostObj) { continue }
                $entryToolsId = [string](Get-PropValue $entry 'id' '')
                if ([string]::IsNullOrWhiteSpace($entryToolsId)) { continue }
                $targetsArr = @(Get-PropValue $entry 'targets' @() | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $crossToolsMap[$entryToolsId] = [ordered]@{
                    id          = $entryToolsId
                    version     = [string](Get-PropValue $entry 'version' '')
                    host        = [ordered]@{
                        os      = [string](Get-PropValue $hostObj 'os' '')
                        cpu     = [string](Get-PropValue $hostObj 'cpu' '')
                        triplet = [string](Get-PropValue $hostObj 'triplet' '')
                    }
                    targetOs    = [string](Get-PropValue $entry 'targetOs' '')
                    targets     = $targetsArr
                    builtAtUtc  = ConvertTo-IsoUtc (Get-PropValue $entry 'builtAtUtc' '')
                    fileName    = [string](Get-PropValue $entry 'fileName' '')
                    sizeBytes   = [int64](Get-PropValue $entry 'sizeBytes' 0)
                    sha256      = [string](Get-PropValue $entry 'sha256' '')
                    downloadUrl = [string](Get-PropValue $entry 'downloadUrl' '')
                }
            }
            foreach ($entry in @(Get-PropValue $existingIdx 'sysroots' @())) {
                $targetObj = Get-PropValue $entry 'target' $null
                if ($null -eq $targetObj) { continue }
                $entrySysId = [string](Get-PropValue $entry 'id' '')
                if ([string]::IsNullOrWhiteSpace($entrySysId)) { continue }
                $sysrootMap[$entrySysId] = [ordered]@{
                    id            = $entrySysId
                    baseline      = [string](Get-PropValue $entry 'baseline' '')
                    distro        = [string](Get-PropValue $entry 'distro' '')
                    target        = [ordered]@{
                        os      = [string](Get-PropValue $targetObj 'os' '')
                        cpu     = [string](Get-PropValue $targetObj 'cpu' '')
                        triplet = [string](Get-PropValue $targetObj 'triplet' '')
                    }
                    dynamicLinker = [string](Get-PropValue $entry 'dynamicLinker' '')
                    builtAtUtc    = ConvertTo-IsoUtc (Get-PropValue $entry 'builtAtUtc' '')
                    fileName      = [string](Get-PropValue $entry 'fileName' '')
                    sizeBytes     = [int64](Get-PropValue $entry 'sizeBytes' 0)
                    sha256        = [string](Get-PropValue $entry 'sha256' '')
                    downloadUrl   = [string](Get-PropValue $entry 'downloadUrl' '')
                }
            }
            foreach ($entry in @(Get-PropValue $existingIdx 'docs' @())) {
                $fpcObj      = Get-PropValue $entry 'fpc' $null
                $gitObj      = Get-PropValue $entry 'git' $null
                $entryDocsId = [string](Get-PropValue $entry 'id' '')
                if ([string]::IsNullOrWhiteSpace($entryDocsId)) { continue }
                $entryChannel = ([string](Get-PropValue $entry 'channel' '')).Trim().ToLowerInvariant()
                if ($entryChannel -notin @('stable', 'insider')) { continue }

                $docsMap[$entryDocsId] = [ordered]@{
                    id          = $entryDocsId
                    channel     = $entryChannel
                    fpc         = [ordered]@{
                        version = [string](Get-PropValue $fpcObj 'version' '')
                        ref     = [string](Get-PropValue $fpcObj 'ref' '')
                    }
                    git         = Convert-IndexEntryGit -GitObj $gitObj
                    builtAtUtc  = ConvertTo-IsoUtc (Get-PropValue $entry 'builtAtUtc' '')
                    fileName    = [string](Get-PropValue $entry 'fileName' '')
                    sizeBytes   = [int64](Get-PropValue $entry 'sizeBytes' 0)
                    sha256      = [string](Get-PropValue $entry 'sha256' '')
                    downloadUrl = [string](Get-PropValue $entry 'downloadUrl' '')
                }
            }
            Write-Host "    Loaded $($sdkMap.Count) Compiler(s), $($targetMap.Count) Target Units, $($crossToolsMap.Count) Cross-Tools, $($sysrootMap.Count) Sysroot(s), $($docsMap.Count) Documentation from '$ReleaseTag'." -ForegroundColor Gray
        } catch {
            if ($RefreshNotesOnly.IsPresent) {
                throw "Failed to parse existing index.json: $_"
            }
            Write-Warning "Could not parse existing index.json, creating fresh index."
        }
    }
} finally {
    if ($null -ne $tempDownloadedIndex -and (Test-Path $tempDownloadedIndex)) {
        Remove-Item -Force $tempDownloadedIndex -ErrorAction SilentlyContinue
    }
}

if ($RefreshNotesOnly.IsPresent -and ($sdkMap.Count -eq 0) -and ($targetMap.Count -eq 0) -and ($crossToolsMap.Count -eq 0) -and ($sysrootMap.Count -eq 0) -and ($docsMap.Count -eq 0)) {
    throw "Cannot refresh release notes: no existing index.json entries found for release '$ReleaseTag'."
}

$supersededAssets = [System.Collections.Generic.List[string]]::new()

if (-not $RefreshNotesOnly.IsPresent) {
    foreach ($archiveItem in $compilerArchives) {
        $zip                = $archiveItem.Zip
        $manifest           = $archiveItem.Manifest
        $sha256             = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifestFpc        = Get-PropValue $manifest 'fpc' $null
        $manifestGit        = Get-PropValue $manifest 'git' $null
        $manifestHost       = Get-PropValue $manifest 'host' $null
        $manifestPaths      = Get-PropValue $manifest 'paths' $null
        $manifestSdkId      = [string](Get-PropValue $manifest 'id' '')
        $manifestChannel    = ([string](Get-PropValue $manifest 'channel' '')).Trim().ToLowerInvariant()
        $manifestFpcVer     = [string](Get-PropValue $manifestFpc 'version' '')
        $manifestHostOs     = [string](Get-PropValue $manifestHost 'os' '')
        $manifestHostCpu    = [string](Get-PropValue $manifestHost 'cpu' '')
        $manifestHostTriplet = [string](Get-PropValue $manifestHost 'triplet' '')
        $manifestBuiltAt    = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')
        $crossCompilersObj  = Get-PropValue $manifestPaths 'crossCompilers' $null
        $crossCpus          = @(
            if ($null -ne $crossCompilersObj) {
                if ($crossCompilersObj -is [System.Collections.IDictionary]) {
                    $crossCompilersObj.Keys | ForEach-Object { [string]$_ }
                } else {
                    $crossCompilersObj.PSObject.Properties.Name | ForEach-Object { [string]$_ }
                }
            }
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique

        if ([string]::IsNullOrWhiteSpace($manifestSdkId)) {
            throw "component.json in $($zip.Name) has no id."
        }
        if ($null -eq $manifestHost -or [string]::IsNullOrWhiteSpace($manifestHostTriplet)) {
            throw "component.json in $($zip.Name) is missing host.triplet."
        }

        if ($sdkMap.Contains($manifestSdkId)) {
            $replacedFile = [string]$sdkMap[$manifestSdkId].fileName
            if (-not [string]::IsNullOrWhiteSpace($replacedFile) -and ($replacedFile -ne $zip.Name)) {
                $supersededAssets.Add($replacedFile)
            }
            $sdkMap.Remove($manifestSdkId)
        }

        $downloadUrl = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
            "https://github.com/$Repository/releases/download/$ReleaseTag/$($zip.Name)"
        } else {
            $zip.Name
        }

        $gitEntry = Convert-IndexEntryGit -GitObj $manifestGit
        $sdkMap[$manifestSdkId] = [ordered]@{
            id          = $manifestSdkId
            channel     = $manifestChannel
            fpc         = [ordered]@{
                version = $manifestFpcVer
            }
            git         = $gitEntry
            host        = [ordered]@{
                os      = $manifestHostOs
                cpu     = $manifestHostCpu
                triplet = $manifestHostTriplet
            }
            crossCpus   = @($crossCpus)
            builtAtUtc  = $manifestBuiltAt
            fileName    = $zip.Name
            sizeBytes   = [int64]$zip.Length
            sha256      = $sha256
            downloadUrl = $downloadUrl
        }
        Write-Host " [+] Indexed Compiler $manifestSdkId (branch: $($gitEntry.ref), commit: $($gitEntry.commitShort), $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    foreach ($archiveItem in $targetUnitsArchives) {
        $zip                  = $archiveItem.Zip
        $manifest             = $archiveItem.Manifest
        $sha256               = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifestFpc          = Get-PropValue $manifest 'fpc' $null
        $manifestGit          = Get-PropValue $manifest 'git' $null
        $manifestTarget       = Get-PropValue $manifest 'target' $null
        $manifestTargetId     = [string](Get-PropValue $manifest 'id' '')
        $manifestChannel      = ([string](Get-PropValue $manifest 'channel' '')).Trim().ToLowerInvariant()
        $manifestFpcVer       = [string](Get-PropValue $manifestFpc 'version' '')
        $manifestTargetOs     = [string](Get-PropValue $manifestTarget 'os' '')
        $manifestTargetCpu    = [string](Get-PropValue $manifestTarget 'cpu' '')
        $manifestTriplet      = [string](Get-PropValue $manifestTarget 'triplet' '')
        $manifestBuiltAt      = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')

        if ([string]::IsNullOrWhiteSpace($manifestTargetId)) {
            throw "component.json in $($zip.Name) has no id."
        }
        if ($null -eq $manifestTarget -or [string]::IsNullOrWhiteSpace($manifestTriplet)) {
            throw "component.json in $($zip.Name) is missing target.triplet."
        }

        if ($targetMap.Contains($manifestTargetId)) {
            $replacedFile = [string]$targetMap[$manifestTargetId].fileName
            if (-not [string]::IsNullOrWhiteSpace($replacedFile) -and ($replacedFile -ne $zip.Name)) {
                $supersededAssets.Add($replacedFile)
            }
            $targetMap.Remove($manifestTargetId)
        }

        $downloadUrl = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
            "https://github.com/$Repository/releases/download/$ReleaseTag/$($zip.Name)"
        } else {
            $zip.Name
        }

        $gitEntry = Convert-IndexEntryGit -GitObj $manifestGit
        $targetMap[$manifestTargetId] = [ordered]@{
            id          = $manifestTargetId
            channel     = $manifestChannel
            fpc         = [ordered]@{
                version = $manifestFpcVer
            }
            git         = $gitEntry
            target      = [ordered]@{
                os      = $manifestTargetOs
                cpu     = $manifestTargetCpu
                triplet = $manifestTriplet
            }
            builtAtUtc  = $manifestBuiltAt
            fileName    = $zip.Name
            sizeBytes   = [int64]$zip.Length
            sha256      = $sha256
            downloadUrl = $downloadUrl
        }
        Write-Host " [+] Indexed Target Units $manifestTargetId (branch: $($gitEntry.ref), commit: $($gitEntry.commitShort), $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    Prune-BuildGroupMap -Map $sdkMap -PlatformKey 'host' -KeepCount $KeepBuilds -SupersededList $supersededAssets
    Prune-BuildGroupMap -Map $targetMap -PlatformKey 'target' -KeepCount $KeepBuilds -SupersededList $supersededAssets

    foreach ($archiveItem in $crossToolsArchives) {
        $zip           = $archiveItem.Zip
        $manifest      = $archiveItem.Manifest
        $sha256        = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifestHost  = Get-PropValue $manifest 'host' $null
        $manifestId    = [string](Get-PropValue $manifest 'id' '')
        $manifestVer   = [string](Get-PropValue $manifest 'version' '')
        $manifestHOs   = [string](Get-PropValue $manifestHost 'os' '')
        $manifestHCpu  = [string](Get-PropValue $manifestHost 'cpu' '')
        $manifestHTrip = [string](Get-PropValue $manifestHost 'triplet' '')
        $manifestTOs   = [string](Get-PropValue $manifest 'targetOs' '')
        $manifestTargs = @(Get-PropValue $manifest 'targets' @() | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $manifestBuilt = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')

        if ([string]::IsNullOrWhiteSpace($manifestId) -or [string]::IsNullOrWhiteSpace($manifestHTrip)) {
            throw "component.json in $($zip.Name) is missing id or host.triplet."
        }
        if ($crossToolsMap.Contains($manifestId)) {
            $replacedFile = [string]$crossToolsMap[$manifestId].fileName
            if (-not [string]::IsNullOrWhiteSpace($replacedFile) -and ($replacedFile -ne $zip.Name)) {
                $supersededAssets.Add($replacedFile)
            }
            $crossToolsMap.Remove($manifestId)
        }
        $downloadUrl = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
            "https://github.com/$Repository/releases/download/$ReleaseTag/$($zip.Name)"
        } else {
            $zip.Name
        }
        $crossToolsMap[$manifestId] = [ordered]@{
            id          = $manifestId
            version     = $manifestVer
            host        = [ordered]@{ os = $manifestHOs; cpu = $manifestHCpu; triplet = $manifestHTrip }
            targetOs    = $manifestTOs
            targets     = $manifestTargs
            builtAtUtc  = $manifestBuilt
            fileName    = $zip.Name
            sizeBytes   = [int64]$zip.Length
            sha256      = $sha256
            downloadUrl = $downloadUrl
        }
        Write-Host " [+] Indexed Cross-Tools $manifestId (host: $manifestHTrip, targetOs: $manifestTOs, $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    foreach ($archiveItem in $sysrootArchives) {
        $zip            = $archiveItem.Zip
        $manifest       = $archiveItem.Manifest
        $sha256         = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifestTarget = Get-PropValue $manifest 'target' $null
        $manifestPaths  = Get-PropValue $manifest 'paths' $null
        $manifestId     = [string](Get-PropValue $manifest 'id' '')
        $manifestBase   = [string](Get-PropValue $manifest 'baseline' '')
        $manifestDistro = [string](Get-PropValue $manifest 'distro' '')
        $manifestTOs    = [string](Get-PropValue $manifestTarget 'os' '')
        $manifestTCpu   = [string](Get-PropValue $manifestTarget 'cpu' '')
        $manifestTTrip  = [string](Get-PropValue $manifestTarget 'triplet' '')
        $manifestDynLnk = [string](Get-PropValue $manifestPaths 'dynamicLinker' '')
        $manifestBuilt  = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')

        if ([string]::IsNullOrWhiteSpace($manifestId) -or [string]::IsNullOrWhiteSpace($manifestTTrip)) {
            throw "component.json in $($zip.Name) is missing id or target.triplet."
        }
        if ($sysrootMap.Contains($manifestId)) {
            $replacedFile = [string]$sysrootMap[$manifestId].fileName
            if (-not [string]::IsNullOrWhiteSpace($replacedFile) -and ($replacedFile -ne $zip.Name)) {
                $supersededAssets.Add($replacedFile)
            }
            $sysrootMap.Remove($manifestId)
        }
        $downloadUrl = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
            "https://github.com/$Repository/releases/download/$ReleaseTag/$($zip.Name)"
        } else {
            $zip.Name
        }
        $sysrootMap[$manifestId] = [ordered]@{
            id            = $manifestId
            baseline      = $manifestBase
            distro        = $manifestDistro
            target        = [ordered]@{ os = $manifestTOs; cpu = $manifestTCpu; triplet = $manifestTTrip }
            dynamicLinker = $manifestDynLnk
            builtAtUtc    = $manifestBuilt
            fileName      = $zip.Name
            sizeBytes     = [int64]$zip.Length
            sha256        = $sha256
            downloadUrl   = $downloadUrl
        }
        Write-Host " [+] Indexed Sysroot $manifestId ($manifestBase, target: $manifestTTrip, $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    foreach ($archiveItem in $docsArchives) {
        $zip             = $archiveItem.Zip
        $manifest        = $archiveItem.Manifest
        $sha256          = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        $manifestFpc     = Get-PropValue $manifest 'fpc' $null
        $manifestGit     = Get-PropValue $manifest 'git' $null
        $manifestDocsId  = [string](Get-PropValue $manifest 'id' '')
        $manifestChannel = ([string](Get-PropValue $manifest 'channel' '')).Trim().ToLowerInvariant()
        $manifestFpcVer  = [string](Get-PropValue $manifestFpc 'version' '')
        $manifestFpcRef  = [string](Get-PropValue $manifestFpc 'ref' '')
        $manifestBuiltAt = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')

        if ([string]::IsNullOrWhiteSpace($manifestDocsId)) {
            throw "component.json in $($zip.Name) has no id."
        }
        if ([string]::IsNullOrWhiteSpace($manifestFpcVer)) {
            throw "component.json in $($zip.Name) is missing fpc.version."
        }

        if ($docsMap.Contains($manifestDocsId)) {
            $replacedFile = [string]$docsMap[$manifestDocsId].fileName
            if (-not [string]::IsNullOrWhiteSpace($replacedFile) -and ($replacedFile -ne $zip.Name)) {
                $supersededAssets.Add($replacedFile)
            }
            $docsMap.Remove($manifestDocsId)
        }

        $downloadUrl = if (-not [string]::IsNullOrWhiteSpace($Repository)) {
            "https://github.com/$Repository/releases/download/$ReleaseTag/$($zip.Name)"
        } else {
            $zip.Name
        }

        $gitEntry = Convert-IndexEntryGit -GitObj $manifestGit
        $docsMap[$manifestDocsId] = [ordered]@{
            id          = $manifestDocsId
            channel     = $manifestChannel
            fpc         = [ordered]@{
                version = $manifestFpcVer
                ref     = $manifestFpcRef
            }
            git         = $gitEntry
            builtAtUtc  = $manifestBuiltAt
            fileName    = $zip.Name
            sizeBytes   = [int64]$zip.Length
            sha256      = $sha256
            downloadUrl = $downloadUrl
        }
        Write-Host " [+] Indexed Documentation $manifestDocsId (FPC $manifestFpcVer, docs: $($gitEntry.ref) @ $($gitEntry.commitShort), $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    Prune-BuildGroupMap -Map $docsMap -KeepCount $KeepBuilds -SupersededList $supersededAssets
}

# Never delete an asset that a remaining entry still downloads
$keptFileNames = @{}
foreach ($kept in $sdkMap.Values) {
    if (-not [string]::IsNullOrWhiteSpace($kept.fileName)) {
        $keptFileNames[$kept.fileName.ToLowerInvariant()] = $true
    }
}
foreach ($kept in $targetMap.Values) {
    if (-not [string]::IsNullOrWhiteSpace($kept.fileName)) {
        $keptFileNames[$kept.fileName.ToLowerInvariant()] = $true
    }
}
foreach ($kept in $crossToolsMap.Values) {
    if (-not [string]::IsNullOrWhiteSpace($kept.fileName)) {
        $keptFileNames[$kept.fileName.ToLowerInvariant()] = $true
    }
}
foreach ($kept in $sysrootMap.Values) {
    if (-not [string]::IsNullOrWhiteSpace($kept.fileName)) {
        $keptFileNames[$kept.fileName.ToLowerInvariant()] = $true
    }
}
foreach ($kept in $docsMap.Values) {
    if (-not [string]::IsNullOrWhiteSpace($kept.fileName)) {
        $keptFileNames[$kept.fileName.ToLowerInvariant()] = $true
    }
}
$staleAssets = @(
    $supersededAssets | Select-Object -Unique | Where-Object { -not $keptFileNames.ContainsKey($_.ToLowerInvariant()) }
)

$needsAssetPublish = (-not $RefreshNotesOnly.IsPresent)
$sortedSdks = @(
    $sdkMap.Values | Sort-Object `
        @{ Expression = { $_.fpc.version } }, `
        @{ Expression = { $_.host.os } }, `
        @{ Expression = { $_.host.cpu } }, `
        @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
        @{ Expression = { $_.id } }
)
$sortedTargets = @(
    $targetMap.Values | Sort-Object `
        @{ Expression = { $_.fpc.version } }, `
        @{ Expression = { $_.target.os } }, `
        @{ Expression = { $_.target.cpu } }, `
        @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
        @{ Expression = { $_.id } }
)
$sortedCrossTools = @(
    $crossToolsMap.Values | Sort-Object `
        @{ Expression = { $_.targetOs } }, `
        @{ Expression = { $_.host.triplet } }, `
        @{ Expression = { $_.id } }
)
$sortedSysroots = @(
    $sysrootMap.Values | Sort-Object `
        @{ Expression = { $_.baseline } }, `
        @{ Expression = { $_.target.triplet } }, `
        @{ Expression = { $_.id } }
)
$sortedDocs = @(
    $docsMap.Values | Sort-Object `
        @{ Expression = { $_.fpc.version } }, `
        @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
        @{ Expression = { $_.id } }
)

if ($needsAssetPublish) {
    $indexObj = [ordered]@{
        schemaVersion = 1
        releaseTag    = $ReleaseTag
        updatedAtUtc  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        compilers     = $sortedSdks
        targetUnits   = $sortedTargets
        crossTools    = $sortedCrossTools
        sysroots      = $sortedSysroots
        docs          = $sortedDocs
    }

    $indexParent = Split-Path -Parent $IndexOutputPath
    if (-not [string]::IsNullOrWhiteSpace($indexParent) -and -not (Test-Path $indexParent)) {
        New-Item -ItemType Directory -Force -Path $indexParent | Out-Null
    }
    $indexJson = ($indexObj | ConvertTo-Json -Depth 6) + "`n"
    [System.IO.File]::WriteAllText($IndexOutputPath, $indexJson, [System.Text.UTF8Encoding]::new($false))
    Write-Host "    Wrote index.json ($($sortedSdks.Count) Compilers, $($sortedTargets.Count) Target Units, $($sortedCrossTools.Count) Cross-Tools, $($sortedSysroots.Count) Sysroots, $($sortedDocs.Count) Documentation) -> $IndexOutputPath" -ForegroundColor Gray
}

$formatNotesScript = Join-Path $ScriptRoot 'format-release-notes.ps1'
& $formatNotesScript `
    -Compilers $sortedSdks `
    -CrossTools $sortedCrossTools `
    -Sysroots $sortedSysroots `
    -Docs $sortedDocs `
    -Repository $Repository `
    -ReleaseTag $ReleaseTag `
    -VersionsPath $VersionsPath `
    -OutputPath $NotesOutputPath | Out-Null

Write-Host "    Wrote release notes -> $NotesOutputPath" -ForegroundColor Gray

if ($DryRun.IsPresent) {
    if ($staleAssets.Count -gt 0) {
        Write-Host "    [DryRun] Would remove $($staleAssets.Count) pruned or replaced asset(s): $($staleAssets -join ', ')" -ForegroundColor DarkGray
    }
    Write-Host " [OK] Dry run completed without modifying GitHub Releases." -ForegroundColor Green
    return
}

if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
    $notesContent = Get-Content -Path $NotesOutputPath -Raw
    [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $notesContent, [System.Text.UTF8Encoding]::new($false))
}

# Create release if it doesn't exist, otherwise update notes (and upload assets when not refresh-only)
$prevErr = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
& gh release view $ReleaseTag --repo $Repository >$null 2>&1
$viewExit = $LASTEXITCODE
$ErrorActionPreference = $prevErr

if ($viewExit -ne 0) {
    if ($RefreshNotesOnly.IsPresent) {
        throw "Release '$ReleaseTag' does not exist on $Repository."
    }
    Write-Host "==> Creating new GitHub Release '$ReleaseTag'..." -ForegroundColor Cyan
    & gh release create $ReleaseTag --repo $Repository --title "Free Pascal SDK" --notes-file $NotesOutputPath
    if ($LASTEXITCODE -ne 0) { throw "gh release create failed" }
} else {
    Write-Host "==> Updating existing GitHub Release '$ReleaseTag'..." -ForegroundColor Cyan
    & gh release edit $ReleaseTag --repo $Repository --title "Free Pascal SDK" --notes-file $NotesOutputPath
    if ($LASTEXITCODE -ne 0) { throw "gh release edit failed" }
}

if ($needsAssetPublish) {
    $assetsToUpload = @()
    foreach ($archiveItem in @($compilerArchives + $targetUnitsArchives + $crossToolsArchives + $sysrootArchives + $docsArchives)) {
        $assetsToUpload += $archiveItem.Zip.FullName
    }
    $assetsToUpload += $IndexOutputPath

    Write-Host "==> Uploading $($assetsToUpload.Count) asset(s) to GitHub Release '$ReleaseTag'..." -ForegroundColor Cyan
    & gh release upload $ReleaseTag @assetsToUpload --repo $Repository --clobber
    if ($LASTEXITCODE -ne 0) { throw "gh release upload failed" }

    # Remove the assets of pruned or replaced builds only after the new assets & index.json are live
    foreach ($staleAsset in $staleAssets) {
        Write-Host "    Removing pruned release asset: $staleAsset" -ForegroundColor DarkGray
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & gh release delete-asset $ReleaseTag $staleAsset --repo $Repository --yes >$null 2>&1
        $ErrorActionPreference = $prevErr
    }

    Write-Host " [OK] Published GitHub Release '$ReleaseTag' and index.json!" -ForegroundColor Green
} else {
    Write-Host " [OK] Refreshed release notes for '$ReleaseTag'!" -ForegroundColor Green
}
