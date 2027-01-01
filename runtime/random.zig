//! Numbers that nobody outside of the program can guess, for hashes and random orders. They
//! are not for cryptography.

const std = @import("std");
const builtin = @import("builtin");

threadlocal var state: ?u64 = null;

/// Another thread can run a goroutine after it has parked, which this never does.
pub fn next() u64 {
    // wyrand
    const now = (state orelse fromSystem()) +% 0xa0761d6478bd642f;
    state = now;
    return fold(now, now ^ 0xe7037ed1a0b428db);
}

export fn zgo_random() callconv(.c) u64 {
    return next();
}

/// The product of both with its halves mixed, in which each bit depends on many.
pub fn fold(a: u64, b: u64) u64 {
    const product = @as(u128, a) * b;
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

fn fromSystem() u64 {
    var result: u64 = undefined;
    const bytes = std.mem.asBytes(&result);
    if (builtin.os.tag == .linux) {
        // So few bytes come at once. It can only fail before the system has any.
        if (std.os.linux.getrandom(bytes, bytes.len, 0) != bytes.len) @panic("getrandom");
    } else std.c.arc4random_buf(bytes, bytes.len);
    return result;
}

test next {
    try std.testing.expect(next() != next());
}
