//! Runs goroutines on threads. docs/goroutines.md#Scheduler describes it.

const std = @import("std");
const goroutine = @import("goroutine.zig");
const heap = @import("../alloc/heap.zig");
const memory = @import("../memory.zig");
const netpoll = @import("../netpoll/netpoll.zig");
const overflow = @import("overflow.zig");
const queue = @import("queue.zig");
const stacks = @import("stack.zig");
const timer = @import("../timer/timer.zig");
const timers = @import("../timer/queue.zig");
const trace = @import("../trace.zig");
const Goroutine = goroutine.Goroutine;
const Objects = @import("../rc/objects.zig").Objects;
const Atomic = std.atomic.Value;
const assert = std.debug.assert;

/// More would only need memory. Programs can ask for more.
const max_processors = 1 << 10;

/// So long a goroutine can run while others wait, and twice as long at most.
const time_slice = 10 * std.time.ns_per_ms;

/// So often the monitor looks at first. It looks less often when it finds nothing to do.
const shortest_look = 20 * std.time.ns_per_us;

/// What a thread needs to run goroutines. At most GOMAXPROCS of them have a thread.
const Processor = struct {
    /// Only the thread that has the processor allocates and frees with it.
    objects: Objects = .{},
    queue: queue.Queue = .{},
    timers: timers.Queue = .{},
    /// Runs before those in the queue. It is the one that got ready last, as it probably
    /// needs what the current one has just made.
    next: Atomic(?*Goroutine) = .init(null),
    /// How often the queue had its turn. Two goroutines that wake each other share one.
    turns: Atomic(u32) = .init(0),
    is_running: Atomic(bool) = .init(false),
    /// Whether its goroutine has to let the others run.
    is_late: Atomic(bool) = .init(false),
    /// The thread, while its goroutine is in a call that can take long. Others can take the
    /// processor then: it belongs to the one that replaces this with null.
    caller: Atomic(?*Thread) = .init(null),
    /// How many of these calls there were.
    calls: Atomic(u32) = .init(0),
    next_idle: ?*Processor = null,

    /// Only for its thread.
    fn take(p: *Processor) ?*Goroutine {
        const is_late = p.is_late.load(.monotonic);
        p.setLate(false);
        p.timers.runDue();
        // Some can have no thread that looks at them.
        if (is_late) runAllDue();
        if (p.next.load(.monotonic) != null) if (p.next.swap(null, .acquire)) |g| {
            if (!is_late) return g;
            p.add(g);
        };
        const turn = p.turns.load(.monotonic) +% 1;
        p.turns.store(turn, .monotonic);
        // Else goroutines that only wake each other could keep the others waiting.
        if (turn % 61 == 0) {
            runAllDue();
            if (takeReady(null)) |g| return g;
        }
        return p.queue.pop() orelse takeReady(p);
    }

    /// Only for its thread.
    fn add(p: *Processor, g: *Goroutine) void {
        while (!p.queue.push(g)) {
            lock();
            defer unlock();
            for (0..queue.Queue.capacity / 2) |_| ready.push(p.queue.pop() orelse break);
        }
    }

    fn setLate(p: *Processor, is_late: bool) void {
        if (p.is_late.load(.monotonic) == is_late or p.is_late.swap(is_late, .monotonic) == is_late) return;
        _ = if (is_late) zgo_late_processors.fetchAdd(1, .monotonic) else zgo_late_processors.fetchSub(1, .monotonic);
    }

    /// Takes it from a thread that is in a call, and lets another one go on with it.
    fn takeFromCall(p: *Processor) bool {
        const t = p.caller.load(.monotonic) orelse return false;
        {
            lock();
            defer unlock();
            if (p.caller.cmpxchgStrong(t, null, .acquire, .monotonic) != null) return false;
            threads_in_calls += 1;
        }
        p.is_running.store(false, .monotonic);
        startWith(p, false);
        return true;
    }

    fn isEmpty(p: *const Processor) bool {
        return p.next.load(.seq_cst) == null and p.queue.isEmpty();
    }
};

