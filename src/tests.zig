const std = @import("std");
const builtin = @import("builtin");
const ward = @import("ward.zig");
const os = @import("os.zig");
const testing = std.testing;

var seen: std.atomic.Value(u32) = .init(0);
var last: ward.Problem = undefined;
fn record(r: ward.Report) void {
    last = r.problem;
    _ = seen.fetchAdd(1, .monotonic);
}
// No samples: these tests write past the end on purpose, which in a sampled
// allocation stops the program there and then.
const W = ward.Ward(.{ .on_problem = record, .sample_every = 0 });
const a = W.allocator;

fn expectProblem(p: ward.Problem) !void {
    try testing.expectEqual(1, seen.swap(0, .monotonic));
    try testing.expectEqual(p, last);
}
fn expectClean() !void {
    try testing.expectEqual(0, seen.swap(0, .monotonic));
}

test "std allocator conformance" {
    try std.heap.testAllocator(a);
    try std.heap.testAllocatorAligned(a);
    try std.heap.testAllocatorLargeAlignment(a);
    try std.heap.testAllocatorAlignedShrink(a);
    try expectClean();
}

const sizes = [_]usize{ 1, 7, 8, 9, 24, 100, 120, 121, 500, 4000, 32760, 32761, 70_000, 900_000, 983_032, 983_033, 3_000_000 };

test "overflows-are-found: a write past the end, for every size" {
    for (sizes) |n| {
        const m = a.rawAlloc(n, .@"8", 0).?;
        const old = m[n];
        m[n] ^= 0x55;
        a.rawFree(m[0..n], .@"8", 0);
        try expectProblem(.overflow);
        m[n] = old;
        a.rawFree(m[0..n], .@"8", 0);
        try expectClean();
    }
}

test "bad-frees-are-refused: a double free" {
    for (sizes[0..14]) |n| {
        const m = a.rawAlloc(n, .@"8", 0).?;
        a.rawFree(m[0..n], .@"8", 0);
        a.rawFree(m[0..n], .@"8", 0);
        try expectProblem(.double_free);
    }
}

test "bad-frees-are-refused: a wrong length, a wrong alignment and an inner pointer" {
    for (sizes) |n| {
        if (n < 24) continue;
        const m = a.rawAlloc(n, .@"8", 0).?;
        a.rawFree(m[0 .. n - 1], .@"8", 0);
        try testing.expectEqual(1, seen.swap(0, .monotonic));
        a.rawFree(m[0..n], .@"4", 0);
        try testing.expectEqual(1, seen.swap(0, .monotonic));
        if (n < 900_000) {
            a.rawFree(m[8..n], .@"8", 0);
            try testing.expectEqual(1, seen.swap(0, .monotonic));
        }
        a.rawFree(m[0..n], .@"8", 0);
        try expectClean();
    }
}

test "late-writes-are-found: a write after free, when the slot comes round again" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 65 });
    const b = Own.allocator;
    const m = b.rawAlloc(40, .@"8", 0).?;
    b.rawFree(m[0..40], .@"8", 0);
    m[16] = 1;
    for (0..20_000) |_| {
        const x = b.rawAlloc(40, .@"8", 0).?;
        try testing.expect(x != m or seen.load(.monotonic) == 0);
        b.rawFree(x[0..40], .@"8", 0);
    }
    try expectProblem(.write_after_free);
}

test "no-shared-memory: random use keeps contents, alignment and counts right" {
    const Own = ward.Ward(.{ .on_problem = record, .retain_slabs = 66 });
    const b = Own.allocator;
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    const Item = struct { m: []u8, al: std.mem.Alignment, tag: u8 };
    var items: [600]?Item = @splat(null);
    var live: usize = 0;
    for (0..200_000) |step| {
        const it = &items[random.uintLessThan(usize, items.len)];
        if (it.*) |*i| {
            for ([_]usize{ 0, i.m.len / 2, i.m.len - 1 }) |k| try testing.expectEqual(i.tag, i.m[k]);
            if (random.boolean()) {
                const n = random.intRangeAtMost(usize, 1, i.m.len * 2);
                const keep = @min(n, i.m.len);
                if (b.rawRemap(i.m, i.al, n, 0)) |p| {
                    try testing.expect(i.al.check(@intFromPtr(p)));
                    try testing.expectEqual(i.tag, p[keep - 1]);
                    i.m = p[0..n];
                    @memset(i.m, i.tag);
                }
                continue;
            }
            b.rawFree(i.m, i.al, 0);
            it.* = null;
            live -= 1;
        } else {
            const shift = random.uintLessThan(u5, if (step % 64 == 0) 21 else 13);
            const n = random.intRangeAtMost(usize, 1, @as(usize, 1) << shift);
            const al: std.mem.Alignment = @enumFromInt(random.uintLessThan(u6, if (step % 16 == 0) 18 else 5));
            const p = b.rawAlloc(n, al, 0).?;
            try testing.expect(al.check(@intFromPtr(p)));
            it.* = .{ .m = p[0..n], .al = al, .tag = random.int(u8) };
            @memset(it.*.?.m, it.*.?.tag);
            live += 1;
        }
        if (step % 20_000 == 0) {
            const s = Own.stats();
            try testing.expectEqual(live, s.live + s.huge);
        }
    }
    for (items) |i| if (i) |x| b.rawFree(x.m, x.al, 0);
    const s = Own.stats();
    try testing.expectEqual(0, s.live + s.huge + s.huge_bytes);
    try expectClean();
}

