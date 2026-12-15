<#
.SYNOPSIS
    Builds a portable Free Pascal Documentation SDK component archive (kind: docs) for the Nikrun ecosystem.

.DESCRIPTION
    Resolves the configured Free Pascal source branch (to determine the matching FPC version from
    compiler/version.pas) and documentation Git reference from versions.json, fetches the documentation
    content via a minimal Git sparse checkout (xml/, examples/, tex/, syntax/, ObjectPascal.ebnf, LICENSE),
    packages it alongside license notices and component.json (schemaVersion 1, kind "docs"), and writes
    dist/nikrun-fpc-docs-<fpcVersion>-<docsCommitShort>.zip.

.EXAMPLE
    .\build-docs.ps1
    .\build-docs.ps1 -Branch main
    .\build-docs.ps1 -Branch release_3_2_4 -VerifySourceOnly
#>
[CmdletBinding()]
param(
    [Parameter()]
    [Alias('GitRef', 'Ref')]
    [string]$Branch = '',

    [Parameter()]
    [ValidateSet('', 'stable', 'insider')]
    [string]$Channel = '',

    [Parameter()]
    [string]$FpcVersion = '',

    [Parameter()]
    [Alias('SourceRepo')]
    [string]$SourceRepoUrl = '',

    [Parameter()]
    [Alias('DocsRepo', 'RepoUrl', 'Url')]
    [string]$DocsRepoUrl = '',

    [Parameter()]
    [string]$DocsRef = '',

    [Parameter()]
    [Alias('Commit')]
    [string]$DocsCommit = '',

    [Parameter()]
    [string]$OutputDir = '',

    [Parameter()]
    [string]$WorkDir = '',

    [Parameter()]
    [switch]$SkipZip,

    [Parameter()]
    [switch]$VerifySourceOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ScriptRoot = $PSScriptRoot
$RepoRoot   = $ScriptRoot

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $RepoRoot 'dist'
}
if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    $WorkDir = Join-Path $RepoRoot '.work'
}

function Write-Step([string]$Message) {
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Write-Info([string]$Message) {
    Write-Host "    $Message" -ForegroundColor Gray
}

function Write-Success([string]$Message) {
    Write-Host " [OK] $Message" -ForegroundColor Green
}

function Get-HostOs {
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        if ($IsWindows) { return 'win64' }
        if ($IsLinux)   { return 'linux' }
        if ($IsMacOS)   { return 'darwin' }
    }
    if ($env:OS -match 'Windows') { return 'win64' }
    throw "Unable to detect host operating system."
}

function Get-ShortStringHash([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash  = $sha.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()).Substring(0, 8)
    } finally {
        $sha.Dispose()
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

function Assert-ValidGitRepository {
    param([string]$RepositoryUrl)

    if ([string]::IsNullOrWhiteSpace($RepositoryUrl)) {
        throw "Git repository URL must not be empty."
    }

    $isLocalDir  = Test-Path -LiteralPath $RepositoryUrl -PathType Container
    $isRemoteUrl = ($RepositoryUrl -match '^(https?|ssh|git)://[^\s]+$') -or
                   ($RepositoryUrl -match '^git@[^:\s]+:[^\s]+$')

    if (-not $isLocalDir -and -not $isRemoteUrl) {
        throw "Invalid Git repository URL or path: '$RepositoryUrl'."
    }

    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $probeOut = & git ls-remote $RepositoryUrl HEAD 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevErr
    }

    if ($exitCode -ne 0) {
        $errDetail = ($probeOut | ForEach-Object { "$_" }) -join "`n"
        throw "URL '$RepositoryUrl' is not a valid or reachable Git repository.`n$errDetail"
    }
}

