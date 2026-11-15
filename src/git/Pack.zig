bytes: []align(page_align) u8,
idx: Idx,
format: Width = .sha1,
//pack_header: *Header,
objnames: []u8,
crc: []u32,
offsets: []u32,
hugeoffsets: ?[]u64 = null,

const Pack = @This();

const Header = extern struct {
    sig: u32 = 0,
    vnum: u32 = 0,
    onum: u32 = 0,
};

pub const Width = enum(u8) {
    sha1 = 20,
    sha256 = 32,
};

/// Packfile v2 support only at this time
/// marked as extern to enable mmaping the header if useful
const Idx = struct {
    bytes: []align(page_align) u8,
    header: *Idx.Header,

    pub const Header = extern struct {
        magic: u32,
        vnum: u32,
        fanout: [256]u32,
    };

    pub fn init(bytes: []align(page_align) u8) Idx {
        return .{
            .bytes = bytes,
            .header = @ptrCast(bytes.ptr),
        };
    }

    /// the packidx fanout is a 0xFF count table of u32 the sum count for that
    /// byte which translates the start position for that byte in the main table
    pub fn fanout(idx: *const Idx, i: u8) u32 {
        return bigToNative(u32, idx.header.fanout[i]);
    }

    pub fn fanoutCount(idx: *const Idx, i: u8) u32 {
        if (i == 0) return idx.fanout(0);
        return idx.fanout(i) - idx.fanout(i - 1);
    }
};

pub const Packed = struct {
    header: Packed.Header,
    data: []u8,

    const Header = struct {
        kind: Kind,
        size: usize,

        pub fn take(r: *Reader) !Packed.Header {
            const first = try r.takeByte();
            const kind: Kind = @fromBackingInt(@intCast(((first >> 4) & 0b111)));
            var size: usize = first & 0b1111;

            if (first < 0x80) {
                return .{ .size = size, .kind = kind };
            }

            var shift: u6 = 4;
            while (true) {
                const byte: usize = try r.takeByte();
                size |= (byte << shift);
                shift += 7;
                if (byte < 0x80) break;
            }

            return .{ .size = size, .kind = kind };
        }
    };

    pub const Kind = enum(u3) {
        invalid = 0,
        commit = 1,
        tree = 2,
        blob = 3,
        tag = 4,
        ofs_delta = 6,
        ref_delta = 7,
    };
};

pub const Error = Reader.Error || error{
    Ambiguous,
    Canceled,
    CorruptObject,
    ObjectNotFound,
    OutOfMemory,
    PackCorrupt,
    PackRef,
    StreamTooLong,
};

const page_align = std.heap.page_size_min;

/// assumes name ownership
pub fn init(dir: Io.Dir, name: []const u8, io: Io) !Pack {
    if (name.len > 70) return error.UnsupportedPackFormat;
    var filename: [100]u8 = undefined;
    const ifd = try dir.openFile(io, try print(&filename, "{s}.idx", .{name}), .{});
    defer ifd.close(io);
    const pfd = try dir.openFile(io, try print(&filename, "{s}.pack", .{name}), .{});
    defer pfd.close(io);

    const bytes = try mmap(pfd, io);
    const idx: []align(page_align) u8 = try mmap(ifd, io);

    var pack = Pack{
        .bytes = bytes,
        .idx = .init(idx),
        .format = if (name.len < 60) .sha1 else .sha256,
        .objnames = &.{},
        .crc = &.{},
        .offsets = &.{},
    };
    try pack.prepare();
    return pack;
}

pub fn initAllFromDir(dir: Io.Dir, a: Allocator, io: Io) ![]Pack {
    var itr = dir.iterate();
    var packs: ArrayList(Pack) = try .initCapacity(a, 4);
    while (try itr.next(io)) |file| {
        if (!endsWith(u8, file.name, ".idx")) continue;
        try packs.append(a, try .init(dir, file.name[0 .. file.name.len - 4], io));
    }
    return try packs.toOwnedSlice(a);
}

