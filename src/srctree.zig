const root = @This();

pub const verse_name = .root;
pub const verse_routes = [_]Match{
    robots_txt,
    GET("debug", debug),
    GET("4zz", debug4zz),
    ROUTE("user", commitFlex),
    STATIC("static"),
};
pub const verse_builder = &builder;
pub const index = commitFlex;

pub const endpoints = verse.Endpoints(.{
    root,
    verse.Stats.Endpoint,
    @import("endpoints/api.zig"),
    @import("endpoints/auth.zig"),
    @import("endpoints/admin.zig"),
    @import("endpoints/gist.zig"),
    @import("endpoints/network.zig"),
    @import("endpoints/repos.zig"),
    @import("endpoints/search.zig"),
    @import("endpoints/debugging.zig"),
});

const E404Page = template.Page("4XX.html");

fn notFound(f: *Frame) Router.Error!void {
    f.status = .not_found;
    var page = E404Page.init(true);
    f.sendPage(&page) catch unreachable;
}

var ip_addr: ?[]const u8 = null;

fn debug4zz(f: *Frame) Router.Error!void {
    if (ip_addr != null) {
        const html =
            \\<!DOCTYPE html>
            \\<html>
            \\  <head>
            \\    <title>Verse Bounce</title>
            \\    <meta http-equiv="Refresh" content="0;url=/" />
            \\    <link href="/static/main.css" rel="stylesheet">
            \\  </head>
            \\  <body>
            \\  </body>
            \\</html>
            \\
        ;
        return try f.sendHTML(.see_other, html);
    }
    ip_addr = &.{};

    const html =
        \\<!DOCTYPE html>
        \\<html>
        \\  <head>
        \\    <title>Verse Bounce</title>
        \\    <meta http-equiv="Refresh" content=0 />
        \\    <link href="/static/main.css" rel="stylesheet">
        \\  </head>
        \\  <body>
        \\  </body>
        \\</html>
        \\
    ;
    try f.sendHTML(.bad_request, html);
}

fn debug(_: *Frame) Router.Error!void {
    if (@import("builtin").is_test)
        return;

    return error.ServerFault;
}

fn dropRequest(f: *Frame, comptime reason: []const u8) BuildFn {
    log.err("Dropping traffic: " ++ reason, .{});
    if (global_config.server) |srv| {
        if (srv.debug_blocked_traffic) {
            f.dumpDebugData(.verbose);
            if (f.request.user_agent) |ua|
                ua.dumpValidation(f.request);
        }
    } else {
        f.dumpDebugData(.verbose);
        if (f.request.user_agent) |ua|
            ua.dumpValidation(f.request);
    }

    return notFound;
}

inline fn botRequest(f: *Frame, ua: *const verse.Request.UserAgent) ?BuildFn {
    const bot = ua.agent.bot;
    switch (f.downstream.gateway) {
        .zwsgi => |zw| if (zw.zwsgi.known.get(.SERVER_PORT)) |port|
            if (eql(u8, port, "444")) return dropRequest(f, "bad port"),
        else => {},
    }
    switch (bot.name) {
        .googlebot => return null,
        .bingbot => return null,

        inline .gptbot,
        .metaexternalagent,
        .scrybot,
        .youbot,
        .reflectionbot,
        => |t| return dropRequest(f, @tagName(t) ++ "ignores robots.txt"),
        .unknown => {
            if (find(u8, ua.string, "SearchBot/1.0")) |_| return dropRequest(f, "ignores robots.txt");
            if (find(u8, ua.string, "SleepBot/1.0")) |_| return dropRequest(f, "ignores robots.txt");
            return null;
        },

        else => {
            if (global_config.server) |srv| {
                if (srv.debug_blocked_traffic)
                    f.dumpDebugData(.verbose);
            }

            const ua_str = f.request.user_agent.?.string;
            const ia_ua = "Mozilla/5.0 (X11; Linux x86_64; rv:144.0) Gecko/20100101 Firefox/144.0";
            const ia_bot_ua = find(u8, ua_str, ia_ua) == null;
            if (bot.name.isMalicious() and !ia_bot_ua) {
                log.err("Dropping other malicious bot traffic", .{});
                return Router.defaultResponse(.forbidden);
            }
        },
    }
    return null;
}

