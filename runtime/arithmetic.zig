//! What generated code calls for numbers.

const std = @import("std");
const math = std.math;
const fail = @import("fail.zig").fail;

/// (a + bi) / (c + di). Smith's algorithm with the corrections of C99, annex G,
/// as stock Go has it. The results are the same where Go does not fuse
/// multiplications with additions, which it does on arm64.
fn complexDiv(a: f64, b: f64, c: f64, d: f64) [2]f64 {
    var e: f64 = undefined;
    var f: f64 = undefined;
    if (@abs(c) >= @abs(d)) {
        const ratio = d / c;
        const denominator = c + ratio * d;
        e = (a + b * ratio) / denominator;
        f = (b - a * ratio) / denominator;
    } else {
        const ratio = c / d;
        const denominator = d + ratio * c;
        e = (a * ratio + b) / denominator;
        f = (b * ratio - a) / denominator;
    }
    if (!math.isNan(e) or !math.isNan(f)) return .{ e, f };

    // The result may be infinite or zero in spite of the NaNs.
    const inf = math.inf(f64);
    if (c == 0 and d == 0 and (!math.isNan(a) or !math.isNan(b))) {
        return .{ math.copysign(inf, c) * a, math.copysign(inf, c) * b };
    }
    if ((math.isInf(a) or math.isInf(b)) and math.isFinite(c) and math.isFinite(d)) {
        const x = infinityToOne(a);
        const y = infinityToOne(b);
        return .{ inf * (x * c + y * d), inf * (y * c - x * d) };
    }
    if ((math.isInf(c) or math.isInf(d)) and math.isFinite(a) and math.isFinite(b)) {
        const x = infinityToOne(c);
        const y = infinityToOne(d);
        return .{ 0 * (a * x + b * y), 0 * (b * x - a * y) };
    }
    return .{ e, f };
}

fn infinityToOne(x: f64) f64 {
    return math.copysign(@as(f64, if (math.isInf(x)) 1 else 0), x);
}

/// Returned in two registers on every target.
const Complex = extern struct { real: f64, imag: f64 };

export fn zgo_complex_div(a: f64, b: f64, c: f64, d: f64) callconv(.c) Complex {
    const result = complexDiv(a, b, c, d);
    return .{ .real = result[0], .imag = result[1] };
}

export fn zgo_panic_divide() callconv(.c) noreturn {
    fail("integer divide by zero", "");
}

export fn zgo_panic_shift() callconv(.c) noreturn {
    fail("negative shift amount", "");
}