fn prepare(p: *Pack) !void {
    if (p.format == .sha1) {
        try p.prepareWidth(20);
    } else {
        try p.prepareWidth(32);
    }
}

fn prepareWidth(pack: *Pack, comptime width: u8) !void {
    const count = pack.idx.fanout(255);
    pack.objnames = pack.idx.bytes[258 * 4 ..][0 .. width * count];
    pack.crc = @as([]u32, @ptrCast(@alignCast(pack.idx.bytes[258 * 4 + width * count ..])))[0..count];
    pack.offsets = @as([]u32, @ptrCast(@alignCast(pack.idx.bytes[258 * 4 + (width + 4) * count ..])))[0..count];
    pack.hugeoffsets = null;
}

fn mmap(f: Io.File, io: Io) ![]align(page_align) u8 {
    const stats = try f.stat(io);
    return system.mmap(f.handle, stats.size, .{});
}

fn munmap(mem: []align(page_align) const u8) void {
    system.munmap(mem);
}

pub fn offsetReader(p: *const Pack, offset: usize) Reader {
    return .fixed(p.bytes[offset..]);
}

fn orderSha(lhs: []const u8, rhs: []const u8) std.math.Order {
    for (0..@min(lhs.len, rhs.len)) |i|
        if (lhs[i] != rhs[i]) return if (lhs[i] < rhs[i]) .lt else .gt;
    return .eq;
}

pub fn contains(pack: Pack, sha: Sha) error{Ambiguous}!?u32 {
    switch (sha.hash) {
        .sha1 => return pack.containsWidth(20, sha),
        .sha256 => return pack.containsWidth(32, sha),
        .partial => if (pack.format == .sha1)
            return pack.containsWidth(20, sha)
        else
            return pack.containsWidth(32, sha),
    }
}

pub fn containsWidth(pack: Pack, comptime width: u8, sha: Sha) error{Ambiguous}!?u32 {
    const shabin: []const u8 = switch (sha.hash) {
        .sha1 => &sha.hash.sha1,
        .sha256 => &sha.hash.sha256,
        .partial => sha.hash.partial.bytes[0..@divFloor(sha.hash.partial.len, 2)],
    };
    const count: usize = pack.idx.fanoutCount(shabin[0]);
    if (count == 0) return null;

    const start: usize = if (shabin[0] > 0) pack.idx.fanout(shabin[0] - 1) else 0;

    const objnames_ptr: [*][width]u8 = @ptrCast(pack.objnames[start * width ..][0 .. count * width]);
    const objnames = objnames_ptr[0..count];

    var left: usize = 0;
    var right: usize = objnames.len;
    //var b_idx: usize = 0;
    var found: ?usize = null;

    while (left < right) {
        const mid = left + (right - left) / 2;

        switch (orderSha(shabin, objnames[mid][0..width])) {
            .eq => {
                found = mid;
                break;
            },
            .gt => left = mid + 1,
            .lt => right = mid,
        }
    }

    if (found) |f| {
        if (objnames.len > f + 1 and startsWith(u8, objnames[f + 1][0..width], shabin)) {
            return error.Ambiguous;
        } else if (f > 0 and startsWith(u8, objnames[f - 1][0..width], shabin)) {
            return error.Ambiguous;
        }
        return @byteSwap(pack.offsets[f + start]);
    }

    return null;
}

pub fn expandPrefix(pack: Pack, partial_sha: Sha.Partial) error{ Ambiguous, ShaNotFound }!Sha {
    return switch (pack.format) {
        .sha1 => return pack.expandPrefixWidth(20, partial_sha),
        .sha256 => return pack.expandPrefixWidth(32, partial_sha),
    };
}

