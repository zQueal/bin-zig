const std = @import("std");
const assets = @import("assets.zig");
const http_util = @import("http_util.zig");
const providers = @import("providers.zig");

pub const GitHub = struct {
    owner: []const u8,
    repo: []const u8,
    tag: []const u8,
    token: []const u8,
    filter: []const u8,
    api_base: []const u8,
    /// Raw path segment list used to build URLs (keeps hostname).
    host: []const u8,

    /// Mirrors newGitHub: parses owner/repo/tag from the URL path.
    pub fn init(allocator: std.mem.Allocator, uri: std.Uri, provider_name: []const u8) !GitHub {
        _ = provider_name;
        var segments = std.ArrayList([]const u8).empty;
        defer segments.deinit(allocator);
        var it = std.mem.splitScalar(u8, providers.Provider.pathString(uri), '/');
        while (it.next()) |seg| {
            if (seg.len > 0) try segments.append(allocator, seg);
        }
        if (segments.items.len < 2) {
            std.log.debug("error parsing Github URL, can't find owner and repo", .{});
            return error.InvalidURL;
        }

        var tag: []const u8 = "";
        var repo = segments.items[1];
        // specific releases URL: /owner/repo/releases/tag/v0.1 or /releases/download/v0.1
        if (std.mem.indexOf(u8, providers.Provider.pathString(uri), "/releases/") != null) {
            for (segments.items, 0..) |seg, i| {
                if (std.mem.eql(u8, seg, "releases")) {
                    var parts = std.ArrayList([]const u8).empty;
                    defer parts.deinit(allocator);
                    if (i + 2 > segments.items.len) break;
                    for (segments.items[i + 2 ..]) |p| try parts.append(allocator, p);
                    tag = try std.mem.join(allocator, "/", parts.items);
                    break;
                }
            }
        }

        // Zig extension (update-bug fix, never upstreamed): the URL may carry a
        // pinned version as user/repo@tag. Split the tag off the repo name with
        // lastIndexOfScalar so repo names containing '@' keep working.
        if (tag.len == 0) {
            if (std.mem.lastIndexOfScalar(u8, repo, '@')) |at_idx| {
                tag = repo[at_idx + 1 ..];
                repo = repo[0..at_idx];
            }
        }

        // filter query param (glob over release tags)
        var filter: []const u8 = "";
        if (providers.Provider.queryString(uri)) |q| {
            var qit = std.mem.splitScalar(u8, q, '&');
            while (qit.next()) |pair| {
                if (std.mem.startsWith(u8, pair, "filter=")) {
                    filter = try allocator.dupe(u8, pair["filter=".len..]);
                }
            }
        }

        // GHES support
        const ghes_base = std.process.getEnvVarOwned(allocator, "GHES_BASE_URL") catch "";
        defer if (ghes_base.len > 0) allocator.free(ghes_base);
        const ghes_upload = std.process.getEnvVarOwned(allocator, "GHES_UPLOAD_URL") catch "";
        defer if (ghes_upload.len > 0) allocator.free(ghes_upload);
        const ghes_auth = std.process.getEnvVarOwned(allocator, "GHES_AUTH_TOKEN") catch "";
        defer if (ghes_auth.len > 0) allocator.free(ghes_auth);
        const ghes = ghes_base.len > 0 and ghes_upload.len > 0 and ghes_auth.len > 0;

        var token = try getGithubToken(allocator);
        // gh CLI fallback (marcosnils/bin#321): when no token env var is set and
        // this is not GHES, reuse a logged-in gh CLI's token. GHES always uses
        // GHES_AUTH_TOKEN, never the public github.com token.
        if (token.len == 0 and !ghes) {
            token = ghCliToken();
        }

        var api_base: []const u8 = "https://api.github.com";
        var final_token = token;
        if (ghes) {
            api_base = try std.fmt.allocPrint(allocator, "{s}/api/v3", .{ghes_base});
            final_token = ghes_auth;
        }

        return .{
            .owner = try allocator.dupe(u8, segments.items[0]),
            .repo = try allocator.dupe(u8, repo),
            .tag = tag,
            .token = final_token,
            .filter = filter,
            .api_base = api_base,
            .host = providers.Provider.hostString(uri) orelse "",
        };
    }

    pub fn getID() []const u8 {
        return "github";
    }

    pub fn fetchRelease(self: *const GitHub, allocator: std.mem.Allocator, client: *std.http.Client, opts: providers.FetchOpts) !providers.Release {
        var release_json: std.json.Value = undefined;
        var tag = self.tag;
        if (opts.version.len > 0) tag = opts.version;

        if (tag.len > 0) {
            std.log.info("Getting {s} release for {s}/{s}", .{ tag, self.owner, self.repo });
            const enc_tag = try http_util.encodePathSegment(allocator, tag);
            const url = try std.fmt.allocPrint(allocator, "{s}/repos/{s}/{s}/releases/tags/{s}", .{ self.api_base, self.owner, self.repo, enc_tag });
            defer allocator.free(url);
            release_json = try http_util.getJson(allocator, client, url, self.authHeaders(allocator));
        } else if (self.filter.len > 0) {
            std.log.info("Getting latest release matching \"{s}\" for {s}/{s}", .{ self.filter, self.owner, self.repo });
            release_json = try self.findLatestMatchingRelease(allocator, client);
        } else {
            std.log.info("Getting latest release for {s}/{s}", .{ self.owner, self.repo });
            const url = try std.fmt.allocPrint(allocator, "{s}/repos/{s}/{s}/releases/latest", .{ self.api_base, self.owner, self.repo });
            defer allocator.free(url);
            release_json = http_util.getJson(allocator, client, url, self.authHeaders(allocator)) catch |err| switch (err) {
                error.RequestFailed => {
                    std.log.err("repository {s}/{s} does not have releases", .{ self.owner, self.repo });
                    return error.NoReleases;
                },
                else => return err,
            };
        }

        if (release_json != .object) return error.InvalidResponse;
        var version: []const u8 = "";
        var html_url: []const u8 = "";
        if (release_json.object.get("tag_name")) |t| {
                    if (t == .string) {
                        version = t.string;
                    }
                }
        if (release_json.object.get("html_url")) |h| {
                    if (h == .string) {
                        html_url = h.string;
                    }
                }

        var candidates = std.ArrayList(assets.Asset).empty;
        defer candidates.deinit(allocator);
        if (release_json.object.get("assets")) |a| {
            if (a == .array) {
                for (a.array.items) |item| {
                    if (item != .object) continue;
                    var name: []const u8 = "";
                    var durl: []const u8 = "";
                    if (item.object.get("name")) |n| {
                    if (n == .string) {
                        name = n.string;
                    }
                }
                    if (item.object.get("browser_download_url")) |u| {
                    if (u == .string) {
                        durl = u.string;
                    }
                }
                    if (name.len > 0 and durl.len > 0) {
                        try candidates.append(allocator, .{ .name = try allocator.dupe(u8, name), .url = try allocator.dupe(u8, durl) });
                    }
                }
            }
        }

        return .{
            .version = try allocator.dupe(u8, version),
            .latest_url = try allocator.dupe(u8, html_url),
            .repo_name = self.repo,
            .assets = try candidates.toOwnedSlice(allocator),
        };
    }

    pub fn getLatestVersion(self: *const GitHub, allocator: std.mem.Allocator, client: *std.http.Client) !providers.Latest {
        std.log.debug("Getting latest release for {s}/{s}", .{ self.owner, self.repo });
        var release_json: std.json.Value = undefined;
        if (self.filter.len > 0) {
            release_json = try self.findLatestMatchingRelease(allocator, client);
        } else {
            const url = try std.fmt.allocPrint(allocator, "{s}/repos/{s}/{s}/releases/latest", .{ self.api_base, self.owner, self.repo });
            defer allocator.free(url);
            release_json = try http_util.getJson(allocator, client, url, self.authHeaders(allocator));
        }
        if (release_json != .object) return error.InvalidResponse;
        var version: []const u8 = "";
        var html_url: []const u8 = "";
        if (release_json.object.get("tag_name")) |t| {
                    if (t == .string) {
                        version = t.string;
                    }
                }
        if (release_json.object.get("html_url")) |h| {
                    if (h == .string) {
                        html_url = h.string;
                    }
                }
        return .{ .version = try allocator.dupe(u8, version), .url = try self.urlWithFilter(allocator, html_url) };
    }

    /// Re-attaches the release filter to the URL that callers persist (`bin
    /// update` writes it into the config), so a filtered repo keeps selecting the
    /// same artefact on later runs instead of falling back to the repository's
    /// latest release. The reference does the same (marcosnils/bin#302).
    fn urlWithFilter(self: *const GitHub, allocator: std.mem.Allocator, raw_url: []const u8) ![]const u8 {
        if (self.filter.len == 0) return allocator.dupe(u8, raw_url);
        const sep: []const u8 = if (std.mem.indexOfScalar(u8, raw_url, '?')) |_| "&" else "?";
        return std.fmt.allocPrint(allocator, "{s}{s}filter={s}", .{ raw_url, sep, self.filter });
    }

    fn findLatestMatchingRelease(self: *const GitHub, allocator: std.mem.Allocator, client: *std.http.Client) !std.json.Value {
        var page: usize = 1;
        while (true) {
            const url = try std.fmt.allocPrint(allocator, "{s}/repos/{s}/{s}/releases?per_page=30&page={d}", .{ self.api_base, self.owner, self.repo, page });
            defer allocator.free(url);
            const val = try http_util.getJson(allocator, client, url, self.authHeaders(allocator));
            if (val != .array) return error.InvalidResponse;
            for (val.array.items) |r| {
                if (r != .object) continue;
                var tag_name: []const u8 = "";
                if (r.object.get("html_url")) |h| {
                    if (h == .string) {
                        tag_name = std.fs.path.basename(h.string);
                    }
                }
                if (std.mem.eql(u8, tag_name, "")) continue;
                if (globMatch(self.filter, tag_name)) {
                    return r;
                }
            }
            if (val.array.items.len < 30) break;
            page += 1;
        }
        std.log.err("no release matching \"{s}\" found for {s}/{s}", .{ self.filter, self.owner, self.repo });
        return error.NoMatchingRelease;
    }

    fn authHeaders(self: *const GitHub, allocator: std.mem.Allocator) []const std.http.Header {
        if (self.token.len == 0) {
            return &.{
                .{ .name = "Accept", .value = "application/vnd.github.v3+json" },
            };
        }
        const headers = allocator.alloc(std.http.Header, 2) catch return &.{};
        headers[0] = .{ .name = "Accept", .value = "application/vnd.github.v3+json" };
        const auth = std.fmt.allocPrint(allocator, "token {s}", .{self.token}) catch {
            return &.{};
        };
        headers[1] = .{ .name = "Authorization", .value = auth };
        return headers;
    }

    /// Extra headers for asset downloads. download.zig moves Authorization into
    /// the request headers, and http_util.openAuthGet drops it off-origin
    /// (upstream #337).
    pub fn downloadHeaders(self: *const GitHub, allocator: std.mem.Allocator, asset_url: []const u8) []const std.http.Header {
        const accept = &[_]std.http.Header{.{ .name = "Accept", .value = "application/octet-stream" }};
        if (self.token.len == 0 or !http_util.sameOrigin(asset_url, self.api_base)) {
            return accept;
        }
        const headers = allocator.alloc(std.http.Header, 2) catch return &.{};
        headers[0] = accept[0];
        const auth = std.fmt.allocPrint(allocator, "token {s}", .{self.token}) catch return &.{};
        headers[1] = .{ .name = "Authorization", .value = auth };
        return headers;
    }
};

