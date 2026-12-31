//! Go-parity release-asset pipeline (mirrors bin-python/pkg/assets).
//! Scoring, sanitization, name patterns, preferred-asset re-selection,
//! interactive candidate selection, executable-file filtering inside
//! archives, and package-path matching.

const std = @import("std");
const options_mod = @import("options.zig");
const utils = @import("utils.zig");
const download_mod = @import("download.zig");

pub const Asset = struct {
    name: []const u8,
    display_name: []const u8 = "",
    url: []const u8 = "",
    extra_headers: []const std.http.Header = &.{},
};

pub const FilteredAsset = struct {
    repo_name: []const u8 = "",
    name: []const u8,
    display_name: []const u8 = "",
    url: []const u8 = "",
    score: i32 = 0,
    extra_headers: []const std.http.Header = &.{},
};

pub const FilterOpts = struct {
    skip_scoring: bool = false,
    skip_path_check: bool = false,
    package_name: []const u8 = "",
    package_path: []const u8 = "",
    name_pattern: []const u8 = "",
    preferred_asset: []const u8 = "",
    preferred_version: []const u8 = "",
    current_version: []const u8 = "",
    auto_select_previous: bool = false,
    /// Set by parallel updates: suppress per-chunk terminal redraws so
    /// overlapping transfers do not overwrite each other's progress lines.
    quiet_download: bool = false,
};

pub const ProcessedFile = struct {
    data: []const u8,
    name: []const u8,
    package_path: []const u8 = "",
};

const EntryInfo = struct {
    name: []const u8,
    mode: u32 = 0,
    data: []const u8 = "", // populated for the selected entry only
};

