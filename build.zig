const std = @import("std");
const builtin = @import("builtin");

// Zig changes between releases, so building with another one would fail
// later in a less obvious way.
comptime {
    const pinned = std.mem.trimEnd(u8, @embedFile(".zigversion"), "\n");
    if (!std.mem.eql(u8, builtin.zig_version_string, pinned)) {
        @compileError("zgo needs Zig " ++ pinned ++ ", but this is Zig " ++
            builtin.zig_version_string ++ "; run `mise install`");
    }
}

const llvm_major = "22";

const zig_paths: []const []const u8 = &.{ "build.zig", "build.zig.zon", "src", "runtime", "test" };
const go_paths: []const []const u8 = &.{ "frontend", "overlay", "test" };

pub fn build(b: *std.Build) void {
    // No -Dtarget: zgo-front and LLVM are built for, or found on, the host.
    const target = b.graph.host;
    const optimize = b.standardOptimizeOption(.{});

    // The versions come from tools on PATH, which the build system cannot
    // track, so the configuration must not be reused from its cache.
    b.graph.poisonCache();
    const zgo_version: []const u8 = @import("build.zig.zon").version;
    // go.mod can select another Go toolchain, so ask from inside the module.
    const frontend_dir = b.root.joinString(b.graph.arena, "frontend") catch @panic("OOM");
    const go_version = toolOutput(b, &.{ "go", "-C", frontend_dir, "env", "GOVERSION" }, "go");

    const versions = b.addOptions();
    versions.addOption([]const u8, "zgo", zgo_version);
    versions.addOption([]const u8, "go", go_version);

    const exe = b.addExecutable(.{
        .name = "zgo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "versions", .module = versions.createModule() },
                // What the runtime uses too.
                .{ .name = "abi", .module = b.createModule(.{ .root_source_file = b.path("runtime/abi.zig") }) },
            },
        }),
    });
    const llvm_version = linkLlvm(b, exe.root_module);
    b.installArtifact(exe);

    inline for (.{ .{ "zgort", "runtime/entry.zig" }, .{ "zgort-rcdebug", "runtime/rcdebug.zig" } }) |library| {
        const name, const root = library;
        const runtime = b.addLibrary(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .pic = true,
                // Panics unwind it.
                .unwind_tables = .sync,
                // For stack traces.
                .omit_frame_pointer = false,
            }),
        });
        b.installArtifact(runtime);
    }

    const go_build = goCommand(b, &.{ "build", "-trimpath", "-o" });
    // Go tracks its own inputs and caches its own output.
    go_build.has_side_effects = true;
    const front = go_build.addOutputFileArg2("zgo-front", .{ .make_absolute = true });
    go_build.addArg(".");
    // zgo-front ships next to zgo as a single static binary.
    go_build.setEnvironmentVariable("CGO_ENABLED", "0");
    b.getInstallStep().dependOn(&b.addInstallBinFile(front, "zgo-front").step);

    const test_step = b.step("test", "Run all tests");
    const unit_tests = b.addTest(.{ .root_module = exe.root_module });
    const test_options = b.addOptions();
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    test_options.addOptionPath("zgo_front", front);
    unit_tests.root_module.addOptions("test_options", test_options);
    const run_unit_tests = b.addRunArtifact(unit_tests);
    // They read files of the repository, and run zgo-front in other directories.
    run_unit_tests.setCwd(b.path("."));
    test_step.dependOn(&run_unit_tests.step);
    b.step("unit", "Run only the tests of the compiler").dependOn(&run_unit_tests.step);
    test_step.dependOn(&goCommand(b, &.{ "test", "./..." }).step);

    // Through a shared file, where zgo must not overwrite earlier output.
    const version_test = b.addSystemCommand(&.{
        "sh", "-c", "{ echo first; \"$0\" version; echo last; } > \"$1\" && cat \"$1\"",
    });
    version_test.setName("zgo version");
    version_test.addArtifactArg(exe);
    _ = version_test.addOutputFileArg("version.txt");
    version_test.expectStdOutEqual(b.fmt("first\nzgo {s}\nzig {s}\nllvm {s}\ngo {s}\nlast\n", .{
        zgo_version, builtin.zig_version_string, llvm_version, go_version,
    }));
    test_step.dependOn(&version_test.step);

    // zgo looks for zgo-front next to itself, so test the installed pair.
    const dump_test = std.Build.Step.Run.create(b, "zgo dump gsir");
    dump_test.step.dependOn(b.getInstallStep());
    dump_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    dump_test.addArgs(&.{ "dump", "gsir", "errors" });
    dump_test.setCwd(b.path("frontend"));
    dump_test.expectStdOutMatch("package errors errors\n");
    dump_test.expectStdErrEqual("");
    test_step.dependOn(&dump_test.step);
    const dump_mir_test = std.Build.Step.Run.create(b, "zgo dump mir");
    dump_mir_test.step.dependOn(b.getInstallStep());
    dump_mir_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    dump_mir_test.addArgs(&.{ "dump", "mir" });
    dump_mir_test.addFileArg(b.path("src/mir/testdata/every-operation.mir"));
    dump_mir_test.expectStdOutMatch("func @\"numbers\"(i64, f64) -> (i1) nounwind as \"main.numbers\" !0:2:6 {\n");
    dump_mir_test.expectStdErrEqual("");
    test_step.dependOn(&dump_mir_test.step);

    const missing_test = std.Build.Step.Run.create(b, "zgo dump missing");
    const unlinked_test = std.Build.Step.Run.create(b, "zgo build test/missing");
    for ([_]*std.Build.Step.Run{ missing_test, unlinked_test }) |run| {
        run.step.dependOn(b.getInstallStep());
        run.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
        run.setCwd(b.path("test/missing"));
        run.addArgs(if (run == missing_test) &.{ "dump", "missing" } else &.{ "build", "-o", "missing" });
        run.addArg("main.go");
        run.has_side_effects = true;
        test_step.dependOn(&run.step);
    }
    const missing_names = "command-line-arguments/main.go:8:6: runtime.noSuchFunction has no implementation in zgo\n" ++
        "command-line-arguments/main.go:11:5: runtime.noSuchVariable has no implementation in zgo\n";
    missing_test.expectStdOutMatch(missing_names);
    missing_test.expectStdErrEqual("");
    unlinked_test.expectStdErrEqual(missing_names);
    unlinked_test.expectExitCode(1);
    const no_output_test = b.addSystemCommand(&.{ "test", "!", "-e", "test/missing/missing" });
    no_output_test.step.dependOn(&unlinked_test.step);
    test_step.dependOn(&no_output_test.step);

    const build_test = std.Build.Step.Run.create(b, "zgo build");
    build_test.step.dependOn(b.getInstallStep());
    build_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    build_test.addArgs(&.{ "build", "-o" });
    const entry = build_test.addOutputFileArg("entry");
    build_test.addFileArg(b.path("test/entry/main.go"));
    build_test.has_side_effects = true;
    const entry_test = std.Build.Step.Run.create(b, "test/entry");
    entry_test.addFileArg(entry);
    entry_test.addArgs(&.{ "a", "", "b c" });
    entry_test.expectStdErrEqual("hello, street garden world\n1 1 a\n2 0 \n3 3 b c\n");
    test_step.dependOn(&entry_test.step);
    // Nothing of the runtime of stock Go may be in the program. The package has
    // variables, but nothing to do for them at the start.
    const symbols_test = b.addSystemCommand(&.{
        "sh", "-ec", "symbols=$(go tool nm \"$0\")\necho \"$symbols\" | grep zgo_main\n! echo \"$symbols\" | grep -E '[ _]runtime[./](mallocgc|newproc|gopanic)$|command-line-arguments\\.init$' >&2",
    });
    symbols_test.setName("symbols of test/entry");
    symbols_test.addFileArg(entry);
    symbols_test.expectStdErrEqual("");
    test_step.dependOn(&symbols_test.step);

    const stack_test = std.Build.Step.Run.create(b, "stack overflow");
    stack_test.step.dependOn(b.getInstallStep());
    stack_test.addFileArg(b.path("test/stack/test.sh"));
    stack_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    stack_test.has_side_effects = true;
    test_step.dependOn(&stack_test.step);

    const runtime_module = b.createModule(.{ .root_source_file = b.path("runtime/runtime.zig"), .target = target });
    // Panics need it, which is not in the C library of Linux.
    runtime_module.linkSystemLibrary("unwind", .{});
    // GDB does not find the lines in what Zig's own backend writes.
    const goroutines = b.addExecutable(.{ .name = "goroutines", .use_llvm = true, .root_module = b.createModule(.{
        .root_source_file = b.path("test/goroutines/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .omit_frame_pointer = false,
        .imports = &.{.{ .name = "runtime", .module = runtime_module }},
    }) });
    const goroutines_run = b.addRunArtifact(goroutines);
    goroutines_run.has_side_effects = true;
    b.step("goroutines", "Park 100,000 goroutines and print what they cost").dependOn(&goroutines_run.step);
    test_step.dependOn(&goroutines_run.step);
    const goroutines_debug = std.Build.Step.Run.create(b, "goroutines in debuggers");
    goroutines_debug.addFileArg(b.path("test/goroutines/debug.sh"));
    goroutines_debug.addArtifactArg(goroutines);
    goroutines_debug.has_side_effects = true;
    test_step.dependOn(&goroutines_debug.step);

    const scheduler_step = b.step("scheduler", "Run many goroutines in several threads, with and without ThreadSanitizer");
    for ([_]bool{ false, true }) |sanitize| {
        const scheduler = b.addExecutable(.{ .name = if (sanitize) "scheduler-tsan" else "scheduler", .root_module = b.createModule(.{
            .root_source_file = b.path("test/scheduler/main.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            .sanitize_thread = sanitize,
            .imports = &.{.{ .name = "runtime", .module = runtime_module }},
        }) });
        for ([_][]const u8{ "1", "2", "8" }) |processors| {
            const run = b.addRunArtifact(scheduler);
            run.addArg(processors);
            run.has_side_effects = true;
            scheduler_step.dependOn(&run.step);
        }
        if (!sanitize) {
            const run = b.addRunArtifact(scheduler);
            run.addArgs(&.{ "8", "switch" });
            run.has_side_effects = true;
            b.step("scheduler-cost", "Print what the scheduler needs for a goroutine").dependOn(&run.step);
        }
    }
    test_step.dependOn(scheduler_step);

    const signals = b.addExecutable(.{ .name = "signals", .root_module = b.createModule(.{
        .root_source_file = b.path("test/signals/main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .link_libc = true,
    }) });
    const run_signals = b.addRunArtifact(signals);
    run_signals.setCwd(b.path("."));
    run_signals.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    run_signals.addDirectoryArg2(b.graph.path(.install_prefix, "test-signals"), .{ .make_absolute = true });
    run_signals.has_side_effects = true;
    run_signals.step.dependOn(b.getInstallStep());
    const signals_step = b.step("signals", "Compare what signals do to programs with stock Go");
    signals_step.dependOn(&run_signals.step);
    test_step.dependOn(signals_step);

    for ([_][2][]const u8{
        .{ "network", "Let goroutines sleep and use TCP, with and without ThreadSanitizer" },
        .{ "calls", "Let goroutines wait in calls of the system, with and without ThreadSanitizer" },
    }) |program| {
        const name, const description = program;
        const step = b.step(name, description);
        for ([_]bool{ false, true }) |sanitize| {
            const test_exe = b.addExecutable(.{ .name = if (sanitize) b.fmt("{s}-tsan", .{name}) else name, .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("test/{s}/main.zig", .{name})),
                .target = target,
                .optimize = .ReleaseSafe,
                .link_libc = true,
                .sanitize_thread = sanitize,
                .imports = &.{.{ .name = "runtime", .module = runtime_module }},
            }) });
            for ([_][]const u8{ "1", "2", "8" }) |processors| {
                const run = b.addRunArtifact(test_exe);
                run.addArg(processors);
                run.has_side_effects = true;
                step.dependOn(&run.step);
            }
        }
        test_step.dependOn(step);
    }

    const debug_test = std.Build.Step.Run.create(b, "zgo build -g");
    debug_test.step.dependOn(b.getInstallStep());
    debug_test.addFileArg(b.path("test/debug/test.sh"));
    debug_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    debug_test.addFileArg(b.path("test/debug/main.go"));
    _ = debug_test.addOutputDirectoryArg("debug");
    debug_test.has_side_effects = true;
    test_step.dependOn(&debug_test.step);

    const rcdebug_test = std.Build.Step.Run.create(b, "zgo build -rcdebug");
    rcdebug_test.step.dependOn(b.getInstallStep());
    rcdebug_test.addFileArg(b.path("test/rcdebug/test.sh"));
    rcdebug_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    _ = rcdebug_test.addOutputDirectoryArg("rcdebug");
    rcdebug_test.has_side_effects = true;
    test_step.dependOn(&rcdebug_test.step);

    const counts_test = std.Build.Step.Run.create(b, "counts of references");
    counts_test.step.dependOn(b.getInstallStep());
    counts_test.addFileArg(b.path("test/bench/counts/measure.sh"));
    counts_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    counts_test.addFileArg(b.path("test/bench/counts/expected.md"));
    counts_test.has_side_effects = true;
    test_step.dependOn(&counts_test.step);

    const objects_test = std.Build.Step.Run.create(b, "zgo build -m");
    objects_test.step.dependOn(b.getInstallStep());
    objects_test.addFileArg(b.path("test/objects/test.sh"));
    objects_test.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    objects_test.has_side_effects = true;
    test_step.dependOn(&objects_test.step);

    for ([_]bool{ false, true }) |sanitize| {
        const runtime_test = b.addTest(.{ .name = if (sanitize) "runtime-tsan" else "runtime", .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/runtime.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_thread = sanitize,
        }) });
        runtime_test.root_module.linkSystemLibrary("unwind", .{});
        test_step.dependOn(&b.addRunArtifact(runtime_test).step);
    }

    const harness_module = b.createModule(.{
        .root_source_file = b.path("test/harness.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = harness_module })).step);
    const harness = b.addExecutable(.{ .name = "harness", .root_module = harness_module });
    const run_programs = b.addRunArtifact(harness);
    run_programs.step.dependOn(b.getInstallStep());
    run_programs.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    run_programs.addDirectoryArg2(b.graph.path(.install_prefix, "test-run"), .{ .make_absolute = true });
    run_programs.addArg("test/run");
    run_programs.addPassthruArgs();
    run_programs.setCwd(b.path("."));
    b.step("test-run", "Compare the programs in test/run with stock Go; -- <filter> selects some")
        .dependOn(&run_programs.step);
    test_step.dependOn(&run_programs.step);

    const std_programs = b.graph.path(.install_prefix, "std-tests");
    const make_std_tests = goCommand(b, &.{ "run", "." });
    make_std_tests.setCwd(b.path("test/std"));
    make_std_tests.addDirectoryArg2(std_programs, .{ .make_absolute = true });
    const run_std_tests = b.addRunArtifact(harness);
    run_std_tests.step.dependOn(b.getInstallStep());
    run_std_tests.step.dependOn(&make_std_tests.step);
    run_std_tests.addFileArg2(b.graph.path(.install_bin, "zgo"), .{ .make_absolute = true });
    run_std_tests.addDirectoryArg2(b.graph.path(.install_prefix, "std-tests-run"), .{ .make_absolute = true });
    run_std_tests.addDirectoryArg2(std_programs, .{ .make_absolute = true });
    run_std_tests.addPassthruArgs();
    run_std_tests.setCwd(b.path("."));
    b.step("std-tests", "Run tests of Go's standard library with zgo and stock Go; -- <filter> selects some")
        .dependOn(&run_std_tests.step);
    test_step.dependOn(&run_std_tests.step);

    // Measurements need the same optimization whatever the rest is built with.
    const arc_cost = b.addExecutable(.{
        .name = "arc-cost",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/bench/arc-cost/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .link_libc = true,
            .imports = &.{.{ .name = "runtime_heap", .module = b.createModule(.{ .root_source_file = b.path("runtime/alloc/heap.zig") }) }},
        }),
    });
    const arc_cost_go_build = b.addSystemCommand(&.{ "go", "build", "-o" });
    arc_cost_go_build.setName("go build arc-cost");
    const arc_cost_go = arc_cost_go_build.addOutputFileArg2("arc-cost-go", .{ .make_absolute = true });
    arc_cost_go_build.addFileArg(b.path("test/bench/arc-cost/main.go"));

    const arc_cost_run = b.addRunArtifact(arc_cost);
    arc_cost_run.addArg("bench");
    arc_cost_run.addFileArg(arc_cost_go);
    arc_cost_run.addArgs(&.{ "10", "full" });
    arc_cost_run.has_side_effects = true;
    b.step("bench-arc-cost", "Measure the cost of ARC and print the samples (about 15 minutes)")
        .dependOn(&arc_cost_run.step);

    const heap_run = b.addRunArtifact(arc_cost);
    heap_run.addArg("bench");
    heap_run.addFileArg(arc_cost_go);
    heap_run.addArgs(&.{ "10", "heap" });
    heap_run.has_side_effects = true;
    b.step("bench-heap", "Compare the runtime's heap with others and print the samples (about 5 minutes)")
        .dependOn(&heap_run.step);

    const arc_cost_other = b.addRunArtifact(arc_cost);
    arc_cost_other.addPassthruArgs();
    b.step("arc-cost", "Run the ARC benchmark with arguments, such as `report samples.tsv`")
        .dependOn(&arc_cost_other.step);

    const arc_cost_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test/bench/arc-cost/workloads.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    test_step.dependOn(&b.addRunArtifact(arc_cost_tests).step);
    // A short run, which compares the checksums of the Zig and Go programs.
    const arc_cost_check = b.addRunArtifact(arc_cost);
    arc_cost_check.addArg("bench");
    arc_cost_check.addFileArg(arc_cost_go);
    arc_cost_check.addArgs(&.{ "1", "small" });
    _ = arc_cost_check.captureStdOut(.{});
    test_step.dependOn(&arc_cost_check.step);

    const fmt_step = b.step("fmt", "Format Zig and Go sources in place");
    fmt_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths) }).step);
    fmt_step.dependOn(&gofmt(b, "-w").step);

    const fmt_check_step = b.step("fmt-check", "Fail if a Zig or Go source is not formatted");
    fmt_check_step.dependOn(&b.addFmt(.{ .paths = b.pathList(zig_paths), .check = true }).step);
    fmt_check_step.dependOn(&gofmt(b, "-d").step);

    const ci_step = b.step("ci", "Run every check that CI runs");
    ci_step.dependOn(fmt_check_step);
    ci_step.dependOn(&goCommand(b, &.{ "vet", "./..." }).step);
    ci_step.dependOn(b.getInstallStep());
    ci_step.dependOn(test_step);
}

