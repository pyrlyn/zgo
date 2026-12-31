//! Measures the cost of ARC for T04. docs/spikes/arc-cost.md explains the
//! method and the results. The workloads `objects`, `large` and `pass` compare the
//! runtime's heap with others, which docs/heap.md describes.
//!
//!   arc-cost bench <go program> <samples> <small|full|heap>
//!       Runs every workload in every variant, each in its own process, and
//!       prints the raw samples as tab-separated values.
//!   arc-cost report <samples.tsv>
//!       Prints those samples as Markdown tables.
//!   arc-cost one <workload> <variant> <a> <b>
//!       Runs one variant: prints its checksum, wall and CPU nanoseconds, and
//!       peak resident bytes.
//!   arc-cost counts
//!       Prints allocations and count operations for each workload.

const std = @import("std");
const builtin = @import("builtin");
const heap_zig = @import("heap.zig");
const workloads = @import("workloads.zig");
const objects = @import("objects.zig");
const Heap = heap_zig.Heap;
const Rc = heap_zig.Rc;
const Writer = std.Io.Writer;

const Variant = struct { []const u8, heap_zig.Config };

const variants = [_]Variant{
    .{ "none", .{} },
    .{ "none-compact", .{ .header = .compact } },
    .{ "borrow-local", .{ .count = .local } },
    .{ "borrow-atomic", .{ .count = .atomic } },
    .{ "borrow-atomic-unique", .{ .count = .atomic, .unique = true } },
    .{ "borrow-atomic-pagemap", .{ .count = .atomic, .lookup = .pagemap } },
    .{ "borrow-atomic-compact", .{ .count = .atomic, .header = .compact } },
    .{ "naive-local", .{ .count = .local, .naive = true } },
    .{ "naive-dynamic", .{ .count = .dynamic, .naive = true } },
    .{ "naive-atomic", .{ .count = .atomic, .naive = true } },
    .{ "naive-atomic-unchecked", .{ .count = .atomic, .naive = true, .immortal = false } },
    .{ "naive-atomic-pagemap", .{ .count = .atomic, .naive = true, .lookup = .pagemap } },
    .{ "naive-atomic-flat", .{ .count = .atomic, .naive = true, .lookup = .flat } },
    .{ "naive-atomic-slab", .{ .count = .atomic, .naive = true, .lookup = .slab } },
    .{ "naive-atomic-compact", .{ .count = .atomic, .naive = true, .header = .compact } },
};

const Kind = enum {
    trees,
    list,
    sort,
    map,
    shared,
    @"shared-block",
    pairs,
    lookup,
    @"lookup-chain",
    objects,
    large,
    pass,

    /// What one unit of work is, for the tables.
    fn unit(kind: Kind) []const u8 {
        return switch (kind) {
            .trees => "node",
            .list => "visit",
            .sort => "item sorted",
            .map => "operation",
            .shared, .@"shared-block" => "operation of one thread",
            .pairs => "retain and release",
            .lookup, .@"lookup-chain" => "lookup",
            .objects, .large => "object",
            .pass => "object of one pair of threads",
        };
    }
};

const Workload = struct {
    kind: Kind,
    a: usize,
    b: usize,

    fn units(workload: Workload) f64 {
        const a: f64 = @floatFromInt(workload.a);
        const b: f64 = @floatFromInt(workload.b);
        return switch (workload.kind) {
            .trees => @floatFromInt(treeNodes(workload.a)),
            .list, .sort => a * b,
            .map, .shared, .@"shared-block", .pairs, .objects, .large, .pass => b,
            .lookup, .@"lookup-chain" => b * lookup_pointers,
        };
    }
};

const lookup_pointers = 1 << 20;

fn treeNodes(max_depth: usize) usize {
    var nodes = (@as(usize, 2) << @intCast(max_depth)) - 1;
    var depth: usize = 4;
    while (depth <= max_depth) : (depth += 2) {
        const trees = @as(usize, 1) << @intCast(max_depth - depth + 4);
        nodes += trees * ((@as(usize, 2) << @intCast(depth)) - 1);
    }
    return nodes;
}

