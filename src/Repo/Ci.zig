/// Aligned to Git.Repo for @fieldParentPtr
enabled: ?Steps = null,
working_dir: ?Io.Dir = null,
source: Source = undefined,
cache: Cache = .{},
artifacts: Artifacts = .{},

comptime {
    std.debug.assert(@alignOf(Ci) == 8);
}

const Ci = @This();

pub const Result = types.CI.Result;

pub const RunResults = union(enum) {
    saved: types.CI,
    active: struct {
        build: Source.Stdio,
        tests: Source.Stdio,
        docs: Source.Stdio,
    },

    pub fn save(rr: *const RunResults, ci: *types.CI, a: Allocator, io: Io) !void {
        try ci.addStep(try .new(ci, "build", rr.active.build.err.writer.buffered(), io), a);
        try ci.addStep(try .new(ci, "tests", rr.active.tests.err.writer.buffered(), io), a);
        try ci.addStep(try .new(ci, "docs", rr.active.docs.err.writer.buffered(), io), a);
    }

    pub fn raze(rr_: *RunResults) void {
        switch (rr_.*) {
            .saved => {},
            .active => |*rr| {
                rr.build.raze();
                rr.tests.raze();
                rr.docs.raze();
            },
        }
    }
};

pub const Builders = enum {
    zig,
    ffs,
};

pub const Steps = union(Builders) {
    zig: CiZon.SrctreeZon,
    ffs: FfsCi,

    pub const zig_empty: Steps = .{
        .zig = .empty,
    };
};

pub const FfsCi = struct {
    pub const empty: FfsCi = .{};
};

pub const CiZon = struct {
    srctree: ?SrctreeZon = null,

    pub const SrctreeZon = struct {
        artifacts: ?[]const u8 = null,
        tests: ?[]const u8 = null,
        docs: ?[]const u8 = null,

        pub const empty: SrctreeZon = .{
            .artifacts = null,
            .tests = null,
            .docs = null,
        };
    };

    pub const empty: CiZon = .{
        .srctree = .empty,
    };
};

pub fn status(ci: *Ci, a: Allocator, io: Io) !bool {
    const repo: *Repo = @fieldParentPtr("ci", ci);
    ci.enabled = null;
    const commit = try repo.git.HEAD(a, io); // empty or broken repo
    defer commit.raze(a);

    if (types.CI.open(repo.name.?, commit.sha, a, io)) |_| {
        return true;
    } else |_| {}

    const tree = try commit.loadTree(&repo.git, a, io);
    defer tree.raze(a);
    var itr = tree.iterate();

    while (itr.next()) |next| {
        if (eql(u8, next.name, "build.zig.zon")) {
            const blob = try repo.git.objects.load(git.Blob, next.sha, a, io);
            defer blob.raze(a);
            const zl: []const u8 = &.{};
            if (find(u8, blob.data.blob, ".srctree =")) |_| {
                var arena: std.heap.ArenaAllocator = .init(a);
                defer arena.deinit();
                const aa = arena.allocator();
                const bytes = try aa.dupeSentinel(u8, blob.data.blob, 0);
                var diag: std.zon.parse.Diagnostics = .{ .errors = &.{} };
                if (std.zon.parse.fromSlice(CiZon, .{
                    .gpa = a,
                    .arena = aa,
                    .source = bytes,
                    .diagnostics = &diag,
                    .ignore_unknown_fields = true,
                })) |zon| {
                    if (zon.srctree) |st| {
                        ci.enabled = .{
                            .zig = .{
                                .artifacts = if ((st.artifacts orelse zl).len > 0) &.{} else null,
                                .tests = if ((st.tests orelse zl).len > 0) &.{} else null,
                                .docs = if ((st.docs orelse zl).len > 0) &.{} else null,
                            },
                        };
                    }
                } else |err| {
                    log.err("unable to parse zon {}", .{err});
                    return false;
                }

                return ci.enabled != null;
            } else return false;
        }
    }
    return ci.enabled != null;
}

