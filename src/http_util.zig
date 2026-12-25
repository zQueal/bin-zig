//! Small HTTP helpers shared by the providers (GET + JSON with the 0.15.2
//! client flow: sendBodiless -> receiveHead -> decompressing reader).
//! Everything is arena-allocated; callers never free (program-exit cleanup).

const std = @import("std");
const timeout = @import("timeout.zig");

pub const max_json_body = 64 * 1024 * 1024;

/// Authorization must be sent through Request.headers.authorization rather
/// than extra_headers: Zig's client strips privileged headers on cross-domain
/// redirects, so a GitHub token never reaches a signed release-asset CDN URL.
pub const RequestHeaders = struct {
    extra: []const std.http.Header = &.{},
    authorization: ?[]const u8 = null,
};

pub fn splitAuth(allocator: std.mem.Allocator, headers: []const std.http.Header) !RequestHeaders {
    var out = RequestHeaders{};
    var count: usize = 0;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            out.authorization = h.value;
        } else {
            count += 1;
        }
    }
    if (count == headers.len) {
        out.extra = headers;
        return out;
    }
    const filtered = try allocator.alloc(std.http.Header, count);
    var i: usize = 0;
    for (headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            filtered[i] = h;
            i += 1;
        }
    }
    out.extra = filtered;
    return out;
}

/// Builds an HTTP client that honours HTTP_PROXY, HTTPS_PROXY and ALL_PROXY.
/// The 0.15.2 client only reads the environment when asked, so the reference's
/// shared httpclient.Client behaviour needs this explicit call.
pub fn initClient(allocator: std.mem.Allocator) std.http.Client {
    var client = std.http.Client{ .allocator = allocator };
    client.initDefaultProxies(std.heap.smp_allocator) catch |err| {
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

    const bypass = std.heap.smp_allocator.create(std.http.Client) catch return client;
    bypass.* = .{ .allocator = std.heap.smp_allocator };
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
            std.heap.smp_allocator, request_client, url, extra_headers, limit, watch, attempt,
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
    const uri = try std.Uri.parse(url);
    var req = try client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(5),
        .extra_headers = extra_headers,
        .headers = .{
            .user_agent = .{ .override = "bin-cli" },
            // Keep-alive (default): the client pools the connection, so a
            // burst of requests to the same host (e.g. update checks across
            // many binaries) reuses the TCP+TLS connection instead of doing
            // a fresh handshake every time. That reuse is also what turns the
            // peer's own idle-close into a failure here — the std reports
            // `HttpConnectionClosing` when a pooled connection is already gone —
            // so a failed request has to take its connection out of the pool:
            // the retry then runs on a fresh socket instead of the same dead one.
        },
    });
    defer req.deinit();
    defer watch.untrackRequest();
    errdefer timeout.dropConnection(&req);
    watch.trackRequest(&req);
    try req.sendBodiless();

    var head_buf: [2048]u8 = undefined;
    var resp = try req.receiveHead(&head_buf);
    watch.trackRequest(&req); // a redirect swapped in a new connection
    if (resp.head.status != .ok) return error.RequestFailed;

    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var transfer_buffer: [8192]u8 = undefined;
    var reader = resp.readerDecompressing(&transfer_buffer, &decompress, &decompress_buf);
    // Read in chunks so `touch()` measures inactivity across the whole body.
    var list = std.ArrayList(u8).empty;
    errdefer list.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try reader.readSliceShort(&buf);
        if (n == 0) break;
        watch.touch();
        if (list.items.len + n > limit) return error.StreamTooLong;
        try list.appendSlice(allocator, buf[0..n]);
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