inline fn langAge(f: *Frame, ua: *const verse.Request.UserAgent) ?BuildFn {
    const bwsr = ua.agent.browser;
    const age: std.Io.Duration = bwsr.age(f.request.now) catch .fromSeconds(0);
    const too_old = age.nanoseconds > std.Io.Duration.fromSeconds(86400 * 35).nanoseconds;
    if (!too_old) return null;

    // I'm ethically opposed to this too, but y'all need to stop!
    if (f.request.accept.lang) |lang| {
        if (find(u8, lang.bytes, "zh-CN")) |_| {
            return dropRequest(f, "too old zh-CN");
        } else return null;
    } else {
        return dropRequest(f, "too old !lang");
    }
}

inline fn browserRequest(f: *Frame, ua: *const verse.Request.UserAgent) ?BuildFn {
    const bwsr = ua.agent.browser;
    switch (f.downstream.gateway) {
        .zwsgi => |zw| if (zw.zwsgi.known.get(.SERVER_PORT)) |port|
            if (eql(u8, port, "444"))
                return dropRequest(f, "bad port"),
        else => {},
    }

    // hastur
    const botdetect: verse.Robots = .init(f.request);
    const real_ua = ua.validate(f.request);
    if ((botdetect.score >= 1 or (real_ua.agent == .bot and
        real_ua.agent.bot.name == .other_malicious)) and
        ua.agent.browser.version != 128 and
        !eql(u8, f.request.remote_addr, "127.0.0.1"))
    {
        return dropRequest(f, "Malicious score");
    }
    // super abusive bot
    if ((bwsr.name == .chrome or bwsr.name == .edge) and
        bwsr.version <= 137 and bwsr.version >= 130)
        return dropRequest(f, "manual bot detection");

    if (f.request.accept.encoding == null and bwsr.name == .firefox) {
        return dropRequest(f, "ff missing encoding");
    }

    if (f.request.accept.mime) |mime| {
        if (eql(u8, mime,
            \\text/html,application/xhtml+xml,application/xml;q=0.9,image/heif,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7
        )) return dropRequest(f, "that really annoying bot");
    }

    const age: std.Io.Duration = bwsr.age(f.request.now) catch .fromSeconds(0);
    const too_old = age.nanoseconds > std.Io.Duration.fromSeconds(86400 * 200).nanoseconds;
    if (too_old) return dropRequest(f, "too old");

    if (langAge(f, ua)) |la| return la;

    const bads = [_][]const u8{
        \\"Not;A=Brand";v="8"
        ,
        \\"Not_A Brand";v="8", "Chromium";v=
        ,
        \\"Not/A)Brand";v="99", "Chromium";v=
        ,
        \\"Google Chrome";v="149", "Chromium";v="149", "Not)A;Brand";v="24"
        ,
        \\"Chromium";v="143", "Google Chrome";v="143", "Not_A Brand";v="99"
        ,
        \\"Chromium";v="146", "Not-A.Brand";v="24", "Google Chrome";v="146"
        ,
        \\"Chromium";v="148", "Google Chrome";v="148", "Not/A)Brand";v="99"
        ,
        \\"Chromium";v="148", "Microsoft Edge";v="148", "Not/A)Brand";v="99"
        ,
        \\"Chromium";v="154", "Google Chrome";v="154", "Not A(Brand";v="99"
        ,
    };
    inline for (bads) |bad| {
        if (f.request.headers.getCustomValue("HTTP_SEC_CH_UA") catch null) |val| {
            if (startsWith(u8, val, bad))
                return dropRequest(f, "banned client hint");
        }
    }

    const bad_uas = [_][]const u8{
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:151.0) Gecko/20100101 Firefox/151.0",
    };
    inline for (bad_uas) |bad| {
        if (eql(u8, ua.string, bad))
            return dropRequest(f, "banned User agent");
    }

    f.dumpDebugData(.verbose);
    return null;
}

