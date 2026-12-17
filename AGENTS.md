# AI Agent Guidelines (`nikrun/sdk`)

**Nikrun** is a zero-config, user-scope toolchain for **Free Pascal & Object Pascal**. This repository (`nikrun/sdk`) contains the portable Free Pascal SDK build pipeline, `versions.json`, the `component.json` and `index.json` schemas, and the nightly GitHub Releases (`latest`). The CLI that consumes them is `nikrun/cli`; all repositories are listed at https://github.com/nikrun.

> Canonical end-user SDK and `component.json` documentation lives at **[nikrun.dev/docs/sdks](https://nikrun.dev/docs/sdks)** and **[nikrun.dev/docs/reference/manifest](https://nikrun.dev/docs/reference/manifest)** ([`nikrun/web` `src/docs/`](https://github.com/nikrun/web/tree/main/src/docs)). Keep [`README.md`](./README.md) focused on the SDK build pipeline and contributor workflows rather than duplicating end-user `nik sdk` tutorials.

---

## SDK Components Contract

- **Umbrella & Component Kinds:** **SDK** refers to everything `nik` installs under `~/.nikrun/sdk/` (`nik sdk`). Each archive and installed directory (`~/.nikrun/sdk/<dir>/<id>/`) represents one **SDK component** with a single `component.json` (`schemaVersion: 1`, `kind`):
  - `compiler` (**Compiler**, `~/.nikrun/sdk/compilers/<id>/`, `nikrun-fpc-sdk-*.zip`) — host Free Pascal compiler, companion cross-compiler, host binutils, host `.ppu` units, and `source/rtl` & `source/packages`.
  - `targetunits` (**Target Units**, `~/.nikrun/sdk/targetunits/<id>/`, `nikrun-fpc-target-*.zip`) — host-independent precompiled RTL & package `.ppu` units for cross-compilation.
  - `crosstools` (**Cross-Tools**, `~/.nikrun/sdk/crosstools/<id>/`, `nikrun-cross-tools-*.zip`) — host-specific GNU Binutils (`as`, `ld`, `ar`, `strip`, `objcopy`) for a target OS.
  - `sysroot` (**Sysroot**, `~/.nikrun/sdk/sysroots/<id>/`, `nikrun-sysroot-*.zip`) — symlink-free C runtime sysroot for a target (e.g. Debian 11 / `glibc-2.31`).
  - `docs` (**Documentation**, `~/.nikrun/sdk/docs/<id>/`, `nikrun-fpc-docs-*.zip`) — platform-independent Free Pascal documentation (`xml/`, `examples/`, `tex/`, `syntax/`, `ObjectPascal.ebnf`).
- **`index.json` Top-Level Collections:** `compilers`, `targetUnits`, and `docs` (each carrying `channel: "stable" | "insider"` from `versions.json`), `crossTools`, `sysroots` (alongside `schemaVersion`, `releaseTag`, `updatedAtUtc`).

---

## Core Engineering Rules

- **Terminology:** **Nikrun** (capitalized prose, no backticks) = the ecosystem; **`nik`** (lowercase, backticks) = the CLI binary; **Free Pascal** (always with a space). Use the component labels **Compiler**, **Target Units**, **Cross-Tools**, **Sysroot**, and **Documentation** (never `Host SDK`, `Target Units Pack`, `Cross-Tools Pack`, `Target Sysroot Pack`, or `pack`). Keep technical identifiers (`~/.nikrun`, `NIKRUN_HOME`, `nik.yaml`, `nik.lock`, `nikrun.nikrun`, `nikrun.dev`) in exact lowercase.
- **Clean-Room Supply Chain:** Bootstrap strictly from official Free Pascal releases/sources, GNU Binutils tarballs (SHA-512 verified), and Debian mirror packages (SHA-256 verified) configured in `versions.json`; never depend on unverified third-party binaries.
- **Pre-Production Schema Policy:** Nikrun is not yet in production use. Do not add backwards-compatibility fallbacks or dual-format support for retired manifest filenames, `kind` strings, or `index.json` keys; update `nikrun/sdk` and `nikrun/cli` (`src/nik.sdk/`) cleanly in lockstep.
- **Cross-Platform Parity:** Support `win64`, `linux`, and `darwin` (`x86_64` and `aarch64`) cleanly in PowerShell (`pwsh` 7+ on Linux/macOS and Windows PowerShell 5.1 / `pwsh` on Windows) and POSIX/Bash scripts (`scripts/*.sh`).

---

## Build & Verification Commands

Run commands from the repository root (`pwsh` / Windows PowerShell):

```powershell
# Validate upstream Git source & extracted compiler/version.pas metadata without compiling
.\build.ps1 -Branch main -VerifySourceOnly

# Build & smoke-test a Documentation archive
.\build-docs.ps1 -Branch main
.\test-docs.ps1

# Preview CI branch/target build matrix
.\resolve-matrix.ps1 -Branch main,fixes_3_2 -TargetFilter x86_64-win64 -ForceRebuild

# Smoke-test an existing Compiler archive in ./dist or an installed Compiler directory
.\test.ps1

# Dry-run index.json and release-notes.md generation locally
.\publish-release.ps1 -InputDir .\dist -Repository nikrun/sdk -DryRun

# Test the index.json merge & component.json validation without GitHub access (runs in CI)
.\test-publish-release.ps1
```

- **Index history:** `index.json` keeps the newest `-KeepBuilds` (default 10) builds per `fpc.version` and `host.triplet` (for `compilers`) or `target.triplet` (for `targetUnits`), because `nik.lock` pins a compiler build by commit (`git.commit` in `index.json`, `gitCommit` in `nik.lock`) and `sha256`. Do not drop older builds on rebuild. `builtAtUtc` must stay ISO 8601 UTC (`yyyy-MM-ddTHH:mm:ssZ`): `nik` picks the newest build by comparing it as text.

> **Note:** `.\build.ps1` compiles Free Pascal from source and takes several minutes; only run a full compile when modifying the build or packaging logic itself.
