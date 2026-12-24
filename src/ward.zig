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

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const classes = @import("classes.zig");
const sample = @import("sample.zig");
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

comptime {
    if (@bitSizeOf(usize) != 64) @compileError("zigward needs a 64-bit target; use std.heap.smp_allocator or c_allocator here");
}

const page_min = std.heap.page_size_min;
const slab_len = 64 * 1024;
const segment_len = 1024 * 1024;
const slabs_per_segment = segment_len / slab_len;
const words_max = slab_len / 16 / 64;
/// Longest run of slabs in one segment.
const max_medium = (slabs_per_segment - 1) * slab_len;

pub const Problem = enum {
    double_free,
    invalid_pointer,
    wrong_size,
    overflow,
    write_after_free,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .double_free => "double free",
            .invalid_pointer => "free or resize of a pointer this allocator didn't return",
            .wrong_size => "free or resize with a length the allocation doesn't have",
            .overflow => "write past the end of an allocation (or a wrong length or alignment on free)",
            .write_after_free => "write to memory after it was freed",
        };
    }
};

pub const Report = struct {
    problem: Problem,
    address: usize,
    len: usize,
    /// Return address of the call that noticed it.
    caller: usize,
};

pub const Config = struct {
    /// Eight secret bytes after every allocation, checked on free and resize.
    /// They depend on the address and the alignment, so a wrong length or
    /// alignment fails the check as well.
    canary: bool = true,
    /// Fill this much of a slot when it is freed (0: nothing). Pointers read
    /// from freed memory then fault instead of working by luck.
    poison: usize = 64,
    /// Check that fill before the slot is handed out again.
    verify_poison: bool = true,
    /// Put guard pages around allocations with their own mapping.
    guard_pages: bool = true,
    /// About one in this many small allocations gets a page of its own that
    /// faults on any use after free or past the end (0: none). Costs nothing
    /// on the fast path and about 1.5 pages of address space each.
    sample_every: u32 = 8192,
    /// Bytes of a slab to go through at least before reusing freed slots.
    /// Longer finds more stale pointers;
    /// shorter uses less memory, which adds up as every thread has a slab for
    /// every size it uses.
    reuse_window: usize = 4 * 1024,
    /// Free slabs to keep before giving their pages back to the system, or a
    /// quarter of what medium allocations use if that is more.
    retain_slabs: usize = 16,
    /// Called on a detected problem. If it returns, the allocator leaves the
    /// memory alone (it leaks) and carries on. It must not use this allocator.
    /// Null panics.
    on_problem: ?*const fn (Report) void = null,
};

pub const Stats = struct {
    /// Live small and medium allocations.
    live: usize,
    /// Slabs in use, and segments mapped.
    slabs: usize,
    segments: usize,
    /// Live allocations with their own mapping, and their bytes.
    huge: usize,
    huge_bytes: usize,
};

const poison_byte = 0xDF;
const canary_len = 8;
/// Slots a pass covers at least, however big they are.
const min_window = 2;

const Kind = enum(u8) { free, small, medium, interior };

