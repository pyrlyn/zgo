//! Signals: what they do to a program without package os/signal, as in stock Go, and those
//! that the package asks for. Also ends the program after a fault.

const std = @import("std");
const builtin = @import("builtin");
const goroutine = @import("sched/goroutine.zig");
const overflow = @import("sched/overflow.zig");
const scheduler = @import("sched/scheduler.zig");
const trace = @import("trace.zig");
const posix = std.posix;
const Atomic = std.atomic.Value;
const Registers = std.debug.cpu_context.Native;
const SIG = posix.SIG;

const is_linux = builtin.os.tag == .linux;

/// The signals are the numbers from 1 to this one.
const count = if (is_linux) 64 else 31;

/// A bit for each signal.
const Set = Atomic(u64);

fn bitOf(signal: SIG) u64 {
    return @as(u64, 1) << @intCast(@backingInt(signal) - 1);
}

/// The ones that the program wants to receive, and those that it ignores.
var wanted: Set = .init(0);
var ignored: Set = .init(0);
/// The ones for which `onSignal` is set.
var handled: u64 = 0;
/// The ones that the program had to ignore before the handler was set.
var inherited: u64 = 0;

// How the handler passes a signal to `zgo_receive_signal`.

/// Those that the handler has got.
var pending: Set = .init(0);
/// How many threads are about to add one.
var senders: Atomic(u32) = .init(0);
var receiver: Atomic(Receiver) = .init(.busy);

const Receiver = enum(u32) { busy, waits, has_more };

/// What a signal does if nobody receives it. It is a name of SIG or, for other signals, nothing.
const Effect = enum { nothing, ends, reports, of_system };

fn effectOf(signal: SIG) Effect {
    return switch (signal) {
        .HUP, .INT, .TERM => .ends,
        .QUIT, .ILL, .TRAP, .ABRT, .BUS, .FPE, .SEGV, .SYS => .reports,
        .KILL, .STOP, .TSTP, .CONT, .TTIN, .TTOU => .of_system,
        else => |other| switch (@backingInt(other)) {
            // EMT on macOS, and STKFLT on Linux.
            7 => .reports,
            16 => if (is_linux) .reports else .nothing,
            // libc has these for itself.
            32...34 => .of_system,
            else => .nothing,
        },
    };
}

/// Whether package os/signal can have those that no program has sent.
fn isForProgram(signal: SIG) bool {
    return switch (signal) {
        .KILL, .STOP => false,
        .QUIT, .ABRT, .TSTP, .CONT, .TTIN, .TTOU => true,
        else => switch (effectOf(signal)) {
            .ends, .nothing => true,
            .reports, .of_system => false,
        },
    };
}

fn textOf(signal: SIG) []const u8 {
    return switch (signal) {
        .QUIT => "SIGQUIT: quit",
        .ILL => "SIGILL: illegal instruction",
        .TRAP => "SIGTRAP: trace trap",
        .ABRT => "SIGABRT: abort",
        .BUS => "SIGBUS: bus error",
        .FPE => "SIGFPE: floating-point exception",
        .SEGV => "SIGSEGV: segmentation violation",
        .SYS => "SIGSYS: bad system call",
        else => if (is_linux) "SIGSTKFLT: stack fault" else "SIGEMT: emulate instruction executed",
    };
}

/// Before any goroutine runs.
pub fn start() void {
    for (1..count + 1) |number| {
        const signal: SIG = @fromBackingInt(@intCast(number));
        if (effectOf(signal) == .of_system) continue;
        handle(signal);
        // `nohup` and shells want this.
        if (!canStayIgnored(signal) or inherited & bitOf(signal) == 0) continue;
        set(signal, SIG.IGN);
        handled &= ~bitOf(signal);
        _ = ignored.fetchOr(bitOf(signal), .monotonic);
    }
}

fn canStayIgnored(signal: SIG) bool {
    return signal == .HUP or signal == .INT;
}

fn handle(signal: SIG) void {
    const action: posix.Sigaction = .{
        .handler = .{ .sigaction = onSignal },
        .mask = posix.sigfillset(),
        // The stacks of goroutines have no room for it.
        .flags = posix.SA.SIGINFO | posix.SA.ONSTACK | posix.SA.RESTART,
    };
    var before: posix.Sigaction = undefined;
    posix.sigaction(signal, &action, &before);
    handled |= bitOf(signal);
    if (before.handler.handler == SIG.IGN) inherited |= bitOf(signal) else inherited &= ~bitOf(signal);
}

