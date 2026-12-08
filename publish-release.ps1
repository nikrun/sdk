<#
.SYNOPSIS
    Generates index.json and release-notes.md and publishes FreePascal SDK archives to GitHub Releases.

.DESCRIPTION
    Merges newly built nikrun-fpc-sdk-*.zip archives (reading sdk-manifest.json directly from each ZIP)
    with an existing index.json from GitHub Releases (or -ExistingIndexPath), writes the updated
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

function Read-ZipManifestJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ZipPath
    )
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $entry = $archive.GetEntry('sdk-manifest.json')
        if ($null -eq $entry) {
            throw "sdk-manifest.json missing inside $([System.IO.Path]::GetFileName($ZipPath))"
        }
        $stream = $entry.Open()
        try {
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::UTF8)
            try {
                $rawJson = $reader.ReadToEnd()
                return ($rawJson | ConvertFrom-Json)
            } finally {
                $reader.Dispose()
            }
        } finally {
            $stream.Dispose()
        }
    } finally {
        $archive.Dispose()
    }
}

if (-not $RefreshNotesOnly.IsPresent) {
    New-Item -ItemType Directory -Force -Path $InputDir | Out-Null
}

$zips = @(
    if (Test-Path $InputDir) {
        Get-ChildItem -Path $InputDir -Filter 'nikrun-fpc-sdk-*.zip' -ErrorAction SilentlyContinue
    }
)

if ((-not $RefreshNotesOnly.IsPresent) -and ($zips.Count -eq 0)) {
    throw "No FPC SDK zip artifacts were found in '$InputDir' to publish."
}

$repoDisplay = if (-not [string]::IsNullOrWhiteSpace($Repository)) { $Repository } else { 'local' }
if ($RefreshNotesOnly.IsPresent) {
    Write-Host "==> Refreshing release notes for '$ReleaseTag' ($repoDisplay) from existing index.json..." -ForegroundColor Cyan
} else {
    Write-Host "==> Preparing release '$ReleaseTag' ($repoDisplay) with $($zips.Count) SDK archive(s)..." -ForegroundColor Cyan
}

# Load existing index.json from local file or GitHub Release so partial branch/target runs merge cleanly
$sdkMap              = [ordered]@{}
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

