//! One workload with one allocator per process, so no run inherits another's
//! heap: `bench <allocator> <workload> <threads>`. Prints nanoseconds per
//! operation (an allocation with its free) and the peak and final RSS. Every
//! thread does all the operations, so with more threads it is the time each
//! of them waits for one, not the time divided by what all of them did.
//!
//! The allocator is always called through `std.mem.Allocator` with its
//! address hidden from the optimizer, as in real code.

const std = @import("std");
const ward = @import("zigward");
const Allocator = std.mem.Allocator;

const mi = struct {
    extern fn mi_malloc_aligned(usize, usize) ?[*]u8;
    extern fn mi_realloc_aligned(?*anyopaque, usize, usize) ?[*]u8;
    extern fn mi_free_size_aligned(*anyopaque, usize, usize) void;
    extern fn mi_expand(*anyopaque, usize) ?*anyopaque;
    fn alloc(_: *anyopaque, n: usize, a: std.mem.Alignment, _: usize) ?[*]u8 {
        return mi_malloc_aligned(n, a.toByteUnits());
    }
    fn resize(_: *anyopaque, m: []u8, _: std.mem.Alignment, n: usize, _: usize) bool {
        return mi_expand(m.ptr, n) != null;
    }
    fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, _: usize) ?[*]u8 {
        return mi_realloc_aligned(m.ptr, n, a.toByteUnits());
    }
    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, _: usize) void {
        mi_free_size_aligned(m.ptr, m.len, a.toByteUnits());
    }
    const allocator: Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
};

var debug: std.heap.DebugAllocator(.{ .safety = true, .stack_trace_frames = 0 }) = .init;

fn pick(name: []const u8) Allocator {
    const table = .{
        .{ "smp", std.heap.smp_allocator },
        .{ "c", std.heap.c_allocator },
        .{ "mimalloc", mi.allocator },
        .{ "debug", debug.allocator() },
        .{ "ward", ward.Ward(.{}).allocator },
        .{ "ward-w8", ward.Ward(.{ .reuse_window = 8 * 1024 }).allocator },
        .{ "ward-w16", ward.Ward(.{ .reuse_window = 16 * 1024 }).allocator },
        .{ "ward-w16r64", ward.Ward(.{ .reuse_window = 16 * 1024, .retain_slabs = 64 }).allocator },
        .{ "ward-canary", ward.Ward(.{ .poison = 0, .sample_every = 0 }).allocator },
        .{ "ward-nosample", ward.Ward(.{ .sample_every = 0 }).allocator },
        .{ "ward-bare", ward.Ward(.{ .poison = 0, .canary = false, .guard_pages = false, .sample_every = 0 }).allocator },
    };
    inline for (table) |row| if (std.mem.eql(u8, name, row[0])) return row[1];
    std.debug.panic("no allocator {s}", .{name});
}

/// Mostly small, some medium, few big: roughly what a UI and its JSON do.
fn someSize(r: u64) usize {
    const k = r % 1000;
    const x: usize = @intCast((r >> 32) & 0xFFFF);
    if (k < 700) return 8 + x % 120;
    if (k < 950) return 128 + x % 896;
    if (k < 995) return 1024 + x % 15_000;
    return 16_384 + x;
}

inline fn touch(m: []u8) void {
    m[0] = 1;
    m[m.len - 1] = 2;
    std.mem.doNotOptimizeAway(m.ptr);
}

fn pair(gpa: Allocator, comptime n: usize, ops: usize) void {
    for (0..ops) |_| {
        const m = gpa.alloc(u8, n) catch unreachable;
        touch(m);
        gpa.free(m);
    }
}

/// Builds and tears down 10 000 nodes, in a given order.
fn batch(gpa: Allocator, ops: usize, order: enum { lifo, fifo, random }) void {
    const n = 10_000;
    var items: [n][]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(7);
    var index: [n]u16 = undefined;
    for (&index, 0..) |*x, i| x.* = @intCast(i);
    if (order == .random) prng.random().shuffle(u16, &index);
    for (0..ops / n) |_| {
        for (&items) |*m| {
            m.* = gpa.alloc(u8, 16 + prng.next() % 112) catch unreachable;
            touch(m.*);
        }
        for (0..n) |i| gpa.free(items[if (order == .lifo) n - 1 - i else index[i]]);
    }
}

