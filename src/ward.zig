//! A general-purpose allocator that checks how memory is used and stays about
//! as fast as `std.heap.smp_allocator`.
//!
//! ## Layout
//!
//! Memory comes in 1 MiB segments, aligned to their size and cut into sixteen
//! 64 KiB slabs. Slab 0 holds the bookkeeping of the other fifteen, so no
//! user memory sits next to it and nothing is ever written into a free slot:
//! a write after free can't corrupt the allocator.
//!
//! A small slab holds slots of one size class and two bitmaps: `live` (slots
//! handed out; only the owner writes it) and `remote` (slots other threads
//! freed; atomic). A medium allocation is a run of whole slabs. Anything
//! bigger, or aligned above a slab, is its own mapping between two guards.
//!
//! ## Reuse
//!
//! A slab is handed out front to back, and freed slots become available again
//! only when the next pass over it starts. That delays reuse at no cost, so a
//! second free of the same pointer almost always finds its slot still free.
//! A pass covers twice what is in use, and `Config.reuse_window` bytes at
//! least, so a slab with little in it takes little memory.
//!
//! ## Threads
//!
//! Every thread owns a heap. Its own allocations and frees use no atomic
//! read-modify-write. Another thread's free sets a bit in `remote`, and the
//! first one queues the slab for its owner. With libc a thread's heap goes to
//! a pool when the thread exits, and later frees into it are taken in by the
//! threads that make them; without libc (and on Windows) threads share heaps through a lock, like
//! `smp_allocator`.
//!
//! ## Files
//!
//! This one holds the calls of `std.mem.Allocator` and what a pointer must
//! pass to be freed. `slab.zig` has the data and the passes, `segments.zig`
//! the slabs' memory, `heaps.zig` threads and remote frees, `huge.zig` single
//! mappings, `sample.zig` samples, `checks.zig` canary, fill and reports.

const std = @import("std");
const classes = @import("classes.zig");
const sample = @import("sample.zig");
const slab = @import("slab.zig");
const public = @import("config.zig");
const Checks = @import("checks.zig").Checks;
const Segments = @import("segments.zig").Segments;
const spinLock = @import("segments.zig").spinLock;
const Heaps = @import("heaps.zig").Heaps;
const shared_heaps = @import("heaps.zig").shared_heaps;
const Huge = @import("huge.zig").Huge;
const Alignment = std.mem.Alignment;
const Heap = slab.Heap;
const Segment = slab.Segment;
const Slab = slab.Slab;
const slab_len = slab.slab_len;
const segment_len = slab.segment_len;
const max_medium = slab.max_medium;

pub const Config = public.Config;
pub const Problem = public.Problem;
pub const Report = public.Report;
pub const Stats = public.Stats;

comptime {
    if (@bitSizeOf(usize) != 64) @compileError("zigward needs a 64-bit target; use std.heap.smp_allocator or c_allocator here");
}