const full = [_]Workload{
    .{ .kind = .trees, .a = 18, .b = 0 },
    .{ .kind = .list, .a = 10_000, .b = 20_000 },
    .{ .kind = .list, .a = 4_000_000, .b = 25 },
    .{ .kind = .sort, .a = 1_000_000, .b = 5 },
    .{ .kind = .map, .a = 1_000_000, .b = 20_000_000 },
    .{ .kind = .shared, .a = 1, .b = 2_000_000 },
    .{ .kind = .shared, .a = 2, .b = 2_000_000 },
    .{ .kind = .shared, .a = 4, .b = 2_000_000 },
    .{ .kind = .shared, .a = 8, .b = 2_000_000 },
    .{ .kind = .shared, .a = 16, .b = 2_000_000 },
    .{ .kind = .@"shared-block", .a = 1, .b = 2_000_000 },
    .{ .kind = .@"shared-block", .a = 4, .b = 2_000_000 },
    .{ .kind = .@"shared-block", .a = 16, .b = 2_000_000 },
    .{ .kind = .pairs, .a = 0, .b = 200_000_000 },
    // `a` is the number of 64 KiB slabs: 1 MiB, 64 MiB, 1 GiB and 4 GiB.
    .{ .kind = .lookup, .a = 16, .b = 100 },
    .{ .kind = .lookup, .a = 1024, .b = 100 },
    .{ .kind = .lookup, .a = 16384, .b = 50 },
    .{ .kind = .lookup, .a = 65536, .b = 50 },
    .{ .kind = .@"lookup-chain", .a = 16, .b = 50 },
    .{ .kind = .@"lookup-chain", .a = 1024, .b = 50 },
    .{ .kind = .@"lookup-chain", .a = 16384, .b = 25 },
    .{ .kind = .@"lookup-chain", .a = 65536, .b = 25 },
};

const for_heap = [_]Workload{
    .{ .kind = .objects, .a = 1000, .b = 50_000_000 },
    .{ .kind = .objects, .a = 1_000_000, .b = 20_000_000 },
    .{ .kind = .large, .a = 100, .b = 20_000 },
    .{ .kind = .pass, .a = 1, .b = 10_000_000 },
    .{ .kind = .pass, .a = 4, .b = 10_000_000 },
};

const small = [_]Workload{
    .{ .kind = .trees, .a = 8, .b = 0 },
    .{ .kind = .list, .a = 1000, .b = 10 },
    .{ .kind = .sort, .a = 10_000, .b = 2 },
    .{ .kind = .map, .a = 1000, .b = 50_000 },
    .{ .kind = .shared, .a = 2, .b = 1000 },
    .{ .kind = .@"shared-block", .a = 2, .b = 1000 },
    .{ .kind = .pairs, .a = 0, .b = 64_000 },
    .{ .kind = .lookup, .a = 16, .b = 1 },
    .{ .kind = .@"lookup-chain", .a = 16, .b = 1 },
    .{ .kind = .objects, .a = 100, .b = 50_000 },
    .{ .kind = .large, .a = 10, .b = 100 },
    .{ .kind = .pass, .a = 2, .b = 10_000 },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;

    if (args.len == 5 and std.mem.eql(u8, args[1], "bench")) {
        const samples = try std.fmt.parseInt(usize, args[3], 10);
        const scale = std.meta.stringToEnum(enum { small, full, heap }, args[4]) orelse usage();
        try bench(init, args[0], args[2], samples, switch (scale) {
            .small => &small,
            .full => &full,
            .heap => &for_heap,
        }, out);
    } else if (args.len == 3 and std.mem.eql(u8, args[1], "report")) {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], arena, .unlimited);
        try report(arena, text, out);
    } else if (args.len == 6 and std.mem.eql(u8, args[1], "one")) {
        const workload: Workload = .{
            .kind = std.meta.stringToEnum(Kind, args[2]) orelse usage(),
            .a = try std.fmt.parseInt(usize, args[4], 10),
            .b = try std.fmt.parseInt(usize, args[5], 10),
        };
        try one(init.io, arena, workload, args[3], out);
    } else if (args.len == 2 and std.mem.eql(u8, args[1], "counts")) {
        try counts(init.io, out);
    } else usage();
    try out.flush();
}

fn usage() noreturn {
    std.debug.print(
        \\usage: arc-cost bench <go program> <samples> <small|full|heap>
        \\       arc-cost report <samples.tsv>
        \\       arc-cost one <workload> <variant> <a> <b>
        \\       arc-cost counts
        \\
    , .{});
    std.process.exit(2);
}

