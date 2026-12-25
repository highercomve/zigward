//! A general-purpose allocator that checks how memory is used and stays fast
//! enough to ship; README.md has the measurements.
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
//! pass to be freed. What finds a pointer wrong returns the `Problem`; only
//! those calls report it. (Late writes are reported where they are found.) `slab.zig` has the data and the passes, `segments.zig`
//! the slabs' memory, `heaps.zig` threads and remote frees, `huge.zig` single
//! mappings, `sample.zig` samples, `checks.zig` canary, fill and reports,
//! `leaks.zig` where live allocations come from.

const std = @import("std");
const classes = @import("classes.zig");
const sample = @import("sample.zig");
const slab = @import("slab.zig");
const public = @import("config.zig");
const Checks = @import("checks.zig").Checks;
const Segments = @import("segments.zig").Segments;
const spinLock = @import("os.zig").spinLock;
const Heaps = @import("heaps.zig").Heaps;
const Huge = @import("huge.zig").Huge;
const Resized = public.Resized;
const Leaks = @import("leaks.zig").Leaks;
const Alignment = std.mem.Alignment;
const Heap = slab.Heap;
const Segment = slab.Segment;
const Slab = slab.Slab;
const slab_len = slab.slab_len;
const max_medium = slab.max_medium;
const bitOf = slab.bitOf;

