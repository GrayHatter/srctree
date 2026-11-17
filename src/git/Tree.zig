sha: Sha,
bytes: []u8,
name: ?[]const u8,
parent: ?*const Tree,
basepath: ?[]const u8,

const Tree = @This();

pub fn init(sha: Sha, blob: []u8) Tree {
    return .{
        .sha = sha,
        .bytes = blob,
        .name = null,
        .parent = null,
        .basepath = null,
    };
}

pub fn load(sha: Sha, repo: *const Repo, a: Allocator, io: Io) !Tree {
    return repo.objects.load(Tree, sha, a, io) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        error.CorruptObject => return error.CorruptObject,
        error.Io => return error.Io,
        error.ObjectNotFound => return error.ObjectNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        error.ShaNotFound => return error.ShaNotFound,
        error.StreamTooLong => return error.StreamTooLong,
        error.WrongType => return error.WrongType,
        error.Ambiguous => unreachable, // You're holding it wrong
    };
}

pub const CheckoutError = error{
    OutOfMemory,
    Canceled,
    Io,
    StreamTooLong,
    TreeNotFound,
    CorruptObject,
};

pub fn checkout(t: Tree, dir: Io.Dir, repo: *const Repo, a: Allocator, io: Io) CheckoutError!void {
    log.debug("checkout {f}\n", .{t.sha.text()});
    var itr = t.iterate();
    while (itr.next()) |file| {
        switch (file.mode) {
            .file, .exec => {
                log.debug("creating file {s}", .{file.name});
                const data: ?Blob = switch (file.data) {
                    .unloaded => try file.data.reload(repo, a, io),
                    else => null,
                };
                defer if (data) |d| d.raze(a);
                const new = dir.createFile(io, file.name, .{}) catch return error.Io;
                defer new.close(io);
                new.writePositionalAll(io, (data orelse file).data.blob, 0) catch return error.Io;
            },
            .dir => {
                log.debug("creating dir {s}", .{file.name});
                const tree2 = Tree.load(file.sha, repo, a, io) catch |e| switch (e) {
                    error.Canceled => return error.Canceled,
                    error.CorruptObject => return error.CorruptObject,
                    error.Io => return error.Io,
                    error.ObjectNotFound, error.ShaNotFound => return error.TreeNotFound,
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return error.StreamTooLong,
                    error.WrongType => unreachable,
                };
                defer tree2.raze(a);
                const new = dir.createDirPathOpen(io, file.name, .{}) catch return error.Io;
                defer new.close(io);
                try tree2.checkout(new, repo, a, io);
            },
            .submodule => log.err("Ignoring submodule during checkout", .{}),
        }
    }
}

test checkout {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    defer repo.raze(a, io);
    try repo.loadData(a, io);
    var commit = try repo.HEAD(a, io);
    defer commit.raze(a);
    const tree = try commit.loadTree(&repo, a, io);
    defer tree.raze(a);

    var tdir = std.testing.tmpDir(.{ .iterate = true });
    defer tdir.cleanup();

    try tree.checkout(tdir.dir, &repo, a, io);
    var w = try tdir.dir.walk(a);
    defer w.deinit();
    var b: [0x8000]u8 = undefined;
    var c: usize = 0;
    var found_build_zon = false;
    while (try w.next(io)) |file| {
        c += 1;
        if (eql(u8, file.path, "build.zig.zon")) {
            found_build_zon = true;
            const file_data = try tdir.dir.readFile(io, file.path, &b);

            if (find(u8, file_data, ".fingerprint = 0x4eee355ffa6e50b7,") == null) {
                return error.FingerprintMissing;
            }
        }
        log.debug("walk {s}\n", .{file.path});
    }
    if (!found_build_zon) return error.BuildZigZonMissing;
    try std.testing.expect(c > 20); // Assume we have at least 20 files in this repo
}

