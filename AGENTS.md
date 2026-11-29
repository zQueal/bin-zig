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
  listed under [Preserve these divergences](#preserve-these-divergences).
- **Windows x86_64 is the only shipped target.** Other targets may build, but
  releases contain one file: a Windows `.exe`. Do not add release assets for
  Linux/macOS/Android unless the user explicitly asks.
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
zig build test --summary all                  # full test suite (98 tests at 1.0.4)
zig build -Doptimize=ReleaseSafe              # native Windows release build
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseSafe  # portable baseline check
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

3. Port in this order; each step ends with a working build:
   1. `pkg/options` / `pkg/config` — flags, env vars, config fields.
   2. `pkg/assets` — asset scoring, selection, sanitization, extraction.
   3. `pkg/providers/*` — one provider at a time.
   4. `pkg/httpclient` — timeouts, proxies, retries (see `http_util.zig` and
      `download.zig`).
   5. `cmd/*` — command wiring, output text, exit codes.
   6. `pkg/prompt`, `pkg/strings` — interactive and formatting helpers.

4. Translation rules:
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
- `std.http.Client` does not apply proxy environment variables automatically;
  `http_util.zig` does.
- TLS handshakes on one shared client race in 0.15.2; parallel update checks
  use one client per worker.
- `std.zip` flate rebasing can panic when extracting zip/gz archives; see the
  workaround around `src/assets.zig` and keep it when touching extraction.
- bzip2 was removed from the 0.15 std library; decompression shells out to
  `bzip2` on PATH.
- A blocked Winsock receive cannot be cancelled from another thread, which is
  why stalled transfers are abandoned and retried rather than cancelled. Keep
  ownership/lifetime comments intact when editing `timeout.zig`.
- On Windows, renaming over a running image fails; use the existing atomic
  install path in `src/install.zig`.

### Preserve these divergences

These are intentional and documented in `README.md`; do not "fix" them back to
upstream behaviour:

- `user/repo@tag` URLs survive `bin update` (tag split with the last `@`).
- Updating a running binary steps over an unremovable `.old` sibling instead of
  failing with `Access is denied`.
- `clean` and `info` commands (Zig extensions).
- Transfer deadline plus bounded retries (`--timeout`, `--retries`,
  `BIN_TIMEOUT`, `BIN_RETRIES`).
- `goinstall` resolves module paths with `go` and reads the version from the
  installed binary's build info.
- Bare `.gz`/`.xz`/`.bz2` assets are installed under the decompressed asset
  name.
- Android arm64 cross-build support in the Justfile.

## Release workflow

Releases are Windows-only, titled `bin-zig X.Y.Z`, tagged `vX.Y.Z` (annotated),
with one asset named exactly:

```text
bin_<version>_windows_amd64.exe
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
sha256sum zig-out/bin_X.Y.Z_windows_amd64.exe
```

Under PowerShell use `Copy-Item` and
`Get-FileHash zig-out/bin_X.Y.Z_windows_amd64.exe -Algorithm SHA256`.

Upload only the `.exe`. Do not upload `bin.pdb`, `bin.exe` under its plain
name, or any archive.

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
gh release create vX.Y.Z zig-out/bin_X.Y.Z_windows_amd64.exe \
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

This release contains a Windows binary only.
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
  sharing violation; the install path handles the running image by moving it
  aside to `.bin.exe.old`. A `.old` that cannot be removed is stepped over as
  `.bin.exe.old.<n>` and reclaimed later. If an update complains about
  leftovers, look for `bin.exe.old*` siblings in the configured `default_path`.
- To test a release, publish a higher version first, then run
  `bin.exe update bin.exe` and confirm `bin.exe -v` and `bin list` show it.

## Commit and documentation style

- Conventional Commit subjects (`feat:`, `fix:`, `chore:`, `test:`) under 72
  characters, imperative mood. Body explains why and user-visible impact;
  mention upstream PR/issue numbers when syncing.
- Keep the attribution footer used by the current agent harness (the history
  contains `💘 Generated with Crush` / `Assisted-by: ...`).
- Update `README.md` in the same commit when behaviour, flags, providers, build
  steps, or the synced upstream version change.
- Update the **Last synced upstream tag** line in this file whenever a sync
  lands.