pub const Config = public.Config;
pub const Problem = public.Problem;
pub const Report = public.Report;
pub const Stats = public.Stats;
pub const Leak = public.Leak;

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
        const plain = .{ .alloc = tryAlloc, .free = tryFree, .resize = tryResize, .remap = tryRemap };
        const tracker = if (config.track_leaks) Leaks(config, plain) else @compileError("set Config.track_leaks to list leaks");
        const calls = if (config.track_leaks) tracker else plain;

        var samples: sample.Pool = .{};
        var sample_lock: std.atomic.Mutex = .unlocked;
        /// Small slots `tryAlloc` found written to and keeps out of use.
        var spoiled: std.atomic.Value(usize) = .init(0);

        // ---- the calls of `std.mem.Allocator` ----------------------------
        // What is wrong with a pointer is reported here, once and last, so
        // whoever is told finds everything settled and no lock held. (Not so
        // for late writes and for a slot two threads freed at once: those are
        // found on the way, and a shared heap is then still taken.)

        fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            return calls.alloc(len, alignment, ra);
        }

        fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
            if (calls.free(memory, alignment, ra)) |problem| {
                @branchHint(.cold);
                checks.report(problem, @intFromPtr(memory.ptr), memory.len, ra);
            }
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
            return resized(calls.resize(memory, alignment, new_len), memory, ra) != null;
        }

        fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            return resized(calls.remap(memory, alignment, new_len), memory, ra);
        }

        fn resized(result: Resized, memory: []u8, ra: usize) ?[*]u8 {
            switch (result) {
                .at => |p| return p,
                .no_room => {},
                .refused => |problem| checks.report(problem, @intFromPtr(memory.ptr), memory.len, ra),
            }
            return null;
        }

        // ---- what they do ------------------------------------------------

        inline fn tryAlloc(len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const need = checks.sizeNeeded(len, alignment) orelse return null;
            if (need > classes.max_small) {
                @branchHint(.unlikely);
                return allocBig(len, need, alignment, ra);
            }
            const class = classes.index(need);
            const h = heaps.takeHeap() orelse return null;
            defer heaps.dropHeap(h);
            while (true) {
                var s = h.current[class];
                if (s.avail == 0) {
                    if (config.sample_every != 0) if (trySample(h, s, len, alignment, ra)) |p| return p;
                    if (!s.advance()) {
                        s = heaps.refill(h, class, ra) orelse return null;
                    }
                }
                const bit = @ctz(s.avail);
                const w = s.word;
                s.avail &= s.avail - 1;
                s.storeLive(w, s.live[w] | bitOf(bit));
                s.used += 1;
                const slot: usize = @as(usize, w) * 64 + bit;
                const p: [*]u8 = @ptrFromInt(s.base + slot * s.slot);
                if (slot >= s.touched) {
                    s.touched = @intCast(slot + 1);
                } else if (!checks.poisonIntact(p, s.slot)) {
                    @branchHint(.cold);
                    // The slot stays out of use: whoever wrote may write again.
                    _ = spoiled.fetchAdd(1, .release);
                    checks.report(.write_after_free, @intFromPtr(p), s.slot, ra);
                    continue;
                }
                checks.setCanary(p, len, alignment);
                return p;
            }
        }

        /// Null if it is freed now. Otherwise it is as it was, and if it is an
        /// allocation at all it is still live, except on `double_free`.
        inline fn tryFree(memory: []u8, alignment: Alignment, ra: usize) ?Problem {
            const need = checks.sizeNeeded(memory.len, alignment) orelse return .wrong_size;
            if (need > max_medium) {
                @branchHint(.unlikely);
                if (samples.contains(@intFromPtr(memory.ptr))) return freeSample(memory, alignment, ra);
                return huge.free(memory, alignment);
            }
            var wrong: Problem = undefined;
            const s = check(memory, alignment, &wrong) orelse {
                @branchHint(.cold);
                if (samples.contains(@intFromPtr(memory.ptr))) return freeSample(memory, alignment, ra);
                return wrong;
            };
            if (s.kind != .small) {
                @branchHint(.unlikely);
                return segments.freeMedium(s, memory);
            }
            const index = s.slotIndex(@intFromPtr(memory.ptr));
            const w = index / 64;
            const mask = bitOf(index);
            const current = heaps.currentHeap();
            defer if (current) |h| heaps.dropHeap(h);
            if (current != null and s.owner == current.?) {
                @branchHint(.likely);
                const h = current.?;
                // Another thread may have freed it first.
                if (s.isFreed(w, mask)) {
                    @branchHint(.cold);
                    return .double_free;
                }
                checks.fillPoison(memory, s.slot);
                s.storeLive(w, s.live[w] & ~mask);
                s.used -= 1;
                if (s.full or (s.used == 0 and s.queued)) {
                    @branchHint(.unlikely);
                    heaps.settle(h, s);
                    heaps.drain(h, 32);
                }
                return null;
            }
            const gone = s.isFreed(w, mask);
            // The fill comes first: past `fetchOr` the slot is the owner's.
            if (!gone) checks.fillPoison(memory, s.slot);
            if (gone or s.remote[w].fetchOr(mask, .seq_cst) & mask != 0) {
                @branchHint(.cold);
                return .double_free;
            }
            heaps.countRemote(s);
            return null;
        }

        fn tryResize(memory: []u8, alignment: Alignment, new_len: usize) Resized {
            const need = checks.sizeNeeded(memory.len, alignment) orelse return .{ .refused = .wrong_size };
            const new_need = checks.sizeNeeded(new_len, alignment) orelse return .no_room;
            if (samples.contains(@intFromPtr(memory.ptr))) {
                @branchHint(.unlikely);
                // Samples don't resize; the caller moves to a new one.
                return if (checkSample(memory, alignment)) |problem| .{ .refused = problem } else .no_room;
            }
            if (need > max_medium) return huge.resize(memory, alignment, new_len, new_need);
            var wrong: Problem = undefined;
            const s = checkLive(memory, alignment, &wrong) orelse return .{ .refused = wrong };
            const room: usize = s.slot;
            // Shrinking below half would keep memory the caller gave up.
            if (new_need > room or (new_need <= room / 2 and room > 64)) return .no_room;
            checks.dropCanary(memory);
            checks.setCanary(memory.ptr, new_len, alignment);
            return .{ .at = memory.ptr };
        }

        fn tryRemap(memory: []u8, alignment: Alignment, new_len: usize) Resized {
            const result = tryResize(memory, alignment, new_len);
            if (result != .no_room) return result;
            return if (huge.remap(memory, alignment, new_len)) |p| .{ .at = p } else .no_room;
        }

        noinline fn allocBig(len: usize, need: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            if (need > max_medium) return huge.alloc(len, alignment);
            return segments.allocMedium(len, need, alignment, ra);
        }

        /// The slab `memory` was allocated from, or null and in `wrong` why it
        /// can't be what this allocator returned. Samples aren't in a slab
        /// either. (Returning a union of the two slows down every free.)
        inline fn check(memory: []u8, alignment: Alignment, wrong: *Problem) ?*Slab {
            const address = @intFromPtr(memory.ptr);
            const segment: *Segment = .of(address);
            if (!segments.inSegment(address)) {
                @branchHint(.cold);
                wrong.* = .invalid_pointer;
                return null;
            }
            const s = &segment.slabs[Segment.slabNumber(address)];
            const kind = @atomicLoad(slab.Kind, &s.kind, .monotonic);
            const live = kind == .small or kind == .medium;
            const index = if (live) s.slotIndex(address) else 0;
            if (!live or index * s.slot != address - s.base or index >= s.capacity) {
                @branchHint(.cold);
                const freed = kind == .free and address >= @intFromPtr(segment) + slab_len;
                wrong.* = if (freed) .double_free else .invalid_pointer;
                return null;
            }
            if (memory.len + checks.canary_room > s.slot) {
                @branchHint(.cold);
                wrong.* = .wrong_size;
                return null;
            }
            if (config.canary and !checks.canaryIntact(memory, alignment)) {
                @branchHint(.cold);
                wrong.* = if (isGone(s, index, memory)) .double_free else .overflow;
                return null;
            }
            return s;
        }

        /// Whether an allocation with a bad canary was freed. Another thread
        /// may be doing that right now, and fills the canary before it sets
        /// the bit. A live one can hold the fill too, copied past its end
        /// from freed memory, but then no bit follows.
        noinline fn isGone(s: *const Slab, index: usize, memory: []u8) bool {
            const w = index / 64;
            if (s.isFreed(w, bitOf(index))) return true;
            if (!checks.canaryFilled(memory)) return false;
            for (0..1000) |_| {
                std.Thread.yield() catch {};
                // Without the fill it is somebody's next allocation already.
                if (s.isFreed(w, bitOf(index)) or !checks.canaryFilled(memory)) return true;
            }
            return false;
        }

        /// As `check`, and it isn't freed. A free finds that out itself, when
        /// it takes the slot's bit.
        fn checkLive(memory: []u8, alignment: Alignment, wrong: *Problem) ?*Slab {
            const s = check(memory, alignment, wrong) orelse return null;
            const index = s.slotIndex(@intFromPtr(memory.ptr));
            if (!s.isFreed(index / 64, bitOf(index))) return s;
            wrong.* = .double_free;
            return null;
        }

        pub const collect = heaps.collect;

        // ---- samples -----------------------------------------------------

        /// Runs once per word of slots, not per allocation, and counts for as
        /// many allocations as that word gave out.
        fn trySample(h: *Heap, s: *Slab, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const given = s.given;
            // Not again if this allocation becomes a sample. (The slab that
            // stands for none is shared, and stays 0.)
            if (given != 0) s.given = 0;
            if (h.countdown > given) {
                h.countdown -= given;
                return null;
            }
            const first = h.random == 0;
            if (first) h.random = @truncate(std.hash.int(@as(u64, checks.secret ^ @intFromPtr(h))) | 1);
            h.random = h.random *% 1664525 +% 1013904223;
            h.countdown = (h.random >> 8) % (2 *| config.sample_every) + 1;
            if (first or len > std.heap.pageSize()) return null;
            spinLock(&sample_lock);
            defer sample_lock.unlock();
            return samples.alloc(len, alignment, ra);
        }

        /// What is known about a faulting address, for a crash handler: the
        /// sampled allocation it belongs to, if any. The crash may have
        /// happened under the lock, so it waits for that only briefly and
        /// then reads what is there.
        pub fn sampleAt(address: usize) ?sample.Sample {
            const locked = for (0..10_000) |_| {
                if (sample_lock.tryLock()) break true;
                std.atomic.spinLoopHint();
            } else false;
            defer if (locked) sample_lock.unlock();
            return samples.find(address);
        }

        noinline fn freeSample(memory: []u8, alignment: Alignment, ra: usize) ?Problem {
            spinLock(&sample_lock);
            defer sample_lock.unlock();
            return samples.free(memory, alignment, ra);
        }

        noinline fn checkSample(memory: []u8, alignment: Alignment) ?Problem {
            spinLock(&sample_lock);
            defer sample_lock.unlock();
            return samples.check(memory, alignment);
        }

        // ---- inspection --------------------------------------------------

        /// Both need `Config.track_leaks`; see `leaks.zig`.
        pub const leaks = tracker.leaks;
        pub const reportLeaks = tracker.reportLeaks;

        /// Counts what is allocated. Only exact while no other thread uses
        /// the allocator.
        pub fn stats() Stats {
            // Before the slots are counted, so none is taken off that isn't
            // in there. (Without a canary one may have been freed since.)
            const out_of_use = spoiled.load(.acquire);
            var live = blk: {
                spinLock(&sample_lock);
                defer sample_lock.unlock();
                break :blk samples.live;
            };
            segments.lock();
            defer segments.unlock();
            var segment = segments.all;
            while (segment) |g| : (segment = g.all_next) {
                for (&g.slabs) |*s| {
                    // Pairs with `setKind`: the rest of the slab is set up.
                    const kind = @atomicLoad(slab.Kind, &s.kind, .acquire);
                    if (kind == .medium) live += 1;
                    if (kind != .small) continue;
                    for (s.live[0..s.words], s.remote[0..s.words]) |*l, *f| {
                        live += @popCount(@atomicLoad(u64, l, .monotonic) & ~f.load(.monotonic));
                    }
                }
            }
            return .{
                .live = live -| out_of_use,
                .slabs = segments.used_slabs,
                .segments = segments.segment_count,
                .huge = huge.live.load(.monotonic),
                .huge_bytes = huge.bytes.load(.monotonic),
            };
        }
    };
}