const Slab = struct {
    kind: Kind = .free,
    class: u8 = 0,
    /// In its heap's queue of slabs with room (the current one is not).
    queued: bool = false,
    /// `harvest` found a slot freed by two threads at once; `drain` reports.
    freed_twice: bool = false,
    /// A pass over it ended with too little room to go on.
    full: bool = false,
    word: u8 = 0,
    words: u8 = 0,
    /// Slots below this were handed out before, so a free one holds the poison.
    touched: u32 = 0,
    /// Slots a pass covers at least.
    window: u32 = 0,
    /// Where this pass ends.
    end: u32 = 0,
    /// Slabs in the run, for a medium allocation.
    run: u8 = 0,
    slot: u32 = 0,
    reciprocal: u32 = 0,
    capacity: u32 = 0,
    /// Slots handed out, those other threads freed included until `drain`
    /// takes in their count.
    used: u32 = 0,
    /// Slots of `word` still to hand out in this pass.
    avail: u64 = 0,
    base: usize = 0,
    owner: *Heap = undefined,
    prev: ?*Slab = null,
    next: ?*Slab = null,
    remote_next: ?*Slab = null,
    /// Frees by other threads that `drain` hasn't taken in. The thread that
    /// raises it from 0 queues the slab; the others don't touch the slab
    /// after raising it. `used` can't reach 0 before all of them are taken
    /// in, so a slab with `used` 0 is one no other thread will touch.
    remote_count: std.atomic.Value(u32) = .init(0),
    live: [words_max]u64 = @splat(0),
    remote: [words_max]std.atomic.Value(u64) = @splat(.init(0)),

    fn wordMask(s: *const Slab, w: usize) u64 {
        const left = s.end - w * 64;
        return if (left >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(left)) - 1;
    }

    /// Makes the slots other threads freed in one word available. `used`
    /// follows in `drain`.
    inline fn harvest(s: *Slab, w: usize) void {
        if (s.remote[w].load(.monotonic) == 0) return;
        const freed = s.remote[w].swap(0, .acquire);
        const extra = freed & ~s.live[w];
        if (extra != 0) {
            // Its owner freed the slot at the same moment. That count must
            // not make the slab look emptier than it is.
            @branchHint(.cold);
            s.used += @popCount(extra);
            s.freed_twice = true;
        }
        s.storeLive(w, s.live[w] & ~freed);
    }

    /// Makes it an empty slab of `class`.
    fn init(s: *Slab, class: usize, owner: *Heap, window: usize) void {
        const slot: u32 = @intCast(classes.size(class));
        s.kind = .small;
        s.class = @intCast(class);
        s.queued = false;
        s.touched = 0;
        s.word = 0;
        s.freed_twice = false;
        s.run = 1;
        s.slot = slot;
        s.reciprocal = @intCast((@as(u64, 1 << 32) + slot - 1) / slot);
        s.capacity = slab_len / slot;
        s.words = @intCast((s.capacity + 63) / 64);
        s.window = @min(s.capacity, @max(min_window, window / slot));
        s.used = 0;
        s.owner = owner;
        s.prev = null;
        s.next = null;
        for (s.live[0..s.words], s.remote[0..s.words]) |*l, *f| {
            l.* = 0;
            f.* = .init(0);
        }
        s.startPass();
    }

    /// Atomic only so other threads may read their own slot's bit.
    inline fn storeLive(s: *Slab, w: usize, value: u64) void {
        @atomicStore(u64, &s.live[w], value, .monotonic);
    }

    /// A pass covers twice what is in use, so at least half of it is free,
    /// and the memory touched follows the memory needed.
    fn startPass(s: *Slab) void {
        s.full = false;
        s.end = @min(s.capacity, @max(s.window, 2 * s.used));
        s.harvest(0);
        s.word = 0;
        s.avail = ~s.live[0] & s.wordMask(0);
    }

    /// Moves to the next word with room, starting over at the end of a pass
    /// that left part of the slab out. False at the end of the slab.
    fn advance(s: *Slab) bool {
        var w: usize = s.word;
        while (true) {
            while ((w + 1) * 64 < s.end) {
                w += 1;
                s.harvest(w);
                s.word = @intCast(w);
                s.avail = ~s.live[w] & s.wordMask(w);
                if (s.avail != 0) return true;
            }
            if (s.end == s.capacity) return false;
            s.startPass();
            if (s.avail != 0) return true;
            w = 0;
        }
    }
};

const Queue = struct {
    first: ?*Slab = null,
    last: ?*Slab = null,

    fn push(q: *Queue, s: *Slab) void {
        assert(!s.queued);
        s.queued = true;
        s.next = null;
        s.prev = q.last;
        if (q.last) |l| l.next = s else q.first = s;
        q.last = s;
    }

    fn remove(q: *Queue, s: *Slab) void {
        assert(s.queued);
        s.queued = false;
        if (s.prev) |p| p.next = s.next else q.first = s.next;
        if (s.next) |n| n.prev = s.prev else q.last = s.prev;
        s.prev = null;
        s.next = null;
    }
};

/// A slab nobody may allocate from: `avail` is 0, so the fast path falls
/// through to `refill` without a null check of its own.
var no_slab: Slab = .{};

const Heap = struct {
    current: [classes.count]*Slab = @splat(&no_slab),
    queues: [classes.count]Queue = @splat(.{}),
    /// Taken off `pending` but not drained yet.
    backlog: ?*Slab = null,
    /// Allocations until the next sample.
    countdown: u32 = 0,
    random: u32 = 0,
    /// Slabs with slots other threads freed.
    pending: std.atomic.Value(?*Slab) align(std.atomic.cache_line) = .init(null),
    /// Its thread is gone, so whoever queues a slab drains it, under `mutex`.
    parked: std.atomic.Value(bool) = .init(false),
    mutex: std.atomic.Mutex align(std.atomic.cache_line) = .unlocked,
    next_idle: ?*Heap = null,
};