pub const DescendError = error{
    Canceled,
    CorruptObject,
    CurrentTree,
    InvalidPath,
    InvalidTreeSha,
    Io,
    NotATree,
    OutOfMemory,
    PathNotFound,
};

// TODO leaks
pub fn descend(from: *const Tree, path: []const u8, repo: *const Repo, a: Allocator, io: Io) DescendError!Tree {
    var path_itr = componentIterator(path);
    const first = path_itr.first() orelse return error.CurrentTree;

    var itr = from.iterate();
    while (itr.next()) |next| {
        if (!eql(u8, next.name, first.name)) continue;

        if (repo.objects.load(Tree, next.sha, a, io)) |new| {
            errdefer new.raze(a);

            if (path_itr.next()) |_| {
                defer a.free(new.bytes);
                const tree: Tree = .{
                    .bytes = new.bytes,
                    .sha = new.sha,
                    .parent = from,
                    .name = next.name,
                    .basepath = path_itr.path[0..path_itr.end_index],
                };
                var child = try tree.descend(path_itr.path[path_itr.start_index..], repo, a, io);
                child.basepath = path_itr.path[0..path_itr.end_index];
                return child;
            }

            return .{
                .bytes = new.bytes,
                .sha = new.sha,
                .parent = from,
                .name = next.name,
                .basepath = path_itr.path[0..path_itr.end_index],
            };
        } else |_| return error.InvalidTreeSha;
    }
    return error.PathNotFound;
}

// TODO leaks
pub fn descendBlob(from: *const Tree, path: []const u8, repo: *const Repo, a: Allocator, io: Io) DescendError!Blob {
    var path_itr = componentIterator(path);
    const first = path_itr.first() orelse return error.InvalidPath;

    var itr = from.iterate();
    while (itr.next()) |next| {
        if (!eql(u8, next.name, first.name)) continue;

        const new_tree = repo.objects.load(Tree, next.sha, a, io) catch |e| switch (e) {
            error.WrongType => {
                var bl = repo.objects.load(Blob, next.sha, a, io) catch return error.PathNotFound;
                bl.name = path_itr.path[path_itr.start_index..];
                return bl;
            },
            error.Io => return error.Io,
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.OutOfMemory,
            error.ShaNotFound => return error.CorruptObject,
            error.Ambiguous => unreachable,
            error.CorruptObject => return error.CorruptObject,
            error.ObjectNotFound => return error.PathNotFound,
        };
        errdefer new_tree.raze(a);

        if (path_itr.next()) |_| {
            defer a.free(new_tree.bytes);
            const tree = try a.create(Tree);
            errdefer a.destroy(tree);
            tree.* = .{
                .bytes = new_tree.bytes,
                .sha = new_tree.sha,
                .parent = from,
                .name = next.name,
                .basepath = path_itr.path[0..path_itr.end_index],
            };
            return try tree.descendBlob(path_itr.path[path_itr.start_index..], repo, a, io);
        }
    }
    return error.PathNotFound;
}

pub fn count(tree: Tree) usize {
    const width = tree.sha.size();
    const blob = tree.bytes;
    var i: usize = 0;
    if (find(u8, blob, "tree ")) |tidx| {
        if (findScalarPos(u8, blob, i, 0)) |index| {
            // This is probably wrong for large trees, but #YOLO
            std.debug.assert(tidx == 0);
            std.debug.assert(eql(u8, "tree ", blob[0..5]));
            i = index + 1;
        }
    }
    var real_count: usize = 0;
    while (findScalarPos(u8, blob, i, 0)) |str_end| {
        var mode: [6]u8 = @splat('0');
        var name = blob[i + 7 .. str_end];
        if (blob[i] == '1') {
            @memcpy(mode[0..6], blob[i..][0..6]);
        } else if (blob[i] == '4') {
            @memcpy(mode[1..6], blob[i..][0..5]);
            name = blob[i + 6 .. str_end];
        }
        real_count += 1;
        i = str_end + width + 1;
    }

    return real_count;
}

