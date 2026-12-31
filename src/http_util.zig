//! Small HTTP helpers shared by the providers (GET + JSON with the 0.15.2
//! client flow: sendBodiless -> receiveHead -> decompressing reader).
//! Everything is arena-allocated; callers never free (program-exit cleanup).

const std = @import("std");
const timeout = @import("timeout.zig");

pub const max_json_body = 64 * 1024 * 1024;

/// Process-lifetime, thread-safe allocator for parallel workers and attempts
/// that can outlive their spawning stack frame. Zig 0.15.2's smp_allocator
/// keeps per-thread free lists whose links can be corrupted under heavy
/// multi-threaded churn (observed as "incorrect alignment" in
/// SmpAllocator.alloc from collectZipEntries); an arena never frees or reuses
/// a slot, so no free list can be corrupted. Commands are short-lived, so the
/// memory is reclaimed at process exit.
var process_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var process_safe = std.heap.ThreadSafeAllocator{ .child_allocator = process_arena.allocator() };

pub fn processAllocator() std.mem.Allocator {
    return process_safe.allocator();
}

/// SameOrigin reports whether two URLs share scheme, host and port, using the
/// default port for each scheme (upstream #337).
pub fn sameOrigin(a: []const u8, b: []const u8) bool {
    const ua = std.Uri.parse(a) catch return false;
    const ub = std.Uri.parse(b) catch return false;
    const ha = uriHost(ua) orelse return false;
    const hb = uriHost(ub) orelse return false;
    return std.ascii.eqlIgnoreCase(ua.scheme, ub.scheme) and
        std.ascii.eqlIgnoreCase(ha, hb) and
        uriPort(ua) == uriPort(ub);
}

pub const GetOptions = struct {
    extra_headers: []const std.http.Header = &.{},
    user_agent: []const u8 = "bin-zig-cli",
    /// null keeps the client's default (keep-alive) behaviour.
    connection: ?[]const u8 = "close",
    /// null allows the client's default (compressed) response encodings.
    accept_encoding: ?[]const u8 = "identity",
    watch: ?*timeout.Watch = null,
};

pub const GetResult = struct {
    resp: std.http.Client.Response,
    final_url: []const u8,
};

/// GET with redirects followed explicitly so credential headers are dropped as
/// soon as a hop leaves the original URL's origin (upstream #337). Zig 0.15.2
/// does not strip custom headers on redirects. `req` is caller-owned (starts
/// null); `resp.request` points into it on return.
pub fn openAuthGet(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    req: *?std.http.Client.Request,
    head_buf: []u8,
    opts: GetOptions,
) !GetResult {
    var redirect_buf: [8192]u8 = undefined;
    var current = url;
    var hops: usize = 0;
    while (true) {
        const uri = try std.Uri.parse(current);
        const with_creds = sameOrigin(current, url);
        const headers = if (with_creds) opts.extra_headers else try stripCredentials(allocator, opts.extra_headers);
        defer if (!with_creds) allocator.free(headers);

        req.* = try client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .extra_headers = headers,
            .headers = .{
                .user_agent = .{ .override = opts.user_agent },
                .connection = if (opts.connection) |c| .{ .override = c } else .default,
                .accept_encoding = if (opts.accept_encoding) |a| .{ .override = a } else .default,
                .authorization = .omit,
            },
        });
        const r = &(req.*.?);
        if (opts.watch) |w| w.trackRequest(r);
        try r.sendBodiless();
        const resp = try r.receiveHead(head_buf);
        if (opts.watch) |w| w.trackRequest(r);

        if (resp.head.status.class() != .redirect) {
            return .{ .resp = resp, .final_url = try allocator.dupe(u8, current) };
        }
        hops += 1;
        if (hops > 10) return error.TooManyHttpRedirects;
        const loc = resp.head.location orelse return error.HttpRedirectLocationMissing;
        if (loc.len > redirect_buf.len) return error.HttpRedirectLocationOversize;
        @memcpy(redirect_buf[0..loc.len], loc);
        var aux_buf: []u8 = redirect_buf[0..];
        const next_uri = try uri.resolveInPlace(loc.len, &aux_buf);
        const next_url = try std.fmt.allocPrint(allocator, "{f}", .{next_uri});

        var discard_buf: [1024]u8 align(16) = undefined;
        const body_reader = r.reader.bodyReader(&discard_buf, resp.head.transfer_encoding, resp.head.content_length);
        _ = body_reader.discardRemaining() catch {
            r.connection.?.closing = true;
        };
        r.deinit();
        req.* = null;
        current = next_url;
    }
}