pub const Thread = struct {
    processor: ?*Processor,
    /// The goroutine that only this thread can run, and it runs no other. That goroutine
    /// has changed it, or it has ended.
    locked: ?*Goroutine = null,
    /// From the thread that has found the locked goroutine.
    handed: ?*Processor = null,
    /// Whether it looks for work of other processors. `spinning` counts it.
    is_spinning: bool,
    next_idle: ?*Thread = null,
    random: std.Random.Xoroshiro128,
    sleep: Sleep = .{},
    signal_stack: overflow.SignalStack align(16) = undefined,
    /// Whether the goroutine that it has run last has ended.
    has_ended: bool = false,
    is_first: bool = false,

    fn create(p: *Processor, is_spinning: bool) *Thread {
        const t = std.heap.page_allocator.create(Thread) catch memory.outOfMemory();
        t.* = .{ .processor = p, .is_spinning = is_spinning, .random = .init(@intFromPtr(t)) };
        return t;
    }

    fn run(t: *Thread) void {
        overflow.useStack(&t.signal_stack);
        own = t;
        memory.use(&t.processor.?.objects);
        while (true) {
            const g = t.find();
            if (t.is_spinning) {
                t.stopSpinning();
                // There can be work for more than this thread.
                wake();
            }
            if (g.thread) |other| if (other != t) {
                // Which has no processor, as it waits for this.
                const p = t.processor.?;
                t.processor = null;
                other.handed = p;
                other.sleep.post();
                t.waitIdle();
                continue;
            };
            t.execute(g);
            while (t.locked) |locked| {
                const has_ended = t.has_ended;
                if (t.processor) |p| {
                    t.processor = null;
                    startWith(p, false);
                }
                // Stock Go does the same: the goroutine can have changed its thread.
                if (has_ended) return t.end();
                t.sleep.wait();
                t.processor = t.handed.?;
                memory.use(&t.processor.?.objects);
                t.execute(locked);
            }
            // Another thread took it during a call.
            if (t.processor == null) t.waitIdle();
        }
    }

    fn end(t: *Thread) void {
        // The first thread is the one of the process.
        if (t.is_first) while (true) t.sleep.wait();
        overflow.leaveStack();
        std.heap.page_allocator.destroy(t);
    }

    /// Runs the goroutine until it stops. The thread can have another processor then, or none.
    fn execute(t: *Thread, g: *Goroutine) void {
        t.processor.?.is_running.store(true, .monotonic);
        g.@"resume"();
        if (t.processor) |p| p.is_running.store(false, .monotonic);
        // Another thread can run the goroutine after this.
        t.has_ended = g.state == .ended;
        if (t.has_ended) remove(g) else g.unlock.?(g.unlock_argument);
    }

    /// Waits until there is a goroutine to run.
    fn find(t: *Thread) *Goroutine {
        while (true) {
            const p = t.processor.?;
            if (busy.load(.monotonic) > limit.load(.monotonic) and t.leave()) continue;
            if (p.take()) |g| return g;
            // Half of the threads at work are enough to look for more.
            if (t.is_spinning or 2 * spinning.load(.monotonic) < busy.load(.monotonic)) {
                t.startSpinning();
                if (t.steal()) |g| return g;
            }
            // Nothing else has to be done now.
            if (p.objects.doSome()) continue;
            p.objects.cache.collect();
            t.rest();
        }
    }

    fn steal(t: *Thread) ?*Goroutine {
        const p = t.processor.?;
        const processors = allProcessors();
        const rounds = 4;
        for (1..rounds + 1) |round| {
            const first = t.random.random().uintLessThan(usize, processors.len);
            for (0..processors.len) |i| {
                const other = processors[(first + i) % processors.len];
                if (other == p) continue;
                if (other.queue.steal(&p.queue)) |g| return g;
                other.timers.runDue();
                if (!p.isEmpty()) return p.take();
                // Its own thread probably runs this one in a moment.
                if (round < rounds or other.next.load(.monotonic) == null) continue;
                if (other.next.swap(null, .acquire)) |g| return g;
            }
        }
        return null;
    }

    /// Gives the processor away, as there is nothing to do, and waits until there is.
    fn rest(t: *Thread) void {
        {
            lock();
            defer unlock();
            if (ready.len.raw > 0) return;
            t.giveBack();
            checkDeadlock();
        }
        // While a thread looks for work, `wake` does not start others. So this one has to
        // look again at what got ready until now.
        t.stopSpinning();
        if (hasWork()) if (startSpinningOnce()) {
            lock();
            defer unlock();
            if (takeIdle()) |p| {
                t.is_spinning = true;
                t.processor = p;
                return memory.use(&p.objects);
            }
            stopSpinningOnce();
        };
        // The same is true for `expect`.
        if (isExpecting() and !has_collector.swap(true, .seq_cst)) t.collect() else t.waitIdle();
    }

    /// Waits for the next timer and for files, and after that until it gets a processor.
    fn collect(t: *Thread) void {
        while (true) {
            // `expect` interrupts the thread until it has seen the time.
            collects_until.store(timers.never, .seq_cst);
            const until = nextTimer();
            collects_until.store(until, .seq_cst);
            const expected = waitingTime(until);
            var list = if (expected == 0) queue.List{} else netpoll.collect(expected);

            lock();
            if (list.first == null and waitingTime(nextTimer()) != 0) {
                checkDeadlockAlone();
                unlock();
                continue;
            }
            has_collector.store(false, .seq_cst);
            const idle = takeIdle();
            // The others are at work and find these, and what is due.
            if (idle == null) while (list.pop()) |g| ready.push(g);
            unlock();
            const p = idle orelse return t.waitIdle();
            t.processor = p;
            memory.use(&p.objects);
            while (list.pop()) |g| p.add(g);
            // Then it wakes another one, which collects.
            return t.startSpinning();
        }
    }

    /// Gives the processor away because GOMAXPROCS is less now, and waits until there is
    /// one for it. False if others have done so.
    fn leave(t: *Thread) bool {
        while (t.processor.?.objects.doSome()) {}
        {
            lock();
            defer unlock();
            if (busy.raw <= limit.raw) return false;
            const p = t.processor.?;
            // The other threads look there before they wait.
            if (p.next.swap(null, .acquire)) |g| ready.push(g);
            while (p.queue.pop()) |g| ready.push(g);
            p.setLate(false);
            t.giveBack();
        }
        t.stopSpinning();
        t.waitIdle();
        return true;
    }

    /// With the lock.
    fn giveBack(t: *Thread) void {
        const p = t.processor.?;
        t.processor = null;
        p.next_idle = idle_processors;
        idle_processors = p;
        _ = busy.fetchSub(1, .seq_cst);
    }

    /// Waits until it gets a processor.
    fn waitIdle(t: *Thread) void {
        lock();
        t.next_idle = idle_threads;
        idle_threads = t;
        unlock();
        t.sleep.wait();
        memory.use(&t.processor.?.objects);
    }

    fn startSpinning(t: *Thread) void {
        if (t.is_spinning) return;
        t.is_spinning = true;
        _ = spinning.fetchAdd(1, .seq_cst);
    }

    fn stopSpinning(t: *Thread) void {
        if (!t.is_spinning) return;
        t.is_spinning = false;
        stopSpinningOnce();
    }
};

