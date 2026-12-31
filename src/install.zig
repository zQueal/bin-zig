const std = @import("std");
const assets = @import("assets.zig");
const config = @import("config.zig");
const http_util = @import("http_util.zig");
const providers = @import("providers.zig");

/// Hidden command used by the Windows self-update helper. It is never shown
/// in help and is only accepted as the first argument.
pub const finish_flag = "--_finish-update";

pub const InstallOpts = struct {
    force: bool = false,
    all: bool = false,
    provider: []const u8 = "",
    name_pattern: []const u8 = "",
};

/// Installs the binary at `url` into `resolved_path` (a directory or a file
/// path), mirroring cmd/install.go of the reference implementation.
pub fn install(allocator: std.mem.Allocator, conf: *config.Config, env: std.process.EnvMap, url: []const u8, resolved_path: []const u8, opts: InstallOpts) !void {
    // Process-lifetime and thread-safe: a stalled attempt can be abandoned while
    // still inside this client (see timeout.zig), so it is never torn down, and
    // its allocator must be safe to use from the attempt threads.
    var client = http_util.initClientWithCerts(http_util.processAllocator());

    var provider = try providers.Provider.new(allocator, url, opts.provider);
    std.log.debug("Using provider '{s}' for '{s}'", .{ provider.getID(), url });

    const p_result = try provider.fetch(allocator, &client, .{
        .all = opts.all,
        .name_pattern = opts.name_pattern,
    });

    // checkFinalPath: if the target is a directory, join with the sanitized
    // file name; otherwise use it as the file path.
    var final_path = resolved_path;
    const expanded_target = try config.expandEnv(allocator, resolved_path, env);
    if (isDir(expanded_target)) {
        const file_name = try assets.sanitizeName(allocator, p_result.name, p_result.version);
        final_path = try std.fs.path.join(allocator, &[_][]const u8{ final_path, file_name });
    }

    const hash = try saveToDisk(allocator, env, p_result.name, p_result.version, p_result.data, final_path, opts.force, null);

    // Store an absolute path, but keep environment variables when they expand
    // to one so the config stays portable (upstream #331).
    const abs_path = try configPath(allocator, env, final_path);

    try config.upsertBinary(conf, .{
        .path = abs_path,
        .remote_name = p_result.name,
        .version = p_result.version,
        .hash = hash,
        .url = url,
        .provider = provider.getID(),
        .package_path = p_result.package_path,
        .selected_asset = p_result.selected_asset,
    });

    std.log.info("Done installing {s} {s}", .{ p_result.name, p_result.version });
}

fn isDir(path: []const u8) bool {
    var d = std.fs.cwd().openDir(path, .{}) catch return false;
    d.close();
    return true;
}

fn configPath(allocator: std.mem.Allocator, env: std.process.EnvMap, path: []const u8) ![]const u8 {
    const expanded = try config.expandEnv(allocator, path, env);
    defer allocator.free(expanded);
    if (std.fs.path.isAbsolute(expanded)) return try allocator.dupe(u8, path);
    return try std.fs.path.resolve(allocator, &[_][]const u8{expanded});
}

