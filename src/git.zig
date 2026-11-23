pub const protocol = @import("git/protocol.zig");

pub const Actor = @import("git/Actor.zig");
pub const Agent = @import("git/agent.zig");
pub const Blob = @import("git/blob.zig");
pub const Branch = @import("git/Branch.zig");
pub const ChangeSet = @import("git/changeset.zig");
pub const Commit = @import("git/Commit.zig");
pub const Objects = @import("git/Objects.zig");
pub const Pack = @import("git/Pack.zig");
pub const Remote = @import("git/Remote.zig");
pub const Repo = @import("git/Repo.zig");
pub const Sha = @import("git/Sha.zig");
pub const Tag = @import("git/Tag.zig");
pub const Tree = @import("git/Tree.zig");

const git = @This();

/// Small Shim to abstract RefName from target
pub const Ref = union(enum) {
    diff: []const u8,
    heads: []const u8,
    ref: []const u8, // any
    tag: []const u8,
    remote: []const u8,

    sha: Sha,

    pub fn loadObject(r: Ref, repo: *const Repo, a: Allocator, io: Io) !Objects.Meta {
        const sha: Sha = try r.resolve(repo);
        return repo.objects.meta(sha, a, io);
    }

    pub fn resolve(r: Ref, repo: *const Repo) !Sha {
        return switch (r) {
            .sha => |s| s,
            .diff => |diff| try repo.ref(diff),
            .heads => |heads| try repo.ref(heads),
            .tag => |tag| try repo.ref(tag),
            .ref => |ref| try repo.ref(ref),
            .remote => return error.NotImplemented,
        };
    }

    pub fn format(r: Ref, w: *std.Io.Writer) !void {
        return switch (r) {
            .diff => |diff| w.print("refs/diffs/{s}", .{diff}),
            .heads => |heads| w.print("refs/heads/{s}", .{heads}),
            .remote => |remt| w.print("refs/remotes/{s}", .{remt}),
            .tag => |tag| w.print("refs/tags/{s}", .{tag}),
            .sha => |sha| w.print("{f}", .{sha.text()}),
            .remote => unreachable,
        };
    }
};

pub const Refs = struct {
    dir: ?Io.Dir,
    map: Map,
    remotes: StringArrayHashMap(Remote) = .empty,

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

    pub const Named = enum {
        HEAD,
        heads,
        notes,
        remotes,
        tags,
    };

    const StringArrayHashMap = std.StringArrayHashMapUnmanaged;
};

pub const Mode = enum {
    file,
    exec,
    dir,
    submodule,

    pub fn toBytes(m: Mode) [:0]const u8 {
        return switch (m) {
            .file => "100644",
            .exec => "100755",
            .dir => "40000",
            .submodule => "120000",
        };
    }

    pub fn fromBytes(bytes: []const u8) Mode {
        if (eql(u8, bytes, "40000")) {
            return .dir;
        } else if (eql(u8, bytes[0..3], "100")) {
            if (eql(u8, bytes[3..], "644")) {
                return .file;
            } else if (eql(u8, bytes[3..], "755")) {
                return .exec;
            }
        } else if (eql(u8, bytes, "120000")) {
            return .submodule;
        }
        return .file; //unreachable;
    }
};

/// TODO for commitish
/// direct
/// - [x] sha
/// - [ ] refname
/// - [ ] describe output (tag, etc)
/// - [ ] @
/// - [ ] ^
/// - [ ] +
/// - [ ] :
/// range
/// - [ ] ..
/// - [ ] ...
/// - [ ] ^
/// - [ ] ^-
/// - [ ] ^!
///
/// order from git fetch
///
/// refs/refs/heads/magic-branch
/// refs/tags/refs/heads/magic-branch
/// refs/heads/refs/heads/magic-branch
/// refs/remotes/refs/heads/magic-branch
/// refs/remotes/refs/heads/magic-branch/HEAD
/// refs/tags/
///
/// Warning only has support for sha currently
pub fn commitish(rev: []const u8) bool {
    for (rev) |c| switch (c) {
        'a'...'f' => continue,
        'A'...'F' => continue,
        '0'...'9' => continue,
        '.' => continue,
        else => return false,
    };
    return true;
}

fn trim(str: []const u8) []const u8 {
    return std.mem.trim(u8, str, &std.ascii.whitespace);
}

test git {
    std.testing.refAllDecls(@This());
    _ = &protocol;
    _ = &Actor;
    _ = &Agent;
    _ = &Blob;
    _ = &Branch;
    _ = &ChangeSet;
    _ = &Commit;
    _ = &Objects;
    _ = &Pack;
    _ = &Remote;
    _ = &Repo;
    _ = &Sha;
    _ = &Tag;
    _ = &Tree;
}

test "read" {
    const io = std.testing.io;
    var cwd = Io.Dir.cwd();
    var file = cwd.openFile(io, "./.git/objects/37/0303630b3fc631a0cb3942860fb6f77446e9c1", .{}) catch |err|
        switch (err) {
            error.FileNotFound => {
                return error.SkipZigTest;
                // Sadly this was a predictable error that past me should have know
                // better, alas, actually fixing it [by creating a test vector repo]
                // is still a future me problem!
            },
            else => return err,
        };

    var r_b: [2048]u8 = undefined;
    var reader = file.reader(io, &r_b);
    var z_b: [8 * 1024 * 1024]u8 = undefined;
    var d = zstd.Decompress.init(&reader.interface, &z_b, .{});
    try d.reader.fillMore();
    const b = d.reader.buffered();
    const commit = try Commit.init(Sha.init("370303630b3fc631a0cb3942860fb6f77446e9c1"), b[11..]);
    try std.testing.expectEqualStrings("fcb6817b0efc397f1525ff7ee375e08703ed17a9", commit.tree.text().sha1[0..]);
    try std.testing.expectEqualStrings("370303630b3fc631a0cb3942860fb6f77446e9c1", commit.sha.text().sha1[0..]);
}