function Ensure-GitSparseCheckout {
    param(
        [Parameter(Mandatory = $true)][string]$RepoUrl,
        [Parameter(Mandatory = $true)][string]$RefName,
        [Parameter(Mandatory = $true)][string]$CachePrefix,
        [Parameter(Mandatory = $true)][string[]]$SparsePatterns
    )

    $safeRef = ($RefName -replace '[^A-Za-z0-9._-]', '_')
    if ($safeRef.Length -gt 28) {
        $safeRef = $safeRef.Substring(0, 28)
    }
    $repoHash = Get-ShortStringHash ($RepoUrl.ToLowerInvariant())
    $cacheDir = Join-Path $WorkDir "$CachePrefix-$safeRef-$repoHash"
    $gitDir   = Join-Path $cacheDir '.git'

    if (-not (Test-Path $gitDir)) {
        if (Test-Path $cacheDir) {
            Remove-Item -Recurse -Force $cacheDir
        }
        New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null

        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & git -C $cacheDir init -q | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "git init failed in '$cacheDir'." }
            & git -C $cacheDir remote add origin $RepoUrl | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "git remote add failed for '$RepoUrl'." }
        } finally {
            $ErrorActionPreference = $prevErr
        }
    } else {
        $prevErr = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & git -C $cacheDir remote set-url origin $RepoUrl | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "git remote set-url failed for '$RepoUrl'." }
        } finally {
            $ErrorActionPreference = $prevErr
        }
    }

    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & git -C $cacheDir sparse-checkout set --no-cone @SparsePatterns | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "git sparse-checkout set failed in '$cacheDir'."
        }
        & git -C $cacheDir fetch --depth 1 --filter=blob:none origin $RefName | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "git fetch failed for ref '$RefName' from '$RepoUrl'."
        }
        & git -C $cacheDir checkout -f -q FETCH_HEAD | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "git checkout failed for ref '$RefName' from '$RepoUrl'."
        }
    } finally {
        $ErrorActionPreference = $prevErr
    }

    return $cacheDir
}

function Resolve-FpcVersionFromSourceRepo {
    param(
        [Parameter(Mandatory = $true)][string]$RepoUrl,
        [Parameter(Mandatory = $true)][string]$RefName
    )

    Write-Step "Resolving Free Pascal version from compiler/version.pas ($RefName)..."
    Assert-ValidGitRepository -RepositoryUrl $RepoUrl
    $verDir = Ensure-GitSparseCheckout `
        -RepoUrl        $RepoUrl `
        -RefName        $RefName `
        -CachePrefix    'src-ver' `
        -SparsePatterns @('/compiler/version.pas')

    $versionPas = Join-Path $verDir 'compiler\version.pas'
    if (-not (Test-Path -LiteralPath $versionPas -PathType Leaf)) {
        throw "Failed to fetch compiler/version.pas from '$RepoUrl' (ref '$RefName')."
    }

    $versionContent = Get-Content -Path $versionPas -Raw
    $verMatch   = [regex]::Match($versionContent, "(?m)^\s*version_nr\s*=\s*'(\d+)'\s*;")
    $relMatch   = [regex]::Match($versionContent, "(?m)^\s*release_nr\s*=\s*'(\d+)'\s*;")
    $patchMatch = [regex]::Match($versionContent, "(?m)^\s*patch_nr\s*=\s*'(\d+)'\s*;")
    $minorMatch = [regex]::Match($versionContent, "(?m)^\s*minorpatch\s*=\s*'([A-Za-z0-9._-]*)'\s*;")

    if (-not ($verMatch.Success -and $relMatch.Success -and $patchMatch.Success)) {
        throw "Unable to parse Free Pascal version constants from '$versionPas'."
    }

    $versionNr  = $verMatch.Groups[1].Value
    $releaseNr  = $relMatch.Groups[1].Value
    $patchNr    = $patchMatch.Groups[1].Value
    $minorPatch = if ($minorMatch.Success) { $minorMatch.Groups[1].Value } else { '' }
    return "$versionNr.$releaseNr.$patchNr$minorPatch"
}

function Get-GitCommitMetadata {
    param([Parameter(Mandatory = $true)][string]$RepoDir)

    $prevErr = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $commitLines = @(& git -C $RepoDir rev-parse HEAD 2>$null)
        $revExit     = $LASTEXITCODE
        $dateLines   = @(& git -C $RepoDir show -s --format=%cI HEAD 2>$null)
    } finally {
        $ErrorActionPreference = $prevErr
    }

    $commitFull = $commitLines | Select-Object -First 1
    $dateRaw    = $dateLines | Select-Object -First 1
    if ($revExit -ne 0 -or [string]::IsNullOrWhiteSpace($commitFull)) {
        throw "Failed to determine Git commit SHA in '$RepoDir'."
    }
    $commitFull  = $commitFull.Trim().ToLowerInvariant()
    $commitShort = if ($commitFull.Length -ge 8) { $commitFull.Substring(0, 8) } else { $commitFull }

    $commitDateUtc = ''
    if (-not [string]::IsNullOrWhiteSpace($dateRaw)) {
        try {
            $commitDateUtc = [DateTimeOffset]::Parse($dateRaw.Trim(), [System.Globalization.CultureInfo]::InvariantCulture).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        } catch {
            $commitDateUtc = $dateRaw.Trim()
        }
    }

    return [PSCustomObject]@{
        CommitFull  = $commitFull
        CommitShort = $commitShort
        CommitDate  = $commitDateUtc
    }
}