/// Replaces random members of a live set.
fn churn(gpa: Allocator, ops: usize, seed: u64) void {
    const live = 8192;
    const items = std.heap.page_allocator.alloc([]u8, live) catch unreachable;
    defer std.heap.page_allocator.free(items);
    @memset(items, &.{});
    var prng: std.Random.DefaultPrng = .init(seed);
    for (0..ops) |_| {
        const r = prng.next();
        const it = &items[(r >> 10) % live];
        if (it.len != 0) gpa.free(it.*);
        it.* = gpa.alloc(u8, someSize(r)) catch unreachable;
        touch(it.*);
    }
    for (items) |m| if (m.len != 0) gpa.free(m);
}

/// Growing lists, the most common pattern in Zig code.
fn grow(gpa: Allocator, ops: usize) void {
    for (0..ops / 20_000) |_| {
        var list: std.ArrayList(u64) = .empty;
        for (0..20_000) |i| list.append(gpa, i) catch unreachable;
        std.mem.doNotOptimizeAway(list.items.ptr);
        list.deinit(gpa);
    }
}

const json_text = blk: {
    @setEvalBranchQuota(100_000);
    var s: []const u8 = "[";
    for (0..60) |i| s = s ++ (if (i == 0) "" else ",") ++
        \\{"id":1234,"name":"a window title that is long","tags":["ui","list","a longer tag here"],"box":{"x":1.5,"y":2,"w":300,"h":40},"text":"line\nbreak \u00e9"}
    ;
    break :blk s ++ "]";
};

/// Parses JSON to dynamic values straight on the allocator and writes it back.
fn json(gpa: Allocator, ops: usize) void {
    for (0..ops) |_| {
        const v = std.json.parseFromSlice(std.json.Value, gpa, json_text, .{}) catch unreachable;
        defer v.deinit();
        const out = std.json.Stringify.valueAlloc(gpa, v.value, .{}) catch unreachable;
        std.mem.doNotOptimizeAway(out.ptr);
        gpa.free(out);
    }
}

/// A string map that owns its keys, filled and emptied.
fn map(gpa: Allocator, ops: usize) void {
    var prng: std.Random.DefaultPrng = .init(3);
    for (0..ops / 2000) |_| {
        var m: std.StringHashMapUnmanaged(u32) = .empty;
        for (0..2000) |i| {
            const key = std.fmt.allocPrint(gpa, "node-{d}-{d}", .{ i, prng.next() % 1000 }) catch unreachable;
            m.putNoClobber(gpa, key, 1) catch unreachable;
        }
        var it = m.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        m.deinit(gpa);
    }
}

const Ring = struct {
    head: std.atomic.Value(usize) align(128) = .init(0),
    tail: std.atomic.Value(usize) align(128) = .init(0),
    slots: [1024][]u8 = undefined,
};

/// One thread allocates, its partner frees.
fn produce(gpa: Allocator, ring: *Ring, ops: usize) void {
    for (0..ops) |i| {
        const m = gpa.alloc(u8, 16 + i % 240) catch unreachable;
        touch(m);
        while (i - ring.tail.load(.acquire) >= 1024) std.atomic.spinLoopHint();
        ring.slots[i % 1024] = m;
        ring.head.store(i + 1, .release);
    }
}
fn consume(gpa: Allocator, ring: *Ring, ops: usize) void {
    for (0..ops) |i| {
        while (ring.head.load(.acquire) <= i) std.atomic.spinLoopHint();
        gpa.free(ring.slots[i % 1024]);
        ring.tail.store(i + 1, .release);
    }
}

/// Many threads that each do a little of everything and keep little: the
/// worker pool of a desktop app. What counts is the memory it settles at.
fn pool(gpa: Allocator, threads: usize) void {
    const Worker = struct {
        fn work(g: Allocator, seed: u64, stay: *std.atomic.Value(u32)) void {
            var prng: std.Random.DefaultPrng = .init(seed);
            var kept: [64][]u8 = @splat(&.{});
            for (0..20_000) |i| {
                const it = &kept[i % 64];
                if (it.len != 0) g.free(it.*);
                it.* = g.alloc(u8, someSize(prng.next())) catch unreachable;
                @memset(it.*, 1);
            }
            json(g, 20);
            for (kept) |m| if (m.len != 0) g.free(m);
            _ = stay.fetchSub(1, .release);
            while (stay.load(.acquire) != 1000) std.Thread.yield() catch {};
        }
    };
    var stay: std.atomic.Value(u32) = .init(@intCast(threads));
    var list: [64]std.Thread = undefined;
    for (list[0..threads], 0..) |*t, i| t.* = std.Thread.spawn(.{}, Worker.work, .{ gpa, i + 1, &stay }) catch unreachable;
    while (stay.load(.acquire) != 0) std.Thread.yield() catch {};
    const kb = rss();
    stay.store(1000, .release);
    for (list[0..threads]) |t| t.join();
    var out: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&out, "RSS {d} KB with {d} threads idle\n", .{ kb, threads }) catch unreachable;
    _ = std.os.linux.write(1, line.ptr, line.len);
}