/// Where a thread waits. If `post` comes first, `wait` returns at once.
const Sleep = struct {
    mutex: std.c.pthread_mutex_t = .{},
    condition: std.c.pthread_cond_t = .{},
    is_posted: bool = false,

    fn wait(s: *Sleep) void {
        lockMutex(&s.mutex);
        while (!s.is_posted) assert(std.c.pthread_cond_wait(&s.condition, &s.mutex) == .SUCCESS);
        s.is_posted = false;
        unlockMutex(&s.mutex);
    }

    fn post(s: *Sleep) void {
        lockMutex(&s.mutex);
        s.is_posted = true;
        assert(std.c.pthread_cond_signal(&s.condition) == .SUCCESS);
        unlockMutex(&s.mutex);
    }
};

pub fn lockMutex(m: *std.c.pthread_mutex_t) void {
    assert(std.c.pthread_mutex_lock(m) == .SUCCESS);
}

pub fn unlockMutex(m: *std.c.pthread_mutex_t) void {
    assert(std.c.pthread_mutex_unlock(m) == .SUCCESS);
}

threadlocal var own: *Thread = undefined;

/// The thread that runs the caller. It is not inlined for the same reason as
/// `goroutine.current`.
noinline fn ownThread() *Thread {
    return own;
}

/// They stay when GOMAXPROCS gets less. `created` of them exist.
var all_processors: [max_processors]*Processor = undefined;
var created: Atomic(usize) = .init(0);

