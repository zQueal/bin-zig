const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const http_util = @import("http_util.zig");
const install_mod = @import("install.zig");
const prompt = @import("prompt.zig");
const providers = @import("providers.zig");
const semver = @import("semver.zig");

pub const UpdateOpts = struct {
    yes_to_update: bool = false,
    dry_run: bool = false,
    all: bool = false,
    skip_path_check: bool = false,
    continue_on_error: bool = false,
    /// Binaries to leave alone, as names or managed paths (repeatable, like the
    /// reference's --exclude/-x StringSlice flag).
    exclude: []const []const u8 = &.{},
};

const UpdateInfo = struct {
    version: []const u8,
    url: []const u8,
};

/// Mirrors cmd/update.go of the reference implementation.
pub fn update(allocator: std.mem.Allocator, conf: *config.Config, env: std.process.EnvMap, args: []const []const u8, opts: UpdateOpts) !void {
    // Resolve which binaries to process.
    var bins_to_process = std.StringHashMap(config.Binary).init(allocator);
    defer bins_to_process.deinit();
    var bin_paths = std.ArrayList([]const u8).empty;
    defer bin_paths.deinit(allocator);

    if (args.len > 0) {
        for (args) |a| {
            const bin = resolveManagedPath(allocator, conf, env, a) catch |err| {
                if (err == error.NotManaged) std.log.err("binary {s} is not managed by bin", .{a});
                return err;
            };
            const b = conf.bins.get(bin) orelse {
                std.log.err("binary {s} is not managed by bin", .{bin});
                return error.NotManaged;
            };
            // A name and its explicit path can resolve to the same entry.
            // Two jobs for one target would race inside saveToDisk.
            if (bins_to_process.contains(bin)) continue;
            try bins_to_process.put(bin, b);
            try bin_paths.append(allocator, bin);
        }
    } else {
        var it = conf.bins.iterator();
        while (it.next()) |entry| {
            try bins_to_process.put(entry.key_ptr.*, entry.value_ptr.*);
            try bin_paths.append(allocator, entry.key_ptr.*);
        }
    }

    // Excluded binaries (--exclude/-x): each value resolves to a config key
    // exactly like a positional argument does, and the entry is then skipped
    // with the reference's log line.
    var excluded = std.StringHashMap(void).init(allocator);
    defer excluded.deinit();
    for (opts.exclude) |e| {
        const key = resolveManagedPath(allocator, conf, env, e) catch |err| {
            if (err == error.NotManaged) std.log.err("binary {s} is not managed by bin", .{e});
            return err;
        };
        try excluded.put(key, {});
    }

    var update_failures = std.ArrayList([]const u8).empty;
    defer update_failures.deinit(allocator);

    // Build the list of binaries that need a network version check (skipping
    // excluded and pinned ones with the same log lines as the reference).
    var jobs = std.ArrayList(CheckJob).empty;
    defer jobs.deinit(http_util.processAllocator());
    for (bin_paths.items, 0..) |p, idx| {
        const b = bins_to_process.get(p).?;
        if (excluded.contains(p)) {
            std.log.info("{s} is excluded from updates", .{p});
            continue;
        }
        if (b.pinned) {
            std.log.info("{s} is a pinned binary", .{p});
            continue;
        }
        try jobs.append(http_util.processAllocator(), .{
            .index = idx,
            .path = p,
            .bin = b,
            .binary_path = config.expandEnv(allocator, b.path, env) catch b.path,
        });
    }

    // Check all binaries concurrently: the version checks are independent
    // network round-trips, so a small thread pool turns ~N seconds of
    // sequential latency into ~N/parallelism. The workers allocate from the
    // thread-safe http_util.processAllocator() (the main arena is not thread-safe).
    var check_ctx = CheckCtx{
        .allocator = http_util.processAllocator(),
        .conf = conf,
        .jobs = jobs.items,
    };
    runParallel(CheckCtx, &check_ctx, checkWorker, @min(jobs.items.len, default_update_parallelism));
    if (check_ctx.alloc_failed) return error.OutOfMemory;

    var results = check_ctx.results;
    defer results.deinit(http_util.processAllocator());
    // Workers finish in arbitrary order; restore config order before any
    // output or config write so a parallel run reads like a sequential one.
    std.mem.sort(CheckResult, results.items, {}, lessCheckResult);

    var update_jobs = std.ArrayList(UpdateJob).empty;
    defer update_jobs.deinit(allocator);

    for (results.items) |r| {
        const p = r.path;
        if (r.err) |err| {
            if (opts.continue_on_error) {
                try update_failures.append(allocator, try std.fmt.allocPrint(allocator, "Error while getting latest version of {s}: {s}", .{ p, @errorName(err) }));
                continue;
            }
            return err;
        }
        if (r.info) |info| {
            try update_jobs.append(allocator, .{
                .index = r.index,
                .path = p,
                .bin = r.bin,
                .info = info,
                .binary_path = config.expandEnv(allocator, r.bin.path, env) catch r.bin.path,
            });
        }
    }

    if (update_jobs.items.len == 0 and update_failures.items.len == 0) {
        std.log.info("All binaries are up to date", .{});
        return;
    }

    if (opts.dry_run) {
        std.log.err("Updates found, exit (dry-run mode).", .{});
        return error.DryRunExit;
    }

    if (update_jobs.items.len > 0 and !opts.yes_to_update) {
        for (update_failures.items) |f| std.log.warn("{s}", .{f});
        update_failures.clearRetainingCapacity();
        try prompt.confirm("Do you want to continue?");
    }

    // Fetch and install concurrently: the version checks were only half of the
    // story, and a batch used to wait for each asset download in turn. Workers
    // never touch the config (its map and its JSON file are not thread-safe);
    // their results are applied here in config order after every join.
    var update_ctx = UpdateCtx{
        .allocator = http_util.processAllocator(),
        .env = env,
        .opts = opts,
        .jobs = update_jobs.items,
        .quiet_download = update_jobs.items.len > 1,
    };
    runParallel(UpdateCtx, &update_ctx, updateWorker, @min(update_jobs.items.len, default_update_parallelism));
    if (update_ctx.alloc_failed) return error.OutOfMemory;

    var updated = update_ctx.results;
    defer updated.deinit(http_util.processAllocator());
    std.mem.sort(UpdateResult, updated.items, {}, lessUpdateResult);

    var first_err: ?anyerror = null;
    var deferred_bins = std.ArrayList(config.Binary).empty;
    defer deferred_bins.deinit(allocator);
    for (updated.items) |r| {
        if (r.err) |err| {
            if (opts.continue_on_error) {
                try update_failures.append(allocator, r.message);
            } else if (first_err == null) {
                first_err = err;
            }
            continue;
        }
        const file = r.file orelse return error.MissingResult;
        const expanded = try config.expandEnv(allocator, r.bin.path, env);
        defer allocator.free(expanded);

        // Note: Pinned is intentionally NOT preserved here (matches the
        // reference implementation).
        const updated_bin = config.Binary{
            .path = r.bin.path,
            .remote_name = file.name,
            .version = file.version,
            .hash = r.hash,
            .url = r.info.url,
            .provider = r.provider_id,
            .package_path = file.package_path,
            .selected_asset = file.selected_asset,
        };

        if (r.deferred) {
            // The detached helper has not swapped the running image yet. Keep
            // the live config untouched (a later upsert would serialize it);
            // apply every deferred entry to one sidecar below.
            try deferred_bins.append(allocator, updated_bin);
            std.log.info("Update for {s} staged; it finishes when bin exits", .{expanded});
        } else {
            try config.upsertBinary(conf, updated_bin);
            std.log.info("Done updating {s} to {s}", .{ expanded, cli.green(r.info.version) });
        }
    }

    if (deferred_bins.items.len > 0) {
        for (deferred_bins.items) |b| try conf.bins.put(b.path, b);
        const sidecar = try install_mod.updateSidecarPath(allocator, conf.config_path);
        try config.saveTo(conf, sidecar);
    }

    for (update_failures.items) |f| std.log.warn("{s}", .{f});
    if (first_err) |err| return err;
}

