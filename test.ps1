<#
.SYNOPSIS
    Installs a built Nikrun Compiler archive (Free Pascal SDK component) locally, generates fpc.cfg, and runs an end-to-end smoke test.

.EXAMPLE
    .\test.ps1
    .\test.ps1 -ZipPath .\dist\nikrun-fpc-sdk-3.2.4-66940ee6-x86_64-win64.zip
    .\test.ps1 -SdkPath "$env:USERPROFILE\.nikrun\sdk\compilers\nikrun-fpc-sdk-3.2.4-66940ee6-x86_64-win64"
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string]$ZipPath = '',

    [Parameter()]
    [string]$InstallRoot = '',

    [Parameter()]
    [string]$SdkPath = '',

    [Parameter()]
    [string]$TargetUnitsZipPath = ''
)

$ErrorActionPreference = 'Stop'
$ScriptRoot = $PSScriptRoot
$RepoRoot   = $ScriptRoot
Set-StrictMode -Version Latest

# Reads <Dir>/component.json and checks schemaVersion 1 and the expected SDK component kind
function Read-ComponentJson {
    param(
        [Parameter(Mandatory = $true)][string]$Dir,
        [Parameter(Mandatory = $true)][string]$ExpectedKind
    )
    $kindLabels = @{ compiler = 'Compiler'; targetunits = 'Target Units'; crosstools = 'Cross-Tools'; sysroot = 'Sysroot' }
    $path = Join-Path $Dir 'component.json'
    if (-not (Test-Path $path)) {
        throw "Test failed: component.json missing in $Dir"
    }
    $doc = Get-Content $path -Raw | ConvertFrom-Json
    $schemaProp = $doc.PSObject.Properties['schemaVersion']
    if ($null -eq $schemaProp -or [string]$schemaProp.Value -ne '1') {
        throw "Test failed: component.json in $Dir has unsupported schemaVersion (expected 1)."
    }
    $kindProp = $doc.PSObject.Properties['kind']
    $kind = if ($null -ne $kindProp) { [string]$kindProp.Value } else { '' }
    if ([string]::IsNullOrWhiteSpace($kind)) {
        throw "Test failed: component.json in $Dir has no kind, expected $($kindLabels[$ExpectedKind])."
    }
    if ($kind -ne $ExpectedKind) {
        $actualLabel = if ($kindLabels.ContainsKey($kind)) { $kindLabels[$kind] } else { "unknown kind '$kind'" }
        throw "Test failed: component.json in $Dir describes $actualLabel, expected $($kindLabels[$ExpectedKind])."
    }
    if ($kind -in @('compiler', 'targetunits')) {
        $chanProp = $doc.PSObject.Properties['channel']
        $channel  = if ($null -ne $chanProp) { ([string]$chanProp.Value).Trim().ToLowerInvariant() } else { '' }
        if ($channel -notin @('stable', 'insider')) {
            throw "Test failed: component.json in $Dir has missing or invalid channel '$channel' (expected 'stable' or 'insider')."
        }
    }
    return $doc
}