fn allProcessors() []const *Processor {
    // `nextTimer` relies on the order.
    return all_processors[0..created.load(.seq_cst)];
}

/// Of the processor that runs the caller.
pub fn ownTimers() *timers.Queue {
    return &ownThread().processor.?.timers;
}

/// When the first timer of all processors is due.
fn nextTimer() i64 {
    var next: i64 = timers.never;
    for (allProcessors()) |p| next = @min(next, p.timers.next.load(.seq_cst));
    return next;
}

/// The thread has a processor.
fn runAllDue() void {
    for (allProcessors()) |p| p.timers.runDue();
}

var mutex: std.c.pthread_mutex_t = .{};

fn lock() void {
    lockMutex(&mutex);
}

fn unlock() void {
    unlockMutex(&mutex);
}

// These need the lock.

/// Goroutines that are not in the queue of a processor.
var ready: queue.List = .{};
var idle_processors: ?*Processor = null;
var idle_threads: ?*Thread = null;
/// Of all that have not ended.
var newest: ?*Goroutine = null;
var last_id: u64 = 0;
var pool: stacks.Pool = undefined;

/// How many threads are in a call and have lost their processor.
var threads_in_calls: usize = 0;

/// What GOMAXPROCS returns.
var wanted: usize = 0;

/// How many processors have a thread, and how many can. They only change with the lock.
var busy: Atomic(usize) = .init(0);
var limit: Atomic(usize) = .init(0);
/// How many goroutines have not ended.
var count: Atomic(i64) = .init(0);
var has_monitor: Atomic(bool) = .init(false);
/// How many threads look for work.
var spinning: Atomic(usize) = .init(0);
/// Whether a thread waits for time and files. It changes with the lock if it gets false.
var has_collector: Atomic(bool) = .init(false);
/// Until when it does.
var collects_until: Atomic(i64) = .init(0);
/// How many goroutines have to let others run. Compiled code looks at it in each loop.
export var zgo_late_processors: Atomic(u32) = .init(0);

/// Whether this thread is the only one that spins now.
fn startSpinningOnce() bool {
    return spinning.cmpxchgStrong(0, 1, .seq_cst, .monotonic) == null;
}

fn stopSpinningOnce() void {
    assert(spinning.fetchSub(1, .seq_cst) > 0);
}

fn hasWork() bool {
    if (ready.len.load(.seq_cst) > 0) return true;
    return for (allProcessors()) |p| {
        if (!p.isEmpty()) break true;
    } else false;
}

/// Whether something else than a goroutine can wake one.
fn isExpecting() bool {
    return nextTimer() != timers.never or netpoll.waiters.load(.seq_cst) > 0;
}

/// Nanoseconds until then, or less than 0 if that never comes.
fn waitingTime(until: i64) i64 {
    return if (until == timers.never) -1 else @max(until - timers.now(), 0);
}

/// For when the first timer is due earlier than before. Lets a thread wait for it if none does.
pub fn expect(when: i64) void {
    if (!has_collector.load(.seq_cst)) wake() else if (collects_until.load(.seq_cst) > when) netpoll.interrupt();
}

var watch_mutex: std.c.pthread_mutex_t = .{};
var is_watching: Atomic(bool) = .init(false);

/// Before a goroutine waits for time or a file.
pub fn watch() void {
    if (is_watching.load(.acquire)) return;
    lockMutex(&watch_mutex);
    defer unlockMutex(&watch_mutex);
    if (is_watching.raw) return;
    netpoll.start();
    startMonitor();
    is_watching.store(true, .release);
}