/// Spins, but lets the other thread run if there is only one core.
fn await(value: *std.atomic.Value(usize), wanted: usize) void {
    var spins: u32 = 0;
    while (value.load(.acquire) != wanted) : (spins += 1) {
        if (spins < 1000) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
}

const Mailbox = struct {
    slots: [256]std.atomic.Value(usize) = @splat(.init(0)),
};

fn trader(comptime O: type, box: *Mailbox, seed: u64, failed: *std.atomic.Value(u32)) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (0..150_000) |_| {
        const n = 8 + random.uintLessThan(usize, 600);
        const p = O.allocator.rawAlloc(n, .@"8", 0).?;
        std.mem.writeInt(usize, p[0..8], n, .little);
        p[n - 1] = @truncate(n);
        if (n == 8) std.mem.writeInt(usize, p[0..8], n, .little);
        const old = box.slots[random.uintLessThan(usize, 256)].swap(@intFromPtr(p), .acq_rel);
        if (old != 0) {
            const q: [*]u8 = @ptrFromInt(old);
            const len = std.mem.readInt(usize, q[0..8], .little);
            if (len < 8 or len > 608 or (len > 15 and q[len - 1] != @as(u8, @truncate(len)))) {
                _ = failed.fetchAdd(1, .monotonic);
                return;
            }
            O.allocator.rawFree(q[0..len], .@"8", 0);
        }
    }
}

test "remote-frees-arrive: threads free each other's memory, across generations of threads" {
    const Own = ward.Ward(.{ .on_problem = record, .retain_slabs = 67 });
    var box: Mailbox = .{};
    var failed: std.atomic.Value(u32) = .init(0);
    for (0..6) |round| {
        var threads: [8]std.Thread = undefined;
        for (&threads, 0..) |*t, i| t.* = try .spawn(.{}, trader, .{ Own, &box, round * 100 + i, &failed });
        for (threads) |t| t.join();
        try testing.expectEqual(0, failed.load(.monotonic));
    }
    for (&box.slots) |*slot| {
        const q: [*]u8 = @ptrFromInt(slot.load(.monotonic));
        Own.allocator.rawFree(q[0..std.mem.readInt(usize, q[0..8], .little)], .@"8", 0);
    }
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
}

test "bad-frees-are-refused: two threads freeing the same allocation at once" {
    // The race is the point of it.
    if (builtin.sanitize_thread) return error.SkipZigTest;
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 73 });
    const b = Own.allocator;
    const Racer = struct {
        go: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(usize) = .init(0),
        shared: [*]u8 = undefined,
        const rounds = 20_000;
        const size = 12_000; // four slots a slab, so an error in the count empties it
        fn run(r: *@This()) void {
            for (1..rounds + 1) |n| {
                await(&r.go, n);
                Own.allocator.rawFree(r.shared[0..size], .@"8", 0);
                r.done.store(n, .release);
            }
        }
    };
    var racer: Racer = .{};
    const thread: std.Thread = try .spawn(.{}, Racer.run, .{&racer});
    var kept: [16]?[*]u8 = @splat(null);
    for (1..Racer.rounds + 1) |n| {
        racer.shared = b.rawAlloc(Racer.size, .@"8", 0).?;
        const keep = &kept[n % kept.len];
        if (keep.*) |old| {
            // Whatever else happened, nobody else was given this memory.
            for ([_]usize{ 0, Racer.size / 2, Racer.size - 1 }) |i| try testing.expectEqual(0x3C, old[i]);
            b.rawFree(old[0..Racer.size], .@"8", 0);
        }
        keep.* = b.rawAlloc(Racer.size, .@"8", 0).?;
        @memset(keep.*.?[0..Racer.size], 0x3C);
        racer.go.store(n, .release);
        for (0..n % 64) |_| std.atomic.spinLoopHint();
        b.rawFree(racer.shared[0..Racer.size], .@"8", 0);
        await(&racer.done, n);
    }
    thread.join();
    for (kept) |k| b.rawFree(k.?[0..Racer.size], .@"8", 0);
    Own.collect();
    // Two in one slab before its owner looks are reported as one.
    const reports = seen.swap(0, .monotonic);
    try testing.expect(reports > Racer.rounds / 2 and reports <= Racer.rounds);
    try testing.expectEqual(0, Own.stats().live);
}

test "memory-comes-back: what an idle thread allocated, when it collects" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 74 });
    const items = try std.heap.page_allocator.alloc([*]u8, 20_000);
    defer std.heap.page_allocator.free(items);
    for (items) |*p| p.* = Own.allocator.rawAlloc(500, .@"8", 0).?;
    const Drop = struct {
        fn run(all: [][*]u8) void {
            for (all) |p| Own.allocator.rawFree(p[0..500], .@"8", 0);
        }
    };
    (try std.Thread.spawn(.{}, Drop.run, .{items})).join();
    Own.collect();
    try testing.expectEqual(0, Own.stats().live);
    try testing.expect(Own.stats().slabs <= 2);
    try expectClean();
}

test "bad-frees-are-refused: a huge length on a small pointer" {
    const m = a.rawAlloc(64, .@"8", 0).?;
    a.rawFree(m[0..5_000_000], .@"8", 0);
    try expectProblem(.wrong_size);
    a.rawFree(m[0..64], .@"8", 0);
    try expectClean();
}

test "bad-frees-are-refused: a double free from two threads" {
    const Free = struct {
        fn run(m: []u8) void {
            a.rawFree(m, .@"8", 0);
        }
    };
    // The poison covers the canary of the first and not of the second.
    for ([_]usize{ 24, 64 }) |n| {
        const m = a.rawAlloc(n, .@"8", 0).?[0..n];
        (try std.Thread.spawn(.{}, Free.run, .{m})).join();
        a.rawFree(m, .@"8", 0);
        try expectProblem(.double_free);
    }
}

