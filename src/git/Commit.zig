bytes: []u8 = &.{},
sha: Sha,
tree: Sha,
/// 9 ought to be enough for anyone... or at least robinli ... at least for a while
/// TODO fix and make this dynamic
parent: [9]?Sha = @splat(null),
author: Actor,
committer: Actor,
extra_header_count: usize = 0,

/// Raw message including the title and body
message: []const u8,
title: []const u8,
body: []const u8,
gpgsig: ?GPGSig,

ptr_parent: ?*Commit = null, // TOOO multiple parents

const Commit = @This();

pub fn init(sha: Sha, data: []const u8) !Commit {
    var r: Reader = .fixed(data);
    return take(sha, &r);
}

pub fn take(sha: Sha, r: *Reader) !Commit {
    var p_idx: usize = 0;
    var parent: [9]?Sha = @splat(null);
    var tree: ?Sha = null;
    var author: ?Actor = null;
    var committer: ?Actor = null;
    var header_count: usize = 0;

    const width: usize = switch (sha.hash) {
        .sha1 => 40,
        .sha256 => 64,
        .partial => unreachable,
    };

    while (r.takeSentinel('\n')) |line| {
        if (line.len == 0) break;
        if (cutPrefix(u8, line, "gpgsig ")) |_| {
            gpgSig(r) catch |e| {
                log.err("GPG sig failed {}\n", .{e});
                log.debug("full stack '''\n{s}\n'''\n", .{r.buffered()});
                return e;
            };
            continue;
        }
        if (trim(u8, line, " \t").len != line.len) continue;
        if (cutPrefix(u8, line, "tree ")) |payload| {
            tree = .init(payload[0..width]);
        } else if (cutPrefix(u8, line, "parent ")) |payload| {
            if (p_idx >= parent.len) return error.TooManyParents;
            parent[p_idx] = .init(payload[0..width]);
            p_idx += 1;
        } else if (cutPrefix(u8, line, "author ")) |athr| {
            author = try .take(@ptrCast(athr));
        } else if (cutPrefix(u8, line, "committer ")) |cmtr| {
            committer = try .take(@ptrCast(cmtr));
        } else {
            inline for (&.{ "change-id", "mergetag" }) |other_header| {
                if (cutPrefix(u8, line, other_header)) |_| {
                    log.debug("unsupported git header: '{s}'\n\t\t'{any}'", .{ other_header, line });
                    break;
                }
            } else {
                log.warn("unknown header: {any} '{s}'", .{ line, line });
                if (comptime debug_mode) return error.UnknownHeader;
            }
            header_count += 1;
        }
    } else |_| {}

    var message = r.buffered();
    var title: []const u8 = message;
    var body: []const u8 = "";
    if (find(u8, message, "\n\n")) |nl| {
        title = message[0..nl];
        body = message[nl + 2 ..];
    }

    return .{
        .sha = sha,
        .tree = tree orelse return error.TreeMissing,
        .parent = parent,
        .author = author orelse return error.AuthorMissing,
        .committer = committer orelse return error.CommitterMissing,
        .extra_header_count = header_count,
        .message = message,
        .title = title,
        .body = body,
        .gpgsig = null, // TODO still unimplemented
    };
}

pub fn initOwned(sha: Sha, data: []u8) !Commit {
    var commit = try init(sha, data);
    commit.bytes = data;
    return commit;
}

pub fn iterate(cmt: Commit, repo: *const Repo) Commiterator {
    return .init(cmt, .linear, repo);
}

pub fn toParent(self: Commit, idx: u8, repo: *const Repo, a: Allocator, io: Io) !Commit {
    if (idx >= self.parent.len) return error.NoParent;
    if (self.parent[idx]) |parent| {
        return try repo.objects.load(Commit, parent, a, io);
    }
    return error.NoParent;
}

pub const LoadTreeError = error{
    NotATree,
    CurrentTree,
    InvalidTreeSha,
    PathNotFound,
    TreeNotFound,
} || Objects.LoadError;

pub fn loadTree(commit: Commit, repo: *const Repo, a: Allocator, io: Io) LoadTreeError!Tree {
    return try repo.objects.load(Tree, commit.tree, a, io);
}

