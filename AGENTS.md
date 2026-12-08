# AI Agent Guidelines (`nikrun/sdk`)

**Nikrun** is a zero-config, user-scope toolchain for **Free Pascal & Object Pascal**. This repository (`nikrun/sdk`) contains the portable Free Pascal SDK build pipeline, `versions.json`, the `sdk-manifest.json` / `index.json` schemas and the nightly GitHub Releases (`latest`). The CLI that consumes them is `nikrun/cli`; all repositories are listed at https://github.com/nikrun.

> *(Local multi-repo workspace)* Consult **`../internal-notes/messaging.md`** when present locally for binding terminology (`Free Pascal` always with a space, **Nikrun** vs. **`nik`**) and the uniform README blueprint.

---

## Core Engineering Rules

- **Terminology:** Follow the binding rules in `../AGENTS.md` and `../internal-notes/messaging.md` when present locally. In short: **Nikrun** (prose, no backticks) = the ecosystem, `nik` (lowercase, backticks) = the CLI binary; keep technical identifiers (`~/.nikrun`, `NIKRUN_HOME`, `nik.yaml`, `nikrun.vscode`) in exact lowercase.
- **Clean-Room Supply Chain:** Bootstrap strictly from official Free Pascal releases/sources (`versions.json`); never depend on unverified third-party compiler binaries.
- **Archive Contract Stability:** Changes to `sdk-manifest.json` or `index.json` fields must remain backward-compatible with `nik` (`nik.sdk.config.pas` in `nikrun/cli`).
- **Cross-Platform Parity:** Support `win64`, `linux`, and `darwin` (`x86_64` and `aarch64`) cleanly in PowerShell (`pwsh` 7+ on Linux/macOS and Windows PowerShell / `pwsh` on Windows).

---

## Build & Verification Commands

Run commands from the repository root (`pwsh` / Windows PowerShell):

```powershell
# Validate upstream Git source & extracted compiler/version.pas metadata without compiling
.\build.ps1 -Branch main -VerifySourceOnly

# Preview CI branch/target build matrix
.\resolve-matrix.ps1 -Branch main,fixes_3_2 -TargetFilter x86_64-win64 -ForceRebuild

# Smoke-test an existing SDK archive in ./dist or an installed SDK directory
.\test.ps1

# Dry-run index.json and release-notes.md generation locally
.\publish-release.ps1 -InputDir .\dist -Repository nikrun/sdk -DryRun

# Test the index.json merge without GitHub access (runs in CI before the build matrix)
.\test-publish-release.ps1
```

- **Index history:** `index.json` keeps the newest `-KeepBuilds` (default 10) builds per `fpc.version` and `target.triplet`, because `nik.lock` pins a build by commit (`git.commit` in `index.json`, `gitCommit` in `nik.lock`) and `sha256`. Do not drop older builds on rebuild. `builtAtUtc` must stay ISO 8601 UTC (`yyyy-MM-ddTHH:mm:ssZ`): `nik` picks the newest build by comparing it as text.

> **Note:** `.\build.ps1` compiles Free Pascal from source and takes several minutes; only run a full compile when modifying the SDK build/packaging logic itself.
