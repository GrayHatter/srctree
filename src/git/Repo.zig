bare: bool,
dir: Dir,
objects: Objects,
refs: Refs = .empty,
current: ?[]u8 = null,
config: ?Ini.Config(Config).Base = null,
config_ini: ?Ini.Config(Config) = null,

const Repo = @This();

pub const default: Repo = .{
    .bare = false,
    .dir = undefined,
    .objects = undefined,
};

pub const Error = error{
    ReadError,
    NotAGitRepo,
    RefMissing,
    CommitMissing,
    InvalidCommit,
    InvalidTree,
    ObjectMissing,
    IncompleteObject,
    OutOfMemory,
    NoSpaceLeft,
    NotImplemented,
    EndOfStream,
};

pub const Config = struct {
    core: ?Core,
    extensions: ?Extensions,
    srctree: ?SrcTree,

    pub const Core = struct {
        repositoryformatversion: ?isize,
        filemode: ?bool,
        bare: ?bool,
        logallrefupdates: ?bool,
    };

    pub const Extensions = struct {
        objectformat: ?[]const u8,
    };

    pub const SrcTree = struct {
        pinned: ?bool,
        visibility: ?[]const u8,
        heatmapexcluded: ?bool,
        anonpushenabled: ?bool,
    };
};

/// on success d becomes owned by the returned Repo and will be closed on
/// a call to raze
pub fn init(d: Dir, io: Io) Error!Repo {
    var repo: Repo = .default;
    repo.dir = d;
    if (d.openFile(io, "./HEAD", .{})) |file| {
        file.close(io);
        repo.bare = true;
    } else |_| {
        if (d.openDir(io, "./.git", .{})) |full| {
            if (full.openFile(io, "./HEAD", .{})) |file| {
                file.close(io);
                repo.dir.close(io);
                repo.dir = full;
            } else |_| return error.NotAGitRepo;
        } else |_| return error.NotAGitRepo;
    }
    repo.objects = Objects.init(repo.dir, io) catch return error.NotAGitRepo;

    return repo;
}

/// Dir name must be relative (probably)
pub fn createNew(chdir: Io.Dir, dir_name: []const u8, a: Allocator, io: Io) !Repo {
    var git_agent: Agent = .{ .alloc = a, .cwd = chdir };
    a.free(try git_agent.initEmpty(dir_name, .{}, io));
    var dir = try chdir.openDir(io, dir_name, .{});
    errdefer dir.close(io);
    return init(dir, io);
}

pub fn loadData(repo: *Repo, a: Allocator, io: Io) !void {
    try repo.loadConfig(a, io);
    try repo.loadRemotes(a);
    try repo.objects.initPacks(a, io);

    const packed_time = try repo.loadRefsPacked(a, io);
    try repo.refs.load(repo, packed_time, a, io);
}

pub fn loadConfig(self: *Repo, a: Allocator, io: Io) !void {
    const file = try self.dir.openFile(io, "config", .{});
    defer file.close(io);
    const len = try file.length(io);
    const buffer = try a.alloc(u8, len);
    var reader = file.reader(io, buffer);
    self.config_ini = try .init(&reader.interface, a);
    self.config_ini.?.ptr = buffer;
    self.config = try self.config_ini.?.resolve();
}

fn loadRemotes(repo: *Repo, a: Allocator) !void {
    const cfg = repo.config_ini orelse unreachable;
    for (0..cfg.ini.ns.len) |i| {
        const ns = cfg.ini.filter("remote", i) orelse break;
        const cut_remote = cutPrefix(u8, ns.name, "remote") orelse break;
        const name = std.mem.trim(u8, cut_remote, "\"\t ");
        const gop = try repo.refs.remotes.getOrPut(a, name);
        if (!gop.found_existing) {
            gop.key_ptr.* = try a.dupe(u8, name);
            gop.value_ptr.* = .{
                .name = gop.key_ptr.*,
                .url = if (ns.get("url")) |url| try a.dupe(u8, url) else null,
                .fetch = if (ns.get("fetch")) |fetch| try a.dupe(u8, fetch) else null,
                .refs = .empty,
            };
        } else {
            if (gop.value_ptr.url == null)
                gop.value_ptr.url = if (ns.get("url")) |url| try a.dupe(u8, url) else null;
            if (gop.value_ptr.fetch == null)
                gop.value_ptr.fetch = if (ns.get("fetch")) |fetch| try a.dupe(u8, fetch) else null;
        }
    }
}

pub fn findRemote(repo: *const Repo, name: []const u8) ?Remote {
    return repo.refs.remotes.get(name);
}

pub const LoadError = error{
    ShaNotFound,
    TooShort,
} || Objects.LoadError;

fn loadPartial(repo: *const Repo, T: type, sha: Sha, a: Allocator, io: Io) LoadError!T {
    const real = repo.objects.resolveSha(sha, io) catch return error.ShaNotFound;
    std.debug.assert(real.hash != .partial);
    return try repo.load(T, real, a, io);
}

pub fn load(repo: *const Repo, T: type, sha: Sha, a: Allocator, io: Io) LoadError!T {
    if (sha.hash == .partial)
        return repo.loadPartial(T, sha, a, io);

    return try repo.objects.load(T, sha, a, io);
}

