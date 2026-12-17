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

This repository contains the clean-room build pipeline, upstream Free Pascal branch configuration ([`versions.json`](./versions.json)), and GitHub Actions automation that compile, smoke-test, and publish portable **Free Pascal** SDK component archives and the machine-readable `index.json` registry consumed by `nik sdk` and `nik build`.

---

## End-User Documentation

To install, update, or cross-compile with prebuilt Nikrun SDK components via the `nik` CLI, see the public documentation on **[nikrun.dev](https://nikrun.dev/docs/)**:

- **[SDK Guide (`nik sdk`)](https://nikrun.dev/docs/sdks)** — Installing and managing Compilers, Target Units, Cross-Tools, Sysroots, and Documentation under `~/.nikrun/sdk/`.
- **[Cross-Compiling](https://nikrun.dev/docs/cross-compiling)** — Supported host → target matrix and automatic component provisioning.
- **[Component Manifest Reference (`component.json`)](https://nikrun.dev/docs/reference/manifest#_3-component-manifest-component-json)** — Exact schema for `compiler`, `targetunits`, `crosstools`, `sysroot`, and `docs` archives.

---

## Pipeline Architecture & Produced Archives

Each pipeline run stages self-contained `.zip` archives with a `component.json` (`schemaVersion: 1`) at the archive root:

| Kind (`component.json`) | Archive Pattern | Pipeline Script / Workflow |
| :--- | :--- | :--- |
| `compiler` | `nikrun-fpc-sdk-<ver>-<sha>-<host>.zip` | `build.ps1`, `test.ps1` (`build-fpc-sdk.yml`) |
| `targetunits` | `nikrun-fpc-target-<ver>-<sha>-<target>.zip` | `build.ps1` (`build-fpc-sdk.yml`) |
| `crosstools` | `nikrun-cross-tools-linux-<ver>-<host>.zip` | `scripts/build-cross-tools-linux.sh` (`build-cross-tools.yml`) |
| `sysroot` | `nikrun-sysroot-<baseline>-<target>.zip` | `scripts/build-linux-sysroot.sh` (`build-cross-tools.yml`) |
| `docs` | `nikrun-fpc-docs-<ver>-<sha>.zip` | `build-docs.ps1`, `test-docs.ps1` (`build-fpc-sdk.yml`) |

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

- **Automated Nightly Updates:** A scheduled GitHub Actions workflow checks all branches configured in [`versions.json`](./versions.json) nightly against the commit SHAs published in `index.json` (`compilers`, `targetUnits`, and `docs`) and rebuilds only the branches that received upstream commits.
- **Retention of Pinned Builds:** Rebuilds do not overwrite previous commit archives. `publish-release.ps1 -KeepBuilds` retains the newest 10 builds per Free Pascal version and triplet in `index.json` so compilers pinned in `nik.lock` remain installable.

### Tracked Free Pascal Branches (`versions.json`)

| Branch / Git Ref | Channel | Current FPC Version | Windows (x86_64) | Windows (aarch64) | Linux (x86_64) | Linux (aarch64) | macOS (x86_64) | macOS (aarch64) |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`release_3_2_2`** | `stable` | `3.2.2` | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`release_3_2_4`** | `stable` | `3.2.4` | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`fixes_3_2`** | `insider` | `3.2.5` *(moving)* | ✅ | *(via `x86_64`)* | ✅ | ✅ | ✅ | ✅ |
| **`main`** | `insider` | `3.3.1` *(moving)* | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |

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