inline fn scriptRequest(f: *Frame, ua: *const verse.Request.UserAgent) ?BuildFn {
    f.dumpDebugData(.verbose);

    if (startsWith(u8, ua.string, "Opera/"))
        return dropRequest(f, "opera");

    if (startsWith(u8, ua.string, "\""))
        return dropRequest(f, "lol, you played yourself");

    return null;
}

fn trafficFilter(fr: *Frame) ?BuildFn {
    if (global_config.server) |srv|
        if (!srv.block_scripted_traffic)
            return null;

    if (fr.user != null) return null;

    if (eql(u8, fr.uri.path, "/robots.txt") or eql(u8, fr.uri.path, "robots.txt")) {
        fr.dumpDebugData(.verbose);
        return null;
    }

    if (fr.request.user_agent) |*ua| {
        if (find(u8, ua.string, "DXXSearch")) |_| return dropRequest(fr, "dxx crap");
        if (find(u8, ua.string, "Grammarly")) |_| return dropRequest(fr, "impersonation");
        return switch (ua.agent) {
            .bot => botRequest(fr, ua),
            .browser => browserRequest(fr, ua),
            .script, .unknown => scriptRequest(fr, ua),
        };
    }

    log.err("No User agent for request\n\n\n\n", .{});
    fr.dumpDebugData(.verbose);
    return null;
}

fn builder(fr: *Frame, call: BuildFn) void {
    fr.downstream.phase = .{ .responding = .new };

    if (trafficFilter(fr)) |resol| {
        return resol(fr) catch {};
    }

    var bh: S.BodyHeaderHtml = (fr.template_data.get(S.BodyHeaderHtml) orelse &S.BodyHeaderHtml{
        .nav_auth = .safe("Error"),
        .inbox_count = search.inboxCount(fr.user, fr.alloc, fr.io),
    }).*;

    if (fr.user) |usr| {
        bh.nav_auth = .abx(if (usr.username) |un| un else "Error No Username");
    } else {
        bh.nav_auth = .safe("Public");
    }

    fr.template_data.clone(S.BodyHeaderHtml, fr.alloc, bh) catch {};
    return call(fr) catch |err| switch (err) {
        error.NotFound => builder(fr, notFound), // TODO catch inline
        error.InvalidURI => builder(fr, notFound), // TODO catch inline
        error.WriteFailed => log.err("Unexpected WriteFailure", .{}),
        error.NotImplemented, error.Unknown => {
            log.err("Unexpected error '{}'", .{err});
            if (@import("builtin").mode == .debug) unreachable;
            return fr.sendDefaultErrorPage(.internal_server_error);
        },
        error.ServerFault => {
            log.err("Server Fault", .{});
            if (@import("builtin").mode == .debug) unreachable;
            return fr.sendDefaultErrorPage(.internal_server_error);
        },
        error.OutOfMemory, error.NoSpaceLeft => {
            log.err("Unexpected error '{}'", .{err});
            @panic("not implemented");
        },
        error.Unauthenticated => return fr.sendDefaultErrorPage(.unauthorized),
        error.Unauthorized => return fr.sendDefaultErrorPage(.forbidden),
        error.Abuse,
        error.DataInvalid,
        error.DataMissing,
        => {
            std.debug.print("Abuse {} because {}\n", .{ fr.request, err });
            fr.dumpDebugData(.verbose);
            if (fr.request.data.post) |post_data| {
                std.debug.print("post data => '''{s}'''\n", .{post_data.source});
            }
            return fr.sendDefaultErrorPage(.bad_request);
        },
    };
}

