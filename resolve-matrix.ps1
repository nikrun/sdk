<#
.SYNOPSIS
    Resolves upstream Free Pascal Git branch commits and generates the CI build matrix.

.DESCRIPTION
    Reads tracked branches and runner mappings from versions.json, queries upstream
    Git repositories via 'git ls-remote', optionally compares commits against the published
    index.json on GitHub Releases (or a local file), and outputs the filtered build matrix.
    When running inside GitHub Actions, writes 'has_targets' and 'matrix' to GITHUB_OUTPUT and
    appends a Markdown status table to GITHUB_STEP_SUMMARY.

.EXAMPLE
    .\resolve-matrix.ps1
    .\resolve-matrix.ps1 -Branch main,fixes_3_2 -TargetFilter x86_64-win64 -ForceRebuild
    .\resolve-matrix.ps1 -Repository nikrun/sdk
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$Branch = 'all',

    [Parameter()]
    [string]$RepoUrl = '',

    [Parameter()]
    [string]$TargetFilter = 'all',

    [Parameter()]
    [switch]$ForceRebuild,

    [Parameter()]
    [string]$Repository = '',

    [Parameter()]
    [string]$ReleaseTag = 'latest',

    [Parameter()]
    [string]$ExistingIndexPath = '',

    [Parameter()]
    [string]$VersionsPath = '',

    [Parameter()]
    [switch]$PassThru
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ScriptRoot = $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($VersionsPath)) {
    $VersionsPath = Join-Path $ScriptRoot 'versions.json'
}
if ([string]::IsNullOrWhiteSpace($Repository)) {
    $Repository = if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_REPOSITORY)) {
        $env:GITHUB_REPOSITORY
    } else {
        'nikrun/sdk'
    }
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

