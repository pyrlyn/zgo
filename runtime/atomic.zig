//! References in memory that several threads change at the same time, for package sync/atomic.
//!
//! A thread that has loaded such a reference has to count it before another one replaces it
//! and releases the object. So both do that with a lock, which is chosen by the address of
//! the reference.

const std = @import("std");
const chan = @import("chan/chan.zig");
const memory = @import("memory.zig");

const Lock = struct { mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked };
var locks: [256]Lock = @splat(.{});

fn lock(address: *usize) *std.atomic.Mutex {
    const mutex = &locks[(@intFromPtr(address) >> 3) *% 0x9e3779b97f4a7c15 >> 56].mutex;
    chan.lockSpinning(mutex);
    return mutex;
}

export fn zgo_atomic_load(address: *usize) callconv(.c) usize {
    const mutex = lock(address);
    defer mutex.unlock();
    // A program can also read the memory without this function, such as `atomic.Value`.
    const value = @atomicLoad(usize, address, .seq_cst);
    memory.retain(value);
    return value;
}

/// The result has the reference that was there.
export fn zgo_atomic_swap(address: *usize, new: usize) callconv(.c) usize {
    memory.retain(new);
    const mutex = lock(address);
    defer mutex.unlock();
    return @atomicRmw(usize, address, .Xchg, new, .seq_cst);
}

export fn zgo_atomic_store(address: *usize, new: usize) callconv(.c) void {
    // That can release many objects, so it is not done with the lock.
    memory.objects().release(zgo_atomic_swap(address, new));
}

export fn zgo_atomic_cas(address: *usize, old: usize, new: usize) callconv(.c) i32 {
    {
        const mutex = lock(address);
        defer mutex.unlock();
        if (@atomicLoad(usize, address, .seq_cst) != old) return 0;
        memory.retain(new);
        @atomicStore(usize, address, new, .seq_cst);
    }
    memory.objects().release(old);
    return 1;
}
