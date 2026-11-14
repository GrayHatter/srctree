dir: Dir,
packs: []Pack,

const Objects = @This();

pub const Any = struct {
    sha: Sha,
    kind: Kind,
    src: Source,
    size: usize,

    pub const Source = union(enum) {
        file: Io.File,
        pack: struct { pack: *const Pack, offset: usize },
    };

    pub const Kind = enum {
        blob,
        tree,
        commit,
        tag,
    };

    pub fn blob(sha: Sha, src: Source, size: usize) Any {
        return .{ .sha = sha, .kind = .blob, .src = src, .size = size };
    }

    pub fn tree(sha: Sha, src: Source, size: usize) Any {
        return .{ .sha = sha, .kind = .tree, .src = src, .size = size };
    }

    pub fn commit(sha: Sha, src: Source, size: usize) Any {
        return .{ .sha = sha, .kind = .commit, .src = src, .size = size };
    }

    pub fn tag(sha: Sha, src: Source, size: usize) Any {
        return .{ .sha = sha, .kind = .tag, .src = src, .size = size };
    }

    pub fn loadFile(any: Any, T: type, a: Allocator, io: Io) LoadError!T {
        std.debug.assert(any.src == .file);
        const file = any.src.file;
        var r_b: [2048]u8 = undefined;
        var reader = file.reader(io, &r_b);
        var z_b: [zlib.max_window_len * 2]u8 = undefined;
        var zl: std.compress.flate.Decompress = .init(&reader.interface, .zlib, &z_b);
        const take = zl.reader.takeSentinel(0) catch return error.CorruptObject;

        var mdata: ?[]u8 = null;
        if (startsWith(u8, take, "blob ")) {
            mdata = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
        } else if (startsWith(u8, take, "tree ")) {
            mdata = zl.reader.allocRemaining(a, .limited(0x2000)) catch unreachable;
        } else if (startsWith(u8, take, "commit ")) {
            mdata = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
        } else if (startsWith(u8, take, "tag ")) {
            mdata = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
        }

        const data = mdata orelse unreachable;
        return switch (T) {
            Blob => .init(any.sha, .file, data, data),
            Tree => .init(any.sha, data),
            Commit => Commit.initOwned(any.sha, data) catch return error.CorruptObject,
            Tag => Tag.initOwned(any.sha, data) catch return error.CorruptObject,

            else => comptime unreachable,
        };
    }

    pub fn loadPack(any: Any, T: type, objs: *const Objects, a: Allocator, io: Io) LoadError!T {
        std.debug.assert(any.src == .pack);
        const p: *const Pack = any.src.pack.pack;
        const loaded = p.loadData(any.src.pack.offset, objs, a, io) catch return error.CorruptObject;
        const data = loaded.data;
        return switch (T) {
            Blob => .init(any.sha, .file, data, data),
            Tree => .init(any.sha, data),
            Commit => Commit.initOwned(any.sha, data) catch return error.CorruptObject,
            Tag => Tag.initOwned(any.sha, data) catch return error.CorruptObject,
            else => comptime unreachable,
        };
    }

    pub fn load(any: Any, T: type, objs: *const Objects, a: Allocator, io: Io) LoadError!T {
        return switch (any.src) {
            .file => any.loadFile(T, a, io),
            .pack => any.loadPack(T, objs, a, io),
        };
    }
};

pub const LoadError = error{
    Ambiguous,
    Canceled,
    CorruptObject,
    Io,
    ObjectNotFound,
    OutOfMemory,
    ShaNotFound,
    StreamTooLong,
};

pub const LoadNow = union(Any.Kind) {
    blob: Blob,
    tree: Tree,
    commit: Commit,
    tag: Tag,
};

pub const Sourced = union(enum) {
    pack: Pack.PackedObject,
    file: LoadNow,
};

pub fn init(d: Dir, io: Io) !Objects {
    const dir: Dir = try d.openDir(io, "./objects", .{ .iterate = true });
    return .{ .dir = dir, .packs = &.{} };
}

pub fn initPacks(objs: *Objects, a: Allocator, io: Io) !void {
    var pack_dir = try objs.dir.openDir(io, "./pack", .{ .iterate = true });
    defer pack_dir.close(io);
    objs.packs = try Pack.initAllFromDir(pack_dir, a, io);
}