pub fn expandPrefixWidth(pack: Pack, width: comptime_int, partial_sha: Sha.Partial) error{ Ambiguous, ShaNotFound }!Sha {
    const len: usize = @divFloor(partial_sha.len, 2);
    const partial: []const u8 = partial_sha.bytes[0..len];
    const count: usize = pack.idx.fanoutCount(partial[0]);
    if (count == 0) return error.ShaNotFound;

    const start: usize = if (partial[0] > 0) pack.idx.fanout(partial[0] - 1) else 0;

    const objnames_ptr: [*][width]u8 = @ptrCast(pack.objnames[start * width ..][0 .. count * width]);
    const objnames = objnames_ptr[0..count];

    var left: usize = 0;
    var right: usize = objnames.len;
    var found: ?usize = null;

    while (left < right) {
        const mid = left + (right - left) / 2;
        switch (orderSha(partial, &objnames[mid])) {
            .eq => {
                found = mid;
                break;
            },
            .gt => left = mid + 1,
            .lt => right = mid,
        }
    }

    if (found) |f| {
        if (objnames.len > f + 1 and startsWith(u8, &objnames[f + 1], partial)) {
            return error.Ambiguous;
        } else if (f > 0 and startsWith(u8, &objnames[f - 1], partial)) {
            return error.Ambiguous;
        }
        return .init(&objnames[f]);
    }

    return error.ShaNotFound;
}

pub fn getReaderOffset(pack: Pack, offset: u32) !Reader {
    if (offset > pack.bytes.len) return error.WTF;
    return pack.bytes[offset];
}

fn loadBytes(reader: *Reader, a: Allocator) error{ ReadFailed, OutOfMemory, StreamTooLong }![]u8 {
    var z_b: [zlib.max_window_len]u8 = undefined;
    var zl: std.compress.flate.Decompress = .init(reader, .zlib, &z_b);
    return try zl.reader.allocRemaining(a, .limited(0xffffff));
}

pub const VarInt = enum(usize) {
    _,

    pub fn read(r: *Reader) !VarInt {
        var byte: usize = try r.takeByte();
        var base: usize = byte & 0x7F;
        while (byte >= 0x80) {
            base += 1;
            byte = try r.takeByte();
            base = (base << 7) + (byte & 0x7F);
        }
        return @fromBackingInt(base);
    }

    pub fn int(vi: VarInt) usize {
        return @backingInt(vi);
    }

    pub fn format(vi: VarInt, w: *Writer) !void {
        try w.print("VarInt({})", .{@backingInt(vi)});
    }
};

pub const Instruction = packed struct(u8) {
    offset_8: bool,
    offset_16: bool,
    offset_24: bool,
    offset_32: bool,
    size_8: bool,
    size_16: bool,
    size_24: bool,
    packed_offset: bool,

    pub const Pair = struct { u32, u24 };

    pub fn take(r: *Reader) !Instruction {
        const ins = try r.takeStruct(Instruction, .little);
        if (@backingInt(ins) == 0) return error.Invalid;
        return ins;
    }

    /// Returns error.ReadDirect if bytes need to be read directly
    pub fn offsetSize(inst: Instruction, r: *Reader) !Pair {
        if (!inst.packed_offset) return error.ReadDirect;
        const offset: u32 = offset: {
            const byte: u32 = if (inst.offset_8) try r.takeByte() else 0;
            const word: u32 = if (inst.offset_16) try r.takeByte() else 0;
            const midd: u32 = if (inst.offset_24) try r.takeByte() else 0;
            const high: u32 = if (inst.offset_32) try r.takeByte() else 0;
            break :offset (high << 24) | (midd << 16) | (word << 8) | byte;
        };

        const size: u24 = size: {
            const byte: u24 = if (inst.size_8) try r.takeByte() else 0;
            const word: u24 = if (inst.size_16) try r.takeByte() else 0;
            const high: u24 = if (inst.size_24) try r.takeByte() else 0;
            const size = (high << 16) | (word << 8) | byte;

            break :size if (size == 0) 0x10000 else size;
        };

        return .{ offset, size };
    }

    test offsetSize {
        var r: Reader = .fixed(&.{0x80});

        const I: Instruction = try .take(&r);
        try std.testing.expectEqual(Instruction{
            .offset_8 = false,
            .offset_16 = false,
            .offset_24 = false,
            .offset_32 = false,
            .size_8 = false,
            .size_16 = false,
            .size_24 = false,
            .packed_offset = true,
        }, I);
        const offset, const size = try I.offsetSize(&r);
        try std.testing.expectEqual(0, offset);
        try std.testing.expectEqual(0x10000, size);
    }

    pub fn takeDecode(reader: *Reader, writer: *Writer, base: []const u8) !void {
        const inst: Instruction = try .take(reader);
        try inst.stream(reader, writer, base);
    }

    pub fn stream(inst: Instruction, r: *Reader, w: *Writer, bytes: []const u8) !void {
        const offset, const size = inst.offsetSize(r) catch |e| switch (e) {
            error.ReadDirect => return try w.writeAll(try r.take(@backingInt(inst))),
            else => return e,
        };

        if (offset + size > bytes.len) {
            log.info("offset {} size {} is larger than bytes.len {}", .{ offset, size, bytes.len });
            //log.err("bytes {s} bytes len {}", .{ bytes, bytes.len });
            //log.err("bytes {any} bytes len {}", .{ bytes, bytes.len });
            //log.err("reader {any}", .{r.buffer[0..r.end]});
            //log.err("reader {s}", .{r.buffer[0..r.end]});
            //log.err("writer {any}", .{w.buffer[0..w.end]});
            //log.err("writer {s}", .{w.buffer[0..w.end]});
            return error.CorruptObject;
        }

        try w.writeAll(bytes[offset..][0..size]);
    }
};

