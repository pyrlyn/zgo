//! Goroutines on their stacks. Each thread has a stack of the system, from which it
//! resumes a goroutine until that parks. The scheduler chooses the next one.

const std = @import("std");
const builtin = @import("builtin");
const panicking = @import("../panic.zig");
const stacks = @import("stack.zig");
const Stack = stacks.Stack;
const Thread = @import("scheduler.zig").Thread;
const assert = std.debug.assert;

/// It is at the highest addresses of its stack.
pub const Goroutine = struct {
    stack: Stack,
    /// Go counts them from 1, which has `main`.
    id: u64,
    function: *const fn (argument: ?*anyopaque) void,
    argument: ?*anyopaque,
    /// What it needs to go on. Only for a parked one.
    saved: *Saved,
    state: enum { parked, running, ended } = .parked,
    /// Where the thread goes on when it parks.
    back: *Saved = undefined,

    /// The newest one that is not recovered, and what the unwinder has of all of them.
    panics: ?*panicking.Panic = null,
    exception: panicking.Exception = undefined,

    // The scheduler has the following ones.

    /// Why it waits.
    reason: Reason = .runnable,
    /// What the thread does when the goroutine is parked. Then others may resume it.
    unlock: ?*const fn (argument: ?*anyopaque) void = null,
    unlock_argument: ?*anyopaque = null,
    /// The next one in a list of goroutines that can run.
    next: ?*Goroutine = null,
    /// The one that was made before it, and the one after it.
    older: ?*Goroutine = null,
    newer: ?*Goroutine = null,
    /// The `id` of the one that made it, and the address after the `go` statement. The
    /// goroutine of `main` has none.
    parent: u64 = 0,
    created_at: usize = 0,

    /// The only thread that can run it, if there is one.
    thread: ?*Thread = null,
    /// How many calls of `LockOSThread` it has to undo.
    locks: u32 = 0,
    /// Whether it keeps its thread without them, as the one of `main` does during `init`.
    is_pinned: bool = false,

    /// Its own and the one of the thread that runs it.
    fiber: Fiber = undefined,
    thread_fiber: Fiber = undefined,

    /// The text is that of stock Go.
    pub const Reason = enum {
        runnable,
        select_without_cases,
        send,
        send_to_nil,
        receive,
        receive_from_nil,
        select,
        sleep,
        poll,
        // `zgo_acquire` gets one of these as the distance from the first.
        semaphore,
        mutex,
        read_lock,
        write_lock,
        group,
        condition,

        pub fn text(reason: Reason) []const u8 {
            return switch (reason) {
                .runnable => "runnable",
                .select_without_cases => "select (no cases)",
                .send => "chan send",
                .send_to_nil => "chan send (nil chan)",
                .receive => "chan receive",
                .receive_from_nil => "chan receive (nil chan)",
                .select => "select",
                .sleep => "sleep",
                .poll => "IO wait",
                .semaphore => "semacquire",
                .mutex => "sync.Mutex.Lock",
                .read_lock => "sync.RWMutex.RLock",
                .write_lock => "sync.RWMutex.Lock",
                .group => "sync.WaitGroup.Wait",
                .condition => "sync.Cond.Wait",
            };
        }
    };

    /// A parked goroutine that will call the function.
    pub fn init(stack: Stack, id: u64, function: *const fn (argument: ?*anyopaque) void, argument: ?*anyopaque) *Goroutine {
        const g: *Goroutine = @ptrFromInt(std.mem.alignBackward(usize, stack.high - @sizeOf(Goroutine), 16));
        // `change` leaves the stack pointer at the end of it, or at `link`.
        const saved: *Saved = @ptrFromInt(@intFromPtr(g) - std.mem.alignForward(usize, @sizeOf(Saved), 16));
        saved.* = .{ .code = &run };
        g.* = .{
            .stack = stack,
            .id = id,
            .function = function,
            .argument = argument,
            .saved = saved,
        };
        if (has_fibers) g.fiber = __tsan_create_fiber(0);
        return g;
    }

    /// For one that has ended. Its stack can be used again.
    pub fn deinit(g: *Goroutine) void {
        assert(g.state == .ended);
        if (has_fibers) __tsan_destroy_fiber(g.fiber);
    }

    /// Runs the goroutine until it parks or ends. Only for the thread's own stack.
    pub fn @"resume"(g: *Goroutine) void {
        assert(running == null and g.state == .parked);
        g.state = .running;
        running = g;
        if (has_fibers) g.thread_fiber = __tsan_get_current_fiber();
        switchTo(&g.back, g.saved, g.fiber);
        running = null;
    }

    /// The frame from which a parked goroutine goes on.
    pub fn frame(g: *const Goroutine) usize {
        assert(g.state == .parked);
        return g.saved.frame_pointer;
    }
};