pub fn prepare(ci: *Ci, io: Io) !void {
    if (global_config.ci) |c| {
        if (c.working_path) |path| {
            ci.working_dir = try std.Io.Dir.cwd().createDirPathOpen(
                io,
                path,
                .{ .open_options = .{ .iterate = true } },
            );
            return;
        } else return error.ConfigMissingCi;
    } else return error.ConfigMissing;
}

pub fn run(ci: *Ci, commit: *const git.Commit, a: Allocator, io: Io) !RunResults {
    const repo: *Repo = @fieldParentPtr("ci", ci);

    if (types.CI.open(repo.name.?, commit.sha, a, io)) |saved| {
        return .{ .saved = saved };
    } else |_| if (ci.enabled == null) return error.Disabled;

    var start: Io.Timestamp = Io.Clock.awake.now(io);
    var lap: Io.Timestamp = Io.Clock.awake.now(io);
    var saved = try types.CI.new(repo.name.?, "undefined", commit.sha, io);
    defer saved.commit(io) catch {};

    try ci.source.init(repo.name.?, commit, a, io);
    defer ci.source.raze(a, io);
    try ci.source.checkout(a, io);
    log.info(
        "source ready {} ({})",
        .{ lap.untilNow(io, .awake).toMilliseconds(), start.untilNow(io, .awake).toMilliseconds() },
    );
    lap = Io.Clock.awake.now(io);

    try ci.cache.init(io);
    defer ci.cache.raze(a, io);
    try ci.cache.inject(ci.source.dir, a, io);
    defer ci.cache.backup(ci.source.dir, a, io);
    log.info(
        "cache ready {} ({})",
        .{ lap.untilNow(io, .awake).toMilliseconds(), start.untilNow(io, .awake).toMilliseconds() },
    );
    lap = Io.Clock.awake.now(io);

    try ci.source.setup(a, io);
    const rr = try ci.source.buildAll(&saved, a, io);
    log.info(
        "build done {} ({})",
        .{ lap.untilNow(io, .awake).toMilliseconds(), start.untilNow(io, .awake).toMilliseconds() },
    );
    lap = Io.Clock.awake.now(io);

    try ci.artifacts.init(ci.source.dir, commit.sha, a, io);
    _ = ci.artifacts.saveAll(a, io) catch |e| switch (e) {
        error.Disabled => log.warn("artifacts saveAll skipped {}", .{e}),
        else => log.err("artifacts saveAll failed {}", .{e}),
    };
    log.info(
        "artifacts saved {} ({})",
        .{ lap.untilNow(io, .awake).toMilliseconds(), start.untilNow(io, .awake).toMilliseconds() },
    );

    return rr;
}

pub fn raze(ci: *Ci, _: Allocator, io: Io) void {
    if (ci.working_dir) |*wd| wd.close(io);
}

