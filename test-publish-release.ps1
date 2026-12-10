<#
.SYNOPSIS
    Tests the index.json merge of publish-release.ps1 without GitHub access.

.DESCRIPTION
    Builds small fake nikrun-fpc-sdk-*.zip archives (only sdk-manifest.json inside), runs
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
        [string]$GitRef = 'main'
    )
    $short   = $Commit.Substring(0, 8)
    $sdkId   = "nikrun-fpc-sdk-$FpcVersion-$short-$Triplet"
    $cpu, $os = $Triplet -split '-', 2
    $crossCpu = if ($cpu -eq 'aarch64') { 'x86_64' } else { 'aarch64' }
    $crossBin = if ($os -eq 'win64') { "bin/$Triplet/ppcross" + $(if ($crossCpu -eq 'x86_64') { 'x64.exe' } else { 'a64.exe' }) } else { "bin/$Triplet/ppcross" + $(if ($crossCpu -eq 'x86_64') { 'x64' } else { 'a64' }) }
    $manifest = [ordered]@{
        schemaVersion = 1
        id            = $sdkId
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
        $entry  = $archive.CreateEntry('sdk-manifest.json')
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
        [string]$GitRef = 'main'
    )
    $short   = $Commit.Substring(0, 8)
    $targetId = "nikrun-fpc-target-$FpcVersion-$short-$Triplet"
    $cpu, $os = $Triplet -split '-', 2
    $manifest = [ordered]@{
        schemaVersion = 1
        id            = $targetId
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
        $entry  = $archive.CreateEntry('target-manifest.json')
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
        kind          = 'cross-tools'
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
        $entry  = $archive.CreateEntry('tools-manifest.json')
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
        kind          = 'target-sysroot'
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
        $entry  = $archive.CreateEntry('sysroot-manifest.json')
        $writer = [System.IO.StreamWriter]::new($entry.Open(), [System.Text.UTF8Encoding]::new($false))
        try { $writer.Write(($manifest | ConvertTo-Json -Depth 5)) } finally { $writer.Dispose() }
    } finally {
        $archive.Dispose()
    }
    $sha = (Get-FileHash -Path $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    return [PSCustomObject]@{ SysrootId = $sysId; FileName = "$sysId.zip"; Sha256 = $sha }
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
        Sdks          = @($parsed.sdks)
        Targets       = @($parsed.targets)
        CrossTools    = @($parsed.crossTools)
        Sysroots      = @($parsed.sysroots)
        Notes         = [System.IO.File]::ReadAllText($notesPath)
        Output        = $output
    }
}

function Get-Entry {
    param([object]$Run, [string]$SdkId)
    return @($Run.Sdks | Where-Object { $_.id -eq $SdkId })
}

