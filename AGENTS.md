# AGENTS.md

Instructions for agents working on **bin-zig**, a Zig port of
[marcosnils/bin](https://github.com/marcosnils/bin).

Read this file before changing code. It covers the two recurring jobs:

1. Pulling upstream Go changes and porting them to Zig.
2. Building, releasing, and self-updating the Windows binary.

## Task modes

- **Port only** (the user says "pull upstream" / "sync"): translate the Go
  changes, add tests and docs, run the suite, and commit/push the source. Do not
  bump the version, tag, or create a release.
- **Ship a release** (the user says "release", "build and publish", or "sync and
  ship"): do the port (if any), then follow [Release workflow](#release-workflow)
  through the GitHub release and self-update verification.
- **Release only**: the tree already contains the change; bump, build, tag,
  publish, verify.

When in doubt, finish the port with tests and stop before tagging; tagging is
the irreversible step.

## Ground rules

- **Zig 0.15.2, not 0.16.** `zig version` must print `0.15.2`. The code targets
  the 0.15.2 standard library; `.minimum_zig_version` in `build.zig.zon` is
  `0.15.2`. Do not use 0.16-only APIs or syntax. When in doubt, copy the
  pattern already used in this repo (`std.ArrayList(T).empty`, allocator
  arguments on every mutating call, `b.createModule`, etc.), not what the
  latest Zig docs show.
- **Upstream Go is the behaviour reference.** For ported features, match
  upstream's semantics, defaults, prompts, flags, config JSON, and CLI text.
  Do not invent a "better" UX while porting. Zig-only improvements must be
  deliberate, documented in `README.md` under *Notes vs. the reference*, and
  listed under
  [Preserve these advantages](#preserve-these-advantages-over-upstream).
- **Windows x86/x86_64 and Linux x86/x86_64 are the shipped targets.** Releases
  contain one asset per target. Do not add other platforms unless the user
  explicitly asks.
- **Config compatibility is a contract.** The JSON config must stay
  byte-compatible with the Go version (`default_path`, `bins`, and the
  `config.Binary` field names). Never rename fields or change the resolution
  order of the config location.
- **CLI output parity matters.** Help text, errors, log lines, prompts, and the
  `list` table are matched intentionally (see `src/cli.zig` and
  `src/list.zig`). Port upstream message changes instead of paraphrasing.
- **No new runtime dependencies.** The binary must stay self-contained. `go`
  and `docker` are only used by their providers when the user asks for them;
  `bzip2` is an optional external tool.
- **Never rewrite published history or move/delete a released tag.** Releases
  are immutable. Fix forward with a new patch version.

## Toolchain and commands

```sh
zig version                                   # must be 0.15.2
zig build test --summary all                  # full test suite (currently 110 tests)
zig build -Doptimize=ReleaseSafe              # native Windows release build
zig build -Dtarget=x86-windows-gnu -Doptimize=ReleaseSafe
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build -Dtarget=x86-linux-musl -Doptimize=ReleaseSafe
```

On Windows, `just` wraps the common commands (`just build`, `just debug`,
`just clean`, `just install-zig`). The Justfile uses PowerShell.

Notes:

- The test suite starts loopback HTTP servers. Warnings about a 1-second stall
  during the download/timeout tests are expected and the tests still pass.
- The repo is **not** `zig fmt --check` clean: source files use CRLF and
  formatting has drifted. Do not run `zig fmt` across files; it rewrites line
  endings and creates a huge unrelated diff. Match the surrounding style by
  hand.
- Build output lives in `zig-out/` and `.zig-cache/`; both are gitignored.
  Never commit either, and never commit a built `.exe`.

## Layout

| Upstream (Go) | Port (Zig) |
| --- | --- |
| `main.go`, `cmd/root.go`, `cmd/error.go` | `src/main.zig`, `src/cli.zig`, `src/options.zig` |
| `cmd/install.go` | `src/install.zig` |
| `cmd/update.go` | `src/update.zig` |
| `cmd/ensure.go` | `src/ensure.zig` |
| `cmd/list.go` | `src/list.zig` |
| `cmd/pin.go`, `cmd/unpin.go` | `src/pin.zig` |
| `cmd/prune.go` | `src/prune.zig` |
| `cmd/remove.go` | `src/remove.zig` |
| `pkg/assets` | `src/assets.zig` |
| `pkg/config` | `src/config.zig` |
| `pkg/httpclient` | `src/http_util.zig`, `src/download.zig`, `src/timeout.zig` |
| `pkg/options` | `src/options.zig` |
| `pkg/prompt` | `src/prompt.zig` |
| `pkg/providers/github.go` | `src/github.zig` |
| `pkg/providers/gitlab.go` | `src/gitlab.zig` |
| `pkg/providers/codeberg.go` | `src/codeberg.zig` |
| `pkg/providers/hashicorp.go` (+ `_types.go`) | `src/hashicorp.zig` |
| `pkg/providers/helm.go` | `src/helm.zig` |
| `pkg/providers/goinstall.go` | `src/goinstall.zig` |
| `pkg/providers/docker.go` | `src/docker.zig` |
| `pkg/providers/providers.go`, `httprelease.go` | `src/providers.zig` |
| `pkg/strings` helpers | `src/utils.zig`, `src/semver.zig`, `src/checksum.zig` |
| *(Zig extensions)* | `src/clean.zig`, `src/info.zig`, `src/version.zig` |

Supporting files: `src/root.zig` re-exports the library API, `src/list.zig`
renders the table, `src/version.zig` is the single source for `-v`, and
`src/tests/` holds cross-module tests.

## Syncing upstream

**Last synced upstream tag: `v0.30.0`** (ported in release `v1.0.4`). Update
this line every time a sync completes.

One-time setup:

```sh
git remote add upstream https://github.com/marcosnils/bin
git fetch upstream --tags --prune
```

For each sync:

1. Find the new upstream release/tag:

   ```sh
   gh release list -R marcosnils/bin --limit 10
   git tag --sort=-v:refname -l 'v*' | head -20
   ```

   Upstream tags share the `vX.Y.Z` namespace with this repo's release tags.
   Today upstream is `v0.x` and local tags are `v1.x`, so there is no clash.
   If `git fetch upstream --tags` refuses to update a tag, do not force it:
   read the Go source through `gh api` or a temporary clone instead.

2. Review everything since the last synced tag, tests included:

   ```sh
   gh api repos/marcosnils/bin/compare/v0.30.0...v0.31.0 \
     --jq '.commits[] | .sha[0:8]+" "+.commit.message'
   git diff --stat upstream/v0.30.0..upstream/v0.31.0
   git diff upstream/v0.30.0..upstream/v0.31.0 -- pkg cmd
   git show upstream/v0.31.0:pkg/assets/assets.go
   ```

   Read the release notes (`gh release view <tag> -R marcosnils/bin`) and the
   linked PRs. Port the *intent and edge cases*, not the Go syntax.

   Before translating, re-read
   [Preserve these advantages](#preserve-these-advantages-over-upstream).
   Where the diff touches one of them, keep our behaviour and adapt the port
   to it.

3. Port in this order; each step ends with a working build:
   1. `pkg/options` / `pkg/config` — flags, env vars, config fields.
   2. `pkg/assets` — asset scoring, selection, sanitization, extraction.
   3. `pkg/providers/*` — one provider at a time.
   4. `pkg/httpclient` — timeouts, proxies, retries (see `http_util.zig` and
      `download.zig`).
   5. `cmd/*` — command wiring, output text, exit codes.
   6. `pkg/prompt`, `pkg/strings` — interactive and formatting helpers.

4. Translation rules:
   - Before porting a file, check it against
     [Preserve these advantages](#preserve-these-advantages-over-upstream).
     Do not replace a listed behaviour with upstream's implementation.
   - Parse URLs through `Provider` (`src/providers.zig`). Do not hand-roll
     host/path parsing in a command.
   - Fetch with `http_util.zig`; it applies proxy env vars, auth headers, and
     the 0.15.2 client setup. Do not create a bare `std.http.Client` in new
     code without a reason.
   - Select assets through `assets.Filter`. Reuse `sanitizeName` for anything
     that must match names across versions.
   - All allocations come from the caller's arena in normal runs. Tests use
     `std.testing.allocator` and must not leak.
   - Providers implement the `fetch`/`getLatestVersion` calls in
     `src/providers.zig`; keep `File`, `Release`, and `FetchOpts` in sync with
     upstream semantics.
   - Preserve Windows behaviour: `.exe` handling, running-image replacement
     (`.new`/`.old` siblings), console VT mode, and blocked Winsock receives.
     These are already solved; do not replace them with naive `rename`/`sleep`.
   - If upstream adds a new source module, add its tests to `build.zig`
     (`b.addTest` + `test_step.dependOn`) or put the tests in `src/tests/`.
     Tests inside already-registered modules run automatically.

5. Port upstream tests for changed behaviour. Place provider/asset tests in
   `src/tests/` or in `test` blocks in the module. Include regression tests for
   every upstream bug fix.

6. Update documentation:
   - `README.md`: new commands/flags, provider behaviour, and
     *Notes vs. the reference*.
   - `README.md` *Versioning*: the upstream tag and PRs now covered.
   - This file: the **Last synced upstream tag** line.
   - `src/version.zig` comment only if the reference version mentioned there
     changes.

7. Verify before committing:

   ```sh
   zig build test --summary all
   zig build -Doptimize=ReleaseSafe
   ./zig-out/bin/bin.exe --help
   ./zig-out/bin/bin.exe -v
   ```

8. Commit with a Conventional Commit that explains what was synced and which
   upstream PRs/commits it covers. Do not bump the release version for a sync
   unless you are also cutting a release; the two can share one commit.

### Zig 0.15.2 pitfalls seen in this repo

- `std.ArrayList(T).empty` plus allocator-taking methods (`append(alloc, x)`,
  `deinit(alloc)`). The 0.16 API is different; do not import it.
- `std.http.Client` does not apply proxy environment variables automatically,
  and has no `NO_PROXY` matching; `http_util.zig` provides both. Keep
  `clientFor`'s bypass client process-lifetime like the others.
- TLS handshakes on one shared client race in 0.15.2; parallel update checks
  use one client per worker.
- A client copied with a shallow `ca_bundle` must not rescan it: `Bundle` owns
  growable buffers, so lazy rescans in several threads corrupt them (Linux
  panics inside `mremap`). Use `http_util.shareCerts` after a single
  `ensureCerts`; the shared bundle is read-only afterwards.
- `std.zip` flate rebasing can panic when extracting zip/gz archives; see the
  workaround around `src/assets.zig` and keep it when touching extraction.
- bzip2 was removed from the 0.15 std library; decompression shells out to
  `bzip2` on PATH.
- A blocked Winsock receive cannot be cancelled from another thread, which is
  why stalled transfers are abandoned and retried rather than cancelled. Keep
  ownership/lifetime comments intact when editing `timeout.zig`.
- On Windows, renaming over a running image fails; the install path in
  `src/install.zig` stages `.new` and, on `AccessDenied`, delegates the swap to
  a detached updater helper that runs after the owner exits.

### Preserve these advantages over upstream

These are deliberate improvements over the Go reference. Some do not exist
upstream; others fix cases where upstream hangs, installs the wrong artefact,
or fails outright. `README.md` *Notes vs. the reference* is the user-facing
copy of this list; keep the two in sync.

When a sync touches one of these areas, port upstream's intent into our shape
instead of replacing the behaviour with upstream's. Before finishing a sync,
walk this list and run the tests named with each item. If upstream later adopts
an equivalent, keep our regression test, verify the semantics match, and update
both lists instead of dropping the protection.

#### Transfers never hang silently

- **Ours:** `--timeout <seconds>` (default 30, `0` disables, or `BIN_TIMEOUT`)
  measures inactivity, not total transfer time; `--retries <n>` (default 2, or
  `BIN_RETRIES`) retries a transfer that fails mid-flight or stalls. Each
  attempt runs on its own thread, and a stalled attempt is abandoned and
  retried on a fresh connection. That is the only way to recover on Windows,
  where a blocked Winsock read cannot be woken from another thread.
- **Upstream:** no deadline and no retries; a peer that stops sending data
  blocks `bin` forever with no output.
- **Code:** `src/timeout.zig`, `src/http_util.zig` (`getBody`),
  `src/download.zig`.
- **Tests:** "the watchdog flags a transfer that goes silent", "retries are
  bounded and limited to transfer failures", "a peer that goes silent is
  aborted instead of hanging".
- **Do not:** replace the attempt/retry wrapper with a bare blocking read, or
  tear down the process-lifetime HTTP clients: an abandoned attempt can still
  be using them (see the ownership comments in `timeout.zig`).

#### Dead connections are retried, not fatal

- **Ours:** connection-level failures (`HttpConnectionClosing`, resets,
  premature EOF) are retried. The classification is a denylist, so only "the
  server answered" and "the local environment refused" stop a run. A failed
  request marks its pooled connection closing, so the dead socket is not
  reused by the retry.
- **Upstream:** Go's standard client manages its own pool. The 0.15.2 client
  does not, and without this a stale keep-alive socket aborted a whole
  `bin update` run.
- **Code:** `src/http_util.zig`, `src/timeout.zig`, `src/download.zig`.
- **Test:** "connection-level failures are retried, decisions are not".
- **Do not:** turn the classification back into an allowlist; names the stdlib
  adds for the same situation would abort a run again.

#### Update checks, downloads and installs run in parallel

- **Ours:** `bin update` checks up to 10 binaries at once and then fetches,
  installs and records up to 10 at once, with one HTTP client per worker because
  concurrent TLS handshakes on a shared 0.15.2 client race. Large assets are
  additionally split into range chunks (4 by default), each with its own client
  and watchdog. Wall time is bounded by the slowest batch, not the sum of all
  repositories and transfers. Config writes and final "Done updating" lines are
  serialized on the caller thread in config order; without
  `--continue-on-error`, a failure stops workers from claiming new jobs.
- **Upstream:** `cmd/update.go` still carries the TODO for parallel checks,
  downloads sequentially and buffers each release in memory.
- **Code:** `src/update.zig` (`default_update_parallelism`, `runParallel`,
  `checkWorker`, `updateWorker`), `src/download.zig` (`downloadParallel`,
  `downloadToMemory`), `src/assets.zig` / `src/providers.zig`
  (`quiet_download`).
- **Tests:** "update: the worker pool claims every job and runs them
  concurrently", "downloadToMemory fetches range chunks in parallel",
  "chunk reads keep the attempt watchdog alive while moving".
- **Do not:** collapse either pool into a sequential loop, share one
  `std.http.Client` across workers or chunks, or move config writes into
  workers (the map and JSON file are not thread-safe).

#### Asset selection rejects another OS

- **Ours:** OS markers are matched as whole tokens, so `darwin` does not match
  the Windows keyword `win`. A release that only ships another OS (for example
  `tw93/Mole` after it dropped Windows) reports `Could not find any compatible
  files` instead of offering a macOS binary. Single-asset releases and
  preferred-asset re-selection follow the same rule; `-a`/`--all` still lists
  everything.
- **Upstream:** substring scoring accepts `darwin` on Windows through `win`,
  then downloads and installs a binary that cannot run.
- **Code:** `src/assets.zig` (`targetsOtherOs` and its guards in
  `filterAssets`/`scoreAsset`), `src/utils.zig` (`getOsKeywords`).
- **Tests:** "assets: OS markers in asset names are matched as tokens",
  "assets: a release that stopped shipping this OS has no candidates".

#### `user/repo@tag` installs keep updating

- **Ours:** github, gitlab and codeberg split a trailing `@tag` off the repo
  name with `lastIndexOfScalar` (so repo names containing `@` still work) and
  fetch that tag. The repo identity stays clean, so the managed entry can be
  updated later.
- **Upstream:** the `@tag` stays in the repo name, so the API path is wrong and
  the next update fails.
- **Code:** the "update-bug fix" blocks in `src/github.zig`, `src/gitlab.zig`
  and `src/codeberg.zig`.
- **Do not:** move the split into shared URL parsing that runs after the repo
  name is persisted, and do not drop the tag from the initial fetch.

#### Updating a running Windows binary works

- **Ours:** write `.new`, then move the target aside and rename into place.
  Windows refuses to rename the mapped image of a running process with
  `AccessDenied`, so when that rename fails the staged binary is copied to
  `.{name}.updater.exe` and launched as a detached helper with the hidden
  `--_finish-update` command. The helper retries the move until the owner
  exits, then renames `.new` into place, installs the staged config sidecar and
  cleans up the old/helper siblings. The parent stages the config instead of
  writing it early, so a helper failure cannot leave a false version record.
  A helper cannot run from `.new` itself: that file would be locked too.
- **Upstream:** renames onto the running image and fails with `Access is
  denied`; elevation does not help because it is a sharing violation.
- **Code:** `src/install.zig` (`saveToDisk`, `scheduleFinish`, `finishUpdate`,
  `pickOldPath`), `src/main.zig` (hidden command dispatch).
- **Tests:** "saveToDisk: replaces a target whose .old sibling cannot be
  removed", "saveToDisk: reclaims the plain .old sibling when it can be
  deleted"; end-to-end self-update verified with a local release server.
- **Do not:** assume a running image can be renamed, or let the helper be the
  file it is trying to replace.

#### Unmanaged names get a clear error

- **Ours:** `update` and `ensure` report `binary <name> is not managed by bin`
  when a name resolves to nothing, instead of surfacing a bare lookup error.
- **Upstream:** `getBinPath` returns the raw `LookPath` error.
- **Code:** `src/update.zig` (`resolveManagedPath`), `src/ensure.zig`.
- **Do not:** replace this with `@errorName` passthrough or a bare
  `FileNotFound`.

#### Extra commands and a cross-build target

- **Ours:** `bin clean` clears the `cache` directory next to `default_path`
  and reports items and bytes reclaimed (`src/clean.zig`). `bin info` prints
  GitHub, GitLab and Codeberg rate limits using the same tokens as the
  providers (`src/info.zig`). The Justfile `build-android` target
  cross-compiles `aarch64-linux-android` with `ReleaseSafe`.
- **Upstream:** none of these commands or targets exist.
- **Do not:** remove them as unknown commands, drop them from the command list
  and completion in `src/main.zig`, or delete the Justfile target.

#### Range-chunk downloads are on the active path

- `src/download.zig` uses `downloadParallel` for releases at least
  `min_parallel_size` (5 MB by default) when a range probe returns 206, with
  per-chunk progress and watchdogs. `downloadToMemory` streams to a uniquely
  named temporary file and reads it back, so the asset pipeline keeps its
  in-memory decompression while the transfer itself runs in parallel. A server
  that answers the probe with 200 falls back to one streamed request. Keep the
  probe, the per-chunk clients and the watchdogs when touching this path. Do
  not print signed redirect URLs at info level: they are huge and unusable.

#### These look like divergences but are upstream parity

Do not preserve these as local behaviour; port them forward with upstream and
keep their tests: `ensure` hash verification, `.jar` assets kept intact
(upstream #197), bare `.gz`/`.xz`/`.bz2` naming (upstream #308),
auto-select-previous on update (#312), `?filter=` persistence (#302), the pin
marker column in `list` (#294), and goinstall's module/ref/build-info handling.
A regression here is a porting bug, not a lost feature.

#### Sync checklist for this section

1. Read this section before translating, and keep it open while reviewing the
   upstream diff.
2. For every change in `src/assets.zig`, `src/http_util.zig`,
   `src/timeout.zig`, `src/download.zig`, `src/install.zig`, `src/update.zig`,
   `src/clean.zig`, `src/info.zig` or a provider init, identify which item
   above it touches.
3. Run `zig build test --summary all`; every test named above must still pass.
4. Update `README.md` *Notes vs. the reference* in the same commit.
5. When reachable, spot-check the Windows paths: update a running `bin.exe`,
   and update a repository whose new release has no Windows asset.

## Release workflow

Releases are titled `bin-zig X.Y.Z` and tagged `vX.Y.Z` (annotated), with four
assets named exactly:

```text
bin_<version>_windows_amd64.exe
bin_<version>_windows_x86.exe
bin_<version>_linux_amd64
bin_<version>_linux_x86
```

The version in the asset name has **no** `v` prefix. Existing installs depend
on this exact shape: `bin update` re-selects the new asset by sanitizing the
previous asset name against the previous version, so a rename breaks
self-management.

### 1. Bump the version

Both places must match:

- `src/version.zig`: `pub const string = "X.Y.Z";`
- `build.zig.zon`: `.version = "X.Y.Z",`

Use plain `X.Y.Z`. The tag adds the `v`. The new version must be semver-greater
than the installed one or `bin update` will report no update. Patch bumps are
normal for sync/fix releases.

### 2. Test and build (on Windows)

```sh
git status --short          # must be clean except intended changes
zig version                 # 0.15.2
zig build test --summary all
zig build -Doptimize=ReleaseSafe
./zig-out/bin/bin.exe -v
```

Use the **native** `ReleaseSafe` build for the release. It is what previous
assets were built with (v1.0.4's SHA-256 matches it exactly). An explicit
`-Dtarget=x86_64-windows` build targets baseline CPU features and produces
different bytes; use it only as a portability check, not as the release
artefact.

### 3. Stage the asset and hash it

```sh
cp zig-out/bin/bin.exe zig-out/bin_X.Y.Z_windows_amd64.exe
cp zig-out/bin/bin.exe zig-out/bin_X.Y.Z_windows_x86.exe   # after the x86 build
cp zig-out/bin/bin zig-out/bin_X.Y.Z_linux_amd64
cp zig-out/bin/bin zig-out/bin_X.Y.Z_linux_x86
sha256sum zig-out/bin_X.Y.Z_windows_amd64.exe
```

Under PowerShell use `Copy-Item` and
`Get-FileHash zig-out/bin_X.Y.Z_windows_amd64.exe -Algorithm SHA256`.

Do not upload `bin.pdb`, `bin.exe` under its plain name, or any archive.

### 4. Commit, tag, push

```sh
git add -A
git commit    # Conventional Commit, explains the changes/sync and the release
git tag -a vX.Y.Z -m "bin-zig X.Y.Z"
git push origin main
git push origin vX.Y.Z
```

Do not force-push, do not move an existing tag, and do not commit `zig-out/`.
"Push everything" means all source/doc commits plus the tag; the executable is
a release asset, not a tracked file.

### 5. Create the GitHub release

Write the notes to an ignored file (for example
`zig-out/release-notes-X.Y.Z.md`) and use:

```sh
gh release create vX.Y.Z \
  zig-out/bin_X.Y.Z_windows_amd64.exe zig-out/bin_X.Y.Z_windows_x86.exe \
  zig-out/bin_X.Y.Z_linux_amd64 zig-out/bin_X.Y.Z_linux_x86 \
  --title "bin-zig X.Y.Z" \
  --notes-file zig-out/release-notes-X.Y.Z.md
```

Notes template (match the existing releases):

```markdown
Windows x86_64 build of bin-zig X.Y.Z.

Synced with upstream marcosnils/bin vA.B.C:

- <user-visible change>
- <user-visible change>

SHA-256 (`bin_X.Y.Z_windows_amd64.exe`): `<hash>`
SHA-256 (`bin_X.Y.Z_windows_x86.exe`): `<hash>`
SHA-256 (`bin_X.Y.Z_linux_amd64`): `<hash>`
SHA-256 (`bin_X.Y.Z_linux_x86`): `<hash>`

This release contains one binary per supported target.
```

If there was no upstream sync, replace the sync sentence with a short summary
of the fixes in this release. Describe user-visible impact, not file names.

### 6. Verify the release

```sh
gh release view vX.Y.Z --json name,tagName,assets,url
gh release list --limit 3
```

The asset name, size, and digest must match what you uploaded, and the release
must be marked `Latest` (unless intentionally publishing a pre-release).

## Self-managed updates

The intended update path is the binary updating itself from this repo's
releases.

First install (if `bin.exe` is not yet managed):

```sh
bin.exe install https://github.com/zQueal/bin-zig bin.exe
```

With `default_path` set to `C:\Utilities\exe\`, this records an entry like:

```json
"C:\\Utilities\\exe\\bin.exe": {
  "path": "C:\\Utilities\\exe\\bin.exe",
  "remote_name": "bin_X.Y.Z_windows_amd64.exe",
  "version": "vX.Y.Z",
  "url": "https://github.com/zQueal/bin-zig",
  "provider": "github",
  "package_path": "",
  "selected_asset": "bin_X.Y.Z_windows_amd64.exe",
  "pinned": false
}
```

Then update:

```sh
bin.exe update bin.exe
bin.exe -v
```

Notes:

- The config `url` must stay the repo root (`https://github.com/zQueal/bin-zig`),
  not a versioned release-asset URL, so updates follow `latest`.
- `selected_asset` embeds the version. The update logic strips the previous
  version and matches the equivalent asset in the new release, which is why the
  asset naming scheme must not change.
- Run the update from a normal shell. Elevation never helped with the Windows
  sharing violation. The install path stages `.bin.exe.new`; when renaming the
  running image aside fails, a detached `.bin.exe.updater.exe` copies the
  staged binary, waits for `bin` to exit and finishes the swap. `bin -v` may
  still show the old version for a moment after the command returns. The next
  update reclaims the helper/`.old` siblings; stale files can be deleted
  manually once `bin` is not running.
- To test a release, publish a higher version first, then run
  `bin.exe update bin.exe` and confirm `bin.exe -v` and `bin list` show it.

## Commit and documentation style

- Conventional Commit subjects (`feat:`, `fix:`, `chore:`, `test:`) under 72
  characters, imperative mood. Body explains why and user-visible impact;
  mention upstream PR/issue numbers when syncing.
- Update `README.md` in the same commit when behaviour, flags, providers, build
  steps, or the synced upstream version change.
- Update the **Last synced upstream tag** line in this file whenever a sync
  lands.