function New-PortableZipArchive {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$ArchivePath,
        [Parameter(Mandatory = $true)][string]$Label
    )
    Write-Step "Creating portable $Label archive: $ArchivePath"
    if (Test-Path $ArchivePath) {
        Remove-Item -Force $ArchivePath
    }

    $hostOs = Get-HostOs
    if ($hostOs -eq 'win64' -and (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
        Push-Location $SourceDir
        try {
            & tar.exe -a -cf $ArchivePath * | Out-Host
            if ($LASTEXITCODE -ne 0) {
                throw "tar.exe failed to create zip archive $ArchivePath"
            }
        } finally {
            Pop-Location
        }
    } elseif ($hostOs -ne 'win64' -and (Get-Command zip -ErrorAction SilentlyContinue)) {
        Push-Location $SourceDir
        try {
            & zip -rq $ArchivePath . | Out-Host
            if ($LASTEXITCODE -ne 0) {
                throw "zip failed to create archive $ArchivePath"
            }
        } finally {
            Pop-Location
        }
    } else {
        Compress-Archive -Path (Join-Path $SourceDir '*') -DestinationPath $ArchivePath -Force
    }

    $hash   = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $sizeMb = [math]::Round((Get-Item $ArchivePath).Length / 1MB, 2)
    Write-Success "Archive created: $ArchivePath ($sizeMb MB)"
    Write-Success "SHA256         : $hash"
}

# 1. Load versions.json & resolve Free Pascal branch, channel, source repo & documentation repo/ref
$VersionsFile = Join-Path $ScriptRoot 'versions.json'
if (-not (Test-Path $VersionsFile)) {
    throw "versions.json not found at: $VersionsFile"
}
$VersionsConfig = Get-Content $VersionsFile -Raw | ConvertFrom-Json

$EffectiveBranch = if (-not [string]::IsNullOrWhiteSpace($Branch)) { $Branch.Trim() } else { [string]$VersionsConfig.defaultBranch }
$BranchesMap     = Get-PropValue $VersionsConfig 'branches' $null
$BranchConfig    = if ($null -ne $BranchesMap) { Get-PropValue $BranchesMap $EffectiveBranch $null } else { $null }

$EffectiveChannel = if (-not [string]::IsNullOrWhiteSpace($Channel)) {
    $Channel.Trim().ToLowerInvariant()
} elseif ($null -ne $BranchConfig -and -not [string]::IsNullOrWhiteSpace([string](Get-PropValue $BranchConfig 'channel' ''))) {
    ([string](Get-PropValue $BranchConfig 'channel' '')).Trim().ToLowerInvariant()
} else {
    'insider'
}
if ($EffectiveChannel -notin @('stable', 'insider')) {
    throw "Invalid channel '$EffectiveChannel' for branch '$EffectiveBranch' (expected 'stable' or 'insider')."
}

$EffectiveSourceRepoUrl = if (-not [string]::IsNullOrWhiteSpace($SourceRepoUrl)) {
    $SourceRepoUrl.Trim()
} elseif ($null -ne $BranchConfig -and -not [string]::IsNullOrWhiteSpace([string](Get-PropValue $BranchConfig 'gitRepo' ''))) {
    ([string](Get-PropValue $BranchConfig 'gitRepo' '')).Trim()
} else {
    ([string](Get-PropValue $VersionsConfig 'defaultRepository' '')).Trim()
}

$EffectiveDocsRepoUrl = if (-not [string]::IsNullOrWhiteSpace($DocsRepoUrl)) {
    $DocsRepoUrl.Trim()
} elseif ($null -ne $BranchConfig -and -not [string]::IsNullOrWhiteSpace([string](Get-PropValue $BranchConfig 'docsRepo' ''))) {
    ([string](Get-PropValue $BranchConfig 'docsRepo' '')).Trim()
} else {
    ([string](Get-PropValue $VersionsConfig 'defaultDocsRepository' '')).Trim()
}
if ([string]::IsNullOrWhiteSpace($EffectiveDocsRepoUrl)) {
    throw "Documentation Git repository URL is not configured (pass -DocsRepoUrl or set defaultDocsRepository in versions.json)."
}

