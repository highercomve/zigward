const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const module = b.addModule("zigward", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Every mode and both thread modes at once: heaps per thread (libc) and
    // shared heaps (none) are different code, and so is safety on and off.
    const test_step = b.step("test", "Run the tests in four builds");
    for ([_]struct { std.builtin.OptimizeMode, bool }{
        .{ .Debug, true }, .{ .ReleaseSafe, true }, .{ .ReleaseSafe, false }, .{ .ReleaseFast, true },
    }) |v| {
        const mode, const libc = v;
        const tests = b.addTest(.{
            .name = b.fmt("test-{t}{s}", .{ mode, if (libc) "-libc" else "" }),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tests.zig"),
                .target = target,
                .optimize = mode,
                .link_libc = libc,
            }),
            .use_llvm = true,
            .use_lld = if (target.result.os.tag == .linux) true else null,
        });
        const run = b.addRunArtifact(tests);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }

    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{.{ .name = "zigward", .module = module }},
        }),
    });
    bench.root_module.linkSystemLibrary("mimalloc", .{});
    const bench_step = b.step("bench", "Build zig-out/bin/bench (Linux, needs mimalloc); bench/run.py drives it");
    bench_step.dependOn(&b.addInstallArtifact(bench, .{}).step);

    // Only for work on zigward itself, so its users never fetch these two.
    if (b.pkg_hash.len == 0) if (b.lazyImport(@This(), "ziglaws")) |gate| {
        _ = gate.addLawsStep(b, .{
            .suites = &.{.{ .name = "ward", .root = "src/tests.zig" }},
            .timeout_ms = 15_000,
            // Heaps per thread, as in an app, need libc.
            .zig_args = &.{ "-lc", "-fllvm", "-flld" },
        });
    };
    // Last: it reads the import names from the modules defined above.
    if (b.pkg_hash.len == 0) if (b.lazyImport(@This(), "zigatlas")) |atlas| {
        _ = atlas.addAtlasStep(b, .{
            .name = "zigward",
            // It still calls the generic types long functions, though their
            // methods are short. An `@atlas allow` there would also mute
            // every finding inside them, so those stay listed.
            // Top to bottom: a file may import its own layer and those below.
            .layers = &.{
                .{ .name = "api", .paths = &.{ "src/root.zig", "src/error_paths.zig" } },
                .{ .name = "allocator", .paths = &.{"src/ward.zig"} },
                .{ .name = "owners", .paths = &.{ "src/heaps.zig", "src/huge.zig", "src/leaks.zig" } },
                .{ .name = "segments", .paths = &.{"src/segments.zig"} },
                .{ .name = "parts", .paths = &.{ "src/slab.zig", "src/checks.zig", "src/sample.zig", "src/pool.zig" } },
                .{ .name = "base", .paths = &.{ "src/config.zig", "src/os.zig", "src/classes.zig" } },
            },
        });
    };
}

pub const CheckOptions = struct {
    step_name: []const u8 = "ward-check",
    /// Directories or files to look at, relative to your build.zig.
    roots: []const []const u8 = &.{"src"},
    exclude: []const []const u8 = &.{},
    /// Names of allocators that are arenas, if neither they nor every caller say
    /// so. `src/handlers.zig:gpa` names one in that file or directory only.
    arenas: []const []const u8 = &.{},
};

/// For your build.zig: a step that reads the source for memory mistakes, with
/// zigatlas. `zig build ward-check -- --check warn` fails if it finds any.
/// zigatlas is only fetched by projects that call this.
pub fn addCheckStep(b: *std.Build, options: CheckOptions) void {
    const self = b.dependencyFromBuildZig(@This(), .{}).builder;
    const atlas = self.lazyImport(@This(), "zigatlas") orelse return;
    const dep = self.lazyDependency("zigatlas", .{ .optimize = .ReleaseSafe }) orelse return;
    _ = atlas.addAtlasStepFrom(b, dep, .{
        .step_name = options.step_name,
        .step_description = "Look for memory mistakes in the source",
        .roots = options.roots,
        .exclude = options.exclude,
        .arenas = options.arenas,
        .output = "ward-check",
    });
}