fn run(gpa: Allocator, work: []const u8, threads: usize, ops: usize) void {
    if (std.mem.eql(u8, work, "remote")) {
        const rings = std.heap.page_allocator.alloc(Ring, threads) catch unreachable;
        for (rings) |*r| r.* = .{};
        var list: [64]std.Thread = undefined;
        for (0..threads) |i| {
            list[i * 2] = std.Thread.spawn(.{}, produce, .{ gpa, &rings[i], ops }) catch unreachable;
            list[i * 2 + 1] = std.Thread.spawn(.{}, consume, .{ gpa, &rings[i], ops }) catch unreachable;
        }
        for (list[0 .. threads * 2]) |t| t.join();
        return;
    }
    if (threads == 1) return one(gpa, work, ops, 1);
    var list: [64]std.Thread = undefined;
    for (0..threads) |i| list[i] = std.Thread.spawn(.{}, one, .{ gpa, work, ops, i + 1 }) catch unreachable;
    for (list[0..threads]) |t| t.join();
}

fn one(gpa: Allocator, work: []const u8, ops: usize, seed: u64) void {
    const eql = std.mem.eql;
    if (eql(u8, work, "pair32")) return pair(gpa, 32, ops);
    if (eql(u8, work, "pair1k")) return pair(gpa, 1000, ops);
    if (eql(u8, work, "pair100k")) return pair(gpa, 100_000, ops);
    if (eql(u8, work, "lifo")) return batch(gpa, ops, .lifo);
    if (eql(u8, work, "fifo")) return batch(gpa, ops, .fifo);
    if (eql(u8, work, "random")) return batch(gpa, ops, .random);
    if (eql(u8, work, "churn")) return churn(gpa, ops, seed);
    if (eql(u8, work, "grow")) return grow(gpa, ops);
    if (eql(u8, work, "json")) return json(gpa, ops);
    if (eql(u8, work, "map")) return map(gpa, ops);
    std.debug.panic("no workload {s}", .{work});
}

fn now() u64 {
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Resident kilobytes now.
fn rss() usize {
    var buf: [256]u8 = undefined;
    const linux = std.os.linux;
    const fd: i32 = @intCast(linux.open("/proc/self/statm", .{}, 0));
    defer _ = linux.close(fd);
    const n = linux.read(fd, &buf, buf.len);
    var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
    _ = it.next();
    return (std.fmt.parseInt(usize, it.next().?, 10) catch 0) * 4;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const name = args.next().?;
    const work = args.next().?;
    const threads = try std.fmt.parseInt(usize, args.next().?, 10);
    const gpa = pick(name);
    var hidden = gpa;
    std.mem.doNotOptimizeAway(&hidden);

    if (std.mem.eql(u8, work, "pool")) return pool(hidden, threads);
    // A fixed count, for hardware counters: `perf stat bench ... <ops>`.
    if (args.next()) |n| return run(hidden, work, threads, try std.fmt.parseInt(usize, n, 10));

    // Grow the count until one round takes 60 ms, then time five of them.
    var ops: usize = 20_000;
    if (std.mem.eql(u8, work, "json")) ops = 20;
    while (true) {
        const start = now();
        run(hidden, work, threads, ops);
        const took = now() - start;
        if (took > 60 * std.time.ns_per_ms) break;
        ops *= if (took < 10 * std.time.ns_per_ms) 4 else 2;
    }
    var best: u64 = std.math.maxInt(u64);
    for (0..5) |_| {
        const start = now();
        run(hidden, work, threads, ops);
        best = @min(best, now() - start);
    }
    const ns = @as(f64, @floatFromInt(best)) / @as(f64, @floatFromInt(ops));
    var usage: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(0, &usage);
    var out: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&out, "{s} {s} {d} {d:.2} {d} {d}\n", .{ work, name, threads, ns, usage.maxrss, rss() });
    _ = std.os.linux.write(1, line.ptr, line.len);
}
