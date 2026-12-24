//! Segments: mapping them, and handing out runs of their slabs, to heaps one
//! at a time and to medium allocations as a whole.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const slab = @import("slab.zig");
const Checks = @import("checks.zig").Checks;
const Config = @import("config.zig").Config;
const Alignment = std.mem.Alignment;
const Segment = slab.Segment;
const Slab = slab.Slab;
const assert = std.debug.assert;
const slab_len = slab.slab_len;
const segment_len = slab.segment_len;
const slabs_per_segment = slab.slabs_per_segment;

const all_free: u16 = 0xFFFE;

/// One bit per megabyte of address space: the segments that are ours. It is
/// never written except there, so only the few pages in use take up memory.
const address_bits = if (builtin.os.tag == .windows or builtin.cpu.arch == .x86_64) 47 else 48;
const map_words = 1 << (address_bits - 20 - 6);

pub fn spinLock(mutex: *std.atomic.Mutex) void {
    var spins: u32 = 0;
    while (!mutex.tryLock()) {
        spins += 1;
        if (spins < 64) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
}

pub fn Segments(comptime config: Config) type {
    return struct {
        const checks = Checks(config);

        var lock_state: std.atomic.Mutex = .unlocked;
        /// Segments with a free slab.
        var open: ?*Segment = null;
        pub var all: ?*Segment = null;
        var segment_map: [map_words]u64 = @splat(0);
        pub var segment_count: usize = 0;
        var free_dirty: usize = 0;
        var free_slabs: usize = 0;
        pub var used_slabs: usize = 0;
        /// Slabs in medium allocations.
        var medium_slabs: std.atomic.Value(usize) = .init(0);

        pub inline fn inSegment(address: usize) bool {
            const number = address / segment_len;
            return number / 64 < map_words and
                @atomicLoad(u64, &segment_map[number / 64], .monotonic) >> @intCast(number % 64) & 1 != 0;
        }

        pub fn lock() void {
            spinLock(&lock_state);
        }

        pub fn unlock() void {
            lock_state.unlock();
        }

        fn bitOf(n: usize) u64 {
            return @as(u64, 1) << @intCast(n % 64);
        }

        fn runMask(first: usize, n: usize) u16 {
            return @intCast(((@as(u32, 1) << @intCast(n)) - 1) << @intCast(first));
        }

        /// Takes `n` neighbouring slabs, and tells whether they hold old
        /// contents. Needs the lock.
        pub fn takeSlabs(n: usize) ?struct { *Slab, bool } {
            var segment = open;
            const found: *Segment, const first: usize = while (segment) |g| : (segment = g.next) {
                // Bit i of `runs` stays set if slabs i..i+n are all free.
                var runs = g.free;
                for (1..n) |k| runs &= g.free >> @intCast(k);
                if (runs != 0) break .{ g, @ctz(runs) };
            } else .{ mapSegment() orelse return null, 1 };
            const mask = runMask(first, n);
            assert(found.free & mask == mask);
            found.free &= ~mask;
            const dirty = found.dirty & mask != 0;
            @atomicStore(usize, &free_dirty, free_dirty - @popCount(found.dirty & mask), .monotonic);
            @atomicStore(usize, &used_slabs, used_slabs + n, .monotonic);
            free_slabs -= n;
            if (found.free == 0) closeSegment(found);
            return .{ &found.slabs[first], dirty };
        }

        /// Gives back a run of slabs nothing points to any more. Takes the
        /// lock, but not for the system call.
        pub fn releaseSlabs(first: *Slab, n: usize) void {
            const dirty = @atomicLoad(usize, &free_dirty, .monotonic) + n;
            const keep = dirty <= @max(config.retain_slabs, medium_slabs.load(.monotonic) / 4);
            if (!keep) os.discard(@alignCast(@as([*]u8, @ptrFromInt(first.base))[0 .. n * slab_len]));
            lock();
            defer unlock();
            const g: *Segment = @ptrFromInt(first.base & ~@as(usize, segment_len - 1));
            const at = (first.base & (segment_len - 1)) / slab_len;
            for (g.slabs[at..][0..n]) |*s| s.kind = .free;
            const mask = runMask(at, n);
            if (keep) {
                g.dirty |= mask;
                @atomicStore(usize, &free_dirty, free_dirty + n, .monotonic);
            } else g.dirty &= ~mask;
            @atomicStore(usize, &used_slabs, used_slabs - n, .monotonic);
            if (g.free == 0) openSegment(g);
            g.free |= mask;
            free_slabs += n;
            // Keep a segment's worth of free slabs besides this one.
            if (g.free == all_free and free_slabs >= 3 * (slabs_per_segment - 1)) unmapSegment(g);
        }

        fn openSegment(g: *Segment) void {
            g.prev = null;
            g.next = open;
            if (open) |o| o.prev = g;
            open = g;
        }

        fn closeSegment(g: *Segment) void {
            if (g.prev) |p| p.next = g.next else open = g.next;
            if (g.next) |n| n.prev = g.prev;
        }

        fn mapSegment() ?*Segment {
            const memory = os.map(segment_len, .fromByteUnits(segment_len)) orelse return null;
            const g: *Segment = @ptrCast(@alignCast(memory));
            const number = @intFromPtr(g) / segment_len;
            if (number / 64 >= map_words) {
                os.unmap(@alignCast(memory[0..segment_len]));
                return null;
            }
            @atomicStore(u64, &segment_map[number / 64], segment_map[number / 64] | bitOf(number), .monotonic);
            g.free = all_free;
            g.dirty = 0;
            // The rest of a slab's fields are set when it is taken.
            for (&g.slabs, 0..) |*s, i| {
                s.kind = if (i == 0) .interior else .free;
                s.base = @intFromPtr(g) + i * slab_len;
            }
            openSegment(g);
            g.all_prev = null;
            g.all_next = all;
            if (all) |o| o.all_prev = g;
            all = g;
            segment_count += 1;
            free_slabs += slabs_per_segment - 1;
            return g;
        }

        fn unmapSegment(g: *Segment) void {
            closeSegment(g);
            if (g.all_prev) |p| p.all_next = g.all_next else all = g.all_next;
            if (g.all_next) |n| n.all_prev = g.all_prev;
            segment_count -= 1;
            free_slabs -= slabs_per_segment - 1;
            @atomicStore(usize, &free_dirty, free_dirty - @popCount(g.dirty), .monotonic);
            const number = @intFromPtr(g) / segment_len;
            @atomicStore(u64, &segment_map[number / 64], segment_map[number / 64] & ~bitOf(number), .monotonic);
            os.unmap(@alignCast(@as([*]u8, @ptrCast(g))[0..segment_len]));
        }

        // ---- medium: a run of slabs --------------------------------------

        /// A medium allocation: whole slabs, nothing else in them.
        pub fn allocMedium(len: usize, need: usize, alignment: Alignment) ?[*]u8 {
            const n = (need + slab_len - 1) / slab_len;
            lock();
            defer unlock();
            checks.initSecret();
            const s, _ = takeSlabs(n) orelse return null;
            for (@as([*]Slab, @ptrCast(s))[1..n]) |*inner| inner.kind = .interior;
            _ = medium_slabs.fetchAdd(n, .monotonic);
            s.kind = .medium;
            s.run = @intCast(n);
            s.slot = @intCast(n * slab_len);
            s.reciprocal = 0;
            s.capacity = 1;
            s.used = 1;
            s.live[0] = 1;
            s.remote[0] = .init(0);
            const p: [*]u8 = @ptrFromInt(s.base);
            checks.setCanary(p, len, alignment);
            return p;
        }

        pub noinline fn freeMedium(s: *Slab, memory: []u8, ra: usize) void {
            // Of two threads freeing it at once, one gets the bit.
            if (@atomicRmw(u64, &s.live[0], .Xchg, 0, .acq_rel) == 0) {
                return checks.report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
            }
            checks.fillPoison(memory.ptr, s.slot);
            _ = medium_slabs.fetchSub(s.run, .monotonic);
            releaseSlabs(s, s.run);
        }
    };
}