test Instruction {
    var r: Reader = .fixed(&.{0x80});
    const i: Instruction = try .take(&r);
    try std.testing.expectEqual(Instruction{
        .offset_8 = false,
        .offset_16 = false,
        .offset_24 = false,
        .offset_32 = false,
        .size_8 = false,
        .size_16 = false,
        .size_24 = false,
        .packed_offset = true,
    }, i);
    r = .fixed(&.{0x00});
    const e = Instruction.take(&r);

    try std.testing.expectError(error.Invalid, e);
}

fn loadDeltaRef(p: *const Pack, reader: *Reader, objs: *const Objects, a: Allocator, io: Io) Error!Packed {
    const sha = switch (p.format) {
        .sha1 => Sha.init(try reader.take(20)),
        .sha256 => Sha.init(try reader.take(32)),
    };
    log.debug("delta ref sha {f}", .{sha.text()});
    var z_b: [zlib.max_window_len]u8 = undefined;
    var zl: Decompress = .init(reader, .zlib, &z_b);
    // We don't actually need these when zlib works :)
    log.debug("loadDeltaRef base  {f}", .{try VarInt.read(&zl.reader)});
    log.debug("loadDeltaRef final {f}", .{try VarInt.read(&zl.reader)});
    var buffer: Writer.Allocating = .init(a);

    const meta = objs.metaObjectOrDelta(sha, io) catch return error.ObjectNotFound;
    var bytes: []u8 = &.{};
    var kind: Packed.Kind = .invalid;

    if (try p.contains(sha)) |offset| {
        return p.loadData(offset, objs, a, io);
    } else switch (meta.kind) {
        .commit => {
            bytes = objs.loadFromFileBytes(Commit, sha, a, io) catch unreachable;
            kind = .commit;
        },
        .tree => {
            bytes = objs.loadFromFileBytes(Tree, sha, a, io) catch unreachable;
            kind = .tree;
        },
        .blob => {
            bytes = objs.loadFromFileBytes(Blob, sha, a, io) catch unreachable;
            kind = .blob;
        },
        .tag => {
            bytes = objs.loadFromFileBytes(Tag, sha, a, io) catch unreachable;
            kind = .tag;
        },
    }

    defer a.free(bytes);
    log.debug("delta ref bytes {}", .{bytes.len});

    while (true) {
        Instruction.takeDecode(&zl.reader, &buffer.writer, bytes) catch break;
    }
    return .{
        .header = .{ .size = 0, .kind = kind },
        .data = try buffer.toOwnedSlice(),
    };
}

