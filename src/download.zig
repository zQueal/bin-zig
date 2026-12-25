const std = @import("std");
const http_util = @import("http_util.zig");
const timeout = @import("timeout.zig");

pub const DownloadOptions = struct {
    threads: u32 = 4,
    min_parallel_size: u64 = 5 * 1024 * 1024, // 5MB
    /// Provider-specific headers (auth tokens, etc.) used by every request.
    extra_headers: []const std.http.Header = &.{},
    /// Chunk progress redraws the terminal; disable it when several binaries
    /// transfer at once so their progress lines cannot interleave.
    show_progress: bool = true,
};

const Context = struct {
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    url: []const u8,
    file: std.fs.File,
    start: u64,
    end: u64,
    id: u32,
    extra_headers: []const std.http.Header,
    range_buf: [128]u8 = undefined,
    progress: *std.atomic.Value(u32),
    failed: *std.atomic.Value(bool),
    fallback: *std.atomic.Value(bool),
    /// The attempt-wide watchdog: chunk reads keep it alive so a long but
    /// moving transfer is not mistaken for an idle one by download()'s retry
    /// loop (see timeout.zig).
    outer_watch: *timeout.Watch,
};

const DownloadInfo = struct {
    final_url: []const u8,
    size: u64,
    supports_ranges: bool,
};

// ---------------------------------------------------------------------------
// Attempts
//
// Each attempt runs on its own thread so the caller can walk away from one that
// stalls: on platforms where the blocked read cannot be woken (Windows), waiting
// for it would hang `bin` forever, while abandoning it and retrying on a fresh
// connection keeps the command moving (see timeout.zig). The struct lives in the
// caller's arena and is never reused, because an abandoned attempt keeps writing
// into it.
// ---------------------------------------------------------------------------

const FileAttempt = struct {
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn entry(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, dest_path: []const u8, options: DownloadOptions, watch: *timeout.Watch, self: *FileAttempt) void {
        downloadOnce(allocator, client, url, dest_path, options, watch) catch |err| {
            self.err = err;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }
};

/// Downloads `url` into `dest_path`, retrying transfers that stop mid-flight
/// (see timeout.zig: the reference implementation has no transfer deadline at
/// all, so a peer that stops sending data hangs it forever).
pub fn download(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, dest_path: []const u8, options: DownloadOptions) !void {
    var label_buf: [512]u8 = undefined;
    const label = timeout.label(&label_buf, "downloading", url);
    var retrier = timeout.Retrier{ .label = label };
    while (true) {
        const attempt = try allocator.create(FileAttempt);
        attempt.* = .{};
        const watch = try allocator.create(timeout.Watch);
        watch.* = .{};
        watch.begin(label);
        // If spawn fails, the watch would stay registered with a label pointing
        // at this frame's stack buffer and later fire on a dead watch.
        errdefer watch.end();

        // The attempt may outlive this frame, so it allocates from a thread-safe
        // allocator and its buffers are never freed (process-lifetime memory,
        // like the arena the rest of the program uses).
        const thread = try std.Thread.spawn(.{}, FileAttempt.entry, .{
            std.heap.smp_allocator, client, url, dest_path, options, watch, attempt,
        });
        if (!timeout.waitForAttempt(watch, &attempt.done)) {
            watch.abandon();
            thread.detach();
            if (retrier.shouldRetry(error.Stalled)) continue;
            return error.Stalled;
        }
        thread.join();
        watch.end();

        if (attempt.err) |err| {
            if (retrier.shouldRetry(err)) continue;
            return err;
        }
        return;
    }
}

fn downloadOnce(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, dest_path: []const u8, options: DownloadOptions, watch: *timeout.Watch) !void {
    const info = fetchDownloadInfo(allocator, client, url, options.extra_headers, watch) catch |err| {
        std.log.err("Failed to fetch download info for '{s}': {}", .{ url, err });
        return err;
    };
    defer allocator.free(info.final_url);

    const file = std.fs.createFileAbsolute(dest_path, .{ .read = true }) catch |err| {
        std.log.err("Failed to create file at '{s}': {}", .{ dest_path, err });
        return err;
    };
    defer file.close();

    // GitHub's release CDN throttles large bursts from one IP. Admit at most two
    // chunked downloads (8 chunk connections) process-wide; others use a single
    // stream. Non-blocking, so an abandoned attempt can never deadlock later ones.
    const chunked = info.supports_ranges and info.size >= options.min_parallel_size and
        options.threads > 1 and acquireChunkSlots();
    var slot_held = chunked;
    defer if (slot_held) releaseChunkSlot();
    if (chunked) {
        try downloadParallel(allocator, client, info, file, watch, options, &slot_held);
    } else {
        try downloadStreaming(allocator, client, info.final_url, file, watch, options);
    }
}

const max_chunked_downloads: u32 = 2;
var active_chunks: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

fn acquireChunkSlots() bool {
    while (true) {
        const cur = active_chunks.load(.monotonic);
        if (cur >= max_chunked_downloads) return false;
        if (active_chunks.cmpxchgWeak(cur, cur + 1, .monotonic, .monotonic) == null) return true;
    }
}

fn releaseChunkSlot() void {
    while (true) {
        const cur = active_chunks.load(.monotonic);
        if (cur == 0) return;
        if (active_chunks.cmpxchgWeak(cur, cur - 1, .monotonic, .monotonic) == null) return;
    }
}

/// Downloads a URL fully into memory for the asset pipeline. Releases are still
/// buffered in memory for decompressing, but the transfer itself now goes to a
/// temporary file first: that activates the range-chunk downloader for larger
/// assets, so several binaries (and the chunks within one binary) transfer at
/// once. Retries, inactivity watchdogs and provider headers are unchanged.
pub fn downloadToMemory(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, options: DownloadOptions) ![]const u8 {
    const tmp_name = try std.fmt.allocPrint(allocator, ".bin_download_{d}_{d}", .{ std.time.nanoTimestamp(), temp_counter.fetchAdd(1, .monotonic) });
    const tmp_path = try std.fs.path.join(allocator, &[_][]const u8{ try tempDir(allocator), tmp_name });
    defer std.fs.cwd().deleteFile(tmp_path) catch {};

    try download(allocator, client, url, tmp_path, options);

    const file = try std.fs.openFileAbsolute(tmp_path, .{});
    defer file.close();
    const size = (try file.stat()).size;
    const data = try allocator.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
    _ = try file.readAll(data);
    return data;
}

var temp_counter: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

/// A genuinely absolute scratch directory: `bin` is often launched from a
/// directory it cannot write, and `std.fs.path.resolve` only canonicalizes
/// relative paths (it does not prepend the cwd).
fn tempDir(allocator: std.mem.Allocator) ![]const u8 {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) {
        if (std.process.getEnvVarOwned(allocator, "TEMP") catch null) |dir| {
            if (std.fs.path.isAbsolute(dir) and dirWritable(allocator, dir)) return dir;
        }
        if (std.process.getEnvVarOwned(allocator, "TMP") catch null) |dir| {
            if (std.fs.path.isAbsolute(dir) and dirWritable(allocator, dir)) return dir;
        }
    } else if (std.process.getEnvVarOwned(allocator, "TMPDIR") catch null) |dir| {
        if (std.fs.path.isAbsolute(dir) and dirWritable(allocator, dir)) return dir;
    }
    return std.fs.cwd().realpathAlloc(allocator, ".");
}

