<#
.SYNOPSIS
    Installs and verifies a built Nikrun Documentation archive (kind: docs).

.EXAMPLE
    .\test-docs.ps1
    .\test-docs.ps1 -ZipPath .\dist\nikrun-fpc-docs-3.3.1-c4a4e0b0.zip
    .\test-docs.ps1 -DocsPath "$env:USERPROFILE\.nikrun\sdk\docs\nikrun-fpc-docs-3.3.1-c4a4e0b0"
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$ZipPath = '',

    [Parameter()]
    [string]$InstallRoot = '',

    [Parameter()]
    [string]$DocsPath = ''
)

$ErrorActionPreference = 'Stop'
$ScriptRoot = $PSScriptRoot
$RepoRoot   = $ScriptRoot
Set-StrictMode -Version Latest

function Read-DocsComponentJson {
    param([Parameter(Mandatory = $true)][string]$Dir)

    $kindLabels = @{ compiler = 'Compiler'; targetunits = 'Target Units'; crosstools = 'Cross-Tools'; sysroot = 'Sysroot'; docs = 'Documentation' }
    $path = Join-Path $Dir 'component.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Test failed: component.json missing in $Dir"
    }
    $doc = Get-Content $path -Raw | ConvertFrom-Json
    $schemaProp = $doc.PSObject.Properties['schemaVersion']
    if ($null -eq $schemaProp -or [string]$schemaProp.Value -ne '1') {
        throw "Test failed: component.json in $Dir has unsupported schemaVersion (expected 1)."
    }
    $kindProp = $doc.PSObject.Properties['kind']
    $kind = if ($null -ne $kindProp) { [string]$kindProp.Value } else { '' }
    if ($kind -ne 'docs') {
        $actualLabel = if ($kindLabels.ContainsKey($kind)) { $kindLabels[$kind] } else { "unknown kind '$kind'" }
        throw "Test failed: component.json in $Dir describes $actualLabel, expected Documentation."
    }
    $chanProp = $doc.PSObject.Properties['channel']
    $channel  = if ($null -ne $chanProp) { ([string]$chanProp.Value).Trim().ToLowerInvariant() } else { '' }
    if ($channel -notin @('stable', 'insider')) {
        throw "Test failed: component.json in $Dir has missing or invalid channel '$channel' (expected 'stable' or 'insider')."
    }
    return $doc
}

# 1. Extract archive if no existing DocsPath was provided
if ([string]::IsNullOrWhiteSpace($DocsPath)) {
    if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
        $HomeDir     = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
        $InstallRoot = Join-Path $HomeDir '.nikrun\sdk\docs'
    }

    if ([string]::IsNullOrWhiteSpace($ZipPath)) {
        $DistDir   = Join-Path $RepoRoot 'dist'
        $LatestZip = Get-ChildItem -Path $DistDir -Filter 'nikrun-fpc-docs-*.zip' -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending |
                     Select-Object -First 1
        if ($null -eq $LatestZip) {
            throw "No nikrun-fpc-docs-*.zip found in $DistDir. Run .\build-docs.ps1 first."
        }
        $ZipPath = $LatestZip.FullName
    }

    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
        throw "Documentation archive not found: $ZipPath"
    }

    $DocsName = [System.IO.Path]::GetFileNameWithoutExtension($ZipPath)
    $DocsPath = Join-Path $InstallRoot $DocsName

    Write-Host "`n==> Installing Documentation '$DocsName' for testing..." -ForegroundColor Cyan
    Write-Host "    Source Archive : $ZipPath" -ForegroundColor Gray
    Write-Host "    Destination    : $DocsPath" -ForegroundColor Gray

    if (Test-Path $DocsPath) {
        Remove-Item -Recurse -Force $DocsPath
    }
    New-Item -ItemType Directory -Force -Path $DocsPath | Out-Null

    if (($env:OS -match 'Windows') -and (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
        & tar.exe -xf $ZipPath -C $DocsPath
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract $ZipPath via tar.exe"
        }
    } elseif (Get-Command unzip -ErrorAction SilentlyContinue) {
        & unzip -q $ZipPath -d $DocsPath
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract $ZipPath via unzip"
        }
    } else {
        Expand-Archive -Path $ZipPath -DestinationPath $DocsPath -Force
    }
}

# 2. Verify manifest and documentation payload
Write-Host "`n==> Testing Nikrun Documentation at: $DocsPath" -ForegroundColor Cyan