function Get-TargetEntry {
    param([object]$Run, [string]$TargetId)
    return @($Run.Targets | Where-Object { $_.id -eq $TargetId })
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
    Write-Host '==> Run 1: first build of 3.3.1 x86_64-linux and aarch64-darwin (SDKs + Target Packs)' -ForegroundColor Cyan
    $in1   = New-InputDir 'in1'
    $a1    = New-FakeSdkZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'a') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-01T00:10:00Z'
    $t1    = New-FakeTargetZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'a') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-01T00:10:00Z'
    $mac1  = New-FakeSdkZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'f') -Triplet 'aarch64-darwin' -BuiltAtUtc '2026-12-01T00:20:00Z'
    $tmac1 = New-FakeTargetZip -Dir $in1 -FpcVersion '3.3.1' -Commit (New-Commit 'f') -Triplet 'aarch64-darwin' -BuiltAtUtc '2026-12-01T00:20:00Z'
    $run1  = Invoke-Publish -Name 'run1' -InputDir $in1
    Assert-Equal 1 $run1.SchemaVersion 'run 1 writes schemaVersion 1'
    Assert-Equal 2 $run1.Sdks.Count 'run 1 indexes both SDK archives'
    Assert-Equal 2 $run1.Targets.Count 'run 1 indexes both Target Pack archives'
    Assert-Equal 'x86_64-linux' (Get-Entry $run1 $a1.SdkId)[0].host.triplet 'run 1 records host.triplet on SDK entry'
    Assert-Equal 'aarch64' (Get-Entry $run1 $a1.SdkId)[0].crossCpus[0] 'run 1 records crossCpus on SDK entry'
    Assert-Equal "$($UrlPrefix)$($t1.FileName)" (Get-TargetEntry $run1 $t1.TargetId)[0].downloadUrl 'run 1 download URL names target pack archive'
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
    Assert-Equal 3 $run2.Sdks.Count 'run 2 keeps the earlier SDK builds next to the new one'
    Assert-Equal 3 $run2.Targets.Count 'run 2 keeps the earlier Target Pack builds next to the new one'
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
    $linux = @($run2.Sdks | Where-Object { $_.host.triplet -eq 'x86_64-linux' } | ForEach-Object { Get-RawField $run2 $_.id 'builtAtUtc' } | Sort-Object -Descending)
    Assert-Equal '2026-12-02T00:10:00Z' $linux[0] 'run 2 newest builtAtUtc by text order is the new build'

    Write-Host '==> Run 3: -KeepBuilds 2 prunes the oldest build and its assets' -ForegroundColor Cyan
    $in3  = New-InputDir 'in3'
    $a3   = New-FakeSdkZip -Dir $in3 -FpcVersion '3.3.1' -Commit (New-Commit 'c') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-03T00:10:00Z'
    $t3   = New-FakeTargetZip -Dir $in3 -FpcVersion '3.3.1' -Commit (New-Commit 'c') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-03T00:10:00Z'
    $run3 = Invoke-Publish -Name 'run3' -InputDir $in3 -ExistingIndex $run2.Path -KeepBuilds 2
    Assert-Equal 0 @(Get-Entry $run3 $a1.SdkId).Count 'run 3 prunes the oldest SDK build'
    Assert-Equal 0 @(Get-TargetEntry $run3 $t1.TargetId).Count 'run 3 prunes the oldest Target Pack build'
    Assert-Equal 1 @(Get-Entry $run3 $a2.SdkId).Count 'run 3 keeps the second newest build'
    Assert-Equal 1 @(Get-Entry $run3 $a3.SdkId).Count 'run 3 adds the new build'
    Assert-Equal 1 @(Get-Entry $run3 $mac1.SdkId).Count 'run 3 leaves other triplets alone'
    Assert-Equal 1 @(Get-TargetEntry $run3 $tmac1.TargetId).Count 'run 3 leaves other target pack triplets alone'
    Assert-True ($run3.Output -match 'Would remove 2 ') 'run 3 removes both pruned archives (SDK + Target Pack)'
    Assert-True ($run3.Output.Contains($a1.FileName) -and $run3.Output.Contains($t1.FileName) -and (-not $run3.Output.Contains('.sha256'))) 'run 3 removes only the archives of the pruned build'

    Write-Host '==> Run 4: rebuild of the same commit replaces its entry' -ForegroundColor Cyan
    $in4  = New-InputDir 'in4'
    $a2b  = New-FakeSdkZip -Dir $in4 -FpcVersion '3.3.1' -Commit (New-Commit 'b') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-02T09:00:00Z'
    $run4 = Invoke-Publish -Name 'run4' -InputDir $in4 -ExistingIndex $run2.Path
    Assert-Equal 3 $run4.Sdks.Count 'run 4 does not duplicate the rebuilt commit'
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
  "sdks": [
    {
      "id": "nikrun-fpc-sdk-3.3.1-dddddddd-x86_64-linux",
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
    $years = @($run5.Sdks | ForEach-Object { Get-RawField $run5 $_.id 'builtAtUtc' } | Sort-Object -Descending)
    Assert-Equal '2027-01-02T00:10:00Z' $years[0] 'run 5 text order of builtAtUtc holds across the turn of the year'
    Assert-True ($run5.Notes.Contains($e1.Short) -and -not $run5.Notes.Contains('dddddddd')) 'run 5 notes show the newest build'

    Write-Host '==> Notes from an older index.json with two builds around the turn of the year' -ForegroundColor Cyan
    $twoBuilds = $legacyJson.Replace('"sdks": [', @'
"sdks": [
    {
      "id": "nikrun-fpc-sdk-3.3.1-99999999-x86_64-linux",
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

    Write-Host '==> Run 6: cross-tools and sysroot packs index cleanly and persist across SDK publishes' -ForegroundColor Cyan
    $in6Tools = New-InputDir 'in6-tools'
    $ct1 = New-FakeCrossToolsZip -Dir $in6Tools -Version '2.45.1' -HostTriplet 'x86_64-win64' -BuiltAtUtc '2026-12-10T10:00:00Z'
    $sr1 = New-FakeSysrootZip -Dir $in6Tools -Baseline 'glibc2.31' -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-10T10:05:00Z'
    $run6 = Invoke-Publish -Name 'run6' -InputDir $in6Tools -ExistingIndex $run1.Path
    Assert-Equal 1 $run6.CrossTools.Count 'run 6 indexes Cross-Tools pack'
    Assert-Equal 1 $run6.Sysroots.Count 'run 6 indexes Target Sysroot pack'
    Assert-Equal $ct1.ToolsId $run6.CrossTools[0].id 'run 6 records Cross-Tools ID'
    Assert-Equal $sr1.SysrootId $run6.Sysroots[0].id 'run 6 records Sysroot ID'
    Assert-Equal '/lib64/ld-linux-x86-64.so.2' $run6.Sysroots[0].dynamicLinker 'run 6 records dynamicLinker'
    Assert-True (($run6.Notes -match '\*\*1\*\* Cross-Tools') -and ($run6.Notes -match '\*\*1\*\* Target Sysroot')) 'run 6 notes mention cross-tools and sysroots'

    $in6SdkOnly = New-InputDir 'in6-sdk'
    $sdk6 = New-FakeSdkZip -Dir $in6SdkOnly -FpcVersion '3.3.1' -Commit (New-Commit '9') -Triplet 'x86_64-linux' -BuiltAtUtc '2026-12-11T00:00:00Z'
    $run6Persist = Invoke-Publish -Name 'run6b' -InputDir $in6SdkOnly -ExistingIndex $run6.Path
    Assert-Equal 1 $run6Persist.CrossTools.Count 'subsequent SDK publish preserves Cross-Tools entries'
    Assert-Equal 1 $run6Persist.Sysroots.Count 'subsequent SDK publish preserves Sysroot entries'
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