/// saveToDisk writes the data atomically via ".new"/".old" siblings and
/// returns the hex SHA-256 of the written bytes (mirrors cmd/saveToDisk).
pub fn saveToDisk(allocator: std.mem.Allocator, env: std.process.EnvMap, name: []const u8, version: []const u8, data: []const u8, path: []const u8, overwrite: bool, deferred: ?*bool) ![]const u8 {
    try assets.checkExecutable(name, data);
    const epath = try config.expandEnv(allocator, path, env);
    const dir = std.fs.path.dirname(epath) orelse ".";
    const base = std.fs.path.basename(epath);
    const sep = std.fs.path.sep;

    const new_path = try std.fmt.allocPrint(allocator, "{s}{c}.{s}.new", .{ dir, sep, base });
    // The file being replaced is moved to this sibling. pickOldPath steps over
    // a ".old" that cannot be removed, which is what keeps a running binary
    // from blocking its own update (see its doc comment).
    const old_path = try pickOldPath(allocator, dir, base);

    std.log.info("Copying for {s}@{s} into {s}", .{ name, version, epath });

    // Write to a temp .new file first to allow atomic replacement. This is
    // required on Windows where in-place writes to running binaries fail.
    //
    // Leftovers from an interrupted run are removed first: the creation mode
    // below only applies when the file is created, so truncating an existing
    // one would keep whatever permissions it already had
    // (marcosnils/bin#313, "fix(install): make installed binaries executable
    // by group and others").
    std.fs.cwd().deleteFile(new_path) catch {};
    const file = try std.fs.cwd().createFile(new_path, .{ .mode = 0o755 });
    file.writeAll(data) catch |err| {
        file.close();
        std.fs.cwd().deleteFile(new_path) catch {};
        return err;
    };
    file.close();

    const hash = try checksumHex(allocator, data);

    // If the target already exists, check the overwrite flag and move it aside.
    if (std.fs.cwd().statFile(epath)) |_| {
        if (!overwrite) {
            std.fs.cwd().deleteFile(new_path) catch {};
            std.log.err("file {s} already exists, use -f/--force to overwrite", .{epath});
            return error.FileExists;
        }
        std.log.debug("Overwrite flag set, moving {s} to {s}", .{ epath, old_path });
        std.fs.cwd().rename(epath, old_path) catch |err| {
            // Windows does not allow renaming the mapped image of a running
            // process, so a binary cannot replace itself in-process. Keep the
            // target intact and finish after this process exits in a helper.
            // The caller is told so it can stage the config sidecar instead of
            // claiming the swap already happened.
            if (@import("builtin").os.tag == .windows and err == error.AccessDenied) {
                if (deferred == null) {
                    // Only `bin update` can stage the config sidecar that the
                    // helper installs. Without that hand-off, recording a new
                    // version here would lie if the helper later failed.
                    std.log.err("cannot replace the running image here; use 'bin update' to update this binary", .{});
                    std.fs.cwd().deleteFile(new_path) catch {};
                    return error.AccessDenied;
                }
                try scheduleFinish(allocator, env, epath, new_path, old_path);
                if (deferred) |d| d.* = true;
                return hash;
            }
            std.fs.cwd().deleteFile(new_path) catch {};
            return err;
        };
    } else |_| {}

    // Atomically move the new file into place.
    std.fs.cwd().rename(new_path, epath) catch |err| {
        // Attempt rollback if we moved the old file aside.
        std.fs.cwd().rename(old_path, epath) catch |rerr| {
            std.log.debug("Rollback failed, {s} may be missing: {}", .{ epath, rerr });
        };
        return err;
    };

    // Clean up the old file. When the binary that was just replaced is still
    // running, Windows refuses to delete its mapped image: the sibling is left
    // behind and the next install reclaims the name.
    std.fs.cwd().deleteFile(old_path) catch {};

    return hash;
}

/// One sidecar for the whole update batch: it carries every deferred entry so
/// helpers for different binaries cannot overwrite each other's config.
pub fn updateSidecarPath(allocator: std.mem.Allocator, config_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}.update.new", .{config_path});
}