$Manifest = Read-DocsComponentJson -Dir $DocsPath
if ([string]::IsNullOrWhiteSpace([string]$Manifest.id)) {
    throw "Test failed: id missing in component.json"
}
if ($null -eq $Manifest.fpc -or [string]::IsNullOrWhiteSpace([string]$Manifest.fpc.version) -or [string]::IsNullOrWhiteSpace([string]$Manifest.fpc.ref)) {
    throw "Test failed: fpc.version or fpc.ref missing in component.json"
}
if ($null -eq $Manifest.git -or [string]::IsNullOrWhiteSpace([string]$Manifest.git.repo) -or [string]::IsNullOrWhiteSpace([string]$Manifest.git.ref) -or [string]::IsNullOrWhiteSpace([string]$Manifest.git.commit)) {
    throw "Test failed: git metadata missing in component.json"
}
if ([string]::IsNullOrWhiteSpace([string]$Manifest.builtAtUtc)) {
    throw "Test failed: builtAtUtc missing in component.json"
}
Write-Host " [OK] Verified Metadata       : $($Manifest.id) (FPC $($Manifest.fpc.version), docs $($Manifest.git.ref) @ $($Manifest.git.commitShort))" -ForegroundColor Green

$XmlDir      = Join-Path $DocsPath $Manifest.paths.xml
$ExamplesDir = Join-Path $DocsPath $Manifest.paths.examples
$TexDir      = Join-Path $DocsPath $Manifest.paths.tex
$SyntaxDir   = Join-Path $DocsPath $Manifest.paths.syntax
$GrammarFile = Join-Path $DocsPath $Manifest.paths.grammar

foreach ($dirItem in @(
    @{ Name = 'XML Dir';      Path = $XmlDir },
    @{ Name = 'Examples Dir'; Path = $ExamplesDir },
    @{ Name = 'TeX Dir';      Path = $TexDir },
    @{ Name = 'Syntax Dir';   Path = $SyntaxDir }
)) {
    if (-not (Test-Path -LiteralPath $dirItem.Path -PathType Container)) {
        throw "Test failed: $($dirItem.Name) not found at $($dirItem.Path)"
    }
    $count = (Get-ChildItem -Path $dirItem.Path -Recurse -File).Count
    if ($count -eq 0) {
        throw "Test failed: $($dirItem.Name) at $($dirItem.Path) is empty"
    }
    Write-Host " [OK] Verified $($dirItem.Name.PadRight(13)): $($dirItem.Path) ($count files)" -ForegroundColor Green
}

foreach ($fileItem in @(
    @{ Name = 'Grammar EBNF';      Path = $GrammarFile },
    @{ Name = 'system.xml';        Path = (Join-Path $XmlDir 'system.xml') },
    @{ Name = 'sysutils.xml';      Path = (Join-Path $XmlDir 'sysutils.xml') },
    @{ Name = 'classes.xml';       Path = (Join-Path $XmlDir 'classes.xml') },
    @{ Name = 'fpjson.xml';        Path = (Join-Path $XmlDir 'fpjson.xml') },
    @{ Name = 'sysutex/ex38.pp';   Path = (Join-Path $ExamplesDir 'sysutex\ex38.pp') },
    @{ Name = 'tex/ref.tex';       Path = (Join-Path $TexDir 'ref.tex') },
    @{ Name = 'Docs License';      Path = (Join-Path $DocsPath 'licenses\COPYING.FPC-Docs-GPLv2.txt') },
    @{ Name = 'Third-Party Notice'; Path = (Join-Path $DocsPath 'licenses\THIRD-PARTY-NOTICES.txt') }
)) {
    if (-not (Test-Path -LiteralPath $fileItem.Path -PathType Leaf)) {
        throw "Test failed: $($fileItem.Name) not found at $($fileItem.Path)"
    }
    if ((Get-Item -LiteralPath $fileItem.Path).Length -le 0) {
        throw "Test failed: $($fileItem.Name) is empty at $($fileItem.Path)"
    }
}

# Check fpdoc-descriptions root marker without strict XML DOM parsing (upstream sysutils.xml has a known comment quirk)
foreach ($xmlName in @('system.xml', 'sysutils.xml', 'classes.xml', 'fpjson.xml')) {
    $xmlPath = Join-Path $XmlDir $xmlName
    $head    = (Get-Content -LiteralPath $xmlPath -TotalCount 40) -join "`n"
    if ($head -notmatch '<fpdoc-descriptions>') {
        throw "Test failed: $xmlName does not contain '<fpdoc-descriptions>' header."
    }
}

Write-Host " [OK] FPC Documentation Smoke Test PASSED ($($Manifest.id))!" -ForegroundColor Green
