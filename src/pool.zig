//! Objects referred to by handle instead of by pointer.
//!
//! An allocator can't tell a stale pointer from a current one once the memory
//! is used again. A handle can: it carries the generation of the slot it was
//! made for, so `get` returns null for an object that is gone, always.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Handles of different `T` are different types, so they can't be mixed up.
/// One from another pool of the same `T` can: it may find an object here.
/// Pointers from `get` stay valid until that object is removed: the pool
/// grows by whole blocks and never moves an object. Not thread-safe.
pub fn Pool(comptime T: type) type {
    return struct {
        pub const Handle = packed struct(u64) {
            index: u32,
            /// Odd while the object lives. 0 is never live, so `.none` works.
            generation: u32,

            pub const none: Handle = .{ .index = 0, .generation = 0 };
        };

        const Self = @This();
        const block_len = 64;
        const no_slot = std.math.maxInt(u32);
        const Slot = struct {
            generation: u32,
            next_free: u32,
            value: T,
        };

        blocks: std.ArrayList(*[block_len]Slot) = .empty,
        first_free: u32 = no_slot,
        /// Slots set up so far.
        len: u32 = 0,
        live: u32 = 0,

        pub const empty: Self = .{};

        pub fn deinit(p: *Self, gpa: Allocator) void {
            for (p.blocks.items) |b| gpa.destroy(b);
            p.blocks.deinit(gpa);
            p.* = undefined;
        }

        pub fn add(p: *Self, gpa: Allocator, value: T) Allocator.Error!Handle {
            const index = p.first_free;
            if (index != no_slot) {
                const s = p.slot(index);
                p.first_free = s.next_free;
                s.generation += 1;
                s.value = value;
                p.live += 1;
                return .{ .index = index, .generation = s.generation };
            }
            if (p.len == no_slot) return error.OutOfMemory;
            if (p.len == p.blocks.items.len * block_len) {
                try p.blocks.ensureUnusedCapacity(gpa, 1);
                p.blocks.appendAssumeCapacity(try gpa.create([block_len]Slot));
            }
            const fresh = p.len;
            p.slot(fresh).* = .{ .generation = 1, .next_free = no_slot, .value = value };
            p.len += 1;
            p.live += 1;
            return .{ .index = fresh, .generation = 1 };
        }

        pub fn get(p: *const Self, h: Handle) ?*T {
            if (h.index >= p.len) return null;
            const s = p.slot(h.index);
            if (s.generation != h.generation or h.generation & 1 == 0) return null;
            return &s.value;
        }

        /// Takes the object out, or returns null if it is already gone.
        pub fn remove(p: *Self, h: Handle) ?T {
            const value = (p.get(h) orelse return null).*;
            const s = p.slot(h.index);
            s.value = undefined;
            s.generation +%= 1;
            p.live -= 1;
            // A slot that ran out of generations is retired: starting over
            // would make old handles valid again.
            if (s.generation != 0) {
                s.next_free = p.first_free;
                p.first_free = h.index;
            }
            return value;
        }

        fn slot(p: *const Self, index: u32) *Slot {
            return &p.blocks.items[index / block_len][index % block_len];
        }
    };
}

const testing = std.testing;

test "stale-handles-find-nothing: a handle outlives its object" {
    var p: Pool(u32) = .empty;
    defer p.deinit(testing.allocator);
    const a = try p.add(testing.allocator, 1);
    try testing.expectEqual(1, p.get(a).?.*);
    try testing.expectEqual(1, p.remove(a).?);
    const b = try p.add(testing.allocator, 2);
    try testing.expectEqual(a.index, b.index);
    try testing.expectEqual(null, p.get(a));
    try testing.expectEqual(null, p.remove(a));
    try testing.expectEqual(2, p.get(b).?.*);
    try testing.expectEqual(null, p.get(.none));
}

test "stale-handles-find-nothing: a slot out of generations is retired" {
    var p: Pool(usize) = .empty;
    defer p.deinit(testing.allocator);
    const first = try p.add(testing.allocator, 7);
    const pointer = p.get(first).?;
    for (0..1000) |i| _ = try p.add(testing.allocator, i);
    try testing.expectEqual(pointer, p.get(first).?);
    p.slot(first.index).generation = std.math.maxInt(u32);
    const last: Pool(usize).Handle = .{ .index = first.index, .generation = std.math.maxInt(u32) };
    try testing.expectEqual(7, p.remove(last).?);
    const next = try p.add(testing.allocator, 8);
    try testing.expect(next.index != first.index);
}

test "every allocation failure leaves the pool usable" {
    const Check = struct {
        fn run(gpa: Allocator) !void {
            var p: Pool(u64) = .empty;
            defer p.deinit(gpa);
            for (0..200) |i| {
                const h = try p.add(gpa, i);
                try testing.expectEqual(i, p.get(h).?.*);
            }
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}