/// The goroutine that the thread runs.
threadlocal var running: ?*Goroutine = null;

/// The goroutine that calls this, or null if a thread does on its own stack. It is not
/// inlined: another thread can run the goroutine after `park`, and the compiler would
/// keep the address of a variable of the first one.
pub noinline fn current() ?*Goroutine {
    return running;
}

/// Stops the current goroutine until something resumes it.
pub fn park() void {
    const g = current().?;
    g.state = .parked;
    leave(g);
}

fn leave(g: *Goroutine) void {
    switchTo(&g.saved, g.back, g.thread_fiber);
}

/// ThreadSanitizer has to know which stack a thread uses.
const has_fibers = builtin.sanitize_thread;
const Fiber = if (has_fibers) *anyopaque else void;
extern fn __tsan_get_current_fiber() callconv(.c) *anyopaque;
extern fn __tsan_create_fiber(flags: c_uint) callconv(.c) *anyopaque;
extern fn __tsan_destroy_fiber(fiber: *anyopaque) callconv(.c) void;
extern fn __tsan_switch_to_fiber(fiber: *anyopaque, flags: c_uint) callconv(.c) void;

/// What `change` keeps in the stack: the registers that a function must not change.
const Saved = switch (builtin.cpu.arch) {
    .aarch64 => extern struct {
        vectors: [8]u64 = @splat(0),
        others: [10]u64 = @splat(0),
        frame_pointer: u64 = 0,
        /// Where the function returns to. It is 0 for the first one of a goroutine, and
        /// ends the traces of debuggers.
        link: u64 = 0,
        /// The code that goes on.
        code: *const anyopaque,
        /// The stack pointer has to be a multiple of 16.
        unused: u64 = 0,
    },
    .x86_64 => extern struct {
        others: [5]u64 = @splat(0),
        frame_pointer: u64 = 0,
        code: *const anyopaque,
        link: u64 = 0,
        unused: u64 = 0,
    },
    else => |arch| @compileError("no goroutines for " ++ @tagName(arch)),
};