test "bad-frees-are-refused: resizing a sample or a foreign pointer" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 64, .retain_slabs = 72 });
    const b = Own.allocator;
    var sampled: usize = 0;
    for (0..20_000) |_| {
        const p = b.rawAlloc(40, .@"8", 0).?;
        if (Own.sampleAt(@intFromPtr(p)) != null) {
            sampled += 1;
            // Refused, so the caller moves it; nothing wrong with asking.
            try testing.expect(!b.rawResize(p[0..40], .@"8", 41, 0));
            try expectClean();
        }
        b.rawFree(p[0..40], .@"8", 0);
    }
    try testing.expect(sampled > 0);
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
    var foreign: [40]u8 align(8) = undefined;
    try testing.expect(!b.rawResize(&foreign, .@"8", 41, 0));
    try expectProblem(.invalid_pointer);
    b.rawFree(&foreign, .@"8", 0);
    try expectProblem(.invalid_pointer);
}

// Slabs that hold `count` live allocations of `size` made by a thread that
// has exited must come back once another thread has freed them all.
test "memory-comes-back: a finished thread's allocations" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 69 });
    const count = 40_000;
    const items = try std.heap.page_allocator.alloc([*]u8, count);
    defer std.heap.page_allocator.free(items);
    const Make = struct {
        fn run(out: [][*]u8) void {
            for (out, 0..) |*p, i| p.* = Own.allocator.rawAlloc(100 + i % 900, .@"8", 0).?;
        }
    };
    // So this thread has a heap and doesn't take over the finished one's.
    Own.allocator.rawFree(Own.allocator.rawAlloc(8, .@"8", 0).?[0..8], .@"8", 0);
    for (0..3) |_| {
        (try std.Thread.spawn(.{}, Make.run, .{items})).join();
        try testing.expectEqual(count, Own.stats().live);
        // Every other one first, so many slabs are half empty at once.
        for ([_]usize{ 0, 1 }) |odd| {
            for (items, 0..) |p, i| if (i / 900 % 2 == odd) Own.allocator.rawFree(p[0 .. 100 + i % 900], .@"8", 0);
        }
        const s = Own.stats();
        try testing.expectEqual(0, s.live);
        // The heap may keep one empty slab per class.
        try testing.expect(s.slabs <= 60);
    }
    try expectClean();
}

// Everything one thread makes, another frees, in bursts that empty slabs
// while the owner is draining them.
test "remote-frees-arrive: slabs that empty while they are drained" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 70 });
    const Ring = struct {
        slots: [512]std.atomic.Value(usize) = @splat(.init(0)),
        failed: std.atomic.Value(u32) = .init(0),
        const total = 400_000;
        fn make(ring: *@This()) void {
            for (0..total) |i| {
                // Big slots: a few frees empty a slab.
                const len = 4000 + (i / 97 % 7) * 4000;
                const p = Own.allocator.rawAlloc(len, .@"8", 0).?;
                std.mem.writeInt(usize, p[0..8], i, .little);
                std.mem.writeInt(usize, p[8..16], len, .little);
                const slot = &ring.slots[i % 512];
                while (slot.load(.monotonic) != 0) std.Thread.yield() catch {};
                slot.store(@intFromPtr(p), .release);
            }
        }
        fn drop(ring: *@This(), first: usize) void {
            var i = first;
            while (i < total) : (i += 2) {
                const slot = &ring.slots[i % 512];
                var address = slot.load(.acquire);
                while (address == 0) : (address = slot.load(.acquire)) std.Thread.yield() catch {};
                const p: [*]u8 = @ptrFromInt(address);
                if (std.mem.readInt(usize, p[0..8], .little) != i) _ = ring.failed.fetchAdd(1, .monotonic);
                const len = std.mem.readInt(usize, p[8..16], .little);
                Own.allocator.rawFree(p[0..len], .@"8", 0);
                slot.store(0, .release);
            }
        }
    };
    var ring: Ring = .{};
    var threads: [3]std.Thread = undefined;
    threads[0] = try .spawn(.{}, Ring.make, .{&ring});
    threads[1] = try .spawn(.{}, Ring.drop, .{ &ring, 0 });
    threads[2] = try .spawn(.{}, Ring.drop, .{ &ring, 1 });
    for (threads) |t| t.join();
    try testing.expectEqual(0, ring.failed.load(.monotonic));
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
}

test "no-shared-memory: slots are reused late, but within the window" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .reuse_window = 16 * 1024, .retain_slabs = 71 });
    const b = Own.allocator;
    // 48-byte slots, 341 to the window. The first word is kept busy, so every
    // pass has to skip it.
    var held: [64][*]u8 = undefined;
    for (&held) |*p| p.* = b.rawAlloc(40, .@"8", 0).?;
    var seen_at: std.AutoHashMapUnmanaged(usize, usize) = .empty;
    defer seen_at.deinit(testing.allocator);
    for (0..5000) |i| {
        const p = b.rawAlloc(40, .@"8", 0).?;
        for (held) |h| try testing.expect(h != p);
        if (try seen_at.fetchPut(testing.allocator, @intFromPtr(p), i)) |old| try testing.expectEqual(341 - 64, i - old.value);
        b.rawFree(p[0..40], .@"8", 0);
    }
    try testing.expectEqual(341 - 64, seen_at.count());
    // With more than half of the window in use, a pass covers twice that.
    var more: [160][*]u8 = undefined;
    for (&more) |*p| p.* = b.rawAlloc(40, .@"8", 0).?;
    for (0..1000) |_| b.rawFree(b.rawAlloc(40, .@"8", 0).?[0..40], .@"8", 0);
    seen_at.clearRetainingCapacity();
    for (0..5000) |_| {
        const p = b.rawAlloc(40, .@"8", 0).?;
        try seen_at.put(testing.allocator, @intFromPtr(p), 0);
        b.rawFree(p[0..40], .@"8", 0);
    }
    try testing.expectEqual(64 + 160, seen_at.count());
    for (held) |p| b.rawFree(p[0..40], .@"8", 0);
    for (more) |p| b.rawFree(p[0..40], .@"8", 0);
    try expectClean();
}