fn getGithubToken(allocator: std.mem.Allocator) ![]const u8 {
    var env = try std.process.getEnvMap(allocator);
    return tokenFromEnv(&env);
}

/// Token precedence of the reference: GITHUB_AUTH_TOKEN wins over GITHUB_TOKEN.
fn tokenFromEnv(env: *const std.process.EnvMap) []const u8 {
    if (env.get("GITHUB_AUTH_TOKEN")) |t| {
        if (t.len > 0) return t;
    }
    if (env.get("GITHUB_TOKEN")) |t| {
        if (t.len > 0) return t;
    }
    return "";
}

/// Resolves the public github.com token for callers that are not a provider
/// (the `info` command): environment variables first, then the gh CLI.
pub fn defaultToken(allocator: std.mem.Allocator) ![]const u8 {
    var env = try std.process.getEnvMap(allocator);
    const env_token = tokenFromEnv(&env);
    if (env_token.len > 0) return env_token;
    return ghCliToken();
}

/// ghCLIToken returns the github.com token of a logged-in gh CLI, or "" when gh
/// is not installed or not logged in. The result is cached so commands that
/// create many providers (`bin update`) run gh only once.
var gh_token_mutex: std.Thread.Mutex = .{};
var gh_token_cached: ?[]const u8 = null;

