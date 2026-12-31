# bin-zig - Effortless Binary Manager (Zig port)

A lightweight, cross-platform binary manager written in Zig — a port of
[marcosnils/bin](https://github.com/marcosnils/bin). It mirrors the reference's functionality:
the same commands, flags, JSON config format and providers, built with zero
runtime dependencies and Zig 0.15.2.

## Requirements

- [Zig](https://ziglang.org/download/) **0.15.2 or later** (the code targets
  the 0.15.2 std library; newer 0.15.x patches work, 0.16+ is not supported).

## Build

```bash
# Windows x86_64
zig build -Doptimize=ReleaseSafe        # binary at zig-out/bin/bin.exe

# Windows x86
zig build -Dtarget=x86-windows-gnu -Doptimize=ReleaseSafe

# Linux x86_64 / x86 (static musl)
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe
zig build -Dtarget=x86-linux-musl -Doptimize=ReleaseSafe

# Android arm64 (no NDK needed; Zig bundles the sysroot)
zig build -Dtarget=aarch64-linux-android -Doptimize=ReleaseSafe
```

`zig build test` runs the 117-test suite (config, providers, goinstall,
assets, download, http_util, github, install, update).

On Windows you can also use `just install-zig` to fetch Zig 0.15.2 and
`just build`.

## Usage

```
bin [command]

Commands:
  ensure    Ensures that all binaries listed in the configuration are present
  install   Installs the specified binary from a url
  list      List binaries managed by bin
  pin       Pins current version of the binaries
  prune     Prunes binaries that no longer exist in the system
  remove    Removes binaries managed by bin
  unpin     Unpins current version of the binaries
  update    Updates one or multiple binaries managed by bin
  clean     Clears the download cache (zig extension)
  info      Shows API rate limit information (zig extension)

Flags:
      --debug        Enable debug mode
  -h, --help         help for bin
      --retries int  Extra attempts for a transfer that fails mid-flight (default 2)
      --timeout int  Seconds without data before aborting a transfer (default 30, 0 disables)
  -v, --version      version for bin
```

Running `bin` with no arguments lists the managed binaries. Aliases match the
reference: `install`/`i`, `update`/`u`, `ensure`/`e`, `list`/`ls`,
`remove`/`rm`.

### install

```
bin install <url> [name | path] [-f] [-a] [-p provider] [-n pattern]
```

- `-f, --force` overwrite the file if it already exists
- `-a, --all` show all possible download options (skip scoring & filtering)
- `-p, --provider` force a specific provider (github, gitlab, codeberg,
  hashicorp, helm, goinstall, docker)
- `-n, --name` glob pattern selecting a specific asset (use `asset/file` to
  select inside archives)

A bare compressed binary — an asset that is only a `.gz`, `.xz` or `.bz2`
executable rather than an archive — is installed under the asset name with the
compression extension dropped, so `bin install …/restic.xz` lands as `restic`.
Files extracted from an archive keep the name they have inside it.

The second argument is a file name (joined with the default download path) or
a path. Supported URL forms:

```bash
bin install https://github.com/cli/cli
bin install github.com/junegunn/fzf
bin install gitlab.com/gitlab-org/cli
bin install codeberg.org/mergiraf/mergiraf
bin install releases.hashicorp.com/terraform
bin install get.helm.sh/helm-v3.16.3-linux-amd64.tar.gz
bin install goinstall://github.com/charmbracelet/glow
bin install goinstall://github.com/googleapis/api-linter/v2/cmd/api-linter
bin install docker://hashicorp/terraform
```

Specific versions can be pinned with an `@tag` suffix
(`bin install github.com/junegunn/fzf@v0.70.0`) — unlike the reference, the
`@tag` is parsed out of the repo name so updates keep working (the
"breaking updates" fix).

### update

```
bin update [binary_path...] [--dry-run] [-y] [-a] [-p] [-c] [-x binary...]
```

Checks for newer versions (semver-aware), asks for confirmation, then
re-installs. `--dry-run` exits with code 3 when updates are found, `-y` skips
the prompt, `-c` continues on error, `-a` shows every download option instead
of scoring, and `-p` skips path checking inside packages.

`-x, --exclude <binary>` (repeatable) leaves a binary alone. The value is a
name in `PATH` or a managed path, exactly like a positional argument; a value
that `bin` does not manage is an error rather than a silent no-op.

Unless `-a` is given, the artefact chosen on the previous install or upgrade is
re-selected automatically when exactly one candidate matches, so a normal
`bin update` does not ask which asset to take — `ensure` has always worked this
way.

Updating a binary that is currently running works: the file being replaced is
moved aside to `.{name}.old` next to it, and a later update reclaims it,
instead of failing with `Access is denied`.

### Other commands

- `bin ensure [-f]` re-installs binaries whose file is missing or whose SHA-256
  no longer matches the stored hash (keeps the pinned state). `-f, --force`
  skips those checks and re-installs every selected binary (upstream #326).
- `bin pin <name|path...>` / `bin unpin` — pinned binaries are skipped by
  `update` (unless explicitly listed).
- `bin prune [-f]` removes config entries for binaries missing from disk
  (asks for confirmation unless `-f`).
- `bin remove <name|path...>` removes the binary and its config entry.
- `bin clean` clears the download cache (the `cache` directory next to the
  configured download path) — a zig extension.
- `bin info` prints the GitHub, GitLab and Codeberg API rate limits, using the
  usual auth tokens — a zig extension.

## Configuration

The configuration is JSON, byte-compatible with the reference implementation:

```json
{
    "default_path": "/home/user/.local/bin",
    "bins": {
        "/home/user/.local/bin/gh": {
            "path": "/home/user/.local/bin/gh",
            "remote_name": "gh",
            "version": "v2.40.0",
            "hash": "ae2a4e100870f9798359c035f6338add9e5dcc727545e7daa110acfa4a03e979",
            "url": "github.com/cli/cli",
            "provider": "github",
            "package_path": "bin/gh",
            "selected_asset": "gh_2.40.0_linux_amd64.tar.gz",
            "pinned": false
        }
    }
}
```

Resolution order (same as the reference):

1. `BIN_CONFIG` environment variable (the file must exist)
2. `$HOME/.bin/config.json` (legacy location)
3. `$XDG_CONFIG_HOME/bin/config.json` when `XDG_CONFIG_HOME` is set
4. `$HOME/.config/bin/config.json` when `$HOME/.config` exists
5. default `$HOME/.bin/config.json`

On first run the default download path is auto-detected from the first
writable directory in `PATH` (interactively picked, or prompted for manually).
Paths in the config may contain `$VAR`/`${VAR}` expansions.

Auth tokens are read from the environment (same names as the reference):
`GITHUB_TOKEN` (or `GITHUB_AUTH_TOKEN`), `GITLAB_TOKEN` (plus
`GITLAB_TOKEN_<hostname>` for self-hosted), `CODEBERG_TOKEN`, and the GHES
triple `GHES_BASE_URL`/`GHES_UPLOAD_URL`/`GHES_AUTH_TOKEN`.

If neither `GITHUB_AUTH_TOKEN` nor `GITHUB_TOKEN` is set and the GitHub CLI is
installed and logged in, its token is used
(`gh auth token --hostname github.com`). GHES always keeps using
`GHES_AUTH_TOKEN`. HTTP(S) requests honour `HTTP_PROXY`/`HTTPS_PROXY`/
`ALL_PROXY` and `NO_PROXY`.

## Providers

- **github** — release assets; `?filter=` glob over release tags supported
- **gitlab** — project packages, release asset links and release-description
  links; self-hosted instances via the URL hostname
- **codeberg** — Gitea/Forgejo releases; self-hosted instances supported
- **hashicorp** — `releases.hashicorp.com` (semver-aware latest)
- **helm** — `get.helm.sh` (static platform matrix)
- **goinstall** — runs `go install <path>@<ref>` into a private `GOBIN` and
  reads the resolved version from the binary's build info. The path may point
  inside a module (`…/cmd/<name>`), `go` resolves the containing module; the
  ref defaults to `latest` and may be a tag, branch or commit, so `@main`
  tracks the branch and `@v0.1.8` stays put. Your own `GOPATH/bin`/`GOBIN` is
  untouched, and `GOPROXY`/`GOPRIVATE`/`GOFLAGS` are honoured.
- **docker** — `docker://` images; installs a wrapper script that runs the
  image with the current directory mounted (the pull shells out to the
  `docker` CLI rather than the daemon SDK)

## Notes vs. the reference

- The update bug fixed here (never upstreamed): `user/repo@tag` URLs no longer
  break `bin update` — the tag is split from the repo with the *last* `@`, and
  short/domain/full URL forms all round-trip correctly.
- Checks, downloads and installs run in parallel (up to 10 binaries at once),
  so `bin update` on a large config waits for the slowest batch instead of
  every repository and transfer in turn. Each worker has its own HTTP client
  (concurrent TLS handshakes on one Zig 0.15.2 client race), config writes are
  serialized in config order, and without `-c/--continue-on-error` a failure
  stops workers from claiming new jobs. The reference still checks and
  downloads sequentially.
- Assets of at least 5 MB are downloaded in four range chunks when the server
  supports ranges, with one client and inactivity watchdog per chunk; servers
  that ignore ranges fall back to one streamed request. Multi-binary updates
  suppress the per-chunk terminal redraw so progress lines do not interleave.
  Signed redirect URLs and chunk details appear only with `--debug`.
  The reference buffers every release in a single in-memory request.
- Updating a binary that is still running: Windows will not rename a mapped
  image, so moving the running `bin.exe` aside fails with `Access is denied`
  (a sharing violation, which is why elevation never helped). When that
  rename fails, the staged binary is copied to `.{name}.updater.exe` and
  launched as a detached helper; once `bin` exits, the helper moves the new
  file into place and reclaims the old files. The update command reports
  success as soon as the helper is scheduled, so a `bin -v` run immediately
  afterward can still show the old version for a moment. The reference aborts
  in this situation.
- Release assets that explicitly name another OS are not candidates. The
  reference scores `darwin` as compatible on Windows because it contains the
  `win` keyword, so a repository that stopped publishing Windows builds (for
  example `tw93/Mole`) offered a macOS artefact, which then could not run.
  Such an update now reports `Could not find any compatible files`; `-a`/`--all`
  still lists every asset.
- `bin update` and `bin ensure` report `binary <name> is not managed by bin`
  for a name that resolves to nothing, instead of a bare lookup error.
- `clean` and `info` are zig extensions (not present in the reference).
- `bzip2`-compressed releases require a `bzip2` binary on PATH (the Zig std
  library dropped bzip2 in 0.15).
- Transfers have a deadline. The reference blocks on the socket forever when a
  peer stops sending data mid-transfer (no output, no error); here a transfer
  that receives nothing for `--timeout <seconds>` (default 30, `0` disables,
  or `BIN_TIMEOUT`) is retried up to `--retries <n>` extra times (default 2,
  `BIN_RETRIES`) with a small backoff. Each attempt runs on its own thread and a
  stalled one is *given up on* rather than waited for, then retried on a fresh
  connection — which is what makes the retry work on Windows too, where a blocked
  Winsock receive cannot be woken from another thread. Because of that, an
  abandoned attempt can still be inside the HTTP client, so clients (and the
  stalled attempt's thread, parked in the kernel) live until `bin` exits.

## Versioning

Releases are tagged `vX.Y.Z`, starting at **v1.0.0** — the port matches the
reference's feature set (marcosnils/bin v0.30.4, including the v0.29.4 install
and update fixes #312 and #313, the v0.30.0 gh CLI token change #321,
the Forgejo provider #325, env-var config paths #331, `~/.local/bin` creation
#332, gzip header names #333, GitLab non-semver releases #334, archive paths
#335 and #336, and host-scoped download tokens #337) and
the fixes listed above, so it is no longer a moving `dev` build.
`bin -v/--version` prints the version from `src/version.zig`; bump that and
`.version` in `build.zig.zon` together.

Release `v1.1.7` fixes the OS guard for glued compound names such as
`Sniffnet_LinuxAppImage_amd64.AppImage` and OS-specific formats (`.AppImage`,
`.dmg`), so a Windows-only release of `.msi` installers no longer installs a
Linux binary. It also fixes a Zig 0.15.2 HTTP body-reader crash on identity
`Content-Length` responses and aligns stack buffers on the HTTP and zip paths.

Release `v1.1.8` replaces `std.heap.smp_allocator` on the concurrent
fetch/extract/install path with a single thread-safe, process-lifetime arena.
Zig 0.15.2's `SmpAllocator` could corrupt its per-thread free list under
multi-threaded update churn, surfacing as an `incorrect alignment` panic inside
`collectZipEntries` (observed from elvish but not PowerShell). An arena never
frees slots, so no free list can be corrupted.

## License

MIT