pub const Iterator = struct {
    tree: *const Tree,
    idx: usize = 0,

    pub fn next(itr: *Iterator) ?Blob {
        const width = itr.tree.sha.size();
        const blob = itr.tree.bytes;
        if (itr.idx >= blob.len) return null;
        while (findScalarPos(u8, blob, itr.idx, 0)) |str_end| {
            defer itr.idx = str_end + width + 1;
            const mode: git.Mode, const name: []const u8 = if (blob[itr.idx] == '1') .{
                .fromBytes(blob[itr.idx..][0..6]),
                blob[itr.idx + 7 .. str_end],
            } else if (blob[itr.idx] == '4') .{
                .fromBytes(blob[itr.idx..][0..5]),
                blob[itr.idx + 6 .. str_end],
            } else unreachable;
            return .init(.init(blob[str_end + 1 ..][0..width]), mode, name, null);
        }
        return null;
    }

    pub fn peek(itr: *Iterator) ?Blob {
        const idx = itr.idx;
        defer itr.idx = idx;
        return itr.peek();
    }

    pub fn toSlice(itr: *Iterator, a: Allocator) ![]Blob {
        var list: ArrayList(Blob) = .empty;
        while (itr.next()) |nxt| try list.append(a, nxt);
        return try list.toOwnedSlice(a);
    }
};

pub fn iterate(tree: *const Tree) Iterator {
    if (startsWith(u8, tree.bytes, "tree "))
        if (findScalarPos(u8, tree.bytes, 0, 0)) |index|
            return .{ .tree = tree, .idx = index + 1 };
    return .{ .tree = tree, .idx = 0 };
}

pub fn changedSet(self: Tree, repo: *const Repo, a: Allocator, io: Io) ![]ChangeSet {
    const head = try repo.HEAD(a, io);
    defer head.raze(a);
    return self.changedSetFrom(repo, &head, a, io);
}

pub fn changedSetFrom(self: *const Tree, repo: *const Repo, commit: *const Commit, a: Allocator, io: Io) ![]ChangeSet {
    return try ChangeSet.fromCommit(self, repo, commit, a, io);
}

pub fn raze(tree: Tree, a: Allocator) void {
    a.free(tree.bytes);
}

pub fn format(self: Tree, out: *Io.Writer) !void {
    var f: usize = 0;
    var d: usize = 0;
    var itr = self.iterate();

    while (itr.next()) |obj| {
        if (obj.mode[0] == 48)
            d += 1
        else
            f += 1;
    }
    try out.print("Tree{{ {} Objects, {} files {} directories }}", .{ self.count(), f, d });
}

test "traverse" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = Io.Dir.cwd().openDir(io, "repos/hastur", .{}) catch return error.SkipZigTest;
    var repo = try Repo.init(cwd, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);
}

test "tree decom" {
    var a = std.testing.allocator;
    const io = std.testing.io;
    var cwd = Io.Dir.cwd();

    var file = cwd.openFile(io, "./.git/objects/5e/dabf724389ef87fa5a5ddb2ebe6dbd888885ae", .{}) catch |err|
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
    var z_b: [2048]u8 = undefined;
    var d = zstd.Decompress.init(&reader.interface, &z_b, .{});
    try d.reader.fillMore();
    const b = d.reader.buffered();
    const buf = try a.dupe(u8, b[0..]);
    defer a.free(buf);
    const blob = buf[(find(u8, buf, "\x00") orelse unreachable) + 1 ..];
    const tree: Tree = .init(.init("5edabf724389ef87fa5a5ddb2ebe6dbd888885ae"), blob);
    defer tree.raze(a);
    var itr = tree.iterate();
    while (itr.next()) |tobj| {
        if (false) std.debug.print("{s} {s} {s}\n", .{ tobj.mode, tobj.hash, tobj.name });
    }
    if (false) std.debug.print("{}\n", .{tree});
}