/// Resolves a positional argument or an --exclude value to the config key it
/// names. A value that is neither in PATH nor managed by bin comes back as
/// error.NotManaged, instead of the bare error.FileNotFound that lookPath
/// reports for it.
///
/// Deliberately log-free: the test runner counts every err-level log as a test
/// failure, so the user-facing message belongs to the call sites.
fn resolveManagedPath(allocator: std.mem.Allocator, conf: *config.Config, env: std.process.EnvMap, arg: []const u8) ![]const u8 {
    return config.getBinPath(allocator, conf, env, arg) catch |err| switch (err) {
        error.FileNotFound, error.BinPathNotFound => return error.NotManaged,
        else => return err,
    };
}

/// Fetch options for updating `b`. AutoSelectPrevious mirrors the reference
/// (marcosnils/bin#312): outside --all, the artefact picked on the previous
/// install/upgrade is re-selected without prompting, exactly as `ensure`
/// already does. Without it `update` always shows the candidate menu — the
/// "Showing N assets out of M. Select an option" prompt — even when the
/// stored selection is unambiguous.
pub fn fetchOptsFor(opts: UpdateOpts, b: config.Binary) providers.FetchOpts {
    return .{
        .all = opts.all,
        .package_name = b.remote_name,
        .package_path = b.package_path,
        .skip_path_check = opts.skip_path_check,
        .previous_asset = b.selected_asset,
        .previous_version = b.version,
        .auto_select_previous = !opts.all,
    };
}