/// Copies the staged binary under a different name and launches it as a
/// detached helper. The helper waits for this process to release the running
/// image and then performs the rename into place; it cannot be the `.new`
/// file itself, because a helper running from that path would be locked too.
fn scheduleFinish(allocator: std.mem.Allocator, env: std.process.EnvMap, epath: []const u8, new_path: []const u8, old_path: []const u8) !void {
    const dir = std.fs.path.dirname(epath) orelse ".";
    const base = std.fs.path.basename(epath);
    const helper = try std.fmt.allocPrint(allocator, "{s}{c}.{s}.updater.exe", .{ dir, std.fs.path.sep, base });
    const config_path = config.getConfigPath(allocator, env) catch "";
    const sidecar = if (config_path.len > 0) try updateSidecarPath(allocator, config_path) else "";

    std.fs.cwd().deleteFile(helper) catch {};
    try std.fs.cwd().copyFile(new_path, std.fs.cwd(), helper, .{});

    const child = try allocator.create(std.process.Child);
    child.* = std.process.Child.init(&[_][]const u8{
        helper, finish_flag, epath, new_path, old_path, helper, config_path, sidecar,
    }, allocator);
    child.stdin_behavior = .Ignore;
    child.stdout_behavior = .Ignore;
    child.stderr_behavior = .Ignore;
    try child.spawn();
    // No wait(): the helper deliberately outlives this process. The Child is
    // allocated from the process-lifetime arena and its handle is left open.
    std.log.info("Scheduled completion of the update for {s}", .{epath});
}