const robots_txt = verse.Robots.RobotsTxt.routerMatch(.{
    .allows = &.{"/"},
    .disallows = &.{
        "/*?*",
        "/repo/*/blame/*",
        "/repo/*/ref/*/tree/*",
        "/repo/*/ref/*/blob/*",
    },
}, &.{
    .name(.applebot, .deny), // bruh, chill
    .name(.googleother, .deny), // aggressive genai bot
    .name(.claudebot, .deny), // aggressive, selfish
    .name(.gptbot, .deny), // aggressive, selfish
    .name(.metaexternalagent, .deny), // too aggressive
    .name(.amzn_searchbot, .deny), //  malicious
    .name(.keenablebot, .deny), // Ignores robots.txt
    .name(.scrybot, .deny),
    .name(.reflectionbot, .deny),
    .name(.sogou_web_spider, .deny), // Ignores X-Robots-Tag

    .custom("AcademicBotRTU", .deny),
    .custom("AhrefsBot", .deny), // selfish seo trash
    .custom("Amazonbot", .deny), // aggressive, malicious
    .custom("Amzn-User", .deny), // malicious
    .custom("BacklinksExtendedBot", .deny), // selfish bot
    .custom("Bytespider", .deny), // aggressive, selfish
    .custom("CCBot", .deny), // One day I'll learn to not assume good faith
    .custom("DataForSeoBot", .deny), // selfish bot
    .custom("ExaSearchBot", .deny),
    .custom("Keenable-User", .deny), // Ignores robots.txt
    .custom("KeenableBot", .deny), // We can talk after you fix your site
    .custom("MJ12bot", .deny), // selfish seo trash
    .custom("OAI-SearchBot", .deny), // Plagiarism bot
    .custom("PerplexityBot", .deny),
    .custom("SiteAuditBot", .deny), // selfish bot
    .custom("SleepBot", .deny), // Non-responsive to emails
    .custom("Zoominfobot", .deny), // selfish bot
    .custom("barkrowler", .deny), // selfish bot
    .custom("dotbot", .deny), // selfish seo trash

    .custom("DXXSearch", .deny), // if you run a bot like this, eat a dick!
},
    // you can blame bingbot for ref/*/(tree|blob)
    .{ .default_answer = .allow });

test "smokeTest" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cache = @import("cache.zig");
    const ca = cache.init(a);
    defer ca.raze();

    const Types = @import("types.zig");

    var tempdir = std.testing.tmpDir(.{});
    defer tempdir.cleanup();
    try Types.init((try tempdir.dir.createDirPathOpen(io, "datadir", .{})), io);
    defer Types.raze(io);

    if (true) return error.SkipZigTest;
    try endpoints.smokeTest(a, io, .{
        .recurse = true,
        .soft_errors = &[_]Router.Error{ error.DataInvalid, error.DataMissing, error.NotFound },
        .retry_with_fake_user = true,
    });
}

test "fuzzing" {
    const a = std.testing.allocator;
    const cache = @import("cache.zig");
    const ca = cache.init(a);
    defer ca.raze();

    if (true) return error.SkipZigTest;
    try verse.testing.fuzzTest(.{ .build = commitFlex });
}

const std = @import("std");
const eql = std.mem.eql;
const find = std.mem.find;

const startsWith = std.mem.startsWith;
const log = std.log.scoped(.srctree);

const verse = @import("verse");
const Frame = verse.Frame;
const Router = verse.Router;
const template = verse.template;
const S = template.Structs;

const ROUTE = Router.ROUTE;
const GET = Router.GET;
const STATIC = Router.STATIC;
const Match = Router.Match;
const BuildFn = Router.BuildFn;

const Delta = @import("types.zig").Delta;
const genRules = @import("endpoints/search.zig").genRules;
const commitFlex = @import("endpoints/commit-flex.zig").commitFlex;

const global_config = &@import("Config.zig").global;
const search = @import("endpoints/search.zig");