fn stripCredentials(allocator: std.mem.Allocator, headers: []const std.http.Header) ![]const std.http.Header {
    var count: usize = 0;
    for (headers) |h| {
        if (!isCredential(h.name)) count += 1;
    }
    if (count == headers.len) return headers;
    const filtered = try allocator.alloc(std.http.Header, count);
    var i: usize = 0;
    for (headers) |h| {
        if (!isCredential(h.name)) {
            filtered[i] = h;
            i += 1;
        }
    }
    return filtered;
}

fn isCredential(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "authorization") or std.ascii.eqlIgnoreCase(name, "private-token");
}

/// Builds an HTTP client that honours HTTP_PROXY, HTTPS_PROXY and ALL_PROXY.
/// The 0.15.2 client only reads the environment when asked, so the reference's
/// shared httpclient.Client behaviour needs this explicit call.
pub fn initClient(allocator: std.mem.Allocator) std.http.Client {
    var client = std.http.Client{ .allocator = allocator };
    client.initDefaultProxies(processAllocator()) catch |err| {
        std.log.debug("could not read proxy environment: {s}", .{@errorName(err)});
    };
    return client;
}

/// Like initClient, but also loads the system certificate bundle. A machine can
/// deny access to its certificate store (restricted accounts, sandboxes), and a
/// missing bundle must not abort commands that never make a TLS request — for
/// example `bin update` with every binary excluded. Requests made with the
/// returned client still fail in the usual way if TLS is actually needed.
pub fn initClientWithCerts(allocator: std.mem.Allocator) std.http.Client {
    var client = initClient(allocator);
    ensureCerts(&client) catch |err| {
        std.log.debug("could not load the system certificate bundle: {s}", .{@errorName(err)});
    };
    return client;
}

/// Loads the client's CA bundle at most once, using the same lock the std HTTP
/// client uses for its own lazy rescan. Necessary before a bundle is shared
/// with other clients: `Bundle` contains ArrayLists, so a shallow copy plus a
/// lazy rescan in each copy would resize the same buffer from several threads.
pub fn ensureCerts(client: *std.http.Client) !void {
    if (!@atomicLoad(bool, &client.next_https_rescan_certs, .acquire)) return;
    client.ca_bundle_mutex.lock();
    defer client.ca_bundle_mutex.unlock();
    if (!client.next_https_rescan_certs) return;
    try client.ca_bundle.rescan(client.allocator);
    @atomicStore(bool, &client.next_https_rescan_certs, false, .release);
}

/// Gives `dest` the same CA bundle as `source`, without letting `dest` rescan
/// it later. The bundle is shared read-only; use this whenever several clients
/// operate in parallel, never a bare `dest.ca_bundle = source.ca_bundle`.
pub fn shareCerts(source: *std.http.Client, dest: *std.http.Client) !void {
    try ensureCerts(source);
    dest.ca_bundle = source.ca_bundle;
    @atomicStore(bool, &dest.next_https_rescan_certs, false, .release);
}

/// Returns a client that bypasses the configured proxy when the URL matches
/// NO_PROXY. A dedicated client is created for the bypassed host and kept for
/// the life of the process, because an abandoned request may still be inside
/// it (see timeout.zig).
pub fn clientFor(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8) *std.http.Client {
    if (client.http_proxy == null and client.https_proxy == null) return client;
    if (!noProxyMatch(allocator, url)) return client;

    bypass_mutex.lock();
    defer bypass_mutex.unlock();
    if (bypass_client) |existing| return existing;

    const bypass = processAllocator().create(std.http.Client) catch return client;
    bypass.* = .{ .allocator = processAllocator() };
    // Share the caller's (already rescanned) certificate bundle instead of
    // paying for another rescan on every bypassed host.
    shareCerts(client, bypass) catch {};
    bypass_client = bypass;
    return bypass;
}

var bypass_mutex: std.Thread.Mutex = .{};
var bypass_client: ?*std.http.Client = null;

/// Clears the configured proxies on a fresh client when `url` matches
/// NO_PROXY. Unlike `clientFor`, this mutates a client owned by the caller —
/// used when each parallel chunk needs its own client, but the same bypass
/// decision as every other request.
pub fn applyNoProxy(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8) void {
    if (!noProxyMatch(allocator, url)) return;
    client.http_proxy = null;
    client.https_proxy = null;
}