pub const Artifacts = struct {
    src: Io.Dir = undefined,
    sha: git.Sha = undefined,

    pub const Output = struct {
        files: ArrayList([]u8) = .empty,
        prefix: []const u8 = &.{},

        pub fn append(out: *Output, a: Allocator, name: []const u8) !void {
            const pathname = try a.print("{s}{s}", .{ out.prefix, name });
            try out.files.append(a, pathname);
        }
    };

    pub fn init(art: *Artifacts, src_dir: Io.Dir, sha: git.Sha, _: Allocator, _: Io) !void {
        art.* = .{
            .src = src_dir,
            .sha = sha,
        };
    }

    pub const Error = error{
        Canceled,
        Disabled,
        OutOfMemory,
        ServerFault,
    };

    pub fn saveAll(art: *Artifacts, a: Allocator, io: Io) !Output {
        log.info("Artifacts saveAll", .{});
        const ci: *Ci = @alignCast(@fieldParentPtr("artifacts", art));
        const conf = ci.enabled orelse return error.Disabled;
        if (conf.zig.artifacts == null and conf.zig.docs == null) return error.Disabled;
        //const repo: *Repo = @fieldParentPtr("ci", ci);
        const output: Output = .{};

        if (art.src.openDir(io, "zig-out", .{ .iterate = true })) |zig_out| {
            defer zig_out.close(io);
            var size: usize = 0;
            var walker = try zig_out.walk(a);
            defer walker.deinit();
            while (walker.next(io)) |next| {
                const dir = next orelse break;
                log.warn("walker '{s}' '{s}'", .{ dir.basename, dir.path });
                const stat = dir.dir.statFile(io, dir.basename, .{}) catch continue;
                size += stat.size;
                log.warn(
                    "walker '{s}' {Bi: >1.0} ({Bi: >1.0})",
                    .{ dir.path, stat.size, size },
                );
                //output.append(a,);

            } else |_| {}

            if (zig_out.openDir(io, "bin", .{ .iterate = true })) |bin_dir| {
                art.saveBin(bin_dir, a, io) catch |e| switch (e) {
                    error.Disabled => log.warn("artifacts saveBin skipped {}", .{e}),
                    else => log.err("artifacts saveBin failed {}", .{e}),
                };
            } else |e| {
                log.warn("unable to open zig-out/bin' {}", .{e});
            }
            art.saveDocs(zig_out, a, io) catch |e| switch (e) {
                error.Disabled => log.warn("artifacts saveDocs skipped {}", .{e}),
                else => log.err("artifacts saveDocs failed {}", .{e}),
            };
            art.saveLib(a, io) catch |e| switch (e) {
                error.Disabled => log.warn("artifacts saveLib skipped {}", .{e}),
                else => log.err("artifacts saveLib failed {}", .{e}),
            };
        } else |err| switch (err) {
            error.FileNotFound, error.NotDir => log.err("unable to open `zig-out' {}", .{err}),
            error.Canceled => return error.Canceled,
            error.SystemResources => return error.SystemResources,
            error.AccessDenied => return error.AccessDenied,
            error.Unexpected => return error.Unexpected,
            error.PermissionDenied => return error.PermissionDenied,
            error.NoDevice => return error.NoDevice,
            error.ProcessFdQuotaExceeded => return error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded => return error.SystemFdQuotaExceeded,
            error.SymLinkLoop => return error.SymLinkLoop,
            error.NetworkNotFound => return error.NetworkNotFound,
            error.NameTooLong => return error.NameTooLong,
            error.BadPathName => return error.BadPathName,
        }

        return output;
    }

    fn saveDocs(art: *Artifacts, zig_out: Io.Dir, _: Allocator, io: Io) Error!void {
        const ci: *Ci = @alignCast(@fieldParentPtr("artifacts", art));
        const conf = ci.enabled orelse return error.Disabled;
        log.info("Artifacts saveDocs", .{});

        if (conf.zig.docs == null) return error.Disabled;
        //const repo: *Repo = @fieldParentPtr("ci", ci);
        const stat = zig_out.statFile(io, "docs", .{}) catch |err| {
            log.err("Unable to stat docs {}", .{err});
            return;
        };
        log.err("stat {any}", .{stat});
    }

    fn saveBin(art: *Artifacts, bin_dir: Io.Dir, a: Allocator, io: Io) Error!void {
        const ci: *Ci = @alignCast(@fieldParentPtr("artifacts", art));
        const repo: *Repo = @fieldParentPtr("ci", ci);
        const conf = ci.enabled orelse return error.Disabled;
        if (conf.zig.artifacts == null) return error.Disabled;
        log.info("Artifacts saveBin", .{});

        var size: usize = 0;
        var walker = try bin_dir.walk(a);
        defer walker.deinit();
        while (walker.next(io)) |next| {
            const dir = next orelse break;
            log.warn("walker '{s}' '{s}'", .{ dir.basename, dir.path });
            const stat = dir.dir.statFile(io, dir.basename, .{}) catch continue;
            size += stat.size;
            log.warn(
                " bin walker '{s}' {Bi: >1.0} ({Bi: >1.0})",
                .{ dir.path, stat.size, size },
            );
            if (eql(u8, dir.path, "srctree")) {
                if (dir.dir.openFile(io, dir.basename, .{})) |file| {
                    defer file.close(io);
                    var r_b: [4096]u8 = undefined;
                    var reader = file.reader(io, &r_b);

                    var artifact = types.Artifact.new(repo.name.?, art.sha, io) catch
                        return error.ServerFault;
                    artifact.commit(&reader.interface, io) catch return error.ServerFault;
                } else |e| {
                    log.err("Unable to save artifact {}", .{e});
                }
            }
        } else |_| {}
    }

    fn saveLib(art: *Artifacts, _: Allocator, _: Io) Error!void {
        log.info("Artifacts saveLib", .{});
        _ = art;
    }

    fn saveOther(art: *Artifacts, other: []const u8, _: Allocator, _: Io) Error!void {
        log.info("Artifacts saveOther '{s}'", .{other});
        _ = art;
    }
};