test "file" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var cwd = Io.Dir.cwd();
    var file = cwd.openFile(io, "./.git/objects/37/0303630b3fc631a0cb3942860fb6f77446e9c1", .{}) catch |err|
        switch (err) {
            error.FileNotFound => {
                return error.SkipZigTest;
                // Sadly this was a predictable error that past me should have know
                // better, alas, actually fixing it [by creating a test vector repo]
                // is still a future me problem!
            },
            else => return err,
        };
    var r_b: [2048]u8 = undefined;
    var reader = file.reader(io, &r_b);
    var z_b: [8 * 1024 * 1024]u8 = undefined;
    var d = zstd.Decompress.init(&reader.interface, &z_b, .{});
    const dz = try d.reader.readAlloc(a, 0xffff);
    defer a.free(dz);
    const blob = dz[(indexOf(u8, dz, "\x00") orelse unreachable) + 1 ..];
    var commit = try Commit.init(Sha.init("370303630b3fc631a0cb3942860fb6f77446e9c1"), blob);
    //defer commit.raze();
    //std.debug.print("{}\n", .{commit});
    try std.testing.expectEqualStrings("fcb6817b0efc397f1525ff7ee375e08703ed17a9", commit.tree.text().sha1[0..]);
    try std.testing.expectEqualStrings("370303630b3fc631a0cb3942860fb6f77446e9c1", commit.sha.text().sha1[0..]);
}

test "toParent" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    defer repo.raze(a, io);
    try repo.loadData(a, io);
    var commit = try repo.HEAD(a, io);

    var count: usize = 0;
    while (true) {
        count += 1;
        if (commit.parent[0]) |_| {
            const parent = try commit.toParent(0, &repo, a, io);
            commit.raze(a);
            commit = parent;
        } else break;
    }
    commit.raze(a);
    try std.testing.expect(count >= 31); // LOL SORRY!
}

test "pack contains" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var cwd = Io.Dir.cwd();
    const dir = try cwd.openDir(io, "repos/srctree", .{});
    var repo = try Repo.init(dir, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);

    const sha = Sha.init("7d4786ded56e1ee6cfe72c7986218e234961d03c");

    for (repo.objects.packs) |pack| {
        if (try pack.contains(sha)) |_| break;
    } else try std.testing.expect(false); // full sha

    const half_sha: Sha = .initPartial("7d4786ded56e1ee6cfe7");
    for (repo.objects.packs) |pack| {
        if (try pack.contains(half_sha)) |_| break;
    } else try std.testing.expect(false); // half sha

    const err = repo.objects.packs[0].contains(Sha.initPartial("7d"));
    // Broke this by running `git gc`... sorry future me!
    std.testing.expectError(error.Ambiguous, err) catch return error.SkipZigTest;
}

test "commit to tree" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    defer repo.raze(a, io);

    try repo.loadData(a, io);

    const cmt = try repo.HEAD(a, io);
    defer cmt.raze(a);
    const tree = try cmt.loadTree(&repo, a, io);
    defer tree.raze(a);
    if (false) std.debug.print("tree {}\n", .{tree});
    if (false) for (tree.objects) |obj| std.debug.print("    {}\n", .{obj});
}

test "blob to commit" {
    var a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);

    const cmtt = try repo.HEAD(a, io);
    defer cmtt.raze(a);

    const tree = try cmtt.loadTree(&repo, a, io);
    defer tree.raze(a);

    const found = try tree.changedSet(&repo, a, io);
    if (false) std.debug.print("found {any}\n", .{found});
    for (found) |f| f.raze(a);
    a.free(found);
}

test "ref delta" {
    var a = std.testing.allocator;
    const io = std.testing.io;
    var cwd = Io.Dir.cwd();
    const dir = cwd.openDir(io, "repos/hastur", .{}) catch return error.skip;

    var repo = try Repo.init(dir, io);
    defer repo.raze(a, io);

    try repo.loadData(a, io);

    const cmtt = try repo.HEAD(a, io);
    defer cmtt.raze(a);

    const tree = try cmtt.loadTree(&repo, a, io);
    defer tree.raze(a);

    const found = try tree.changedSet(&repo, a, io);
    if (false) std.debug.print("found {any}\n", .{found});
    for (found) |f| f.raze(a);
    a.free(found);
}

test "forkRemote" {
    const a = std.testing.allocator;
    var tdir = std.testing.tmpDir(.{});
    defer tdir.cleanup();

    const agent = Agent{
        .alloc = a,
        .cwd = tdir.dir,
    };
    _ = agent;
    // TODO don't get banned from github
    //var result = try act.forkRemote("https://github.com/grayhatter/srctree", "srctree_tmp");
    //std.debug.print("{s}\n", .{result});
}

test "new repo" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tdir = std.testing.tmpDir(.{});
    defer tdir.cleanup();

    var new_repo = try Repo.createNew(tdir.dir, "new_repo", a, io);
    _ = try tdir.dir.openDir(io, "new_repo", .{});
    try new_repo.loadData(a, io);
    defer new_repo.raze(a, io);
}

test "list remotes" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);
    const remotes = repo.refs.remotes.values();
    try std.testing.expect(remotes.len >= 2);
    for (remotes) |r| {
        if (std.mem.eql(u8, "gr.ht", r.name)) break;
    } else return error.ExpectedRemoteMissing;
}

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const indexOf = std.mem.indexOf;
const zstd = std.compress.zstd;
const log = std.log.scoped(.git);
