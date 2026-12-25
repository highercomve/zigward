const std = @import("std");
const builtin = @import("builtin");
const ward = @import("ward.zig");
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
                while (r.go.load(.acquire) != n) std.atomic.spinLoopHint();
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
        while (racer.done.load(.acquire) != n) std.atomic.spinLoopHint();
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
    try expectClean();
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