/// The variants to run for a workload, Zig first.
fn variantsOf(kind: Kind) []const []const u8 {
    return switch (kind) {
        .trees => &(names ++ .{ "go", "go-1p" }),
        .map => &(names ++ .{ "go", "go-1p", "go-builtin" }),
        .list, .sort => &(.{ "none", "none-compact" } ++ names[first_naive..].* ++ .{ "go", "go-1p" }),
        .shared, .@"shared-block" => &(sharing_names ++ .{"go"}),
        .pairs => &(names[first_naive..].* ++ .{ "biased-owner", "biased-other" }),
        .lookup, .@"lookup-chain" => &.{ "pagemap", "flat", "slab" },
        .objects, .large => &.{ "heap", "none", "smp", "go", "go-1p" },
        .pass => &.{ "heap", "none", "smp", "go" },
    };
}

const names = names: {
    var list: [variants.len][]const u8 = undefined;
    for (variants, &list) |variant, *name| name.* = variant[0];
    break :names list;
};

/// The traversal and the sort need no counts at all with borrowing, so only
/// `none` and the naive variants differ there.
const first_naive = 7;

const sharing_names = std.meta.fieldNames(workloads.Sharing).*;

/// Measures what happens between `start` and `stop`.
const Clock = struct {
    io: std.Io,
    wall: i96 = 0,
    cpu: i96 = 0,
    /// Count operations to measure along with the time.
    stats: ?*const Heap.Stats = null,
    counts: u64 = 0,

    fn start(clock: *Clock) void {
        if (clock.stats) |stats| clock.counts = stats.counts;
        clock.cpu = usageNow()[0];
        clock.wall = std.Io.Clock.awake.now(clock.io).nanoseconds;
    }

    fn stop(clock: *Clock) void {
        clock.wall = std.Io.Clock.awake.now(clock.io).nanoseconds - clock.wall;
        clock.cpu = usageNow()[0] - clock.cpu;
        if (clock.stats) |stats| clock.counts = stats.counts - clock.counts;
    }

    fn print(clock: *Clock, checksum: u64, out: *Writer) !void {
        try out.print("{d}\t{d}\t{d}\t{d}\n", .{ checksum, clock.wall, clock.cpu, usageNow()[1] });
    }

    /// CPU nanoseconds and peak resident bytes of this process.
    fn usageNow() struct { i96, i96 } {
        const used = std.posix.getrusage(std.posix.rusage.SELF);
        var cpu: i96 = 0;
        for ([_]std.posix.timeval{ used.utime, used.stime }) |time| {
            cpu += @as(i96, time.sec) * std.time.ns_per_s + @as(i96, time.usec) * std.time.ns_per_us;
        }
        const scale: i96 = if (builtin.os.tag == .linux) 1024 else 1;
        return .{ cpu, used.maxrss * scale };
    }
};

fn one(
    io: std.Io,
    gpa: std.mem.Allocator,
    workload: Workload,
    variant: []const u8,
    out: *Writer,
) !void {
    // The number of keys and the number of slabs are divisors.
    switch (workload.kind) {
        .map, .lookup, .@"lookup-chain", .objects, .large => if (workload.a == 0) usage(),
        else => {},
    }
    heap_zig.init();
    var clock: Clock = .{ .io = io };
    switch (workload.kind) {
        .trees, .list, .sort, .map, .pairs => {
            inline for (variants) |candidate| {
                if (std.mem.eql(u8, variant, candidate[0])) {
                    var heap: Heap = .{};
                    const checksum = counted(Rc(candidate[1]), &heap, workload, &clock);
                    return clock.print(checksum, out);
                }
            }
            if (workload.kind != .pairs) usage();
            // The calling thread either owns every object or none.
            const thread: u16 = if (std.mem.eql(u8, variant, "biased-owner")) 0 else 1;
            var heap: Heap = .{};
            const items = workloads.makeItems(Rc(.{ .count = .atomic }), &heap, 64);
            clock.start();
            workloads.biasedPairs(items, thread, workload.b);
            clock.stop();
            return clock.print(0, out);
        },
        .shared, .@"shared-block" => switch (std.meta.stringToEnum(workloads.Sharing, variant) orelse usage()) {
            inline else => |sharing| {
                const whole = workload.kind == .@"shared-block";
                const checksum = try workloads.shared(
                    sharing,
                    workload.a,
                    workload.b,
                    whole,
                    &clock,
                    Clock.start,
                );
                clock.stop();
                return clock.print(checksum, out);
            },
        },
        .lookup, .@"lookup-chain" => {
            const pointers = try gpa.alloc(usize, lookup_pointers);
            const slabs = try gpa.alloc(struct { usize, u8 }, workload.a);
            workloads.interiorPointers(pointers, slabs);
            var sum: u64 = 0;
            inline for (.{ .pagemap, .flat, .slab }) |lookup| {
                if (std.mem.eql(u8, variant, @tagName(lookup))) {
                    clock.start();
                    for (0..workload.b) |_| {
                        forgetMemory();
                        sum +%= if (workload.kind == .lookup)
                            workloads.resolveAll(lookup, pointers)
                        else
                            workloads.resolveChain(lookup, pointers);
                    }
                    clock.stop();
                    std.mem.doNotOptimizeAway(sum);
                    // The sum depends on where the system put the heap.
                    return clock.print(0, out);
                }
            }
            usage();
        },
        .objects, .large, .pass => switch (std.meta.stringToEnum(objects.Allocator, variant) orelse usage()) {
            inline else => |allocator| {
                clock.start();
                const checksum = try switch (workload.kind) {
                    .objects => objects.replace(allocator, workload.a, 64, workload.b),
                    .large => objects.replace(allocator, workload.a, 1 << 17, workload.b),
                    else => objects.pass(allocator, workload.a, workload.b),
                };
                clock.stop();
                return clock.print(checksum, out);
            },
        },
    }
}