/// With the lock.
fn takeIdle() ?*Processor {
    if (busy.raw >= limit.raw) return null;
    _ = busy.fetchAdd(1, .seq_cst);
    if (idle_processors) |p| {
        idle_processors = p.next_idle;
        return p;
    }
    const p = std.heap.page_allocator.create(Processor) catch memory.outOfMemory();
    p.* = .{ .objects = .{ .budget = memory.budget } };
    all_processors[created.raw] = p;
    _ = created.fetchAdd(1, .seq_cst);
    return p;
}

/// A goroutine that is not in the queue of a processor. `to` gets its part of the others, and
/// has none yet.
fn takeReady(to: ?*Processor) ?*Goroutine {
    if (ready.len.load(.monotonic) == 0) return null;
    lock();
    defer unlock();
    const g = ready.pop() orelse return null;
    if (to) |p| for (0..@min(ready.len.raw / limit.raw, queue.Queue.capacity / 2)) |_| {
        assert(p.queue.push(ready.pop().?));
    };
    return g;
}

/// Lets a thread look for work if none does and a processor has nothing to do.
fn wake() void {
    if (busy.load(.seq_cst) >= limit.load(.monotonic) or spinning.load(.seq_cst) > 0 or !startSpinningOnce()) return;
    lock();
    const idle = takeIdle();
    unlock();
    startWith(idle orelse return stopSpinningOnce(), true);
}

/// Lets another thread go on with the processor.
fn startWith(p: *Processor, is_spinning: bool) void {
    lock();
    const waiting = idle_threads;
    if (waiting) |t| idle_threads = t.next_idle;
    unlock();
    const t = waiting orelse return startThread(Thread.run, .{Thread.create(p, is_spinning)});
    t.processor = p;
    t.is_spinning = is_spinning;
    t.sleep.post();
}

fn startThread(comptime function: anytype, args: anytype) void {
    // Goroutines have their own stacks.
    const thread = std.Thread.spawn(.{ .stack_size = 256 << 10 }, function, args) catch |e| {
        std.debug.print("fatal error: runtime: cannot start a thread: {t}\n", .{e});
        std.process.exit(2);
    };
    thread.detach();
}

/// A program with one goroutine that waits for nothing outside needs none.
fn startMonitor() void {
    if (!has_monitor.load(.monotonic) and !has_monitor.swap(true, .monotonic)) startThread(monitor, .{});
}

/// Finds goroutines that run for too long, memory that nothing uses, and what is due while all
/// threads are at work.
fn monitor() void {
    var seen: [max_processors]u32 = @splat(0);
    var ticks: u32 = 1;
    var calls: Calls = .{};
    var time_to_look = timers.now() + time_slice;
    while (true) : (ticks +%= 1) {
        while (true) {
            sleepFor(@min(calls.delay, @as(u32, @intCast(@max(time_to_look - timers.now(), 1)))));
            const now = timers.now();
            const is_slice = now >= time_to_look;
            calls.look(is_slice);
            if (!is_slice) continue;
            time_to_look = now + time_slice;
            break;
        }
        if (ticks % 100 == 0) freeUnused();
        collectOnce();
        const is_due = nextTimer() <= timers.now();
        const processors = allProcessors();
        for (processors, seen[0..processors.len]) |p, *turns| {
            const now = p.turns.load(.monotonic);
            const has_others = !p.isEmpty() or ready.len.load(.monotonic) > 0 or is_due;
            p.setLate(has_others and now == turns.* and p.is_running.load(.monotonic));
            turns.* = now;
        }
    }
}

/// Finds processors whose threads are in calls that take long.
const Calls = struct {
    seen: [max_processors]u32 = @splat(0),
    delay: u32 = shortest_look,
    /// How often in a row it has found none.
    misses: u32 = 0,

    fn look(calls: *Calls, is_slice: bool) void {
        // Without work, a processor can stay for the rest of the time slice.
        const is_needed = is_slice or hasWork();
        const processors = allProcessors();
        var has_taken = false;
        for (processors, calls.seen[0..processors.len]) |p, *seen| {
            if (p.caller.load(.monotonic) == null) continue;
            const now = p.calls.load(.monotonic);
            if (now == seen.* and is_needed and p.takeFromCall()) has_taken = true;
            seen.* = now;
        }
        calls.misses = if (has_taken) 0 else calls.misses +| 1;
        if (has_taken) calls.delay = shortest_look;
        if (calls.misses > 50) calls.delay = @min(2 * calls.delay, time_slice);
    }
};

