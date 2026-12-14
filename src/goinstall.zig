//! goinstall provider mirroring pkg/providers/goinstall.go: runs
//! `go install <import path>@<ref>` into a private GOBIN, then reads the
//! resolved version from the installed binary's Go build info.

const std = @import("std");
const providers = @import("providers.zig");
const utils = @import("utils.zig");

pub const GoInstall = struct {
    /// Original goinstall:// URL, persisted to the config untouched so the ref
    /// the user asked for survives updates.
    url: []const u8,
    /// Package path handed to `go install`. It may point inside a module
    /// (github.com/foo/bar/cmd/baz); go resolves the containing module.
    import_path: []const u8,
    /// Version selector: latest (default), a tag, a branch or a commit. It acts
    /// as the update channel for getLatestVersion.
    ref: []const u8,
    /// Managed binary on disk, set by `update` so the module path can be read
    /// from its build info before asking the toolchain.
    binary_path: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator, u: []const u8) !GoInstall {
        const parsed = parseUrl(u);
        if (parsed.import_path.len == 0) {
            std.log.err("goinstall: missing package path in \"{s}\"", .{u});
            return error.InvalidURL;
        }
        return .{
            .url = try allocator.dupe(u8, u),
            .import_path = try allocator.dupe(u8, parsed.import_path),
            .ref = try allocator.dupe(u8, parsed.ref),
        };
    }

    pub fn getID() []const u8 {
        return "goinstall";
    }

    /// Mirrors providers.BinaryPathSetter.
    pub fn setBinaryPath(self: *GoInstall, path: []const u8) void {
        self.binary_path = path;
    }

    pub fn fetch(self: *GoInstall, allocator: std.mem.Allocator, client: *std.http.Client, opts: providers.FetchOpts) !providers.File {
        _ = client;
        const ref = if (opts.version.len > 0) opts.version else self.ref;

        const tmp_dir = try makeTempDir(allocator);
        defer std.fs.deleteTreeAbsolute(tmp_dir) catch {};

        var env = try std.process.getEnvMap(allocator);
        defer env.deinit();
        try env.put("GOBIN", tmp_dir);

        // Install into a private GOBIN: go resolves the containing module and
        // the binary name for us, and the user's own GOPATH/bin or GOBIN is
        // left untouched.
        std.log.info("Running go install {s}@{s}", .{ self.import_path, ref });
        const module = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ self.import_path, ref });
        const result = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &[_][]const u8{ "go", "install", module },
            .env_map = &env,
            .max_output_bytes = 10 * 1024 * 1024,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .Exited or result.term.Exited != 0) {
            std.log.err("failed to install {s}@{s}:\n{s}", .{
                self.import_path,
                ref,
                std.mem.trim(u8, result.stderr, " \t\r\n"),
            });
            return error.GoInstallFailed;
        }

        var dir = try std.fs.openDirAbsolute(tmp_dir, .{ .iterate = true });
        defer dir.close();
        var it = dir.iterate();
        var name: []const u8 = "";
        var count: usize = 0;
        while (try it.next()) |entry| {
            count += 1;
            if (count > 1) break;
            name = try allocator.dupe(u8, entry.name);
        }
        if (count != 1 or name.len == 0) {
            std.log.err("expected go install to produce one binary, found {d}", .{count});
            return error.GoInstallFailed;
        }

        const bin_path = try std.fs.path.join(allocator, &[_][]const u8{ tmp_dir, name });
        const info = try readBuildInfo(allocator, bin_path);
        std.log.debug("Installed {s} from module {s}@{s}", .{ self.import_path, info.path, info.version });

        const file = try std.fs.openFileAbsolute(bin_path, .{});
        defer file.close();
        const size = (try file.stat()).size;
        const data = try allocator.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
        errdefer allocator.free(data);
        _ = try file.readAll(data);

        return .{ .data = data, .name = name, .version = info.version };
    }

    /// Resolves the version the URL's ref currently points at (@latest by
    /// default) through the go toolchain, honouring GOPROXY and friends. The
    /// returned URL is the original goinstall:// URL.
    pub fn getLatestVersion(self: *GoInstall, allocator: std.mem.Allocator, client: *std.http.Client) !providers.Latest {
        _ = client;
        const mod = try self.modulePath(allocator);
        std.log.debug("Resolving {s}@{s}", .{ mod, self.ref });
        const target = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ mod, self.ref });
        const version = try runGo(allocator, &[_][]const u8{ "list", "-m", "-f", "{{.Version}}", target });
        if (version.len == 0) {
            std.log.debug("go list returned no version for {s}@{s}", .{ mod, self.ref });
            return error.NoVersion;
        }
        return .{ .version = version, .url = try allocator.dupe(u8, self.url) };
    }

    /// Returns the module containing import_path. It prefers the build info
    /// recorded in the managed binary and falls back to asking the toolchain,
    /// walking up the import path until a module answers.
    fn modulePath(self: *GoInstall, allocator: std.mem.Allocator) ![]const u8 {
        if (self.binary_path.len > 0) {
            if (readBuildInfo(allocator, self.binary_path)) |info| {
                if (info.path.len > 0) return info.path;
            } else |err| {
                std.log.debug("Could not read build info from {s}: {s}", .{ self.binary_path, @errorName(err) });
            }
        }

        var parts = std.ArrayList([]const u8).empty;
        defer parts.deinit(allocator);
        var it = std.mem.splitScalar(u8, self.import_path, '/');
        while (it.next()) |part| try parts.append(allocator, part);

        var first_err: ?anyerror = null;
        while (parts.items.len > 0) {
            const candidate = try std.mem.join(allocator, "/", parts.items);
            const target = try std.fmt.allocPrint(allocator, "{s}@{s}", .{ candidate, self.ref });
            if (runGo(allocator, &[_][]const u8{ "list", "-m", "-f", "{{.Path}}", target })) |path| {
                if (path.len > 0) return path;
            } else |err| {
                if (first_err == null) first_err = err;
            }
            _ = parts.pop();
        }
        std.log.debug("could not find a module for {s}", .{self.import_path});
        return first_err orelse error.NoModule;
    }
};