pub fn loadNow(objs: *const Objects, sha: Sha, a: Allocator, io: Io) LoadError!LoadNow {
    log.debug("loadNow {f}", .{sha.text()});
    log.debug("load {f}", .{sha.text()});
    return objs.loadFromPacksNow(sha, a, io) catch |e| switch (e) {
        error.ObjectNotFound, error.ShaNotFound, error.Io => try objs.loadFromFileNow(sha, a, io),
        error.Ambiguous => return error.Ambiguous,
        error.Canceled => return error.Canceled,
        error.CorruptObject => return error.CorruptObject,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StreamTooLong,
    };
    //const any = try objs.load(sha, io);
    //return switch (any.kind) {
    //    .blob => .{ .blob = try any.load(Blob, objs, a, io) },
    //    .tree => .{ .tree = try any.load(Tree, objs, a, io) },
    //    .commit => .{ .commit = try any.load(Commit, objs, a, io) },
    //    .tag => .{ .tag = try any.load(Tag, objs, a, io) },
    //};
}

pub fn load(objs: *const Objects, sha: Sha, io: Io) !Any {
    log.debug("load {f}", .{sha.text()});
    return objs.loadFromPacks(sha, io) catch |e| switch (e) {
        error.ObjectNotFound, error.ShaNotFound, error.Io => try objs.loadFromFile(sha, io),
        error.Ambiguous => return error.Ambiguous,
        error.Canceled => return error.Canceled,
        error.CorruptObject => return error.CorruptObject,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StreamTooLong,
    };
}

pub fn raze(objs: Objects, a: Allocator, io: Io) void {
    objs.dir.close(io);
    for (objs.packs) |pack| {
        pack.raze();
    }
    a.free(objs.packs);
}

pub fn loadObjectOrDeltaNow(objs: *const Objects, sha: Sha, a: Allocator, io: Io) !Sourced {
    log.debug("loadOrDeltaNow {f}", .{sha.text()});
    for (objs.packs) |pack| if (try pack.contains(sha)) |offset| {
        return .{ .pack = try pack.loadData(offset, objs, a, io) };
    };

    if (objs.loadFromFileNow(sha, a, io)) |any| {
        return .{ .file = any };
    } else |e| return e;
}

pub fn loadObjectOrDelta(objs: *const Objects, sha: Sha, a: Allocator, io: Io) !Sourced {
    log.debug("loadOrDelta {f}", .{sha.text()});
    for (objs.packs) |pack| if (try pack.contains(sha)) |offset| {
        return .{ .pack = try pack.loadData(offset, &objs, a, io) };
    };
    return .{ .file = try objs.loadFromFile(sha, io) };
}

pub fn resolveSha(objs: Objects, sha: Sha, io: Io) !Sha {
    if (sha.hash != .partial) return sha;
    if (sha.hash.partial.len < 6) return error.TooShort; // not supported

    for (objs.packs) |pack| if (pack.expandPrefix(sha.hash.partial)) |expanded| {
        return expanded;
    } else |err| switch (err) {
        error.ShaNotFound => continue,
        error.Ambiguous => return error.Ambiguous,
    };

    var nsha = sha;
    var file = objs.findFileSha(&nsha, io) catch |err| switch (err) {
        error.ShaNotFound => return error.ShaNotFound,
        else => return err,
    };
    file.close(io);

    return nsha;
}

fn findFileSha(objs: Objects, sha: *Sha, io: Io) LoadError!Io.File {
    // TODO error on ambiguous ref
    var fb: [2048]u8 = @splat(0);
    const byte: u8 = switch (sha.hash) {
        .sha1 => |sh| sh[0],
        .sha256 => |sh| sh[0],
        .partial => |pt| pt.bytes[0],
    };

    const objdir = print(&fb, "./{x}", .{byte}) catch unreachable;
    const dir = objs.dir.openDir(io, objdir, .{ .iterate = true }) catch return error.Io;
    defer dir.close(io);
    var itr = dir.iterate();
    const text = print(&fb, "{f}", .{std.fmt.alt(sha.*, .fmtHex)}) catch unreachable;

    while (itr.next(io) catch null) |file| {
        if (startsWith(u8, file.name, text[2..])) {
            sha.* = .init(print(&fb, "{x}{s}", .{ byte, file.name[0..] }) catch unreachable);
            return dir.openFile(io, file.name, .{}) catch return error.Io;
        }
    }
    return error.ShaNotFound;
}