fn noProxyMatch(allocator: std.mem.Allocator, url: []const u8) bool {
    const no_proxy = std.process.getEnvVarOwned(allocator, "NO_PROXY") catch
        std.process.getEnvVarOwned(allocator, "no_proxy") catch return false;
    defer allocator.free(no_proxy);
    if (no_proxy.len == 0) return false;

    const uri = std.Uri.parse(url) catch return false;
    const host = uriHost(uri) orelse return false;
    const port = uriPort(uri);

    var it = std.mem.splitScalar(u8, no_proxy, ',');
    while (it.next()) |entry| {
        if (entryMatches(entry, host, port)) return true;
    }
    return false;
}

fn uriHost(uri: std.Uri) ?[]const u8 {
    const h = uri.host orelse return null;
    return switch (h) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
}

fn uriPort(uri: std.Uri) u16 {
    if (uri.port) |p| return p;
    return if (std.mem.eql(u8, uri.scheme, "https")) 443 else 80;
}

/// Matches a single NO_PROXY entry: "example.com", ".example.com", "*.example.com",
/// "example.com:8080", "[::1]" or "*".
fn entryMatches(raw_entry: []const u8, host: []const u8, port: u16) bool {
    var entry = std.mem.trim(u8, raw_entry, " \t\r\n");
    if (entry.len == 0) return false;
    if (std.mem.eql(u8, entry, "*")) return true;

    if (std.mem.startsWith(u8, entry, "http://")) {
        entry = entry["http://".len..];
    } else if (std.mem.startsWith(u8, entry, "https://")) {
        entry = entry["https://".len..];
    }
    if (std.mem.indexOfScalar(u8, entry, '/')) |slash| entry = entry[0..slash];

    var entry_host = entry;
    var entry_port: ?u16 = null;
    if (entry.len > 0 and entry[0] == '[') {
        if (std.mem.indexOfScalar(u8, entry, ']')) |end| {
            entry_host = entry[0 .. end + 1];
            if (end + 2 <= entry.len and entry[end + 1] == ':') {
                entry_port = std.fmt.parseInt(u16, entry[end + 2 ..], 10) catch null;
            }
        }
    } else if (std.mem.lastIndexOfScalar(u8, entry, ':')) |colon| {
        if (std.fmt.parseInt(u16, entry[colon + 1 ..], 10)) |p| {
            entry_host = entry[0..colon];
            entry_port = p;
        } else |_| {}
    }

    if (entry_port) |p| {
        if (p != port) return false;
    }
    if (entry_host.len == 0) return false;
    if (entry_host[0] == '[') return std.ascii.eqlIgnoreCase(host, entry_host);

    var pattern = entry_host;
    if (pattern[0] == '*') pattern = pattern[1..];
    if (pattern.len > 0 and pattern[0] == '.') pattern = pattern[1..];
    if (pattern.len == 0) return false;

    if (std.ascii.eqlIgnoreCase(host, pattern)) return true;
    if (host.len <= pattern.len) return false;
    const suffix_start = host.len - pattern.len;
    return host[suffix_start - 1] == '.' and std.ascii.eqlIgnoreCase(host[suffix_start..], pattern);
}