test "no-shared-memory: resizing in place uses the whole slot and no more" {
    // 100 bytes and the canary take a 112-byte slot.
    const p = a.rawAlloc(100, .@"8", 0).?;
    try testing.expect(!a.rawResize(p[0..100], .@"8", 105, 0));
    try testing.expect(a.rawResize(p[0..100], .@"8", 104, 0));
    try testing.expect(!a.rawResize(p[0..104], .@"8", 48, 0));
    try testing.expect(a.rawResize(p[0..104], .@"8", 49, 0));
    a.rawFree(p[0..49], .@"8", 0);
    // Slots up to 64 bytes stay, however little is left in them.
    for ([_]usize{ 56, 72 }, [_]bool{ true, false }) |n, stays| {
        const m = a.rawAlloc(n, .@"8", 0).?;
        try testing.expectEqual(stays, a.rawResize(m[0..n], .@"8", 20, 0));
        a.rawFree(m[0..if (stays) 20 else n], .@"8", 0);
    }
    try expectClean();
}

test "bad-frees-are-refused: a resize after the free" {
    for (sizes[0..14]) |n| {
        const m = a.rawAlloc(n, .@"8", 0).?[0..n];
        a.rawFree(m, .@"8", 0);
        try testing.expect(!a.rawResize(m, .@"8", n + 1, 0));
        try expectProblem(.double_free);
        try testing.expectEqual(null, a.rawRemap(m, .@"8", n + 1, 0));
        try expectProblem(.double_free);
    }
}

test "bad-frees-are-refused: the length from before a resize, or of the slot's last user" {
    for ([_][2]usize{ .{ 100, 80 }, .{ 1000, 600 }, .{ 200_000, 150_000 }, .{ 2_000_000, 1_500_000 } }) |lens| {
        const m = a.rawAlloc(lens[0], .@"8", 0).?;
        try testing.expect(a.rawResize(m[0..lens[0]], .@"8", lens[1], 0));
        a.rawFree(m[0..lens[0]], .@"8", 0);
        try testing.expectEqual(1, seen.swap(0, .monotonic));
        a.rawFree(m[0..lens[1]], .@"8", 0);
        try expectClean();
    }
    // Two 32 KiB slots to a slab, so the first comes round again at once.
    const old = a.rawAlloc(30_000, .@"8", 0).?;
    a.rawFree(old[0..30_000], .@"8", 0);
    const m = while (true) {
        const m = a.rawAlloc(29_000, .@"8", 0).?;
        if (m == old) break m;
        a.rawFree(m[0..29_000], .@"8", 0);
    };
    a.rawFree(m[0..30_000], .@"8", 0);
    try testing.expectEqual(1, seen.swap(0, .monotonic));
    a.rawFree(m[0..29_000], .@"8", 0);
    try expectClean();
}

test "bad-frees-are-refused: one report for one bad call" {
    for ([_]usize{ 100, 100_000, 2_000_000 }) |n| {
        const m = a.rawAlloc(n, .@"8", 0).?;
        try testing.expectEqual(null, a.rawRemap(m[0 .. n - 1], .@"8", n * 2, 0));
        try testing.expectEqual(1, seen.swap(0, .monotonic));
        a.rawFree(m[0..n], .@"8", 0);
        try expectClean();
    }
    // Inside a huge allocation, also without a canary to give it away.
    const Bare = ward.Ward(.{ .on_problem = record, .canary = false });
    const huge = Bare.allocator.rawAlloc(2_000_000, .@"8", 0).?;
    Bare.allocator.rawFree(huge[16..][0..2_000_000], .@"8", 0);
    try expectProblem(.invalid_pointer);
    Bare.allocator.rawFree(huge[0..2_000_000], .@"8", 0);
    try expectClean();
    const low: [*]u8 = @ptrFromInt(8);
    a.rawFree(low[0..5_000_000], .@"8", 0);
    try expectProblem(.invalid_pointer);
}

test "bad-frees-are-refused: a slab isn't given up under another thread's second free" {
    const slab = @import("slab.zig");
    var heap: slab.Heap = .{};
    var s: slab.Slab = .{};
    s.init(3, &heap, 4096);
    s.touched = 200;
    // The other thread was first: its bit is set, its count still to come.
    s.remote[1].store(4, .monotonic);
    try testing.expect(!s.seal());
    try testing.expectEqual(0, s.remote[0].load(.monotonic));
    try testing.expectEqual(4, s.remote[1].load(.monotonic));
    // What `drain` then does leaves the count right and names the slot.
    s.harvest(1);
    try testing.expectEqual(1, s.used);
    try testing.expectEqual(64 + 2 + 1, s.freed_twice);
    s.used -= 1;
    // The other thread is second: every slot tells it so.
    try testing.expect(s.seal());
    for (0..200) |i| try testing.expect(s.isFreed(i / 64, slab.bitOf(i)));
    try testing.expect(s.remote[2].fetchOr(1, .acq_rel) & 1 != 0);
}

test "bad-frees-are-refused: samples given with a wrong length or after their free" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 1, .retain_slabs = 75 });
    const b = Own.allocator;
    const m = while (true) {
        const m = b.rawAlloc(40, .@"8", 0).?[0..40];
        if (Own.sampleAt(@intFromPtr(m.ptr)) != null) break m;
        b.rawFree(m, .@"8", 0);
    };
    b.rawFree(m.ptr[0..5_000_000], .@"8", 0);
    try expectProblem(.wrong_size);
    try testing.expect(!b.rawResize(m[0..39], .@"8", 40, 0));
    try expectProblem(.wrong_size);
    b.rawFree(m, .@"8", 0);
    try expectClean();
    try testing.expect(!b.rawResize(m, .@"8", 41, 0));
    try expectProblem(.double_free);
    try testing.expectEqual(null, b.rawRemap(m, .@"8", 41, 0));
    try expectProblem(.double_free);
}