/// Links the LLVM that `llvm-config` describes and returns its version.
fn linkLlvm(b: *std.Build, module: *std.Build.Module) []const u8 {
    const llvm_config = b.option([]const u8, "llvm-config", "Path of llvm-config (default: the one on PATH)") orelse "llvm-config";

    const version = toolOutput(b, &.{ llvm_config, "--version" }, "");
    // The C API changes between major versions, and src/codegen/llvm/c.zig
    // declares it by hand, so a mismatch would not be a compile error.
    if (!std.mem.startsWith(u8, version, llvm_major ++ ".")) {
        std.process.fatal("zgo needs LLVM {s}, but {s} is version {s}; run `mise install` or pass -Dllvm-config=<path>", .{
            llvm_major, llvm_config, version,
        });
    }

    const lib_dir = b.graph.cwdRelativePath(toolOutput(b, &.{ llvm_config, "--libdir" }, ""));
    module.link_libc = true;
    module.addLibraryPath(lib_dir);
    module.addRPath(lib_dir);
    var libs = std.mem.tokenizeAny(u8, b.run(&.{ llvm_config, "--link-shared", "--libs" }), " \r\n");
    while (libs.next()) |flag| {
        const name = std.mem.cutPrefix(u8, flag, "-l") orelse
            std.process.fatal("unexpected flag \"{s}\" from {s} --libs", .{ flag, llvm_config });
        module.linkSystemLibrary(name, .{ .use_pkg_config = .no });
    }
    return version;
}

/// The trimmed output of a tool, without `prefix`.
fn toolOutput(b: *std.Build, argv: []const []const u8, prefix: []const u8) []const u8 {
    const output = std.mem.trim(u8, b.run(argv), " \r\n");
    return std.mem.cutPrefix(u8, output, prefix) orelse output;
}

/// Runs `go` in the frontend module.
fn goCommand(b: *std.Build, args: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"go"});
    run.addArgs(args);
    run.setName(b.fmt("go {s}", .{args[0]}));
    run.setCwd(b.path("frontend"));
    return run;
}

fn gofmt(b: *std.Build, mode: []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ "gofmt", mode });
    run.addArgs(go_paths);
    run.setCwd(b.path("."));
    return run;
}