const Segment = struct {
    /// Bit n: slab n is free. Guarded by the global lock.
    free: u16,
    /// Bit n: slab n holds old contents, not zeroed pages.
    dirty: u16,
    prev: ?*Segment,
    next: ?*Segment,
    /// Every segment, for `stats`.
    all_prev: ?*Segment,
    all_next: ?*Segment,
    slabs: [slabs_per_segment]Slab,

    comptime {
        assert(@sizeOf(Segment) <= slab_len);
    }
};

const all_free: u16 = 0xFFFE;

const Huge = struct {
    magic: usize,
    /// The whole mapping, guards included.
    map_len: usize,
    offset: usize,
    len: usize,
    alignment: u8,
};

/// One bit per megabyte of address space: the segments that are ours. It is
/// never written except there, so only the few pages in use take up memory.
const address_bits = if (builtin.os.tag == .windows or builtin.cpu.arch == .x86_64) 47 else 48;
const map_words = 1 << (address_bits - 20 - 6);

/// Whether a thread's heap can be returned when the thread exits.
const exit_hook = builtin.link_libc and builtin.os.tag != .windows and !builtin.single_threaded;
const shared_heaps = !exit_hook and !builtin.single_threaded;
const max_heaps = 128;

/// One allocator per configuration and process; all state is global.
pub fn Ward(comptime config: Config) type {
    return struct {
        pub const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &vtable };
        pub const vtable: std.mem.Allocator.VTable = .{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        };

        const canary_room = if (config.canary) canary_len else 0;
        const Self = @This();

        threadlocal var tls_heap: ?*Heap = null;
        threadlocal var tls_index: u32 = 0;

        var lock_state: std.atomic.Mutex = .unlocked;
        var secret: usize = 0;
        /// Segments with a free slab.
        var open: ?*Segment = null;
        var all: ?*Segment = null;
        var segment_map: [map_words]u64 = @splat(0);
        var segment_count: usize = 0;
        var free_dirty: usize = 0;
        var free_slabs: usize = 0;
        var used_slabs: usize = 0;
        /// Slabs in medium allocations.
        var medium_slabs: std.atomic.Value(usize) = .init(0);
        var idle: ?*Heap = null;
        var heap_block: []u8 = &.{};
        var shared: [if (shared_heaps) max_heaps else 0]Heap = @splat(.{});
        var shared_count: u32 = 0;
        var samples: sample.Pool = .{};
        var sample_lock: std.atomic.Mutex = .unlocked;
        var huge_live: std.atomic.Value(usize) = .init(0);
        var huge_bytes: std.atomic.Value(usize) = .init(0);
        var exit_key: if (exit_hook) std.c.pthread_key_t else void = undefined;
        var exit_key_ready: bool = false;

        // ---- entry points ------------------------------------------------

        fn alloc(_: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const need = sizeNeeded(len, alignment) orelse return null;
            if (need > classes.max_small) {
                @branchHint(.unlikely);
                return allocBig(len, need, alignment);
            }
            const class = classes.index(need);
            const h = takeHeap() orelse return null;
            defer dropHeap(h);
            while (true) {
                var s = h.current[class];
                if (s.avail == 0) {
                    if (config.sample_every != 0) if (trySample(h, len, alignment, ra)) |p| return p;
                    if (!s.advance()) {
                        s = refill(h, class) orelse return null;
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
                    if (!poisonIntact(p, s.slot)) {
                        @branchHint(.cold);
                        // The slot stays out of use: whoever wrote may write again.
                        report(.write_after_free, @intFromPtr(p), s.slot, ra);
                        continue;
                    }
                }
                setCanary(p, len, alignment);
                return p;
            }
        }

        fn free(_: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
            const need = sizeNeeded(memory.len, alignment) orelse
                return report(.wrong_size, @intFromPtr(memory.ptr), memory.len, ra);
            if (need > max_medium) {
                @branchHint(.unlikely);
                return freeHuge(memory, alignment, ra);
            }
            const s = check(memory, alignment, ra, .free) orelse return;
            if (s.kind != .small) {
                @branchHint(.unlikely);
                return freeMedium(s, memory, ra);
            }
            const index = slotIndex(s, @intFromPtr(memory.ptr));
            const w = index / 64;
            const mask = @as(u64, 1) << @intCast(index % 64);
            const h = takeHeap() orelse return;
            defer dropHeap(h);
            if (s.owner == h) {
                @branchHint(.likely);
                // Another thread may have freed it first.
                if (s.live[w] & mask == 0 or s.remote[w].load(.monotonic) & mask != 0) {
                    @branchHint(.cold);
                    return report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
                }
                fillPoison(memory.ptr, s.slot);
                s.storeLive(w, s.live[w] & ~mask);
                s.used -= 1;
                if (s.full or (s.used == 0 and s.queued)) {
                    @branchHint(.unlikely);
                    settle(h, s);
                    drain(h, 32);
                }
                return;
            }
            const gone = @atomicLoad(u64, &s.live[w], .monotonic) & mask == 0 or s.remote[w].load(.monotonic) & mask != 0;
            // The fill comes first: past `fetchOr` the slot is the owner's.
            if (!gone) fillPoison(memory.ptr, s.slot);
            if (gone or s.remote[w].fetchOr(mask, .seq_cst) & mask != 0) {
                @branchHint(.cold);
                return report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
            }
            const owner = s.owner;
            if (s.remote_count.fetchAdd(1, .acq_rel) != 0) return;
            var head = owner.pending.load(.monotonic);
            while (true) {
                s.remote_next = head;
                head = owner.pending.cmpxchgWeak(head, s, .seq_cst, .monotonic) orelse break;
            }
            if (shared_heaps or owner.parked.load(.seq_cst)) drainParked(owner);
        }

        fn resize(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
            const need = sizeNeeded(memory.len, alignment) orelse return false;
            const new_need = sizeNeeded(new_len, alignment) orelse return false;
            if (need > max_medium) return resizeHuge(memory, alignment, new_len, new_need, ra);
            const s = check(memory, alignment, ra, .resize) orelse return false;
            const room: usize = s.slot;
            // Shrinking below half would keep memory the caller gave up.
            if (new_need > room or (new_need <= room / 2 and room > 64)) return false;
            setCanary(memory.ptr, new_len, alignment);
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            if (resize(ctx, memory, alignment, new_len, ra)) return memory.ptr;
            return remapHuge(memory, alignment, new_len, ra);
        }

        /// Runs once per word of slots, not per allocation, and counts for as
        /// many allocations as a word gives out at most.
        fn trySample(h: *Heap, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            if (h.countdown > 64) {
                h.countdown -= 64;
                return null;
            }
            const first = h.random == 0;
            if (first) h.random = @truncate(std.hash.int(@as(u64, secret ^ @intFromPtr(h))) | 1);
            h.random = h.random *% 1664525 +% 1013904223;
            h.countdown = (h.random >> 8) % (2 * config.sample_every) + 1;
            if (first) return null;
            spinLock(&sample_lock);
            defer sample_lock.unlock();
            return samples.alloc(len, alignment, ra);
        }

        /// What is known about a faulting address, for a crash handler: the
        /// sampled allocation it belongs to, if any. Takes no lock, since the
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
            report(problem, @intFromPtr(memory.ptr), memory.len, ra);
            return true;
        }

        // ---- checks ------------------------------------------------------

        /// Bytes a slot must have, null if `len` is absurd.
        inline fn sizeNeeded(len: usize, alignment: Alignment) ?usize {
            if (len > std.math.maxInt(usize) / 4) return null;
            const need = @max(len + canary_room, 1);
            const a = alignment.toByteUnits();
            if (a <= 16) return need;
            // A slot whose size is a power of two is aligned to it.
            if (a > slab_len) return @max(need, max_medium + 1);
            const pow = std.math.ceilPowerOfTwoAssert(usize, @max(need, a));
            // Slabs align a run of them, whatever its length.
            return if (pow > classes.max_small) @max(need, classes.max_small + 1) else pow;
        }

        inline fn inSegment(address: usize) bool {
            const number = address / segment_len;
            return number / 64 < map_words and
                @atomicLoad(u64, &segment_map[number / 64], .monotonic) >> @intCast(number % 64) & 1 != 0;
        }

        inline fn slotIndex(s: *const Slab, address: usize) usize {
            return ((address - s.base) *% @as(usize, s.reciprocal)) >> 32;
        }

        /// The slab `memory` was allocated from, or null after reporting why
        /// it can't be what this allocator returned.
        inline fn check(memory: []u8, alignment: Alignment, ra: usize, comptime use: enum { free, resize }) ?*Slab {
            const address = @intFromPtr(memory.ptr);
            const segment: *Segment = @ptrFromInt(address & ~@as(usize, segment_len - 1));
            if (!inSegment(address)) {
                @branchHint(.cold);
                switch (use) {
                    .free => if (freeSample(memory, alignment, ra)) return null,
                    // Samples don't resize; the caller moves to a new one.
                    .resize => if (samples.find(address) != null) return null,
                }
                report(.invalid_pointer, address, memory.len, ra);
                return null;
            }
            const s = &segment.slabs[(address & (segment_len - 1)) / slab_len];
            const live = s.kind == .small or s.kind == .medium;
            const index = if (live) slotIndex(s, address) else 0;
            if (!live or index * s.slot != address - s.base or index >= s.capacity) {
                @branchHint(.cold);
                const freed = s.kind == .free and address >= @intFromPtr(segment) + slab_len;
                report(if (freed) .double_free else .invalid_pointer, address, memory.len, ra);
                return null;
            }
            if (memory.len + canary_room > s.slot) {
                @branchHint(.cold);
                report(.wrong_size, address, memory.len, ra);
                return null;
            }
            if (config.canary and !canaryIntact(memory, alignment)) {
                @branchHint(.cold);
                const mask = @as(u64, 1) << @intCast(index % 64);
                const gone = @atomicLoad(u64, &s.live[index / 64], .monotonic) & mask == 0 or
                    s.remote[index / 64].load(.monotonic) & mask != 0;
                report(if (gone) .double_free else .overflow, address, memory.len, ra);
                return null;
            }
            return s;
        }

        inline fn canary(end: usize, alignment: Alignment) u64 {
            return @as(u64, secret ^ end) ^ (@as(u64, @intFromEnum(alignment)) << 56) | 1;
        }

        inline fn setCanary(p: [*]u8, len: usize, alignment: Alignment) void {
            if (!config.canary) return;
            std.mem.writeInt(u64, p[len..][0..8], canary(@intFromPtr(p) + len, alignment), .little);
        }

        inline fn canaryIntact(memory: []u8, alignment: Alignment) bool {
            const found = std.mem.readInt(u64, memory.ptr[memory.len..][0..8], .little);
            return found == canary(@intFromPtr(memory.ptr) + memory.len, alignment);
        }

        const Chunk = @Vector(16, u8);

        /// The stores are volatile so the loop isn't turned into a `memset`
        /// call, which costs more than the few stores themselves.
        inline fn fillPoison(p: [*]u8, slot: usize) void {
            if (config.poison == 0) return;
            const n = @min(slot, comptime std.mem.alignForward(usize, config.poison, 16));
            var i: usize = 0;
            while (i < n) : (i += 16) {
                @as(*volatile Chunk, @ptrCast(@alignCast(p + i))).* = @splat(poison_byte);
            }
        }

        inline fn poisonIntact(p: [*]const u8, slot: usize) bool {
            const n = @min(slot, comptime std.mem.alignForward(usize, config.poison, 16));
            var diff: Chunk = @splat(0);
            var i: usize = 0;
            while (i < n) : (i += 16) {
                diff |= @as(*const Chunk, @ptrCast(@alignCast(p + i))).* ^ @as(Chunk, @splat(poison_byte));
            }
            return @reduce(.Or, diff) == 0;
        }

        noinline fn report(problem: Problem, address: usize, len: usize, ra: usize) void {
            @branchHint(.cold);
            if (config.on_problem) |f| return f(.{ .problem = problem, .address = address, .len = len, .caller = ra });
            std.debug.panicExtra(ra, "zigward: {s} (address 0x{x}, length {d})", .{ problem.text(), address, len });
        }

        // ---- heaps -------------------------------------------------------

        inline fn takeHeap() ?*Heap {
            if (shared_heaps) return lockShared();
            if (tls_heap) |h| {
                @branchHint(.likely);
                return h;
            }
            return adoptHeap();
        }

        inline fn dropHeap(h: *Heap) void {
            if (!shared_heaps) return;
            h.mutex.unlock();
            if (h.pending.load(.monotonic) != null) drainParked(h);
        }

        fn lockShared() ?*Heap {
            var n = @atomicLoad(u32, &shared_count, .monotonic);
            if (n == 0) {
                @branchHint(.unlikely);
                lock();
                initSecret();
                unlock();
                n = @intCast(@min(std.Thread.getCpuCount() catch 16, max_heaps));
                @atomicStore(u32, &shared_count, n, .monotonic);
            }
            var tries: u32 = 0;
            while (true) : (tries += 1) {
                if (tries > n) std.Thread.yield() catch {};
                const h = &shared[tls_index % n];
                if (h.mutex.tryLock()) {
                    @branchHint(.likely);
                    return h;
                }
                tls_index = (tls_index + 1) % n;
            }
        }

        /// A heap for a thread that has none: one a finished thread left, or
        /// a new one.
        noinline fn adoptHeap() ?*Heap {
            const h = blk: {
                lock();
                defer unlock();
                initSecret();
                if (idle) |h| {
                    idle = h.next_idle;
                    break :blk h;
                }
                if (heap_block.len < @sizeOf(Heap)) {
                    const n = std.mem.alignForward(usize, 16 * @sizeOf(Heap), slab_len);
                    heap_block = (os.map(n, .fromByteUnits(page_min)) orelse return null)[0..n];
                }
                const h: *Heap = @ptrCast(@alignCast(heap_block.ptr));
                heap_block = heap_block[@sizeOf(Heap)..];
                h.* = .{};
                break :blk h;
            };
            if (h.parked.load(.monotonic)) {
                spinLock(&h.mutex);
                h.parked.store(false, .seq_cst);
                h.mutex.unlock();
            }
            tls_heap = h;
            if (exit_hook) {
                lock();
                if (!exit_key_ready) exit_key_ready = std.c.pthread_key_create(&exit_key, threadExit) == .SUCCESS;
                const ready = exit_key_ready;
                unlock();
                if (ready) _ = std.c.pthread_setspecific(exit_key, h);
            }
            return h;
        }

        fn threadExit(p: *anyopaque) callconv(.c) void {
            const h: *Heap = @ptrCast(@alignCast(p));
            // A later destructor that allocates adopts a heap again.
            tls_heap = null;
            drain(h, all_slabs);
            for (&h.current, &h.queues) |*current, *queue| {
                const s = current.*;
                // One still in use stays: queueing it halfway through a word
                // would make its untouched slots look written to.
                if (s != &no_slab and s.used == 0) {
                    current.* = &no_slab;
                    releaseSlabs(s, 1);
                }
                var next = queue.first;
                while (next) |x| {
                    next = x.next;
                    if (x.used != 0) continue;
                    queue.remove(x);
                    releaseSlabs(x, 1);
                }
            }
            // A slab queued before this is seen here, one after it by the
            // thread that queues it.
            h.parked.store(true, .seq_cst);
            drainParked(h);
            lock();
            defer unlock();
            h.next_idle = idle;
            idle = h;
        }

        /// Finds a slab with room once the current one's pass has ended.
        noinline fn refill(h: *Heap, class: usize) ?*Slab {
            const old = h.current[class];
            drain(h, 32);
            if (old != &no_slab) {
                h.current[class] = &no_slab;
                // Too little room is not worth a pass; `settle` brings it back.
                if (hasRoom(old)) h.queues[class].push(old) else old.full = true;
            }
            const s = if (h.queues[class].first) |s| blk: {
                h.queues[class].remove(s);
                s.startPass();
                if (s.avail == 0) assert(s.advance());
                break :blk s;
            } else newSlab(h, class) orelse return null;
            h.current[class] = s;
            return s;
        }

        inline fn hasRoom(s: *const Slab) bool {
            return s.capacity -| s.used >= @max(1, s.capacity / 8);
        }

        /// Takes in slabs other threads freed slots of, a bounded number so
        /// that no single allocation pays for a long backlog.
        fn drain(h: *Heap, limit: usize) void {
            for (0..limit) |_| {
                if (h.backlog == null) {
                    if (h.pending.load(.seq_cst) == null) return;
                    h.backlog = h.pending.swap(null, .acquire);
                }
                const s = h.backlog.?;
                h.backlog = s.remote_next;
                // Releases `remote_next`: from here on another thread may queue it again.
                const count = s.remote_count.swap(0, .acq_rel);
                for (0..s.words) |w| s.harvest(w);
                s.used -|= count;
                if (s.freed_twice) {
                    @branchHint(.cold);
                    s.freed_twice = false;
                    report(.double_free, s.base, s.slot, @returnAddress());
                }
                settle(h, s);
            }
        }

        const all_slabs = std.math.maxInt(usize);

        /// Takes in everything other threads freed that this thread
        /// allocated, and gives empty slabs back. Allocating and freeing do
        /// it bit by bit; call this in a thread that is about to be idle for
        /// long after handing a lot of memory to others.
        pub fn collect() void {
            if (!shared_heaps) {
                if (tls_heap) |h| drain(h, all_slabs);
                return;
            }
            for (&shared) |*h| drainParked(h);
        }

        /// A thread that frees into a shared heap may hold another one, so it
        /// must not wait. Without sharing it holds none: it waits, and so
        /// can't miss a slab while the heap changes hands. (No law covers
        /// this: it shows only when three threads meet within nanoseconds.)
        fn enterParked(h: *Heap) bool {
            if (shared_heaps) return h.mutex.tryLock();
            spinLock(&h.mutex);
            return true;
        }

        /// Drains a heap whose thread is gone, or a shared one nobody holds
        /// (its holder looks again when it lets go).
        noinline fn drainParked(h: *Heap) void {
            while (h.pending.load(.seq_cst) != null) {
                if (!enterParked(h)) return;
                defer h.mutex.unlock();
                if (!shared_heaps and !h.parked.load(.acquire)) return;
                drain(h, all_slabs);
            }
        }

        /// Puts a slab where its room says it belongs after a free.
        noinline fn settle(h: *Heap, s: *Slab) void {
            if (h.current[s.class] == s) return;
            const queue = &h.queues[s.class];
            if (s.full and hasRoom(s)) {
                s.full = false;
                queue.push(s);
            }
            // Keep one, so a loop around an empty slab doesn't thrash.
            if (s.used == 0 and s.queued and queue.first != queue.last) {
                queue.remove(s);
                releaseSlabs(s, 1);
            }
        }

        fn newSlab(h: *Heap, class: usize) ?*Slab {
            const s, _ = blk: {
                lock();
                defer unlock();
                break :blk takeSlabs(1) orelse return null;
            };
            s.init(class, h, config.reuse_window);
            return s;
        }

        // ---- slabs -------------------------------------------------------

        fn spinLock(mutex: *std.atomic.Mutex) void {
            var spins: u32 = 0;
            while (!mutex.tryLock()) {
                spins += 1;
                if (spins < 64) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
            }
        }

        fn lock() void {
            spinLock(&lock_state);
        }

        fn unlock() void {
            lock_state.unlock();
        }

        fn initSecret() void {
            if (secret == 0) @atomicStore(usize, &secret, os.secret() | 2, .release);
        }

        fn bitOf(n: usize) u64 {
            return @as(u64, 1) << @intCast(n % 64);
        }

        fn runMask(first: usize, n: usize) u16 {
            return @intCast(((@as(u32, 1) << @intCast(n)) - 1) << @intCast(first));
        }

        /// Takes `n` neighbouring slabs, and tells whether they hold old
        /// contents. Needs the lock.
        fn takeSlabs(n: usize) ?struct { *Slab, bool } {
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
        fn releaseSlabs(first: *Slab, n: usize) void {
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

        noinline fn allocBig(len: usize, need: usize, alignment: Alignment) ?[*]u8 {
            if (need > max_medium) return allocHuge(len, alignment);
            const n = (need + slab_len - 1) / slab_len;
            lock();
            defer unlock();
            initSecret();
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
            setCanary(p, len, alignment);
            return p;
        }

        noinline fn freeMedium(s: *Slab, memory: []u8, ra: usize) void {
            // Of two threads freeing it at once, one gets the bit.
            if (@atomicRmw(u64, &s.live[0], .Xchg, 0, .acq_rel) == 0) {
                return report(.double_free, @intFromPtr(memory.ptr), memory.len, ra);
            }
            fillPoison(memory.ptr, s.slot);
            _ = medium_slabs.fetchSub(s.run, .monotonic);
            releaseSlabs(s, s.run);
        }

        // ---- huge: a mapping of its own ----------------------------------

        /// Mapping: header page, guard page, data (its end against the last
        /// guard, as far as the alignment allows), guard page.
        noinline fn allocHuge(len: usize, alignment: Alignment) ?[*]u8 {
            if (@atomicLoad(usize, &secret, .acquire) == 0) {
                lock();
                initSecret();
                unlock();
            }
            const page = std.heap.pageSize();
            const guard = if (config.guard_pages) page else 0;
            const a = alignment.toByteUnits();
            const data = std.mem.alignForward(usize, len + canary_room, page);
            const front = @max(page + guard, a);
            const map_len = front + data + guard;
            const base = os.map(map_len, .fromByteUnits(@max(page, a))) orelse return null;
            const slack = data - (len + canary_room);
            // Without a front guard page there is nothing to separate.
            const offset = front + std.mem.alignBackward(usize, slack, @max(a, 16));
            const p = base + offset;
            const header = headerOf(p, page, guard);
            header.* = .{
                .magic = secret ^ @intFromPtr(header),
                .map_len = map_len,
                .offset = offset,
                .len = len,
                .alignment = @intFromEnum(alignment),
            };
            if (guard != 0) {
                _ = os.protect(@alignCast(base[front - guard ..][0..guard]), .none);
                _ = os.protect(@alignCast(base[map_len - guard ..][0..guard]), .none);
            }
            setCanary(p, len, alignment);
            _ = huge_live.fetchAdd(1, .monotonic);
            _ = huge_bytes.fetchAdd(len, .monotonic);
            return p;
        }

        /// The header is the page before the front guard.
        inline fn headerOf(p: [*]u8, page: usize, guard: usize) *Huge {
            const data = std.mem.alignBackward(usize, @intFromPtr(p), page);
            return @ptrFromInt(data - guard - page);
        }

        fn checkHuge(memory: []u8, alignment: Alignment, ra: usize) ?*Huge {
            const page = std.heap.pageSize();
            const guard = if (config.guard_pages) page else 0;
            const address = @intFromPtr(memory.ptr);
            if (inSegment(address)) {
                report(.wrong_size, address, memory.len, ra);
                return null;
            }
            const header = headerOf(memory.ptr, page, guard);
            const problem: Problem = if (header.magic != secret ^ @intFromPtr(header))
                .invalid_pointer
            else if (header.len != memory.len or header.alignment != @intFromEnum(alignment))
                .wrong_size
            else if (config.canary and !canaryIntact(memory, alignment))
                .overflow
            else
                return header;
            report(problem, address, memory.len, ra);
            return null;
        }

        noinline fn freeHuge(memory: []u8, alignment: Alignment, ra: usize) void {
            const header = checkHuge(memory, alignment, ra) orelse return;
            _ = huge_live.fetchSub(1, .monotonic);
            _ = huge_bytes.fetchSub(memory.len, .monotonic);
            const map_len = header.map_len;
            const base = memory.ptr - header.offset;
            header.magic = 0;
            os.unmap(@alignCast(base[0..map_len]));
        }

        fn resizeHuge(memory: []u8, alignment: Alignment, new_len: usize, new_need: usize, ra: usize) bool {
            const header = checkHuge(memory, alignment, ra) orelse return false;
            if (new_need <= max_medium) return false;
            const guard = if (config.guard_pages) std.heap.pageSize() else 0;
            const room = header.map_len - guard - header.offset - canary_room;
            if (new_len > room or new_len < room / 2) return false;
            _ = huge_bytes.fetchAdd(new_len -% memory.len, .monotonic);
            header.len = new_len;
            setCanary(memory.ptr, new_len, alignment);
            return true;
        }

        /// Grows a mapping by moving its pages instead of copying them.
        fn remapHuge(memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const need = sizeNeeded(memory.len, alignment) orelse return null;
            const new_need = sizeNeeded(new_len, alignment) orelse return null;
            if (builtin.os.tag != .linux or need <= max_medium or new_need <= max_medium) return null;
            const page = std.heap.pageSize();
            if (alignment.toByteUnits() > page) return null;
            const header = checkHuge(memory, alignment, ra) orelse return null;
            const guard = if (config.guard_pages) page else 0;
            const old_len = header.map_len;
            const offset = header.offset;
            const map_len = std.mem.alignForward(usize, offset + new_len + canary_room, page) + guard;
            const base = memory.ptr - offset;
            // `mremap` moves one mapping, so the guards must be ordinary
            // pages again for a moment.
            if (guard != 0) {
                const back = os.protect(@alignCast(base[page..][0..guard]), .read_write) and
                    os.protect(@alignCast(base[old_len - guard ..][0..guard]), .read_write);
                if (!back) {
                    _ = os.protect(@alignCast(base[page..][0..guard]), .none);
                    return null;
                }
            }
            const moved: ?[*]u8 = if (std.posix.mremap(@alignCast(base), old_len, map_len, .{ .MAYMOVE = true }, null)) |m| m.ptr else |_| null;
            const now = moved orelse base;
            const now_len = if (moved != null) map_len else old_len;
            if (guard != 0) {
                _ = os.protect(@alignCast(now[page..][0..guard]), .none);
                _ = os.protect(@alignCast(now[now_len - guard ..][0..guard]), .none);
            }
            if (moved == null) return null;
            const new_header: *Huge = @ptrCast(@alignCast(now));
            new_header.magic = secret ^ @intFromPtr(new_header);
            new_header.map_len = map_len;
            new_header.len = new_len;
            _ = huge_bytes.fetchAdd(new_len -% memory.len, .monotonic);
            setCanary(now + offset, new_len, alignment);
            return now + offset;
        }

        // ---- inspection --------------------------------------------------

        /// Counts what is allocated. Only exact while no other thread uses
        /// the allocator.
        pub fn stats() Stats {
            lock();
            defer unlock();
            var live: usize = samples.live;
            var segment = all;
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
                .slabs = used_slabs,
                .segments = segment_count,
                .huge = huge_live.load(.monotonic),
                .huge_bytes = huge_bytes.load(.monotonic),
            };
        }
    };
}
