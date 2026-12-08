//! Terminal SGR style parser and highlight theme.

const std = @import("std");

pub const Role = enum {
    normal,
    command,
    @"error",
    keyword,
    operator,
    redirect,
    string,
    variable,
    substitution,
    comment,
    path,
    argument,
    assignment,
    suggestion,
};

pub const RoleSpec = struct {
    name: []const u8,
    role: Role,
    default: []const u8,
};

pub const role_names = [_]RoleSpec{
    .{ .name = "command", .role = .command, .default = "green" },
    .{ .name = "error", .role = .@"error", .default = "red" },
    .{ .name = "keyword", .role = .keyword, .default = "magenta" },
    .{ .name = "operator", .role = .operator, .default = "magenta" },
    .{ .name = "redirect", .role = .redirect, .default = "magenta" },
    .{ .name = "string", .role = .string, .default = "yellow" },
    .{ .name = "variable", .role = .variable, .default = "cyan" },
    .{ .name = "substitution", .role = .substitution, .default = "magenta" },
    .{ .name = "comment", .role = .comment, .default = "brightblack" },
    .{ .name = "path", .role = .path, .default = "underline" },
    .{ .name = "argument", .role = .argument, .default = "none" },
    .{ .name = "assignment", .role = .assignment, .default = "blue" },
    .{ .name = "suggest", .role = .suggestion, .default = "brightblack" },
};

const colors = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };

pub const StyleError = error{
    BadStyle,
    OutOfMemory,
};

fn colorIndex(name: []const u8) ?usize {
    for (colors, 0..) |c, i| {
        if (std.mem.eql(u8, c, name)) return i;
    }
    return null;
}

/// Turns a style like `red,bold` or `#ff8800,underline` into an SGR sequence.
pub fn parseStyle(allocator: std.mem.Allocator, spec: []const u8) StyleError![]u8 {
    var codes: std.ArrayList([]u8) = .empty;
    defer {
        for (codes.items) |c| allocator.free(c);
        codes.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        const bg = std.mem.startsWith(u8, part, "bg=");
        const name = if (bg) part[3..] else part;
        const base: usize = if (bg) 40 else 30;

        if (colorIndex(name)) |idx| {
            try codes.append(allocator, try std.fmt.allocPrint(allocator, "{d}", .{base + idx}));
        } else if (std.mem.startsWith(u8, name, "bright")) {
            const idx = colorIndex(name[6..]) orelse return error.BadStyle;
            try codes.append(allocator, try std.fmt.allocPrint(allocator, "{d}", .{base + 60 + idx}));
        } else if (name.len > 0 and name[0] == '#') {
            const hex = name[1..];
            if (hex.len != 6) return error.BadStyle;
            const v = std.fmt.parseInt(u32, hex, 16) catch return error.BadStyle;
            try codes.append(allocator, try std.fmt.allocPrint(allocator, "{d};2;{d};{d};{d}", .{ base + 8, v >> 16, (v >> 8) & 0xff, v & 0xff }));
        } else if (std.fmt.parseInt(u8, name, 10)) |n| {
            try codes.append(allocator, try std.fmt.allocPrint(allocator, "{d};5;{d}", .{ base + 8, n }));
        } else |_| {
            if (std.mem.eql(u8, name, "none") or std.mem.eql(u8, name, "normal")) {
                // no code
            } else if (std.mem.eql(u8, name, "bold")) {
                try codes.append(allocator, try allocator.dupe(u8, "1"));
            } else if (std.mem.eql(u8, name, "dim")) {
                try codes.append(allocator, try allocator.dupe(u8, "2"));
            } else if (std.mem.eql(u8, name, "italic")) {
                try codes.append(allocator, try allocator.dupe(u8, "3"));
            } else if (std.mem.eql(u8, name, "underline")) {
                try codes.append(allocator, try allocator.dupe(u8, "4"));
            } else if (std.mem.eql(u8, name, "reverse")) {
                try codes.append(allocator, try allocator.dupe(u8, "7"));
            } else {
                return error.BadStyle;
            }
        }
    }

    if (codes.items.len == 0) return try allocator.dupe(u8, "");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x1b[");
    for (codes.items, 0..) |c, i| {
        if (i > 0) try out.append(allocator, ';');
        try out.appendSlice(allocator, c);
    }
    try out.append(allocator, 'm');
    return try out.toOwnedSlice(allocator);
}

pub const Theme = struct {
    allocator: std.mem.Allocator,
    sgr: [@typeInfo(Role).@"enum".field_names.len][]u8,

    pub fn init(allocator: std.mem.Allocator, overrides: *const std.StringHashMapUnmanaged([]u8)) !Theme {
        var sgr: [@typeInfo(Role).@"enum".field_names.len][]u8 = undefined;
        for (&sgr) |*slot| slot.* = &.{};
        errdefer {
            for (sgr) |s| if (s.len > 0) allocator.free(s);
        }
        sgr[@backingInt(Role.normal)] = try allocator.dupe(u8, "");
        for (role_names) |spec| {
            const val = overrides.get(spec.name) orelse spec.default;
            sgr[@backingInt(spec.role)] = parseStyle(allocator, val) catch try allocator.dupe(u8, "");
        }
        return .{ .allocator = allocator, .sgr = sgr };
    }

    pub fn initDefault(allocator: std.mem.Allocator) !Theme {
        const empty: std.StringHashMapUnmanaged([]u8) = .empty;
        return init(allocator, &empty);
    }

    pub fn deinit(self: *Theme) void {
        for (self.sgr) |s| self.allocator.free(s);
    }

    pub fn get(self: *const Theme, role: Role) []const u8 {
        return self.sgr[@backingInt(role)];
    }
};

test "styles" {
    const a = std.testing.allocator;
    const s1 = try parseStyle(a, "red");
    defer a.free(s1);
    try std.testing.expectEqualStrings("\x1b[31m", s1);

    const s2 = try parseStyle(a, "brightblack,bold");
    defer a.free(s2);
    try std.testing.expectEqualStrings("\x1b[90;1m", s2);

    const s3 = try parseStyle(a, "#ff8000");
    defer a.free(s3);
    try std.testing.expectEqualStrings("\x1b[38;2;255;128;0m", s3);

    const s4 = try parseStyle(a, "bg=blue,208");
    defer a.free(s4);
    try std.testing.expectEqualStrings("\x1b[44;38;5;208m", s4);

    const s5 = try parseStyle(a, "none");
    defer a.free(s5);
    try std.testing.expectEqualStrings("", s5);

    try std.testing.expectError(error.BadStyle, parseStyle(a, "purple"));
}