fn loadRefsPacked(r: *Repo, a: Allocator, io: Io) !Io.Timestamp {
    if (r.dir.openFile(io, "packed-refs", .{})) |*fd| {
        defer fd.close(io);
        const stat = try fd.stat(io);
        var buf: [2048]u8 = undefined;
        var read = fd.reader(io, &buf);
        while (read.interface.takeSentinel('\n')) |line| {
            if (std.mem.cut(u8, line, " refs/")) |pair| {
                const sha: Sha = .init(pair[0]);
                if (cutPrefix(u8, pair[1], "heads/")) |name| {
                    try r.refs.addBranch(name, sha, false, a);
                } else if (cutPrefix(u8, pair[1], "remotes/")) |name| {
                    try r.refs.addRemote(name, sha, a);
                } else if (cutPrefix(u8, pair[1], "tags/")) |name| {
                    try r.refs.addTag(name, sha, a);
                }
            }
        } else |e| switch (e) {
            error.EndOfStream => {},
            else => return e,
        }
        return stat.mtime;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => std.debug.print("unable to read packed ref {}\n", .{err}),
    }
    return .zero;
}

/// TODO fix pathological recursion
pub fn ref(repo: Repo, str: []const u8) !Sha {
    if (cutPrefix(u8, str, "refs/")) |target| return repo.ref(target);
    if (cutPrefix(u8, str, "heads/")) |postfix| return repo.ref(postfix);

    if (repo.refs.map.get(str)) |refr| switch (refr) {
        .sha => |s| return s,
        .heads, .ref => |r| {
            std.debug.assert(!eql(u8, str, r));
            return repo.ref(r);
        },
        .tag => |t| return .init(t),
        .diff => @panic("not implemented"),
        .remote => unreachable,
    };
    return Sha.initCheck(str) catch {
        log.debug("ref not found '{s}'", .{str});
        return error.RefMissing;
    };
}

pub fn HEAD(repo: *const Repo, a: Allocator, io: Io) !Commit {
    const refname = repo.refs.map.get("HEAD") orelse return error.CommitInvalid;
    switch (refname) {
        .sha => |s| return repo.load(Commit, s, a, io),
        .ref => |r| {
            const head_ref = try repo.ref(r);
            return try repo.objects.load(Commit, head_ref, a, io);
        },
        else => unreachable,
    }
}

pub const CheckoutError = error{
    Ambigious,
    Canceled,
    CorruptObject,
    Io,
    OutOfMemory,
    StreamTooLong,
    UnableToLoadSha,
    UnableToLoadTree,
    ObjectNotFound,
    ShaNotFound,
    TreeNotFound,
};

fn checkoutTree(repo: *const Repo, tree: Tree, dest: Io.Dir, a: Allocator, io: Io) CheckoutError!void {
    return try tree.checkout(dest, repo, a, io);
}

pub fn checkout(repo: *const Repo, src: Sha, dest: Io.Dir, a: Allocator, io: Io) CheckoutError!void {
    const commit = repo.load(Commit, src, a, io) catch |e| switch (e) {
        error.WrongType => {
            const tree = repo.load(Tree, src, a, io) catch return error.UnableToLoadSha;
            return try repo.checkoutTree(tree, dest, a, io);
        },
        error.Canceled => return error.Canceled,
        error.CorruptObject => return error.CorruptObject,
        error.Io => return error.Io,
        error.ObjectNotFound => return error.ObjectNotFound,
        error.OutOfMemory => return error.OutOfMemory,
        error.ShaNotFound => return error.ShaNotFound,
        error.StreamTooLong => return error.StreamTooLong,
        error.Ambiguous, error.TooShort => return error.Ambigious,
    };
    const tree = commit.loadTree(repo, a, io) catch return error.UnableToLoadTree;
    return try repo.checkoutTree(tree, dest, a, io);
}

pub fn description(self: Repo, a: Allocator, io: Io) ![]u8 {
    if (self.dir.openFile(io, "description", .{})) |*file| {
        defer file.close(io);
        var buf: [0x400]u8 = undefined;
        var reader = file.reader(io, &buf);
        try reader.interface.fillMore();
        const desc = trim(try reader.interface.takeDelimiter('\n') orelse &.{});

        if (find(u8, desc, "Unnamed repository; edit this file") != null)
            return error.DefaultDescription;
        return try a.dupe(u8, desc);
    } else |_| return error.NoDescription;
}

pub fn raze(self: *Repo, a: Allocator, io: Io) void {
    self.dir.close(io);
    if (self.config_ini) |cfg| {
        a.free(cfg.ptr);
        cfg.raze(a);
    }
    self.objects.raze(a, io);

    if (self.current) |c| a.free(c);
    self.refs.raze(a);
}

pub fn agent(self: *const Repo, a: Allocator) Agent {
    // FIXME if (!self.bare) provide_working_dir_to_git
    return .{
        .alloc = a,
        .repo = self,
        .cwd = self.dir,
    };
}

fn trim(str: []const u8) []const u8 {
    return std.mem.trim(u8, str, &std.ascii.whitespace);
}

test Repo {
    _ = &std.testing.refAllDecls(Repo);
    _ = &Objects;
}

const Agent = @import("agent.zig");
const Blob = @import("blob.zig");
const Branch = @import("Branch.zig");
const Commit = @import("Commit.zig");
const Objects = @import("Objects.zig");
const Ref = @import("../git.zig").Ref;
const Refs = @import("../git.zig").Refs;
const Remote = @import("Remote.zig");
const Sha = @import("Sha.zig");
const Tag = @import("Tag.zig");
const Tree = @import("Tree.zig");

const Ini = @import("../ini.zig");
const system = @import("../system.zig");

const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const Reader = Io.Reader;
const Dir = Io.Dir;
const log = std.log.scoped(.git_repo);
const startsWith = std.mem.startsWith;
const splitScalar = std.mem.splitScalar;
const eql = std.mem.eql;
const endsWith = std.mem.endsWith;
const find = std.mem.find;
const findScalar = std.mem.findScalar;
const zlib = std.compress.flate;
const bufPrint = std.fmt.bufPrint;
const cut = std.mem.cut;
const cutPrefix = std.mem.cutPrefix;
const StringArrayHashMap = std.StringArrayHashMapUnmanaged;