fn dirWritable(allocator: std.mem.Allocator, dir: []const u8) bool {
    const name = std.fmt.allocPrint(allocator, ".bin_probe_{d}", .{std.time.nanoTimestamp()}) catch return false;
    const path = std.fs.path.join(allocator, &[_][]const u8{ dir, name }) catch return false;
    const file = std.fs.createFileAbsolute(path, .{ .exclusive = true }) catch return false;
    file.close();
    std.fs.cwd().deleteFile(path) catch {};
    return true;
}

const max_memory_download = 4 * 1024 * 1024 * 1024; // 4GB

fn fetchDownloadInfo(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra_headers: []const std.http.Header, watch: *timeout.Watch) !DownloadInfo {
    const req_client = http_util.clientFor(allocator, client, url);
    const uri = std.Uri.parse(url) catch |err| {
        std.log.err("Failed to parse URL '{s}': {}", .{ url, err });
        return err;
    };

    // Probe with a tiny range. A 206 proves the server honours Range and gives
    // the true total size in Content-Range; a 200 means the transfer must fall
    // back to a single streamed request. Asking for identity encoding keeps the
    // bytes on disk identical to the artefact (a transparent gzip would corrupt
    // a zip/tar that is about to be unpacked).
    var range_buf: [64]u8 = undefined;
    const range = std.fmt.bufPrint(&range_buf, "bytes=0-1", .{}) catch unreachable;
    const probe_headers = try allocator.alloc(std.http.Header, extra_headers.len + 1);
    defer allocator.free(probe_headers);
    @memcpy(probe_headers[0..extra_headers.len], extra_headers);
    probe_headers[extra_headers.len] = .{ .name = "Range", .value = range };
    const rh = try http_util.splitAuth(allocator, probe_headers);
    defer allocator.free(rh.extra);
    var req = req_client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(5),
        .extra_headers = rh.extra,
        .headers = .{
            .user_agent = .{ .override = "bin-zig-cli" },
            .connection = .{ .override = "close" },
            .accept_encoding = .{ .override = "identity" },
            .authorization = if (rh.authorization) |a| .{ .override = a } else .default,
        },
    }) catch |err| {
        std.log.err("Failed to create HTTP request for '{s}': {}", .{ url, err });
        return err;
    };
    defer req.deinit();
    defer watch.untrackRequest();
    watch.trackRequest(&req);
    try req.sendBodiless();

    var head_buf: [4096]u8 = undefined;
    const resp = req.receiveHead(&head_buf) catch |err| {
        std.log.err("Failed to receive HTTP response headers: {}", .{err});
        return err;
    };
    watch.trackRequest(&req);

    if (resp.head.status != .ok and resp.head.status != .partial_content) {
        std.log.err("HTTP request failed with status {}", .{@intFromEnum(resp.head.status)});
        return error.DownloadFailed;
    }

    const final_url = try std.fmt.allocPrint(allocator, "{f}", .{req.uri});

    var size: u64 = 0;
    if (resp.head.content_length) |cl| {
        size = cl;
    }

    // The probe decides range support: Accept-Ranges alone is not enough, some
    // servers advertise it and still answer Range requests with the full body.
    const supports_ranges = resp.head.status == .partial_content;
    var it = std.mem.splitSequence(u8, resp.head.bytes, "\r\n");
    _ = it.next(); // Skip status line
    while (it.next()) |line| {
        if (line.len == 0) break;
        var line_it = std.mem.splitScalar(u8, line, ':');
        const name = line_it.next() orelse continue;
        if (std.ascii.eqlIgnoreCase(name, "content-range")) {
            const val = std.mem.trim(u8, line_it.rest(), " \t");
            if (std.mem.lastIndexOfScalar(u8, val, '/')) |slash| {
                size = std.fmt.parseInt(u64, val[slash + 1 ..], 10) catch size;
            }
        }
    }
    return .{
        .final_url = final_url,
        .size = size,
        .supports_ranges = supports_ranges,
    };
}