fn findFile(objs: *const Objects, sha: Sha, io: Io) LoadError!Io.File {
    if (sha.hash == .partial and sha.hash.partial.len >= 6) {
        var new_sha = sha;
        return try objs.findFileSha(&new_sha, io);
    }
    const shatext: Sha.Text = sha.text();
    const text: []const u8 = switch (shatext) {
        .sha1 => |sh| &sh,
        .sha256 => |sh| &sh,
    };
    var fb: [2048]u8 = @splat(0);
    const grouped = print(&fb, "./{s}/{s}", .{ text[0..2], text[2..] }) catch unreachable;
    const file = objs.dir.openFile(io, grouped, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const exact = print(&fb, "./{s}", .{text[0..]}) catch unreachable;
            return objs.dir.openFile(io, exact, .{}) catch |err2| switch (err2) {
                error.FileNotFound => {
                    log.warn("unable to find commit '{s}'", .{text[0..]});
                    return error.ObjectNotFound;
                },
                else => return error.Io,
            };
        },
        else => return error.Io,
    };
    return file;
}

fn loadFromFileNow(objs: *const Objects, sha: Sha, a: Allocator, io: Io) LoadError!LoadNow {
    var file = try objs.findFile(sha, io);
    defer file.close(io);
    const stat = file.stat(io) catch return error.Io;
    const compressed: []u8 = try a.alloc(u8, stat.size);
    defer a.free(compressed);
    var reader = file.reader(io, compressed);

    var z_b: [zlib.max_window_len * 2]u8 = undefined;
    var zl: std.compress.flate.Decompress = .init(&reader.interface, .zlib, &z_b);

    if (zl.reader.takeSentinel(0)) |take| {
        if (startsWith(u8, take, "blob ")) {
            const data = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
            return .{ .blob = .init(sha, .file, data, data) };
        } else if (startsWith(u8, take, "tree ")) {
            const data = zl.reader.allocRemaining(a, .limited(0x2000)) catch unreachable;
            return .{ .tree = .init(sha, data) };
        } else if (startsWith(u8, take, "commit ")) {
            const data = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
            errdefer a.free(data);
            return .{ .commit = Commit.initOwned(sha, data) catch return error.CorruptObject };
        } else if (startsWith(u8, take, "tag ")) {
            const data = zl.reader.allocRemaining(a, .limited(0xffffff)) catch unreachable;
            errdefer a.free(data);
            return .{ .tag = Tag.initOwned(sha, data) catch return error.CorruptObject };
        } else {
            log.info("unknown object type \n{any}", .{take});
            return error.CorruptObject;
        }
    } else |_| return error.CorruptObject;
}

fn loadFromFile(objs: *const Objects, sha: Sha, io: Io) LoadError!Any {
    var file = try objs.findFile(sha, io);

    var r_b: [2048]u8 = undefined;
    var reader = file.reader(io, &r_b);
    var z_b: [zlib.max_window_len * 2]u8 = undefined;
    var zl: std.compress.flate.Decompress = .init(&reader.interface, .zlib, &z_b);

    if (zl.reader.takeSentinel(0)) |take| {
        if (cutPrefix(u8, take, "blob ")) |str| {
            return .blob(sha, .{ .file = file }, parseInt(usize, str, 10) catch return error.CorruptObject);
        } else if (cutPrefix(u8, take, "tree ")) |str| {
            return .tree(sha, .{ .file = file }, parseInt(usize, str, 10) catch return error.CorruptObject);
        } else if (cutPrefix(u8, take, "commit ")) |str| {
            return .commit(sha, .{ .file = file }, parseInt(usize, str, 10) catch return error.CorruptObject);
        } else if (cutPrefix(u8, take, "tag ")) |str| {
            return .tag(sha, .{ .file = file }, parseInt(usize, str, 10) catch return error.CorruptObject);
        } else {
            log.info("unknown object type \n{any}", .{take});
            return error.CorruptObject;
        }
    } else |_| return error.CorruptObject;
}