/// Lets the goroutines go on whose files are ready. A thread without work does so at once, but
/// there can be none.
fn collectOnce() void {
    if (!isExpecting() or has_collector.swap(true, .seq_cst)) return;
    // Who adds an earlier timer does not have to interrupt this.
    collects_until.store(0, .seq_cst);
    var list = netpoll.collect(0);
    lock();
    while (list.pop()) |g| ready.push(g);
    has_collector.store(false, .seq_cst);
    checkDeadlockAlone();
    unlock();
    wake();
}

/// The heap does the same by itself, but only for a processor that allocates or frees.
fn freeUnused() void {
    {
        lock();
        defer unlock();
        var next = idle_processors;
        while (next) |p| : (next = p.next_idle) p.objects.cache.collect();
    }
    heap.trim();
}

fn sleepFor(nanoseconds: u32) void {
    // A signal can end it early, which does not matter.
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = nanoseconds }, null);
}

pub const Options = struct {
    /// GOMAXPROCS.
    processors: usize,
    /// Of each goroutine, and of the first one.
    stack_size: usize,
    first_stack_size: usize,
};

/// Runs the function in the first goroutine, and others that it starts. It has to end the
/// program.
pub fn start(options: Options, function: *const fn (argument: ?*anyopaque) void, argument: ?*anyopaque) noreturn {
    wanted = options.processors;
    limit = .init(@min(wanted, max_processors));
    const t = Thread.create(takeIdle().?, false);
    t.is_first = true;
    pool = .init(options.first_stack_size);
    const g = add(function, argument, 0);
    pool = .init(options.stack_size);
    // Functions `init` run in the thread of the process.
    t.locked = g;
    g.thread = t;
    g.is_pinned = true;
    t.processor.?.next = .init(g);
    t.run();
    unreachable;
}

/// Starts a goroutine that calls the function. `created_at` is the address after the `go`
/// statement.
pub fn spawn(function: *const fn (argument: ?*anyopaque) void, argument: ?*anyopaque, created_at: usize) void {
    makeReady(add(function, argument, created_at));
    startMonitor();
}

fn add(function: *const fn (argument: ?*anyopaque) void, argument: ?*anyopaque, created_at: usize) *Goroutine {
    const parent = goroutine.current();
    lock();
    defer unlock();
    const stack = pool.take() catch |e| switch (e) {
        error.OutOfMemory => memory.outOfMemory(),
        error.TooManyMappings => {
            std.debug.print("fatal error: runtime: no stack for goroutine {d}: the system allows no more mappings (vm.max_map_count)\n", .{last_id + 1});
            std.process.exit(2);
        },
    };
    last_id += 1;
    const g: *Goroutine = .init(stack, last_id, function, argument);
    if (parent) |p| g.parent = p.id;
    g.created_at = created_at;
    g.older = newest;
    if (newest) |older| older.newer = g;
    newest = g;
    _ = count.fetchAdd(1, .monotonic);
    return g;
}

fn remove(g: *Goroutine) void {
    const stack = g.stack;
    lock();
    defer unlock();
    if (g.older) |older| older.newer = g.newer;
    if (g.newer) |newer| newer.older = g.older else newest = g.older;
    g.deinit();
    pool.give(stack);
    _ = count.fetchSub(1, .monotonic);
}

/// Lets a goroutine go on after `park`. Each `park` needs one call.
pub fn makeReady(g: *Goroutine) void {
    const p = ownThread().processor.?;
    if (p.next.swap(g, .seq_cst)) |before| p.add(before);
    wake();
}

/// Stops the current goroutine until `makeReady`. The thread calls `unlock_it` when the
/// goroutine is parked, and others must not find the goroutine before that.
pub fn park(reason: Goroutine.Reason, unlock_it: *const fn (argument: ?*anyopaque) void, argument: ?*anyopaque) void {
    const g = goroutine.current().?;
    g.reason = reason;
    g.unlock = unlock_it;
    g.unlock_argument = argument;
    goroutine.park();
}