fn downloadStreaming(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, file: std.fs.File, watch: *timeout.Watch, options: DownloadOptions) !void {
    const req_client = http_util.clientFor(allocator, client, url);
    const uri = try std.Uri.parse(url);
    const rh = try http_util.splitAuth(allocator, options.extra_headers);
    defer allocator.free(rh.extra);
    var req = try req_client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(5),
        .extra_headers = rh.extra,
        .headers = .{
            .user_agent = .{ .override = "bin-zig-cli" },
            .connection = .{ .override = "close" },
            .accept_encoding = .{ .override = "identity" },
            .authorization = if (rh.authorization) |a| .{ .override = a } else .default,
        },
    });
    defer req.deinit();
    defer watch.untrackRequest();
    watch.trackRequest(&req);
    try req.sendBodiless();

    var head_buf: [1024]u8 = undefined;
    var resp = try req.receiveHead(&head_buf);
    watch.trackRequest(&req); // a redirect swapped in a new connection
    if (resp.head.status != .ok) return error.DownloadFailed;

    const total_size = resp.head.content_length orelse 0;
    var downloaded: u64 = 0;

    var transfer_buffer: [8192]u8 = undefined;
    var reader = resp.reader(&transfer_buffer);
    var write_buf: [8192]u8 = undefined;
    var writer = file.writerStreaming(&write_buf);

    var buf: [8192]u8 = undefined;
    var stdout_buf: [256]u8 = undefined;
    var stdout_file = std.fs.File.stdout();
    var stdout = stdout_file.writer(&stdout_buf);
    var last_len: usize = 0;
    var last_ms: i64 = 0;
    const started_ms = std.time.milliTimestamp();

    if (total_size > 0) {
        // Content length is known: read exactly that many bytes. Reading past the
        // end trips a 0.15.x std bug in the http contentLengthStream state machine.
        while (downloaded < total_size) {
            const want = @min(buf.len, total_size - downloaded);
            const n = try reader.readSliceShort(buf[0..want]);
            if (n == 0) return error.DownloadFailed; // premature EOF
            watch.touch();
            try writer.interface.writeAll(buf[0..n]);
            downloaded += n;

            if (options.show_progress) {
                renderBar(&stdout.interface, downloaded, total_size, &last_len, &last_ms, started_ms);
            }
        }
    } else {
        // Unknown length (no Content-Length header): the body reader is the raw
        // connection reader, which reports EOF as a short read.
        while (true) {
            const n = try reader.readSliceShort(&buf);
            if (n == 0) break;
            watch.touch();
            try writer.interface.writeAll(buf[0..n]);
            downloaded += n;

            if (options.show_progress) {
                try stdout.interface.print("\rDownloading: {d} bytes   ", .{downloaded});
                try stdout.interface.flush();
            }
        }
        if (watch.stalled()) return error.Stalled;
    }
    try writer.interface.flush();
    if (options.show_progress) {
        try stdout.interface.writeAll("\n");
        try stdout.interface.flush();
    }
}