/// Mirrors cmd/getLatestVersion: no update when versions are equal or when the
/// current version is a semver >= the latest.
fn getLatestVersion(allocator: std.mem.Allocator, client: *std.http.Client, b: *const config.Binary, p: *providers.Provider) !?UpdateInfo {
    std.log.debug("Checking updates for {s}", .{b.path});
    const latest = try p.getLatestVersion(allocator, client);

    if (std.mem.eql(u8, b.version, latest.version)) return null;

    const b_semver = semver.parse(b.version);
    const v_semver = semver.parse(latest.version);
    if (b_semver != null and v_semver != null) {
        const order = semver.compare(v_semver.?, b_semver.?);
        if (order != .gt) return null;
    }

    std.log.debug("Found new version {s} for {s} at {s}", .{ latest.version, b.path, latest.url });
    std.log.info("{s} {s} -> {s} ({s})", .{ b.path, cli.yellow(b.version), cli.green(latest.version), latest.url });
    return .{ .version = latest.version, .url = latest.url };
}

// ---------------------------------------------------------------------------
// Parallel update checking and installing
// ---------------------------------------------------------------------------

const default_update_parallelism = 10;

/// Runs `worker` on up to `limit` threads. Each worker claims jobs from the
/// context's atomic counter until they run out, so a failed spawn (or a pool
/// larger than the number of jobs) leaves no work undone: the calling thread
/// covers whatever no spawned worker reached.
fn runParallel(Ctx: type, ctx: *Ctx, comptime worker: fn (*Ctx) void, limit: usize) void {
    if (limit == 0) return;
    if (limit == 1) {
        worker(ctx);
        return;
    }
    const threads = http_util.processAllocator().alloc(std.Thread, limit) catch {
        worker(ctx);
        return;
    };
    defer http_util.processAllocator().free(threads);

    var spawned: usize = 0;
    while (spawned < limit) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, worker, .{ctx}) catch break;
    }
    for (threads[0..spawned]) |t| t.join();
    if (spawned < limit) worker(ctx);
}

const CheckJob = struct {
    /// Position in config order, used to restore deterministic result order.
    index: usize,
    path: []const u8,
    bin: config.Binary,
    /// The binary's path with the environment expanded, for providers that read
    /// metadata from the installed file (goinstall build info).
    binary_path: []const u8,
};

const CheckResult = struct {
    index: usize,
    path: []const u8,
    bin: config.Binary,
    info: ?UpdateInfo = null,
    err: ?anyerror = null,
};

const CheckCtx = struct {
    allocator: std.mem.Allocator,
    conf: *config.Config,
    jobs: []const CheckJob,
    next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    mutex: std.Thread.Mutex = .{},
    results: std.ArrayList(CheckResult) = .empty,
    alloc_failed: bool = false,
};

fn lessCheckResult(_: void, a: CheckResult, b: CheckResult) bool {
    return a.index < b.index;
}

fn checkWorker(ctx: *CheckCtx) void {
    // Each worker gets its own HTTP client: concurrent TLS handshakes on a
    // shared client race in the 0.15.2 stdlib. Per-worker clients still get
    // keep-alive reuse across the requests that worker performs.
    var client = http_util.initClientWithCerts(ctx.allocator);
    // Not deinit'ed: an abandoned attempt (see timeout.zig) can still be inside
    // this client. `ctx.allocator` is already the thread-safe smp allocator.

    while (true) {
        const i = ctx.next.fetchAdd(1, .monotonic);
        if (i >= ctx.jobs.len) break;
        const job = ctx.jobs[i];

        var result = CheckResult{ .index = job.index, .path = job.path, .bin = job.bin };
        var provider = providers.Provider.new(ctx.allocator, job.bin.url, job.bin.provider) catch |err| {
            result.err = err;
            ctx.mutex.lock();
            defer ctx.mutex.unlock();
            ctx.results.append(ctx.allocator, result) catch {
                ctx.alloc_failed = true;
            };
            continue;
        };
        std.log.debug("Using provider '{s}' for '{s}'", .{ provider.getID(), job.bin.url });
        provider.setBinaryPath(job.binary_path);

        result.info = getLatestVersion(ctx.allocator, &client, &job.bin, &provider) catch |err| blk: {
            result.err = err;
            break :blk null;
        };
        ctx.mutex.lock();
        defer ctx.mutex.unlock();
        ctx.results.append(ctx.allocator, result) catch {
            ctx.alloc_failed = true;
        };
    }
}