test "late-writes-are-found: in a medium allocation" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 76 });
    const b = Own.allocator;
    for ([_]usize{ 100_000, 40 }) |next| {
        const m = b.rawAlloc(100_000, .@"8", 0).?;
        b.rawFree(m[0..100_000], .@"8", 0);
        m[16] = 1;
        // Taken by another medium allocation, then by a slab of small ones.
        const x = b.rawAlloc(next, .@"8", 0).?;
        try expectProblem(.write_after_free);
        try testing.expect(x != m);
        b.rawFree(x[0..next], .@"8", 0);
        try testing.expectEqual(0, Own.stats().live);
    }
    try expectClean();
}

test "late-writes-are-found: and only the memory written to is given up" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 83 });
    const b = Own.allocator;
    // One slab of a segment written to late, then all of the segment wanted.
    const m = b.rawAlloc(60_000, .@"8", 0).?;
    b.rawFree(m[0..60_000], .@"8", 0);
    m[16] = 1;
    const all = b.rawAlloc(980_000, .@"8", 0).?;
    try expectProblem(.write_after_free);
    b.rawFree(all[0..980_000], .@"8", 0);
    try testing.expectEqual(1, Own.stats().slabs);
    // Two slabs with the fill; finding one written to doesn't clear the other.
    var two: [2][*]u8 = undefined;
    for (&two) |*p| p.* = b.rawAlloc(60_000, .@"8", 0).?;
    for (two) |p| b.rawFree(p[0..60_000], .@"8", 0);
    two[1][16] = 1;
    const both = b.rawAlloc(100_000, .@"8", 0).?;
    try expectProblem(.write_after_free);
    two[0][16] = 1;
    var rest: [15][*]u8 = undefined;
    for (&rest) |*p| p.* = b.rawAlloc(60_000, .@"8", 0).?;
    try expectProblem(.write_after_free);
    for (rest) |p| b.rawFree(p[0..60_000], .@"8", 0);
    b.rawFree(both[0..100_000], .@"8", 0);
    // A small slot that is kept out of use is no live allocation.
    const old = b.rawAlloc(30_000, .@"8", 0).?;
    b.rawFree(old[0..30_000], .@"8", 0);
    old[16] = 1;
    for (0..4) |_| b.rawFree(b.rawAlloc(30_000, .@"8", 0).?[0..30_000], .@"8", 0);
    try expectProblem(.write_after_free);
    try testing.expectEqual(0, Own.stats().live);
}

test "a count while slots are being given up" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 85 });
    const b = Own.allocator;
    const Counter = struct {
        var most: usize = 0;
        fn run(stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) most = @max(most, Own.stats().live);
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Counter.run, .{&stop});
    for (0..500) |_| {
        const old = b.rawAlloc(30_000, .@"8", 0).?;
        b.rawFree(old[0..30_000], .@"8", 0);
        old[16] = 1;
        for (0..4) |_| b.rawFree(b.rawAlloc(30_000, .@"8", 0).?[0..30_000], .@"8", 0);
    }
    stop.store(true, .release);
    t.join();
    try testing.expectEqual(500, seen.swap(0, .monotonic));
    // It may count those of a moment ago, but never fewer than none.
    try testing.expect(Counter.most <= 500);
    try testing.expectEqual(0, Own.stats().live);
}

test "a slot given up and freed again without a canary" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .canary = false });
    const b = Own.allocator;
    const old = b.rawAlloc(30_000, .@"8", 0).?;
    b.rawFree(old[0..30_000], .@"8", 0);
    old[16] = 1;
    for (0..4) |_| b.rawFree(b.rawAlloc(30_000, .@"8", 0).?[0..30_000], .@"8", 0);
    try expectProblem(.write_after_free);
    b.rawFree(old[0..30_000], .@"8", 0);
    try testing.expectEqual(0, Own.stats().live);
}

test "samples come at the promised rate, whatever the size" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 512, .retain_slabs = 77 });
    const b = Own.allocator;
    for ([_]usize{ 24, 200, 1000, 3500 }) |n| {
        var found: usize = 0;
        for (0..200_000) |_| {
            const m = b.rawAlloc(n, .@"8", 0).?;
            if (Own.sampleAt(@intFromPtr(m)) != null) found += 1;
            b.rawFree(m[0..n], .@"8", 0);
        }
        // 390 on average.
        try testing.expect(found > 200 and found < 800);
    }
    try expectClean();
}

test "memory-comes-back: a finished thread's heap keeps one empty slab per size" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 78 });
    const Make = struct {
        fn run(out: *[3][*]u8) void {
            for (out) |*p| p.* = Own.allocator.rawAlloc(32_000, .@"8", 0).?;
        }
    };
    var out: [3][*]u8 = undefined;
    (try std.Thread.spawn(.{}, Make.run, .{&out})).join();
    try testing.expectEqual(2, Own.stats().slabs);
    for (out) |p| Own.allocator.rawFree(p[0..32_000], .@"8", 0);
    Own.collect();
    try testing.expectEqual(0, Own.stats().live);
    try testing.expect(Own.stats().slabs <= 1);
    try expectClean();
}

test "memory-comes-back: a running thread keeps two empty slabs per size at most" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 82 });
    // Two to a slab, so three slabs, the last one half used.
    var m: [5][*]u8 = undefined;
    for (&m) |*p| p.* = Own.allocator.rawAlloc(32_000, .@"8", 0).?;
    for (m, [_]usize{ 3, 3, 3, 2, 2 }) |p, slabs| {
        Own.allocator.rawFree(p[0..32_000], .@"8", 0);
        try testing.expectEqual(slabs, Own.stats().slabs);
    }
    Own.collect();
    try testing.expectEqual(1, Own.stats().slabs);
    try expectClean();
}

test "memory-comes-back: freed by a thread that can't get a heap of its own" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 79 });
    const Drop = struct {
        fn run(m: []u8) void {
            os.refused = .map;
            Own.allocator.rawFree(m, .@"8", 0);
        }
    };
    (try std.Thread.spawn(.{}, Drop.run, .{Own.allocator.rawAlloc(40, .@"8", 0).?[0..40]})).join();
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
}