fn downloadParallel(allocator: std.mem.Allocator, client: *std.http.Client, info: DownloadInfo, file: std.fs.File, watch: *timeout.Watch, options: DownloadOptions, slot_held: *bool) !void {
    // The signed release-asset URL is enormous; keep it out of normal output.
    std.log.debug("Downloading in {} parallel chunks ({d} bytes)", .{ options.threads, info.size });

    // The chunk clients below get a shallow copy of this bundle. For HTTPS,
    // load it once here so none of them tries a lazy rescan while the others
    // are reading the same buffer (that race panics inside mremap on Linux).
    // Plain HTTP needs no certificates at all.
    const is_https = std.mem.startsWith(u8, info.final_url, "https://");
    if (is_https) http_util.ensureCerts(client) catch |err| {
        std.log.err("Failed to load certificate bundle for '{s}': {s}", .{ info.final_url, @errorName(err) });
        return error.CertificateBundleLoadFailure;
    };

    var threads = try allocator.alloc(std.Thread, options.threads);
    defer allocator.free(threads);
    var spawned: usize = 0;
    var joined = false;

    var contexts = try allocator.alloc(Context, options.threads);
    defer allocator.free(contexts);

    var progress_values = try allocator.alloc(std.atomic.Value(u32), options.threads);
    defer allocator.free(progress_values);

    var targets = try allocator.alloc(u64, options.threads);
    defer allocator.free(targets);

    var failed_values = try allocator.alloc(std.atomic.Value(bool), options.threads);
    defer allocator.free(failed_values);

    var fallback = std.atomic.Value(bool).init(false);
    // Concurrent TLS handshakes on one 0.15.2 client race, so each chunk gets
    // its own client (and inherits the already-rescanned certificate bundle).
    var clients = try allocator.alloc(std.http.Client, options.threads);
    defer allocator.free(clients);
    // Registered after the freeing defers: LIFO unwinding joins the chunk
    // threads before the buffers they point into are released.
    // Only join on an error that happens before the explicit join below. A
    // second join on an already-consumed Thread unmaps its handle twice and
    // segfaults; errors after the join (fallback, size mismatch) must not do it.
    errdefer if (!joined) for (threads[0..spawned]) |t| t.join();

    const chunk_size = info.size / options.threads + @intFromBool(info.size % options.threads != 0);

    for (0..options.threads) |i| {
        const start = i * chunk_size;
        const end = @min(std.math.add(u64, start, chunk_size - 1) catch info.size - 1, info.size - 1);
        const target = end - start + 1;

        progress_values[i] = std.atomic.Value(u32).init(0);
        failed_values[i] = std.atomic.Value(bool).init(false);
        targets[i] = target;

        clients[i] = http_util.initClient(allocator);
        // A fresh client per chunk avoids the TLS race, but it must still
        // honour the same proxy bypass as the probe and streaming requests.
        http_util.applyNoProxy(allocator, &clients[i], info.final_url);
        if (is_https) http_util.shareCerts(client, &clients[i]) catch |err| {
            std.log.err("Failed to load certificate bundle for '{s}': {s}", .{ info.final_url, @errorName(err) });
            return error.CertificateBundleLoadFailure;
        };
        contexts[i] = .{
            .client = &clients[i],
            .allocator = allocator,
            .url = info.final_url,
            .file = file,
            .start = start,
            .end = end,
            .id = @intCast(i),
            .extra_headers = options.extra_headers,
            .progress = &progress_values[i],
            .failed = &failed_values[i],
            .fallback = &fallback,
            .outer_watch = watch,
        };

        threads[i] = try std.Thread.spawn(.{}, downloadChunk, .{&contexts[i]});
        spawned += 1;
    }
    // Any `try` from here on must not return while chunk threads still point
    // into the contexts/clients/file that their defers release.

    if (options.show_progress) {
        // One aggregate bar. Suppressed when several binaries download at once
        // so concurrent redraws cannot overwrite each other.
        var stdout_buf: [256]u8 = undefined;
        var stdout_file = std.fs.File.stdout();
        var stdout = stdout_file.writer(&stdout_buf);
        var last_len: usize = 0;
        var last_ms: i64 = 0;
        const started_ms = std.time.milliTimestamp();

        while (true) {
            if (watch.stalled()) {
                // This attempt is about to be abandoned; free its slot now so
                // the retry on a fresh connection is not downgraded to stream.
                if (slot_held.*) {
                    slot_held.* = false;
                    releaseChunkSlot();
                }
                break;
            }
            var failed_any = false;
            for (failed_values) |fv| {
                if (fv.load(.monotonic)) {
                    failed_any = true;
                    break;
                }
            }
            if (failed_any) break;
            var done: u128 = 0;
            for (0..options.threads) |i| {
                done += @as(u128, targets[i]) * progress_values[i].load(.monotonic) / 100;
            }

            const done_bytes: u64 = @intCast(@min(done, info.size));
            renderBar(&stdout.interface, done_bytes, info.size, &last_len, &last_ms, started_ms);
            if (done_bytes >= info.size) break;
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
    }

    for (threads) |t| {
        t.join();
    }
    joined = true;

    // A server that advertises ranges but ignores Range would give every chunk
    // the start of the file. Re-read it as one stream instead of corrupting it.
    if (fallback.load(.monotonic)) {
        std.log.debug("server ignored Range requests for {s}; streaming instead", .{info.final_url});
        try file.seekTo(0);
        try file.setEndPos(0);
        try downloadStreaming(allocator, client, info.final_url, file, watch, options);
        return;
    }

    // Fail the download if any chunk failed: a partially written file must
    // never be treated as a successful download.
    for (failed_values) |fv| {
        if (fv.load(.monotonic)) {
            std.log.err("Parallel download failed: one or more chunks did not complete.", .{});
            return error.DownloadFailed;
        }
    }
    // Sanity check the total size.
    const stat = try file.stat();
    if (stat.size != info.size) {
        std.log.err("Parallel download size mismatch: got {d}, expected {d}.", .{ stat.size, info.size });
        return error.DownloadFailed;
    }

    if (options.show_progress) {
        var stdout_buf: [128]u8 = undefined;
        var stdout_file = std.fs.File.stdout();
        var stdout = stdout_file.writer(&stdout_buf);
        try stdout.interface.writeAll("\nDownload complete.\n");
        try stdout.interface.flush();
    }
}

const bar_width = 24;

/// Single-line MiB progress bar with `\r` redraw. Writes are best-effort: a
/// closed stdout must not abort a download.
fn renderBar(w: *std.Io.Writer, done: u64, total: u64, last_len: *usize, last_ms: *i64, started_ms: i64) void {
    const now = std.time.milliTimestamp();
    if (done < total and now - last_ms.* < 100) return;
    last_ms.* = now;

    const pct: u64 = if (total > 0) @intCast(@min(100, @as(u128, done) * 100 / total)) else 0;
    const filled: usize = @intCast(pct * bar_width / 100);
    var bar: [bar_width]u8 = undefined;
    @memset(bar[0..filled], '#');
    @memset(bar[filled..], '-');

    var d_buf: [32]u8 = undefined;
    var t_buf: [32]u8 = undefined;
    var s_buf: [32]u8 = undefined;
    var extra_buf: [64]u8 = undefined;
    const extra: []const u8 = if (total > 0 and done > 0 and done < total) blk: {
        const elapsed: u64 = @intCast(@max(1, now - started_ms));
        const bps: u64 = @intCast(@min(std.math.maxInt(u64), @as(u128, done) * 1000 / elapsed));
        const eta_s: u64 = @intCast(@min(std.math.maxInt(u64), @as(u128, total - done) * elapsed / done / 1000));
        break :blk std.fmt.bufPrint(&extra_buf, " {s}/s ETA {d}s", .{ mib(bps, &s_buf), eta_s }) catch "";
    } else "";
    var line: [200]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "\r{s} / {s} [{s}] {d:>3}%{s}  ", .{
        mib(done, &d_buf), mib(total, &t_buf), bar[0..], pct, extra,
    }) catch return;
    const visible = text[1..];
    w.writeAll(text) catch return;
    var pad = last_len.* -| visible.len;
    while (pad > 0) : (pad -= 1) w.writeAll(" ") catch return;
    w.flush() catch return;
    last_len.* = visible.len;
}