pub fn loadTreeDescend(commit: Commit, baseN: ?[]const u8, repo: *const Repo, a: Allocator, io: Io) LoadTreeError!Tree {
    const base = baseN orelse return commit.loadTree(repo, a, io);
    if (repo.objects.load(Tree, commit.tree, a, io)) |tree| {
        if (tree.descend(base, repo, a, io)) |des| {
            defer tree.raze(a);
            return des;
        } else |err| switch (err) {
            error.CurrentTree => return tree,
            error.Canceled => return error.Canceled,
            error.CorruptObject => return error.CorruptObject,
            error.InvalidPath => return error.PathNotFound,
            error.InvalidTreeSha => return error.InvalidTreeSha,
            error.Io => return error.Io,
            error.NotATree => return error.NotATree,
            error.OutOfMemory => return error.OutOfMemory,
            error.PathNotFound => return error.PathNotFound,
        }
    } else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WrongType => return error.NotATree,
        error.Io => return error.Io,
        error.Canceled => return error.Canceled,
        error.StreamTooLong => return error.StreamTooLong,
        error.Ambiguous => unreachable,
        error.CorruptObject => return error.CorruptObject,
        error.ObjectNotFound => return error.TreeNotFound,
        error.ShaNotFound => return error.TreeNotFound,
    }
}

pub fn raze(self: Commit, a: Allocator) void {
    a.free(self.bytes);
}

pub fn format(cmt: Commit, out: *Writer) !void {
    try out.print("Commit{{\ncommit {s}\ntree {s}\n", .{ cmt.sha.slice(10), cmt.tree.slice(10) });
    for (cmt.parent) |par| {
        if (par == null) break;
        try out.print("parent {s}\n", .{par.?.slice(10)});
    }
    try out.print("author {f}\ncommiter {f}\n\n{s}\n}}", .{ cmt.author, cmt.committer, cmt.message });
}

/// TODO this
fn gpgSig(r: *Reader) !void {
    while (r.takeSentinel('\n')) |line| {
        if (find(u8, line, "-----END PGP SIGNATURE-----") != null) return;
        if (find(u8, line, "-----END SSH SIGNATURE-----") != null) return;
    } else |e| return e;
    return error.InvalidGpgsig;
}

/// See also `Commiterator`. Provided for people who hate fun and whimsy.
pub const Iterator = Commiterator;