test "medium allocations fit the gaps between others" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .retain_slabs = 80 });
    const b = Own.allocator;
    // 8 of a segment's 15 slabs each, which leaves 7 in every one.
    var big: [20][*]u8 = undefined;
    for (&big) |*p| p.* = b.rawAlloc(500_000, .@"8", 0).?;
    try testing.expectEqual(20, Own.stats().segments);
    var rest: [20][*]u8 = undefined;
    for (&rest) |*p| p.* = b.rawAlloc(440_000, .@"8", 0).?;
    try testing.expectEqual(20, Own.stats().segments);
    for (big) |p| b.rawFree(p[0..500_000], .@"8", 0);
    for (rest) |p| b.rawFree(p[0..440_000], .@"8", 0);
    try testing.expectEqual(0, Own.stats().slabs);
    try testing.expect(Own.stats().segments <= 3);
    try expectClean();
}

test "a system that refuses memory fails the allocation and nothing else" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 1, .retain_slabs = 81, .track_leaks = true });
    const b = Own.allocator;
    defer os.refused = null;
    os.refused = .map;
    for ([_]usize{ 24, 100_000, 2_000_000 }) |n| try testing.expectEqual(null, b.rawAlloc(n, .@"8", 0));
    os.refused = null;
    for ([_]usize{ 24, 100_000, 2_000_000 }) |n| b.rawFree(b.rawAlloc(n, .@"8", 0).?[0..n], .@"8", 0);
    try testing.expectEqual(0, Own.stats().live + Own.stats().huge);
    try testing.expectEqual(null, b.rawAlloc(1, @enumFromInt(63), 0));
    try testing.expectEqual(null, b.rawAlloc(1, @enumFromInt(62), 0));
    // Without a guard page it is still an allocation.
    os.refused = .protect;
    for (0..200) |_| b.rawFree(b.rawAlloc(40, .@"8", 0).?[0..40], .@"8", 0);
    b.rawFree(b.rawAlloc(2_000_000, .@"8", 0).?[0..2_000_000], .@"8", 0);
    os.refused = null;
    // A mapping that can't move stays as it was.
    const m = b.rawAlloc(2_000_000, .@"8", 0).?;
    @memset(m[0..2_000_000], 7);
    for ([_]@TypeOf(os.refused.?){ .remap, .protect }) |call| {
        os.refused = call;
        try testing.expectEqual(null, b.rawRemap(m[0..2_000_000], .@"8", 9_000_000, 0));
    }
    os.refused = null;
    try testing.expect(std.mem.allEqual(u8, m[0..2_000_000], 7));
    b.rawFree(m[0..2_000_000], .@"8", 0);
    try expectClean();
}

test "every check can be turned off" {
    inline for (.{
        ward.Config{ .canary = false },
        ward.Config{ .poison = 0 },
        ward.Config{ .poison = std.math.maxInt(usize) },
        ward.Config{ .verify_poison = false },
        ward.Config{ .guard_pages = false },
        ward.Config{ .canary = false, .poison = 0, .guard_pages = false, .sample_every = 0, .retain_slabs = 0, .reuse_window = 0 },
    }) |config| {
        const Own = ward.Ward(config);
        try std.heap.testAllocator(Own.allocator);
        try std.heap.testAllocatorAligned(Own.allocator);
        try std.heap.testAllocatorLargeAlignment(Own.allocator);
        try std.heap.testAllocatorAlignedShrink(Own.allocator);
        const s = Own.stats();
        try testing.expectEqual(0, s.live + s.huge + s.huge_bytes);
    }
}

const T = ward.Ward(.{ .on_problem = record, .sample_every = 0, .track_leaks = true });

/// One place for all of `into`, however the caller is optimised.
noinline fn fill(b: std.mem.Allocator, into: [][]u8, n: usize) !void {
    var i: usize = 0;
    while (i < into.len) : (i += 1) {
        into[i] = try b.alloc(u8, n);
        std.mem.doNotOptimizeAway(&i);
    }
}

fn expectLeaks(count: usize, bytes: usize) !void {
    const list = try T.leaks(testing.allocator);
    defer testing.allocator.free(list);
    var c: usize = 0;
    var n: usize = 0;
    for (list) |leak| {
        try testing.expect(leak.addresses().len > 0);
        c += leak.count;
        n += leak.bytes;
    }
    try testing.expectEqual(count, c);
    try testing.expectEqual(bytes, n);
}