const ParsedUrl = struct {
    import_path: []const u8,
    ref: []const u8,
};

/// Splits goinstall://<import path>[@<ref>] into its parts.
pub fn parseUrl(u: []const u8) ParsedUrl {
    var path = utils.stripPrefix(u, "goinstall://") orelse u;
    var ref: []const u8 = "latest";
    if (std.mem.lastIndexOfScalar(u8, path, '@')) |i| {
        const raw_ref = path[i + 1 ..];
        path = path[0..i];
        if (raw_ref.len > 0) ref = raw_ref;
    }
    return .{ .import_path = std.mem.trim(u8, path, "/"), .ref = ref };
}

const BuildInfo = struct {
    path: []const u8,
    version: []const u8,
};

/// Reads the main module path and version from a Go binary. `go version -m` is
/// the toolchain's own view of debug/buildinfo, so an installed binary can be
/// inspected without re-implementing the container formats.
fn readBuildInfo(allocator: std.mem.Allocator, bin_path: []const u8) !BuildInfo {
    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = &[_][]const u8{ "go", "version", "-m", bin_path },
        .max_output_bytes = 1024 * 1024,
    }) catch |err| {
        std.log.debug("failed to read build info from {s}: {s}", .{ bin_path, @errorName(err) });
        return error.BuildInfoUnavailable;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .Exited or result.term.Exited != 0) {
        std.log.debug("failed to read build info from {s}: {s}", .{
            bin_path,
            std.mem.trim(u8, result.stderr, " \t\r\n"),
        });
        return error.BuildInfoUnavailable;
    }
    return parseBuildInfo(allocator, result.stdout);
}

fn parseBuildInfo(allocator: std.mem.Allocator, output: []const u8) !BuildInfo {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        // Build info records are tab-indented, so the leading tab has to go
        // before splitting: "\tmod\t<path>\t<version>".
        const line = std.mem.trim(u8, raw_line, " \t\r");
        var fields = std.mem.splitScalar(u8, line, '\t');
        const key = fields.next() orelse continue;
        if (!std.mem.eql(u8, key, "mod")) continue;
        const path = fields.next() orelse "";
        const version = fields.next() orelse "";
        if (path.len == 0) break;
        return .{
            .path = try allocator.dupe(u8, path),
            .version = try allocator.dupe(u8, version),
        };
    }
    return error.NoModuleInfo;
}