pub const Filter = struct {
    opts: *const FilterOpts,
    repo_name: []const u8 = "",
    name: []const u8 = "",
    package_path: []const u8 = "",
    name_pattern_used: bool = false,
    preferred_used: bool = false,

    pub fn init(opts: *const FilterOpts) Filter {
        return .{ .opts = opts };
    }

    // ------------------------------------------------------------------
    // Asset selection
    // ------------------------------------------------------------------

    pub fn filterAssets(self: *Filter, allocator: std.mem.Allocator, repo_name: []const u8, assets: []const Asset) !FilteredAsset {
        var as = assets;

        // NamePattern filters the top-level asset list (part before the slash).
        if (self.opts.name_pattern.len > 0 and !self.name_pattern_used) {
            as = try self.applyNamePattern(allocator, as);
        }

        // PackageName exact match selects automatically.
        if (self.opts.package_name.len > 0) {
            for (as) |a| {
                if (std.mem.eql(u8, a.name, self.opts.package_name)) {
                    std.log.debug("Asset \"{s}\" matches PackageName exactly, selecting automatically", .{a.name});
                    return .{ .repo_name = repo_name, .name = a.name, .display_name = a.display_name, .url = a.url, .extra_headers = a.extra_headers };
                }
            }
        }

        // PreferredAsset re-selection (same artefact across versions).
        var preferred: []const u8 = "";
        var preferred_asset: ?Asset = null;
        if (self.opts.preferred_asset.len > 0 and !self.preferred_used) {
            self.preferred_used = true;
            preferred = try sanitizeName(allocator, self.opts.preferred_asset, self.opts.preferred_version);
            var pref_matches = std.ArrayList(Asset).empty;
            defer pref_matches.deinit(allocator);
            for (as) |a| {
                if (targetsOtherOs(a.name)) continue;
                const sn = try sanitizeName(allocator, a.name, self.opts.current_version);
                defer allocator.free(sn);
                if (std.mem.eql(u8, sn, preferred)) try pref_matches.append(allocator, a);
            }
            if (pref_matches.items.len == 1) {
                const pa = pref_matches.items[0];
                if (self.opts.auto_select_previous) {
                    std.log.debug("Asset \"{s}\" matches previously selected artefact, selecting automatically", .{pa.name});
                    return .{ .repo_name = repo_name, .name = pa.name, .display_name = pa.display_name, .url = pa.url, .extra_headers = pa.extra_headers };
                }
                std.log.debug("Asset \"{s}\" matches previously selected artefact, offering it as the default", .{pa.name});
                preferred_asset = pa;
            }
        }

        var matches: []FilteredAsset = undefined;
        if (as.len == 1) {
            matches = try allocator.alloc(FilteredAsset, if (!self.opts.skip_scoring and targetsOtherOs(as[0].name)) 0 else 1);
            if (matches.len == 1) {
                matches[0] = .{ .repo_name = repo_name, .name = as[0].name, .display_name = as[0].display_name, .url = as[0].url, .extra_headers = as[0].extra_headers };
            }
        } else if (self.opts.skip_scoring) {
            std.log.debug("--all flag was supplied, skipping scoring", .{});
            matches = try toFilteredAssets(allocator, repo_name, as);
        } else {
            matches = try scoreAssets(allocator, repo_name, as);
        }

        // Make sure the preferred asset is among the prompted options.
        if (preferred_asset) |pa| {
            var found = false;
            for (matches) |m| {
                if (std.mem.eql(u8, m.name, pa.name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                const all = try toFilteredAssets(allocator, repo_name, as);
                const extended = try allocator.alloc(FilteredAsset, matches.len + 1);
                @memcpy(extended[0..matches.len], matches);
                extended[matches.len] = .{ .repo_name = repo_name, .name = pa.name, .display_name = pa.display_name, .url = pa.url, .extra_headers = pa.extra_headers };
                allocator.free(matches);
                allocator.free(all);
                matches = extended;
            }
        }

        const all_assets = try toFilteredAssets(allocator, repo_name, as);
        defer allocator.free(all_assets);
        return selectCandidate(allocator, matches, all_assets, preferred, self.opts.current_version);
    }

    fn toFilteredAssets(allocator: std.mem.Allocator, repo_name: []const u8, as: []const Asset) ![]FilteredAsset {
        const out = try allocator.alloc(FilteredAsset, as.len);
        for (as, 0..) |a, i| {
            out[i] = .{ .repo_name = repo_name, .name = a.name, .display_name = a.display_name, .url = a.url, .extra_headers = a.extra_headers };
        }
        return out;
    }

    fn applyNamePattern(self: *Filter, allocator: std.mem.Allocator, as: []const Asset) ![]Asset {
        self.name_pattern_used = true;
        var pattern = self.opts.name_pattern;
        if (std.mem.indexOfScalar(u8, pattern, '/')) |idx| pattern = pattern[0..idx];

        var matches = std.ArrayList(Asset).empty;
        defer matches.deinit(allocator);
        for (as) |a| {
            if (globMatch(pattern, a.name)) try matches.append(allocator, a);
        }
        if (matches.items.len == 0) {
            std.log.err("no assets matching pattern \"{s}\"", .{pattern});
            return error.NoAssetsMatchingPattern;
        }
        return try allocator.dupe(Asset, matches.items);
    }

    /// OS markers recognised in release asset names, beyond the current
    /// platform's own spellings in utils.getOsKeywords().
    const os_markers = [_][]const u8{
        "windows", "win",     "win32", "win64", "winnt",
        "linux",   "linux32", "linux64",
        "darwin",  "macos",   "macosx", "osx",  "mac",   "apple",
        "freebsd", "openbsd", "netbsd", "dragonfly",
        "android", "ios",     "solaris", "illumos", "plan9", "aix", "hurd",
    };

    /// True when `name` names an OS other than this build's and does not name
    /// this one. Markers are compared as whole tokens, because "darwin"
    /// contains the Windows marker "win" as a substring. Compound tokens are
    /// also split at camelCase boundaries and at long leading OS prefixes
    /// ("LinuxAppImage", "linuxappimage"), and OS-specific executable
    /// extensions count as OS markers too.
    fn targetsOtherOs(name: []const u8) bool {
        const builtin = @import("builtin");
        if (std.ascii.endsWithIgnoreCase(name, ".appimage") and builtin.os.tag != .linux) return true;
        if (std.ascii.endsWithIgnoreCase(name, ".dmg") and builtin.os.tag != .macos) return true;

        var saw_current = false;
        var saw_other = false;
        var it = std.mem.tokenizeAny(u8, name, "._-+~ @,/\\()[]{}");
        while (it.next()) |piece| {
            var start: usize = 0;
            for (piece, 0..) |c, i| {
                const boundary = i > start and std.ascii.isUpper(c) and
                    (std.ascii.isLower(piece[i - 1]) or std.ascii.isDigit(piece[i - 1]));
                if (!boundary and i + 1 != piece.len) continue;
                classifyOsToken(piece[start..if (boundary) i else piece.len], &saw_current, &saw_other);
                if (boundary) start = i;
            }
            var buf: [256]u8 = undefined;
            const n = @min(piece.len, buf.len);
            const lower = std.ascii.lowerString(buf[0..n], piece[0..n]);
            for (os_markers) |kw| {
                // Only long markers are allowed as glued prefixes: "win" in
                // "window" or "mac" in "machine" must not be an OS match.
                if (kw.len >= 4 and std.mem.startsWith(u8, lower, kw)) {
                    classifyOsToken(kw, &saw_current, &saw_other);
                    break;
                }
            }
        }
        return saw_other and !saw_current;
    }

    fn classifyOsToken(token: []const u8, saw_current: *bool, saw_other: *bool) void {
        var buf: [64]u8 = undefined;
        const n = @min(token.len, buf.len);
        const lower = std.ascii.lowerString(buf[0..n], token[0..n]);
        for (utils.getOsKeywords()) |kw| {
            if (std.mem.eql(u8, lower, kw)) {
                saw_current.* = true;
                return;
            }
        }
        for (os_markers) |kw| {
            if (std.mem.eql(u8, lower, kw)) {
                saw_other.* = true;
                return;
            }
        }
    }

    fn scoreAssets(allocator: std.mem.Allocator, repo_name: []const u8, as: []const Asset) ![]FilteredAsset {
        // score map: repoName -> 1, each OS -> 10, each arch -> 5, OS-specific ext -> 15
        var keys = std.ArrayList(ScoreKey).empty;
        defer keys.deinit(allocator);
        try keys.append(allocator, .{ .key = repo_name, .score = 1 });
        for (utils.getGoOS()) |os| try keys.append(allocator, .{ .key = os, .score = 10 });
        for (utils.getGoArch()) |arch| try keys.append(allocator, .{ .key = arch, .score = 5 });
        // scoreAsset matches against a lowercased name, so keys must be lower.
        for (utils.getGoOsSpecificExtensions()) |ext| {
            const key = if (std.ascii.eqlIgnoreCase(ext, "AppImage")) "appimage" else ext;
            try keys.append(allocator, .{ .key = key, .score = 15 });
        }

        var matches = std.ArrayList(FilteredAsset).empty;
        defer matches.deinit(allocator);
        for (as) |a| {
            const s = scoreAsset(a.name, keys.items);
            if (s > 0) {
                try matches.append(allocator, .{ .repo_name = repo_name, .name = a.name, .display_name = a.display_name, .url = a.url, .extra_headers = a.extra_headers, .score = s });
            }
        }
        return keepHighestScored(allocator, matches.items);
    }

    fn scoreAsset(name: []const u8, keys: []const ScoreKey) i32 {
        const lower_name = std.ascii.lowerString;
        _ = lower_name;
        var buf: [1024]u8 = undefined;
        const n = @min(name.len, buf.len);
        const ln = std.ascii.lowerString(buf[0..n], name[0..n]);

        // Gate: must contain at least one keyword and have a supported extension.
        var any_match = false;
        for (keys) |k| {
            if (std.mem.indexOf(u8, ln, k.key) != null) {
                any_match = true;
                break;
            }
        }
        if (!any_match or !isSupportedExt(name)) return 0;
        if (targetsOtherOs(name)) return 0;

        var total: i32 = 0;
        for (keys) |k| {
            if (std.mem.indexOf(u8, ln, k.key) != null) {
                std.log.debug("Candidate {s} contains {s}. Adding score {d}", .{ name, k.key, k.score });
                total += k.score;
            }
        }
        return total;
    }

    fn keepHighestScored(allocator: std.mem.Allocator, matches: []FilteredAsset) ![]FilteredAsset {
        var highest: i32 = 0;
        for (matches) |m| {
            if (m.score > highest) highest = m.score;
        }
        var out = std.ArrayList(FilteredAsset).empty;
        defer out.deinit(allocator);
        for (matches) |m| {
            if (m.score >= highest) {
                std.log.debug("Keeping {s} (URL {s}) with highest score {d}", .{ m.name, m.url, m.score });
                try out.append(allocator, m);
            } else {
                std.log.debug("Removing {s} (URL {s}) with score {d} lower than {d}", .{ m.name, m.url, m.score, highest });
            }
        }
        return out.toOwnedSlice(allocator);
    }

    // ------------------------------------------------------------------
    // Download + processing
    // ------------------------------------------------------------------

    pub fn processURL(self: *Filter, allocator: std.mem.Allocator, client: *std.http.Client, gf: FilteredAsset) !ProcessedFile {
        self.name = gf.name;
        std.log.debug("Checking binary from {s}", .{gf.url});
        std.log.debug("Starting download of {s}", .{gf.url});
        const data = try download_mod.downloadToMemory(allocator, client, gf.url, .{
            .extra_headers = gf.extra_headers,
            .show_progress = !self.opts.quiet_download,
        });
        return self.processBytes(allocator, data);
    }

    /// processBytes mirrors processReader: sniffs the content type and
    /// recursively unpacks until a final executable file is found.
    pub fn processBytes(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        const t = sniffType(data);

        // A .jar is a zip archive by magic, but it is an executable unit on its
        // own (java -jar), so it is kept intact instead of being unpacked — the
        // reference does the same (marcosnils/bin#197).
        if (t == .zip and std.ascii.eqlIgnoreCase(std.fs.path.extension(self.name), ".jar")) {
            return .{ .data = data, .name = self.name };
        }

        var out: ?ProcessedFile = null;
        switch (t) {
            .gz => {
                const out_file = try self.processGz(allocator, data);
                out = try self.processBytes(allocator, out_file.data);
            },
            .xz => {
                const out_file = try self.processXz(allocator, data);
                out = try self.processBytes(allocator, out_file.data);
            },
            .bz2 => {
                const out_file = try self.processBz2(allocator, data);
                out = try self.processBytes(allocator, out_file.data);
            },
            .tar => {
                out = try self.processTar(allocator, data);
            },
            .zip => {
                out = try self.processZip(allocator, data);
            },
            .none => {
                out = .{ .data = data, .name = self.name };
            },
        }
        if (out) |o| {
            self.name = o.name;
            self.package_path = o.package_path;
        }
        return out orelse error.NoFile;
    }

    fn processGz(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        var in = std.Io.Reader.fixed(data);
        // Direct mode (empty buffer): flate streams output straight into the
        // destination writer. The stdlib's internal-buffer path panics with
        // "reached unreachable code" on deflate streams containing stored
        // blocks (its internal writer has no rebase). The Allocating writer
        // grows on demand and implements rebase, so this is always safe.
        var decompress = std.compress.flate.Decompress.init(&in, .gzip, &.{});
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();

        var total: u64 = 0;
        while (true) {
            const remaining = max_processed_bytes -| total;
            if (remaining == 0) return error.StreamTooLong;
            const limit: usize = std.math.cast(usize, remaining) orelse std.math.maxInt(usize);
            const n = decompress.reader.stream(&out.writer, .limited(limit)) catch |err| switch (err) {
                error.EndOfStream => break,
                error.ReadFailed => return error.ReadFailed,
                error.WriteFailed => return error.WriteFailed,
            };
            total += n;
        }
        self.name = gzipHeaderName(data) orelse decompressedName(self.name);
        return .{ .data = try out.toOwnedSlice(), .name = self.name };
    }

    fn processXz(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        var in = std.Io.Reader.fixed(data);
        const old = in.adaptToOldInterface();
        var decompressor = try std.compress.xz.decompress(allocator, old);
        defer decompressor.deinit();
        const out = try decompressor.reader().readAllAlloc(allocator, max_processed_bytes);
        self.name = decompressedName(self.name);
        return .{ .data = out, .name = self.name };
    }

    fn processBz2(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        // std.compress has no bzip2 in 0.15.2; fall back to the shell. The
        // input file is created exclusively so a pre-existing symlink cannot
        // redirect the write.
        const in_path = try std.fmt.allocPrint(allocator, ".bin_bz2_in_{d}", .{std.time.nanoTimestamp()});
        defer allocator.free(in_path);

        const in_file = std.fs.cwd().createFile(in_path, .{ .exclusive = true }) catch {
            return error.TempFileConflict;
        };
        defer in_file.close();
        defer std.fs.cwd().deleteFile(in_path) catch {};
        try in_file.writeAll(data);

        const result = try std.process.Child.run(.{
            .allocator = allocator,
            .argv = &[_][]const u8{ "bzip2", "-dc", in_path },
            .max_output_bytes = max_processed_bytes,
        });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        if (result.term != .Exited or result.term.Exited != 0) {
            std.log.err("bzip2 decompression failed: {s}", .{result.stderr});
            return error.Bzip2Failed;
        }
        self.name = decompressedName(self.name);
        return .{ .data = try allocator.dupe(u8, result.stdout), .name = self.name };
    }

    /// Names a bare compressed binary after its gzip header when present,
    /// dropping any directory part (upstream #333); otherwise after the asset
    /// it came from, dropping the compression extension. bzip2 and xz streams
    /// carry no file name at all, and some gzip streams have no header name, so
    /// "restic.xz" decompresses to "restic" rather than "restic.xz"
    /// (marcosnils/bin#160, fixed upstream by #308). Archives are unaffected —
    /// processTar/processZip name the extracted file from the entry itself.
    fn decompressedName(name: []const u8) []const u8 {
        return std.fs.path.stem(name);
    }

    fn gzipHeaderName(data: []const u8) ?[]const u8 {
        if (data.len < 10 or data[0] != 0x1f or data[1] != 0x8b or data[2] != 8) return null;
        if (data[3] & 0x08 == 0) return null; // FNAME flag
        var i: usize = 10;
        while (i < data.len and data[i] != 0) : (i += 1) {}
        if (i == data.len or i == 10) return null;
        return std.fs.path.basename(data[10..i]);
    }

    fn processTar(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        var entries = std.ArrayList(EntryInfo).empty;
        defer entries.deinit(allocator);

        {
            var reader = std.Io.Reader.fixed(data);
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            var it = std.tar.Iterator.init(&reader, .{
                .file_name_buffer = &name_buf,
                .link_name_buffer = &link_buf,
            });
            while (try it.next()) |file| {
                if (file.kind == .directory) continue;
                if (file.kind != .file) continue;
                try entries.append(allocator, .{ .name = try allocator.dupe(u8, file.name), .mode = file.mode });
            }
        }

        const chosen = try self.selectArchiveEntry(allocator, "tar", entries.items);
        if (chosen == null) {
            return error.NoFilesInArchive;
        }
        const chosen_name = chosen.?;

        // Second pass to read the chosen entry's bytes.
        var out: []const u8 = "";
        {
            var reader = std.Io.Reader.fixed(data);
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            var link_buf: [std.fs.max_path_bytes]u8 = undefined;
            var it = std.tar.Iterator.init(&reader, .{
                .file_name_buffer = &name_buf,
                .link_name_buffer = &link_buf,
            });
            while (try it.next()) |file| {
                if (file.kind != .file) continue;
                if (!std.mem.eql(u8, file.name, chosen_name)) continue;
                var w: std.io.Writer.Allocating = .init(allocator);
                defer w.deinit();
                try it.streamRemaining(file, &w.writer);
                out = try allocator.dupe(u8, w.written());
                break;
            }
        }

        return .{
            .data = out,
            .name = std.fs.path.basename(chosen_name),
            .package_path = chosen_name,
        };
    }

    fn processZip(self: *Filter, allocator: std.mem.Allocator, data: []const u8) !ProcessedFile {
        // Work in a uniquely named private directory so std.zip (file-based)
        // can read the archive. The directory is created exclusively, so a
        // pre-created symlink cannot redirect the extraction target.
        var work_dir: []const u8 = "";
        var attempt: usize = 0;
        while (attempt < 8) : (attempt += 1) {
            const candidate = try std.fmt.allocPrint(allocator, ".bin_zip_{d}_{d}", .{ std.time.nanoTimestamp(), attempt });
            if (std.fs.cwd().makeDir(candidate)) |_| {
                work_dir = candidate;
                break;
            } else |_| {}
            allocator.free(candidate);
        }
        if (work_dir.len == 0) return error.TempDirConflict;
        defer std.fs.cwd().deleteTree(work_dir) catch {};

        const zip_path = try std.fs.path.join(allocator, &[_][]const u8{ work_dir, "archive.zip" });
        defer allocator.free(zip_path);
        const out_dir = try std.fs.path.join(allocator, &[_][]const u8{ work_dir, "out" });
        defer allocator.free(out_dir);
        std.fs.cwd().makeDir(out_dir) catch {};

        const f = try std.fs.cwd().createFile(zip_path, .{});
        try f.writeAll(data);
        f.close();

        var out_dir_handle = try std.fs.cwd().openDir(out_dir, .{});
        defer out_dir_handle.close();

        var zip_file = try std.fs.cwd().openFile(zip_path, .{});
        defer zip_file.close();
    var r_buf: [8192]u8 align(16) = undefined;
        var reader = zip_file.reader(&r_buf);
        // Custom extraction: std.zip.extract uses a flate buffer of exactly
        // max_window_len, which panics with "reached unreachable code" on
        // deflate streams that contain stored blocks (the 0.15.2 flate
        // internal writer has no rebase). A large staging buffer makes the
        // rebase path unreachable for any realistic block size.
        try extractZipToDir(allocator, &reader, out_dir_handle);

        // Walk the extracted tree collecting relative paths and modes.
        var entries = std.ArrayList(EntryInfo).empty;
        defer entries.deinit(allocator);
        try collectZipEntries(allocator, out_dir, "", &entries);

        const chosen = try self.selectArchiveEntry(allocator, "zip", entries.items);
        if (chosen == null) {
            return error.NoFilesInArchive;
        }
        const chosen_name = chosen.?;

        const full_path = try std.fs.path.join(allocator, &[_][]const u8{ out_dir, chosen_name });
        defer allocator.free(full_path);
        const chosen_file = try std.fs.cwd().openFile(full_path, .{});
        defer chosen_file.close();
        const size = (try chosen_file.stat()).size;
        const out = try allocator.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
        _ = try chosen_file.readAll(out);

        return .{
            .data = out,
            .name = std.fs.path.basename(chosen_name),
            .package_path = chosen_name,
        };
    }

    /// selectArchiveEntry picks the file to install from an archive: the one at
    /// the stored package path or, if that path is gone, another candidate
    /// chosen by the user (upstream #336). Otherwise it applies the executable
    /// filter, name pattern and asset scoring; returns null when no candidates.
    fn selectArchiveEntry(self: *Filter, allocator: std.mem.Allocator, kind: []const u8, entries: []const EntryInfo) !?[]const u8 {
        var pool = entries;
        var matched_buf = std.ArrayList(EntryInfo).empty;
        defer matched_buf.deinit(allocator);
        var moved = false;
        if (self.opts.package_path.len > 0 and !self.opts.skip_path_check) {
            for (entries) |e| {
                if (self.packagePathMatches(allocator, e.name)) try matched_buf.append(allocator, e);
            }
            if (matched_buf.items.len > 0) {
                pool = matched_buf.items;
            } else {
                moved = true;
            }
        }

        var exec_files = std.ArrayList(EntryInfo).empty;
        defer exec_files.deinit(allocator);
        for (pool) |e| {
            if (e.mode & 0o111 != 0) try exec_files.append(allocator, e);
        }

        var candidates = pool;
        if (exec_files.items.len > 0) {
            std.log.debug("Filtering {s} candidates to {d} executable file(s)", .{ kind, exec_files.items.len });
            candidates = exec_files.items;
        } else {
            std.log.debug("No executable files found in {s} archive, considering all files", .{kind});
        }

        if (candidates.len == 0) {
            std.log.err("no files found in {s} archive", .{kind});
            return null;
        }

        var filtered = candidates;
        var filtered_buf = std.ArrayList(EntryInfo).empty;
        defer filtered_buf.deinit(allocator);
        if (std.mem.indexOfScalar(u8, self.opts.name_pattern, '/')) |slash| {
            const file_pattern = self.opts.name_pattern[slash + 1 ..];
            for (candidates) |e| {
                if (globMatch(file_pattern, e.name) or globMatch(file_pattern, std.fs.path.basename(e.name))) {
                    try filtered_buf.append(allocator, e);
                }
            }
            if (filtered_buf.items.len == 0) {
                std.log.err("no files in archive matching pattern \"{s}\"", .{file_pattern});
                return error.NoFilesMatchingPattern;
            }
            // NOTE: filtered_buf outlives the block; keep it in function scope
            // so `filtered` never points into freed memory.
            filtered = filtered_buf.items;
        }

        if (moved) return try self.selectMovedFile(allocator, filtered);

        var asset_list = std.ArrayList(Asset).empty;
        defer asset_list.deinit(allocator);
        for (filtered) |e| try asset_list.append(allocator, .{ .name = e.name });

        const picked = try self.filterAssets(allocator, self.repo_name, asset_list.items);
        return picked.name;
    }

    /// selectMovedFile replaces a stored package path that is no longer in the
    /// archive. Candidates are not scored: that could silently replace the
    /// installed binary with another program matching the repo name better.
    fn selectMovedFile(self: *Filter, allocator: std.mem.Allocator, candidates: []const EntryInfo) ![]const u8 {
        const package_path = self.opts.package_path;
        std.log.warn("{s} is no longer in the archive", .{package_path});
        if (candidates.len == 1) {
            std.log.info("Using {s}, the only candidate", .{candidates[0].name});
            return candidates[0].name;
        }

        var names = try allocator.alloc([]const u8, candidates.len);
        defer allocator.free(names);
        for (candidates, 0..) |e, i| names[i] = e.name;
        std.mem.sort([]const u8, names, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        const default_idx = try defaultMovedIndex(allocator, package_path, self.opts.preferred_version, self.opts.current_version, names);
        const choice = options_mod.selectWithDefault("Select the file to use from now on:", names, default_idx) catch |err| {
            const joined = try std.mem.join(allocator, ", ", names);
            std.log.err("{s} is no longer in the archive and no other file was selected from [{s}]: {s}", .{ package_path, joined, @errorName(err) });
            return err;
        };
        return choice;
    }

    /// Returns the index of the sole candidate whose sanitized basename matches
    /// the previously installed entry, or null when the default is ambiguous.
    fn defaultMovedIndex(allocator: std.mem.Allocator, package_path: []const u8, preferred_version: []const u8, current_version: []const u8, names: []const []const u8) !?usize {
        const base = try sanitizeName(allocator, std.fs.path.basename(package_path), preferred_version);
        defer allocator.free(base);
        var same_name: usize = 0;
        var default_idx: ?usize = null;
        for (names, 0..) |name, i| {
            const candidate_base = try sanitizeName(allocator, std.fs.path.basename(name), current_version);
            defer allocator.free(candidate_base);
            if (std.mem.eql(u8, candidate_base, base)) {
                same_name += 1;
                default_idx = i;
            }
        }
        return if (same_name == 1) default_idx else null;
    }

    fn packagePathMatches(self: *Filter, allocator: std.mem.Allocator, entry_name: []const u8) bool {
        if (std.mem.eql(u8, entry_name, self.opts.package_path)) return true;
        const a = sanitizeName(allocator, entry_name, self.opts.current_version) catch return false;
        defer allocator.free(a);
        const b = sanitizeName(allocator, self.opts.package_path, self.opts.preferred_version) catch return false;
        defer allocator.free(b);
        return std.mem.eql(u8, a, b);
    }
};

const max_processed_bytes = 2 * 1024 * 1024 * 1024; // 2GB decompressed

/// Destination buffer for zip entry decompression in flate direct mode. Must
/// be at least flate.history_len + the preserved window so the writer's
/// defaultRebase (drain) can always satisfy the flate writer requests.
const zip_dest_buffer_size = 256 * 1024;

/// Extracts a zip archive, mirroring std.zip.extract but avoiding the 0.15.2
/// flate "reached unreachable code" panic: deflate entries are decompressed
/// in flate direct mode straight into the destination writer, which has a
/// working (drain/grow) rebase. std.zip's fixed max_window_len internal
/// buffer instead panics on deflate streams containing stored blocks.
fn extractZipToDir(allocator: std.mem.Allocator, stream: *std.fs.File.Reader, dest: std.fs.Dir) !void {
    const dest_buf = try allocator.alloc(u8, zip_dest_buffer_size);
    defer allocator.free(dest_buf);
    var iter = try std.zip.Iterator.init(stream);

    var filename_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (try iter.next()) |entry| {
        try extractZipEntry(stream, entry, &filename_buf, dest, dest_buf);
    }
}

fn extractZipEntry(stream: *std.fs.File.Reader, entry: std.zip.Iterator.Entry, filename_buf: []u8, dest: std.fs.Dir, dest_buf: []u8) !void {
    if (filename_buf.len < entry.filename_len) return error.ZipInsufficientBuffer;
    switch (entry.compression_method) {
        .store, .deflate => {},
        else => return error.UnsupportedCompressionMethod,
    }

    // Read the filename from the central directory record.
    try stream.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
    stream.interface.readSliceAll(filename_buf[0..entry.filename_len]) catch |err| switch (err) {
        error.ReadFailed => return stream.err.?,
        error.EndOfStream => return error.EndOfStream,
    };

    // Read the local file header to locate the compressed data.
    try stream.seekTo(entry.file_offset);
    const local = stream.interface.takeStruct(std.zip.LocalFileHeader, .little) catch |err| switch (err) {
        error.ReadFailed => return stream.err.?,
        error.EndOfStream => return error.EndOfStream,
    };
    if (!std.mem.eql(u8, &local.signature, &std.zip.local_file_header_sig)) return error.ZipInvalid;

    const data_offset = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + local.filename_len + local.extra_len;
    try stream.seekTo(data_offset);

    var filename = filename_buf[0..entry.filename_len];
    std.mem.replaceScalar(u8, filename, '\\', '/');
    if (isBadZipFilename(filename)) return error.ZipBadFilename;

    // Entries ending in '/' are directories.
    if (filename[filename.len - 1] == '/') {
        if (entry.uncompressed_size != 0) return error.ZipBadDirectorySize;
        try dest.makePath(filename[0 .. filename.len - 1]);
        return;
    }

    const out_file = blk: {
        if (std.fs.path.dirname(filename)) |dirname| {
            var parent_dir = try dest.makeOpenPath(dirname, .{});
            defer parent_dir.close();
            break :blk try parent_dir.createFile(std.fs.path.basename(filename), .{ .exclusive = true });
        }
        break :blk try dest.createFile(filename, .{ .exclusive = true });
    };
    defer out_file.close();
    var file_writer = out_file.writer(dest_buf);

    switch (entry.compression_method) {
        .store => {
            stream.interface.streamExact64(&file_writer.interface, entry.uncompressed_size) catch |err| switch (err) {
                error.ReadFailed => return stream.err.?,
                error.WriteFailed => return file_writer.err.?,
                error.EndOfStream => return error.ZipDecompressTruncated,
            };
        },
        .deflate => {
            // Direct mode (empty flate buffer): output streams straight into
            // the destination writer, whose defaultRebase drains to disk when
            // the buffer fills. The stdlib's indirect path panics (unreachable
            // rebase) on deflate streams with stored blocks.
            var decompress: std.compress.flate.Decompress = .init(&stream.interface, .raw, &.{});
            decompress.reader.streamExact64(&file_writer.interface, entry.uncompressed_size) catch |err| switch (err) {
                error.ReadFailed => return stream.err.?,
                error.WriteFailed => return file_writer.err orelse decompress.err.?,
                error.EndOfStream => return error.ZipDecompressTruncated,
            };
        },
        else => unreachable,
    }
    try file_writer.end();
}

fn isBadZipFilename(filename: []const u8) bool {
    if (filename.len == 0 or filename[0] == '/') return true;
    var it = std.mem.splitScalar(u8, filename, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return true;
    }
    return false;
}

fn collectZipEntries(allocator: std.mem.Allocator, dir: []const u8, prefix: []const u8, out: *std.ArrayList(EntryInfo)) !void {
    var d = try std.fs.cwd().openDir(dir, .{ .iterate = true });
    defer d.close();
    var it = d.iterate();
    while (try it.next()) |entry| {
        const rel = if (prefix.len == 0) try allocator.dupe(u8, entry.name) else try std.fs.path.join(allocator, &[_][]const u8{ prefix, entry.name });
        defer allocator.free(rel);
        if (entry.kind == .directory) {
            const sub = try std.fs.path.join(allocator, &[_][]const u8{ dir, entry.name });
            defer allocator.free(sub);
            try collectZipEntries(allocator, sub, rel, out);
        } else {
            var mode: u32 = 0;
            if (d.statFile(entry.name)) |stat| {
                mode = @intCast(stat.mode & 0o777);
            } else |_| {}
            try out.append(allocator, .{ .name = try allocator.dupe(u8, rel), .mode = mode });
        }
    }
}

// ---------------------------------------------------------------------------
// selectCandidate / defaultIndex
// ---------------------------------------------------------------------------

fn selectCandidate(allocator: std.mem.Allocator, matches: []FilteredAsset, all_assets: []FilteredAsset, preferred: []const u8, version: []const u8) !FilteredAsset {
    if (matches.len == 0) {
        std.log.err("Could not find any compatible files", .{});
        return error.NoCompatibleFiles;
    }
    if (matches.len == 1) return matches[0];

    const shown = try shownOptions(allocator, matches, preferred, version);
    defer allocator.free(shown.items);

    var opts = std.ArrayList([]const u8).empty;
    defer opts.deinit(allocator);
    for (shown.items) |m| try opts.append(allocator, m.name);
    if (all_assets.len > matches.len) {
        try opts.append(allocator, "Show all");
    }

    const msg = try std.fmt.allocPrint(allocator, "Showing {d} assets out of {d}. Select an option ", .{ matches.len, all_assets.len });
    defer allocator.free(msg);

    const choice = try options_mod.selectWithDefault(msg, opts.items, shown.default_index);
    if (std.mem.eql(u8, choice, "Show all")) {
        const all_shown = try shownOptions(allocator, all_assets, preferred, version);
        defer allocator.free(all_shown.items);
        var all_opts = std.ArrayList([]const u8).empty;
        defer all_opts.deinit(allocator);
        for (all_shown.items) |m| try all_opts.append(allocator, m.name);
        const choice2 = try options_mod.selectWithDefault("Select from all available assets:", all_opts.items, all_shown.default_index);
        for (all_assets) |a| {
            if (std.mem.eql(u8, a.name, choice2)) return a;
        }
        return error.InvalidChoice;
    }
    for (matches) |m| {
        if (std.mem.eql(u8, m.name, choice)) return m;
    }
    return error.InvalidChoice;
}

/// The picker's option list, sorted by name exactly as it is displayed, plus the
/// index of the artefact to offer as the default.
///
/// The default index MUST be computed against that same sorted list. Computing
/// it against the unsorted candidates instead — as this used to — points the
/// "(default)" marker at whichever artefact happens to land on that position
/// after sorting, and GitHub returns assets in upload order rather than
/// alphabetically, so pressing Enter could install an artefact the user never
/// meant to pick.
const ShownOptions = struct {
    items: []FilteredAsset,
    default_index: ?usize,
};

fn shownOptions(allocator: std.mem.Allocator, matches: []FilteredAsset, preferred: []const u8, version: []const u8) !ShownOptions {
    const items = try displaySorted(allocator, matches);
    return .{ .items = items, .default_index = defaultIndex(items, preferred, version) };
}

fn defaultIndex(opts: []FilteredAsset, preferred: []const u8, version: []const u8) ?usize {
    if (preferred.len == 0) return null;
    for (opts, 0..) |fa, i| {
        const sn = sanitizeName(std.heap.page_allocator, fa.name, version) catch continue;
        if (std.mem.eql(u8, sn, preferred)) return i;
    }
    return null;
}

fn displaySorted(allocator: std.mem.Allocator, items: []FilteredAsset) ![]FilteredAsset {
    const out = try allocator.dupe(FilteredAsset, items);
    std.mem.sort(FilteredAsset, out, {}, struct {
        fn lessThan(_: void, a: FilteredAsset, b: FilteredAsset) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    return out;
}

// ---------------------------------------------------------------------------
// SanitizeName
// ---------------------------------------------------------------------------

const Rep = struct { from: []const u8, to: []const u8 };
const ScoreKey = struct { key: []const u8, score: i32 };

/// SanitizeName removes irrelevant information (os/arch/version tokens) from a
/// file name, mirroring assets.SanitizeName (including its replacement order).
pub fn sanitizeName(allocator: std.mem.Allocator, name: []const u8, version: []const u8) ![]const u8 {
    var buf: [1024]u8 = undefined;
    const n = @min(name.len, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], name[0..n]);

    var reps = std.ArrayList(Rep).empty;
    defer reps.deinit(allocator);

    var first_pass = true;
    for (utils.getGoOS()) |os| {
        for (utils.getGoArch()) |arch| {
            var from_buf: [256]u8 = undefined;
            const joined = std.fmt.bufPrint(&from_buf, "{s}{s}", .{ os, arch }) catch return error.NameTooLong;
            try addRep(&reps, allocator, "_", joined);
            try addRep(&reps, allocator, "-", joined);
            try addRep(&reps, allocator, ".", joined);
            if (first_pass) {
                try addRep(&reps, allocator, "_", arch);
                try addRep(&reps, allocator, "-", arch);
                try addRep(&reps, allocator, ".", arch);
            }
        }
        try addRep(&reps, allocator, "_", os);
        try addRep(&reps, allocator, "-", os);
        try addRep(&reps, allocator, ".", os);
        first_pass = false;
    }

    try addRep(&reps, allocator, "_", version);
    try addRep(&reps, allocator, "_", utils.stripPrefix(version, "v") orelse version);
    try addRep(&reps, allocator, "-", version);
    try addRep(&reps, allocator, "-", utils.stripPrefix(version, "v") orelse version);

    // strings.NewReplacer semantics: scan left to right, first match wins,
    // replacements do not overlap.
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    defer {
        // The replacement strings are owned; free them (no-op on arenas).
        for (reps.items) |r| allocator.free(r.from);
    }
    var i: usize = 0;
    while (i < lower.len) {
        var matched = false;
        for (reps.items) |r| {
            if (r.from.len > 0 and std.mem.startsWith(u8, lower[i..], r.from)) {
                try out.appendSlice(allocator, r.to);
                i += r.from.len;
                matched = true;
                break;
            }
        }
        if (!matched) {
            try out.append(allocator, lower[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn addRep(reps: *std.ArrayList(Rep), allocator: std.mem.Allocator, prefix: []const u8, token: []const u8) !void {
    if (token.len == 0) return;
    const from = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, token });
    try reps.append(allocator, .{ .from = from, .to = "" });
}

// ---------------------------------------------------------------------------
// Extension / glob helpers
// ---------------------------------------------------------------------------

const non_binary_exts = [_][]const u8{ "txt", "sha256", "sha512", "sha1", "md5", "b3", "sum", "sig", "pem", "json", "yaml", "yml", "sbom", "msi", "deb", "rpm", "asc" };
const allowed_exts = [_][]const u8{ "gz", "zip", "xz", "tar", "bz2", "exe" };

pub fn isSupportedExt(filename: []const u8) bool {
    const ext = std.fs.path.extension(filename);
    if (ext.len <= 1) return true; // empty extension is allowed
    var buf: [64]u8 = undefined;
    const n = @min(ext.len - 1, buf.len);
    const lower = std.ascii.lowerString(buf[0..n], ext[1 .. 1 + n]);

    for (non_binary_exts) |e| {
        if (std.mem.eql(u8, lower, e)) return false;
    }
    for (allowed_exts) |e| {
        if (std.mem.eql(u8, lower, e)) return true;
    }
    // Unknown extension: treated like filetype.GetType returning Unknown, which is allowed.
    return true;
}

const FileType = enum { none, gz, xz, bz2, tar, zip };

/// Rejects non-executable payloads such as HTML error pages before they can
/// replace a working binary (upstream #327).
pub fn checkExecutable(name: []const u8, data: []const u8) !void {
    if (data.len >= 2 and data[0] == '#' and data[1] == '!') return;

    var ext_buf: [16]u8 = undefined;
    const ext = lowerExt(name, &ext_buf);
    if (std.mem.eql(u8, ext, ".cmd") or std.mem.eql(u8, ext, ".bat") or std.mem.eql(u8, ext, ".ps1")) return;

    if (data.len >= 4) {
        const magic = data[0..4];
        if (std.mem.eql(u8, magic, "\x7fELF") or std.mem.startsWith(u8, data, "MZ")) return;
        const be = std.mem.readInt(u32, magic[0..4], .big);
        const le = std.mem.readInt(u32, magic[0..4], .little);
        for ([_]u32{ 0xfeedface, 0xfeedfacf, 0xcafebabe, 0xbebafeca, 0xcffaedfe, 0xcefaedfe }) |m| {
            if (be == m or le == m) return;
        }
        if (std.mem.eql(u8, ext, ".jar") and std.mem.eql(u8, magic, "PK\x03\x04")) return;
    }

    std.log.warn("{s} is not an executable file", .{name});
    return error.NotExecutable;
}

fn lowerExt(name: []const u8, buf: *[16]u8) []const u8 {
    const ext = std.fs.path.extension(name);
    const n = @min(ext.len, buf.len);
    return std.ascii.lowerString(buf[0..n], ext[0..n]);
}

test "assets: checkExecutable accepts PE, ELF, shebang and rejects HTML" {
    try checkExecutable("ub.exe", "MZ\x90\x00\x03\x00\x00\x00");
    try checkExecutable("tool", "\x7fELF\x02\x01\x01\x00");
    try checkExecutable("tool", "#!/bin/sh\necho hi\n");
    try checkExecutable("tool.cmd", "@echo off\r\n");
    try std.testing.expectError(error.NotExecutable, checkExecutable("tool", "<html>Not Found</html>"));
}

fn sniffType(data: []const u8) FileType {
    if (data.len >= 2 and data[0] == 0x1f and data[1] == 0x8b) return .gz;
    if (data.len >= 6 and std.mem.eql(u8, data[0..6], &.{ 0xfd, '7', 'z', 'X', 'Z', 0x00 })) return .xz;
    if (data.len >= 3 and data[0] == 'B' and data[1] == 'Z' and data[2] == 'h') return .bz2;
    if (data.len >= 4 and data[0] == 'P' and data[1] == 'K' and data[2] == 0x03 and data[3] == 0x04) return .zip;
    if (data.len >= 262 and std.mem.indexOf(u8, data[257..262], "ustar") != null) return .tar;
    if (data.len >= 265 and std.mem.indexOf(u8, data[257..265], "ustar") != null) return .tar;
    return .none;
}

/// Minimal Go filepath.Match-compatible glob: supports *, ? and [class].
pub fn globMatch(pattern: []const u8, name: []const u8) bool {
    return globMatchInner(pattern, name);
}

fn globMatchInner(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    while (p < pattern.len) {
        switch (pattern[p]) {
            '*' => {
                // collapse consecutive stars
                while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
                if (p == pattern.len) return true;
                var i = n;
                while (i <= name.len) : (i += 1) {
                    if (globMatchInner(pattern[p..], name[i..])) return true;
                }
                return false;
            },
            '?' => {
                if (n >= name.len) return false;
                p += 1;
                n += 1;
            },
            '[' => {
                if (n >= name.len) return false;
                const matched = matchClass(pattern, p, name[n]) catch return false;
                if (!matched) return false;
                p = matchClassEnd(pattern, p);
                n += 1;
            },
            else => {
                if (n >= name.len or pattern[p] != name[n]) return false;
                p += 1;
                n += 1;
            },
        }
    }
    return n == name.len;
}

fn matchClass(pattern: []const u8, start: usize, c: u8) !bool {
    var i = start + 1;
    var negate = false;
    if (i < pattern.len and (pattern[i] == '^' or pattern[i] == '!')) {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pattern.len and pattern[i] != ']') {
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            if (c >= pattern[i] and c <= pattern[i + 2]) matched = true;
            i += 3;
        } else {
            if (pattern[i] == c) matched = true;
            i += 1;
        }
        first = false;
    }
    if (first) return error.InvalidPattern;
    return if (negate) !matched else matched;
}

fn matchClassEnd(pattern: []const u8, start: usize) usize {
    var i = start + 1;
    if (i < pattern.len and (pattern[i] == '^' or pattern[i] == '!')) i += 1;
    while (i < pattern.len and pattern[i] != ']') : (i += 1) {}
    return @min(i + 1, pattern.len);
}

const testing = std.testing;

test "assets: sanitizeName strips arch tokens (platform-independent)" {
    const allocator = testing.allocator;
    const arch = utils.getArchKeywords()[0];
    const name = try std.fmt.allocPrint(allocator, "bin_{s}", .{arch});
    defer allocator.free(name);
    const out = try sanitizeName(allocator, name, "v0.0.1");
    defer allocator.free(out);
    try testing.expectEqualStrings("bin", out);
}

test "assets: sanitizeName keeps extensions" {
    const allocator = testing.allocator;
    const name = try std.fmt.allocPrint(allocator, "launchpad-{s}.exe", .{utils.getArchKeywords()[0]});
    defer allocator.free(name);
    const out = try sanitizeName(allocator, name, "v1.0.0");
    defer allocator.free(out);
    try testing.expectEqualStrings("launchpad.exe", out);
}

test "assets: sanitizeName strips version with and without v" {
    const allocator = testing.allocator;
    const name = try std.fmt.allocPrint(allocator, "mytool-v1.2.3-{s}", .{utils.getArchKeywords()[0]});
    defer allocator.free(name);
    const out = try sanitizeName(allocator, name, "v1.2.3");
    defer allocator.free(out);
    try testing.expectEqualStrings("mytool", out);
}

test "assets: sanitizeName is platform-scoped like the reference" {
    const allocator = testing.allocator;
    // On a Windows build the "linux" keyword is not in the OS list, so the
    // "-linux" token survives — exactly like the Go implementation.
    const builtin = @import("builtin");
    const name = try std.fmt.allocPrint(allocator, "tool-linux-{s}", .{utils.getArchKeywords()[0]});
    defer allocator.free(name);
    const out = try sanitizeName(allocator, name, "v1.0.0");
    defer allocator.free(out);
    if (builtin.os.tag == .windows) {
        try testing.expectEqualStrings("tool-linux", out);
    } else {
        try testing.expectEqualStrings("tool", out);
    }
}

test "assets: isSupportedExt rejects checksum and text files" {
    try testing.expect(!isSupportedExt("foo.sha256"));
    try testing.expect(!isSupportedExt("foo.txt"));
    try testing.expect(!isSupportedExt("foo.sig"));
    try testing.expect(!isSupportedExt("foo.deb"));
}

test "assets: isSupportedExt allows archives and unknown extensions" {
    try testing.expect(isSupportedExt("foo.tar.gz"));
    try testing.expect(isSupportedExt("foo.zip"));
    try testing.expect(isSupportedExt("foo.exe"));
    try testing.expect(isSupportedExt("foo.zst"));
    try testing.expect(isSupportedExt("noext"));
}

// A repo that stopped publishing Windows builds (tw93/Mole) used to be offered
// on Windows because "darwin" contains the Windows keyword "win"; the darwin
// artefact was then downloaded and installed. OS markers are now matched as
// whole tokens so a foreign-only release has no candidates.
test "assets: OS markers in asset names are matched as tokens" {
    const builtin = @import("builtin");
    switch (builtin.os.tag) {
        .windows => {
            try testing.expect(Filter.targetsOtherOs("status-darwin-amd64"));
            try testing.expect(Filter.targetsOtherOs("status-linux-amd64.tar.gz"));
            try testing.expect(!Filter.targetsOtherOs("status-windows-amd64.exe"));
            try testing.expect(!Filter.targetsOtherOs("status-win64.zip"));
            try testing.expect(!Filter.targetsOtherOs("status-amd64.exe"));
        },
        .linux => {
            try testing.expect(Filter.targetsOtherOs("status-darwin-amd64"));
            try testing.expect(Filter.targetsOtherOs("status-windows-amd64.exe"));
            try testing.expect(!Filter.targetsOtherOs("status-linux-amd64.tar.gz"));
            try testing.expect(!Filter.targetsOtherOs("status-amd64.tar.gz"));
        },
        .macos => {
            try testing.expect(Filter.targetsOtherOs("status-windows-amd64.exe"));
            try testing.expect(Filter.targetsOtherOs("status-linux-amd64.tar.gz"));
            try testing.expect(!Filter.targetsOtherOs("status-darwin-amd64"));
            try testing.expect(!Filter.targetsOtherOs("status-macos-arm64"));
        },
        else => {},
    }
}

// Sniffnet v1.6.0 ships only .msi for Windows (excluded as an installer) and
// "Sniffnet_LinuxAppImage_amd64.AppImage"; the glued "LinuxAppImage" token
// used to slip past the OS guard and get installed on Windows as an ELF.
test "assets: compound OS words and OS-specific extensions are rejected" {
    const builtin = @import("builtin");
    switch (builtin.os.tag) {
        .windows => {
            try testing.expect(Filter.targetsOtherOs("Sniffnet_LinuxAppImage_amd64.AppImage"));
            try testing.expect(Filter.targetsOtherOs("sniffnet_linuxappimage_amd64.appimage"));
            try testing.expect(Filter.targetsOtherOs("Sniffnet_macOS_AppleSilicon.dmg"));
            try testing.expect(Filter.targetsOtherOs("tool_LinuxAmd64.zip"));
            try testing.expect(!Filter.targetsOtherOs("status-windows-amd64.exe"));
            try testing.expect(!Filter.targetsOtherOs("tool_machine.zip"));
        },
        .linux => {
            try testing.expect(!Filter.targetsOtherOs("Sniffnet_LinuxAppImage_amd64.AppImage"));
            try testing.expect(!Filter.targetsOtherOs("sniffnet_linuxappimage_amd64.appimage"));
            try testing.expect(Filter.targetsOtherOs("Sniffnet_macOS_AppleSilicon.dmg"));
            try testing.expect(Filter.targetsOtherOs("status-windows-amd64.exe"));
        },
        .macos => {
            try testing.expect(Filter.targetsOtherOs("Sniffnet_LinuxAppImage_amd64.AppImage"));
            try testing.expect(Filter.targetsOtherOs("sniffnet_linuxappimage_amd64.appimage"));
            try testing.expect(!Filter.targetsOtherOs("Sniffnet_macOS_AppleSilicon.dmg"));
        },
        else => {},
    }
}

test "assets: a release that stopped shipping this OS has no candidates" {
    const allocator = testing.allocator;
    const as = [_]Asset{
        .{ .name = "analyze-darwin-amd64" },
        .{ .name = "analyze-darwin-arm64" },
        .{ .name = "binaries-darwin-amd64.tar.gz" },
        .{ .name = "binaries-darwin-arm64.tar.gz" },
        .{ .name = "status-darwin-amd64" },
        .{ .name = "status-darwin-arm64" },
        .{ .name = "SHA256SUMS" },
    };
    const matches = try Filter.scoreAssets(allocator, "tw93/Mole", &as);
    defer allocator.free(matches);

    const builtin = @import("builtin");
    if (builtin.os.tag == .macos) {
        try testing.expect(matches.len > 0);
    } else {
        try testing.expectEqual(@as(usize, 0), matches.len);
    }
}

test "assets: globMatch handles star and question" {
    try testing.expect(globMatch("gh_*_linux_amd64.tar.gz", "gh_2.40.0_linux_amd64.tar.gz"));
    try testing.expect(globMatch("gh-?.40.0-*", "gh-2.40.0-linux"));
    try testing.expect(!globMatch("gh_*_windows.zip", "gh_2.40.0_linux_amd64.tar.gz"));
}

// The default index has to be computed against the option list as it is
// displayed (sorted by name). GitHub returns assets in upload order, so an index
// into the unsorted candidates points at a different artefact once the list is
// sorted: pressing Enter on "(default)" then installs an artefact the user never
// meant to pick, which is how a config ends up pinned to the wrong one.
test "assets: the picker default points at the preferred artefact in the displayed order" {
    const allocator = testing.allocator;
    const version = "4.47";

    // Upload order: the preferred artefact (the one recorded in the config) comes
    // first here, and lands in the middle of the sorted option list.
    var matches = [_]FilteredAsset{
        .{ .repo_name = "seaweedfs/seaweedfs", .name = "windows_amd64.zip", .display_name = "windows_amd64.zip", .url = "https://example.invalid/windows_amd64.zip", .extra_headers = &.{}, .score = 30 },
        .{ .repo_name = "seaweedfs/seaweedfs", .name = "aaa_windows_amd64.zip", .display_name = "aaa_windows_amd64.zip", .url = "https://example.invalid/aaa_windows_amd64.zip", .extra_headers = &.{}, .score = 30 },
        .{ .repo_name = "seaweedfs/seaweedfs", .name = "zzz_windows_amd64.zip", .display_name = "zzz_windows_amd64.zip", .url = "https://example.invalid/zzz_windows_amd64.zip", .extra_headers = &.{}, .score = 30 },
    };
    const preferred = try sanitizeName(allocator, "windows_amd64.zip", version);
    defer allocator.free(preferred);

    const shown = try shownOptions(allocator, &matches, preferred, version);
    defer allocator.free(shown.items);

    try testing.expectEqual(@as(usize, 3), shown.items.len);
    try testing.expectEqualStrings("aaa_windows_amd64.zip", shown.items[0].name);
    try testing.expectEqualStrings("windows_amd64.zip", shown.items[1].name);

    // The default must name the preferred artefact — not options[0], which is
    // what the index computed on the unsorted candidates used to select.
    const index = shown.default_index orelse return error.MissingDefault;
    try testing.expect(index < shown.items.len);
    try testing.expectEqualStrings("windows_amd64.zip", shown.items[index].name);

    // Self-check that this fixture can tell the two behaviours apart: the index
    // derived from the upload-ordered candidates (the old behaviour) really does
    // name a different artefact, so the assertion above cannot pass by accident
    // if the default ever goes back to being computed on them.
    const unsorted_index = defaultIndex(&matches, preferred, version) orelse return error.MissingDefault;
    try testing.expectEqual(@as(usize, 0), unsorted_index);
    try testing.expect(!std.mem.eql(u8, shown.items[unsorted_index].name, "windows_amd64.zip"));
}

// A .jar is a zip archive by magic, but it is an executable unit on its own
// (java -jar), so it has to be kept intact rather than unpacked. The reference
// fixed the same bug (marcosnils/bin#197).
test "assets: a .jar asset is kept intact instead of unpacked as a zip" {
    const allocator = testing.allocator;
    // Sniffs as a zip, but is not a parsable archive: unpacking it would fail.
    const jar = "PK\x03\x04" ++ "not really an archive";
    const opts = FilterOpts{};
    var f = Filter.init(&opts);
    f.name = "server.JAR";

    const out = try f.processBytes(allocator, jar);
    try testing.expectEqualStrings(jar, out.data);
    try testing.expectEqualStrings("server.JAR", out.name);
}

// A bare compressed binary — an asset that is nothing but a compressed
// executable, rather than an archive — is named after the asset with the
// compression extension dropped. bzip2 and xz streams carry no file name at
// all, and releases gzip streams without a header name, so the asset name is
// the only source; without this, `bin install .../restic.xz` lands in the bin
// directory as "restic.xz" instead of "restic" (marcosnils/bin#160, fixed
// upstream by #308 — behaviour our port was missing).
//
// The three payloads below are the bytes of "restic binary", compressed with
// gzip (written without a header name), xz and bzip2 respectively.

const restic_gz = [_]u8{ 31, 139, 8, 0, 0, 0, 0, 0, 2, 10, 43, 74, 45, 46, 201, 76, 86, 72, 202, 204, 75, 44, 170, 4, 0, 216, 100, 116, 235, 13, 0, 0, 0 };
const restic_xz = [_]u8{ 253, 55, 122, 88, 90, 0, 0, 4, 230, 214, 180, 70, 2, 0, 33, 1, 22, 0, 0, 0, 116, 47, 229, 163, 1, 0, 12, 114, 101, 115, 116, 105, 99, 32, 98, 105, 110, 97, 114, 121, 0, 0, 0, 0, 66, 239, 118, 192, 237, 71, 78, 43, 0, 1, 37, 13, 113, 25, 196, 182, 31, 182, 243, 125, 1, 0, 0, 0, 0, 4, 89, 90 };
const restic_bz2 = [_]u8{ 66, 90, 104, 57, 49, 65, 89, 38, 83, 89, 24, 11, 14, 155, 0, 0, 4, 17, 128, 64, 0, 58, 33, 28, 32, 32, 0, 49, 0, 211, 77, 4, 13, 13, 52, 12, 156, 40, 142, 213, 199, 197, 220, 145, 78, 20, 36, 6, 2, 195, 166, 192 };

fn expectBareCompressedName(asset: []const u8, data: []const u8) !void {
    const allocator = testing.allocator;
    const opts = FilterOpts{};
    var f = Filter.init(&opts);
    f.name = asset;

    const out = try f.processBytes(allocator, data);
    defer allocator.free(out.data);

    // The name is asserted before sanitization: sanitizeName is
    // platform-scoped (see the test above), so only a Linux host would reduce
    // this to "restic".
    try testing.expectEqualStrings("restic_0.15.1_linux_amd64", out.name);
    try testing.expectEqualStrings("restic binary", out.data);
}

test "assets: a bare .gz binary is named after the asset" {
    try expectBareCompressedName("restic_0.15.1_linux_amd64.gz", &restic_gz);
}

test "assets: a bare .xz binary is named after the asset" {
    try expectBareCompressedName("restic_0.15.1_linux_amd64.xz", &restic_xz);
}

test "assets: a bare .bz2 binary is named after the asset" {
    // bzip2 is a shell-out here (std.compress has no bzip2 in 0.15.2), so this
    // case is skipped where no bzip2 binary can be run.
    if (!bzip2Available()) return error.SkipZigTest;
    try expectBareCompressedName("restic_0.15.1_linux_amd64.bz2", &restic_bz2);
}

fn bzip2Available() bool {
    const result = std.process.Child.run(.{
        .allocator = testing.allocator,
        .argv = &[_][]const u8{ "bzip2", "--version" },
    }) catch return false;
    testing.allocator.free(result.stdout);
    testing.allocator.free(result.stderr);
    // Anything that actually ran counts, including an applet that rejects the
    // flag (BusyBox exits non-zero for --version).
    return result.term == .Exited;
}

// Upstream #333: a gzip stream can carry its own file name in the header. Use
// that name (without any directory part) instead of deriving one from the asset.
const restic_gz_named = [_]u8{ 31, 139, 8, 8, 0, 0, 0, 0, 0, 3 } ++ "restic_0.15.1_linux_amd64" ++ [_]u8{0} ++ restic_gz[10..].*;
const restic_gz_path = [_]u8{ 31, 139, 8, 8, 0, 0, 0, 0, 0, 3 } ++ "../restic_0.15.1_linux_amd64" ++ [_]u8{0} ++ restic_gz[10..].*;

test "assets: a bare .gz binary uses the gzip header name" {
    try expectBareCompressedName("restic.gz", restic_gz_named);
    try expectBareCompressedName("restic_path.gz", restic_gz_path);
}

// Upstream #336: when the stored package path disappears from a new release's
// archive, pick another file only unambiguously; never silently substitute a
// different program because it matches the repo name better.
test "assets: a moved archive path picks the only remaining candidate" {
    const allocator = testing.allocator;
    var opts = FilterOpts{ .package_path = "beta", .current_version = "v2.0.0" };
    var f = Filter.init(&opts);
    const entries = [_]EntryInfo{.{ .name = "bin/renamed", .mode = 0o755 }};
    const chosen = try f.selectArchiveEntry(allocator, "tar", &entries);
    try testing.expectEqualStrings("bin/renamed", chosen.?);
}

test "assets: a moved archive path has a default only for a unique same name" {
    const allocator = testing.allocator;
    const names = [_][]const u8{ "bin/alpha", "bin/beta" };
    const idx = try Filter.defaultMovedIndex(allocator, "beta", "v1.0.0", "v2.0.0", &names);
    try testing.expectEqual(@as(?usize, 1), idx);

    // Ambiguous same-name candidates: no default.
    const ambiguous = [_][]const u8{ "a/beta", "b/beta" };
    try testing.expectEqual(@as(?usize, null), try Filter.defaultMovedIndex(allocator, "beta", "v1.0.0", "v2.0.0", &ambiguous));

    // bin/alpha matches the repo name better, but it is not the installed file.
    const no_match = [_][]const u8{ "bin/alpha", "bin/other" };
    try testing.expectEqual(@as(?usize, null), try Filter.defaultMovedIndex(allocator, "beta", "v1.0.0", "v2.0.0", &no_match));
}