fn set(signal: SIG, handler: ?posix.Sigaction.handler_fn) void {
    posix.sigaction(signal, &.{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 }, null);
}

fn unblock(signal: SIG) void {
    var signals = posix.sigemptyset();
    posix.sigaddset(&signals, signal);
    posix.sigprocmask(SIG.UNBLOCK, &signals, null);
}

/// Any thread can be in any code when this runs. So it uses no locks without a limit, and no
/// memory of the heap.
fn onSignal(signal: SIG, info: *const posix.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const errno = std.c._errno().*;
    defer std.c._errno().* = errno;
    // It is for profiles only, and there are none.
    if (signal == .PROF) return;
    const is_sent = isSent(info);
    if (!is_sent and (signal == .SEGV or signal == .BUS)) reportFault(signal, info, context);
    if ((is_sent or isForProgram(signal)) and send(signal)) return;
    if (is_sent and ignored.load(.monotonic) & bitOf(signal) != 0) return;
    switch (effectOf(signal)) {
        .nothing, .of_system => {},
        .ends => end(signal),
        .reports => report(signal, info, context),
    }
}

/// Whether it comes from a program, and not from the system.
fn isSent(info: *const posix.siginfo_t) bool {
    // `SI_USER`, and `SI_TKILL` of Linux. macOS has 0 for most, and not what its headers say.
    return info.code == 0 or info.code == if (is_linux) -6 else 0x10001;
}

/// Ends the program like the system does.
fn end(signal: SIG) noreturn {
    set(signal, SIG.DFL);
    unblock(signal);
    _ = std.c.raise(signal);
    // The first process of a container ignores it.
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(signal))));
}

fn addressOf(info: *const posix.siginfo_t) usize {
    return @intFromPtr(if (is_linux) info.fields.sigfault.addr else info.addr);
}

fn reportFault(signal: SIG, info: *const posix.siginfo_t, context: ?*anyopaque) noreturn {
    const address = addressOf(info);
    const registers = std.debug.cpu_context.fromPosixSignalContext(context).?;
    const g = goroutine.current() orelse report(signal, info, context);
    var buffer: [1024]u8 = undefined;
    if (g.stack.guards(address)) {
        overflow.print(std.debug.lockStderr(&buffer).terminal().writer, g, &registers) catch {};
        std.c._exit(2);
    }
    const pc = registers.getPc();
    // Code of C and the runtime. Nobody can know what state it was in, so it is no panic.
    if (trace.startOf(pc) == null) report(signal, info, context);
    const w = std.debug.lockStderr(&buffer).terminal().writer;
    // Go code compares pointers with nil before it uses them, so this one was bad.
    w.print("unexpected fault address 0x{x}\nfatal error: fault\n[signal {s} code=0x{x} addr=0x{x} pc=0x{x}]\n", .{
        address, textOf(signal), info.code, address, pc,
    }) catch {};
    trace.printFrom(w, pc + 1, null, registers.getFp()) catch {};
    w.flush() catch {};
    std.c._exit(2);
}

fn report(signal: SIG, info: *const posix.siginfo_t, context: ?*anyopaque) noreturn {
    var buffer: [1024]u8 = undefined;
    const w = std.debug.lockStderr(&buffer).terminal().writer;
    printReport(w, signal, info, &std.debug.cpu_context.fromPosixSignalContext(context).?) catch {};
    w.flush() catch {};
    std.c._exit(2);
}

fn printReport(w: *std.Io.Writer, signal: SIG, info: *const posix.siginfo_t, registers: *const Registers) std.Io.Writer.Error!void {
    const pc = registers.getPc();
    try w.print("{s}\nPC=0x{x} sigcode={d}", .{ textOf(signal), pc, info.code });
    if (signal == .SEGV or signal == .BUS) try w.print(" addr=0x{x}", .{addressOf(info)});
    try w.writeByte('\n');
    const current = goroutine.current();
    if (current != null) {
        const is_go = trace.startOf(pc) != null;
        if (!is_go) try w.writeAll("signal arrived in code that is not Go\n");
        // A function of C that calls no other need not have a frame.
        const return_address: ?usize = if (!is_go and builtin.cpu.arch == .aarch64) registers.x[30] else null;
        try trace.printFrom(w, pc + 1, return_address, registers.getFp());
    }
    try scheduler.printOthers(w, current);
}