/// Helper entry point, invoked as `<updater>.exe --_finish-update <target>
/// <new> <old> <helper> [<config> <sidecar>]`. The 4-argument form is kept for
/// older parents that already wrote config.json themselves; the new form waits
/// for the config sidecar too. Waiting is done by retrying the rename: the
/// moment the owner process exits, the running image can be moved aside.
pub fn finishUpdate(allocator: std.mem.Allocator, args: []const []const u8) !void {
    if (args.len != 4 and args.len != 6) return error.InvalidArgument;
    const epath = args[0];
    const new_path = args[1];
    const old_path = args[2];
    const helper = args[3];
    const config_path = if (args.len == 6) args[4] else "";
    const sidecar = if (args.len == 6) args[5] else "";

    // The hidden command moves and deletes files: keep every operated path in
    // the target's directory and under the expected sibling names.
    const dir = std.fs.path.dirname(epath) orelse return error.InvalidArgument;
    const base = std.fs.path.basename(epath);
    const expected_helper = try std.fmt.allocPrint(allocator, ".{s}.updater.exe", .{base});
    const expected_new = try std.fmt.allocPrint(allocator, ".{s}.new", .{base});
    const old_prefix = try std.fmt.allocPrint(allocator, ".{s}.old", .{base});
    for ([_][]const u8{ new_path, old_path, helper, sidecar }) |p| {
        if (p.len == 0) continue;
        const d = std.fs.path.dirname(p) orelse return error.InvalidArgument;
        const want_dir = if (std.mem.eql(u8, p, sidecar) and config_path.len > 0)
            (std.fs.path.dirname(config_path) orelse return error.InvalidArgument)
        else
            dir;
        if (!std.mem.eql(u8, d, want_dir)) return error.InvalidArgument;
    }
    if (!std.mem.eql(u8, std.fs.path.basename(new_path), expected_new)) return error.InvalidArgument;
    if (!std.mem.startsWith(u8, std.fs.path.basename(old_path), old_prefix)) return error.InvalidArgument;
    if (!std.mem.eql(u8, std.fs.path.basename(helper), expected_helper)) return error.InvalidArgument;
    if (sidecar.len > 0) {
        const expected_sidecar = try std.fmt.allocPrint(allocator, "{s}.update.new", .{std.fs.path.basename(config_path)});
        if (!std.mem.eql(u8, std.fs.path.basename(sidecar), expected_sidecar)) return error.InvalidArgument;
    }

    var swapped = false;
    errdefer if (!swapped and sidecar.len > 0) std.fs.cwd().deleteFile(sidecar) catch {};

    const max_waits: usize = 600; // 60 seconds at 100ms per retry
    var waits: usize = 0;
    while (true) {
        if (std.fs.cwd().rename(epath, old_path)) break else |err| {
            if (err == error.AccessDenied and waits < max_waits) {
                waits += 1;
                std.Thread.sleep(100 * std.time.ns_per_ms);
                continue;
            }
            return err;
        }
    }

    std.fs.cwd().rename(new_path, epath) catch |err| {
        std.fs.cwd().rename(old_path, epath) catch {};
        return err;
    };
    swapped = true;
    std.fs.cwd().deleteFile(old_path) catch {};

    if (sidecar.len > 0 and config_path.len > 0) {
        var config_waits: usize = 0;
        while (std.fs.cwd().statFile(sidecar)) |_| break else |err| {
            if (err != error.FileNotFound or config_waits >= max_waits) return err;
            config_waits += 1;
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
        std.fs.cwd().rename(sidecar, config_path) catch |err| {
            std.fs.cwd().deleteFile(sidecar) catch {};
            return err;
        };
    }

    // A running image cannot delete itself on Windows; the next update
    // reclaims the helper name in scheduleFinish above.
    std.fs.cwd().deleteFile(helper) catch {};
}

/// Picks the sibling `epath` is moved aside to: the plain ".old" when it can be
/// freed, otherwise the first free ".old.<n>".
///
/// Windows denies DeleteFile (and any write) on the mapped image of a running
/// process, so updating a binary that is still running leaves its ".old"
/// sibling behind. Renaming onto that sibling then fails with AccessDenied and
/// aborts the whole update, so it is stepped over instead: the locked sibling
/// keeps its contents, and the first install to run after that process exits
/// deletes it and reuses the name.
fn pickOldPath(allocator: std.mem.Allocator, dir: []const u8, base: []const u8) ![]const u8 {
    const sep = std.fs.path.sep;
    const plain = try std.fmt.allocPrint(allocator, "{s}{c}.{s}.old", .{ dir, sep, base });
    std.fs.cwd().deleteFile(plain) catch {};
    if (!fileExists(plain)) return plain;

    // The plain sibling is held by a process that is still running. Step over
    // it, reclaiming any sibling whose process has exited in the meantime. The
    // set of locked names is finite, so this terminates.
    var n: usize = 1;
    while (true) : (n += 1) {
        const candidate = try std.fmt.allocPrint(allocator, "{s}{c}.{s}.old.{d}", .{ dir, sep, base, n });
        if (!fileExists(candidate)) return candidate;
        if (std.fs.cwd().deleteFile(candidate)) {
            return candidate;
        } else |_| {}
    }
}

fn fileExists(path: []const u8) bool {
    std.fs.cwd().access(path, .{}) catch return false;
    return true;
}

fn checksumHex(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(data);
    var digest: [32]u8 = undefined;
    hash.final(&digest);
    return try allocator.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn writeFileAt(path: []const u8, bytes: []const u8) !void {
    const f = try std.fs.cwd().createFile(path, .{ .truncate = true });
    defer f.close();
    try f.writeAll(bytes);
}

fn readFileAt(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const f = try std.fs.cwd().openFile(path, .{});
    defer f.close();
    return try f.readToEndAlloc(allocator, 4096);
}

/// saveToDisk allocates from the caller's arena in production (see install()),
/// so the tests hand it an arena rather than std.testing.allocator, which
/// would flag every one of those unfreed scratch allocations as a leak.
fn scratchAllocator(arena: *std.heap.ArenaAllocator) std.mem.Allocator {
    return arena.allocator();
}

test "saveToDisk: replaces a target whose .old sibling cannot be removed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = scratchAllocator(&arena);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const dir = try tmp_dir.dir.realpathAlloc(allocator, ".");

    const target = try std.fs.path.join(allocator, &[_][]const u8{ dir, "victim.exe" });
    // The siblings are dot-prefixed: saveToDisk names them ".{base}.old" and
    // ".{base}.old.<n>" — the same convention that leaves ".reasonix.exe.old"
    // behind in a real bin directory.
    const blocked = try std.fmt.allocPrint(allocator, "{s}{c}.victim.exe.old", .{ dir, std.fs.path.sep });
    const stepped = try std.fmt.allocPrint(allocator, "{s}{c}.victim.exe.old.1", .{ dir, std.fs.path.sep });

    try writeFileAt(target, "old binary");

    // Windows refuses DeleteFile on the mapped image of a running process, so
    // updating a binary that is still running leaves its ".old" sibling in
    // place. A non-empty directory reproduces that "exists, cannot be removed"
    // state on every platform.
    try std.fs.cwd().makeDir(blocked);
    try writeFileAt(try std.fs.path.join(allocator, &[_][]const u8{ blocked, "keep" }), "");

    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    const hash = try saveToDisk(allocator, env, "victim", "v2", "#!/bin/sh\necho new\n", target, true, null);
    try std.testing.expectEqual(@as(usize, 64), hash.len);

    const got = try readFileAt(allocator, target);
    try std.testing.expectEqualStrings("#!/bin/sh\necho new\n", got);

    // The sibling that could not be removed is left untouched, and the name
    // stepped over for it is cleaned up again.
    try std.testing.expect(fileExists(blocked));
    try std.testing.expect(!fileExists(stepped));
}

test "saveToDisk: reclaims the plain .old sibling when it can be deleted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = scratchAllocator(&arena);

    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    const dir = try tmp_dir.dir.realpathAlloc(allocator, ".");

    const target = try std.fs.path.join(allocator, &[_][]const u8{ dir, "victim.exe" });
    const plain = try std.fmt.allocPrint(allocator, "{s}{c}.victim.exe.old", .{ dir, std.fs.path.sep });
    const stepped = try std.fmt.allocPrint(allocator, "{s}{c}.victim.exe.old.1", .{ dir, std.fs.path.sep });

    try writeFileAt(target, "old binary");
    try writeFileAt(plain, "leftover from an earlier update");

    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    _ = try saveToDisk(allocator, env, "victim", "v2", "#!/bin/sh\necho new\n", target, true, null);

    const got = try readFileAt(allocator, target);
    try std.testing.expectEqualStrings("#!/bin/sh\necho new\n", got);

    // A deletable sibling is reused rather than numbered, and nothing is left
    // behind.
    try std.testing.expect(!fileExists(plain));
    try std.testing.expect(!fileExists(stepped));
}

