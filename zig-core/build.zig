const std = @import("std");

const Deps = struct { curl: bool = false, lexbor: bool = false, sqlite: bool = false, quickjs: bool = false };

const TestStep = struct { name: []const u8, roots: []const []const u8, deps: Deps = .{} };

const test_steps = [_]TestStep{
    .{ .name = "test-core", .roots = &.{ "src/types.zig", "src/router.zig", "src/rank.zig", "src/cli.zig", "src/output.zig" } },
    .{ .name = "test-guard", .roots = &.{"src/guard.zig"}, .deps = .{ .sqlite = true } },
    .{ .name = "test-engines", .roots = &.{"src/main.zig"}, .deps = all_deps },
};

const static_curl = "libcurl-impersonate/libcurl-impersonate.a";
const all_deps: Deps = .{ .curl = true, .lexbor = true, .sqlite = true, .quickjs = true };

const sqlite_flags = [_][]const u8{
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_OMIT_DEPRECATED",
    "-DSQLITE_DEFAULT_MEMSTATUS=0",
    "-DSQLITE_DQS=0",
};

const quickjs_sources = [_][]const u8{ "quickjs.c", "dtoa.c", "libregexp.c", "libunicode.c" };
const quickjs_flags = [_][]const u8{ "-Os", "-D_GNU_SOURCE", "-funsigned-char" };

const portable_target: std.Target.Query = .{
    .cpu_arch = .x86_64,
    .os_tag = .linux,
    .abi = .gnu,
    .glibc_version = .{ .major = 2, .minor = 17, .patch = 0 },
};

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const ctx: Context = .{
        .b = b,
        .target = b.standardTargetOptions(.{ .default_target = if (optimize == .debug) .{} else portable_target }),
        .optimize = optimize,
        .strip = b.option(bool, "strip", "Drop symbols (default: all but Debug)") orelse (optimize != .debug),
        .deps_dir = b.option([]const u8, "deps-dir", "Prebuilt C libraries (default: ~/.cache/zrawl-zig-deps)") orelse
            b.pathJoin(&.{ b.graph.environ_map.get("HOME") orelse ".", ".cache/zrawl-zig-deps" }),
    };

    const static = ctx.optimize != .debug;
    const exe = b.addExecutable(.{
        .name = "zigxng",
        .root_module = ctx.module("src/main.zig", all_deps),
        .use_llvm = if (static) true else null,
        .use_lld = if (static) true else null,
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run zigxng").dependOn(&run.step);

    const test_all = b.step("test", "Run every test step");
    for (test_steps) |spec| {
        const step = b.step(spec.name, b.fmt("Test {s}", .{spec.name["test-".len..]}));
        for (spec.roots) |root| {
            const tests = b.addTest(.{ .name = std.fs.path.stem(root), .root_module = ctx.module(root, spec.deps) });
            step.dependOn(&b.addRunArtifact(tests).step);
        }
        test_all.dependOn(step);
    }
}

const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    strip: bool,
    deps_dir: []const u8,

    fn module(ctx: Context, root: []const u8, deps: Deps) *std.Build.Module {
        const m = ctx.b.createModule(.{
            .root_source_file = ctx.b.path(root),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .strip = ctx.strip,
        });
        if (deps.curl) {
            if (ctx.optimize == .debug) {
                const dir = ctx.dep("libcurl-impersonate");
                m.addLibraryPath(dir);
                m.addRPath(dir);
                m.linkSystemLibrary("curl-impersonate", .{ .use_pkg_config = .no });
            } else m.addObjectFile(ctx.dep(static_curl));
        }
        if (deps.lexbor) m.addObjectFile(ctx.dep("lexbor/build/liblexbor_static.a"));
        if (deps.sqlite) m.addCSourceFile(.{ .file = ctx.dep("sqlite3/sqlite3.c"), .flags = &sqlite_flags });
        if (deps.quickjs) m.addCSourceFiles(.{
            .root = ctx.dep("quickjs-ng"),
            .files = &quickjs_sources,
            .flags = &quickjs_flags,
        });
        return m;
    }

    fn dep(ctx: Context, sub_path: []const u8) std.Build.LazyPath {
        return .{ .cwd_relative = ctx.b.pathJoin(&.{ ctx.deps_dir, sub_path }) };
    }
};
