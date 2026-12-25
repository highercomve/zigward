//! The plain data everything else works on: segments, slabs and heaps, and how
//! one slab is handed out in passes. `ward.zig` explains the layout.

const std = @import("std");
const classes = @import("classes.zig");
const assert = std.debug.assert;

pub const slab_len = 64 * 1024;
pub const segment_len = 1024 * 1024;
pub const slabs_per_segment = segment_len / slab_len;
const words_max = slab_len / 16 / 64;
/// Longest run of slabs in one segment.
pub const max_medium = (slabs_per_segment - 1) * slab_len;
/// Slots a pass covers at least, however big they are.
const min_window = 2;

/// The bit of slot (or segment) `n` in a word of 64.
pub inline fn bitOf(n: usize) u64 {
    return @as(u64, 1) << @intCast(n % 64);
}

pub const Kind = enum(u8) { free, small, medium, interior };

pub const Slab = struct {
    kind: Kind = .free,
    class: u8 = 0,
    /// In its heap's queue of slabs with room (the current one is not).
    queued: bool = false,
    /// The first 64 bytes hold the fill of a freed medium allocation.
    filled: bool = false,
    /// A pass over it ended with too little room to go on.
    full: bool = false,
    word: u8 = 0,
    words: u8 = 0,
    /// Slots `word` had to hand out, for the sampling rate.
    given: u8 = 0,
    /// One more than a slot `harvest` found freed by two threads at once, for
    /// `drain` to report; 0 for none.
    freed_twice: u32 = 0,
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
    pub inline fn harvest(s: *Slab, w: usize) void {
        if (s.remote[w].load(.monotonic) == 0) return;
        const freed = s.remote[w].swap(0, .acquire);
        const extra = freed & ~s.live[w];
        if (extra != 0) {
            // Its owner freed the slot at the same moment. That count must
            // not make the slab look emptier than it is.
            @branchHint(.cold);
            s.used += @popCount(extra);
            s.freed_twice = @intCast(w * 64 + @ctz(extra) + 1);
        }
        s.storeLive(w, s.live[w] & ~freed);
    }

    /// Makes it an empty slab of `class`. Its kind goes last: until then
    /// `stats` in another thread leaves it alone.
    pub fn init(s: *Slab, class: usize, owner: *Heap, window: usize) void {
        const slot: u32 = @intCast(classes.size(class));
        s.class = @intCast(class);
        s.queued = false;
        s.touched = 0;
        s.freed_twice = 0;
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
        s.setKind(.small);
    }

    pub inline fn setKind(s: *Slab, kind: Kind) void {
        @atomicStore(Kind, &s.kind, kind, .release);
    }

    /// Closes an empty slab to other threads, so it can be given up: with
    /// every slot marked as freed, their late second frees are refused. False
    /// if one is under way: it set its bit when the owner freed the same slot
    /// and will still count it, so the slab must stay until `drain` has both.
    pub fn seal(s: *Slab) bool {
        assert(s.used == 0);
        const words = (s.touched + 63) / 64;
        for (s.remote[0..words], 0..) |*f, w| {
            // The same word the other thread updates: one of the two is first.
            if (f.cmpxchgStrong(0, ~@as(u64, 0), .acq_rel, .monotonic) == null) continue;
            for (s.remote[0..w]) |*sealed| sealed.store(0, .release);
            return false;
        }
        return true;
    }

    pub inline fn slotIndex(s: *const Slab, address: usize) usize {
        return ((address - s.base) *% @as(usize, s.reciprocal)) >> 32;
    }

    /// Whether a slot was freed, by its owner or by another thread. Not proof
    /// against a free happening right now; that takes the bit's own update.
    pub inline fn isFreed(s: *const Slab, w: usize, bit: u64) bool {
        return @atomicLoad(u64, &s.live[w], .monotonic) & bit == 0 or s.remote[w].load(.monotonic) & bit != 0;
    }

    /// Atomic only so other threads may read their own slot's bit.
    pub inline fn storeLive(s: *Slab, w: usize, value: u64) void {
        @atomicStore(u64, &s.live[w], value, .monotonic);
    }

    /// A pass covers twice what is in use, so at least half of it is free,
    /// and the memory touched follows the memory needed.
    pub fn startPass(s: *Slab) void {
        s.full = false;
        s.end = @min(s.capacity, @max(s.window, 2 * s.used));
        s.harvest(0);
        s.setWord(0);
    }

    inline fn setWord(s: *Slab, w: usize) void {
        s.word = @intCast(w);
        s.avail = ~s.live[w] & s.wordMask(w);
        s.given = @popCount(s.avail);
    }

    /// Moves to the next word with room, starting over at the end of a pass
    /// that left part of the slab out. False at the end of the slab.
    pub fn advance(s: *Slab) bool {
        var w: usize = s.word;
        while (true) {
            while ((w + 1) * 64 < s.end) {
                w += 1;
                s.harvest(w);
                s.setWord(w);
                if (s.avail != 0) return true;
            }
            if (s.end == s.capacity) return false;
            s.startPass();
            if (s.avail != 0) return true;
            w = 0;
        }
    }
};

pub const Queue = struct {
    first: ?*Slab = null,
    last: ?*Slab = null,

    pub fn push(q: *Queue, s: *Slab) void {
        assert(!s.queued);
        s.queued = true;
        s.next = null;
        s.prev = q.last;
        if (q.last) |l| l.next = s else q.first = s;
        q.last = s;
    }

    pub fn remove(q: *Queue, s: *Slab) void {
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
pub var no_slab: Slab = .{};

pub const Heap = struct {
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

pub const Segment = struct {
    /// Bit n: slab n is free. Guarded by the global lock.
    free: u16,
    /// Bit n: slab n holds old contents, not zeroed pages.
    dirty: u16,
    /// Its longest run of free slabs: the list it is in.
    run: u8,
    prev: ?*Segment,
    next: ?*Segment,
    /// Every segment, for `stats`.
    all_prev: ?*Segment,
    all_next: ?*Segment,
    slabs: [slabs_per_segment]Slab,

    /// The segment that holds `address`, if `address` is in one.
    pub inline fn of(address: usize) *Segment {
        return @ptrFromInt(address & ~@as(usize, segment_len - 1));
    }

    /// The longest run of ones in `free`.
    pub fn longestRun(free: u16) u8 {
        var left = free;
        var n: u8 = 0;
        while (left != 0) : (n += 1) left &= left >> 1;
        return n;
    }

    /// Which slab of its segment `address` is in.
    pub inline fn slabNumber(address: usize) usize {
        return (address & (segment_len - 1)) / slab_len;
    }

    comptime {
        assert(@sizeOf(Segment) <= slab_len);
    }
};