/// Without this LLVM sees that each pass over unchanged memory returns the
/// same result and runs only the first.
inline fn forgetMemory() void {
    asm volatile ("" ::: .{ .memory = true });
}

/// Runs a workload that takes a counting scheme; returns its checksum.
fn counted(comptime R: type, heap: *Heap, workload: Workload, clock: *Clock) u64 {
    var sum: u64 = 0;
    switch (workload.kind) {
        .trees => {
            clock.start();
            sum = workloads.trees(R, heap, @intCast(workload.a));
            clock.stop();
        },
        .list => {
            const head = workloads.makeList(R, heap, workload.a);
            clock.start();
            for (0..workload.b) |_| {
                forgetMemory();
                sum += workloads.sumList(R, heap, head);
            }
            clock.stop();
            R.release(heap, head);
        },
        .sort => {
            const items = workloads.makeItems(R, heap, workload.a);
            var random: workloads.Random = .{ .state = 1 };
            clock.start();
            for (0..workload.b) |_| {
                workloads.shuffleKeys(items, &random);
                workloads.sort(R, heap, items);
            }
            clock.stop();
            sum = workloads.sortedSum(items);
            R.release(heap, items.ptr);
        },
        .map => {
            clock.start();
            sum = workloads.maps(R, heap, workload.a, workload.b);
            clock.stop();
        },
        .pairs => {
            const items = workloads.makeItems(R, heap, 64);
            clock.start();
            workloads.pairs(R, heap, items, workload.b);
            clock.stop();
            R.release(heap, items.ptr);
        },
        else => unreachable,
    }
    return sum;
}

const header = "sample\tworkload\ta\tb\tvariant\tchecksum\twall_ns\tcpu_ns\tpeak_rss\n";

fn bench(
    init: std.process.Init,
    self: []const u8,
    go: []const u8,
    samples: usize,
    plan: []const Workload,
    out: *Writer,
) !void {
    try out.writeAll(header);
    // Whole rounds, so that a slow spell hits every variant alike.
    for (0..samples) |sample| {
        for (plan) |workload| {
            var expected: ?[]const u8 = null;
            for (variantsOf(workload.kind)) |variant| {
                var a: [20]u8 = undefined;
                var b: [20]u8 = undefined;
                const rest = [_][]const u8{
                    @tagName(workload.kind),
                    variant,
                    try std.fmt.bufPrint(&a, "{d}", .{workload.a}),
                    try std.fmt.bufPrint(&b, "{d}", .{workload.b}),
                };
                const argv: []const []const u8 = if (std.mem.startsWith(u8, variant, "go"))
                    &(.{go} ++ rest)
                else
                    &(.{ self, "one" } ++ rest);
                const result = try std.process.run(init.gpa, init.io, .{ .argv = argv });
                defer init.gpa.free(result.stdout);
                defer init.gpa.free(result.stderr);
                if (result.term != .exited or result.term.exited != 0) {
                    std.debug.print("{t} {s}: {any}\n{s}", .{
                        workload.kind, variant, result.term, result.stderr,
                    });
                    return error.ProgramFailed;
                }
                const line = std.mem.trimEnd(u8, result.stdout, "\n");
                const checksum = line[0 .. std.mem.findScalar(u8, line, '\t') orelse line.len];
                if (expected == null) {
                    expected = try init.arena.allocator().dupe(u8, checksum);
                } else if (!std.mem.eql(u8, expected.?, checksum)) {
                    std.debug.print("{t} {s}: checksum {s}, expected {s}\n", .{
                        workload.kind, variant, checksum, expected.?,
                    });
                    return error.WrongChecksum;
                }
                try out.print("{d}\t{t}\t{d}\t{d}\t{s}\t{s}\n", .{
                    sample, workload.kind, workload.a, workload.b, variant, line,
                });
                try out.flush();
            }
        }
    }
}