fn ghCliToken() []const u8 {
    // Keep the test suite hermetic: it must not depend on a developer's gh
    // login or spawn processes it does not control.
    if (@import("builtin").is_test) return "";
    gh_token_mutex.lock();
    defer gh_token_mutex.unlock();
    if (gh_token_cached) |t| return t;
    const token = readGhCliToken() orelse "";
    gh_token_cached = token;
    return token;
}

const gh_timeout_ns = 5 * std.time.ns_per_s;

const GhCommand = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    out: []const u8 = &.{},
    err: ?anyerror = null,

    fn execute(self: *GhCommand) void {
        const result = std.process.Child.run(.{
            .allocator = http_util.processAllocator(),
            .argv = &[_][]const u8{ "gh", "auth", "token", "--hostname", "github.com" },
            .max_output_bytes = 64 * 1024,
        }) catch |err| {
            self.err = err;
            self.done.store(true, .release);
            return;
        };
        if (result.term != .Exited or result.term.Exited != 0) {
            self.err = error.GhAuthFailed;
            http_util.processAllocator().free(result.stdout);
        } else {
            self.out = std.mem.trim(u8, result.stdout, " \t\r\n");
        }
        http_util.processAllocator().free(result.stderr);
        self.done.store(true, .release);
    }
};

/// Runs `gh auth token` on its own thread so a hung gh cannot block bin. The
/// goroutine equivalent is bounded by exec.CommandContext in the reference.
fn readGhCliToken() ?[]const u8 {
    const state = http_util.processAllocator().create(GhCommand) catch return null;
    state.* = .{};
    const thread = std.Thread.spawn(.{}, GhCommand.execute, .{state}) catch return null;

    var waited: u64 = 0;
    while (!state.done.load(.acquire)) {
        if (waited >= gh_timeout_ns) {
            thread.detach();
            std.log.debug("Not using gh CLI token: gh auth token timed out", .{});
            return null;
        }
        std.Thread.sleep(20 * std.time.ns_per_ms);
        waited += 20 * std.time.ns_per_ms;
    }
    thread.join();

    if (state.err) |err| {
        std.log.debug("Not using gh CLI token: {s}", .{@errorName(err)});
        return null;
    }
    if (state.out.len == 0) return null;
    std.log.debug("Using GitHub token from gh CLI", .{});
    return state.out;
}