test "mk sub tree" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    defer repo.raze(a, io);

    try repo.loadData(a, io);

    const cmtt = try repo.HEAD(a, io);
    defer cmtt.raze(a);

    var tree = try cmtt.loadTree(&repo, a, io);
    defer tree.raze(a);

    var itr = tree.iterate();
    var blob: Blob = blb: while (itr.next()) |obj| {
        if (eql(u8, obj.name, "src")) break :blb obj;
    } else return error.ExpectedBlobMissing;
    var subtree = try blob.toTree(&repo, a, io);
    if (false) std.debug.print("{any}\n", .{subtree});
    var subitr = subtree.iterate();
    while (subitr.next()) |obj| {
        std.log.debug("{any}", .{obj});
    }

    subtree.raze(a);
}

test "commit mk sub tree" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);

    const cmtt = try repo.HEAD(a, io);
    defer cmtt.raze(a);

    const tree = try cmtt.loadTree(&repo, a, io);
    defer tree.raze(a);

    {
        var itr = tree.iterate();
        var blob: Blob = blb: while (itr.next()) |obj| {
            if (eql(u8, obj.name, "src")) break :blb obj;
        } else return error.ExpectedBlobMissing;
        var subtree = try blob.toTree(&repo, a, io);
        defer subtree.raze(a);
    }

    var subitr = tree.iterate();
    var changes: usize = 0;
    var sha: Sha = .empty;
    while (subitr.next()) |obj| {
        std.log.debug("/ {any}", .{obj});
        if (!sha.eql(obj.sha)) {
            sha = obj.sha;
            changes += 1;
        }
    }
    try std.testing.expect(changes > 8);
    changes = 0;

    {
        const tree_src = try tree.descend("src", &repo, a, io);
        defer tree_src.raze(a);
        var itr = tree_src.iterate();
        while (itr.next()) |obj| {
            std.log.debug("src/ {s: <30} {f}", .{ obj.name, obj.sha.text() });
            if (!sha.eql(obj.sha)) {
                sha = obj.sha;
                changes += 1;
            }
        }
    }
    try std.testing.expect(changes > 20); // TODO write a real test, or generate vectors
    changes = 0;

    {
        const tree_src_endpt = try tree.descend("src/endpoints", &repo, a, io);
        defer tree_src_endpt.raze(a);
        var itr = tree_src_endpt.iterate();
        while (itr.next()) |obj| {
            std.log.debug("src/endpoints {s: <30} {f}", .{ obj.name, obj.sha.text() });
            if (!sha.eql(obj.sha)) {
                sha = obj.sha;
                changes += 1;
            }
        }
        try std.testing.expect(changes > 8); // TODO write a real test, or generate vectors
        changes = 0;

        const changed = try tree_src_endpt.changedSet(&repo, a, io);
        defer a.free(changed);
        for (changed) |c| {
            std.log.debug("src/endpoints {s: <30} {f}", .{ c.name, c.sha.text() });
            if (!sha.eql(c.sha)) {
                sha = c.sha;
                changes += 1;
            }
            c.raze(a);
        }
        try std.testing.expect(changes > 2); // TODO write a real test, or generate vectors
        changes = 0;
    }
}

const Sha = @import("Sha.zig");
const Repo = @import("Repo.zig");
const Blob = @import("blob.zig");
const Commit = @import("Commit.zig");
const ChangeSet = @import("changeset.zig");
const git = @import("../git.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const log = std.log.scoped(.git_tree);
const bufPrint = std.fmt.bufPrint;
const zstd = std.compress.zstd;
const find = std.mem.find;
const findScalarPos = std.mem.findScalarPos;
const join = std.mem.join;
const countScalar = std.mem.countScalar;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const assert = std.debug.assert;
const componentIterator = std.fs.path.componentIterator;
