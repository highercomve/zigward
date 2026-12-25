//! Segments: mapping them, and handing out runs of their slabs, to heaps one
//! at a time and to medium allocations as a whole.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const slab = @import("slab.zig");
const spinLock = os.spinLock;
const Checks = @import("checks.zig").Checks;
const Config = @import("config.zig").Config;
const Problem = @import("config.zig").Problem;
const Alignment = std.mem.Alignment;
const Segment = slab.Segment;
const Slab = slab.Slab;
const bitOf = slab.bitOf;
const assert = std.debug.assert;
const slab_len = slab.slab_len;
const segment_len = slab.segment_len;
const slabs_per_segment = slab.slabs_per_segment;

const all_free: u16 = 0xFFFE;

/// One bit per megabyte of address space: the segments that are ours. It is
/// never written except there, so only the few pages in use take up memory.
const address_bits = if (builtin.os.tag == .windows or builtin.cpu.arch == .x86_64) 47 else 48;
const map_words = 1 << (address_bits - 20 - 6);

pub fn Segments(comptime config: Config) type {
    return struct {
        const checks = Checks(config);

        var lock_state: std.atomic.Mutex = .unlocked;
        /// Segments by their longest run of free slabs, so one with room is
        /// found, or ruled out, without looking through the others. Full ones
        /// are in none.
        var open: [slabs_per_segment]?*Segment = @splat(null);
        /// Bit n: `open[n]` has a segment.
        var open_runs: u16 = 0;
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

        fn runMask(first: usize, n: usize) u16 {
            return @intCast(((@as(u32, 1) << @intCast(n)) - 1) << @intCast(first));
        }

        /// Takes `n` neighbouring slabs. Needs the lock.
        pub fn takeSlabs(n: usize) ?*Slab {
            // The shortest run that will do, so long ones stay whole.
            const fits = open_runs >> @intCast(n);
            const found = if (fits != 0) open[n + @ctz(fits)].? else mapSegment() orelse return null;
            // Bit i of `runs` stays set if slabs i..i+n are all free.
            var runs = found.free;
            for (1..n) |k| runs &= found.free >> @intCast(k);
            const first = @ctz(runs);
            const mask = runMask(first, n);
            assert(found.free & mask == mask);
            found.free &= ~mask;
            @atomicStore(usize, &free_dirty, free_dirty - @popCount(found.dirty & mask), .monotonic);
            used_slabs += n;
            free_slabs -= n;
            relist(found);
            return &found.slabs[first];
        }

        /// Takes `n` neighbouring slabs, and looks whether a medium allocation
        /// that was there before was written to after its free. Such a slab
        /// stays out of use: whoever wrote may write again.
        pub fn takeChecked(n: usize, ra: usize) ?[]Slab {
            checks.ensureSecret();
            while (true) {
                const run = blk: {
                    lock();
                    defer unlock();
                    const first = takeSlabs(n) orelse return null;
                    break :blk @as([*]Slab, @ptrCast(first))[0..n];
                };
                var spoiled: u64 = 0;
                for (run, 0..) |*s, i| {
                    if (s.filled and !checks.poisonIntact(@ptrFromInt(s.base), slab_len)) spoiled |= bitOf(i);
                }
                if (spoiled == 0) {
                    for (run) |*s| s.filled = false;
                    return run;
                }
                for (run, 0..) |*s, i| {
                    if (spoiled & bitOf(i) != 0) s.setKind(.interior) else releaseSlabs(s, 1);
                }
                for (run, 0..) |*s, i| {
                    if (spoiled & bitOf(i) != 0) checks.report(.write_after_free, s.base, slab_len, ra);
                }
            }
        }

        /// Gives back a run of slabs nothing points to any more. Takes the
        /// lock, but not for the system call.
        pub fn releaseSlabs(first: *Slab, n: usize) void {
            const dirty = @atomicLoad(usize, &free_dirty, .monotonic) + n;
            const keep = dirty <= @max(config.retain_slabs, medium_slabs.load(.monotonic) / 4);
            if (!keep) os.discard(@alignCast(@as([*]u8, @ptrFromInt(first.base))[0 .. n * slab_len]));
            lock();
            defer unlock();
            const g = Segment.of(first.base);
            const at = Segment.slabNumber(first.base);
            for (g.slabs[at..][0..n]) |*s| {
                if (!keep) s.filled = false;
                s.setKind(.free);
            }
            const mask = runMask(at, n);
            if (keep) {
                g.dirty |= mask;
                @atomicStore(usize, &free_dirty, free_dirty + n, .monotonic);
            } else g.dirty &= ~mask;
            used_slabs -= n;
            g.free |= mask;
            relist(g);
            free_slabs += n;
            // Keep a segment's worth of free slabs besides this one.
            if (g.free == all_free and free_slabs >= 3 * (slabs_per_segment - 1)) unmapSegment(g);
        }

        /// Moves a segment to the list its free slabs put it in now.
        fn relist(g: *Segment) void {
            const run = Segment.longestRun(g.free);
            if (run == g.run) return;
            unlist(g);
            g.run = run;
            if (run == 0) return;
            const list = &open[run];
            g.prev = null;
            g.next = list.*;
            if (list.*) |o| o.prev = g;
            list.* = g;
            open_runs |= runBit(run);
        }

        fn unlist(g: *Segment) void {
            if (g.run == 0) return;
            const list = &open[g.run];
            if (g.prev) |p| p.next = g.next else list.* = g.next;
            if (g.next) |n| n.prev = g.prev;
            if (list.* == null) open_runs &= ~runBit(g.run);
        }

        fn runBit(run: u8) u16 {
            return @as(u16, 1) << @intCast(run);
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
            g.run = 0;
            // The rest of a slab's fields are set when it is taken.
            for (&g.slabs, 0..) |*s, i| {
                s.kind = if (i == 0) .interior else .free;
                s.filled = false;
                s.base = @intFromPtr(g) + i * slab_len;
            }
            relist(g);
            g.all_prev = null;
            g.all_next = all;
            if (all) |o| o.all_prev = g;
            all = g;
            segment_count += 1;
            free_slabs += slabs_per_segment - 1;
            return g;
        }

        fn unmapSegment(g: *Segment) void {
            unlist(g);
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
        pub fn allocMedium(len: usize, need: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const n = (need + slab_len - 1) / slab_len;
            const run = takeChecked(n, ra) orelse return null;
            const s = &run[0];
            for (run[1..]) |*inner| inner.setKind(.interior);
            _ = medium_slabs.fetchAdd(n, .monotonic);
            s.run = @intCast(n);
            s.slot = @intCast(n * slab_len);
            s.reciprocal = 0;
            s.capacity = 1;
            s.used = 1;
            s.live[0] = 1;
            s.remote[0] = .init(0);
            s.setKind(.medium);
            const p: [*]u8 = @ptrFromInt(s.base);
            checks.setCanary(p, len, alignment);
            return p;
        }

        pub noinline fn freeMedium(s: *Slab, memory: []u8) ?Problem {
            // Of two threads freeing it at once, one gets the bit.
            if (@atomicRmw(u64, &s.live[0], .Xchg, 0, .acq_rel) == 0) return .double_free;
            checks.fillPoison(memory, s.slot);
            s.filled = true;
            _ = medium_slabs.fetchSub(s.run, .monotonic);
            releaseSlabs(s, s.run);
            return null;
        }
    };
}
