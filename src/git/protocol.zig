const protocol = @This();

pub const PktLine = union(enum) {
    flush,
    delimiter,
    end,
    bytes: []const u8,

    pub const Name = enum {
        flush, // 0000
        delimiter, // 0001
        end, // 0002

        pub const write = Name.format;
        pub fn format(name: Name, w: *Writer) !void {
            switch (name) {
                .flush => try w.writeAll("0000"),
                .delimiter => try w.writeAll("0001"),
                .end => try w.writeAll("0002"),
            }
        }
    };

    pub fn take(r: *std.Io.Reader) !PktLine {
        const peek = try r.peek(4);
        const size = parseInt(u16, peek, 16) catch return error.Invalid;
        switch (size) {
            0 => {
                r.toss(4);
                return .flush;
            },
            1 => {
                r.toss(4);
                return .delimiter;
            },
            2 => {
                r.toss(4);
                return .end;
            },
            3, 4 => return error.Invalid,
            else => {
                r.toss(4);
                return .{ .bytes = try r.take(size -| 4) };
            },
        }
    }

    pub fn fromBytes(bytes: []const u8) PktLine {
        return .{
            .bytes = bytes,
        };
    }

    pub fn writeHeader(size: usize, w: *Writer) !void {
        try w.print("{x:0>4}", .{size});
    }

    pub fn writeAll(bytes: []const u8, w: *Writer) !void {
        std.debug.assert(bytes.len != 0);
        if (bytes.len > 65531) return error.WriteFailed;
        try w.print("{f}", .{fromBytes(bytes)});
        try w.writeAll(bytes);
    }

    pub const write = format;
    pub fn format(pkt: PktLine, w: *Writer) !void {
        switch (pkt) {
            .flush => try w.writeAll("0000"),
            .delimiter => try w.writeAll("0001"),
            .end => try w.writeAll("0002"),
            .bytes => |bytes| try writeHeader(bytes.len + 4, w),
        }
    }
};

pub const ProcRecv = struct {
    ref: []const u8,
    old: git.Sha,
    new: git.Sha,

    pub const Options = struct {
        ref: ?[]const u8 = null,
        old: ?git.Sha = null,
        new: ?git.Sha = null,
        forced: bool = false,

        pub fn refname(name: []const u8) Options {
            return .{
                .ref = name,
                .old = null,
                .new = null,
                .forced = false,
            };
        }
    };

    // ofs-delta
    // push-cert=%s
    // session-id=%s
    // object-format=%s
    // agent=%s

    pub fn init(str: []const u8) !ProcRecv {
        if (findScalarPos(u8, str, 0, ' ')) |old_i| {
            if (old_i != 40 and old_i != 64) return error.ParseFailed;
            if (findScalarPos(u8, str, old_i + 1, ' ')) |new_i| {
                if (new_i != 81 and new_i != 129) return error.ParseFailed;
                return .{
                    .old = .init(str[0..old_i]),
                    .new = .init(str[old_i + 1 .. new_i]),
                    .ref = str[new_i + 1 ..],
                };
            }
        }

        return error.Invalid;
    }

    pub fn ok(pr: ProcRecv, w: *Writer) !void {
        var res_b: [512]u8 = undefined;
        const res = try std.fmt.bufPrint(&res_b, "ok {s}\n", .{pr.ref});
        try PktLine.writeAll(res, w);
    }

    pub fn nak(pr: ProcRecv, reason: []const u8, w: *Writer) !void {
        var res_b: [2048]u8 = undefined;
        const res = try std.fmt.bufPrint(&res_b, "ng {s} {s}\n", .{ pr.ref, reason });
        try PktLine.writeAll(res, w);
    }

    pub fn fallThrough(pr: ProcRecv, w: *Writer) !void {
        try w.print("{x:0>4}ok {s}\n", .{ 8 + pr.ref.len, pr.ref });
        try PktLine.writeAll("option fall-through\n", w);
    }

    pub fn writeOptions(pr: ProcRecv, options: Options, w: *Writer) !void {
        try w.print("{x:0>4}ok {s}\n", .{ 8 + pr.ref.len, pr.ref });
        if (options.ref) |ref|
            try w.print("{x:0>4}option refname {s}\n", .{ 16 + ref.len + 4, ref });
        if (options.new) |new|
            try w.print("{x:0>4}option new-oid {f}\n", .{ 16 + new.text().slice().len + 4, new.text() });
        if (options.old) |old|
            try w.print("{x:0>4}option old-oid {f}\n", .{ 16 + old.text().slice().len + 4, old.text() });
        if (options.forced)
            try PktLine.writeAll("option forced-update", w);
    }

    /// Magic helper for srctree diffs
    pub fn writeDiff(pr: ProcRecv, index: usize, force: enum { forced, new }, w: *std.Io.Writer) !void {
        try w.print("{x:0>4}ok {s}\n", .{ 8 + pr.ref.len, pr.ref });
        try w.print(
            "{x:0>4}option refname refs/diffs/{}/head\n",
            .{ 33 + 4 + std.fmt.count("{}", .{index}), index },
        );
        if (force == .forced) try PktLine.writeAll("option forced-update", w);
    }
};

