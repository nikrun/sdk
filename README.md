<p align="left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://nikrun.dev/brand/nikrun-lockup-dark.svg">
    <img alt="Nikrun" src="https://nikrun.dev/brand/nikrun-lockup-light.svg" height="52">
  </picture>
</p>

# Nikrun SDKs

[![Build Portable Free Pascal SDKs](https://github.com/nikrun/sdk/actions/workflows/build-fpc-sdk.yml/badge.svg)](https://github.com/nikrun/sdk/actions/workflows/build-fpc-sdk.yml)
[![License: GPL-3.0-or-later](https://img.shields.io/badge/license-GPL--3.0--or--later-blue.svg)](./LICENSE)
[![Website: nikrun.dev](https://img.shields.io/badge/website-nikrun.dev-0b0e14)](https://nikrun.dev)

> **Portable, prebuilt multi-version & multi-arch Free Pascal toolchains for Windows, Linux, and macOS.**

[nikrun.dev](https://nikrun.dev) · [CLI](https://github.com/nikrun/cli) · **[SDKs](https://github.com/nikrun/sdk)** · [VS Code Extension](https://github.com/nikrun/vscode) · [GitHub Action](https://github.com/nikrun/github-setup) · [Website](https://github.com/nikrun/web) · [Examples](https://github.com/nikrun/examples)

---

**Nikrun SDKs** provide clean-room, SHA-256-verified **Free Pascal** SDK components designed to install side by side strictly in user scope (`~/.nikrun/sdk/`) via `nik sdk`.

This repository contains the build pipeline, branch and bootstrap configuration ([`versions.json`](./versions.json)), and GitHub Actions automation used to compile, package, smoke-test, and publish self-contained SDK component archives and the machine-readable `index.json` registry.

---

## Overview

The Nikrun **SDK** is composed of five modular **SDK component** kinds, each carrying a uniform `component.json` manifest (`schemaVersion: 1`) and installing cleanly under `~/.nikrun/sdk/`:

| Kind (`component.json`) | Label | Archive Pattern | Installed Under | Contents |
| :--- | :--- | :--- | :--- | :--- |
| `compiler` | **Compiler** | `nikrun-fpc-sdk-<ver>-<sha>-<host>.zip` | `~/.nikrun/sdk/compilers/<id>/` | Native 64-bit host compiler (`ppc*`, `fpc`), companion cross-compiler (`ppcross*`), host binutils, host `.ppu` units, and clean `source/rtl` & `source/packages` trees. |
| `targetunits` | **Target Units** | `nikrun-fpc-target-<ver>-<sha>-<target>.zip` | `~/.nikrun/sdk/targetunits/<id>/` | Host-independent precompiled RTL and standard package `.ppu` units for cross-compilation targets. |
| `crosstools` | **Cross-Tools** | `nikrun-cross-tools-linux-<ver>-<host>.zip` | `~/.nikrun/sdk/crosstools/<id>/` | Host-specific GNU Binutils (`as`, `ld`, `ar`, `strip`, `objcopy`) targeting `x86_64-linux` and `aarch64-linux`. |
| `sysroot` | **Sysroot** | `nikrun-sysroot-<baseline>-<target>.zip` | `~/.nikrun/sdk/sysroots/<id>/` | Symlink-free Linux C runtime sysroot (Debian 11 / `glibc-2.31` baseline) for cross-linking. |
| `docs` | **Documentation** | `nikrun-fpc-docs-<ver>-<sha>.zip` | `~/.nikrun/sdk/docs/<id>/` | Platform-independent Free Pascal documentation (`xml/`, `examples/`, `tex/`, `syntax/`, `ObjectPascal.ebnf`) for offline reference and code intelligence. |

- **Branch & Git-URL Driven:** Builds directly from upstream Free Pascal Git branches/refs. The exact compiler version (`fpc.version`) is extracted automatically from `compiler/version.pas`, recording both the 8-character commit short SHA (in the archive filename/`id` and `git.commitShort`) and the full 40-character commit SHA (`git.commit` in `component.json`).
- **100% Portable User-Scope Layout:** No hardcoded machine paths. An isolated per-compiler `fpc.cfg` is generated automatically upon installation into `~/.nikrun/sdk/compilers/<id>`.
- **Bundled RTL & Packages Sources:** Every Compiler archive includes clean `.pas`, `.pp`, and `.inc` source files of the Free Pascal Runtime Library (`source/rtl`) and standard `source/packages` required by the built-in Language Server (`nik lsp`) for instant navigation and code intelligence.
- **Automated Nightly Updates:** A scheduled GitHub Actions workflow checks all branches configured in [`versions.json`](./versions.json) nightly against the commit SHAs published in `index.json` (`compilers`, `targetUnits`, and `docs`) and rebuilds only the branches that received upstream commits.
- **Pinnable Builds:** A rebuild does not replace previous builds. `index.json` keeps the newest 10 builds per Free Pascal version and triplet (`publish-release.ps1 -KeepBuilds`), each with its own archive per commit, so a compiler pinned in `nik.lock` stays installable after later rebuilds. `nik` installs the newest build unless `nik.lock` pins one.

### How Nikrun SDKs Compare

| Aspect | Official freepascal.org Installers | Nikrun SDKs |
| :--- | :--- | :--- |
| **Installation & Isolation** | OS-specific system installers (`.exe` wizard, root `.pkg`, interactive `install.sh` writing `/etc/fpc.cfg`) that hardcode machine paths globally. | **100% portable user-scope `.zip`** requiring no admin/root privileges, with an identical layout across Windows, Linux, and macOS under `~/.nikrun/sdk/`. |
| **`fpc.cfg` & Modern OS Support** | Global configuration; official `3.2.2` installers frequently hit missing Xcode sysroot (`-XR`) or Linux multiarch `crtbegin.o` / `libc` path snags. | **Zero-config per-compiler `fpc.cfg`:** `nik` resolves macOS `xcrun` SDK sysroots and Linux library paths automatically and invokes `ppc*` with `-n @fpc.cfg`. |
| **Multi-Version & Nightly Trunk** | Infrequent static releases (`3.2.2` is from 2021); parallel installs collide in `PATH` and `fpc.cfg`; no prebuilt `main` (`3.3.1`) or `fixes_3_2`. | **Side-by-side versions + nightly builds:** Prebuilt archives for stable (`3.2.2`, `3.2.4`), maintenance (`fixes_3_2` / `3.2.5`), and trunk (`main` / `3.3.1`). |
| **Native 64-Bit & Cross-Compilation** | No official download for **Windows ARM64 (`aarch64-win64`)**; manual cross-compiler and binutils/sysroot assembly required for cross-builds. | Native 64-bit `ppcx64` / `ppca64` compilers everywhere (including **native `aarch64-win64`**) plus companion `ppcross*`, **Target Units**, **Cross-Tools**, and **Sysroot** components. |
| **Bundled RTL & Package Sources** | Binary installers and source archives are often separate downloads or placed in OS-dependent directories. | **IDE & LSP ready:** Every Compiler archive includes clean `.pas`, `.pp`, and `.inc` sources under `source/rtl` and `source/packages`. |
| **CLI, CI/CD & Integrity** | Designed around manual downloads and interactive setup wizards. | Uniform `component.json` + `index.json` (`compilers`, `targetUnits`, `crossTools`, `sysroots`, `docs`) with SHA-256 checksums for unattended `nik sdk install`. |

---

## Architecture

```mermaid
flowchart LR
    subgraph Config["1. Configuration & Git Source"]
        VJ["versions.json\n(Tracked FPC Branches & Bootstrap URLs)"]
        GIT["Git Repo & Branch\n(Validate Repo & Read compiler/version.pas)"]
    end

    subgraph Build["2. Build & Package (build.ps1)"]
        BOOT["Prepare Bootstrap\n(.work/bootstrap-...)"]
        SRC["Compile FPC, Cross-Compiler & Units\n(Isolated PATH -> make all install)"]
        STAGE["Stage Compiler & Target Units\n(Write component.json per archive)"]
        ZIP["Portable SDK Component Archives\n(dist/nikrun-fpc-sdk-*.zip & nikrun-fpc-target-*.zip)"]

        BOOT --> SRC --> STAGE --> ZIP
    end

    subgraph Install["3. Setup & Verification (test.ps1)"]
        TEST["test.ps1\n(Extracts to ~/.nikrun/sdk/compilers,\ngenerates fpc.cfg & runs smoke test)"]
        ZIP --> TEST
    end

    VJ --> GIT --> BOOT
```

### Supported Free Pascal Branches (`versions.json`)

| Branch / Git Ref | Channel | Current FPC Version | Windows (x86_64) | Windows (aarch64) | Linux (x86_64) | Linux (aarch64) | macOS (x86_64) | macOS (aarch64) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`release_3_2_2`** | `stable` | `3.2.2` | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`release_3_2_4`** | `stable` | `3.2.4` | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`fixes_3_2`** | `insider` | `3.2.5` *(moving)* | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`main`** | `insider` | `3.3.1` *(moving)* | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

---

## Quick Start

To install prebuilt SDK components as a developer, use the **`nik` CLI** ([`nikrun/cli`](https://github.com/nikrun/cli)):

```bash
nik sdk list --remote            # Browse available Compilers, Target Units, Cross-Tools & Sysroots
nik sdk install 3.2.4            # Download, SHA-256 verify, and configure Free Pascal 3.2.4
nik sdk install 3.3.1            # Install nightly Free Pascal 3.3.1 side by side
nik sdk update                   # Update installed SDK components to the newest prebuilt commits
```

---

## Component Archive Layout

```text
nikrun-fpc-sdk-<version>-<commitShortSha>-<cpu>-<os>.zip
├── component.json             # schemaVersion: 1, kind: "compiler", id, channel, fpc, git, host, builtAtUtc & paths
├── bin/
│   └── <cpu>-<os>/            # fpc, ppcx64/ppca64, ppcross*, fpcmkcfg, make, ld, as, ar, windres...
│                              # (fpc.cfg is generated here upon installation)
├── units/
│   └── <cpu>-<os>/            # Precompiled .ppu units (rtl, fcl-*, rtl-generics, etc.)
├── source/
│   ├── rtl/                   # Clean RTL source files (.pas, .pp, .inc) for nik lsp
│   └── packages/              # Clean standard package source files for nik lsp
└── licenses/                  # Upstream FPC (GPLv2+, COPYING.FPC), binutils (GPLv3) & notice files
```

Target Units (`nikrun-fpc-target-*.zip`, `kind: "targetunits"`), Cross-Tools (`nikrun-cross-tools-*.zip`, `kind: "crosstools"`), Sysroot (`nikrun-sysroot-*.zip`, `kind: "sysroot"`), and Documentation (`nikrun-fpc-docs-*.zip`, `kind: "docs"`) archives follow the same pattern with `component.json` at the archive root alongside `units/`, `bin/`, `sysroot/`, or `xml/`/`examples/`/`tex/`/`syntax/`/`ObjectPascal.ebnf` and `licenses/`.

> **Note on `ppc*` vs. `fpc`:** In Free Pascal, `ppcx64` / `ppca64` (*Portable Pascal Compiler*) is the actual CPU-specific compiler backend, whereas `fpc` (`compiler/utils/fpc.pp`) is a thin upstream CLI wrapper that selects a `ppc*` binary and forwards flags. Both paths are recorded in `component.json` (`paths.ppc`, `paths.fpc`, and `paths.crossCompilers`): `nik` invokes `ppc*` / `ppcross*` directly to avoid an extra wrapper hop and global `PATH` side effects, while `fpc` remains included for compatibility with external scripts and Makefiles.

---

## Development & Testing

### 1. Build Compiler & Target Units Archives (`build.ps1`)

```powershell
# Build the default branch/ref from versions.json (release_3_2_4)
.\build.ps1

# Build the Free Pascal development trunk (main) or 3.2 maintenance branch
.\build.ps1 -Branch main
.\build.ps1 -Branch fixes_3_2

# Validate repository, fetch source, and inspect extracted version/commit metadata without compiling
.\build.ps1 -Branch main -VerifySourceOnly
```

**Key Parameters:** `-Branch` (`-GitRef`), `-Channel` (`stable`, `insider`), `-RepoUrl` (`-GitRepo`), `-Commit`, `-TargetOs` (`auto`, `win64`, `linux`, `darwin`), `-TargetCpu` (`auto`, `x86_64`, `aarch64`), `-SkipCrossCompiler`, `-SkipZip`, `-VerifySourceOnly`.

### 2. Smoke-Test a Compiler Archive (`test.ps1`)

```powershell
# Extract the most recently built Compiler archive from ./dist, configure fpc.cfg, and run smoke test
.\test.ps1

# Test a specific Compiler archive or an already installed Compiler directory
.\test.ps1 -ZipPath .\dist\nikrun-fpc-sdk-3.2.4-66940ee6-x86_64-win64.zip -InstallRoot "C:\Tools\nikrun-compilers"
.\test.ps1 -SdkPath "$env:USERPROFILE\.nikrun\sdk\compilers\nikrun-fpc-sdk-3.2.4-66940ee6-x86_64-win64"
```

### 3. Build & Verify Documentation Archives (`build-docs.ps1`, `test-docs.ps1`)

```powershell
# Build Documentation archive for the default branch or main
.\build-docs.ps1
.\build-docs.ps1 -Branch main

# Validate documentation repository and FPC version resolution without packaging
.\build-docs.ps1 -Branch main -VerifySourceOnly

# Extract and verify the most recently built Documentation archive
.\test-docs.ps1
```

### 4. Cross-Tools, Sysroots & Release Automation Scripts

```powershell
# Check upstream Git commits against versions.json and preview the filtered build matrix
.\resolve-matrix.ps1 -Branch main,fixes_3_2 -TargetFilter x86_64-win64 -ForceRebuild

# Dry-run index.json & release-notes.md generation locally from ./dist archives
.\publish-release.ps1 -InputDir .\dist -Repository nikrun/sdk -DryRun

# Test the index.json merge & component.json validation offline with fake archives
.\test-publish-release.ps1

# Render the Markdown version-by-target release notes table from an existing index.json
.\format-release-notes.ps1 -IndexPath .\index.json -OutputPath .\release-notes.md
```

Linux Cross-Tools and Debian 11 (`glibc-2.31`) Sysroot archives are built via [`scripts/build-cross-tools-linux.sh`](./scripts/build-cross-tools-linux.sh) and [`scripts/build-linux-sysroot.sh`](./scripts/build-linux-sysroot.sh) (automated in [`.github/workflows/build-cross-tools.yml`](./.github/workflows/build-cross-tools.yml)).

---

## License

Copyright (c) 2026 The Nikrun Contributors.

Pipeline scripts and configuration in this repository are licensed under the **GNU General Public License v3.0 or later** (`GPL-3.0-or-later`) — see [LICENSE](./LICENSE).

> **Note on Bundled Upstream Toolchains:** Built Free Pascal compiler binaries, runtime libraries, documentation, binutils, sysroot C runtime libraries, and bundled source files inside generated SDK component archives remain under their respective upstream [Free Pascal licenses](https://www.freepascal.org/faq.html#general-license) and GNU / LLVM / Debian package licenses (GPLv2+ for the compiler; modified LGPL with static linking exception for the RTL and packages; LGPL-2.0-or-later / GPL-2.0 for bundled Free Pascal documentation; GPLv3 / Apache-2.0 with LLVM Exception for bundled platform binutils; LGPL-2.1+ / GPL-3.0-with-GCC-exception for Linux sysroot runtime files). Compiling your own applications with Nikrun SDKs imposes no licensing restrictions on your code.
