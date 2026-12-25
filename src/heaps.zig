//! Heaps: which one a thread uses, how slabs move through its queues, and how
//! frees by other threads reach it, also when its own thread is gone.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const classes = @import("classes.zig");
const slab = @import("slab.zig");
const Checks = @import("checks.zig").Checks;
const Segments = @import("segments.zig").Segments;
const spinLock = @import("os.zig").spinLock;
const Config = @import("config.zig").Config;
const Heap = slab.Heap;
const Slab = slab.Slab;
const assert = std.debug.assert;
const no_slab = &slab.no_slab;
const page_min = std.heap.page_size_min;
const slab_len = slab.slab_len;

/// Whether a thread's heap can be returned when the thread exits.
const exit_hook = builtin.link_libc and builtin.os.tag != .windows and !builtin.single_threaded;
const shared_heaps = !exit_hook and !builtin.single_threaded;
const max_heaps = 128;

pub fn Heaps(comptime config: Config) type {
    return struct {
        const checks = Checks(config);
        const segments = Segments(config);

        threadlocal var tls_heap: ?*Heap = null;
        threadlocal var tls_index: u32 = 0;

        var idle: ?*Heap = null;
        var heap_block: []u8 = &.{};
        var shared: [if (shared_heaps) max_heaps else 0]Heap = @splat(.{});
        var shared_count: u32 = 0;
        var exit_key: if (exit_hook) std.c.pthread_key_t else void = undefined;
        var exit_key_ready: bool = false;

        pub inline fn takeHeap() ?*Heap {
            if (currentHeap()) |h| {
                @branchHint(.likely);
                return h;
            }
            return adoptHeap();
        }

        /// The heap for a free. Null in a thread that has none: nothing it
        /// frees is its own then, and it needs no heap for that.
        pub inline fn currentHeap() ?*Heap {
            return if (shared_heaps) lockShared() else tls_heap;
        }

        pub inline fn dropHeap(h: *Heap) void {
            if (!shared_heaps) return;
            h.mutex.unlock();
            // This load may overtake the unlock, and miss a slab queued by a
            // thread that still found the lock taken. That slab waits for the
            // heap's next use or `collect`; making sure would cost every
            // call an atomic read-modify-write.
            if (h.pending.load(.monotonic) != null) drainParked(h);
        }

        fn lockShared() *Heap {
            var n = @atomicLoad(u32, &shared_count, .monotonic);
            if (n == 0) {
                @branchHint(.unlikely);
                checks.ensureSecret();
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
            checks.ensureSecret();
            const h = blk: {
                segments.lock();
                defer segments.unlock();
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
                segments.lock();
                if (!exit_key_ready) exit_key_ready = std.c.pthread_key_create(&exit_key, threadExit) == .SUCCESS;
                const ready = exit_key_ready;
                segments.unlock();
                // Without the hook (a process may run out of keys) the heap
                // is lost with its thread. The thread can work until then.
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
                if (s != no_slab and s.used == 0 and s.seal()) {
                    current.* = no_slab;
                    segments.releaseSlabs(s, 1);
                }
                var next = queue.first;
                while (next) |x| {
                    next = x.next;
                    if (x.used != 0 or !x.seal()) continue;
                    queue.remove(x);
                    segments.releaseSlabs(x, 1);
                }
            }
            // A slab queued before this is seen here, one after it by the
            // thread that queues it.
            h.parked.store(true, .seq_cst);
            drainParked(h);
            segments.lock();
            defer segments.unlock();
            h.next_idle = idle;
            idle = h;
        }

        /// Finds a slab with room once the current one's pass has ended.
        pub noinline fn refill(h: *Heap, class: usize, ra: usize) ?*Slab {
            const old = h.current[class];
            drain(h, 32);
            if (old != no_slab) {
                h.current[class] = no_slab;
                // Too little room is not worth a pass; `settle` brings it back.
                if (hasRoom(old)) h.queues[class].push(old) else old.full = true;
            }
            const s = if (h.queues[class].first) |s| blk: {
                h.queues[class].remove(s);
                s.startPass();
                if (s.avail == 0) assert(s.advance());
                break :blk s;
            } else blk: {
                const run = segments.takeChecked(1, ra) orelse return null;
                run[0].init(class, h, config.reuse_window);
                break :blk &run[0];
            };
            h.current[class] = s;
            return s;
        }

        inline fn hasRoom(s: *const Slab) bool {
            return s.capacity -| s.used >= @max(1, s.capacity / 8);
        }

        /// Counts a free by another thread, whose bit in `remote` is already
        /// set, and queues the slab for its owner if it is the first one.
        pub inline fn countRemote(s: *Slab) void {
            // Read first: after the count the slab may be someone else's.
            const owner = s.owner;
            if (s.remote_count.fetchAdd(1, .acq_rel) != 0) return;
            var head = owner.pending.load(.monotonic);
            while (true) {
                s.remote_next = head;
                head = owner.pending.cmpxchgWeak(head, s, .seq_cst, .monotonic) orelse break;
            }
            if (shared_heaps or owner.parked.load(.seq_cst)) drainParked(owner);
        }

        /// Takes in slabs other threads freed slots of, a bounded number so
        /// that no single allocation pays for a long backlog.
        pub fn drain(h: *Heap, limit: usize) void {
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
                const twice = s.freed_twice;
                s.freed_twice = 0;
                const base = s.base;
                const slot = s.slot;
                settle(h, s);
                if (twice != 0) {
                    @branchHint(.cold);
                    checks.report(.double_free, base + (twice - 1) * slot, slot, 0);
                }
            }
        }

        const all_slabs = std.math.maxInt(usize);

        /// Takes in everything other threads freed that this thread
        /// allocated, and gives empty slabs back. Allocating and freeing do
        /// it bit by bit; call this in a thread that is about to be idle for
        /// long after handing a lot of memory to others.
        pub fn collect() void {
            if (!shared_heaps) {
                if (tls_heap) |h| tidy(h);
                return;
            }
            // The caller holds none of them, so it can wait.
            for (&shared) |*h| {
                spinLock(&h.mutex);
                tidy(h);
                dropHeap(h);
            }
        }

        fn tidy(h: *Heap) void {
            drain(h, all_slabs);
            for (h.current) |s| settle(h, s);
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
        pub noinline fn settle(h: *Heap, s: *Slab) void {
            const current = h.current[s.class];
            const queue = &h.queues[s.class];
            if (s.full and hasRoom(s)) {
                s.full = false;
                queue.push(s);
            }
            if (s.used != 0) return;
            // Keep one empty slab, so a loop around it doesn't thrash: the
            // current one, or the last in the queue.
            const spare = if (s != current) s else queue.first orelse return;
            if (!spare.queued or spare.used != 0) return;
            const only = queue.first == queue.last and (current == no_slab or current.used != 0);
            if (only or !spare.seal()) return;
            queue.remove(spare);
            segments.releaseSlabs(spare, 1);
        }
    };
}