/// Minimal glob used for the github ?filter= release-tag matching.
fn globMatch(pattern: []const u8, name: []const u8) bool {
    // Reuse assets.zig's glob matcher via a public wrapper.
    return assets.globMatch(pattern, name);
}

// A ?filter= URL has to keep its filter in the URL that `bin update` persists,
// otherwise the next run falls back to the repository's latest release
// (marcosnils/bin#302).
test "github: the persisted URL keeps a release filter" {
    // GitHub.init dupes the parts it parses out of the URI, so an arena keeps
    // this test from tripping the testing allocator's leak check.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const filtered = try GitHub.init(allocator, try std.Uri.parse("https://github.com/marcosnils/bin?filter=nightly-*"), "github");
    const with_filter = try filtered.urlWithFilter(allocator, "https://github.com/marcosnils/bin/releases/tag/nightly-1");
    try std.testing.expectEqualStrings(
        "https://github.com/marcosnils/bin/releases/tag/nightly-1?filter=nightly-*",
        with_filter,
    );

    const plain = try GitHub.init(allocator, try std.Uri.parse("https://github.com/marcosnils/bin"), "github");
    const unchanged = try plain.urlWithFilter(allocator, "https://github.com/marcosnils/bin/releases/tag/v0.29.3");
    try std.testing.expectEqualStrings("https://github.com/marcosnils/bin/releases/tag/v0.29.3", unchanged);
}

// GITHUB_AUTH_TOKEN wins over GITHUB_TOKEN, and an empty value does not shadow
// the other one (marcosnils/bin#321).
test "github: token env precedence" {
    var env = std.process.EnvMap.init(std.testing.allocator);
    defer env.deinit();

    try std.testing.expectEqualStrings("", tokenFromEnv(&env));

    try env.put("GITHUB_TOKEN", "from-github-token");
    try std.testing.expectEqualStrings("from-github-token", tokenFromEnv(&env));

    try env.put("GITHUB_AUTH_TOKEN", "from-auth-token");
    try std.testing.expectEqualStrings("from-auth-token", tokenFromEnv(&env));

    try env.put("GITHUB_AUTH_TOKEN", "");
    try std.testing.expectEqualStrings("from-github-token", tokenFromEnv(&env));
}

test "github: download token is scoped to the API origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const p = GitHub{
        .owner = "o", .repo = "r", .tag = "", .token = "secret",
        .filter = "", .api_base = "https://ghes.test/api/v3", .host = "ghes.test",
    };
    const same = p.downloadHeaders(allocator, "https://ghes.test/asset");
    try std.testing.expectEqual(@as(usize, 2), same.len);
    const other = p.downloadHeaders(allocator, "https://cdn.test/asset");
    try std.testing.expectEqual(@as(usize, 1), other.len);
}