pub const Source = struct {
    dir: Io.Dir,
    commit: *const git.Commit,
    tree: git.Tree,

    pub const Stdio = struct {
        success: bool = false,
        out: Io.Writer.Allocating,
        err: Io.Writer.Allocating,

        pub const typed: Stdio = .{
            .out = undefined,
            .err = undefined,
        };

        pub fn init(a: Allocator) Stdio {
            return .{
                .out = .init(a),
                .err = .init(a),
            };
        }

        pub fn raze(sio: *Stdio) void {
            sio.out.deinit();
            sio.err.deinit();
        }

        pub fn term(sio: Stdio, t: bool) Stdio {
            return .{
                .success = t,
                .out = sio.out,
                .err = sio.err,
            };
        }
    };

    pub fn init(src: *Source, name: []const u8, commit: *const git.Commit, a: Allocator, io: Io) !void {
        const ci: *Ci = @fieldParentPtr("source", src);
        const repo: *Repo = @fieldParentPtr("ci", ci);
        if (ci.working_dir) |wdir| {
            const dir = try wdir.createDirPathOpen(io, name, .{
                .open_options = .{ .iterate = true },
            });

            const tree = try commit.loadTree(&repo.git, a, io);
            src.* = .{
                .dir = dir,
                .tree = tree,
                .commit = commit,
            };
            return;
        }
        return error.Unreachable;
    }

    pub fn checkout(src: *Source, a: Allocator, io: Io) !void {
        const ci: *Ci = @fieldParentPtr("source", src);
        const r: *Repo = @fieldParentPtr("ci", ci);
        log.info("Source Checkout", .{});
        try src.tree.checkout(src.dir, &r.git, a, io);
    }

    pub fn setup(src: *Source, a: Allocator, io: Io) !void {
        _ = src;
        _ = a;
        _ = io;
    }

    pub fn buildAll(src: *Source, ci: *types.CI, a: Allocator, io: Io) !RunResults {
        var rr: RunResults = .{ .active = .{
            .build = undefined,
            .tests = undefined,
            .docs = undefined,
        } };

        const mbuild = try src.buildMain(ci, a, io);
        rr.active.build = mbuild;
        const tests = try src.buildTests(ci, a, io);
        rr.active.tests = tests;
        const docs = try src.buildDocs(ci, a, io);
        rr.active.docs = docs;
        return rr;
    }

    pub fn buildMain(src: *Source, ci: *types.CI, a: Allocator, io: Io) !Stdio {
        var start: Io.Timestamp = Io.Clock.awake.now(io);
        log.info("CI.Source buildMain", .{});
        var stdio: Stdio = .init(a);
        const term = try src.exec(&.{
            "zig",       "build",
            "--summary", "all",
            "install",
        }, &stdio.out.writer, &stdio.err.writer, null, a, io);

        const lap = start.untilNow(io, .awake).toMilliseconds();
        log.info("build {s} (took {}ms)", .{ if (term) "successful" else "failed", lap });
        log.debug("stdout: '{s}'", .{stdio.out.written()});
        log.debug("stderr: '{s}'", .{stdio.err.written()});
        if (types.CI.Step.new(ci, "build", stdio.err.writer.buffered(), io)) |step| {
            ci.steps.append(step, a) catch |e| log.err("save build data failed {}", .{e});
        } else |e| log.err("save build data failed {}", .{e});
        return stdio.term(term);
    }

    pub fn buildTests(src: *Source, ci: *types.CI, a: Allocator, io: Io) !Stdio {
        const start: Io.Timestamp = Io.Clock.awake.now(io);
        log.info("CI.Source buildTests", .{});
        var stdio: Stdio = .init(a);
        const term = try src.exec(&.{
            "zig",       "build",
            "--summary", "all",
            "test",
        }, &stdio.out.writer, &stdio.err.writer, null, a, io);
        const lap = start.untilNow(io, .awake).toMilliseconds();
        log.info("tests {s} (took {}ms)", .{ if (term) "successful" else "failed", lap });
        log.debug("stdout: '{s}'", .{stdio.out.written()});
        log.debug("stderr: '{s}'", .{stdio.err.written()});

        if (types.CI.Step.new(ci, "tests", stdio.err.writer.buffered(), io)) |step| {
            ci.steps.append(step, a) catch |e| log.err("save tests data failed {}", .{e});
        } else |e| log.err("save tests data failed {}", .{e});

        return stdio.term(term);
    }

    pub fn buildDocs(src: *Source, ci: *types.CI, a: Allocator, io: Io) !Stdio {
        var start: Io.Timestamp = Io.Clock.awake.now(io);
        log.info("CI.Source buildDocs", .{});
        var stdio: Stdio = .init(a);
        const term = try src.exec(&.{
            "zig",       "build",
            "--summary", "all",
            "docs",
        }, &stdio.out.writer, &stdio.err.writer, null, a, io);
        const lap = start.untilNow(io, .awake).toMilliseconds();
        log.info("docs {s} (took {}ms)", .{ if (term) "successful" else "failed", lap });
        log.debug("stdout: '{s}'", .{stdio.out.written()});
        log.debug("stderr: '{s}'", .{stdio.err.written()});
        if (types.CI.Step.new(ci, "docs", stdio.err.writer.buffered(), io)) |step| {
            ci.steps.append(step, a) catch |e| log.err("save docs data failed {}", .{e});
        } else |e| log.err("save docs data failed {}", .{e});
        return stdio.term(term);
    }

    pub fn raze(src: *Source, a: Allocator, io: Io) void {
        src.dir.close(io);
        src.tree.raze(a);
    }

    fn exec(
        src: *Source,
        argv: []const []const u8,
        stdout: *Io.Writer,
        stderr: *Io.Writer,
        stdin: ?[]const u8,
        a: Allocator,
        io: Io,
    ) !bool {
        const map: std.process.Environ.Map = .{
            .array_hash_map = try .init(
                a,
                &.{"ZIG_GLOBAL_CACHE_DIR"},
                &.{"working/"},
            ),
            .allocator = undefined,
        };

        var child = try std.process.spawn(io, .{
            .argv = argv,
            .expand_arg0 = .no_expand,
            .cwd = .{ .dir = src.dir },
            .stdin = if (stdin != null) .pipe else .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .environ_map = &map,
        });

        if (child.stdin) |cstdin| {
            var writer = cstdin.writer(io, &.{});
            try writer.interface.writeAll(stdin.?);
            cstdin.close(io);
            child.stdin = null;
        }
        defer if (child.stdout) |out| out.close(io);
        defer if (child.stderr) |err| err.close(io);

        var outr = child.stdout.?.reader(io, &.{});
        _ = try outr.interface.streamRemaining(stdout);

        var errr = child.stderr.?.reader(io, &.{});
        _ = try errr.interface.streamRemaining(stderr);

        const term = child.wait(io) catch |err| {
            log.warn("{any}: {}", .{ argv, err });
            return err;
        };

        return switch (term) {
            .exited => |t| t == 0,
            else => false,
        };
    }
};

