//! Parks many goroutines and prints what they cost, or stops in one for a debugger.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime");
const goroutine = runtime.goroutine;
const Goroutine = goroutine.Goroutine;
const Pool = runtime.stack.Pool;

const count = 100_000;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var pool: Pool = .init(runtime.abi.stack_size.default);
    if (args.len > 1) return stopInOne(&pool);

    var buffer: [256]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;

    var finished: usize = 0;
    const all = try init.gpa.alloc(*Goroutine, count);
    defer init.gpa.free(all);
    @memset(std.mem.sliceAsBytes(all), 0);
    const before = memory();
    var start = now();
    var made: usize = 0;
    while (made < count) : (made += 1) {
        const stack = pool.take() catch |e| switch (e) {
            // Linux before 6.13 has guards that divide mappings. docs/goroutines.md has the limit.
            error.TooManyMappings => break,
            else => return e,
        };
        all[made] = .init(stack, made + 1, &work, &finished);
        all[made].@"resume"();
    }
    try out.print("{d} parked goroutines: {d} bytes of memory and {d} ns for each\n", .{ made, (memory() - before) / made, (now() - start) / made });

    start = now();
    for (0..10) |_| for (all[0..made]) |g| g.@"resume"();
    try out.print("{d} ns to resume one and come back\n", .{(now() - start) / (10 * made)});

    for (all[0..made]) |g| {
        if (g.state != .parked) return error.NotParked;
        g.@"resume"();
        if (g.state != .ended) return error.NotEnded;
        pool.give(g.stack);
    }
    try out.print("{d} bytes for each after their end\n", .{(memory() -| before) / made});
    try out.flush();
    if (finished != made) return error.NotFinished;
    if (made < count and (builtin.os.tag != .linux or made < 30_000)) return error.TooFew;
}

fn work(argument: ?*anyopaque) void {
    for (0..11) |_| goroutine.park();
    const finished: *usize = @ptrCast(@alignCast(argument));
    finished.* += 1;
}

/// Of the program now, in bytes.
fn memory() usize {
    if (builtin.os.tag == .linux) {
        var text: [256]u8 = undefined;
        const fd = std.c.open("/proc/self/statm", .{});
        defer _ = std.c.close(fd);
        const len: usize = @intCast(std.c.read(fd, &text, text.len));
        var fields = std.mem.splitScalar(u8, text[0..len], ' ');
        _ = fields.next();
        return std.heap.pageSize() * (std.fmt.parseInt(usize, fields.next().?, 10) catch unreachable);
    }
    var info: std.c.task_vm_info_data_t = undefined;
    var len = std.c.TASK.VM.INFO_COUNT;
    if (std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &len) != 0) unreachable;
    return @intCast(info.phys_footprint);
}

fn now() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) unreachable;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

fn stopInOne(pool: *Pool) !void {
    const first: *Goroutine = .init(try pool.take(), 1, &runFirst, null);
    const second: *Goroutine = .init(try pool.take(), 2, &runSecond, null);
    while (first.state != .ended) {
        first.@"resume"();
        if (second.state != .ended) second.@"resume"();
    }
}

fn runFirst(_: ?*anyopaque) void {
    wait(2);
}

noinline fn wait(rounds: u32) void {
    if (rounds == 0) return stop();
    goroutine.park();
    wait(rounds - 1);
    std.mem.doNotOptimizeAway(rounds);
}

fn runSecond(_: ?*anyopaque) void {
    goroutine.park();
}

/// Where test.sh has a breakpoint.
noinline fn stop() void {
    std.mem.doNotOptimizeAway(goroutine.current);
}