/// Calling more than a single version of the `next[Strategy]` implementations is undefined
pub const Commiterator = struct {
    repo: *const Repo,
    strat: Strategy,
    /// now according to commiterator state
    now: i64, // should be Io.Timestamp, but zig stdlib is the ugly step child
    head: Commit,
    branch: ?Commit = null,
    hold: ArrayList(Commit) = .empty,
    // expected/found common root commit
    root_sha: ?Sha = null,

    pub const Strategy = enum {
        /// returns commits exclusively from the "main" branch, ignoring any commit that are
        /// normally reachable via merge commits
        main_branch,
        /// Expects "fast-forward" only, and returns `error.Branching` on merge commits.
        branch_error,
        /// returns commits from any branch, ignoring order
        linear,
        /// returns commits ordered by committer.timestamp, (BUG: ignoring timezone)
        /// descending branches as required to list all commits in the order they were
        /// committed to the branch.
        interleave,
        /// returns commits ordered by author.timestamp, (BUG: ignoring timezone) descending
        /// branches as required to list all commits in the order each commit
        chronological,
    };

    pub fn init(c: Commit, s: Strategy, repo: *const Repo) Commiterator {
        return .{
            .head = c,
            .strat = s,
            .repo = repo,
            .now = c.committer.time() catch unreachable,
        };
    }

    pub fn holdBranches(itr: *Commiterator, c: Commit, a: Allocator, io: Io) !void {
        for (itr.hold.items) |held| if (c.sha.eql(held.sha)) return;

        for (c.parent, 0..) |p_sha, i| {
            if (p_sha == null) return;
            for (itr.hold.items) |held| if (p_sha.?.eql(held.sha)) return;

            const p_c = c.toParent(@intCast(i), itr.repo, a, io) catch |err| switch (err) {
                error.NoParent => unreachable,
                else => |e| return e,
            };
            try itr.hold.append(a, p_c);
        }
    }

    pub fn raze(itr: *Commiterator, a: Allocator) void {
        while (itr.hold.pop()) |c| c.raze(a);
        itr.hold.deinit(a);
    }

    pub fn next(itr: *Commiterator, a: Allocator, io: Io) !Commit {
        if (itr.head.parent[0] == null) return error.Root;

        const cmt = try switch (itr.strat) {
            .main_branch => itr.nextMainOnly(a, io),
            .linear => itr.nextLinear(a, io),
            .interleave => itr.nextInterleave(a, io),
            .chronological => itr.nextChronological(a, io),
            .branch_error => itr.nextBranchError(a, io),
        };

        switch (itr.strat) {
            .chronological => itr.now = itr.head.committer.time() catch unreachable,
            .main_branch,
            .linear,
            .interleave,
            .branch_error,
            => itr.now = itr.head.author.time() catch unreachable,
        }

        return cmt;
    }

    pub fn nextMainOnly(itr: *Commiterator, a: Allocator, io: Io) !Commit {
        return itr.head.toParent(0, itr.repo, a, io) catch |err| switch (err) {
            error.NoParent => unreachable,
            else => |e| return e,
        };
    }

    pub fn nextBranchError(itr: *Commiterator, a: Allocator, io: Io) !Commit {
        if (itr.head.parent[1] != null) return error.Branching;
        return itr.head.toParent(0, itr.repo, a, io) catch |err| switch (err) {
            error.NoParent => unreachable,
            else => |e| return e,
        };
    }

    pub fn nextLinear(itr: *Commiterator, a: Allocator, io: Io) !Commit {
        if (itr.root_sha == null and itr.head.parent[1] != null) {
            const left = try itr.head.toParent(0, itr.repo, a, io);
            defer left.raze(a);
            const right = try itr.head.toParent(1, itr.repo, a, io);
            itr.root_sha = try itr.findCommon(&left, &right, a, io);
            if (itr.root_sha != null) {
                itr.branch = right;
                return right;
            }
        }

        if (itr.branch) |branch| {
            if (branch.parent[1] != null) @panic("TODO");

            const branch_parent = try branch.toParent(0, itr.repo, a, io);
            if (!branch_parent.sha.eql(itr.root_sha.?)) {
                itr.branch = branch_parent;
                return branch_parent;
            }
            branch_parent.raze(a);
            itr.root_sha = null;
            itr.branch = null;
        }

        itr.head = itr.head.toParent(0, itr.repo, a, io) catch |err| switch (err) {
            error.NoParent => unreachable,
            else => |e| return e,
        };
        return itr.head;
    }

    pub fn nextInterleave(_: *Commiterator, _: Allocator, _: Io) !Commit {
        unreachable;
    }

    pub fn nextChronological(itr: *Commiterator, a: Allocator, io: Io) !Commit {
        try itr.holdBranches(itr.head, a, io);
        // I'm confident that there's a better implementation for this but I'm
        // not fighting my brain which refuses to play along today.
        if (itr.hold.items.len == 0) return error.EndOfBranch;

        var now: i64 = itr.hold.items[0].committer.time() catch unreachable;
        var idx: usize = 0;

        for (itr.hold.items, 0..) |item, i| {
            const a_time = item.committer.time() catch unreachable;
            if (a_time >= now) {
                idx = i;
                now = a_time;
            }
        }
        itr.head = itr.hold.swapRemove(idx);
        return itr.head;
    }

    fn findCommon(
        itr: *const Commiterator,
        left: *const Commit,
        right: *const Commit,
        a: Allocator,
        io: Io,
    ) !?Sha {
        if (left.parent[1] != null or right.parent[1] != null) {
            log.err("Committerator error! Branching repos not yet implemented", .{});
            return null;
        }
        var l_parent = try left.toParent(0, itr.repo, a, io);
        defer l_parent.raze(a);
        var r_parent = try right.toParent(0, itr.repo, a, io);
        defer r_parent.raze(a);
        while (true) {
            const l_time = l_parent.committer.time() catch 0;
            const r_time = r_parent.committer.time() catch 0;
            if (l_time == r_time) {
                if (l_parent.sha.eql(r_parent.sha)) {
                    log.debug("common for {f} and {f} is {f}", .{ left.sha.text(), right.sha.text(), l_parent.sha.text() });
                    return l_parent.sha;
                } else {
                    @panic("not implemented");
                }
            } else if (l_time > r_time) {
                const old = l_parent;
                defer old.raze(a);
                l_parent = try l_parent.toParent(0, itr.repo, a, io);
            } else if (l_time < r_time) {
                const old = r_parent;
                defer old.raze(a);
                r_parent = try r_parent.toParent(0, itr.repo, a, io);
            }
        }
        return null;
    }
};