pub const Cache = struct {
    dir: Io.Dir = undefined,

    pub fn init(c: *Cache, io: Io) !void {
        if (!Cache.enabled()) return;
        const ci: *Ci = @alignCast(@fieldParentPtr("cache", c));
        const r: *Repo = @fieldParentPtr("ci", ci);
        if (ci.working_dir) |wdir| {
            if (cfgPath()) |path| {
                const path_dir = try wdir.createDirPathOpen(io, path, .{});
                defer path_dir.close(io);
                c.dir = try path_dir.createDirPathOpen(io, r.name.?, .{
                    .open_options = .{ .iterate = true },
                });
            } else return error.BadConfig;
        } else return error.BadConfig;
    }

    pub fn raze(c: *Cache, _: Allocator, io: Io) void {
        if (!Cache.enabled()) return;
        c.dir.close(io);
    }

    pub fn inject(c: *Cache, dest_dir: Io.Dir, _: Allocator, io: Io) !void {
        if (!Cache.enabled()) {
            log.info("CI.Cache disabled by config", .{});
            return;
        }
        log.info("CI.Cache inject", .{});
        c.dir.renamePreserve("zig-cache", dest_dir, ".zig-cache", io) catch |err| {
            if (err == error.NotDir) return; // expected
            log.err("unable to inject cache {}", .{err});
        };
    }

    pub fn backup(c: *Cache, src_dir: Io.Dir, _: Allocator, io: Io) void {
        log.info("CI.Cache backup", .{});
        if (!Cache.enabled()) return;
        _ = src_dir.statFile(io, ".zig-cache", .{}) catch |err| {
            log.err("Unable to stat cache dir {}", .{err});
        };
        src_dir.renamePreserve(".zig-cache", c.dir, "zig-cache", io) catch |err| {
            log.err("Unable to backup cache dir {}", .{err});
        };
    }

    fn cfgPath() ?[]const u8 {
        if (global_config.ci) |ci| {
            if (ci.cache_path) |path| {
                return path;
            }
        }
        return null;
    }

    fn enabled() bool {
        if (global_config.ci) |ci| {
            if (ci.cache_enabled) |en| {
                if (!en) return false;
                return ci.cache_path != null;
            } else return false;
        } else return false;
    }
};

