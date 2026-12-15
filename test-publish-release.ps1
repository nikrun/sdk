<#
.SYNOPSIS
    Tests the index.json merge of publish-release.ps1 without GitHub access.

.DESCRIPTION
    Builds small fake SDK component archives (only component.json inside), runs
    publish-release.ps1 -DryRun several times in a row with the previous index.json as input, and checks:
    older builds of the same FPC version and triplet stay in the index, -KeepBuilds prunes the oldest
    builds and their assets, a rebuild of the same commit replaces its entry, dates are ISO 8601 UTC
    (also when read from older index.json files), and the release notes show the newest build only.

.EXAMPLE
    .\test-publish-release.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$PublishScript = Join-Path $PSScriptRoot 'publish-release.ps1'
$Repository    = 'nikrun/sdk'
$UrlPrefix     = "https://github.com/$Repository/releases/download/latest/"

$script:Failures = [System.Collections.Generic.List[string]]::new()
$script:Checks   = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    $script:Checks++
    if (-not $Condition) {
        $script:Failures.Add($Message)
        Write-Host "   [FAIL] $Message" -ForegroundColor Red
    }
}

function Assert-Equal {
    param([object]$Expected, [object]$Actual, [string]$Message)
    Assert-True ([string]$Expected -ceq [string]$Actual) "$Message (expected '$Expected', got '$Actual')"
}

function New-Commit {
    param([string]$Digit)
    return ($Digit * 40)
}

function New-FakeSdkZip {
    param(
        [string]$Dir,
        [string]$FpcVersion,
        [string]$Commit,
        [string]$Triplet,
        [string]$BuiltAtUtc,
        [string]$GitRef = 'main',
        [string]$Channel = 'insider'
    )
    $short   = $Commit.Substring(0, 8)
    $sdkId   = "nikrun-fpc-sdk-$FpcVersion-$short-$Triplet"
    $cpu, $os = $Triplet -split '-', 2
    $crossCpu = if ($cpu -eq 'aarch64') { 'x86_64' } else { 'aarch64' }
    $crossBin = if ($os -eq 'win64') { "bin/$Triplet/ppcross" + $(if ($crossCpu -eq 'x86_64') { 'x64.exe' } else { 'a64.exe' }) } else { "bin/$Triplet/ppcross" + $(if ($crossCpu -eq 'x86_64') { 'x64' } else { 'a64' }) }
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'compiler'
        id            = $sdkId
        channel       = $Channel
        fpc           = [ordered]@{
            version = $FpcVersion
        }
        git           = [ordered]@{
            repo        = 'https://gitlab.com/freepascal.org/fpc/source.git'
            ref         = $GitRef
            commit      = $Commit
            commitShort = $short
            commitDate  = '2026-11-29T21:23:42Z'
        }
        host          = [ordered]@{
            os      = $os
            cpu     = $cpu
            triplet = $Triplet
        }
        builtAtUtc    = $BuiltAtUtc
        paths         = [ordered]@{
            crossCompilers = [ordered]@{
                $crossCpu = $crossBin
            }
        }
    }
    $zipPath = Join-Path $Dir "$sdkId.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry('component.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try {
            # Unique content per build, so every archive has its own SHA-256
            $writer.Write(($manifest | ConvertTo-Json -Depth 5))
        } finally {
            $writer.Dispose()
        }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ SdkId = $sdkId; FileName = "$sdkId.zip"; Sha256 = $sha; Short = $short }
}

function New-FakeTargetZip {
    param(
        [string]$Dir,
        [string]$FpcVersion,
        [string]$Commit,
        [string]$Triplet,
        [string]$BuiltAtUtc,
        [string]$GitRef = 'main',
        [string]$Channel = 'insider'
    )
    $short   = $Commit.Substring(0, 8)
    $targetId = "nikrun-fpc-target-$FpcVersion-$short-$Triplet"
    $cpu, $os = $Triplet -split '-', 2
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'targetunits'
        id            = $targetId
        channel       = $Channel
        fpc           = [ordered]@{
            version = $FpcVersion
        }
        git           = [ordered]@{
            repo        = 'https://gitlab.com/freepascal.org/fpc/source.git'
            ref         = $GitRef
            commit      = $Commit
            commitShort = $short
            commitDate  = '2026-11-29T21:23:42Z'
        }
        target        = [ordered]@{
            os      = $os
            cpu     = $cpu
            triplet = $Triplet
        }
        builtAtUtc    = $BuiltAtUtc
        paths         = [ordered]@{
            units = "units/$Triplet"
        }
    }
    $zipPath = Join-Path $Dir "$targetId.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry('component.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try {
            $writer.Write(($manifest | ConvertTo-Json -Depth 4))
        } finally {
            $writer.Dispose()
        }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ TargetId = $targetId; FileName = "$targetId.zip"; Sha256 = $sha; Short = $short }
}

function New-FakeCrossToolsZip {
    param(
        [string]$Dir,
        [string]$Version,
        [string]$HostTriplet,
        [string]$BuiltAtUtc
    )
    $toolsId = "nikrun-cross-tools-linux-$Version-$HostTriplet"
    $cpu, $os = $HostTriplet -split '-', 2
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'crosstools'
        id            = $toolsId
        version       = $Version
        host          = [ordered]@{
            os      = $os
            cpu     = $cpu
            triplet = $HostTriplet
        }
        targetOs      = 'linux'
        targets       = @('x86_64-linux', 'aarch64-linux')
        builtAtUtc    = $BuiltAtUtc
        paths         = [ordered]@{
            bin      = 'bin'
            prefixes = [ordered]@{
                'x86_64-linux'  = 'x86_64-linux-'
                'aarch64-linux' = 'aarch64-linux-'
            }
        }
    }
    $zipPath = Join-Path $Dir "$toolsId.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry('component.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try { $writer.Write(($manifest | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ ToolsId = $toolsId; FileName = "$toolsId.zip"; Sha256 = $sha }
}

