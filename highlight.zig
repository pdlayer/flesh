//! Live syntax highlighting using the same parser that runs commands.

const std = @import("std");
const parser_mod = @import("parser.zig");
const style_mod = @import("style.zig");
const sys = @import("sys.zig");

pub const Role = style_mod.Role;
pub const Features = parser_mod.Features;
pub const TokenKind = parser_mod.TokenKind;
pub const Token = parser_mod.Token;

pub const KnownCommandFn = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, name: []const u8) bool,
};

fn isInner(k: TokenKind) bool {
    return switch (k) {
        .string, .variable, .substitution, .comment => true,
        else => false,
    };
}

fn tokenLessThan(_: void, a: Token, b: Token) bool {
    const ai: u1 = @intFromBool(isInner(a.kind));
    const bi: u1 = @intFromBool(isInner(b.kind));
    if (ai != bi) return ai < bi;
    const alen = a.span.end -| a.span.start;
    const blen = b.span.end -| b.span.start;
    return alen > blen;
}

/// Returns one `Role` per Unicode codepoint of `src`.
pub fn highlightWith(
    allocator: std.mem.Allocator,
    src: []const u8,
    known: KnownCommandFn,
    features: Features,
) ![]Role {
    // Map each byte offset to a codepoint index.
    const byte_to_char = try allocator.alloc(usize, src.len + 1);
    defer allocator.free(byte_to_char);
    var char_count: usize = 0;
    var bi: usize = 0;
    while (bi < src.len) {
        const step = std.unicode.utf8ByteSequenceLength(src[bi]) catch 1;
        const next = @min(bi + step, src.len);
        for (bi..next) |k| byte_to_char[k] = char_count;
        char_count += 1;
        bi = next;
    }
    byte_to_char[src.len] = char_count;

    const roles = try allocator.alloc(Role, char_count);
    errdefer allocator.free(roles);
    @memset(roles, .normal);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var p = try parser_mod.Parser.initWithTokens(allocator, arena.allocator(), src);
    defer p.deinit();
    p.setFeatures(features);
    const parse_ok = if (p.parseAll()) |_| true else |_| false;

    const toks = p.tokens.?.items;
    std.mem.sort(Token, toks, {}, tokenLessThan);

    for (toks) |tok| {
        const b_start = @min(tok.span.start, src.len);
        const b_end = @min(tok.span.end, src.len);
        if (b_start >= b_end) continue;
        const c_start = byte_to_char[b_start];
        const c_end = byte_to_char[b_end];
        if (c_start >= c_end or c_end > roles.len) continue;
        const text = src[b_start..b_end];
        const role: Role = switch (tok.kind) {
            .keyword => .keyword,
            .operator => .operator,
            .redirect => .redirect,
            .assignment => .assignment,
            .string => .string,
            .variable => .variable,
            .substitution => .substitution,
            .comment => .comment,
            .command => blk: {
                if (isHistoryDesignator(text)) break :blk .normal;
                if (try plain(allocator, text)) |name| {
                    defer allocator.free(name);
                    break :blk if (!known.call(known.ctx, name)) .@"error" else .command;
                }
                break :blk .command;
            },
            .argument => blk: {
                if (try plain(allocator, text)) |path| {
                    defer allocator.free(path);
                    break :blk if (pathExists(allocator, path)) .path else .argument;
                }
                break :blk .argument;
            },
        };
        @memset(roles[c_start..c_end], role);
    }

    if (!parse_ok and !p.diag.incomplete) {
        const err_byte = @min(p.diag.pos, src.len);
        const err_char = byte_to_char[err_byte];
        if (err_char < roles.len) {
            roles[err_char] = .@"error";
        }
    }

    return roles;
}

fn isHistoryDesignator(word: []const u8) bool {
    if (word.len < 2 or word[0] != '!') return false;
    return word[1] != '=' and word[1] != '(';
}

/// The word with quotes removed, or null if it depends on expansions and
/// so cannot be checked while typing.
fn plain(allocator: std.mem.Allocator, word: []const u8) !?[]u8 {
    for (word) |b| {
        switch (b) {
            '$', '`', '*', '?', '[' => return null,
            else => {},
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        switch (word[i]) {
            '\'', '"' => {},
            '\\' => {
                if (i + 1 < word.len) {
                    i += 1;
                    try out.append(allocator, word[i]);
                }
            },
            else => |b| try out.append(allocator, b),
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn pathExists(allocator: std.mem.Allocator, p: []const u8) bool {
    if (p.len == 0 or p[0] == '-') return false;
    if (p[0] == '~' and (p.len == 1 or p[1] == '/')) {
        const home = sys.getenv("HOME") orelse return false;
        const expanded = std.fmt.allocPrint(allocator, "{s}{s}", .{ home, p[1..] }) catch return false;
        defer allocator.free(expanded);
        return sys.lstatPath(allocator, expanded) != null;
    }
    return sys.lstatPath(allocator, p) != null;
}

test "colours commands and errors" {
    const a = std.testing.allocator;
    var dummy: u8 = 0;
    const only_echo = KnownCommandFn{
        .ctx = &dummy,
        .call = struct {
            fn f(_: *anyopaque, name: []const u8) bool {
                return std.mem.eql(u8, name, "echo");
            }
        }.f,
    };
    const roles1 = try highlightWith(a, "echo 'x' | nosuch", only_echo, .{});
    defer a.free(roles1);
    try std.testing.expectEqual(Role.command, roles1[0]);
    try std.testing.expectEqual(Role.string, roles1[5]);
    try std.testing.expectEqual(Role.operator, roles1[9]);
    try std.testing.expectEqual(Role.@"error", roles1[11]);

    const all_known = KnownCommandFn{
        .ctx = &dummy,
        .call = struct {
            fn f(_: *anyopaque, _: []const u8) bool {
                return true;
            }
        }.f,
    };
    const roles2 = try highlightWith(a, "if true; then ls /; fi", all_known, .{});
    defer a.free(roles2);
    try std.testing.expectEqual(Role.keyword, roles2[0]);
    try std.testing.expectEqual(Role.path, roles2[17]);

    const roles3 = try highlightWith(a, "!!", only_echo, .{});
    defer a.free(roles3);
    try std.testing.expectEqual(Role.normal, roles3[0]);
    try std.testing.expectEqual(Role.normal, roles3[1]);

    const roles4 = try highlightWith(a, "! echo hi", only_echo, .{});
    defer a.free(roles4);
    try std.testing.expectEqual(Role.keyword, roles4[0]);
}
