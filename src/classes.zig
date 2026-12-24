//! Size classes: every 16 bytes up to 128, then four per doubling, so a slot
//! wastes at most a fifth of itself (`smp_allocator` rounds to powers of two
//! and wastes up to half).

const std = @import("std");

pub const max_small = 32 * 1024;
pub const count = 40;

pub fn index(need: usize) usize {
    std.debug.assert(need > 0 and need <= max_small);
    if (need <= 128) return (need - 1) >> 4;
    const n = need - 1;
    const shift = std.math.log2_int(usize, n);
    const sub = (n >> (shift - 2)) & 3;
    return 8 + (@as(usize, shift) - 7) * 4 + sub;
}

pub fn size(class: usize) usize {
    if (class < 8) return (class + 1) * 16;
    const shift: u6 = @intCast(7 + (class - 8) / 4);
    return (5 + (class - 8) % 4) << @intCast(shift - 2);
}

test "every size fits its class and not the one below" {
    for (1..max_small + 1) |need| {
        const c = index(need);
        try std.testing.expect(c < count);
        try std.testing.expect(size(c) >= need);
        if (c > 0) try std.testing.expect(size(c - 1) < need);
    }
    try std.testing.expectEqual(max_small, size(count - 1));
}

test "slots are multiples of 16 and powers of two have a class" {
    for (0..count) |c| try std.testing.expect(size(c) % 16 == 0);
    var p: usize = 16;
    while (p <= max_small) : (p *= 2) try std.testing.expectEqual(p, size(index(p)));
}