/// Before a call that can take long, such as one of the system. The goroutine stays in this
/// thread, but others can take the processor. So until `endCall` the thread may not use anything
/// that belongs to it: no objects, no channels, and no other goroutines.
pub fn beginCall() void {
    startMonitor();
    const t = ownThread();
    const p = t.processor.?;
    p.calls.store(p.calls.load(.monotonic) +% 1, .monotonic);
    p.caller.store(t, .release);
}

/// The same for a call that waits. Another thread goes on at once.
pub fn beginWaitingCall() void {
    beginCall();
    _ = ownThread().processor.?.takeFromCall();
}

/// Goes on with the same processor, with another one, or when it is the turn of the goroutine.
pub fn endCall() void {
    const t = ownThread();
    // Who takes the processor cannot tell the thread.
    if (t.processor.?.caller.cmpxchgStrong(t, null, .acquire, .monotonic) == null) return;
    t.processor = null;
    lock();
    const idle = takeIdle();
    if (idle != null) threads_in_calls -= 1;
    unlock();
    const p = idle orelse return park(.runnable, &addAfterCall, goroutine.current());
    t.processor = p;
    p.is_running.store(true, .monotonic);
    memory.use(&p.objects);
}

/// The thread has no processor.
fn addAfterCall(g: ?*anyopaque) void {
    {
        lock();
        defer unlock();
        threads_in_calls -= 1;
        ready.push(@ptrCast(@alignCast(g)));
    }
    wake();
}

/// Lets others run first.
pub fn yield() void {
    park(.runnable, &addReady, goroutine.current());
}

fn addReady(g: ?*anyopaque) void {
    lock();
    defer unlock();
    ready.push(@ptrCast(@alignCast(g)));
}

/// How many objects are left when nothing is to be released any more. Null if there are other
/// goroutines, which can use objects. Only for the end of the program.
pub fn finishObjects() ?i64 {
    // Those that end now are not gone yet.
    for (0..1000) |_| {
        if (busy.load(.seq_cst) == 1) break;
        sleepFor(std.time.ns_per_ms);
    } else return null;
    lock();
    defer unlock();
    if (newest.?.older != null) return null;
    for (allProcessors()) |p| timer.forget(&p.timers);
    var left: i64 = 0;
    for (allProcessors()) |p| p.objects.finish();
    for (allProcessors()) |p| left += p.objects.live;
    return left;
}

/// With the lock, after a thread has given its processor away.
fn checkDeadlock() void {
    if (busy.raw > 0 or threads_in_calls > 0 or isExpecting()) return;
    // It can have found a goroutine that nobody else knows, or the last timer was stopped.
    if (has_collector.load(.seq_cst)) return netpoll.interrupt();
    reportDeadlock();
}

/// With the lock, for the thread that collects and has found nothing.
fn checkDeadlockAlone() void {
    if (busy.raw == 0 and threads_in_calls == 0 and ready.len.raw == 0 and !isExpecting()) reportDeadlock();
}

/// Keeps the lock, so that nothing changes any more.
fn reportDeadlock() noreturn {
    var buffer: [1024]u8 = undefined;
    const stderr = std.debug.lockStderr(&buffer);
    printDeadlock(stderr.terminal().writer) catch {};
    std.process.exit(2);
}

fn printDeadlock(w: *std.Io.Writer) std.Io.Writer.Error!void {
    var oldest = newest.?;
    while (oldest.older) |older| oldest = older;
    var next: ?*Goroutine = oldest;
    if (main_has_ended.load(.monotonic)) next = oldest.newer;
    try w.writeAll(if (next == null)
        "fatal error: no goroutines (main called runtime.Goexit) - deadlock!\n"
    else
        "fatal error: all goroutines are asleep - deadlock!\n");
    while (next) |g| : (next = g.newer) try trace.printParked(w, g);
    try w.flush();
}