fn loadFromPacksNow(objs: *const Objects, sha: Sha, a: Allocator, io: Io) LoadError!LoadNow {
    for (objs.packs) |*pack| {
        const offset = try pack.contains(sha) orelse continue;
        const fullsha = switch (sha.hash) {
            .partial => |p| try pack.expandPrefix(p),
            else => sha,
        };
        const packed_data = pack.loadData(offset, objs, a, io) catch |err| return switch (err) {
            //else => unreachable,
            error.OutOfMemory => error.OutOfMemory,
            error.ObjectNotFound => error.ObjectNotFound,
            error.CorruptObject => error.CorruptObject,
            error.StreamTooLong => error.StreamTooLong,
            error.PackCorrupt => unreachable,
            error.EndOfStream => unreachable,
            error.ReadFailed => unreachable,
            error.PackRef => unreachable,
            error.Ambiguous => unreachable,
        };

        const data = packed_data.data;
        switch (packed_data.header.kind) {
            .commit => return .{ .commit = Commit.initOwned(fullsha, data) catch return error.CorruptObject },
            .tree => return .{ .tree = .init(fullsha, data) },
            .blob => return .{ .blob = .init(fullsha, .file, data, data) },
            .tag => return .{ .tag = Tag.initOwned(fullsha, data) catch return error.CorruptObject },
            .ofs_delta => unreachable,
            .ref_delta => unreachable,
            .invalid => unreachable,
        }
    }
    return error.ObjectNotFound;
}

fn loadFromPacks(objs: *const Objects, sha: Sha, io: Io) LoadError!Any {
    for (objs.packs) |*pack| {
        const offset = try pack.contains(sha) orelse continue;
        const fullsha = switch (sha.hash) {
            .partial => |p| try pack.expandPrefix(p),
            else => sha,
        };
        return pack.resolveOffset(fullsha, offset, objs, io) catch |err| return switch (err) {
            //else => unreachable,
            error.OutOfMemory => error.OutOfMemory,
            error.ObjectNotFound => error.ObjectNotFound,
            error.CorruptObject => error.CorruptObject,
            error.StreamTooLong => error.StreamTooLong,
            error.PackCorrupt => unreachable,
            error.EndOfStream => unreachable,
            error.ReadFailed => unreachable,
            error.PackRef => unreachable,
            error.Ambiguous => unreachable,
        };
    }
    return error.ObjectNotFound;
}

test "read pack" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var cwd = std.Io.Dir.cwd();
    const dir = try cwd.openDir(io, "repos/hastur/.git", .{});
    var objs = try init(dir, io);
    try objs.initPacks(a, io);
    defer objs.raze(a, io);

    var lol: []u8 = "";

    for (objs.packs, 0..) |pack, pi| {
        for (0..@byteSwap(pack.idx.header.fanout[255])) |oi| {
            const hexy = pack.objnames[oi * 20 .. oi * 20 + 20];
            if (hexy[0] != 0xd2) continue;
            if (false) std.debug.print("{} {} -> {x}\n", .{ pi, oi, hexy });
            if (hexy[1] == 0xb4 and hexy[2] == 0xd1) {
                if (false) std.debug.print("{s} -> {}\n", .{ pack.name, pack.offsets[oi] });
                lol = hexy;
            }
        }
    }
    const obj = try objs.loadNow(Sha.init(lol), a, io);
    defer a.free(obj.commit.bytes);
    try std.testing.expect(obj == .commit);
    if (false) std.debug.print("{}\n", .{obj});
}

test "hopefully a delta" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var cwd = Io.Dir.cwd();
    const dir = try cwd.openDir(io, "repos/hastur/.git", .{});

    var objs: Objects = try .init(dir, io);
    try objs.initPacks(a, io);
    defer objs.raze(a, io);

    //var head = try objs.HEAD(a, io);
    //defer head.raze();
    //if (false) std.debug.print("{}\n", .{head});

    //const obj = try objs.loadFromPacks(head.tree, a, io) orelse return error.UnableToLoadObject;
    //switch (obj) {
    //    .tree => |tree| tree.raze(),
    //    else => return error.NotATree,
    //}
    //if (false) std.debug.print("{}\n", .{obj.tree});
}

test {
    var fb: [2048]u8 = @splat(0);
    const objdir = try print(&fb, "./objects/{x}", .{([1]u8{0})[0..1]});
    try std.testing.expectEqualStrings("./objects/00", objdir);
}

const std = @import("std");
const log = std.log.scoped(.git_objects);
const zlib = std.compress.flate;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Dir = Io.Dir;
const print = std.fmt.bufPrint;
const startsWith = std.mem.startsWith;
const cutPrefix = std.mem.cutPrefix;
const parseInt = std.fmt.parseInt;
const Sha = @import("Sha.zig");
const Pack = @import("Pack.zig");
const Blob = @import("blob.zig");
const Tree = @import("Tree.zig");
const Commit = @import("Commit.zig");
const Tag = @import("Tag.zig");
