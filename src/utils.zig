const std = @import("std");

pub fn getOsKeywords() []const []const u8 {
    const builtin = @import("builtin");
    const os = builtin.os.tag;
    return switch (os) {
        .windows => &[_][]const u8{ "windows", "win", "win32", "win64", "winnt" },
        .linux => &[_][]const u8{ "linux", "linux32", "linux64" },
        .macos => &[_][]const u8{ "darwin", "macos", "macosx", "osx", "mac", "apple" },
        .freebsd => &[_][]const u8{"freebsd"},
        .openbsd => &[_][]const u8{"openbsd"},
        .netbsd => &[_][]const u8{"netbsd"},
        else => &[_][]const u8{ @tagName(os) },
    };
}

/// Go config.GetOS(): [GOOS] plus "win" on windows.
pub fn getGoOS() []const []const u8 {
    const builtin = @import("builtin");
    return switch (builtin.os.tag) {
        .windows => &[_][]const u8{ "windows", "win" },
        else => &[_][]const u8{@tagName(builtin.os.tag)},
    };
}

/// Go config.GetArch(): [GOARCH] plus x86_64 and x64 on amd64.
pub fn getGoArch() []const []const u8 {
    const builtin = @import("builtin");
    return switch (builtin.cpu.arch) {
        .x86_64 => &[_][]const u8{ "amd64", "x86_64", "x64" },
        else => &[_][]const u8{@tagName(builtin.cpu.arch)},
    };
}

/// Go config.GetOSSpecificExtensions().
pub fn getGoOsSpecificExtensions() []const []const u8 {
    const builtin = @import("builtin");
    return switch (builtin.os.tag) {
        .linux => &[_][]const u8{"AppImage"},
        .windows => &[_][]const u8{"exe"},
        else => &[_][]const u8{},
    };
}

pub fn getArchKeywords() []const []const u8 {
    const builtin = @import("builtin");
    const arch = builtin.cpu.arch;
    return switch (arch) {
        .x86_64 => &[_][]const u8{ "amd64", "x86_64", "x64" },
        .aarch64 => &[_][]const u8{ "arm64", "aarch64" },
        else => &[_][]const u8{ @tagName(arch) },
    };
}

/// Strips a literal prefix, returning null when the string does not start
/// with it (0.15.2 has no std.mem.trimPrefix).
pub fn stripPrefix(s: []const u8, prefix: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, s, prefix)) return s[prefix.len..];
    return null;
}
