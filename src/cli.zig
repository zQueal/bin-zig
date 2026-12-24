//! CLI output formatting mirroring the reference implementation's look:
//! caarlos0/log v0.6.2 line style (`  • ` info / `  ⨯ ` error, bold colored
//! level symbols on stderr) and fatih/color message segments (yellow/green
//! versions, magenta-italic list headers) on stdout.

const std = @import("std");

/// Runtime debug-log gate (set from `--debug`).
pub var debug_enabled = false;

/// Color for the log level symbol (stderr writer, colorprofile behavior).
var log_color_enabled = false;
/// Color for fatih/color message segments (stdout writer).
var msg_color_enabled = false;

var global_arena: std.heap.ArenaAllocator = undefined;
var global_allocator: std.mem.Allocator = undefined;

/// Initializes color support and the formatting arena. Mirrors the reference:
/// CI / CLICOLOR_FORCE / FORCE_COLOR force color on, NO_COLOR and
/// TERM=dumb force it off, otherwise it depends on whether the stream is a TTY.
pub fn init(env: std.process.EnvMap) void {
    global_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    global_allocator = global_arena.allocator();

    const forced = env.get("CI") != null or
        (env.get("CLICOLOR_FORCE") orelse "").len > 0 or
        (env.get("FORCE_COLOR") orelse "").len > 0;
    const disabled = env.get("NO_COLOR") != null or
        std.mem.eql(u8, env.get("TERM") orelse "", "dumb");

    log_color_enabled = !disabled and (forced or std.fs.File.stderr().isTty());
    msg_color_enabled = !disabled and (forced or std.fs.File.stdout().isTty());
}

fn colorize(enabled: bool, code: []const u8, s: []const u8) []const u8 {
    if (!enabled) return s;
    // Color wrappers are built from the shared arena, which is not thread-safe.
    // Version-check and update workers format colored output too.
    color_mutex.lock();
    defer color_mutex.unlock();
    return std.fmt.allocPrint(global_allocator, "\x1b[{s}m{s}\x1b[0m", .{ code, s }) catch s;
}

var color_mutex: std.Thread.Mutex = .{};

/// fatih/color.FgYellow (33) — current version in update lines.
pub fn yellow(s: []const u8) []const u8 {
    return colorize(msg_color_enabled, "33", s);
}

/// fatih/color.FgGreen (32) — new version in update lines, "OK" status.
pub fn green(s: []const u8) []const u8 {
    return colorize(msg_color_enabled, "32", s);
}

/// fatih/color.FgRed (31) — "missing ..." status.
pub fn red(s: []const u8) []const u8 {
    return colorize(msg_color_enabled, "31", s);
}

/// fatih/color FgMagenta + Italic (35;3) — list headers.
pub fn magentaItalic(s: []const u8) []const u8 {
    return colorize(msg_color_enabled, "35;3", s);
}

/// Serializes all stderr output: the log formatter allocates from a shared
/// arena and writes to stderr from worker threads during parallel updates, so
/// both the allocation and the write must be mutually exclusive.
var stderr_mutex: std.Thread.Mutex = .{};

/// Log renderer matching caarlos0/log v0.6.2:
///   "  • " (info/debug/warn) or "  ⨯ " (error), bold-colored, then message.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @TypeOf(.enum_literal),
    comptime format: []const u8,
    args: anytype,
) void {
    _ = scope;
    if (level == .debug and !debug_enabled) return;

    stderr_mutex.lock();
    defer stderr_mutex.unlock();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(global_allocator);
    const w = out.writer(global_allocator);

    const symbol: []const u8 = if (level == .err) "⨯" else "•";
    if (log_color_enabled) {
        const code: []const u8 = switch (level) {
            .err => "1;91",
            .warn => "1;93",
            .info => "1;94",
            .debug => "1;97",
        };
        w.print("\x1b[{s}m  {s}\x1b[0m ", .{ code, symbol }) catch return;
    } else {
        w.print("  {s} ", .{symbol}) catch return;
    }
    w.print(format, args) catch return;
    w.print("\n", .{}) catch return;
    writeStderrLocked(out.items);
}

/// Renders the final "command failed" error line the way the reference does:
/// `  ⨯ <message>` padded to 48 columns, then ` error=<message>` with the key
/// styled like the level symbol.
pub fn errorLine(message: []const u8, err_msg: []const u8) void {
    stderr_mutex.lock();
    defer stderr_mutex.unlock();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(global_allocator);
    const w = out.writer(global_allocator);

    if (log_color_enabled) {
        w.print("\x1b[1;91m  ⨯\x1b[0m {s}", .{message}) catch return;
    } else {
        w.print("  ⨯ {s}", .{message}) catch return;
    }
    if (message.len < 48) {
        var i: usize = message.len;
        while (i < 48) : (i += 1) w.writeAll(" ") catch return;
    }
    if (log_color_enabled) {
        w.print(" \x1b[1;91merror\x1b[0m={s}\n", .{err_msg}) catch return;
    } else {
        w.print(" error={s}\n", .{err_msg}) catch return;
    }
    writeStderrLocked(out.items);
}

/// Writes a raw line to stderr (used for the unknown-command message, which
/// the reference prints to stderr without any log prefix).
pub fn stderrLine(comptime format: []const u8, args: anytype) void {
    stderr_mutex.lock();
    defer stderr_mutex.unlock();

    var out = std.ArrayList(u8).empty;
    defer out.deinit(global_allocator);
    const w = out.writer(global_allocator);
    w.print(format, args) catch return;
    writeStderrLocked(out.items);
}

/// Writes UTF-8 bytes to stderr. On Windows, when stderr is a real console,
/// the bytes are converted to UTF-16 and written via WriteConsoleW so that
/// non-ASCII glyphs (•, ⨯) render correctly regardless of the console code
/// page (raw UTF-8 bytes would be decoded as CP-437/CP-850 and mojibake).
/// Pipes and files keep the raw bytes (identical to the reference output).
/// Callers must hold stderr_mutex.
fn writeStderrLocked(bytes: []const u8) void {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) {
        const w = std.os.windows;
        const handle = w.GetStdHandle(w.STD_ERROR_HANDLE) catch {
            return writeStderrRaw(bytes);
        };
        var mode: w.DWORD = 0;
        if (w.kernel32.GetConsoleMode(handle, &mode) != 0) {
            const wide = std.unicode.utf8ToUtf16LeAlloc(global_allocator, bytes) catch {
                return writeStderrRaw(bytes);
            };
            defer global_allocator.free(wide);
            var written: w.DWORD = 0;
            _ = w.kernel32.WriteConsoleW(handle, wide.ptr, @intCast(wide.len), &written, null);
            return;
        }
    }
    writeStderrRaw(bytes);
}

fn writeStderrRaw(bytes: []const u8) void {
    const file = std.fs.File.stderr();
    var buf: [1]u8 = undefined;
    var w = file.writer(&buf);
    w.interface.writeAll(bytes) catch return;
    w.interface.flush() catch return;
}