$EffectiveDocsRef = if (-not [string]::IsNullOrWhiteSpace($DocsRef)) {
    $DocsRef.Trim()
} elseif ($null -ne $BranchConfig -and -not [string]::IsNullOrWhiteSpace([string](Get-PropValue $BranchConfig 'docsRef' ''))) {
    ([string](Get-PropValue $BranchConfig 'docsRef' '')).Trim()
} else {
    $EffectiveBranch
}

$DocsFetchTarget = if (-not [string]::IsNullOrWhiteSpace($DocsCommit)) { $DocsCommit.Trim() } else { $EffectiveDocsRef }

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

# 2. Resolve FPC version (if not provided) and fetch documentation via sparse checkout
$EffectiveFpcVersion = $FpcVersion.Trim()
if ([string]::IsNullOrWhiteSpace($EffectiveFpcVersion)) {
    if ([string]::IsNullOrWhiteSpace($EffectiveSourceRepoUrl)) {
        throw "Source repository URL is required to resolve FPC version (pass -FpcVersion or configure defaultRepository)."
    }
    $EffectiveFpcVersion = Resolve-FpcVersionFromSourceRepo -RepoUrl $EffectiveSourceRepoUrl -RefName $EffectiveBranch
}

Write-Step "Validating documentation Git repository..."
Assert-ValidGitRepository -RepositoryUrl $EffectiveDocsRepoUrl
Write-Success "Verified reachable Git repository: $EffectiveDocsRepoUrl"

Write-Step "Fetching Free Pascal documentation ('$DocsFetchTarget')..."
$docsRoot = Ensure-GitSparseCheckout `
    -RepoUrl        $EffectiveDocsRepoUrl `
    -RefName        $DocsFetchTarget `
    -CachePrefix    'docs' `
    -SparsePatterns @('/xml/**', '/examples/**', '/syntax/**', '/tex/**', '/ObjectPascal.ebnf', '/LICENSE')

$DocsMeta        = Get-GitCommitMetadata -RepoDir $docsRoot
$docsCommitFull  = $DocsMeta.CommitFull
$docsCommitShort = $DocsMeta.CommitShort
$docsCommitDate  = $DocsMeta.CommitDate
$DocsId          = "nikrun-fpc-docs-$EffectiveFpcVersion-$docsCommitShort"

Write-Step "Nikrun Free Pascal Documentation Builder"
Write-Info "FPC Version    : $EffectiveFpcVersion (branch: $EffectiveBranch)"
Write-Info "Channel        : $EffectiveChannel"
Write-Info "Docs Repo      : $EffectiveDocsRepoUrl"
Write-Info "Docs Ref       : $EffectiveDocsRef"
Write-Info "Docs Commit    : $docsCommitFull ($docsCommitShort)"
if (-not [string]::IsNullOrWhiteSpace($docsCommitDate)) {
    Write-Info "Commit Date    : $docsCommitDate"
}
Write-Info "Component ID   : $DocsId"

if ($VerifySourceOnly) {
    Write-Success "Documentation source verification completed (-VerifySourceOnly)."
    return [PSCustomObject]@{
        DocsId          = $DocsId
        Channel         = $EffectiveChannel
        FpcVersion      = $EffectiveFpcVersion
        SourceBranch    = $EffectiveBranch
        DocsRepo        = $EffectiveDocsRepoUrl
        DocsRef         = $EffectiveDocsRef
        DocsCommit      = $docsCommitFull
        DocsCommitShort = $docsCommitShort
        DocsCommitDate  = $docsCommitDate
        DocsRoot        = $docsRoot
    }
}

# 3. Verify fetched documentation tree and stage component layout
foreach ($requiredDir in @('xml', 'examples', 'tex', 'syntax')) {
    $dirPath = Join-Path $docsRoot $requiredDir
    if (-not (Test-Path -LiteralPath $dirPath -PathType Container)) {
        throw "Fetched documentation tree is missing directory '$requiredDir/' in '$docsRoot'."
    }
}
foreach ($requiredFile in @('xml\system.xml', 'xml\sysutils.xml', 'tex\ref.tex', 'ObjectPascal.ebnf')) {
    $filePath = Join-Path $docsRoot $requiredFile
    if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
        throw "Fetched documentation tree is missing required file '$requiredFile' in '$docsRoot'."
    }
}