/// The samples of one variant of one workload.
const Series = struct {
    wall: std.ArrayList(f64) = .empty,
    cpu: std.ArrayList(f64) = .empty,
    peak: std.ArrayList(f64) = .empty,
};

fn report(arena: std.mem.Allocator, text: []const u8, out: *Writer) !void {
    const Row = struct { workload: Workload, variant: []const u8 };
    var series: std.StringArrayHashMapUnmanaged(Series) = .empty;
    var row_of: std.ArrayList(Row) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#' or std.mem.eql(u8, line, header[0 .. header.len - 1])) continue;
        var fields: [9][]const u8 = undefined;
        var split = std.mem.splitScalar(u8, line, '\t');
        for (&fields) |*field| field.* = split.next() orelse return error.BadSample;
        const key = try std.mem.join(arena, "\t", fields[1..5]);
        const entry = try series.getOrPutValue(arena, key, .{});
        if (!entry.found_existing) try row_of.append(arena, .{
            .workload = .{
                .kind = std.meta.stringToEnum(Kind, fields[1]) orelse return error.BadSample,
                .a = try std.fmt.parseInt(usize, fields[2], 10),
                .b = try std.fmt.parseInt(usize, fields[3], 10),
            },
            .variant = fields[4],
        });
        try entry.value_ptr.wall.append(arena, try std.fmt.parseFloat(f64, fields[6]));
        try entry.value_ptr.cpu.append(arena, try std.fmt.parseFloat(f64, fields[7]));
        try entry.value_ptr.peak.append(arena, try std.fmt.parseFloat(f64, fields[8]));
    }

    var previous: ?Workload = null;
    for (row_of.items, series.values()) |row, *samples| {
        if (previous == null or !std.meta.eql(previous.?, row.workload)) {
            try out.print("\n### {t}, a = {d}, b = {d}\n\n", .{
                row.workload.kind, row.workload.a, row.workload.b,
            });
            try out.print("Nanoseconds per {s}.\n\n", .{row.workload.kind.unit()});
            try out.writeAll("| Variant | Wall, median | Wall, min to max | CPU, median | Peak RSS, MiB |\n");
            try out.writeAll("|---|---:|---:|---:|---:|\n");
        }
        previous = row.workload;
        const units = row.workload.units();
        std.mem.sort(f64, samples.wall.items, {}, std.sort.asc(f64));
        try out.print("| `{s}` | {d:.2} | {d:.2} to {d:.2} | {d:.2} | {d:.0} |\n", .{
            row.variant,
            median(samples.wall.items) / units,
            samples.wall.items[0] / units,
            samples.wall.items[samples.wall.items.len - 1] / units,
            median(samples.cpu.items) / units,
            median(samples.peak.items) / (1 << 20),
        });
    }
}

fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    const middle = values.len / 2;
    return if (values.len % 2 == 1) values[middle] else (values[middle - 1] + values[middle]) / 2;
}

fn counts(io: std.Io, out: *Writer) !void {
    heap_zig.init();
    try out.writeAll("| Workload | Placement | Counts | Counts per unit | Unit |\n");
    try out.writeAll("|---|---|---:|---:|---|\n");
    inline for (.{ false, true }) |naive| {
        const R = Rc(.{ .count = .atomic, .naive = naive, .stats = true });
        for (full) |workload| switch (workload.kind) {
            .trees, .list, .sort, .map => {
                var heap: Heap = .{};
                var clock: Clock = .{ .io = io, .stats = &heap.stats };
                _ = counted(R, &heap, workload, &clock);
                try out.print("| {t}, a = {d} | {s} | {d} | {d:.2} | {s} |\n", .{
                    workload.kind,
                    workload.a,
                    if (naive) "naive" else "borrow",
                    clock.counts,
                    @as(f64, @floatFromInt(clock.counts)) / workload.units(),
                    workload.kind.unit(),
                });
            },
            else => {},
        };
    }
}