/// Runs the go toolchain and returns its trimmed stdout, folding stderr into a
/// debug log line so callers get the toolchain's own explanation.
fn runGo(allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
    const result = std.process.Child.run(.{
        .allocator = allocator,
        .argv = argv,
        .max_output_bytes = 1024 * 1024,
    }) catch |err| {
        std.log.debug("go {s} failed: {s}", .{ argv[1], @errorName(err) });
        return err;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .Exited or result.term.Exited != 0) {
        std.log.debug("go {s} failed: {s}", .{ argv[1], std.mem.trim(u8, result.stderr, " \t\r\n") });
        return error.GoCommandFailed;
    }
    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \t\r\n"));
}

/// Creates a unique directory under the system temp directory.
fn makeTempDir(allocator: std.mem.Allocator) ![]const u8 {
    const base = blk: {
        for ([_][]const u8{ "TMPDIR", "TEMP", "TMP" }) |name| {
            const value = std.process.getEnvVarOwned(allocator, name) catch continue;
            if (value.len > 0) break :blk value;
        }
        break :blk try allocator.dupe(u8, "/tmp");
    };

    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        const name = try std.fmt.allocPrint(allocator, "bin-goinstall-{d}-{d}", .{ std.time.nanoTimestamp(), attempt });
        const path = try std.fs.path.join(allocator, &[_][]const u8{ base, name });
        std.fs.makeDirAbsolute(path) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return path;
    }
    return error.TempDirFailed;
}

// goinstall:// URLs carry the package path first and an optional ref, so a
// module nested under /v2 or /cmd/<name> must survive parsing intact
// (marcosnils/bin#307).
test "goinstall: parses nested package paths and refs" {
    const plain = parseUrl("goinstall://github.com/charmbracelet/glow");
    try std.testing.expectEqualStrings("github.com/charmbracelet/glow", plain.import_path);
    try std.testing.expectEqualStrings("latest", plain.ref);

    const tagged = parseUrl("goinstall://github.com/charmbracelet/glow@v1.5.1");
    try std.testing.expectEqualStrings("github.com/charmbracelet/glow", tagged.import_path);
    try std.testing.expectEqualStrings("v1.5.1", tagged.ref);

    const nested = parseUrl("goinstall://github.com/googleapis/api-linter/v2/cmd/api-linter");
    try std.testing.expectEqualStrings("github.com/googleapis/api-linter/v2/cmd/api-linter", nested.import_path);
    try std.testing.expectEqualStrings("latest", nested.ref);

    const branch = parseUrl("goinstall://github.com/googleapis/api-linter/v2/cmd/api-linter@main");
    try std.testing.expectEqualStrings("github.com/googleapis/api-linter/v2/cmd/api-linter", branch.import_path);
    try std.testing.expectEqualStrings("main", branch.ref);
}

// `go version -m` tab-indents its records, and the version that lands in the
// config has to come from the main module rather than the package path.
test "goinstall: reads the main module from go version -m output" {
    const output =
        "/tmp/api-linter: go1.22.0\n" ++
        "\tpath\tgithub.com/googleapis/api-linter/v2/cmd/api-linter\n" ++
        "\tmod\tgithub.com/googleapis/api-linter/v2\tv2.4.0\th1:abc\n" ++
        "\tdep\tgithub.com/foo/bar\tv1.2.3\th1:def\n";

    const info = try parseBuildInfo(std.testing.allocator, output);
    defer std.testing.allocator.free(info.path);
    defer std.testing.allocator.free(info.version);
    try std.testing.expectEqualStrings("github.com/googleapis/api-linter/v2", info.path);
    try std.testing.expectEqualStrings("v2.4.0", info.version);
}

test "goinstall: a binary without module build info is an error" {
    try std.testing.expectError(
        error.NoModuleInfo,
        parseBuildInfo(std.testing.allocator, "/tmp/tool: go1.22.0\n\tpath\texample.com/tool\n"),
    );
}