$StageDir      = Join-Path $WorkDir "stage\$DocsId"
$StageLicenses = Join-Path $StageDir 'licenses'
if (Test-Path $StageDir) {
    Write-Info "Cleaning previous staging directory: $StageDir"
    Remove-Item -Recurse -Force $StageDir
}
New-Item -ItemType Directory -Force -Path $StageDir, $StageLicenses | Out-Null

Write-Step "Staging documentation content (xml, examples, tex, syntax, ObjectPascal.ebnf)..."
foreach ($dirName in @('xml', 'examples', 'tex', 'syntax')) {
    Copy-Item -Path (Join-Path $docsRoot $dirName) -Destination $StageDir -Recurse -Force
}
Copy-Item -Path (Join-Path $docsRoot 'ObjectPascal.ebnf') -Destination (Join-Path $StageDir 'ObjectPascal.ebnf') -Force

# Bundle upstream documentation and pipeline license texts into licenses/
$upstreamLic = Join-Path $docsRoot 'LICENSE'
if (Test-Path -LiteralPath $upstreamLic -PathType Leaf) {
    Copy-Item -Path $upstreamLic -Destination (Join-Path $StageLicenses 'COPYING.FPC-Docs-GPLv2.txt') -Force
}
$pipelineLic = Join-Path $ScriptRoot 'LICENSE'
if (Test-Path -LiteralPath $pipelineLic -PathType Leaf) {
    Copy-Item -Path $pipelineLic -Destination (Join-Path $StageLicenses 'COPYING.GPLv3.txt') -Force
}

$NoticeText = @(
    "Nikrun Free Pascal Documentation ($DocsId)"
    "========================================="
    ""
    "Upstream Free Pascal Documentation Repository : $EffectiveDocsRepoUrl"
    "Upstream Git Branch / Ref                     : $EffectiveDocsRef"
    "Upstream Git Commit SHA                       : $docsCommitFull"
    "Target Free Pascal Version                    : $EffectiveFpcVersion ($EffectiveBranch)"
    ""
    "Component Licenses:"
    "- Free Pascal Documentation (xml, tex, syntax, examples) : GNU Library General Public License v2.0 or later (LGPL-2.0-or-later) / GNU GPL v2.0 (see COPYING.FPC-Docs-GPLv2.txt and individual file headers)"
    "- Nikrun SDK Build Pipeline                              : GNU General Public License v3.0 or later (https://github.com/nikrun/sdk)"
) -join "`n"
[System.IO.File]::WriteAllText((Join-Path $StageLicenses 'THIRD-PARTY-NOTICES.txt'), $NoticeText + "`n", [System.Text.UTF8Encoding]::new($false))

# 4. Write component.json (schemaVersion 1, kind docs)
$BuiltAtUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
$Manifest = [ordered]@{
    schemaVersion = 1
    kind          = 'docs'
    id            = $DocsId
    channel       = $EffectiveChannel
    fpc           = [ordered]@{
        version = $EffectiveFpcVersion
        ref     = $EffectiveBranch
    }
    git           = [ordered]@{
        repo        = $EffectiveDocsRepoUrl
        ref         = $EffectiveDocsRef
        commit      = $docsCommitFull
        commitShort = $docsCommitShort
        commitDate  = $docsCommitDate
    }
    builtAtUtc    = $BuiltAtUtc
    paths         = [ordered]@{
        xml      = 'xml'
        examples = 'examples'
        tex      = 'tex'
        syntax   = 'syntax'
        grammar  = 'ObjectPascal.ebnf'
    }
}
$ManifestPath = Join-Path $StageDir 'component.json'
[System.IO.File]::WriteAllText($ManifestPath, ($Manifest | ConvertTo-Json -Depth 5) + "`n", [System.Text.UTF8Encoding]::new($false))
Write-Success "Created Documentation component.json: $ManifestPath"

# 5. Create portable ZIP archive
$ZipFilePath = Join-Path $OutputDir "$DocsId.zip"
if (-not $SkipZip) {
    New-PortableZipArchive -SourceDir $StageDir -ArchivePath $ZipFilePath -Label 'Documentation'
}

Write-Host "`nFree Pascal Documentation build completed successfully!" -ForegroundColor Green
return [PSCustomObject]@{
    DocsId      = $DocsId
    StageDir    = $StageDir
    ZipFilePath = if (-not $SkipZip) { $ZipFilePath } else { $null }
    Manifest    = $Manifest
}