/// One allocator per configuration and process; all state is global. Each part
/// takes the whole configuration, not just what it reads of it: that is what
/// gives two allocators separate state.
pub fn Ward(comptime config: Config) type {
    return struct {
        pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &vtable };
        pub const vtable: std.mem.Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        const checks = Checks(config);
        const segments = Segments(config);
        const heaps = Heaps(config);
        const huge = Huge(config);

        var samples: sample.Pool = .{};
        var sample_lock: std.atomic.Mutex = .unlocked;

        fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const need = checks.sizeNeeded(len, alignment) orelse return null;
            if (need > classes.max_small) {
                @branchHint(.unlikely);
                return allocBig(len, need, alignment);
            }
            const class = classes.index(need);
            const h = heaps.takeHeap() orelse return null;
            defer heaps.dropHeap(h);
            while (true) {
                var s = h.current[class];
                if (s.avail == 0) {
                    if (config.sample_every != 0) if (trySample(h, len, alignment, ra)) |p| return p;
                    if (!s.advance()) {
                        s = heaps.refill(h, class) orelse return null;
                    }
                }
                const bit = @ctz(s.avail);
                const w = s.word;
                s.avail &= s.avail - 1;
                s.storeLive(w, s.live[w] | @as(u64, 1) << @intCast(bit));
                s.used += 1;
                const slot: usize = @as(usize, w) * 64 + bit;
                const p: [*]u8 = @ptrFromInt(s.base + slot * s.slot);
                if (slot >= s.touched) {
                    s.touched = @intCast(slot + 1);
                } else if (config.verify_poison and config.poison != 0) {
                    if (!checks.poisonIntact(p, s.slot)) {
                        @branchHint(.cold);
                        // The slot stays out of use: whoever wrote may write again.
                        checks.report(.write_after_free, @intFromPtr(p), s.slot, ra);
                        continue;
                    }
                }
                checks.setCanary(p, len, alignment);
                return p;
            }
        }

        fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
            const need = checks.sizeNeeded(memory.len, alignment) orelse
                return checks.report(.wrong_size, @intFromPtr(memory.ptr), memory.len, ra);
            if (need > max_medium) {
                @branchHint(.unlikely);
                return huge.free(memory, alignment, ra);
            }
            const s = check(memory, alignment, ra, .free) orelse return;
            if (s.kind != .small) {
                @branchHint(.unlikely);
                return segments.freeMedium(s, memory, ra);
            }
            const index = s.slotIndex(@intFromPtr(memory.ptr));
            const w = index / 64;
            const mask = @as(u64, 1) << @intCast(index % 64);
            const h = heaps.takeHeap() orelse return;
            defer heaps.dropHeap(h);
            if (s.owner == h) {
                @branchHint(.likely);
                // Another thread may have freed it first.
                if (s.live[w] & mask == 0 or s.remote[w].load(.monotonic) & mask != 0) {
                    @branchHint(.cold);
                    return checks.report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
                }
                checks.fillPoison(memory.ptr, s.slot);
                s.storeLive(w, s.live[w] & ~mask);
                s.used -= 1;
                if (s.full or (s.used == 0 and s.queued)) {
                    @branchHint(.unlikely);
                    heaps.settle(h, s);
                    heaps.drain(h, 32);
                }
                return;
            }
            const gone = @atomicLoad(u64, &s.live[w], .monotonic) & mask == 0 or s.remote[w].load(.monotonic) & mask != 0;
            // The fill comes first: past `fetchOr` the slot is the owner's.
            if (!gone) checks.fillPoison(memory.ptr, s.slot);
            if (gone or s.remote[w].fetchOr(mask, .seq_cst) & mask != 0) {
                @branchHint(.cold);
                return checks.report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
            }
            const owner = s.owner;
            if (s.remote_count.fetchAdd(1, .acq_rel) != 0) return;
            var head = owner.pending.load(.monotonic);
            while (true) {
                s.remote_next = head;
                head = owner.pending.cmpxchgWeak(head, s, .seq_cst, .monotonic) orelse break;
            }
            if (shared_heaps or owner.parked.load(.seq_cst)) heaps.drainParked(owner);
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
            const need = checks.sizeNeeded(memory.len, alignment) orelse return false;
            const new_need = checks.sizeNeeded(new_len, alignment) orelse return false;
            if (need > max_medium) return huge.resize(memory, alignment, new_len, new_need, ra);
            const s = check(memory, alignment, ra, .resize) orelse return false;
            const room: usize = s.slot;
            // Shrinking below half would keep memory the caller gave up.
            if (new_need > room or (new_need <= room / 2 and room > 64)) return false;
            checks.setCanary(memory.ptr, new_len, alignment);
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            if (resize(ctx, memory, alignment, new_len, ra)) return memory.ptr;
            return huge.remap(memory, alignment, new_len, ra);
        }

        noinline fn allocBig(len: usize, need: usize, alignment: Alignment) ?[*]u8 {
            if (need > max_medium) return huge.alloc(len, alignment);
            return segments.allocMedium(len, need, alignment);
        }

        /// The slab `memory` was allocated from, or null after reporting why
        /// it can't be what this allocator returned.
        inline fn check(memory: []u8, alignment: Alignment, ra: usize, comptime use: enum { free, resize }) ?*Slab {
            const address = @intFromPtr(memory.ptr);
            const segment: *Segment = @ptrFromInt(address & ~@as(usize, segment_len - 1));
            if (!segments.inSegment(address)) {
                @branchHint(.cold);
                switch (use) {
                    .free => if (freeSample(memory, alignment, ra)) return null,
                    // Samples don't resize; the caller moves to a new one.
                    .resize => if (samples.find(address) != null) return null,
                }
                checks.report(.invalid_pointer, address, memory.len, ra);
                return null;
            }
            const s = &segment.slabs[(address & (segment_len - 1)) / slab_len];
            const live = s.kind == .small or s.kind == .medium;
            const index = if (live) s.slotIndex(address) else 0;
            if (!live or index * s.slot != address - s.base or index >= s.capacity) {
                @branchHint(.cold);
                const freed = s.kind == .free and address >= @intFromPtr(segment) + slab_len;
                checks.report(if (freed) .double_free else .invalid_pointer, address, memory.len, ra);
                return null;
            }
            if (memory.len + checks.canary_room > s.slot) {
                @branchHint(.cold);
                checks.report(.wrong_size, address, memory.len, ra);
                return null;
            }
            if (config.canary and !checks.canaryIntact(memory, alignment)) {
                @branchHint(.cold);
                const mask = @as(u64, 1) << @intCast(index % 64);
                const gone = @atomicLoad(u64, &s.live[index / 64], .monotonic) & mask == 0 or
                    s.remote[index / 64].load(.monotonic) & mask != 0;
                checks.report(if (gone) .double_free else .overflow, address, memory.len, ra);
                return null;
            }
            return s;
        }

        pub const collect = heaps.collect;

        // ---- samples -----------------------------------------------------

        /// Runs once per word of slots, not per allocation, and counts for as
        /// many allocations as a word gives out at most.
        fn trySample(h: *Heap, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            if (h.countdown > 64) {
                h.countdown -= 64;
                return null;
            }
            const first = h.random == 0;
            if (first) h.random = @truncate(std.hash.int(@as(u64, checks.secret ^ @intFromPtr(h))) | 1);
            h.random = h.random *% 1664525 +% 1013904223;
            h.countdown = (h.random >> 8) % (2 * config.sample_every) + 1;
            if (first) return null;
            spinLock(&sample_lock);
            defer sample_lock.unlock();
            return samples.alloc(len, alignment, ra);
        }

        /// What is known about a faulting address, for a crash handler: the
        /// sampled allocation it belongs to, if any. Takes no segments.lock, since the
        /// crash may have happened under it.
        pub fn sampleAt(address: usize) ?sample.Sample {
            return samples.find(address);
        }

        /// Frees a sampled allocation. False if `memory` isn't one.
        noinline fn freeSample(memory: []u8, alignment: Alignment, ra: usize) bool {
            const outcome = blk: {
                spinLock(&sample_lock);
                defer sample_lock.unlock();
                break :blk samples.free(memory, alignment, ra);
            };
            const problem: Problem = switch (outcome) {
                .not_ours => return false,
                .ok => return true,
                .invalid_pointer => .invalid_pointer,
                .double_free => .double_free,
                .wrong_size => .wrong_size,
                .overflow => .overflow,
            };
            checks.report(problem, @intFromPtr(memory.ptr), memory.len, ra);
            return true;
        }

        // ---- inspection --------------------------------------------------

        /// Counts what is allocated. Only exact while no other thread uses
        /// the allocator.
        pub fn stats() Stats {
            segments.lock();
            defer segments.unlock();
            var live: usize = samples.live;
            var segment = segments.all;
            while (segment) |g| : (segment = g.all_next) {
                for (&g.slabs) |*s| {
                    if (s.kind == .medium) live += 1;
                    if (s.kind != .small) continue;
                    for (s.live[0..s.words], s.remote[0..s.words]) |*l, *f| {
                        live += @popCount(@atomicLoad(u64, l, .monotonic) & ~f.load(.monotonic));
                    }
                }
            }
            return .{
                .live = live,
                .slabs = segments.used_slabs,
                .segments = segments.segment_count,
                .huge = huge.live.load(.monotonic),
                .huge_bytes = huge.bytes.load(.monotonic),
            };
        }
    };
}