const UpdateJob = struct {
    index: usize,
    path: []const u8,
    bin: config.Binary,
    info: UpdateInfo,
    binary_path: []const u8,
};

const UpdateResult = struct {
    index: usize,
    path: []const u8,
    bin: config.Binary,
    info: UpdateInfo,
    err: ?anyerror = null,
    /// Preformatted line used by --continue-on-error, filled in by the worker
    /// while the error's stage (provider, fetch, save) is still known.
    message: []const u8 = "",
    file: ?providers.File = null,
    hash: []const u8 = "",
    provider_id: []const u8 = "",
    /// Windows set this when the running image forced a deferred swap.
    deferred: bool = false,
};

const UpdateCtx = struct {
    allocator: std.mem.Allocator,
    env: std.process.EnvMap,
    opts: UpdateOpts,
    jobs: []const UpdateJob,
    quiet_download: bool,
    next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Without --continue-on-error, no new job is claimed after a failure.
    /// Jobs already in flight still finish; their results are reported.
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.Thread.Mutex = .{},
    results: std.ArrayList(UpdateResult) = .empty,
    alloc_failed: bool = false,

    fn add(self: *UpdateCtx, result: UpdateResult) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.results.append(self.allocator, result) catch {
            self.alloc_failed = true;
        };
    }

    fn fail(self: *UpdateCtx, result: UpdateResult, err: anyerror, message: []const u8) void {
        var r = result;
        r.err = err;
        r.message = message;
        if (!self.opts.continue_on_error) self.stop.store(true, .release);
        self.add(r);
    }
};

fn lessUpdateResult(_: void, a: UpdateResult, b: UpdateResult) bool {
    return a.index < b.index;
}