/// For a handler of a signal, after which the program ends. The thread can have the lock.
pub fn printOthers(w: *std.Io.Writer, current: ?*const Goroutine) std.Io.Writer.Error!void {
    for (0..100) |_| {
        if (std.c.pthread_mutex_trylock(&mutex) == .SUCCESS) break;
        sleepFor(std.time.ns_per_ms);
    } else return w.writeAll("\nThe other goroutines are not known.\n");
    // Nobody resumes the threads that need the lock now, and the others may go on.
    var next = newest;
    while (next) |g| : (next = g.older) {
        if (g == current) continue;
        if (g.state == .parked) try trace.printParked(w, g) else try trace.printElsewhere(w, g);
    }
}

/// Whether another thread runs Go code, as far as this one knows.
pub fn areOthersRunning() bool {
    return busy.load(.monotonic) > 1;
}

/// A random number less than `below`.
pub fn randomBelow(below: u32) u32 {
    return ownThread().random.random().uintLessThan(u32, below);
}

/// The goroutine of `main` can use any thread from now on, unless it has locked one.
pub export fn zgo_end_init() callconv(.c) void {
    const g = goroutine.current().?;
    g.is_pinned = false;
    if (g.locks == 0) releaseThread(g);
}

fn releaseThread(g: *Goroutine) void {
    g.thread = null;
    ownThread().locked = null;
}

// Package runtime calls the following functions.

export fn zgo_lock_thread() callconv(.c) void {
    const g = goroutine.current().?;
    const t = ownThread();
    g.locks += 1;
    g.thread = t;
    t.locked = g;
}

export fn zgo_unlock_thread() callconv(.c) void {
    const g = goroutine.current().?;
    if (g.locks == 0) return;
    g.locks -= 1;
    if (g.locks == 0 and !g.is_pinned) releaseThread(g);
}

export fn zgo_goroutine_count() callconv(.c) i64 {
    return count.load(.monotonic);
}

/// Returns the number before. Less than 1 changes nothing.
pub export fn zgo_set_processors(n: i64) callconv(.c) i64 {
    lock();
    const before = wanted;
    if (n > 0) {
        wanted = @intCast(n);
        limit.store(@min(wanted, max_processors), .seq_cst);
    }
    unlock();
    if (n > before) wake();
    // Then no more than that many run when this returns.
    while (busy.load(.monotonic) > limit.load(.monotonic)) {
        for (allProcessors()) |p| {
            if (p.takeFromCall()) continue;
            if (p.is_running.load(.monotonic)) p.setLate(true);
        }
        yield();
    }
    return @intCast(before);
}

export fn zgo_begin_call() callconv(.c) void {
    beginCall();
}

export fn zgo_end_call() callconv(.c) void {
    endCall();
}

export fn zgo_gosched() callconv(.c) void {
    yield();
}

// Generated code calls the following functions.

/// Starts a goroutine that calls the code of a record and gives the record to it.
export fn zgo_go(record: *const Record) callconv(.c) void {
    spawn(&Record.run, @constCast(record), @returnAddress());
}

const Record = extern struct {
    code: *const fn (record: *const Record) callconv(.c) void,

    fn run(argument: ?*anyopaque) void {
        const record: *const Record = @ptrCast(@alignCast(argument));
        record.code(record);
    }
};

/// For when `zgo_late_processors` is not 0.
export fn zgo_yield() callconv(.c) void {
    // A timer calls functions on the thread's own stack.
    if (ownThread().processor.?.is_late.load(.monotonic) and goroutine.current() != null) yield();
}

/// A `select` without cases.
export fn zgo_block() callconv(.c) noreturn {
    block(.select_without_cases);
}

/// Parks the current goroutine for ever.
pub fn block(reason: Goroutine.Reason) noreturn {
    park(reason, &keepParked, null);
    unreachable;
}

fn keepParked(_: ?*anyopaque) void {}

/// Whether the goroutine of `main` has ended although the program goes on.
var main_has_ended: std.atomic.Value(bool) = .init(false);

/// Ends the goroutine of `main` without the program. It keeps its stack.
pub fn endMain() noreturn {
    main_has_ended.store(true, .monotonic);
    _ = count.fetchSub(1, .monotonic);
    block(.runnable);
}