fn mib(n: u64, buf: *[32]u8) []const u8 {
    const mib_unit: u64 = 1024 * 1024;
    return std.fmt.bufPrint(buf, "{d}.{d} MiB", .{ n / mib_unit, (n % mib_unit) * 10 / mib_unit }) catch "?";
}

fn downloadChunk(ctx: *Context) void {
    // Each chunk gets its own watchdog: a shared one would be kept alive by the
    // chunks that are still moving while this one is stuck. A chunk watcher
    // never escalates to process exit; the retry wrapper abandons the attempt.
    var label_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buf, "downloading chunk {d}", .{ctx.id}) catch "downloading chunk";
    var watch: timeout.Watch = .{};
    watch.beginWithEscalation(label, false);
    defer watch.end();

    const uri = std.Uri.parse(ctx.url) catch {
        ctx.failed.store(true, .monotonic);
        return;
    };
    const range_header = std.fmt.bufPrint(&ctx.range_buf, "bytes={d}-{d}", .{ ctx.start, ctx.end }) catch {
        ctx.failed.store(true, .monotonic);
        return;
    };

    const headers = ctx.allocator.alloc(std.http.Header, ctx.extra_headers.len + 1) catch {
        ctx.failed.store(true, .monotonic);
        return;
    };
    defer ctx.allocator.free(headers);
    @memcpy(headers[0..ctx.extra_headers.len], ctx.extra_headers);
    headers[ctx.extra_headers.len] = .{ .name = "Range", .value = range_header };
    const rh = http_util.splitAuth(ctx.allocator, headers) catch {
        ctx.failed.store(true, .monotonic);
        return;
    };
    defer ctx.allocator.free(rh.extra);

    var req = ctx.client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(5),
        .extra_headers = rh.extra,
        .headers = .{
            .user_agent = .{ .override = "bin-zig-cli" },
            .connection = .{ .override = "close" },
            .accept_encoding = .{ .override = "identity" },
            .authorization = if (rh.authorization) |a| .{ .override = a } else .default,
        },
    }) catch |err| {
        std.log.err("Thread {}: request failed: {any}", .{ ctx.id, err });
        ctx.failed.store(true, .monotonic);
        return;
    };
    defer req.deinit();
    defer watch.untrackRequest();
    watch.trackRequest(&req);
    req.sendBodiless() catch |err| {
        std.log.err("Thread {}: sendBodiless failed: {any}", .{ ctx.id, err });
        ctx.failed.store(true, .monotonic);
        return;
    };

    var head_buf: [1024]u8 = undefined;
    var resp = req.receiveHead(&head_buf) catch |err| {
        std.log.err("Thread {}: receiveHead failed: {any}", .{ ctx.id, err });
        ctx.failed.store(true, .monotonic);
        return;
    };
    watch.trackRequest(&req); // a redirect swapped in a new connection
    if (resp.head.status == .ok) {
        // The probe saw a 206, so this is a server changing its answer. Fall
        // back to one stream rather than assembling four copies of byte zero.
        std.log.warn("Thread {}: server ignored Range; falling back to streaming", .{ctx.id});
        ctx.fallback.store(true, .monotonic);
        ctx.failed.store(true, .monotonic);
        return;
    }
    if (resp.head.status != .partial_content and resp.head.status != .ok) {
        std.log.err("Thread {}: unexpected status {d}", .{ ctx.id, @intFromEnum(resp.head.status) });
        ctx.failed.store(true, .monotonic);
        return;
    }

    var transfer_buffer: [8192]u8 = undefined;
    var reader = resp.reader(&transfer_buffer);

    var buf: [16384]u8 = undefined;
    var offset = ctx.start;
    const limit = ctx.end + 1;

    while (offset < limit) {
        // Never read past the chunk end: the std http contentLengthStream
        // panics on reads after EOF in 0.15.x.
        const want = @min(buf.len, limit - offset);
        const n = reader.readSliceShort(buf[0..want]) catch |err| {
            std.log.err("Thread {}: read error: {any}", .{ ctx.id, err });
            ctx.failed.store(true, .monotonic);
            break;
        };
        if (n == 0) {
            // Premature EOF (or an interrupted stalled socket): the chunk is
            // incomplete; do NOT report success.
            ctx.failed.store(true, .monotonic);
            break;
        }
        watch.touch();
        ctx.outer_watch.touch();
        ctx.file.pwriteAll(buf[0..n], offset) catch |err| {
            std.log.err("Thread {}: write error at offset {}: {any}", .{ ctx.id, offset, err });
            ctx.failed.store(true, .monotonic);
            break;
        };
        offset += n;
        const pct: u32 = @intCast(@min(100, @as(u128, offset - ctx.start) * 100 / (ctx.end - ctx.start + 1)));
        ctx.progress.store(pct, .monotonic);
    }
    // Ensure 100% on exit (only when the chunk fully succeeded).
    if (!ctx.failed.load(.monotonic)) {
        ctx.progress.store(100, .monotonic);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

// The watchdog must flag a transfer that stops receiving data. This is the
// portable half of the guarantee: detection always works, so `bin` reports the
// stall instead of silently blocking.
test "download: progress bar renders bytes and clears a longer previous line" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var last_len: usize = 0;
    var last_ms: i64 = 0;
    const started_ms = std.time.milliTimestamp() - 1000;
    renderBar(&out.writer, 3 * 1024 * 1024, 4 * 1024 * 1024, &last_len, &last_ms, started_ms);
    renderBar(&out.writer, 4 * 1024 * 1024, 4 * 1024 * 1024, &last_len, &last_ms, started_ms);
    const s = out.written();
    try std.testing.expect(std.mem.indexOf(u8, s, "3.0 MiB / 4.0 MiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "MiB/s ETA") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "100%") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "\r"));
}

test "watch: untracking a finished request leaves nothing to interrupt" {
    var watch: timeout.Watch = .{};
    watch.begin("untrack test");
    defer watch.end();

    var finished: std.http.Client.Request = undefined;
    watch.trackRequest(&finished);
    try std.testing.expect(watch.request != null);

    watch.untrackRequest();
    try std.testing.expect(watch.request == null);
}

test "the watchdog flags a transfer that goes silent" {
    timeout.stall_seconds = 1;
    defer timeout.stall_seconds = timeout.default_stall_seconds;

    var watch: timeout.Watch = .{};
    watch.begin("test transfer");
    defer watch.end();

    var waited_ms: i64 = 0;
    while (!watch.stalled() and waited_ms < 10_000) : (waited_ms += 25) {
        std.Thread.sleep(25 * std.time.ns_per_ms);
    }
    try std.testing.expect(watch.stalled());
}

// Retries are bounded, and only mid-flight transfer failures are retried — not
// decisions the server made about the request.
test "retries are bounded and limited to transfer failures" {
    timeout.max_retries = 1;
    timeout.stall_seconds = 0; // keep the watchdog out of this test
    defer {
        timeout.max_retries = timeout.default_retries;
        timeout.stall_seconds = timeout.default_stall_seconds;
    }

    var retrier = timeout.Retrier{ .label = "test transfer" };
    try std.testing.expect(retrier.shouldRetry(error.Stalled)); // backs off ~500ms
    try std.testing.expect(!retrier.shouldRetry(error.Stalled));

    var other = timeout.Retrier{ .label = "test transfer" };
    try std.testing.expect(!other.shouldRetry(error.NoFile));
}

// A connection-level failure has to be retried: the std reports a keep-alive
// connection the peer closed as `HttpConnectionClosing` (std/http.zig:379), and
// that name not being retryable is what aborted a whole `bin update` run. The
// classification is deliberately a denylist, so the next name the std uses for
// the same situation cannot repeat it.
test "connection-level failures are retried, decisions are not" {
    // Transient: the peer, the network, or the std's own plumbing got in the way.
    try std.testing.expect(timeout.retryable(error.HttpConnectionClosing));
    try std.testing.expect(timeout.retryable(error.HttpRequestTruncated));
    try std.testing.expect(timeout.retryable(error.ReadFailed));
    try std.testing.expect(timeout.retryable(error.ConnectionResetByPeer));
    try std.testing.expect(timeout.retryable(error.ConnectionClosed));
    try std.testing.expect(timeout.retryable(error.EndOfStream));
    try std.testing.expect(timeout.retryable(error.BrokenPipe));
    try std.testing.expect(timeout.retryable(error.WouldBlock));
    try std.testing.expect(timeout.retryable(error.ConnectionTimedOut));
    try std.testing.expect(timeout.retryable(error.NetworkSubsystemFailed));
    try std.testing.expect(timeout.retryable(error.Stalled));
    try std.testing.expect(timeout.retryable(error.Unexpected)); // wrapped syscall errors

    // Permanent: the server answered, or the local environment said no.
    try std.testing.expect(!timeout.retryable(error.RequestFailed));
    try std.testing.expect(timeout.retryable(error.DownloadFailed)); // chunk/stream failures
    try std.testing.expect(!timeout.retryable(error.CertificateBundleLoadFailure));
    try std.testing.expect(!timeout.retryable(error.NoReleases));
    try std.testing.expect(!timeout.retryable(error.NoFile));
    try std.testing.expect(!timeout.retryable(error.InvalidURL));
    try std.testing.expect(!timeout.retryable(error.NotManaged));
    try std.testing.expect(!timeout.retryable(error.CommandAborted));
    try std.testing.expect(!timeout.retryable(error.OutOfMemory));
    try std.testing.expect(!timeout.retryable(error.FileNotFound));
    try std.testing.expect(!timeout.retryable(error.AccessDenied));
}

// A peer that completes the TCP handshake and then sends nothing at all is the
// exact shape of the hang the watchdog exists for: without a deadline the
// blocking read never returns and `bin` prints nothing forever. This runs on
// every platform: the transfer is reported as error.Stalled and retried, and on
// Windows (where the blocked read cannot be woken) that works because the
// attempt is abandoned rather than waited on.
test "a peer that goes silent is aborted instead of hanging" {
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();
    const port = server.listen_address.getPort();

    const Silent = struct {
        fn run(s: *std.net.Server) void {
            const conn = s.accept() catch return;
            defer conn.stream.close();
            std.Thread.sleep(30 * std.time.ns_per_s); // never send a byte
        }
    };
    const thread = try std.Thread.spawn(.{}, Silent.run, .{&server});
    thread.detach();

    timeout.stall_seconds = 1; // 1s of silence is a stall here
    timeout.max_retries = 0;
    defer {
        timeout.stall_seconds = timeout.default_stall_seconds;
        timeout.max_retries = timeout.default_retries;
    }

    // An abandoned attempt can still be inside this client, so it gets a
    // thread-safe allocator and is never torn down (the process exits).
    var client = std.http.Client{ .allocator = std.heap.smp_allocator };

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/asset", .{port});

    const started = std.time.milliTimestamp();
    const result = downloadToMemory(std.heap.page_allocator, &client, url, .{});
    const elapsed = std.time.milliTimestamp() - started;

    try std.testing.expectError(error.Stalled, result);
    try std.testing.expect(elapsed < 10_000);
}

// Asset transfers must actually use the chunked downloader, not just compile
// it: a server that answers Range requests should see the probe plus one
// request per chunk, and the file assembled from those chunks must be exact.
fn readSocket(conn: anytype, buf: []u8) !usize {
    if (@import("builtin").os.tag == .windows) {
        // Stream.read() maps to ReadFile, which rejects a Winsock handle;
        // posix.recv() would pull in libc. WSARecvFrom works without either.
        const rc = std.os.windows.recvfrom(conn.stream.handle, buf.ptr, buf.len, 0, null, null);
        if (rc == std.os.windows.ws2_32.SOCKET_ERROR) return error.ReadFailed;
        return @intCast(rc);
    }
    return std.posix.read(conn.stream.handle, buf);
}

test "downloadToMemory fetches range chunks in parallel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try allocator.alloc(u8, 32 * 1024);
    for (body, 0..) |*byte, i| byte.* = @intCast(i % 251);

    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();
    const port = server.listen_address.getPort();

    var requests = std.atomic.Value(usize).init(0);
    const ServerCtx = struct {
        server: *std.net.Server,
        body: []const u8,
        requests: *std.atomic.Value(usize),
        expected: usize,

        fn run(self: @This()) void {
            var handled: usize = 0;
            while (handled < self.expected) : (handled += 1) {
                const conn = self.server.accept() catch return;
                defer conn.stream.close();

                // Stream.read() maps to ReadFile on Windows, which rejects a
                // socket handle here; recv() uses Winsock on both platforms.
                var req_buf: [4096]u8 = undefined;
                var total: usize = 0;
                while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                    const n = readSocket(conn, req_buf[total..]) catch break;
                    if (n == 0) break;
                    total += n;
                }
                if (total == 0) return;
                const request = req_buf[0..total];

                var start: usize = 0;
                var end: usize = self.body.len - 1;
                var lines = std.mem.splitSequence(u8, request, "\r\n");
                while (lines.next()) |line| {
                    if (line.len >= 6 and std.ascii.eqlIgnoreCase(line[0..6], "range:")) {
                        const value = std.mem.trim(u8, line[6..], " \t");
                        if (std.mem.startsWith(u8, value, "bytes=")) {
                            var parts = std.mem.splitScalar(u8, value["bytes=".len..], '-');
                            const from = parts.next() orelse "0";
                            const to = parts.next() orelse "";
                            start = std.fmt.parseInt(usize, from, 10) catch 0;
                            if (to.len > 0) end = std.fmt.parseInt(usize, to, 10) catch end;
                        }
                    }
                }

                const end_exclusive = @min(end + 1, self.body.len);
                const slice = self.body[start..end_exclusive];
                var head_buf: [256]u8 = undefined;
                const head = std.fmt.bufPrint(&head_buf,
                    "HTTP/1.1 206 Partial Content\r\nContent-Length: {d}\r\nContent-Range: bytes {d}-{d}/{d}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                    .{ slice.len, start, end_exclusive - 1, self.body.len },
                ) catch return;
                conn.stream.writeAll(head) catch return;
                conn.stream.writeAll(slice) catch return;
                _ = self.requests.fetchAdd(1, .monotonic);
            }
        }
    };

    // One range probe plus four chunks. The server exits after those five
    // connections; joining it also proves no extra request was made.
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{
        ServerCtx{ .server = &server, .body = body, .requests = &requests, .expected = 5 },
    });
    defer thread.join();

    var client = std.http.Client{ .allocator = std.heap.smp_allocator };
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/asset", .{port});

    const got = try downloadToMemory(allocator, &client, url, .{
        .threads = 4,
        .min_parallel_size = 1024,
        .show_progress = false,
    });
    try std.testing.expectEqualSlices(u8, body, got);
    try std.testing.expectEqual(@as(usize, 5), requests.load(.monotonic));
}

