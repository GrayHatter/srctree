bytes: []const u8,
em_idx: u16,
ts_idx: u16,

const Actor = @This();

pub fn take(bytes: [:'\n']const u8) !Actor {
    if (bytes.len > std.math.maxInt(u16)) return error.ActorParse;
    var idx: u16 = 0;
    var emx: u16 = 0;
    var tsx: u16 = 0;
    while (idx < bytes.len) : (idx += 1) switch (bytes[idx]) {
        else => continue,
        '<' => emx = idx,
        '>' => {
            tsx = idx + 2;
            const ts = bytes[idx + 1 ..];
            for (ts) |chr| switch (chr) {
                '0'...'9', ' ', '-', '+' => continue,
                else => return error.ActorParse,
            } else return .{
                .bytes = bytes,
                .em_idx = emx,
                .ts_idx = tsx,
            };
        },
    };
    return error.ActorParse;
}

pub inline fn name(a: Actor) []const u8 {
    return a.bytes[0..a.em_idx -| 1];
}

pub inline fn email(a: Actor) []const u8 {
    return a.bytes[a.em_idx + 1 .. a.ts_idx -| 2];
}

pub fn time(a: Actor) !i64 {
    const str = a.bytes[a.ts_idx..];
    if (std.mem.findScalarPos(u8, str, 0, ' ')) |end| {
        return try std.fmt.parseInt(i64, str[0..end], 10);
    }
    return error.InvalidTime;
}

pub fn timeOffset(a: Actor) !i64 {
    const str = a.bytes[a.ts_idx..];
    if (std.mem.findScalarPos(u8, str, 0, ' ')) |end| {
        const hours, const mins = switch (str[end + 1]) {
            '0'...'9' => .{
                try std.fmt.parseInt(i64, str[end + 1 ..][0..2], 10),
                try std.fmt.parseInt(i64, str[end + 3 ..][0..2], 10),
            },
            '-', '+' => .{
                try std.fmt.parseInt(i64, str[end + 1 ..][0..3], 10),
                try std.fmt.parseInt(i64, str[end + 4 ..][0..2], 10),
            },
            else => return error.InvalidTime,
        };
        return if (hours < 0)
            (hours * 60 - mins) * 60
        else
            (hours * 60 + mins) * 60;
    }
    return error.InvalidTime;
}

pub fn format(actor: Actor, w: *Writer) !void {
    try w.print(
        "Actor{{ name {s}, email {s} time {} }}",
        .{ actor.name(), actor.email(), actor.time() catch 0 },
    );
}

const std = @import("std");
const Writer = std.Io.Writer;