test "leaks-are-listed: what is live, by the place that allocated it" {
    const b = T.allocator;
    var kept: [3][]u8 = undefined;
    try fill(b, &kept, 100);
    const big = try b.alloc(u8, 2_000_000);
    const list = try T.leaks(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(2, list.len);
    try testing.expectEqual(1, list[0].count);
    try testing.expectEqual(2_000_000, list[0].bytes);
    try testing.expectEqual(3, list[1].count);
    try testing.expectEqual(300, list[1].bytes);
    for (kept) |m| b.free(m);
    b.free(big);
    try expectLeaks(0, 0);
}

test "leaks-are-listed: resized, moved and wrongly freed allocations" {
    const b = T.allocator;
    for (sizes) |n| {
        var m = b.rawAlloc(n, .@"8", 0).?[0..n];
        a: for ([_]usize{ n + 1, n * 2, n * 5 + 3_000_000, n }) |new| {
            const p = b.rawRemap(m, .@"8", new, 0) orelse continue :a;
            m = p[0..new];
            try expectLeaks(1, new);
        }
        if (b.rawResize(m, .@"8", m.len - 1, 0)) m.len -= 1;
        try expectLeaks(1, m.len);
        if (m.len > 1) {
            b.rawFree(m[0 .. m.len - 1], .@"8", 0);
            try testing.expectEqual(1, seen.swap(0, .monotonic));
        }
        try expectLeaks(1, m.len);
        b.rawFree(m, .@"8", 0);
        try expectLeaks(0, 0);
    }
    try expectClean();
}

test "leaks-are-listed: threads that free each other's memory" {
    const Box = struct {
        var slots: [64]std.atomic.Value(?*u64) = @splat(.init(null));
        fn run(seed: u64) void {
            var prng: std.Random.DefaultPrng = .init(seed);
            for (0..5_000) |_| {
                const mine = T.allocator.create(u64) catch return;
                const at = prng.random().uintLessThan(usize, slots.len);
                if (slots[at].swap(mine, .acq_rel)) |old| T.allocator.destroy(old);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Box.run, .{i});
    for (threads) |t| t.join();
    var left: usize = 0;
    for (&Box.slots) |*s| left += @intFromBool(s.load(.acquire) != null);
    try expectLeaks(left, left * 8);
    for (&Box.slots) |*s| if (s.swap(null, .acq_rel)) |p| T.allocator.destroy(p);
    try expectLeaks(0, 0);
    try expectClean();
}

test "leaks-are-listed: a free that was refused" {
    for ([_]usize{ 40, 100_000, 2_000_000 }) |n| {
        const m = T.allocator.rawAlloc(n, .@"8", 0).?;
        const old = m[n];
        m[n] ^= 0x55;
        T.allocator.rawFree(m[0..n], .@"8", 0);
        try expectProblem(.overflow);
        try expectLeaks(1, n);
        try testing.expectEqual(null, T.allocator.rawRemap(m[0..n], .@"8", 3 * n, 0));
        try expectProblem(.overflow);
        try expectLeaks(1, n);
        m[n] = old;
        T.allocator.rawFree(m[0..n], .@"8", 0);
        try expectLeaks(0, 0);
    }
    try expectClean();
}

test "leaks-are-listed: written past its end with what freed memory holds" {
    for ([_]usize{ 40, 100_000 }) |n| {
        const m = T.allocator.rawAlloc(n, .@"8", 0).?;
        const old = m[n..][0..8].*;
        m[n..][0..8].* = @splat(0xDF);
        T.allocator.rawFree(m[0..n], .@"8", 0);
        try expectProblem(.overflow);
        try expectLeaks(1, n);
        m[n..][0..8].* = old;
        T.allocator.rawFree(m[0..n], .@"8", 0);
        try expectLeaks(0, 0);
    }
    try expectClean();
}

test "leaks-are-listed: while a refused free is being reported" {
    const Seen = struct {
        var leaks: usize = 0;
        fn problem(_: ward.Report) void {
            const list = Own.leaks(testing.allocator) catch return;
            defer testing.allocator.free(list);
            leaks = list.len;
        }
        const Own = ward.Ward(.{ .on_problem = problem, .sample_every = 0, .track_leaks = true });
    };
    const m = Seen.Own.allocator.rawAlloc(40, .@"8", 0).?;
    m[40] ^= 0x55;
    Seen.Own.allocator.rawFree(m[0..40], .@"8", 0);
    try testing.expectEqual(1, Seen.leaks);
    m[40] ^= 0x55;
    Seen.Own.allocator.rawFree(m[0..40], .@"8", 0);
}

test "leaks-are-listed: with the length it has, and only that length frees it" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .track_leaks = true, .canary = false });
    const m = Own.allocator.rawAlloc(40, .@"8", 0).?;
    Own.allocator.rawFree(m[0..39], .@"8", 0);
    try expectProblem(.wrong_size);
    try testing.expect(!Own.allocator.rawResize(m[0..39], .@"8", 38, 0));
    try expectProblem(.wrong_size);
    try testing.expectEqual(null, Own.allocator.rawRemap(m[0..40], .@"16", 38, 0));
    try expectProblem(.wrong_size);
    const list = try Own.leaks(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(1, list.len);
    try testing.expectEqual(40, list[0].bytes);
    Own.allocator.rawFree(m[0..40], .@"8", 0);
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
}

test "leaks-are-listed: no allocation without a record" {
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 0, .track_leaks = true, .retain_slabs = 86 });
    const m = Own.allocator.rawAlloc(40, .@"8", 0).?;
    {
        // The slot is there; only its record can't be kept.
        os.refused = .map;
        defer os.refused = null;
        try testing.expectEqual(null, Own.allocator.rawAlloc(40, .@"8", 0));
    }
    try testing.expectEqual(1, Own.stats().live);
    Own.allocator.rawFree(m[0..40], .@"8", 0);
    try testing.expectEqual(0, Own.reportLeaks());
    try expectClean();
}

test "leaks-are-listed: the newer of two allocations at an address" {
    // An allocator with one address. While a free of it is held up, another
    // thread frees it and allocates there again, longer.
    const Fake = struct {
        const Leaks = @import("leaks.zig").Leaks(.{ .track_leaks = true }, .{ .alloc = alloc, .free = free, .resize = move, .remap = move });
        var memory: [200]u8 = undefined;
        var held_up = true;
        fn alloc(_: usize, _: std.mem.Alignment, _: usize) ?[*]u8 {
            return &memory;
        }
        fn free(_: []u8, _: std.mem.Alignment, _: usize) ?ward.Problem {
            if (!held_up) return null;
            held_up = false;
            _ = Leaks.alloc(200, .@"8", 0);
            return .overflow;
        }
        fn move(_: []u8, _: std.mem.Alignment, _: usize) @import("config.zig").Resized {
            return .no_room;
        }
    };
    const m = Fake.Leaks.alloc(100, .@"8", 0).?;
    try testing.expectEqual(.overflow, Fake.Leaks.free(m[0..100], .@"8", 0).?);
    const list = try Fake.Leaks.leaks(testing.allocator);
    defer testing.allocator.free(list);
    try testing.expectEqual(1, list.len);
    try testing.expectEqual(200, list[0].bytes);
    try testing.expectEqual(null, Fake.Leaks.free(m[0..200], .@"8", 0));
    try testing.expectEqual(0, Fake.Leaks.reportLeaks());
}