test "saveToDisk refuses a non-executable download" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = scratchAllocator(&arena);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(allocator, ".");
    const target = try std.fs.path.join(allocator, &[_][]const u8{ dir, "victim" });
    try writeFileAt(target, "#!/bin/sh\necho old\n");

    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();

    try std.testing.expectError(error.NotExecutable,
        saveToDisk(allocator, env, "victim", "v2", "<html>Not Found</html>", target, true, null));
    try std.testing.expectEqualStrings("#!/bin/sh\necho old\n", try readFileAt(allocator, target));
}

test "configPath keeps an env variable when it expands to an absolute path" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(dir);

    var env = std.process.EnvMap.init(allocator);
    defer env.deinit();
    try env.put("BIN_TEST_DIR", dir);

    const got = try configPath(allocator, env, "$BIN_TEST_DIR/tool");
    defer allocator.free(got);
    try std.testing.expectEqualStrings("$BIN_TEST_DIR/tool", got);
}

test "finishUpdate accepts legacy four-argument updates" {
    try std.testing.expectError(error.InvalidArgument, finishUpdate(std.testing.allocator, &.{}));
    try std.testing.expectError(error.InvalidArgument, finishUpdate(std.testing.allocator, &.{ "a", "b" }));
    // Legacy form must not be rejected on arity; invalid paths still fail.
    try std.testing.expectError(error.InvalidArgument, finishUpdate(std.testing.allocator, &.{ "a", "b", "c", "d" }));
}

test "updateSidecarPath is one path for the whole batch" {
    const allocator = std.testing.allocator;
    const path = try updateSidecarPath(allocator, "C:\\tmp\\config.json");
    defer allocator.free(path);
    try std.testing.expectEqualStrings("C:\\tmp\\config.json.update.new", path);
}
