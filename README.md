# opencode-termux

[OpenCode](https://github.com/anomalyco/opencode) for Android/Termux (aarch64, bionic), built from upstream source by
GitHub Actions and published as releases of this repository.

Each release has:

| Asset | What it is |
|---|---|
| `opencode2-<version>-android-aarch64.zip` | `opencode2` (wrapper), `opencode2.bin` (OpenCode), `LICENSE` (OpenCode's), `NOTICE` |
| `SHA256SUMS` | `<sha256>  <zip name>` |
| `manifest.json` | The upstream repo, tag and commit; Bun's version and runtime sha256; zip and binary sha256 and size; embedded native images; patch hashes; the `bun audit` summary; the CI run |
| `smoke-report.json` | The smoke test of exactly this zip, run in the Termux aarch64 container |

The zip has the same flat layout and names as [guysoft/opencode-termux](https://github.com/guysoft/opencode-termux)'s
OpenCode 2 releases, so tools that install those can install these. The version is
`<upstream version>-android-termux.<N>`; the release tag is `v<version>`.

DSH's OpenCode app downloads these releases and checks a pinned sha256 and size.

## Install by hand (Termux)

```sh
v=2.6.4-android-termux.1
curl -fLO "https://github.com/<owner>/opencode-termux/releases/download/v$v/opencode2-$v-android-aarch64.zip"
curl -fLO "https://github.com/<owner>/opencode-termux/releases/download/v$v/SHA256SUMS"
sha256sum -c SHA256SUMS && unzip -d opencode2 "opencode2-$v-android-aarch64.zip"
./opencode2/opencode2 --version
```

`opencode2 acp` and `opencode2 serve` work. The interactive TUI (`opencode2` with no arguments) does not yet: see
Limits.

## How it is built

- OpenCode's CLI is a `bun build --compile` executable.
- Bun publishes an official `bun-linux-aarch64-android` runtime (NDK r27c, API 28). It includes the seccomp
  `SIGSYS`→`ENOSYS` handling Android needs.
- So the Android binary is a **cross-compile** on any glibc Linux host: no emulation, no NDK, no patched Bun.

| File | What it does |
|---|---|
| `versions.env` | Every pin: the upstream tag → commit sha (tags are unsigned, so the sha is the trust anchor), Bun's version and sha256 values, the Termux image digest, and the channel |
| `build.sh` | Fetches the pinned commit, verifies Bun, runs `bun install --frozen-lockfile --ignore-scripts`, applies `patches/`, cross-compiles, checks the ELF images, and packages the result (`SOURCE_DATE_EPOCH`, `zip -X`; see Reproducibility) |
| `patches/opencode-android-target.patch` | Adds a `linux-arm64-android` target to upstream's `packages/cli/script/build.ts` |
| `opencode2.wrapper.sh` | The `opencode2` wrapper (adapted from guysoft/opencode-termux, MIT) |
| `smoke/acp-smoke.mjs` | Drives the binary as an ACP client: `--version`, `initialize`, `session/new`, model switch, the model-not-found error, resume in a new process, delete, no processes left, and the free model list (no credentials). With `--root`/`--keep-session`/`--resume-id` it also tests an upgrade |
| `smoke/run-termux.sh` | Runs that smoke inside the pinned Termux aarch64 container |

What the patch changes for Android:

| Piece | On Android |
|---|---|
| opencode-pty and ripgrep | The static musl builds are embedded. A Termux `rg` on `PATH` is preferred |
| `@parcel/watcher` | Replaced by a stub that throws; OpenCode catches it. The wrapper also sets `OPENCODE_DISABLE_FILEWATCHER` |
| iroh | Left out |
| fff | Never loaded on Android; search uses ripgrep |
| OpenTUI's `libopentui.so` | Not shipped yet |

The channel is `android-termux`, like guysoft's 2.0.0 build. OpenCode names its database after the channel, so
upgrading from that build keeps your sessions; the database migrates forward.

### Local build

Any glibc Linux host (x86_64 or aarch64) works, as an unprivileged user. It needs `git curl unzip zip sha256sum`.

```sh
WORK=~/.cache/oc-work CACHE_DIR=~/.cache/oc-cache ./build.sh      # -> $WORK/out/
smoke/run-termux.sh "$WORK/out"                                    # needs an arm64 docker host
```

- Disk: about 6 GB in `WORK` and 5 GB in `CACHE_DIR`.
- A rerun moves the previous `src/`, `out/` and `stage/` to the trash (`gio trash`, else `$WORK/.trash/`).

**Reproducibility.** Two builds of the same commit in the **same** `WORK` path give a byte-identical `opencode2.bin`.
Bun keeps the absolute path of a few `node_modules` files in the bundle, so:
- a different `WORK` path gives a different binary;
- a local build records your `WORK` path. Publish only CI builds, which use the runner's `$RUNNER_TEMP/oc`.

## The workflow (`.github/workflows/build.yml`)

It runs only on manual dispatch (Actions → build → Run workflow), with these inputs:

| Input | Default | Meaning |
|---|---|---|
| `tag` | `v2.6.4` | The upstream tag |
| `sha` | empty | The tag's commit sha. Required for a tag not in `KNOWN_TAGS` |
| `build_number` | `1` | The N in `-android-termux.N` |
| `publish` | `true` | Create the release |
| `draft` | `false` | Create it as a draft |
| `prerelease` | `false` | Mark it as a pre-release |

The jobs:

| Job | Runner | Permissions | What it does |
|---|---|---|---|
| `build` | `ubuntu-24.04-arm` | `contents: read`, no secrets | Builds and runs the Termux smoke |
| `release` | `ubuntu-24.04` | `contents: write`, only `GITHUB_TOKEN`, runs no upstream code | Verifies `SHA256SUMS`, the manifest and that the smoke passed, then creates `v<version>`. It never replaces an existing release |

- No secrets are used.
- Actions are pinned by commit sha, the upstream tag by commit, Bun downloads by sha256, and the Termux image by digest.
- There is no `pull_request_target`.

**Runners.** Per GitHub's docs, standard GitHub-hosted runners in **public** repositories are free and do not count
against included minutes. Arm64 Linux (`ubuntu-24.04-arm`, 4 vCPU, 16 GB) is one of them. Sources:
- "Standard GitHub-hosted runners for public repositories" in the GitHub-hosted runners reference;
- "Billing for GitHub Actions".

A run takes roughly 10 to 15 minutes: `bun install`, the 8 s compile, and the Termux packages for the smoke.

**A new upstream version:**
1. Add `vX.Y.Z=<commit sha>` to `KNOWN_TAGS`, or pass `sha` once.
2. If upstream's `packageManager` changed, update `BUN_VERSION` and the three sha256 values from Bun's
   `SHASUMS256.txt`. `build.sh` refuses a mismatch.
3. Check that the patch still applies. `build.sh` runs `git apply --check` and stops if it does not.

## Limits

- **No TUI yet.** OpenTUI's `libopentui.so` has no Android build here. `build.sh` ships one if `LIBOPENTUI=` points
  at it.
- **bun-pty's native library** embedded in the binary is the glibc build, because OpenCode's platform switch does not
  know `android`. Only the interactive terminal API uses it, and it fails on Android. ACP and the shell tool do not
  use it.
- **opencode-pty's daemon** is started detached and outlives OpenCode by design.
- **The smoke container is not Android.** It is Termux's userland on the runner's kernel, without Android's SELinux
  or app seccomp. Expect differences only a device shows.
- **Upstream advisories.** `bun audit` of upstream's lockfile is recorded in each `manifest.json`. They are upstream's
  to fix.

## License

This repository's scripts are MIT (see `LICENSE`). OpenCode is MIT (Copyright (c) 2025 opencode). For Bun
(MIT, with LGPL-2 JavaScriptCore/WebKit), ripgrep and guysoft/opencode-termux, see `NOTICE`. The zip carries OpenCode's
`LICENSE` and this `NOTICE`.