fn updateWorker(ctx: *UpdateCtx) void {
    // Own client per worker, for the same TLS reason as checkWorker and for the
    // same lifetime reason: a stalled transfer may still be inside it.
    var client = http_util.initClientWithCerts(ctx.allocator);

    while (true) {
        if (ctx.stop.load(.acquire)) break;
        const i = ctx.next.fetchAdd(1, .monotonic);
        if (i >= ctx.jobs.len) break;
        const job = ctx.jobs[i];
        var result = UpdateResult{ .index = job.index, .path = job.path, .bin = job.bin, .info = job.info };

        var provider = providers.Provider.new(ctx.allocator, job.info.url, job.bin.provider) catch |err| {
            ctx.fail(result, err, std.fmt.allocPrint(ctx.allocator, "Error while creating provider for {s}: {s}", .{ job.info.url, @errorName(err) }) catch "");
            continue;
        };
        std.log.debug("Using provider '{s}' for '{s}'", .{ provider.getID(), job.info.url });
        provider.setBinaryPath(job.binary_path);

        var fetch_opts = fetchOptsFor(ctx.opts, job.bin);
        // Concurrent chunk progress would overwrite itself on the terminal.
        fetch_opts.quiet_download = ctx.quiet_download;
        const file = provider.fetch(ctx.allocator, &client, fetch_opts) catch |err| {
            ctx.fail(result, err, std.fmt.allocPrint(ctx.allocator, "Error while fetching {s}: {s}", .{ job.info.url, @errorName(err) }) catch "");
            continue;
        };

        const hash = install_mod.saveToDisk(ctx.allocator, ctx.env, file.name, file.version, file.data, job.bin.path, true, &result.deferred) catch |err| {
            ctx.fail(result, err, std.fmt.allocPrint(ctx.allocator, "Error while saving {s}: {s}", .{ job.path, @errorName(err) }) catch "");
            continue;
        };

        result.file = file;
        result.hash = hash;
        result.provider_id = provider.getID();
        ctx.add(result);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "update: fetchOptsFor re-selects the previous artefact unless --all" {
    const b = config.Binary{
        .path = "/home/u/.local/bin/tool",
        .remote_name = "tool",
        .version = "v1.0.0",
        .hash = "abc123",
        .url = "https://github.com/x/tool",
        .provider = "github",
        .package_path = "bin/tool",
        .selected_asset = "tool_1.0.0_linux_amd64.tar.gz",
    };

    // Default: the artefact chosen on the previous install is re-selected
    // without prompting (marcosnils/bin#312 — `ensure` always did this,
    // `update` did not, so it always showed the candidate menu).
    const o = fetchOptsFor(.{}, b);
    try std.testing.expect(o.auto_select_previous);
    try std.testing.expect(!o.all);
    try std.testing.expectEqualStrings(b.selected_asset, o.previous_asset);
    try std.testing.expectEqualStrings(b.version, o.previous_version);
    try std.testing.expectEqualStrings(b.remote_name, o.package_name);
    try std.testing.expectEqualStrings(b.package_path, o.package_path);

    // --all asks for every candidate, so nothing is auto-selected.
    const all = fetchOptsFor(.{ .all = true }, b);
    try std.testing.expect(all.all);
    try std.testing.expect(!all.auto_select_previous);
}

test "update: --exclude resolves names to config keys and rejects unmanaged ones" {
    const allocator = std.testing.allocator;
    var conf = config.Config.init(allocator);
    defer conf.deinit();
    try conf.bins.put("/home/u/.local/bin/tool", .{
        .path = "/home/u/.local/bin/tool",
        .remote_name = "tool",
        .version = "v1.0.0",
        .url = "https://github.com/x/tool",
        .provider = "github",
    });

    // An empty environment keeps the PATH lookup from finding anything, so the
    // name resolves through the managed-binary fallback.
    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    const resolved = try resolveManagedPath(allocator, &conf, env, "tool");
    defer allocator.free(resolved);
    try std.testing.expectEqualStrings("/home/u/.local/bin/tool", resolved);

    // A value bin does not manage is an error, not a silent no-op.
    try std.testing.expectError(error.NotManaged, resolveManagedPath(allocator, &conf, env, "not-managed"));
}

test "update: an excluded binary is never version-checked" {
    // update() keeps scratch allocations for its whole lifetime (the caller
    // passes an arena), so the test uses one too.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var conf = config.Config.init(allocator);
    defer conf.deinit();
    try conf.bins.put("/home/u/.local/bin/tool", .{
        .path = "/home/u/.local/bin/tool",
        .remote_name = "tool",
        .version = "v1.0.0",
        // Unresolvable on purpose: if --exclude ever stops skipping this entry
        // the version check runs, fails on the host name, and the test fails.
        .url = "https://invalid.invalid/x/tool",
        .provider = "github",
    });

    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    // The only managed binary is excluded, so nothing is checked at all.
    try update(allocator, &conf, env, &.{}, .{ .exclude = &.{"tool"} });
}

test "update: the worker pool claims every job and runs them concurrently" {
    const Allocator = std.mem.Allocator;
    const Ctx = struct {
        allocator: Allocator,
        next: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        mutex: std.Thread.Mutex = .{},
        active: usize = 0,
        peak: usize = 0,
        jobs: std.ArrayList(usize) = .empty,

        fn worker(self: *@This()) void {
            while (true) {
                const i = self.next.fetchAdd(1, .monotonic);
                if (i >= 12) break;

                self.mutex.lock();
                self.active += 1;
                if (self.active > self.peak) self.peak = self.active;
                self.mutex.unlock();

                std.Thread.sleep(10 * std.time.ns_per_ms);

                self.mutex.lock();
                self.active -= 1;
                self.jobs.append(self.allocator, i) catch {};
                self.mutex.unlock();
            }
        }
    };

    const allocator = std.testing.allocator;
    var ctx = Ctx{ .allocator = allocator };
    defer ctx.jobs.deinit(allocator);

    runParallel(Ctx, &ctx, Ctx.worker, 4);

    // If the pool had been collapsed into one loop, peak would stay at 1.
    try std.testing.expect(ctx.peak >= 2);
    try std.testing.expectEqual(@as(usize, 12), ctx.jobs.items.len);
    std.mem.sort(usize, ctx.jobs.items, {}, struct {
        fn lessThan(_: void, a: usize, b: usize) bool {
            return a < b;
        }
    }.lessThan);
    for (ctx.jobs.items, 0..) |job, i| try std.testing.expectEqual(i, job);
}
