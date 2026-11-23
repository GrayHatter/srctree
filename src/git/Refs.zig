dir: ?Io.Dir,
map: Map,
remotes: StringArrayHashMap(Remote) = .empty,

const Refs = @This();

pub const Named = enum {
    HEAD,
    heads,
    notes,
    remotes,
    tags,
};

pub const Map = StringArrayHashMap(Ref);

pub const empty: Refs = .{
    .dir = null,
    .map = .empty,
};

pub fn init(dir: Io.Dir) Refs {
    return .{ .dir = dir };
}

//pub fn walk(refs: *Refs, a: Allocator, io: Io) !void {
//
//}

const cutPrefix = std.mem.cutPrefix;
const find = std.mem.find;
pub fn load(refs: *Refs, r: *const Repo, packed_time: Io.Timestamp, a: Allocator, io: Io) !void {
    if (r.dir.openDir(io, "refs", .{ .iterate = true })) |*ndir| {
        defer ndir.close(io);
        var walker = try ndir.walkSelectively(a);
        defer walker.deinit();
        while (try walker.next(io)) |next| {
            try walker.enter(io, next);
            if (next.kind != .file) continue;
            var f = next.dir.openFile(io, next.basename, .{}) catch continue;
            defer f.close(io);
            const stat = try f.stat(io);
            const newer = packed_time.nanoseconds < stat.mtime.nanoseconds;
            // surely enough for sha-50 right?
            var buf: [256]u8 = undefined;
            var reader = f.reader(io, &buf);
            const line = try reader.interface.takeDelimiter('\n') orelse continue;
            if (cutPrefix(u8, next.path, "remotes/")) |name| {
                if (find(u8, line, "ref: ")) |_| continue;
                refs.addRemote(name, .init(line), a) catch continue;
            } else if (cutPrefix(u8, next.path, "heads/")) |name| {
                if (find(u8, line, "ref: ")) |_| continue;
                try refs.addBranch(name, .init(line), newer, a);
            } else if (cutPrefix(u8, next.path, "diffs/")) |_| {
                if (find(u8, line, "ref: ")) |_| continue;
                const name = try a.dupe(u8, next.path);
                if (try refs.map.fetchPut(a, name, .{ .sha = .init(line) })) |_| {
                    a.free(name);
                }
            } else if (cutPrefix(u8, next.path, "tags/")) |name| {
                if (find(u8, line, "ref: ")) |_| {
                    log.warn("skipping tag '{s}'", .{name});
                    continue;
                }
                try refs.addTag(name, .init(line), a);
            }
        }
    } else |_| {}

    if (r.dir.openFile(io, "HEAD", .{})) |*f| {
        defer f.close(io);
        var buff: [0xFF]u8 = undefined;

        const size = (try f.stat(io)).size;
        var reader = f.reader(io, &buff);
        try reader.interface.fill(size);
        const head = buff[0..size];

        if (cutPrefix(u8, trim(head), "ref: refs/")) |head_str| {
            //if (r.ref(head_str)) |found| {
            //    try local.put(a, try a.dupe(u8, "HEAD"), .{ .sha = found });
            //} else |_| try local.put(a, try a.dupe(u8, "HEAD"), .{ .ref = try a.dupe(u8, head_str) });
            // repo sync agent requires a ref: refs/ to a valid remote HEAD
            try refs.map.put(a, try a.dupe(u8, "HEAD"), .{ .ref = try a.dupe(u8, head_str) });
        } else {
            try refs.map.put(a, try a.dupe(u8, "HEAD"), .{ .sha = .init(trim(head)) });
        }
    } else |_| {}
}

// TODO unpub
pub fn addRemote(refs: *Refs, ref_name: []const u8, sha: Sha, a: Allocator) !void {
    const remote, const branch_str = std.mem.cut(u8, ref_name, "/") orelse return error.BadRemoteName;
    const remote_gop = try refs.remotes.getOrPut(a, remote);
    if (!remote_gop.found_existing) {
        remote_gop.key_ptr.* = try a.dupe(u8, remote);
        remote_gop.value_ptr.* = .{
            .name = remote_gop.key_ptr.*,
            .url = null,
            .fetch = null,
            .refs = .empty,
        };
    }

    const branch = try a.dupe(u8, branch_str);
    const sha_txt = try sha.textAlloc(a);
    if (try remote_gop.value_ptr.refs.map.fetchPut(a, branch, .{ .heads = sha_txt })) |old| {
        a.free(old.value.heads);
        a.free(branch);
    }
}

// TODO unpub
pub fn addTag(refs: *Refs, name: []const u8, sha: Sha, a: Allocator) !void {
    const gop = try refs.map.getOrPut(a, name);
    if (!gop.found_existing) {
        gop.value_ptr.* = .{ .tag = try sha.textAlloc(a) };
        gop.key_ptr.* = try a.dupe(u8, name);
    }
}

// TODO unpub
pub fn addBranch(refs: *Refs, name: []const u8, sha: Sha, newer: bool, a: Allocator) !void {
    const gop = try refs.map.getOrPut(a, name);
    if (!gop.found_existing) {
        gop.key_ptr.* = try a.dupe(u8, name);
        gop.value_ptr.* = .{ .heads = try sha.textAlloc(a) };
    } else if (newer) {
        a.free(gop.value_ptr.*.heads);
        gop.value_ptr.* = .{ .heads = try sha.textAlloc(a) };
    }
}

pub fn count(rm: *const Refs) usize {
    return rm.map.count();
}

pub fn get(refs: *const Refs, name: []const u8) ?Ref {
    return refs.map.get(name);
}

pub fn raze(refs: *Refs, a: Allocator) void {
    for (refs.remotes.values()) |*remote| remote.raze(a);
    refs.remotes.deinit(a);
    for (refs.map.keys(), refs.map.values()) |key, val| {
        a.free(key);
        switch (val) {
            .heads, .ref, .remote, .tag => |r| a.free(r),
            .diff => {},
            .sha => {},
        }
    }
    refs.map.deinit(a);
}

fn trim(str: []const u8) []const u8 {
    return std.mem.trim(u8, str, &std.ascii.whitespace);
}

const Remote = @import("Remote.zig");
const Repo = @import("Repo.zig");
const Sha = @import("Sha.zig");
const git = @import("../git.zig");
const Ref = git.Ref;

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const indexOf = std.mem.indexOf;
const zstd = std.compress.zstd;
const log = std.log.scoped(.git);
const StringArrayHashMap = std.StringArrayHashMapUnmanaged;