test ProcRecv {
    try std.testing.expectEqualDeep(
        ProcRecv{
            .old = .zeros,
            .new = .init("abacde74bbdaf6f3c74e83e83186b0c91d99b06d"),
            .ref = "refs/heads/new",
        },
        ProcRecv.init(
            "0000000000000000000000000000000000000000 " ++
                "abacde74bbdaf6f3c74e83e83186b0c91d99b06d refs/heads/new",
        ),
    );

    const pr: ProcRecv = try .init("0000000000000000000000000000000000000000 " ++
        "abacde74bbdaf6f3c74e83e83186b0c91d99b06d refs/heads/new");
    var b: [2048]u8 = undefined;
    var w: Writer = .fixed(&b);
    try pr.nak("some error", &w);

    try std.testing.expectEqualStrings("0021ng refs/heads/new some error\n", w.buffered());
}

test "srctree ls-refs" {
    const bytes =
        \\0014command=ls-refs
        \\001aagent=git/2.56.0-Linux0016object-format=sha100010009peel
        \\000csymrefs
        \\000bunborn
        \\001bref-prefix refs/heads/
        \\001aref-prefix refs/tags/
        \\0014ref-prefix HEAD
        \\0000
    ;
    _ = bytes;
}

test "strtree request" {
    const bytes =
        \\0011command=fetch001aagent=git/2.56.0-Linux0016object-format=sha10001000dthin-pack000dofs-delta0032want 1c6fbda0fe577c4bb3cccaa7ef5eef5cbd50e3aa
        \\0032want e34a30dc203bcf6245529c9710ae8372d2a8a9df
        \\0032want 2cc5b8d369bca1023eeae0c4c9dd60ed096455fe
        \\0032want db52aeb9d1252473dc625d898c78c93ab16be337
        \\0032want 079af53afd869d6b290992b3257352f3a1caf346
        \\0032want 1c6fbda0fe577c4bb3cccaa7ef5eef5cbd50e3aa
        \\0032want 244121572a1c3c4ab7fd721c039875842f8ad3f2
        \\0032want 9ed602215da8fc61030933dce6756784d7a8bac7
        \\0032want 345dc21d37b7a6e48e52a1daa9038995e7c3c30f
        \\0009done
        \\0000
    ;
    _ = bytes;
}

pub const commands = struct {
    pub const @"ls-refs" = struct {
        // https://git-scm.com/docs/protocol-v2#_ls_refs
        // caps
        // .delimiter
        // peel
        // symrefs
        // unborn
        // ref-prefix
        // flush
    };
};

pub const Caps = struct {
    @"report-status": bool,
    @"report-status-v2": bool,
    @"delete-refs": bool,
    @"side-band-64k": bool,
    quiet: bool,
    atomic: bool,
    @"ofs-delta": bool,
    @"push-options": bool,
    @"object-format": ?[]const u8,
    agent: ?[]const u8,

    multi_ack: bool,
    @"thin-pack": bool,
    @"side-band": bool,
    shallow: bool,
    @"deepen-since": bool,
    @"deepen-not": bool,
    @"deepen-relative": bool,
    @"no-progress": bool,
    @"include-tag": bool,
    multi_ack_detailed: bool,
    @"no-done": bool,

    //symref=HEAD:refs/heads/main
    //object-format=sha1
    //agent=git/2.52.0-Linux

    pub const default: Caps = receive;

    pub const upload: Caps = .{
        .@"report-status-v2" = true,
        .@"ofs-delta" = true,
        .multi_ack = true,
        .@"thin-pack" = true,
        .@"side-band" = true,
        .shallow = true,
        .@"deepen-since" = true,
        .@"deepen-not" = true,
        .@"deepen-relative" = true,
        .@"no-progress" = true,
        .@"include-tag" = true,
        .multi_ack_detailed = true,
        .@"no-done" = true,

        .@"report-status" = false,
        .@"delete-refs" = false,
        .@"side-band-64k" = false,
        .quiet = false,
        .atomic = false,
        .@"push-options" = false,

        .@"object-format" = "sha1",
        .agent = "srctree/0.0.0",
    };

    pub const receive: Caps = .{
        .@"report-status" = true,
        .@"report-status-v2" = true,
        .@"delete-refs" = true,
        .@"side-band-64k" = true,
        .quiet = true,
        .atomic = true,
        .@"ofs-delta" = true,
        .@"push-options" = true,

        .multi_ack = false,
        .@"thin-pack" = false,
        .@"side-band" = false,
        .shallow = false,
        .@"deepen-since" = false,
        .@"deepen-not" = false,
        .@"deepen-relative" = false,
        .@"no-progress" = false,
        .@"include-tag" = false,
        .multi_ack_detailed = false,
        .@"no-done" = false,

        .@"object-format" = "sha1",
        .agent = "srctree/0.0.0",
    };

    pub fn format(c: Caps, w: *std.Io.Writer) !void {
        const S = @typeInfo(Caps).@"struct";
        inline for (S.field_names, S.field_types) |fname, ftype| {
            switch (ftype) {
                bool => if (@field(c, fname)) try w.writeAll(fname ++ " "),
                ?[]const u8 => if (@field(c, fname)) |str| try w.print("{s}={s} ", .{ fname, str }),
                else => comptime unreachable,
            }
        }
    }
};