fn loadDeltaOffset(
    pack: *const Pack,
    reader: *Reader,
    offset: usize,
    objs: *const Objects,
    a: Allocator,
    io: Io,
) Error!Packed {
    // fd pos is offset + 2-ish because of the header read
    const srclen = try VarInt.read(reader);

    var z_b: [zlib.max_window_len]u8 = undefined;
    var zl: Decompress = .init(reader, .zlib, &z_b);
    // We don't actually need these when zlib works :)
    log.debug("loadDeltaOffset base {f}", .{try VarInt.read(&zl.reader)});
    log.debug("loadDeltaOffset final {f}", .{try VarInt.read(&zl.reader)});

    const new_offset = offset - srclen.int();
    const baseobj = try pack.loadData(new_offset, objs, a, io);
    defer a.free(baseobj.data);

    var buffer: Writer.Allocating = .init(a);
    while (true) {
        Instruction.takeDecode(&zl.reader, &buffer.writer, baseobj.data) catch break;
    }

    return .{
        .header = baseobj.header,
        .data = try buffer.toOwnedSlice(),
    };
}

pub fn loadData(p: *const Pack, offset: usize, objs: *const Objects, a: Allocator, io: Io) Error!Packed {
    var reader = p.offsetReader(offset);
    const h: Packed.Header = try .take(&reader);

    return .{
        .header = h,
        .data = switch (h.kind) {
            .commit, .tree, .blob, .tag => try loadBytes(&reader, a),
            .ofs_delta => return try p.loadDeltaOffset(&reader, offset, objs, a, io),
            .ref_delta => return try p.loadDeltaRef(&reader, objs, a, io),
            .invalid => {
                log.err("obj type ({}) not implemented", .{h.kind});
                return error.CorruptObject;
            },
        },
    };
}

fn resolveDeltaRef(p: *const Pack, reader: *Reader, objs: *const Objects, io: Io) Error!Objects.Meta {
    log.debug("resolveDeltaRef hit", .{});
    const sha = switch (p.format) {
        .sha1 => Sha.init(try reader.take(20)),
        .sha256 => Sha.init(try reader.take(32)),
    };
    return objs.meta(sha, io) catch |e| switch (e) {
        error.Ambiguous => unreachable,
        error.Io => unreachable,
        error.Canceled => return error.Canceled,
        error.CorruptObject => return error.CorruptObject,
        error.ObjectNotFound => return error.ObjectNotFound,
        error.ShaNotFound => return error.ObjectNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StreamTooLong,
        error.WrongType => return error.CorruptObject,
    };
}

pub fn resolveOffset(p: *const Pack, sha: Sha, offset: usize, objs: *const Objects, io: Io) Error!Objects.Meta {
    if (sha.eql(.empty)) @panic("unreachable");
    var reader = p.offsetReader(offset);
    const header: Packed.Header = try .take(&reader);

    return switch (header.kind) {
        .commit => return .meta(sha, .commit, header.size),
        .tree => return .meta(sha, .tree, header.size),
        .blob => return .meta(sha, .tree, header.size),
        .tag => return .meta(sha, .tree, header.size),
        .ofs_delta => {
            const newoffset = try VarInt.read(&reader);
            return try p.resolveOffset(sha, offset - newoffset.int(), objs, io);
        },
        .ref_delta => return try p.resolveDeltaRef(&reader, objs, io),
        .invalid => return error.CorruptObject,
    };
}

pub fn raze(pack: Pack) void {
    munmap(@alignCast(pack.bytes));
    munmap(@alignCast(pack.idx.bytes));
}

const Sha = @import("Sha.zig");
const Objects = @import("Objects.zig");
const Commit = @import("Commit.zig");
const Tree = @import("Tree.zig");
const Blob = @import("blob.zig");
const Tag = @import("Tag.zig");

const system = @import("../system.zig");

const std = @import("std");
const Io = std.Io;
const fs = std.fs;
const log = std.log.scoped(.git_internals);
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const zlib = std.compress.flate;
const MAP_TYPE = std.os.linux.MAP_TYPE;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const print = std.fmt.bufPrint;
const eql = std.mem.eql;
const endsWith = std.mem.endsWith;
const startsWith = std.mem.startsWith;
const bigToNative = std.mem.bigToNative;
const Decompress = std.compress.flate.Decompress;