// The attempt-wide watchdog is armed before the chunks start. A transfer that
// keeps producing bytes for longer than --timeout must not be declared idle:
// every chunk read has to keep that outer watch alive, not just its own.
test "chunk reads keep the attempt watchdog alive while moving" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const body = try allocator.alloc(u8, 4096);
    for (body, 0..) |*byte, i| byte.* = @intCast(i % 251);

    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();
    const port = server.listen_address.getPort();

    const Dripper = struct {
        server: *std.net.Server,
        body: []const u8,

        fn run(self: @This()) void {
            const conn = self.server.accept() catch return;
            defer conn.stream.close();

            var req_buf: [4096]u8 = undefined;
            var total: usize = 0;
            while (std.mem.indexOf(u8, req_buf[0..total], "\r\n\r\n") == null and total < req_buf.len) {
                const n = readSocket(conn, req_buf[total..]) catch break;
                if (n == 0) break;
                total += n;
            }
            if (total == 0) return;

            var head_buf: [128]u8 = undefined;
            const head = std.fmt.bufPrint(&head_buf,
                "HTTP/1.1 206 Partial Content\r\nContent-Length: {d}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
                .{self.body.len},
            ) catch return;
            conn.stream.writeAll(head) catch return;

            // Make the progress observable in milliseconds: without the outer
            // touch, its `last` would stay at the value set by begin().
            std.Thread.sleep(200 * std.time.ns_per_ms);
            conn.stream.writeAll(self.body) catch return;
        }
    };
    const thread = try std.Thread.spawn(.{}, Dripper.run, .{
        Dripper{ .server = &server, .body = body },
    });
    defer thread.join();

    var client = http_util.initClient(std.heap.smp_allocator);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile("chunk.bin", .{ .read = true });
    defer file.close();

    var outer: timeout.Watch = .{};
    outer.begin("attempt under test");
    defer outer.end();
    const armed_at = outer.last.load(.monotonic);
    var progress = std.atomic.Value(u32).init(0);
    var failed = std.atomic.Value(bool).init(false);
    var fallback = std.atomic.Value(bool).init(false);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/asset", .{port});
    var ctx = Context{
        .client = &client,
        .allocator = allocator,
        .url = url,
        .file = file,
        .start = 0,
        .end = body.len - 1,
        .id = 0,
        .extra_headers = &.{},
        .progress = &progress,
        .failed = &failed,
        .fallback = &fallback,
        .outer_watch = &outer,
    };
    downloadChunk(&ctx);

    try std.testing.expect(!failed.load(.monotonic));
    try std.testing.expect(outer.last.load(.monotonic) > armed_at);
    try std.testing.expectEqual(@as(u32, 100), progress.load(.monotonic));
}