pub fn announce(header: []const u8, c: Caps, w: *std.Io.Writer) !void {
    try w.writeAll(header);
    try w.writeAll("0000");

    var cap_buf: [512]u8 = undefined;
    var caps = std.fmt.bufPrint(&cap_buf, "{f}", .{c}) catch unreachable;
    caps.len -|= 1;

    const name = "capabilities^{}";
    const len = 4 + 40 + 1 + name.len + 1 + caps.len + 1;
    try w.print("{x:0>4}{x} {s}\x00{s}\n", .{ len, @as([20]u8, @splat(0)), name, caps });
    inline for (.{}) |_| {}
    try w.writeAll("0000");
}

pub fn announceFiltered(c: Caps, w: *std.Io.Writer) !void {
    const header = "001e# service=git-upload-pack\n";
    try announce(header, c, w);
}

pub fn announceFake(c: Caps, w: *std.Io.Writer) !void {
    const header = "001f# service=git-receive-pack\n";
    try announce(header, c, w);
}

test announce {
    var b: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try announceFake(.default, &w);

    const expected = [_]u8{
        0x30, 0x30, 0x31, 0x66, 0x23, 0x20, 0x73, 0x65, 0x72, 0x76, 0x69, 0x63, 0x65, 0x3D, 0x67, 0x69,
        0x74, 0x2D, 0x72, 0x65, 0x63, 0x65, 0x69, 0x76, 0x65, 0x2D, 0x70, 0x61, 0x63, 0x6B, 0x0A, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x63, 0x31, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30,
        0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x20,
        0x63, 0x61, 0x70, 0x61, 0x62, 0x69, 0x6C, 0x69, 0x74, 0x69, 0x65, 0x73, 0x5E, 0x7B, 0x7D, 0x00,
        0x72, 0x65, 0x70, 0x6F, 0x72, 0x74, 0x2D, 0x73, 0x74, 0x61, 0x74, 0x75, 0x73, 0x20, 0x72, 0x65,
        0x70, 0x6F, 0x72, 0x74, 0x2D, 0x73, 0x74, 0x61, 0x74, 0x75, 0x73, 0x2D, 0x76, 0x32, 0x20, 0x64,
        0x65, 0x6C, 0x65, 0x74, 0x65, 0x2D, 0x72, 0x65, 0x66, 0x73, 0x20, 0x73, 0x69, 0x64, 0x65, 0x2D,
        0x62, 0x61, 0x6E, 0x64, 0x2D, 0x36, 0x34, 0x6B, 0x20, 0x71, 0x75, 0x69, 0x65, 0x74, 0x20, 0x61,
        0x74, 0x6F, 0x6D, 0x69, 0x63, 0x20, 0x6F, 0x66, 0x73, 0x2D, 0x64, 0x65, 0x6C, 0x74, 0x61, 0x20,
        0x70, 0x75, 0x73, 0x68, 0x2D, 0x6F, 0x70, 0x74, 0x69, 0x6F, 0x6E, 0x73, 0x20, 0x6F, 0x62, 0x6A,
        0x65, 0x63, 0x74, 0x2D, 0x66, 0x6F, 0x72, 0x6D, 0x61, 0x74, 0x3D, 0x73, 0x68, 0x61, 0x31, 0x20,
        0x61, 0x67, 0x65, 0x6E, 0x74, 0x3D, 0x73, 0x72, 0x63, 0x74, 0x72, 0x65, 0x65, 0x2F, 0x30, 0x2E,
        0x30, 0x2E, 0x30, 0x0A, 0x30, 0x30, 0x30, 0x30,
    };
    try std.testing.expectEqualSlices(u8, &expected, w.buffered());
}

pub fn emptyRepo() !void {}

test {
    std.testing.refAllDecls(protocol);
    _ = &PktLine;
    _ = &ProcRecv;
}

const std = @import("std");
const git = @import("../git.zig");
const parseInt = std.fmt.parseInt;
const findScalarPos = std.mem.findScalarPos;
const Writer = std.Io.Writer;