/// Gives the signal to `zgo_receive_signal`, if the program wants it.
fn send(signal: SIG) bool {
    _ = senders.fetchAdd(1, .seq_cst);
    defer _ = senders.fetchSub(1, .seq_cst);
    if (wanted.load(.seq_cst) & bitOf(signal) == 0) return false;
    // The program gets it once if it comes again before that.
    if (pending.fetchOr(bitOf(signal), .seq_cst) & bitOf(signal) != 0) return true;
    while (true) switch (receiver.load(.seq_cst)) {
        .busy => if (receiver.cmpxchgStrong(.busy, .has_more, .seq_cst, .seq_cst) == null) return true,
        .has_more => return true,
        .waits => if (receiver.cmpxchgStrong(.waits, .busy, .seq_cst, .seq_cst) == null) {
            io.futexWake(Receiver, &receiver.raw, 1);
            return true;
        },
    };
}

/// Only for the futex, which a handler can use.
const io = std.Io.Threaded.global_single_threaded.io();

// Package os/signal calls these with a lock, except for the first one and the last two.

/// Only one goroutine waits here. It needs a thread, so that the handler needs no scheduler.
export fn zgo_receive_signal() callconv(.c) i64 {
    const next = struct {
        var signals: u64 = 0;
    };
    while (next.signals == 0) {
        if (receiver.cmpxchgStrong(.busy, .waits, .seq_cst, .seq_cst) == null) {
            scheduler.beginWaitingCall();
            while (receiver.load(.seq_cst) == .waits) io.futexWaitUncancelable(Receiver, &receiver.raw, .waits);
            scheduler.endCall();
        } else receiver.store(.busy, .seq_cst);
        next.signals = pending.swap(0, .seq_cst);
    }
    defer next.signals &= next.signals - 1;
    return @as(i64, @ctz(next.signals)) + 1;
}

fn signalOf(number: i64) ?SIG {
    return if (number >= 1 and number <= count) @fromBackingInt(@intCast(number)) else null;
}

export fn zgo_enable_signal(number: i64) callconv(.c) void {
    const signal = signalOf(number) orelse return;
    _ = wanted.fetchOr(bitOf(signal), .seq_cst);
    _ = ignored.fetchAnd(~bitOf(signal), .monotonic);
    if (!isForProgram(signal)) return;
    // The one that has started the program can have blocked it.
    unblock(signal);
    if (handled & bitOf(signal) == 0) handle(signal);
}

export fn zgo_disable_signal(number: i64) callconv(.c) void {
    const signal = signalOf(number) orelse return;
    if (canStayIgnored(signal) and inherited & bitOf(signal) != 0) {
        set(signal, SIG.IGN);
        handled &= ~bitOf(signal);
    }
    _ = wanted.fetchAnd(~bitOf(signal), .seq_cst);
}

export fn zgo_ignore_signal(number: i64) callconv(.c) void {
    const signal = signalOf(number) orelse return;
    if (isForProgram(signal)) {
        set(signal, SIG.IGN);
        handled &= ~bitOf(signal);
    }
    _ = wanted.fetchAnd(~bitOf(signal), .seq_cst);
    _ = ignored.fetchOr(bitOf(signal), .monotonic);
}

export fn zgo_is_signal_ignored(number: i64) callconv(.c) i64 {
    const signal = signalOf(number) orelse return 0;
    return @intFromBool(ignored.load(.monotonic) & bitOf(signal) != 0);
}

/// After this, `zgo_receive_signal` has returned all signals from before.
export fn zgo_wait_for_signals() callconv(.c) void {
    while (senders.load(.seq_cst) != 0) scheduler.yield();
    while (receiver.load(.seq_cst) != .waits) scheduler.yield();
}

/// For package os, when nobody reads the standard output any more.
export fn zgo_end_by_pipe() callconv(.c) void {
    if (ignored.load(.monotonic) & bitOf(.PIPE) == 0 and !send(.PIPE)) end(.PIPE);
}