function New-FakeSysrootZip {
    param(
        [string]$Dir,
        [string]$Baseline,
        [string]$Triplet,
        [string]$BuiltAtUtc
    )
    $sysId = "nikrun-sysroot-$Baseline-$Triplet"
    $cpu, $os = $Triplet -split '-', 2
    $dyn = if ($cpu -eq 'aarch64') { '/lib/ld-linux-aarch64.so.1' } else { '/lib64/ld-linux-x86-64.so.2' }
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'sysroot'
        id            = $sysId
        baseline      = $Baseline
        distro        = 'debian-11'
        target        = [ordered]@{
            os      = $os
            cpu     = $cpu
            triplet = $Triplet
        }
        builtAtUtc    = $BuiltAtUtc
        paths         = [ordered]@{
            sysroot       = 'sysroot'
            dynamicLinker = $dyn
        }
    }
    $zipPath = Join-Path $Dir "$sysId.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry('component.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try { $writer.Write(($manifest | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ SysrootId = $sysId; FileName = "$sysId.zip"; Sha256 = $sha }
}

function New-FakeDocsZip {
    param(
        [string]$Dir,
        [string]$FpcVersion,
        [string]$Commit,
        [string]$BuiltAtUtc,
        [string]$FpcRef = 'main',
        [string]$DocsRef = 'main',
        [string]$Channel = 'insider'
    )
    $short  = $Commit.Substring(0, 8)
    $docsId = "nikrun-fpc-docs-$FpcVersion-$short"
    $manifest = [ordered]@{
        schemaVersion = 1
        kind          = 'docs'
        id            = $docsId
        channel       = $Channel
        fpc           = [ordered]@{
            version = $FpcVersion
            ref     = $FpcRef
        }
        git           = [ordered]@{
            repo        = 'https://gitlab.com/freepascal.org/fpc/documentation.git'
            ref         = $DocsRef
            commit      = $Commit
            commitShort = $short
            commitDate  = '2026-12-01T12:00:00Z'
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
    $zipPath = Join-Path $Dir "$docsId.zip"
    if (Test-Path $zipPath) { Remove-Item -Force $zipPath }
    $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry('component.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try { $writer.Write(($manifest | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ DocsId = $docsId; FileName = "$docsId.zip"; Sha256 = $sha; Short = $short }
}

# Runs publish-release.ps1 -DryRun on InputDir, merging ExistingIndex; returns the raw and parsed index,
# the notes and the script's host output.
function Invoke-Publish {
    param(
        [string]$Name,
        [string]$InputDir,
        # A path that does not exist means a first release without index.json
        [string]$ExistingIndex = (Join-Path $script:WorkDir 'no-index.json'),
        [int]$KeepBuilds = 10
    )
    $indexPath = Join-Path $script:WorkDir "$Name.index.json"
    $notesPath = Join-Path $script:WorkDir "$Name.notes.md"
    $params = @{
        InputDir          = $InputDir
        Repository        = $Repository
        ExistingIndexPath = $ExistingIndex
        IndexOutputPath   = $indexPath
        NotesOutputPath   = $notesPath
        KeepBuilds        = $KeepBuilds
        DryRun            = $true
    }
    $output = (& $PublishScript @params 6>&1 | Out-String)
    $raw    = [System.IO.File]::ReadAllText($indexPath)
    $parsed = $raw | ConvertFrom-Json
    return [PSCustomObject]@{
        Path          = $indexPath
        Raw           = $raw
        SchemaVersion = $parsed.schemaVersion
        Compilers     = @($parsed.compilers)
        TargetUnits   = @($parsed.targetUnits)
        CrossTools    = @($parsed.crossTools)
        Sysroots      = @($parsed.sysroots)
        Docs          = @($parsed.docs)
        Notes         = [System.IO.File]::ReadAllText($notesPath)
        Output        = $output
    }
}

function Get-Entry {
    param([object]$Run, [string]$SdkId)
    return @($Run.Compilers | Where-Object { $_.id -eq $SdkId })
}

function Get-TargetEntry {
    param([object]$Run, [string]$TargetId)
    return @($Run.TargetUnits | Where-Object { $_.id -eq $TargetId })
}

function Get-DocsEntry {
    param([object]$Run, [string]$DocsId)
    return @($Run.Docs | Where-Object { $_.id -eq $DocsId })
}

# Raw text of a string field of one entry (pwsh 7 would turn dates into [DateTime] when parsing)
function Get-RawField {
    param([object]$Run, [string]$SdkId, [string]$Field)
    $doc = $Run.Raw
    $id  = [regex]::new("`"id`":\s*`"$([regex]::Escape($SdkId))`"").Match($doc)
    if (-not $id.Success) { return $null }
    $at   = $id.Index
    $next = [regex]::new('(?s)"id":\s*"').Match($doc, $at + $id.Length)
    $slice = if ($next.Success) { $doc.Substring($at, $next.Index - $at) } else { $doc.Substring($at) }
    $m = [regex]::new("`"$Field`":\s*`"([^`"]*)`"").Match($slice)
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

function New-InputDir {
    param([string]$Name)
    $dir = Join-Path $script:WorkDir $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

$script:WorkDir = Join-Path ([System.IO.Path]::GetTempPath()) ("nikrun-publish-test-{0}" -f [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $script:WorkDir | Out-Null

$prevStepSummary = $env:GITHUB_STEP_SUMMARY
$fakeStepSummary = Join-Path $script:WorkDir 'step-summary.md'
$env:GITHUB_STEP_SUMMARY = $fakeStepSummary

try {
    Write-Host '==> Run 1: first build of 3.3.1 x86_64-linux and aarch64-darwin (Compilers + Target Units)' -ForegroundColor Cyan
    $in1   = New-InputDir 'in1'
    $a1    = New-FakeSdkZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'a') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-01T00:10:00Z'
    $t1    = New-FakeTargetZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'a') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-01T00:10:00Z'
    $mac1  = New-FakeSdkZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'f') -Triplet 'aarch64-darwin' -BuiltAtUtc '2026-12-01T00:20:00Z'
    $tmac1 = New-FakeTargetZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'f') -Triplet 'aarch64-darwin' -BuiltAtUtc '2026-12-01T00:20:00Z'
    $run1  = Invoke-Publish -Name 'run1' -InputDir $in1
    Assert-Equal 1 $run1.SchemaVersion 'run 1 writes schemaVersion 1'
    Assert-Equal 2 $run1.Compilers.Count 'run 1 indexes both Compiler archives'
    Assert-Equal 2 $run1.TargetUnits.Count 'run 1 indexes both Target Units archives'
    Assert-Equal 'x86_64-linux' (Get-Entry $run1 $a1.SdkId)[0].host.triplet 'run 1 records host.triplet on Compiler entry'
    Assert-Equal 'insider' (Get-Entry $run1 $a1.SdkId)[0].channel 'run 1 records channel on Compiler entry'
    Assert-Equal 'insider' (Get-TargetEntry $run1 $t1.TargetId)[0].channel 'run 1 records channel on Target Units entry'
    Assert-True ($run1.Notes.Contains('| Version | Channel | Date | Git |')) 'run 1 notes include Channel column'
    Assert-True ($run1.Notes.Contains('| **3.3.1** | `insider` |')) 'run 1 notes render channel cell'
    Assert-Equal 'aarch64' (Get-Entry $run1 $a1.SdkId)[0].crossCpus[0] 'run 1 records crossCpus on Compiler entry'
    Assert-Equal "$($UrlPrefix)$($t1.FileName)" (Get-TargetEntry $run1 $t1.TargetId)[0].downloadUrl 'run 1 download URL names Target Units archive'
    Assert-Equal "$($UrlPrefix)$($a1.FileName)" (Get-RawField $run1 $a1.SdkId 'downloadUrl') 'run 1 download URL names the archive of the commit'
    Assert-Equal $a1.Sha256 (Get-RawField $run1 $a1.SdkId 'sha256') 'run 1 computes sha256 of the first archive'
    Assert-Equal $mac1.Sha256 (Get-RawField $run1 $mac1.SdkId 'sha256') 'run 1 computes sha256 of the second archive'
    Assert-True (-not $run1.Notes.Contains('.sha256')) 'run 1 notes do not mention .sha256 sidecar files'
    Assert-Equal '2026-12-01T00:10:00Z' (Get-RawField $run1 $a1.SdkId 'builtAtUtc') 'run 1 writes builtAtUtc as ISO 8601 UTC'
    Assert-Equal '2026-11-29T21:23:42Z' (Get-RawField $run1 $a1.SdkId 'commitDate') 'run 1 writes git.commitDate as ISO 8601 UTC'

    Write-Host '==> Run 2: rebuild of x86_64-linux from a new commit keeps the old build' -ForegroundColor Cyan
    $in2  = New-InputDir 'in2'
    $a2   = New-FakeSdkZip -Dir $in2 -FpcVersion '3.3.1' -Commit (New-Commit 'b') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-02T00:10:00Z'
    $t2   = New-FakeTargetZip -Dir $in2 -FpcVersion '3.3.1' -Commit (New-Commit 'b') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-02T00:10:00Z'
    $run2 = Invoke-Publish -Name 'run2' -InputDir $in2 -ExistingIndex $run1.Path
    Assert-Equal 3 $run2.Compilers.Count 'run 2 keeps the earlier Compiler builds next to the new one'
    Assert-Equal 3 $run2.TargetUnits.Count 'run 2 keeps the earlier Target Units builds next to the new one'
    Assert-Equal 1 @(Get-Entry $run2 $a1.SdkId).Count 'run 2 keeps the pinned older build'
    Assert-Equal 1 @(Get-Entry $run2 $a2.SdkId).Count 'run 2 adds the new build'
    foreach ($field in 'id', 'commit', 'sha256', 'builtAtUtc', 'downloadUrl') {
        Assert-True (-not [string]::IsNullOrWhiteSpace((Get-RawField $run2 $a1.SdkId $field))) "run 2 keeps $field of the older build"
    }
    Assert-Equal "$($UrlPrefix)$($a1.FileName)" (Get-RawField $run2 $a1.SdkId 'downloadUrl') 'run 2 keeps the download URL of the older build'
    Assert-Equal $a1.Sha256 (Get-RawField $run2 $a1.SdkId 'sha256') 'run 2 keeps the sha256 of the older build'
    Assert-Equal '2026-12-01T00:10:00Z' (Get-RawField $run2 $a1.SdkId 'builtAtUtc') 'run 2 reads back an ISO builtAtUtc unchanged'
    Assert-True ($run2.Output -notmatch 'Would remove') 'run 2 removes no asset'
    Assert-True ($run2.Notes.Contains($a2.Short)) 'run 2 notes show the newest commit'
    Assert-True (-not $run2.Notes.Contains($a1.Short)) 'run 2 notes leave the older build out of the table'
    # nik picks the highest builtAtUtc as plain text; it must be the new build
    $linux = @($run2.Compilers | Where-Object { $_.host.triplet -eq 'x86_64-linux' } | ForEach-Object { Get-RawField $run2 $_.id 'builtAtUtc' } | Sort-Object -Descending)
    Assert-Equal '2026-12-02T00:10:00Z' $linux[0] 'run 2 newest builtAtUtc by text order is the new build'

    Write-Host '==> Run 3: -KeepBuilds 2 prunes the oldest build and its assets' -ForegroundColor Cyan
    $in3  = New-InputDir 'in3'
    $a3   = New-FakeSdkZip -Dir $in3 -FpcVersion '3.3.1' -Commit (New-Commit 'c') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-03T00:10:00Z'
    $t3   = New-FakeTargetZip -Dir $in3 -FpcVersion '3.3.1' -Commit (New-Commit 'c') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-03T00:10:00Z'
    $run3 = Invoke-Publish -Name 'run3' -InputDir $in3 -ExistingIndex $run2.Path -KeepBuilds 2
    Assert-Equal 0 @(Get-Entry $run3 $a1.SdkId).Count 'run 3 prunes the oldest Compiler build'
    Assert-Equal 0 @(Get-TargetEntry $run3 $t1.TargetId).Count 'run 3 prunes the oldest Target Units build'
    Assert-Equal 1 @(Get-Entry $run3 $a2.SdkId).Count 'run 3 keeps the second newest build'
    Assert-Equal 1 @(Get-Entry $run3 $a3.SdkId).Count 'run 3 adds the new build'
    Assert-Equal 1 @(Get-Entry $run3 $mac1.SdkId).Count 'run 3 leaves other triplets alone'
    Assert-Equal 1 @(Get-TargetEntry $run3 $tmac1.TargetId).Count 'run 3 leaves other Target Units triplets alone'
    Assert-True ($run3.Output -match 'Would remove 2 ') 'run 3 removes both pruned archives (Compiler + Target Units)'
    Assert-True ($run3.Output.Contains($a1.FileName) -and $run3.Output.Contains($t1.FileName) -and (-not $run3.Output.Contains('.sha256'))) 'run 3 removes only the archives of the pruned build'

    Write-Host '==> Run 4: rebuild of the same commit replaces its entry' -ForegroundColor Cyan
    $in4  = New-InputDir 'in4'
    $a2b  = New-FakeSdkZip -Dir $in4 -FpcVersion '3.3.1' -Commit (New-Commit 'b') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-02T09:00:00Z'
    $run4 = Invoke-Publish -Name 'run4' -InputDir $in4 -ExistingIndex $run2.Path
    Assert-Equal 3 $run4.Compilers.Count 'run 4 does not duplicate the rebuilt commit'
    Assert-Equal '2026-12-02T09:00:00Z' (Get-RawField $run4 $a2.SdkId 'builtAtUtc') 'run 4 takes the rebuilt entry'
    Assert-Equal $a2b.Sha256 (Get-RawField $run4 $a2.SdkId 'sha256') 'run 4 takes the sha256 of the rebuild'
    Assert-Equal 1 @(Get-Entry $run4 $a1.SdkId).Count 'run 4 keeps the older commit'
    Assert-True ($run4.Output -notmatch 'Would remove') 'run 4 does not delete the overwritten archive'

    Write-Host '==> Run 5: dates in the form older index.json files contain' -ForegroundColor Cyan
    $legacyIndex = Join-Path $script:WorkDir 'legacy.index.json'
    $legacyJson = @'
{
  "schemaVersion": 1,
  "releaseTag": "latest",
  "updatedAtUtc": "2026-12-03T00:42:29Z",
  "compilers": [
    {
      "id": "nikrun-fpc-sdk-3.3.1-dddddddd-x86_64-linux",
      "channel": "insider",
      "fpc": {
        "version": "3.3.1"
      },
      "git": {
        "repo": "https://gitlab.com/freepascal.org/fpc/source.git",
        "ref": "main",
        "commit": "dddddddddddddddddddddddddddddddddddddddd",
        "commitShort": "dddddddd",
        "commitDate": "05/15/2021 15:38:31"
      },
      "host": {
        "os": "linux",
        "cpu": "x86_64",
        "triplet": "x86_64-linux"
      },
      "crossCpus": ["aarch64"],
      "builtAtUtc": "11/13/2026 08:30:24",
      "fileName": "nikrun-fpc-sdk-3.3.1-dddddddd-x86_64-linux.zip",
      "sizeBytes": 1,
      "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
      "downloadUrl": "https://github.com/nikrun/sdk/releases/download/latest/nikrun-fpc-sdk-3.3.1-dddddddd-x86_64-linux.zip"
    }
  ]
}
'@
    [System.IO.File]::WriteAllText($legacyIndex, $legacyJson)
    $in5  = New-InputDir 'in5'
    $e1   = New-FakeSdkZip -Dir $in5 -FpcVersion '3.3.1' -Commit (New-Commit 'e') -Triplet 'x86_64-linux' -BuiltAtUtc '2027-01-02T00:10:00Z'
    $run5 = Invoke-Publish -Name 'run5' -InputDir $in5 -ExistingIndex $legacyIndex
    $legacyId = 'nikrun-fpc-sdk-3.3.1-dddddddd-x86_64-linux'
    Assert-Equal '2026-11-13T08:30:24Z' (Get-RawField $run5 $legacyId 'builtAtUtc') 'run 5 rewrites an MM/dd/yyyy builtAtUtc as ISO 8601 UTC'
    Assert-Equal '2021-05-15T15:38:31Z' (Get-RawField $run5 $legacyId 'commitDate') 'run 5 rewrites an MM/dd/yyyy git.commitDate as ISO 8601 UTC'
    $years = @($run5.Compilers | ForEach-Object { Get-RawField $run5 $_.id 'builtAtUtc' } | Sort-Object -Descending)
    Assert-Equal '2027-01-02T00:10:00Z' $years[0] 'run 5 text order of builtAtUtc holds across the turn of the year'
    Assert-True ($run5.Notes.Contains($e1.Short) -and -not $run5.Notes.Contains('dddddddd')) 'run 5 notes show the newest build'

    Write-Host '==> Notes from an older index.json with two builds around the turn of the year' -ForegroundColor Cyan
    $twoBuilds = $legacyJson.Replace('"compilers": [', @'
"compilers": [
    {
      "id": "nikrun-fpc-sdk-3.3.1-99999999-x86_64-linux",
      "channel": "insider",
      "fpc": {
        "version": "3.3.1"
      },
      "git": {
        "ref": "main",
        "commit": "9999999999999999999999999999999999999999",
        "commitShort": "99999999"
      },
      "host": {
        "triplet": "x86_64-linux"
      },
      "builtAtUtc": "01/02/2027 00:10:00",
      "sizeBytes": 1
    },
'@)
    $twoBuildsIndex = Join-Path $script:WorkDir 'two-builds.index.json'
    [System.IO.File]::WriteAllText($twoBuildsIndex, $twoBuilds)
    $notes = & (Join-Path $PSScriptRoot 'format-release-notes.ps1') -IndexPath $twoBuildsIndex -Repository $Repository
    Assert-True ($notes.Contains('99999999') -and -not $notes.Contains('dddddddd')) 'notes pick the newest build by time, not by MM/dd/yyyy text'

    Assert-True (-not (Test-Path $fakeStepSummary)) 'dry run does not write to GITHUB_STEP_SUMMARY'

    Write-Host '==> Run 6: Cross-Tools and Sysroot components index cleanly and persist across Compiler publishes' -ForegroundColor Cyan
    $in6Tools = New-InputDir 'in6-tools'
    $ct1 = New-FakeCrossToolsZip -Dir $in6Tools -Version '2.45.1' -HostTriplet 'x86_64-win64' -BuiltAtUtc '2026-12-10T10:00:00Z'
    $sr1 = New-FakeSysrootZip -Dir $in6Tools -Baseline 'glibc2.31' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-10T10:05:00Z'
    $run6 = Invoke-Publish -Name 'run6' -InputDir $in6Tools -ExistingIndex $run1.Path
    Assert-Equal 1 $run6.CrossTools.Count 'run 6 indexes Cross-Tools'
    Assert-Equal 1 $run6.Sysroots.Count 'run 6 indexes Sysroot'
    Assert-Equal $ct1.ToolsId $run6.CrossTools[0].id 'run 6 records Cross-Tools ID'
    Assert-Equal $sr1.SysrootId $run6.Sysroots[0].id 'run 6 records Sysroot ID'
    Assert-Equal '/lib64/ld-linux-x86-64.so.2' $run6.Sysroots[0].dynamicLinker 'run 6 records dynamicLinker'
    Assert-True (($run6.Notes -match '\*\*1\*\* Cross-Tools') -and ($run6.Notes -match '\*\*1\*\* Sysroot')) 'run 6 notes mention cross-tools and sysroots'

    $in6SdkOnly = New-InputDir 'in6-sdk'
    $sdk6 = New-FakeSdkZip -Dir $in6SdkOnly -FpcVersion '3.3.1' -Commit (New-Commit '9') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-11T00:00:00Z'
    $run6Persist = Invoke-Publish -Name 'run6b' -InputDir $in6SdkOnly -ExistingIndex $run6.Path
    Assert-Equal 1 $run6Persist.CrossTools.Count 'subsequent Compiler publish preserves Cross-Tools entries'
    Assert-Equal 1 $run6Persist.Sysroots.Count 'subsequent Compiler publish preserves Sysroot entries'

    Write-Host '==> Run 7: index keys follow the SDK components contract' -ForegroundColor Cyan
    $run7Doc = $run6Persist.Raw | ConvertFrom-Json
    $run7Keys = @($run7Doc.PSObject.Properties.Name)
    foreach ($key in 'compilers', 'targetUnits', 'crossTools', 'sysroots', 'docs') {
        Assert-True ($run7Keys -contains $key) "index.json has top-level key '$key'"
    }
    foreach ($key in 'sdks', 'targets') {
        Assert-True ($run7Keys -notcontains $key) "index.json has no legacy top-level key '$key'"
    }

    Write-Host '==> Run 8: an index.json with the old keys is not merged (no fallback)' -ForegroundColor Cyan
    $oldKeysIndex = Join-Path $script:WorkDir 'old-keys.index.json'
    [System.IO.File]::WriteAllText($oldKeysIndex, $legacyJson.Replace('"compilers": [', '"sdks": ['))
    $in8  = New-InputDir 'in8'
    $g1   = New-FakeSdkZip -Dir $in8 -FpcVersion '3.3.1' -Commit (New-Commit '1') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-12T00:00:00Z'
    $run8 = Invoke-Publish -Name 'run8' -InputDir $in8 -ExistingIndex $oldKeysIndex
    Assert-Equal 1 $run8.Compilers.Count 'run 8 indexes only the new Compiler archive'
    Assert-Equal 0 @(Get-Entry $run8 $legacyId).Count 'run 8 ignores entries under the old key sdks'

    Write-Host '==> Run 9: component.json in a single top-level directory is read' -ForegroundColor Cyan
    $in9 = New-InputDir 'in9'
    $nestedId  = 'nikrun-fpc-target-3.3.1-22222222-x86_64-win64'
    $nestedZip = Join-Path $in9 "$nestedId.zip"
    $nestedManifest = [ordered]@{
        schemaVersion = 1
        kind          = 'targetunits'
        id            = $nestedId
        channel       = 'stable'
        fpc           = [ordered]@{ version = '3.2.4' }
        git           = [ordered]@{ ref = 'release_3_2_4'; commit = (New-Commit '2'); commitShort = '22222222' }
        target        = [ordered]@{ os = 'win64'; cpu = 'x86_64'; triplet = 'x86_64-win64' }
        builtAtUtc    = '2026-12-12T01:00:00Z'
    }
    $archive = [System.IO.Compression.ZipFile]::Open($nestedZip, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        $entry  = $archive.CreateEntry("$nestedId/component.json")
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try { $writer.Write(($nestedManifest | ConvertTo-Json -Depth 4)) } finally { $writer.Dispose() }
        $null = $archive.CreateEntry("$nestedId/units/x86_64-win64/system.ppu")
    } finally {
        $archive.Dispose()
    }
    $run9 = Invoke-Publish -Name 'run9' -InputDir $in9
    Assert-Equal 1 @(Get-TargetEntry $run9 $nestedId).Count 'run 9 indexes Target Units with component.json in a top-level directory'
    Assert-Equal 'stable' (Get-TargetEntry $run9 $nestedId)[0].channel 'run 9 preserves stable channel on Target Units'

    Write-Host '==> Run 10: archives with a wrong or missing kind, or an old manifest name, are rejected' -ForegroundColor Cyan
    function Test-PublishRejects {
        param([string]$Name, [string]$FileName, [string]$EntryName, [object]$Manifest, [string]$ExpectedMessage)
        $dir = New-InputDir $Name
        $zipPath = Join-Path $dir $FileName
        $archive = [System.IO.Compression.ZipFile]::Open($zipPath, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            $entry  = $archive.CreateEntry($EntryName)
            $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
            try { $writer.Write(($Manifest | ConvertTo-Json -Depth 4)) } finally { $writer.Dispose() }
        } finally {
            $archive.Dispose()
        }
        $message = ''
        try {
            Invoke-Publish -Name $Name -InputDir $dir | Out-Null
        } catch {
            $message = $_.Exception.Message
        }
        Assert-True ($message -like "*$ExpectedMessage*") "$Name is rejected with '$ExpectedMessage' (got '$message')"
    }
    $wrongKind = [ordered]@{ schemaVersion = 1; kind = 'crosstools'; id = 'nikrun-fpc-target-3.3.1-33333333-x86_64-linux' }
    Test-PublishRejects -Name 'reject-wrong-kind' -FileName 'nikrun-fpc-target-3.3.1-33333333-x86_64-linux.zip' -EntryName 'component.json' `
        -Manifest $wrongKind -ExpectedMessage 'describes Cross-Tools, expected Target Units'
    $noKind = [ordered]@{ schemaVersion = 1; id = 'nikrun-sysroot-glibc2.31-x86_64-linux' }
    Test-PublishRejects -Name 'reject-no-kind' -FileName 'nikrun-sysroot-glibc2.31-x86_64-linux.zip' -EntryName 'component.json' `
        -Manifest $noKind -ExpectedMessage 'has no kind'
    $oldKind = [ordered]@{ schemaVersion = 1; kind = 'cross-tools'; id = 'nikrun-cross-tools-linux-2.45.1-x86_64-win64' }
    Test-PublishRejects -Name 'reject-old-kind' -FileName 'nikrun-cross-tools-linux-2.45.1-x86_64-win64.zip' -EntryName 'component.json' `
        -Manifest $oldKind -ExpectedMessage "unknown kind 'cross-tools'"
    $oldName = [ordered]@{ schemaVersion = 1; id = 'nikrun-fpc-sdk-3.3.1-44444444-x86_64-linux' }
    Test-PublishRejects -Name 'reject-old-name' -FileName 'nikrun-fpc-sdk-3.3.1-44444444-x86_64-linux.zip' -EntryName 'sdk-manifest.json' `
        -Manifest $oldName -ExpectedMessage 'component.json missing'
    $noChannel = [ordered]@{ schemaVersion = 1; kind = 'compiler'; id = 'nikrun-fpc-sdk-3.2.4-55555555-x86_64-linux' }
    Test-PublishRejects -Name 'reject-no-channel' -FileName 'nikrun-fpc-sdk-3.2.4-55555555-x86_64-linux.zip' -EntryName 'component.json' `
        -Manifest $noChannel -ExpectedMessage 'has no channel'
    $badChannel = [ordered]@{ schemaVersion = 1; kind = 'targetunits'; id = 'nikrun-fpc-target-3.2.4-66666666-x86_64-linux'; channel = 'nightly' }
    Test-PublishRejects -Name 'reject-bad-channel' -FileName 'nikrun-fpc-target-3.2.4-66666666-x86_64-linux.zip' -EntryName 'component.json' `
        -Manifest $badChannel -ExpectedMessage "invalid channel 'nightly'"
    $docsWrongKind = [ordered]@{ schemaVersion = 1; kind = 'compiler'; id = 'nikrun-fpc-docs-3.3.1-77777777'; channel = 'insider' }
    Test-PublishRejects -Name 'reject-docs-wrong-kind' -FileName 'nikrun-fpc-docs-3.3.1-77777777.zip' -EntryName 'component.json' `
        -Manifest $docsWrongKind -ExpectedMessage 'describes Compiler, expected Documentation'
    $docsNoChannel = [ordered]@{ schemaVersion = 1; kind = 'docs'; id = 'nikrun-fpc-docs-3.3.1-88888888' }
    Test-PublishRejects -Name 'reject-docs-no-channel' -FileName 'nikrun-fpc-docs-3.3.1-88888888.zip' -EntryName 'component.json' `
        -Manifest $docsNoChannel -ExpectedMessage 'has no channel'
    $docsBadChannel = [ordered]@{ schemaVersion = 1; kind = 'docs'; id = 'nikrun-fpc-docs-3.3.1-99999999'; channel = 'nightly' }
    Test-PublishRejects -Name 'reject-docs-bad-channel' -FileName 'nikrun-fpc-docs-3.3.1-99999999.zip' -EntryName 'component.json' `
        -Manifest $docsBadChannel -ExpectedMessage "invalid channel 'nightly'"

    Write-Host '==> Run 11: resolve-matrix.ps1 checks compilers and targetUnits (no fallback to old keys)' -ForegroundColor Cyan
    $resolveScript = Join-Path $PSScriptRoot 'resolve-matrix.ps1'
    $commit11      = New-Commit '7'
    $versions11    = Join-Path $script:WorkDir 'versions-run11.json'
    $versions11Obj = [ordered]@{
        schemaVersion     = 2
        defaultRepository = 'https://example.invalid/fpc/source.git'
        defaultBranch     = $commit11
        branches          = [ordered]@{
            $commit11 = [ordered]@{
                channel          = 'stable'
                supportedTargets = @('x86_64-linux')
            }
        }
        bootstrapPackages = [ordered]@{
            linuxBinutils = [ordered]@{
                version = '2.45.1'
                sha512  = ('ab' * 64)
            }
        }
        targetRunners     = [ordered]@{
            'x86_64-linux' = 'ubuntu-24.04'
        }
    }
    [System.IO.File]::WriteAllText($versions11, ($versions11Obj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    $in11   = New-InputDir 'in11'
    $null   = New-FakeSdkZip -Dir $in11 -FpcVersion '3.2.4' -Commit $commit11 -GitRef $commit11 -Channel 'stable' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-12T02:00:00Z'
    $null   = New-FakeTargetZip -Dir $in11 -FpcVersion '3.2.4' -Commit $commit11 -GitRef $commit11 -Channel 'stable' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-12T02:00:00Z'
    $run11  = Invoke-Publish -Name 'run11' -InputDir $in11
    $resUpToDate = & $resolveScript -Branch $commit11 -VersionsPath $versions11 -ExistingIndexPath $run11.Path -PassThru
    Assert-Equal $false $resUpToDate.HasTargets 'resolve-matrix skips target when both Compiler and Target Units are up-to-date'
    $missingChanIndex = Join-Path $script:WorkDir 'resolve-no-channel.index.json'
    [System.IO.File]::WriteAllText($missingChanIndex, ($run11.Raw -replace '"channel":\s*"stable",\s*', ''), [System.Text.UTF8Encoding]::new($false))
    $resNoChan = & $resolveScript -Branch $commit11 -VersionsPath $versions11 -ExistingIndexPath $missingChanIndex -PassThru
    Assert-Equal $true $resNoChan.HasTargets 'resolve-matrix queues build when existing index lacks matching channel'
    $oldResolveIndex = Join-Path $script:WorkDir 'resolve-old-keys.index.json'
    $oldResolveRaw   = $run11.Raw.Replace('"compilers":', '"sdks":').Replace('"targetUnits":', '"targets":')
    [System.IO.File]::WriteAllText($oldResolveIndex, $oldResolveRaw, [System.Text.UTF8Encoding]::new($false))
    $resOldKeys = & $resolveScript -Branch $commit11 -VersionsPath $versions11 -ExistingIndexPath $oldResolveIndex -PassThru
    Assert-Equal $true $resOldKeys.HasTargets 'resolve-matrix queues build when existing index uses old keys'
    Assert-Equal 1 $resOldKeys.TargetsCount 'resolve-matrix queues the missing target without old-key fallback'
    Assert-Equal $false $resOldKeys.HasDocs 'resolve-matrix sets HasDocs=false when no docs repository is configured'

    Write-Host '==> Run 12: Documentation (kind: docs) indexing, pruning, replacement, and resolve-matrix check' -ForegroundColor Cyan
    $in12a = New-InputDir 'in12a'
    $docA  = New-FakeDocsZip -Dir $in12a -FpcVersion '3.3.1' -Commit (New-Commit 'a') -FpcRef 'main' -DocsRef 'main' -Channel 'insider' -BuiltAtUtc '2026-12-10T01:00:00Z'
    $docB  = New-FakeDocsZip -Dir $in12a -FpcVersion '3.3.1' -Commit (New-Commit 'b') -FpcRef 'main' -DocsRef 'main' -Channel 'insider' -BuiltAtUtc '2026-12-11T01:00:00Z'
    $run12a = Invoke-Publish -Name 'run12a' -InputDir $in12a
    Assert-Equal 2 $run12a.Docs.Count 'run 12a indexes both Documentation archives'
    Assert-Equal 'insider' (Get-DocsEntry $run12a $docA.DocsId)[0].channel 'run 12a records channel on Documentation entry'
    Assert-Equal 'main' (Get-DocsEntry $run12a $docA.DocsId)[0].fpc.ref 'run 12a records fpc.ref on Documentation entry'
    Assert-Equal "$($UrlPrefix)$($docA.FileName)" (Get-DocsEntry $run12a $docA.DocsId)[0].downloadUrl 'run 12a download URL names Documentation archive'
    Assert-Equal $docA.Sha256 (Get-DocsEntry $run12a $docA.DocsId)[0].sha256 'run 12a computes sha256 of Documentation archive'
    Assert-True ($run12a.Notes -match '\*\*2\*\* Documentation archive') 'run 12a notes summarize indexed Documentation archives'

    $in12b = New-InputDir 'in12b'
    $docC  = New-FakeDocsZip -Dir $in12b -FpcVersion '3.3.1' -Commit (New-Commit 'c') -FpcRef 'main' -DocsRef 'main' -Channel 'insider' -BuiltAtUtc '2026-12-12T01:00:00Z'
    $run12b = Invoke-Publish -Name 'run12b' -InputDir $in12b -ExistingIndex $run12a.Path -KeepBuilds 2
    Assert-Equal 0 @(Get-DocsEntry $run12b $docA.DocsId).Count 'run 12b prunes oldest Documentation build'
    Assert-Equal 1 @(Get-DocsEntry $run12b $docB.DocsId).Count 'run 12b keeps second newest Documentation build'
    Assert-Equal 1 @(Get-DocsEntry $run12b $docC.DocsId).Count 'run 12b adds newest Documentation build'
    Assert-True ($run12b.Output.Contains($docA.FileName)) 'run 12b reports pruned Documentation archive for deletion'

    $in12c = New-InputDir 'in12c'
    $docC2 = New-FakeDocsZip -Dir $in12c -FpcVersion '3.3.1' -Commit (New-Commit 'c') -FpcRef 'main' -DocsRef 'main' -Channel 'insider' -BuiltAtUtc '2026-12-12T09:00:00Z'
    $run12c = Invoke-Publish -Name 'run12c' -InputDir $in12c -ExistingIndex $run12b.Path
    Assert-Equal 2 $run12c.Docs.Count 'run 12c rebuild of same Documentation commit does not duplicate entry'
    Assert-Equal '2026-12-12T09:00:00Z' (Get-RawField $run12c $docC.DocsId 'builtAtUtc') 'run 12c updates builtAtUtc on rebuild'
    Assert-Equal $docC2.Sha256 (Get-RawField $run12c $docC.DocsId 'sha256') 'run 12c updates sha256 on rebuild'

    $commit12Src  = New-Commit '8'
    $commit12Doc  = New-Commit 'd'
    $commit12Doc2 = New-Commit 'e'
    $versions12   = Join-Path $script:WorkDir 'versions-run12.json'
    $versions12Obj = [ordered]@{
        schemaVersion         = 2
        defaultRepository     = 'https://example.invalid/fpc/source.git'
        defaultDocsRepository = 'https://example.invalid/fpc/documentation.git'
        defaultBranch         = $commit12Src
        branches              = [ordered]@{
            $commit12Src = [ordered]@{
                channel          = 'stable'
                docsRef          = $commit12Doc
                supportedTargets = @('x86_64-linux')
            }
        }
        bootstrapPackages     = [ordered]@{
            linuxBinutils = [ordered]@{
                version = '2.45.1'
                sha512  = ('ab' * 64)
            }
        }
        targetRunners         = [ordered]@{
            'x86_64-linux' = 'ubuntu-24.04'
        }
    }
    [System.IO.File]::WriteAllText($versions12, ($versions12Obj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    $in12Idx = New-InputDir 'in12idx'
    $null = New-FakeSdkZip -Dir $in12Idx -FpcVersion '3.2.4' -Commit $commit12Src -GitRef $commit12Src -Channel 'stable' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-12T02:00:00Z'
    $null = New-FakeTargetZip -Dir $in12Idx -FpcVersion '3.2.4' -Commit $commit12Src -GitRef $commit12Src -Channel 'stable' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-12T02:00:00Z'
    $null = New-FakeDocsZip -Dir $in12Idx -FpcVersion '3.2.4' -Commit $commit12Doc -FpcRef $commit12Src -DocsRef $commit12Doc -Channel 'stable' -BuiltAtUtc '2026-12-12T02:00:00Z'
    $run12Idx = Invoke-Publish -Name 'run12idx' -InputDir $in12Idx
    $resDocsCurrent = & $resolveScript -Branch $commit12Src -VersionsPath $versions12 -ExistingIndexPath $run12Idx.Path -PassThru
    Assert-Equal $false $resDocsCurrent.HasTargets 'resolve-matrix skips targets when Compiler and Target Units are up-to-date'
    Assert-Equal $false $resDocsCurrent.HasDocs 'resolve-matrix skips docs when Documentation entry is up-to-date'

    $versions12bObj = [ordered]@{
        schemaVersion         = 2
        defaultRepository     = 'https://example.invalid/fpc/source.git'
        defaultDocsRepository = 'https://example.invalid/fpc/documentation.git'
        defaultBranch         = $commit12Src
        branches              = [ordered]@{
            $commit12Src = [ordered]@{
                channel          = 'stable'
                docsRef          = $commit12Doc2
                supportedTargets = @('x86_64-linux')
            }
        }
        bootstrapPackages     = $versions12Obj.bootstrapPackages
        targetRunners         = $versions12Obj.targetRunners
    }
    $versions12b = Join-Path $script:WorkDir 'versions-run12b.json'
    [System.IO.File]::WriteAllText($versions12b, ($versions12bObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    $resDocsStale = & $resolveScript -Branch $commit12Src -VersionsPath $versions12b -ExistingIndexPath $run12Idx.Path -PassThru
    Assert-Equal $false $resDocsStale.HasTargets 'resolve-matrix still skips targets when only docs commit changed'
    Assert-Equal $true $resDocsStale.HasDocs 'resolve-matrix queues docs build when Documentation commit changed'
    Assert-Equal 1 $resDocsStale.DocsCount 'resolve-matrix queues exactly one docs entry'
} finally {
    if ($null -eq $prevStepSummary) {
        Remove-Item Env:GITHUB_STEP_SUMMARY -ErrorAction SilentlyContinue
    } else {
        $env:GITHUB_STEP_SUMMARY = $prevStepSummary
    }
    Remove-Item -Recurse -Force $script:WorkDir -ErrorAction SilentlyContinue
}

if ($script:Failures.Count -gt 0) {
    Write-Host "$($script:Failures.Count) of $($script:Checks) check(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host " [OK] All $($script:Checks) checks passed." -ForegroundColor Green