test "parse commit" {
    const commit_data =
        \\tree 863dce25c7370ca052f0efddd1e3aa73569fb37b
        \\parent ac7bc0f8c6d88e2595d6147f79d88b91476acdde
        \\author Gregory Mullen <github@gr.ht> 1747760721 -0700
        \\committer Gregory Mullen <github@gr.ht> 1747760721 -0700
        \\
        \\clean up blame.zig
    ;

    const commit = try Commit.init(Sha.init("ac7bc0f8c6d88e2595d6147f79d88b91476acdde"), commit_data);
    const parents: [9]?Sha = .{ Sha.init("ac7bc0f8c6d88e2595d6147f79d88b91476acdde"), null, null, null, null, null, null, null, null };
    try std.testing.expectEqualSlices(?Sha, &parents, &commit.parent);
    try std.testing.expectEqual(Sha.init("863dce25c7370ca052f0efddd1e3aa73569fb37b"), commit.tree);
    try std.testing.expectEqualStrings("Gregory Mullen", commit.author.name());
    try std.testing.expectEqualStrings("github@gr.ht", commit.author.email());
    try std.testing.expectEqual(1747760721, commit.author.time() catch 0);
    try std.testing.expectEqual(-25200, commit.author.timeOffset() catch 0);
    try std.testing.expectEqualStrings("Gregory Mullen", commit.committer.name());
    try std.testing.expectEqualStrings("github@gr.ht", commit.committer.email());
    try std.testing.expectEqual(1747760721, commit.committer.time() catch 0);
    try std.testing.expectEqual(-25200, commit.committer.timeOffset() catch 0);
}

test "not gpg" {
    const null_sha = Sha.init("0000000000000000000000000000000000000000");
    const blob_invalid_0 =
        \\tree 0000bb21f5276fd4f3611a890d12312312415434
        \\parent ffffff8bd96b1abaceaa3298374ab082f4239948
        \\author Some Dude <some@email.com> 1687200000 -0700
        \\committer Some Dude <some@email.com> 1687200000 -0700
        \\gpgsig -----BEGIN SSH SIGNATURE-----
        \\ U1NIU0lHQNTHOUAAADMAAAALc3NoLWVkMjU1MTkAAAAgRa/hEgY+LtKXmU4UizGarF0jm9
        \\ 1DXrxXaR8FmaEJOEUNTHADZ2l0AAAA45839473AINGEUTIAAABTAAAAC3NzaC1lZETN&/3
        \\ BBEAQFzdXKXCV2F5ZXWUo46L5MENOTTEOU98367258dsteuhi876234OEU876+OEU876IO
        \\ 12238aaOEIUvwap+NcCEOEUu9vwQ=
        \\ -----END SSH SIGNATURE-----
        \\
        \\commit message
    ;
    const commit = try Commit.init(null_sha, blob_invalid_0);
    try std.testing.expect(eql(u8, commit.sha.hash.sha1[0..], null_sha.hash.sha1[0..]));
}

test "fuzz" {
    const Context = struct {
        fn testOne(context: @This(), smth: *std.testing.Smith) anyerror!void {
            _ = context;
            const input = smth.value([40]u8);
            if (input.len < 20) return;
            if (init(.init(input[0..20]), input[20..])) |_| {
                try std.testing.expect(false);
            } else |_| {
                return;
            }
        }
    };
    try std.testing.fuzz(Context{}, Context.testOne, .{});
}

test Commiterator {
    const a = std.testing.allocator;
    const io = std.testing.io;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init(cwd, io);
    try repo.loadData(a, io);
    defer repo.raze(a, io);

    const cmtt = try repo.HEAD(a, io);
    defer cmtt.raze(a);

    var itr = cmtt.iterate(&repo);

    var remain: usize = 50;
    while (itr.next(a, io)) |next| {
        defer next.raze(a);
        log.debug("found {f}", .{next.sha.text()});
        if (remain == 0) break;
        remain -= 1;
    } else |e| switch (e) {
        error.Root => {},
        else => return e,
    }

    itr = .init(cmtt, .chronological, &repo);
    defer itr.raze(a);

    remain = 100;
    while (itr.next(a, io)) |next| {
        defer next.raze(a);
        log.debug("found {f}", .{next.sha.text()});
        if (remain == 0) break;
        remain -= 1;
    } else |e| switch (e) {
        error.Root => {},
        else => return e,
    }
}

test Commit {
    _ = &std.testing.refAllDecls(@This());
}

const debug_mode: bool = @import("builtin").mode == .debug;

const Sha = @import("Sha.zig");
const Repo = @import("Repo.zig");
const Tree = @import("Tree.zig");
const Actor = @import("Actor.zig");
const Objects = @import("Objects.zig");

const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Reader = Io.Reader;
const log = std.log.scoped(.git_commit);
const eql = std.mem.eql;
const find = std.mem.find;
const findScalar = std.mem.findScalar;
const startsWith = std.mem.startsWith;
const cutPrefix = std.mem.cutPrefix;
const trim = std.mem.trim;
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;

// TODO not currently implemented
pub const GPGSig = struct {};