# 1. If no existing SdkPath was explicitly passed, extract and configure the ZIP archive first
if ([string]::IsNullOrWhiteSpace($SdkPath)) {
    if ([string]::IsNullOrWhiteSpace($InstallRoot)) {
        $HomeDir     = if ($env:USERPROFILE) { $env:USERPROFILE } else { $env:HOME }
        $InstallRoot = Join-Path $HomeDir '.nikrun\sdk\compilers'
    }

    if ([string]::IsNullOrWhiteSpace($ZipPath)) {
        $DistDir   = Join-Path $RepoRoot 'dist'
        $LatestZip = Get-ChildItem -Path $DistDir -Filter 'nikrun-fpc-sdk-*.zip' -ErrorAction SilentlyContinue |
                     Sort-Object LastWriteTime -Descending |
                     Select-Object -First 1
        if ($null -eq $LatestZip) {
            throw "No nikrun-fpc-sdk-*.zip found in $DistDir. Run .\build.ps1 first."
        }
        $ZipPath = $LatestZip.FullName
    }

    if (-not (Test-Path $ZipPath)) {
        throw "Compiler archive not found: $ZipPath"
    }

    $SdkName = [System.IO.Path]::GetFileNameWithoutExtension($ZipPath)
    $SdkPath = Join-Path $InstallRoot $SdkName

    Write-Host "`n==> Installing Compiler '$SdkName' for testing..." -ForegroundColor Cyan
    Write-Host "    Source Archive : $ZipPath" -ForegroundColor Gray
    Write-Host "    Destination    : $SdkPath" -ForegroundColor Gray

    if (Test-Path $SdkPath) {
        Remove-Item -Recurse -Force $SdkPath
    }
    New-Item -ItemType Directory -Force -Path $SdkPath | Out-Null

    if (($env:OS -match 'Windows') -and (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
        & tar.exe -xf $ZipPath -C $SdkPath
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract $ZipPath via tar.exe"
        }
    } elseif (Get-Command unzip -ErrorAction SilentlyContinue) {
        & unzip -q $ZipPath -d $SdkPath
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to extract $ZipPath via unzip"
        }
    } else {
        Expand-Archive -Path $ZipPath -DestinationPath $SdkPath -Force
    }

    $Manifest = Read-ComponentJson -Dir $SdkPath -ExpectedKind 'compiler'

    $BinDir   = Join-Path $SdkPath $Manifest.paths.bin
    $UnitsDir = Join-Path $SdkPath $Manifest.paths.units
    $FpcCfg   = Join-Path $BinDir 'fpc.cfg'

    if ($Manifest.host.os -ne 'win64' -and (Get-Command chmod -ErrorAction SilentlyContinue)) {
        & chmod -R +x $BinDir
    }

    $NormalizedBin   = $BinDir.Replace('\', '/')
    $NormalizedUnits = $UnitsDir.Replace('\', '/')

    $ExtraPlatformCfg = ""
    if ($Manifest.host.os -eq 'darwin') {
        $darwinLines = @()
        $minMacOs = if ($Manifest.host.cpu -eq 'aarch64') { '11.0' } else { '10.15' }
        $darwinLines += "-WM$minMacOs"
        if (Get-Command xcrun -ErrorAction SilentlyContinue) {
            $macSdk = (& xcrun --show-sdk-path 2>$null | Select-Object -First 1).Trim()
            if (-not [string]::IsNullOrWhiteSpace($macSdk)) {
                $darwinLines += "-XR$macSdk"
                if (Test-Path "$macSdk/usr/lib") {
                    $darwinLines += "-Fl$macSdk/usr/lib"
                }
            }
        }
        if (Test-Path '/Library/Developer/CommandLineTools/usr/bin') {
            $darwinLines += "-FD/Library/Developer/CommandLineTools/usr/bin"
        }
        $ExtraPlatformCfg = "`n# macOS SDK sysroot, library stubs, and toolchain paths`n" + ($darwinLines -join "`n")
    } elseif ($Manifest.host.os -eq 'linux') {
        $linuxLibLines = @()
        foreach ($candidate in @(
            "/lib/$($Manifest.host.cpu)-linux-gnu",
            "/usr/lib/$($Manifest.host.cpu)-linux-gnu",
            "/lib64",
            "/usr/lib64",
            "/lib",
            "/usr/lib"
        )) {
            if (Test-Path $candidate) {
                $linuxLibLines += "-Fl$candidate"
            }
        }
        if (Get-Command gcc -ErrorAction SilentlyContinue) {
            $crtBegin = (& gcc -print-file-name=crtbegin.o 2>$null | Select-Object -First 1).Trim()
            if (-not [string]::IsNullOrWhiteSpace($crtBegin) -and (Test-Path $crtBegin)) {
                $gccLibDir = Split-Path -Parent $crtBegin
                $linuxLibLines += "-Fl$gccLibDir"
            }
        }
        if ($Manifest.host.cpu -eq 'aarch64') {
            $linuxLibLines += "-k--defsym=__libc_csu_init=0"
            $linuxLibLines += "-k--defsym=__libc_csu_fini=0"
        }
        if ($linuxLibLines.Count -gt 0) {
            $ExtraPlatformCfg = "`n# System C library search paths`n" + ($linuxLibLines -join "`n")
        }
    }

    # Generate a clean, deterministic fpc.cfg tailored to this installation directory
    $CfgContent = @"
# ==============================================================================
# Nikrun Portable Free Pascal Compiler Configuration (Auto-generated)
# Compiler: $($Manifest.id) (FPC $($Manifest.fpc.version), $($Manifest.host.triplet))
# ==============================================================================

# Default to Object Pascal mode with AnsiStrings unless overridden in source
-Mobjfpc
-Sh
-Sc
-Si

# Enable DWARF debug info & line info when -dDEBUG is passed, strip in -dRELEASE
#IFDEF DEBUG
-gl
-gw2
-Cr
-Ci
-Co
#ENDIF

#IFDEF RELEASE
-O2
-Xs
-CX
-XX
#ENDIF

# Unit search paths (RTL & Packages)
-Fu$NormalizedUnits
-Fu$NormalizedUnits/*
-Fu$NormalizedUnits/rtl

# Binary & Binutils search path (ld, as, ar, windres)
-FD$NormalizedBin

# Library search path
-Fl$NormalizedUnits$ExtraPlatformCfg

# Display errors, warnings, and notes with full file paths for IDE Problem Matchers
-viwn
-vb
-l-
"@

    $CfgContent | Set-Content -Path $FpcCfg -Encoding ASCII
    # On Unix (Linux/macOS), FPC automatically searches ../etc/fpc.cfg relative to the compiler binary
    $UnixEtcDir = Join-Path (Split-Path -Parent $BinDir) 'etc'
    New-Item -ItemType Directory -Force -Path $UnixEtcDir | Out-Null
    $CfgContent | Set-Content -Path (Join-Path $UnixEtcDir 'fpc.cfg') -Encoding ASCII
    Write-Host " [OK] Generated clean fpc.cfg at: $FpcCfg" -ForegroundColor Green
}

# 2. Verify Compiler structure and run smoke test
Write-Host "`n==> Testing Nikrun Compiler at: $SdkPath" -ForegroundColor Cyan

$ManifestPath = Join-Path $SdkPath 'component.json'
$Manifest = Read-ComponentJson -Dir $SdkPath -ExpectedKind 'compiler'
if ([string]::IsNullOrWhiteSpace($Manifest.git.commit)) {
    throw "Test failed: git.commit missing in $ManifestPath"
}
Write-Host " [OK] Verified Commit SHA     : $($Manifest.git.commit)" -ForegroundColor Green

$BinDir    = Join-Path $SdkPath $Manifest.paths.bin
$FpcBin    = Join-Path $SdkPath $Manifest.paths.fpc
$FpcCfg    = Join-Path $BinDir 'fpc.cfg'
$UnitsDir  = Join-Path $SdkPath $Manifest.paths.units
$RtlSrcDir = Join-Path $SdkPath $Manifest.paths.rtlSource
$PkgSrcDir = Join-Path $SdkPath $Manifest.paths.packagesSource

foreach ($item in @(
    @{ Name = 'Compiler Binary'; Path = $FpcBin },
    @{ Name = 'Compiler Config'; Path = $FpcCfg },
    @{ Name = 'Units Directory'; Path = $UnitsDir },
    @{ Name = 'RTL Source Dir';  Path = $RtlSrcDir },
    @{ Name = 'Packages Source'; Path = $PkgSrcDir }
)) {
    if (-not (Test-Path $item.Path)) {
        throw "Test failed: $($item.Name) not found at $($item.Path)"
    }
    Write-Host " [OK] Verified $($item.Name): $($item.Path)" -ForegroundColor Green
}

if ($Manifest.host.os -eq 'linux') {
    Write-Host "`n==> Verifying bundled static Linux binutils in $BinDir..." -ForegroundColor Cyan
    foreach ($tool in @('as', 'ld', 'ar', 'strip', 'objcopy')) {
        $toolPath = Join-Path $BinDir $tool
        if (-not (Test-Path -LiteralPath $toolPath -PathType Leaf)) {
            throw "Test failed: Bundled Linux binutils tool '$tool' missing at $toolPath"
        }
        if (Get-Command readelf -ErrorAction SilentlyContinue) {
            $phdrs = (@(& readelf -l $toolPath 2>$null) -join "`n")
            if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($phdrs)) {
                throw "Test failed: readelf could not inspect $toolPath"
            }
            if ($phdrs -match '(?m)(?:^|\s)(INTERP|DYNAMIC)(?:\s|$)') {
                throw "Test failed: $toolPath is NOT statically linked (INTERP or DYNAMIC found)"
            }
        } elseif (Get-Command file -ErrorAction SilentlyContinue) {
            $fileOut = (& file $toolPath 2>$null) -join "`n"
            if ($LASTEXITCODE -ne 0 -or ($fileOut -notmatch 'statically linked')) {
                throw "Test failed: $toolPath is NOT statically linked ($fileOut)"
            }
        }
        & $toolPath --version *> $null
        if ($LASTEXITCODE -ne 0) {
            throw "Test failed: $toolPath --version exited with $LASTEXITCODE"
        }
        Write-Host " [OK] Verified static binutils tool: $tool" -ForegroundColor Green
    }
}

# Verify bundled companion cross-compilers (paths.crossCompilers)
$CrossCompilersProp = $Manifest.paths.PSObject.Properties['crossCompilers']
if ($null -ne $CrossCompilersProp -and $null -ne $CrossCompilersProp.Value) {
    foreach ($ccProp in $CrossCompilersProp.Value.PSObject.Properties) {
        $ccCpu = [string]$ccProp.Name
        $ccRel = [string]$ccProp.Value
        $ccBin = Join-Path $SdkPath $ccRel
        if (-not (Test-Path -LiteralPath $ccBin -PathType Leaf)) {
            throw "Test failed: Companion cross-compiler for '$ccCpu' missing at $ccBin"
        }
        $SavedCcPath = $env:PATH
        try {
            $env:PATH = "$BinDir$([System.IO.Path]::PathSeparator)$env:PATH"
            $ccInfo = (& $ccBin -iVSPTPSOTO 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) {
                throw "Test failed: '$ccBin -iVSPTPSOTO' exited with $LASTEXITCODE ($ccInfo)"
            }
            $ccParts = @($ccInfo -split '\s+' | Where-Object { $_ -ne '' })
            if ($ccParts.Count -lt 5 -or $ccParts[1] -ne $Manifest.host.cpu -or $ccParts[2] -ne $ccCpu -or $ccParts[3] -ne $Manifest.host.os) {
                throw "Test failed: Unexpected cross-compiler identity for '$ccBin': '$ccInfo' (expected host=$($Manifest.host.cpu)-$($Manifest.host.os), targetCpu=$ccCpu)"
            }
            Write-Host " [OK] Verified companion cross-compiler ($ccCpu): $ccBin ($ccInfo)" -ForegroundColor Green
        } finally {
            $env:PATH = $SavedCcPath
        }
    }
}

# Create an isolated temporary project to compile & run
$TestWorkDir = Join-Path $RepoRoot '.work\sdk-smoke-test'
if (Test-Path $TestWorkDir) {
    Remove-Item -Recurse -Force $TestWorkDir
}
$TestSrcDir   = Join-Path $TestWorkDir 'src'
$TestCacheDir = Join-Path $TestWorkDir '.cache'
$TestBinDir   = Join-Path $TestWorkDir 'bin'
New-Item -ItemType Directory -Force -Path $TestSrcDir, $TestCacheDir, $TestBinDir | Out-Null

$SmokePas = Join-Path $TestSrcDir 'smoketest.pas'
@"
program smoketest;

{`$mode objfpc}{`$H+}

uses
  SysUtils, Classes, Generics.Collections, fpjson;

type
  TNumberList = specialize TList<Integer>;

var
  Numbers: TNumberList;
  Sum, N: Integer;
  JsonObj: TJSONObject;
begin
  Numbers := TNumberList.Create;
  try
    Numbers.AddRange([10, 20, 12]);
    Sum := 0;
    for N in Numbers do
      Inc(Sum, N);

    JsonObj := TJSONObject.Create;
    try
      JsonObj.Add('status', 'ok');
      JsonObj.Add('compilerVersion', {`$I %FPCVERSION%});
      JsonObj.Add('targetCpu', {`$I %FPCTARGETCPU%});
      JsonObj.Add('targetOs', {`$I %FPCTARGETOS%});
      JsonObj.Add('answer', Sum);
      WriteLn(JsonObj.AsJSON);
    finally
      JsonObj.Free;
    end;
  finally
    Numbers.Free;
  end;
end.
"@ | Set-Content -Path $SmokePas -Encoding UTF8

$ExeExt   = if ($Manifest.host.os -eq 'win64') { '.exe' } else { '' }
$SmokeExe = Join-Path $TestBinDir "smoketest$ExeExt"

Write-Host "`n==> Compiling smoke test (DEBUG) with isolated Compiler..." -ForegroundColor Cyan
$SavedPath = $env:PATH
try {
    if ($Manifest.host.os -eq 'linux') {
        $env:PATH = $BinDir
    }
    & $FpcBin -n "@$FpcCfg" -dDEBUG "-FE$TestBinDir" "-FU$TestCacheDir" $SmokePas
    if ($LASTEXITCODE -ne 0) {
        throw "Smoke test (DEBUG) compilation failed with exit code $LASTEXITCODE"
    }
} finally {
    $env:PATH = $SavedPath
}

if (-not (Test-Path $SmokeExe)) {
    throw "Compiled executable not found at $SmokeExe"
}

Write-Host "==> Running compiled DEBUG binary..." -ForegroundColor Cyan
$Output = & $SmokeExe
if ($LASTEXITCODE -ne 0) {
    throw "Smoke test (DEBUG) execution failed with exit code $LASTEXITCODE"
}

Write-Host "    Output: $Output" -ForegroundColor Gray
$Parsed = $Output | ConvertFrom-Json
if ($Parsed.status -ne 'ok' -or $Parsed.answer -ne 42) {
    throw "Unexpected smoke test output: $Output"
}

Write-Host "`n==> Compiling smoke test (RELEASE) with isolated Compiler..." -ForegroundColor Cyan
$ReleaseCacheDir = Join-Path $TestWorkDir '.cache-release'
$ReleaseBinDir   = Join-Path $TestWorkDir 'bin-release'
New-Item -ItemType Directory -Force -Path $ReleaseCacheDir, $ReleaseBinDir | Out-Null
$SavedPath = $env:PATH
try {
    if ($Manifest.host.os -eq 'linux') {
        $env:PATH = $BinDir
    }
    & $FpcBin -n "@$FpcCfg" -dRELEASE "-FE$ReleaseBinDir" "-FU$ReleaseCacheDir" $SmokePas
    if ($LASTEXITCODE -ne 0) {
        throw "Smoke test (RELEASE) compilation failed with exit code $LASTEXITCODE"
    }
} finally {
    $env:PATH = $SavedPath
}

$ReleaseExe = Join-Path $ReleaseBinDir "smoketest$ExeExt"
if (-not (Test-Path $ReleaseExe)) {
    throw "Compiled release executable not found at $ReleaseExe"
}
$ReleaseOutput = & $ReleaseExe
if ($LASTEXITCODE -ne 0) {
    throw "Smoke test (RELEASE) execution failed with exit code $LASTEXITCODE"
}
$ReleaseParsed = $ReleaseOutput | ConvertFrom-Json
if ($ReleaseParsed.status -ne 'ok' -or $ReleaseParsed.answer -ne 42) {
    throw "Unexpected release smoke test output: $ReleaseOutput"
}

if ($Manifest.host.os -eq 'linux') {
    $crtCandidates = @(
        "/usr/lib/$($Manifest.host.cpu)-linux-gnu/crt1.o",
        "/lib/$($Manifest.host.cpu)-linux-gnu/crt1.o",
        '/usr/lib64/crt1.o',
        '/usr/lib/crt1.o'
    )
    $hasHostCrt = $false
    foreach ($crt in $crtCandidates) {
        if (Test-Path -LiteralPath $crt -PathType Leaf) {
            $hasHostCrt = $true
            break
        }
    }

    if ($hasHostCrt) {
        Write-Host "`n==> Compiling cthreads C-interop smoke test with bundled static ld..." -ForegroundColor Cyan
        $CThreadsPas   = Join-Path $TestSrcDir 'cthreads_smoke.pas'
        $CThreadsCache = Join-Path $TestWorkDir '.cache-cthreads'
        New-Item -ItemType Directory -Force -Path $CThreadsCache | Out-Null
        @"
program cthreads_smoke;
{`$mode objfpc}{`$H+}
uses cthreads, SysUtils;
begin
  WriteLn('cthreads-ok');
end.
"@ | Set-Content -Path $CThreadsPas -Encoding UTF8

        $SavedPath = $env:PATH
        try {
            $env:PATH = $BinDir
            & $FpcBin -n "@$FpcCfg" -dDEBUG "-FE$TestBinDir" "-FU$CThreadsCache" $CThreadsPas
            if ($LASTEXITCODE -ne 0) {
                throw "cthreads smoke test compilation failed with exit code $LASTEXITCODE"
            }
        } finally {
            $env:PATH = $SavedPath
        }

        $CThreadsExe = Join-Path $TestBinDir 'cthreads_smoke'
        $ctOut = (& $CThreadsExe) -join "`n"
        if ($LASTEXITCODE -ne 0 -or $ctOut.Trim() -ne 'cthreads-ok') {
            throw "cthreads smoke test execution failed (exit=$LASTEXITCODE, out='$ctOut')"
        }
        Write-Host " [OK] cthreads C-interop smoke test PASSED" -ForegroundColor Green
    }
}

Write-Host " [OK] Compiler Smoke Test PASSED (FPC $($Parsed.compilerVersion) on $($Parsed.targetCpu)-$($Parsed.targetOs))!" -ForegroundColor Green

if (-not [string]::IsNullOrWhiteSpace($TargetUnitsZipPath)) {
    if (-not (Test-Path -LiteralPath $TargetUnitsZipPath -PathType Leaf)) {
        throw "Target Units archive not found: $TargetUnitsZipPath"
    }
    Write-Host "`n==> Cross-compiling smoke test with Target Units: $TargetUnitsZipPath" -ForegroundColor Cyan
    $TargetExtractDir = Join-Path $TestWorkDir 'target-units'
    New-Item -ItemType Directory -Force -Path $TargetExtractDir | Out-Null
    if (($env:OS -match 'Windows') -and (Get-Command tar.exe -ErrorAction SilentlyContinue)) {
        & tar.exe -xf $TargetUnitsZipPath -C $TargetExtractDir
        if ($LASTEXITCODE -ne 0) { throw "Failed to extract $TargetUnitsZipPath via tar.exe" }
    } elseif (Get-Command unzip -ErrorAction SilentlyContinue) {
        & unzip -q $TargetUnitsZipPath -d $TargetExtractDir
        if ($LASTEXITCODE -ne 0) { throw "Failed to extract $TargetUnitsZipPath via unzip" }
    } else {
        Expand-Archive -Path $TargetUnitsZipPath -DestinationPath $TargetExtractDir -Force
    }

    $TargetManifest = Read-ComponentJson -Dir $TargetExtractDir -ExpectedKind 'targetunits'
    $TgtOs          = [string]$TargetManifest.target.os
    $TgtCpu         = [string]$TargetManifest.target.cpu
    $TgtTriplet     = [string]$TargetManifest.target.triplet
    $TgtUnitsDir    = (Join-Path $TargetExtractDir $TargetManifest.paths.units).Replace('\', '/')

    if ($TgtCpu -eq $Manifest.host.cpu) {
        $CrossPpcBin = Join-Path $SdkPath $Manifest.paths.ppc
    } else {
        $ccRelProp = $Manifest.paths.crossCompilers.PSObject.Properties[$TgtCpu]
        if ($null -eq $ccRelProp) {
            throw "Compiler $($Manifest.id) does not bundle a cross-compiler for '$TgtCpu'."
        }
        $CrossPpcBin = Join-Path $SdkPath ([string]$ccRelProp.Value)
    }

    $CrossCacheDir = Join-Path $TestWorkDir ".cache-cross-$TgtTriplet"
    $CrossBinDir   = Join-Path $TestWorkDir "bin-cross-$TgtTriplet"
    $CrossCfgPath  = Join-Path $TestWorkDir "fpc-cross-$TgtTriplet.cfg"
    New-Item -ItemType Directory -Force -Path $CrossCacheDir, $CrossBinDir | Out-Null

    $CrossCfgLines = @(
        '-Mobjfpc', '-Sh', '-Sc', '-Si',
        "-T$TgtOs",
        "-Fu$TgtUnitsDir",
        "-Fu$TgtUnitsDir/*",
        "-Fu$TgtUnitsDir/rtl",
        "-FD$NormalizedBin",
        "-Fl$TgtUnitsDir"
    )
    if ($TgtOs -eq 'win64' -and $TgtCpu -eq 'x86_64') {
        $CrossCfgLines += '-Xi'
    } else {
        throw "Stage 1 SDK test.ps1 cross-smoke currently supports x86_64-win64 Target Units (got '$TgtTriplet')."
    }
    $CrossCfgLines | Set-Content -Path $CrossCfgPath -Encoding ASCII

    $CrossExe = Join-Path $CrossBinDir 'smoketest.exe'
    $SavedCrossPath = $env:PATH
    try {
        $env:PATH = "$BinDir$([System.IO.Path]::PathSeparator)$env:PATH"
        & $CrossPpcBin -n "@$CrossCfgPath" -gl "-FE$CrossBinDir" "-FU$CrossCacheDir" $SmokePas
        if ($LASTEXITCODE -ne 0) {
            throw "Cross-compile smoke test for $TgtTriplet failed with exit code $LASTEXITCODE"
        }
    } finally {
        $env:PATH = $SavedCrossPath
    }

    if (-not (Test-Path $CrossExe)) {
        throw "Cross-compiled executable not found at $CrossExe"
    }
    $bytes = [System.IO.File]::ReadAllBytes($CrossExe)
    $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
    $machine = [BitConverter]::ToUInt16($bytes, $peOff + 4)
    if ($machine -ne 0x8664) {
        throw "Expected PE machine 0x8664 (x86_64) for $CrossExe, got 0x$($machine.ToString('X4'))."
    }
    Write-Host " [OK] Verified cross-compiled PE header machine 0x$($machine.ToString('X4')): $CrossExe" -ForegroundColor Green

    if ($env:OS -match 'Windows') {
        $CrossOut = & $CrossExe
        if ($LASTEXITCODE -ne 0) {
            throw "Cross-compiled binary execution failed with exit code $LASTEXITCODE"
        }
        $CrossParsed = $CrossOut | ConvertFrom-Json
        if ($CrossParsed.status -ne 'ok' -or $CrossParsed.answer -ne 42 -or $CrossParsed.targetCpu -ne 'x86_64' -or $CrossParsed.targetOs -ne 'win64') {
            throw "Unexpected cross-compiled smoke output: $CrossOut"
        }
        Write-Host " [OK] Cross-Compile Smoke Test PASSED ($($Manifest.host.triplet) -> $($CrossParsed.targetCpu)-$($CrossParsed.targetOs))!" -ForegroundColor Green
    }
}