function Resolve-RemoteBranchCommit {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RemoteRepoUrl,
        [Parameter(Mandatory = $true)]
        [string]$RefName
    )

    if ($RefName -match '^[0-9a-fA-F]{40}$') {
        return $RefName.ToLowerInvariant()
    }

    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $lines = @(& git ls-remote $RemoteRepoUrl "refs/heads/$RefName" "refs/tags/$RefName" "refs/tags/$RefName^{}" 2>&1)
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevErr
    }

    if ($exitCode -ne 0) {
        throw "git ls-remote failed for '$RemoteRepoUrl' ('$RefName'): $($lines -join "`n")"
    }

    $headSha   = $null
    $peeledSha = $null
    $tagSha    = $null
    foreach ($line in $lines) {
        $text = "$line".Trim()
        if ($text -match '^([0-9a-fA-F]{40})\s+(.+)$') {
            $sha = $Matches[1].ToLowerInvariant()
            $ref = $Matches[2].Trim()
            if ($ref -eq "refs/heads/$RefName")       { $headSha   = $sha }
            elseif ($ref -eq "refs/tags/$RefName^{}") { $peeledSha = $sha }
            elseif ($ref -eq "refs/tags/$RefName")    { $tagSha    = $sha }
        }
    }

    if ($headSha)   { return $headSha }
    if ($peeledSha) { return $peeledSha }
    if ($tagSha)    { return $tagSha }

    throw "Branch or tag '$RefName' was not found in Git repository '$RemoteRepoUrl'."
}

if (-not (Test-Path $VersionsPath)) {
    throw "versions.json not found at $VersionsPath"
}
$cfg = Get-Content -Path $VersionsPath -Raw | ConvertFrom-Json

$configuredBranches = @($cfg.branches.PSObject.Properties.Name)
$selectedRaw        = $Branch.Trim()
$repoOverride       = $RepoUrl.Trim()
$targetFilterClean  = $TargetFilter.Trim()
$onlyIfUpdated      = (-not $ForceRebuild.IsPresent)

if ([string]::IsNullOrWhiteSpace($selectedRaw) -or $selectedRaw.ToLowerInvariant() -eq 'all') {
    $selectedBranches = $configuredBranches
} else {
    $selectedBranches = @($selectedRaw.Split(',', [System.StringSplitOptions]::RemoveEmptyEntries) | ForEach-Object { $_.Trim() })
}

# Load existing index.json when incremental update check is active
$existingSdks    = @()
$existingTargets = @()
$existingDocs    = @()
if ($onlyIfUpdated) {
    $tempDownloadedIndex = $null
    $indexToRead         = $ExistingIndexPath

    if ([string]::IsNullOrWhiteSpace($indexToRead) -and -not [string]::IsNullOrWhiteSpace($Repository)) {
        if (Get-Command gh -ErrorAction SilentlyContinue) {
            $tempDownloadedIndex = Join-Path ([System.IO.Path]::GetTempPath()) ("nikrun-existing-sdk-index-{0}.json" -f [guid]::NewGuid().ToString('N'))
            $prevErr = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & gh release download $ReleaseTag --repo $Repository --pattern 'index.json' --output $tempDownloadedIndex --clobber 2>$null
            $dlExit = $LASTEXITCODE
            $ErrorActionPreference = $prevErr
            if ($dlExit -eq 0 -and (Test-Path $tempDownloadedIndex)) {
                $indexToRead = $tempDownloadedIndex
            }
        }
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($indexToRead) -and (Test-Path $indexToRead)) {
            try {
                $existingIdx     = Get-Content -Path $indexToRead -Raw | ConvertFrom-Json
                $existingSdks    = @(Get-PropValue $existingIdx 'compilers' @())
                $existingTargets = @(Get-PropValue $existingIdx 'targetUnits' @())
                $existingDocs    = @(Get-PropValue $existingIdx 'docs' @())
                Write-Host "Loaded $($existingSdks.Count) published Compiler entry/entries, $($existingTargets.Count) Target Units entry/entries, and $($existingDocs.Count) Documentation entry/entries for update comparison." -ForegroundColor Cyan
            } catch {
                Write-Warning "Could not parse existing index.json; treating all branches as needing build."
            }
        } else {
            Write-Host "No existing index.json available for '$ReleaseTag'; all selected branches will be built." -ForegroundColor Yellow
        }
    } finally {
        if ($null -ne $tempDownloadedIndex -and (Test-Path $tempDownloadedIndex)) {
            Remove-Item -Force $tempDownloadedIndex -ErrorAction SilentlyContinue
        }
    }
}

$defaultTargets  = @($cfg.targetRunners.PSObject.Properties.Name)
$defaultDocsRepo = ([string](Get-PropValue $cfg 'defaultDocsRepository' '')).Trim()
$hasTargetFilter = (-not [string]::IsNullOrWhiteSpace($targetFilterClean)) -and ($targetFilterClean.ToLowerInvariant() -ne 'all')
$filterTokens    = @(
    if ($hasTargetFilter) {
        $targetFilterClean.Split(',', [System.StringSplitOptions]::RemoveEmptyEntries) | ForEach-Object { $_.Trim().ToLowerInvariant() }
    }
)

$matchedCandidatesCount = 0
$targetsToBuild         = @()
$docsToBuild            = @()
$summaryLines           = @(
    '### Free Pascal SDK Branch Update Check'
    ''
    '| Branch / Ref | Channel | Upstream Commit | Status | Targets Queued |'
    '| :--- | :--- | :--- | :--- | :--- |'
)
$docsSummaryLines       = @(
    ''
    '### Free Pascal Documentation Update Check'
    ''
    '| Branch / Ref | Channel | Docs Ref | Docs Commit | Status |'
    '| :--- | :--- | :--- | :--- | :--- |'
)

foreach ($branchName in $selectedBranches) {
    $branchCfg = Get-PropValue $cfg.branches $branchName $null
    $branchChannel = if ($null -ne $branchCfg -and -not [string]::IsNullOrWhiteSpace([string](Get-PropValue $branchCfg 'channel' ''))) {
        ([string](Get-PropValue $branchCfg 'channel' '')).Trim().ToLowerInvariant()
    } else {
        'insider'
    }
    if ($branchChannel -notin @('stable', 'insider')) {
        throw "Invalid channel '$branchChannel' configured for branch '$branchName' in versions.json (expected 'stable' or 'insider')."
    }
    $branchRepo = if ($null -ne $branchCfg) { [string](Get-PropValue $branchCfg 'gitRepo' '') } else { '' }

    $effectiveRepoUrl = if (-not [string]::IsNullOrWhiteSpace($repoOverride)) {
        $repoOverride
    } elseif (-not [string]::IsNullOrWhiteSpace($branchRepo)) {
        $branchRepo
    } else {
        [string]$cfg.defaultRepository
    }

    $cfgTargets = @(if ($null -ne $branchCfg) { Get-PropValue $branchCfg 'supportedTargets' @() })
    $supportedTargets = @(
        if ($cfgTargets.Count -gt 0) {
            $cfgTargets
        } else {
            $defaultTargets
        }
    )

    $remoteCommit = Resolve-RemoteBranchCommit -RemoteRepoUrl $effectiveRepoUrl -RefName $branchName
    $shortCommit  = $remoteCommit.Substring(0, 8)
    $safeArtifact = ($branchName -replace '[^A-Za-z0-9._-]', '_')

    $branchQueued = 0
    $branchTotal  = 0

    foreach ($triplet in $supportedTargets) {
        $parts = $triplet -split '-', 2
        if ($parts.Count -ne 2) {
            throw "Invalid target triplet '$triplet' for branch '$branchName' (expected '<cpu>-<os>')."
        }
        $cpu = $parts[0]
        $os  = $parts[1]

        if ($hasTargetFilter) {
            $osCpu       = "$os-$cpu".ToLowerInvariant()
            $cpuOs       = "$cpu-$os".ToLowerInvariant()
            $branchOsCpu = "$($branchName):$osCpu".ToLowerInvariant()
            $branchCpuOs = "$($branchName):$cpuOs".ToLowerInvariant()
            if (($filterTokens -notcontains $osCpu) -and
                ($filterTokens -notcontains $cpuOs) -and
                ($filterTokens -notcontains $branchOsCpu) -and
                ($filterTokens -notcontains $branchCpuOs)) {
                continue
            }
        }

        $runnerName = [string](Get-PropValue $cfg.targetRunners $triplet '')
        if ([string]::IsNullOrWhiteSpace($runnerName)) {
            throw "No GitHub Actions runner configured in versions.json targetRunners for '$triplet'."
        }

        $matchedCandidatesCount++
        $branchTotal++

        if ($onlyIfUpdated) {
            $alreadyPublishedSdk = $existingSdks | Where-Object {
                $entryGit  = Get-PropValue $_ 'git' $null
                $entryHost = Get-PropValue $_ 'host' $null
                (([string](Get-PropValue $_ 'channel' '')).ToLowerInvariant() -eq $branchChannel) -and
                ([string](Get-PropValue $entryGit 'ref' '') -eq $branchName) -and
                ([string](Get-PropValue $entryHost 'triplet' '') -eq $triplet) -and
                (([string](Get-PropValue $entryGit 'commit' '')).ToLowerInvariant() -eq $remoteCommit)
            } | Select-Object -First 1

            $alreadyPublishedTarget = $existingTargets | Where-Object {
                $entryGit    = Get-PropValue $_ 'git' $null
                $entryTarget = Get-PropValue $_ 'target' $null
                (([string](Get-PropValue $_ 'channel' '')).ToLowerInvariant() -eq $branchChannel) -and
                ([string](Get-PropValue $entryGit 'ref' '') -eq $branchName) -and
                ([string](Get-PropValue $entryTarget 'triplet' '') -eq $triplet) -and
                (([string](Get-PropValue $entryGit 'commit' '')).ToLowerInvariant() -eq $remoteCommit)
            } | Select-Object -First 1

            if (($null -ne $alreadyPublishedSdk) -and ($null -ne $alreadyPublishedTarget)) {
                continue
            }
        }

        $branchQueued++
        $targetsToBuild += [ordered]@{
            branch          = $branchName
            channel         = $branchChannel
            artifact_branch = $safeArtifact
            repo_url        = $effectiveRepoUrl
            git_commit      = $remoteCommit
            short_commit    = $shortCommit
            runner          = $runnerName
            target_os       = $os
            target_cpu      = $cpu
        }
    }

    if ($branchTotal -eq 0) {
        $summaryLines += "| ``$branchName`` | ``$branchChannel`` | ``$shortCommit`` | Filtered out | 0 |"
    } elseif ($branchQueued -eq 0) {
        Write-Host " [SKIP] '$branchName' ($branchChannel, $shortCommit) is already up-to-date across all $branchTotal target(s)." -ForegroundColor Green
        $summaryLines += "| ``$branchName`` | ``$branchChannel`` | ``$shortCommit`` | Up-to-date (skipped) | 0 / $branchTotal |"
    } else {
        $reason = if ($onlyIfUpdated) { 'Update detected' } else { 'Rebuild requested' }
        Write-Host " [BUILD] '$branchName' ($branchChannel, $shortCommit): $reason -> queuing $branchQueued / $branchTotal target(s)." -ForegroundColor Cyan
        $summaryLines += "| ``$branchName`` | ``$branchChannel`` | ``$shortCommit`` | **$reason** | **$branchQueued / $branchTotal** |"
    }

    $branchDocsRepo = if ($null -ne $branchCfg) { ([string](Get-PropValue $branchCfg 'docsRepo' '')).Trim() } else { '' }
    $effectiveDocsRepoUrl = if (-not [string]::IsNullOrWhiteSpace($branchDocsRepo)) { $branchDocsRepo } else { $defaultDocsRepo }
    if (($branchTotal -gt 0) -and (-not [string]::IsNullOrWhiteSpace($effectiveDocsRepoUrl))) {
        $cfgDocsRef = if ($null -ne $branchCfg) { ([string](Get-PropValue $branchCfg 'docsRef' '')).Trim() } else { '' }
        $effectiveDocsRef = if (-not [string]::IsNullOrWhiteSpace($cfgDocsRef)) { $cfgDocsRef } else { $branchName }
        $remoteDocsCommit = Resolve-RemoteBranchCommit -RemoteRepoUrl $effectiveDocsRepoUrl -RefName $effectiveDocsRef
        $shortDocsCommit  = $remoteDocsCommit.Substring(0, 8)

        $docsUpToDate = $false
        if ($onlyIfUpdated) {
            $alreadyPublishedDocs = $existingDocs | Where-Object {
                $entryFpc = Get-PropValue $_ 'fpc' $null
                $entryGit = Get-PropValue $_ 'git' $null
                (([string](Get-PropValue $_ 'channel' '')).ToLowerInvariant() -eq $branchChannel) -and
                ([string](Get-PropValue $entryFpc 'ref' '') -eq $branchName) -and
                ([string](Get-PropValue $entryGit 'ref' '') -eq $effectiveDocsRef) -and
                (([string](Get-PropValue $entryGit 'commit' '')).ToLowerInvariant() -eq $remoteDocsCommit)
            } | Select-Object -First 1
            if ($null -ne $alreadyPublishedDocs) {
                $docsUpToDate = $true
            }
        }

        if ($docsUpToDate) {
            Write-Host " [SKIP] Documentation '$branchName' ($branchChannel, $effectiveDocsRef @ $shortDocsCommit) is already up-to-date." -ForegroundColor Green
            $docsSummaryLines += "| ``$branchName`` | ``$branchChannel`` | ``$effectiveDocsRef`` | ``$shortDocsCommit`` | Up-to-date (skipped) |"
        } else {
            $docsReason = if ($onlyIfUpdated) { 'Update detected' } else { 'Rebuild requested' }
            Write-Host " [BUILD] Documentation '$branchName' ($branchChannel, $effectiveDocsRef @ $shortDocsCommit): $docsReason -> queued." -ForegroundColor Cyan
            $docsSummaryLines += "| ``$branchName`` | ``$branchChannel`` | ``$effectiveDocsRef`` | ``$shortDocsCommit`` | **$docsReason** |"
            $docsToBuild += [ordered]@{
                branch            = $branchName
                channel           = $branchChannel
                artifact_branch   = $safeArtifact
                source_repo_url   = $effectiveRepoUrl
                docs_repo_url     = $effectiveDocsRepoUrl
                docs_ref          = $effectiveDocsRef
                docs_commit       = $remoteDocsCommit
                docs_short_commit = $shortDocsCommit
            }
        }
    }
}

if ($matchedCandidatesCount -eq 0) {
    throw "No matrix targets matched branch='$selectedRaw' and target_filter='$targetFilterClean'."
}

if ($docsSummaryLines.Count -gt 5) {
    $summaryLines += $docsSummaryLines
}
$summaryMarkdown = ($summaryLines -join "`n") + "`n"
if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
    [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, $summaryMarkdown, [System.Text.UTF8Encoding]::new($false))
}

$hasTargets = ($targetsToBuild.Count -gt 0)
$json       = @{ include = @($targetsToBuild) } | ConvertTo-Json -Compress -Depth 4
$hasDocs    = ($docsToBuild.Count -gt 0)
$docsJson   = @{ include = @($docsToBuild) } | ConvertTo-Json -Compress -Depth 4

$linuxTargetsSeen    = @{}
$linuxBinutilsList   = @()
foreach ($entry in $targetsToBuild) {
    if ($entry.target_os -eq 'linux') {
        $tripletKey = "$($entry.target_cpu)-$($entry.target_os)"
        if (-not $linuxTargetsSeen.ContainsKey($tripletKey)) {
            $linuxTargetsSeen[$tripletKey] = $true
            $linuxBinutilsList += [ordered]@{
                target_os  = $entry.target_os
                target_cpu = $entry.target_cpu
                runner     = $entry.runner
            }
        }
    }
}
$hasLinuxTargets      = ($linuxBinutilsList.Count -gt 0)
$linuxBinutilsMatrix  = @{ include = @($linuxBinutilsList) } | ConvertTo-Json -Compress -Depth 4
$linuxBinutilsCfg     = Get-PropValue (Get-PropValue $cfg 'bootstrapPackages' $null) 'linuxBinutils' $null
$linuxBinutilsVersion = [string](Get-PropValue $linuxBinutilsCfg 'version' '')
$linuxBinutilsShaFull = ([string](Get-PropValue $linuxBinutilsCfg 'sha512' '')).Trim().ToLowerInvariant()
$linuxBinutilsShaShort = if ($linuxBinutilsShaFull.Length -ge 12) { $linuxBinutilsShaFull.Substring(0, 12) } else { $linuxBinutilsShaFull }

Write-Host "Matrix ($($targetsToBuild.Count) target(s)): $json"
if ($hasDocs) {
    Write-Host "Docs Matrix ($($docsToBuild.Count) branch(es)): $docsJson"
}
if ($hasLinuxTargets) {
    Write-Host "Linux Binutils Matrix ($($linuxBinutilsList.Count) arch(es)): $linuxBinutilsMatrix"
}

if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_OUTPUT)) {
    $outputText = @(
        "has_targets=$($hasTargets.ToString().ToLowerInvariant())"
        "matrix=$json"
        "has_docs=$($hasDocs.ToString().ToLowerInvariant())"
        "docs_matrix=$docsJson"
        "has_linux_targets=$($hasLinuxTargets.ToString().ToLowerInvariant())"
        "linux_binutils_matrix=$linuxBinutilsMatrix"
        "linux_binutils_version=$linuxBinutilsVersion"
        "linux_binutils_sha_short=$linuxBinutilsShaShort"
    ) -join "`n"
    [System.IO.File]::AppendAllText($env:GITHUB_OUTPUT, $outputText + "`n", [System.Text.UTF8Encoding]::new($false))
}

if ($PassThru) {
    return [PSCustomObject]@{
        HasTargets             = $hasTargets
        TargetsCount           = $targetsToBuild.Count
        MatrixJson             = $json
        HasDocs                = $hasDocs
        DocsCount              = $docsToBuild.Count
        DocsMatrixJson         = $docsJson
        HasLinuxTargets        = $hasLinuxTargets
        LinuxBinutilsMatrix    = $linuxBinutilsMatrix
        LinuxBinutilsVersion   = $linuxBinutilsVersion
        LinuxBinutilsShaShort  = $linuxBinutilsShaShort
        SummaryMarkdown        = $summaryMarkdown
    }
}