try {
    if (-not [string]::IsNullOrWhiteSpace($indexSourcePath) -and (Test-Path $indexSourcePath)) {
        try {
            $existingIdx = Get-Content -Path $indexSourcePath -Raw | ConvertFrom-Json
            foreach ($entry in @(Get-PropValue $existingIdx 'sdks' @())) {
                $fpcObj            = Get-PropValue $entry 'fpc' $null
                $gitObj            = Get-PropValue $entry 'git' $null
                $targetObj         = Get-PropValue $entry 'target' $null
                $gitRepoVal        = [string](Get-PropValue $gitObj 'repo' '')
                $gitCommitVal      = [string](Get-PropValue $gitObj 'commit' '')
                $gitCommitShortVal = [string](Get-PropValue $gitObj 'commitShort' '')
                if ([string]::IsNullOrWhiteSpace($gitCommitShortVal) -and $gitCommitVal.Length -ge 8) {
                    $gitCommitShortVal = $gitCommitVal.Substring(0, 8)
                }
                $gitCommitDateVal  = ConvertTo-IsoUtc (Get-PropValue $gitObj 'commitDate' '')
                $entrySdkId        = [string](Get-PropValue $entry 'id' '')

                $sdkMap[$entrySdkId] = [ordered]@{
                    id          = $entrySdkId
                    fpc         = [ordered]@{
                        version = [string](Get-PropValue $fpcObj 'version' '')
                    }
                    git         = [ordered]@{
                        repo        = $gitRepoVal
                        ref         = [string](Get-PropValue $gitObj 'ref' '')
                        commit      = $gitCommitVal
                        commitShort = $gitCommitShortVal
                        commitDate  = $gitCommitDateVal
                    }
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
            Write-Host "    Loaded $($sdkMap.Count) existing SDK entry/entries from '$ReleaseTag'." -ForegroundColor Gray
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

if ($RefreshNotesOnly.IsPresent -and ($sdkMap.Count -eq 0)) {
    throw "Cannot refresh release notes: no existing index.json entries found for release '$ReleaseTag'."
}

$supersededAssets = [System.Collections.Generic.List[string]]::new()

if (-not $RefreshNotesOnly.IsPresent) {
    foreach ($zip in $zips) {
        $sha256 = (Get-FileHash -Path $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()

        $manifest           = Read-ZipManifestJson -ZipPath $zip.FullName
        $manifestFpc        = Get-PropValue $manifest 'fpc' $null
        $manifestGit        = Get-PropValue $manifest 'git' $null
        $manifestTarget     = Get-PropValue $manifest 'target' $null
        $manifestSdkId      = [string](Get-PropValue $manifest 'id' '')
        $manifestFpcVer     = [string](Get-PropValue $manifestFpc 'version' '')
        $manifestGitRepo    = [string](Get-PropValue $manifestGit 'repo' '')
        $manifestGitRef     = [string](Get-PropValue $manifestGit 'ref' '')
        $manifestGitCommit  = [string](Get-PropValue $manifestGit 'commit' '')
        $manifestShortSha   = [string](Get-PropValue $manifestGit 'commitShort' '')
        if ([string]::IsNullOrWhiteSpace($manifestShortSha) -and $manifestGitCommit.Length -ge 8) {
            $manifestShortSha = $manifestGitCommit.Substring(0, 8)
        }
        $manifestCommitDate = ConvertTo-IsoUtc (Get-PropValue $manifestGit 'commitDate' '')
        $manifestTargetOs   = [string](Get-PropValue $manifestTarget 'os' '')
        $manifestTargetCpu  = [string](Get-PropValue $manifestTarget 'cpu' '')
        $manifestTriplet    = [string](Get-PropValue $manifestTarget 'triplet' '')
        $manifestBuiltAt    = ConvertTo-IsoUtc (Get-PropValue $manifest 'builtAtUtc' '')

        if ([string]::IsNullOrWhiteSpace($manifestSdkId)) {
            throw "sdk-manifest.json in $($zip.Name) has no id."
        }

        # Older builds of the same version and triplet stay; only a rebuild of the same id (same commit)
        # replaces its entry. Pruning to -KeepBuilds follows after all archives are merged.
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

        $sdkMap[$manifestSdkId] = [ordered]@{
            id          = $manifestSdkId
            fpc         = [ordered]@{
                version = $manifestFpcVer
            }
            git         = [ordered]@{
                repo        = $manifestGitRepo
                ref         = $manifestGitRef
                commit      = $manifestGitCommit
                commitShort = $manifestShortSha
                commitDate  = $manifestCommitDate
            }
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
        Write-Host " [+] Indexed $manifestSdkId (branch: $manifestGitRef, commit: $manifestShortSha, $([math]::Round($zip.Length / 1MB, 2)) MB)" -ForegroundColor Green
    }

    # Keep the newest -KeepBuilds builds per (fpc.version, target.triplet), the key nik resolves builds by.
    # builtAtUtc is ISO 8601 UTC, so ordinal string order is time order.
    $buildGroups = [ordered]@{}
    foreach ($candidate in $sdkMap.Values) {
        $groupKey = ('{0}|{1}' -f $candidate.fpc.version, $candidate.target.triplet).ToLowerInvariant()
        if (-not $buildGroups.Contains($groupKey)) {
            $buildGroups[$groupKey] = [System.Collections.Generic.List[object]]::new()
        }
        $buildGroups[$groupKey].Add($candidate)
    }
    foreach ($groupKey in $buildGroups.Keys) {
        $newestFirst = @(
            $buildGroups[$groupKey] | Sort-Object `
                @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
                @{ Expression = { [string]$_.id }; Ascending = $true }
        )
        for ($i = $KeepBuilds; $i -lt $newestFirst.Count; $i++) {
            $pruned = $newestFirst[$i]
            Write-Host " [-] Pruned $($pruned.id) (built $($pruned.builtAtUtc); keeping $KeepBuilds per version and target)" -ForegroundColor DarkGray
            if (-not [string]::IsNullOrWhiteSpace($pruned.fileName)) {
                $supersededAssets.Add($pruned.fileName)
            }
            $sdkMap.Remove([string]$pruned.id)
        }
    }
}

# Never delete an asset that a remaining entry still downloads
$keptFileNames = @{}
foreach ($kept in $sdkMap.Values) {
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
        @{ Expression = { $_.target.os } }, `
        @{ Expression = { $_.target.cpu } }, `
        @{ Expression = { [string]$_.builtAtUtc }; Descending = $true }, `
        @{ Expression = { $_.id } }
)

if ($needsAssetPublish) {
    $indexObj = [ordered]@{
        schemaVersion = 1
        releaseTag    = $ReleaseTag
        updatedAtUtc  = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        sdks          = $sortedSdks
    }

    $indexParent = Split-Path -Parent $IndexOutputPath
    if (-not [string]::IsNullOrWhiteSpace($indexParent) -and -not (Test-Path $indexParent)) {
        New-Item -ItemType Directory -Force -Path $indexParent | Out-Null
    }
    $indexJson = ($indexObj | ConvertTo-Json -Depth 6) + "`n"
    [System.IO.File]::WriteAllText($IndexOutputPath, $indexJson, [System.Text.UTF8Encoding]::new($false))
    Write-Host "    Wrote index.json ($($sortedSdks.Count) SDK entries) -> $IndexOutputPath" -ForegroundColor Gray
}

$formatNotesScript = Join-Path $ScriptRoot 'format-release-notes.ps1'
& $formatNotesScript `
    -Sdks $sortedSdks `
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
    & gh release create $ReleaseTag --repo $Repository --title "FreePascal SDKs" --notes-file $NotesOutputPath
    if ($LASTEXITCODE -ne 0) { throw "gh release create failed" }
} else {
    Write-Host "==> Updating existing GitHub Release '$ReleaseTag'..." -ForegroundColor Cyan
    & gh release edit $ReleaseTag --repo $Repository --title "FreePascal SDKs" --notes-file $NotesOutputPath
    if ($LASTEXITCODE -ne 0) { throw "gh release edit failed" }
}

if ($needsAssetPublish) {
    $assetsToUpload = @()
    $assetsToUpload += @(Get-ChildItem -Path $InputDir -Filter 'nikrun-fpc-sdk-*.zip' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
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