test Ci {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tdir = std.testing.tmpDir(.{ .iterate = true });
    defer tdir.cleanup();

    if (!config.full_ci) return error.SkipZigTest;

    global_config.ci = .default;
    global_config.ci.?.cache_path = "local_cache";
    global_config.ci.?.cache_enabled = true;

    const cwd = try Io.Dir.cwd().openDir(io, ".", .{});
    var repo = try Repo.init("srctree", cwd, io);
    defer repo.raze(a, io);
    try repo.git.loadData(a, io);
    var commit = try repo.git.HEAD(a, io);
    defer commit.raze(a);

    const stats = try repo.ci.status(a, io);
    if (false) std.debug.print("repo.ci = {any} {any}\n", .{ repo.ci.conf_zon, stats });

    try std.testing.expectEqual(true, repo.ci.enabled);
    try repo.ci.prepare(io);

    const old_dir = repo.ci.working_dir;
    repo.ci.working_dir = tdir.dir;
    defer repo.ci.working_dir = old_dir;

    try repo.ci.run(&commit, a, io);

    var w = try tdir.dir.walk(a);
    defer w.deinit();
    var c: usize = 0;
    var b: [0x8000]u8 = undefined;
    while (try w.next(io)) |file| {
        c += 1;
        if (eql(u8, file.path, "srctree/build.zig.zon")) {
            const file_data = try tdir.dir.readFile(io, file.path, &b);

            if (find(u8, file_data, ".fingerprint = 0x4eee355ffa6e50b7,") == null) {
                return error.FingerprintMissing;
            }
        }
        log.debug("walk {s}", .{file.path});
    }
    try std.testing.expect(c > 20); // Assume we have at least 20 files in this repo
}

const Repo = @import("../Repo.zig");
const std = @import("std");
const log = std.log.scoped(.ci);
const Allocator = std.mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const eql = std.mem.eql;
const find = std.mem.find;
const parseInt = std.fmt.parseInt;
const git = @import("../git.zig");
const global_config = &@import("../Config.zig").global;
const config = @import("config");
const types = @import("../types.zig");