/// For `switchTo`. It leaves a stack and goes on in the other one.
/// `std.Io.fiber` cannot do it: with Zig 0.17.1 the code around its switch can expect to
/// find a value in x30 of AArch64.
fn change() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ sub sp, sp, #176
            \\ stp d8, d9, [sp, #0]
            \\ stp d10, d11, [sp, #16]
            \\ stp d12, d13, [sp, #32]
            \\ stp d14, d15, [sp, #48]
            \\ stp x19, x20, [sp, #64]
            \\ stp x21, x22, [sp, #80]
            \\ stp x23, x24, [sp, #96]
            \\ stp x25, x26, [sp, #112]
            \\ stp x27, x28, [sp, #128]
            \\ stp x29, x30, [sp, #144]
            \\ str x30, [sp, #160]
            \\ mov x9, sp
            \\ str x9, [x0]
            \\ mov sp, x1
            \\ ldp d8, d9, [sp, #0]
            \\ ldp d10, d11, [sp, #16]
            \\ ldp d12, d13, [sp, #32]
            \\ ldp d14, d15, [sp, #48]
            \\ ldp x19, x20, [sp, #64]
            \\ ldp x21, x22, [sp, #80]
            \\ ldp x23, x24, [sp, #96]
            \\ ldp x25, x26, [sp, #112]
            \\ ldp x27, x28, [sp, #128]
            \\ ldp x29, x30, [sp, #144]
            \\ ldr x9, [sp, #160]
            \\ add sp, sp, #176
            \\ br x9
        ),
        // The call has stored the address of the code already.
        .x86_64 => asm volatile (
            \\ pushq %%rbp
            \\ pushq %%rbx
            \\ pushq %%r12
            \\ pushq %%r13
            \\ pushq %%r14
            \\ pushq %%r15
            \\ movq %%rsp, (%%rdi)
            \\ movq %%rsi, %%rsp
            \\ popq %%r15
            \\ popq %%r14
            \\ popq %%r13
            \\ popq %%r12
            \\ popq %%rbx
            \\ popq %%rbp
            \\ retq
        ),
        else => comptime unreachable,
    }
}

comptime {
    // The code above has these numbers.
    if (builtin.cpu.arch == .aarch64) {
        assert(@sizeOf(Saved) == 176 and @offsetOf(Saved, "others") == 64);
        assert(@offsetOf(Saved, "frame_pointer") == 144 and @offsetOf(Saved, "code") == 160);
    } else {
        // A function gets a stack pointer that is 8 more than a multiple of 16, and
        // finds the address to which it returns there.
        assert(@offsetOf(Saved, "code") == 48 and @offsetOf(Saved, "link") == 56 and @sizeOf(Saved) == 72);
    }
}

fn run() callconv(.c) noreturn {
    // Nothing has called this. GDB would show the zero that is there as one more call. On
    // macOS the zero is enough.
    if (builtin.os.tag == .linux) switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (".cfi_undefined lr"),
        .x86_64 => asm volatile (".cfi_undefined %%rip"),
        else => comptime unreachable,
    };
    const g = current().?;
    g.function(g.argument);
    g.state = .ended;
    leave(g);
    unreachable;
}

/// Goes on at `to`, after it has stored in `from` where this code goes on.
fn switchTo(from: **Saved, to: *Saved, fiber: Fiber) void {
    const call: *const fn (from: **Saved, to: *Saved) callconv(.c) void = @ptrCast(&change);
    if (has_fibers) __tsan_switch_to_fiber(fiber, 0);
    call(from, to);
}

const testing = std.testing;

/// Adds to a sum in turns with others, with something in the stack and in registers.
const Adder = struct {
    amount: u64,
    rounds: u32,
    sum: *u64,

    fn add(argument: ?*anyopaque) void {
        const adder: *const Adder = @ptrCast(@alignCast(argument));
        testing.expect(current().?.stack.contains(@frameAddress())) catch unreachable;
        const fraction = @as(f64, @floatFromInt(adder.amount)) / 4;
        recurse(adder, adder.rounds, fraction);
    }

    fn recurse(adder: *const Adder, rounds: u32, fraction: f64) void {
        if (rounds == 0) return;
        var buffer: [3]u64 = @splat(adder.amount);
        std.mem.doNotOptimizeAway(&buffer);
        park();
        adder.sum.* += buffer[rounds % 3] + @as(u64, @intFromFloat(fraction * 4));
        recurse(adder, rounds - 1, fraction);
        // The frames are still there after all the others have run.
        adder.sum.* += buffer[0];
    }
};

test "goroutines keep what they have while others run" {
    var pool: stacks.Pool = .init(@import("../abi.zig").stack_size.min);
    defer pool.free.deinit(std.heap.page_allocator);
    var sum: u64 = 0;
    var expected: u64 = 0;
    var adders: [50]Adder = undefined;
    var goroutines: [adders.len]*Goroutine = undefined;
    for (0..3) |_| {
        for (&adders, &goroutines, 1..) |*adder, *g, i| {
            adder.* = .{ .amount = i * i, .rounds = @intCast(i % 7), .sum = &sum };
            expected += 3 * adder.amount * adder.rounds;
            g.* = .init(try pool.take(), i, &Adder.add, adder);
        }
        var left: usize = goroutines.len;
        while (left > 0) for (goroutines) |g| {
            if (g.state == .ended) continue;
            g.@"resume"();
            try testing.expectEqual(null, current());
            left -= @intFromBool(g.state == .ended);
        };
        for (goroutines) |g| {
            g.deinit();
            pool.give(g.stack);
        }
    }
    try testing.expectEqual(expected, sum);
    try testing.expectEqual(goroutines.len, pool.count);
}