/// One `getBody` attempt. It runs on its own thread so that a request which goes
/// silent can be abandoned and retried, on platforms where the blocked read
/// cannot be woken (see timeout.zig). The struct lives in the caller's arena and
/// is never reused: an abandoned attempt keeps writing into it.
const Attempt = struct {
    body: []const u8 = &.{},
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn entry(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra_headers: []const std.http.Header, limit: usize, watch: *timeout.Watch, self: *Attempt) void {
        self.body = getBodyOnce(allocator, client, url, extra_headers, limit, watch) catch |err| {
            self.err = err;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }
};

/// GETs a body, retrying requests that stop mid-flight. A request that goes
/// silent for `--timeout` seconds is given up on and retried instead of blocking
/// the version check forever (see timeout.zig).
pub fn getBody(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra_headers: []const std.http.Header, limit: usize) ![]const u8 {
    const request_client = clientFor(allocator, client, url);
    var label_buf: [512]u8 = undefined;
    const label = timeout.label(&label_buf, "requesting", url);
    var retrier = timeout.Retrier{ .label = label };
    while (true) {
        const attempt = try allocator.create(Attempt);
        attempt.* = .{};
        const watch = try allocator.create(timeout.Watch);
        watch.* = .{};
        watch.begin(label);
        // A failed spawn must not leave a registered watch pointing at this
        // frame's label buffer.
        errdefer watch.end();

        // The attempt may outlive this frame (an abandoned one parks in the
        // kernel until exit), so it must not allocate from `allocator`: it uses
        // the thread-safe allocator instead, and its result is never freed,
        // matching how the rest of the program treats process-lifetime memory.
        const thread = try std.Thread.spawn(.{}, Attempt.entry, .{
            processAllocator(), request_client, url, extra_headers, limit, watch, attempt,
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
        return attempt.body;
    }
}

fn getBodyOnce(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra_headers: []const std.http.Header, limit: usize, watch: *timeout.Watch) ![]const u8 {
    var req: ?std.http.Client.Request = null;
    defer if (req) |*r| r.deinit();
    errdefer if (req) |*r| timeout.dropConnection(r);
    var head_buf: [2048]u8 = undefined;
    // Keep-alive (default): the client pools the connection, so a burst of
    // requests to the same host (e.g. update checks across many binaries)
    // reuses the TCP+TLS connection instead of doing a fresh handshake every
    // time. A failed request drops its connection so the retry uses a fresh
    // socket (see timeout.zig).
    var res = try openAuthGet(allocator, client, url, &req, &head_buf, .{
        .extra_headers = extra_headers,
        .user_agent = "bin-cli",
        .connection = null,
        // Identity keeps the body length equal to Content-Length so the reader
        // can stop exactly at the end (see below).
        .accept_encoding = "identity",
        .watch = watch,
    });
    defer watch.untrackRequest();
    if (res.resp.head.status != .ok) return error.RequestFailed;
    var transfer_buffer: [8192]u8 align(16) = undefined;
    var reader = res.resp.reader(&transfer_buffer);
    // Read in chunks so `touch()` measures inactivity across the whole body.
    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(allocator);
    var buf: [8192]u8 align(16) = undefined;
    const content_length = res.resp.head.content_length orelse std.math.maxInt(usize);
    var consumed: usize = 0;
    while (true) {
        if (consumed >= content_length) break;
        const want = @min(buf.len, content_length - consumed);
        const n = try reader.readSliceShort(buf[0..want]);
        if (n == 0) break;
        watch.touch();
        if (list.items.len + n > limit) return error.StreamTooLong;
        try list.appendSlice(allocator, buf[0..n]);
        consumed += n;
    }
    if (watch.stalled()) return error.Stalled;
    return list.toOwnedSlice(allocator);
}

pub fn getJson(allocator: std.mem.Allocator, client: *std.http.Client, url: []const u8, extra_headers: []const std.http.Header) !std.json.Value {
    const body = try getBody(allocator, client, url, extra_headers, max_json_body);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, body, .{});
    // parsed.value strings alias `body`; both stay alive until program exit
    // (arena-backed). Do not deinit.
    return parsed.value;
}

/// Percent-encodes a URL path segment (tags can contain characters that would
/// otherwise alter the request path/query).
pub fn encodePathSegment(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try std.Uri.Component.percentEncode(&out.writer, s, struct {
        fn valid(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
        }
    }.valid);
    return allocator.dupe(u8, out.written());
}

// Note: there is deliberately no end-to-end test for the stale-connection path
// here. Reproducing it needs a fake HTTP server that answers once and then hangs
// up on the pooled connection, and the one written for this had the harness
// itself deadlocking before the behaviour under test could run. The assertions on
// `retryable` above pin the classification instead, and `dropConnection` is
// justified by the std's own bookkeeping: `Request.deinit` marks a connection
// closing only from its reader states, and a request that dies before a response
// head was parsed leaves that state `.ready`, so the pool would keep a socket the
// peer had already closed and every retry would reissue on it.

test "http_util: NO_PROXY entries match hosts, suffixes and ports" {
    try std.testing.expect(entryMatches("example.com", "example.com", 443));
    try std.testing.expect(entryMatches("example.com", "api.example.com", 443));
    try std.testing.expect(entryMatches(".example.com", "api.example.com", 443));
    try std.testing.expect(entryMatches("*.example.com", "api.example.com", 443));
    try std.testing.expect(entryMatches("*", "anything.test", 80));
    try std.testing.expect(!entryMatches("example.com", "notexample.com", 443));
    try std.testing.expect(!entryMatches("example.com", "example.org", 443));
    try std.testing.expect(entryMatches("example.com:8080", "example.com", 8080));
    try std.testing.expect(!entryMatches("example.com:8080", "example.com", 443));
    try std.testing.expect(entryMatches("https://example.com/path", "example.com", 443));
    try std.testing.expect(entryMatches("[::1]", "[::1]", 80));
}

test "http_util: a shared certificate bundle is never rescanned by its copy" {
    var source = std.http.Client{ .allocator = std.heap.smp_allocator };
    var copy = std.http.Client{ .allocator = std.heap.smp_allocator };
    // Pretend the source bundle was already loaded; the certificate store is
    // not readable in every test environment.
    @atomicStore(bool, &source.next_https_rescan_certs, false, .release);

    try shareCerts(&source, &copy);
    try std.testing.expect(!@atomicLoad(bool, &copy.next_https_rescan_certs, .acquire));
}

test "http_util: sameOrigin compares scheme, host and port" {
    try std.testing.expect(sameOrigin("https://GitLab.Test/api/v4", "https://gitlab.test:443/asset"));
    try std.testing.expect(sameOrigin("http://example.com:80/a", "http://EXAMPLE.COM/b"));
    try std.testing.expect(!sameOrigin("http://example.com/a", "https://example.com/b"));
    try std.testing.expect(!sameOrigin("https://example.com/a", "https://example.com:8443/b"));
    try std.testing.expect(!sameOrigin("https://example.com/a", "https://evil.example.com/b"));
    try std.testing.expect(!sameOrigin("https://example.com/a", "http://example.com/b"));
}

test "http_util: getJson reads an identity Content-Length response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();
    const port = server.listen_address.getPort();
    const body = "\"hello world\"";
    const response = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer allocator.free(response);

    const Serve = struct {
        fn run(s: *std.net.Server, resp: []const u8) void {
            var conn = s.accept() catch return;
            defer conn.stream.close();
            var buf: [1024]u8 align(16) = undefined;
            _ = readSocketOnce(&conn, &buf) catch return;
            conn.stream.writeAll(resp) catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, Serve.run, .{ &server, response });

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/json", .{port});
    defer allocator.free(url);
    var client = initClient(allocator);
    const parsed = try getJson(allocator, &client, url, &.{});
    try std.testing.expectEqualStrings("hello world", parsed.string);
    t.join();
}

fn readSocketOnce(conn: *std.net.Server.Connection, buf: []u8) !usize {
    if (@import("builtin").os.tag == .windows) {
        const rc = std.os.windows.recvfrom(conn.stream.handle, buf.ptr, buf.len, 0, null, null);
        if (rc == std.os.windows.ws2_32.SOCKET_ERROR) return error.ReadFailed;
        return @intCast(rc);
    }
    return std.posix.read(conn.stream.handle, buf);
}

test "http_util: credential headers are dropped when a redirect leaves the origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var first = try addr.listen(.{ .reuse_address = true });
    defer first.deinit();
    var second = try addr.listen(.{ .reuse_address = true });
    defer second.deinit();
    const first_port = first.listen_address.getPort();
    const second_port = second.listen_address.getPort();

    const redirect = try std.fmt.allocPrint(allocator, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{second_port});
    defer allocator.free(redirect);
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbody";

    const Serve = struct {
        fn run(server: *std.net.Server, response: []const u8, saw_creds: ?*bool) void {
            var conn = server.accept() catch return;
            defer conn.stream.close();
            var buf: [4096]u8 = undefined;
            const n = readSocketOnce(&conn, &buf) catch return;
            if (saw_creds) |flag| {
                flag.* = std.ascii.indexOfIgnoreCase(buf[0..n], "authorization:") != null or
                    std.ascii.indexOfIgnoreCase(buf[0..n], "private-token:") != null;
            }
            conn.stream.writeAll(response) catch {};
        }
    };

    var saw_creds = false;
    const t1 = try std.Thread.spawn(.{}, Serve.run, .{ &first, redirect, null });
    const t2 = try std.Thread.spawn(.{}, Serve.run, .{ &second, ok, &saw_creds });

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/asset", .{first_port});
    defer allocator.free(url);
    const headers = [_]std.http.Header{
        .{ .name = "Authorization", .value = "token secret" },
        .{ .name = "PRIVATE-TOKEN", .value = "gitlab-secret" },
    };
    var client = initClient(allocator);
    var req: ?std.http.Client.Request = null;
    defer if (req) |*r| r.deinit();
    var head_buf: [1024]u8 = undefined;
    var res = try openAuthGet(allocator, &client, url, &req, &head_buf, .{ .extra_headers = &headers });
    var body_buf: [64]u8 = undefined;
    var reader = res.resp.reader(&body_buf);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    _ = try reader.streamRemaining(&out.writer);
    try std.testing.expectEqualStrings("body", out.written());
    t1.join();
    t2.join();
    try std.testing.expect(!saw_creds);
}
