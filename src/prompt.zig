const std = @import("std");
const options = @import("options.zig");

/// Confirm prints a confirmation prompt for the given message and waits for
/// the user's input (mirrors prompt.Confirm: empty / y / yes continue,
/// anything else aborts with error.CommandAborted).
pub fn confirm(message: []const u8) !void {
    var out_buf: [1]u8 = undefined;
    var out = std.fs.File.stdout().writer(&out_buf);
    try out.interface.print("\n{s} [Y/n] ", .{message});
    try out.interface.flush();

    const line = try options.readLine(std.heap.page_allocator) orelse return error.InvalidInput;
    defer std.heap.page_allocator.free(line);
    const response = std.mem.trim(u8, line, " \t\r\n");

    if (response.len == 0 or std.ascii.eqlIgnoreCase(response, "y") or std.ascii.eqlIgnoreCase(response, "yes")) {
        return;
    }
    return error.CommandAborted;
}