test "leaks-are-listed: nothing two threads freed at once" {
    if (builtin.sanitize_thread) return error.SkipZigTest;
    const Racer = struct {
        go: std.atomic.Value(usize) = .init(0),
        done: std.atomic.Value(usize) = .init(0),
        shared: []u8 = &.{},
        const rounds = 5_000;
        fn run(r: *@This()) void {
            for (1..rounds + 1) |n| {
                await(&r.go, n);
                T.allocator.rawFree(r.shared, .@"8", 0);
                r.done.store(n, .release);
            }
        }
    };
    var racer: Racer = .{};
    const thread: std.Thread = try .spawn(.{}, Racer.run, .{&racer});
    for (1..Racer.rounds + 1) |n| {
        racer.shared = T.allocator.rawAlloc(100, .@"8", 0).?[0..100];
        racer.go.store(n, .release);
        for (0..n % 64) |_| std.atomic.spinLoopHint();
        T.allocator.rawFree(racer.shared, .@"8", 0);
        await(&racer.done, n);
        try expectLeaks(0, 0);
    }
    thread.join();
    T.collect();
    _ = seen.swap(0, .monotonic);
    try testing.expectEqual(0, T.stats().live);
}

test "a sampled allocation faults on a read after free, and is explained" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Own = ward.Ward(.{ .on_problem = record, .sample_every = 64, .retain_slabs = 68 });
    const b = Own.allocator;
    // Past the first few allocations every other one or so is a sample.
    var found: ?[]u8 = null;
    var kept: [20_000][]u8 = undefined;
    for (&kept) |*m| {
        m.* = try b.alloc(u8, 40);
        if (Own.sampleAt(@intFromPtr(m.ptr)) != null) found = m.*;
    }
    const s = found orelse return error.NothingSampled;
    for (kept) |m| b.free(m);
    try testing.expectEqual(0, Own.stats().live);
    try expectClean();
    const info = Own.sampleAt(@intFromPtr(s.ptr)).?;
    try testing.expectEqual(.freed, info.state);
    try testing.expect(info.allocated_by != 0 and info.freed_by != 0);
    b.rawFree(s, .@"1", 0);
    try expectProblem(.double_free);

    const linux = std.os.linux;
    const child = linux.fork();
    if (child == 0) {
        const Fault = struct {
            fn exit(_: std.posix.SIG) callconv(.c) void {
                linux.exit(42);
            }
        };
        std.posix.sigaction(.SEGV, &.{ .handler = .{ .handler = Fault.exit }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
        std.mem.doNotOptimizeAway(@as(*volatile u8, @ptrCast(s.ptr)).*);
        linux.exit(0);
    }
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(child), &status, 0);
    try testing.expect(linux.W.IFEXITED(status));
    try testing.expectEqual(42, linux.W.EXITSTATUS(status));
}

test {
    _ = @import("classes.zig");
    _ = @import("pool.zig");
}

const paths = @import("error_paths.zig");

test "error-paths-are-checked: what they leak or free twice is found, and nothing else" {
    // What the check itself leaks, testing.allocator reports.
    var watch: paths.Watch = .{ .gpa = testing.allocator };
    paths.watch = &watch;
    defer paths.watch = null;
    const Case = struct {
        fn clean(b: std.mem.Allocator, n: usize) !void {
            const x = try b.alloc(u8, n);
            defer b.free(x);
            const y = try b.alloc(u8, 2 * n);
            defer b.free(y);
        }
        fn noErrdefer(b: std.mem.Allocator, n: usize) !void {
            const x = try b.alloc(u8, n);
            const y = try b.alloc(u8, n);
            b.free(y);
            b.free(x);
        }
        fn alwaysLeaks(b: std.mem.Allocator) !void {
            _ = try b.create(u64);
        }
        /// The list owns `x` once it is in there, and the `errdefer` stays.
        fn freedTwice(b: std.mem.Allocator) !void {
            var list: std.ArrayList([]u8) = .empty;
            defer {
                for (list.items) |x| b.free(x);
                list.deinit(b);
            }
            const x = try b.alloc(u8, 40);
            errdefer b.free(x);
            try list.append(b, x);
            const y = try b.alloc(u8, 40);
            b.free(y);
        }
        fn getsBy(b: std.mem.Allocator) !void {
            const x = b.alloc(u8, 40) catch return;
            b.free(x);
        }
        fn otherError(b: std.mem.Allocator) !void {
            const x = b.alloc(u8, 40) catch return error.WriteFailed;
            b.free(x);
        }
        fn broken(_: std.mem.Allocator) !void {
            return error.Broken;
        }
    };
    try paths.checkErrorPaths(Case.clean, .{100});
    try testing.expectError(error.MemoryLeaked, paths.checkErrorPaths(Case.noErrdefer, .{100}));
    // Twice from one place and once from the other: they mustn't be mixed up.
    for (0..2) |_| try testing.expectError(error.MemoryLeaked, paths.checkErrorPaths(Case.alwaysLeaks, .{}));
    try testing.expectEqual(3, watch.runs);
    // What leaked before is not held against the next one.
    try paths.checkErrorPaths(Case.clean, .{100});
    try testing.expectEqual(3, watch.runs);
    try testing.expectError(error.MemoryMisused, paths.checkErrorPaths(Case.freedTwice, .{}));
    try testing.expectEqual(4, watch.runs);
    try paths.checkErrorPaths(Case.getsBy, .{});
    try paths.checkErrorPaths(Case.otherError, .{});
    try testing.expectError(error.Broken, paths.checkErrorPaths(Case.broken, .{}));
}
