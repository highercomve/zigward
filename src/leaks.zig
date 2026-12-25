//! Remembers where every live allocation was made (`Config.track_leaks`), so
//! what is never freed can be listed with the code that allocated it.
//!
//! It wraps the allocator's calls instead of adding to them: with the option
//! off none of this is compiled and nothing gets slower. With it on, every
//! allocation unwinds the stack and all threads share one lock.

const std = @import("std");
const public = @import("config.zig");
const os = @import("os.zig");
const spinLock = os.spinLock;
const Alignment = std.mem.Alignment;
const Leak = public.Leak;
const Problem = public.Problem;
const Resized = public.Resized;

/// Never the allocator being watched.
const own = std.heap.page_allocator;

/// Wraps `inner`: an allocator's calls, which return what is wrong instead of
/// reporting it. By the time that is reported the records are right again.
/// The configuration only keeps two allocators' records apart.
pub fn Leaks(comptime config: public.Config, comptime inner: anytype) type {
    return struct {
        const Record = struct { len: usize, alignment: Alignment, stack: Leak.Stack };

        var lock: std.atomic.Mutex = .unlocked;
        /// By address. Removing leaves no gaps, so it stays fast however long
        /// the program runs.
        var records: std.AutoArrayHashMapUnmanaged(usize, Record) = .empty;
        /// Records `take` holds out for a moment. They keep their room.
        var taken: usize = 0;

        comptime {
            std.debug.assert(config.track_leaks);
        }

        pub fn alloc(len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const p = inner.alloc(len, alignment, ra) orelse return null;
            const record: Record = .{ .len = len, .alignment = alignment, .stack = capture(ra) };
            const kept = blk: {
                spinLock(&lock);
                defer lock.unlock();
                if (os.failing(.map)) break :blk false;
                records.ensureTotalCapacity(own, records.count() + taken + 1) catch break :blk false;
                records.putAssumeCapacity(@intFromPtr(p), record);
                break :blk true;
            };
            if (kept) return p;
            _ = inner.free(p[0..len], alignment, ra);
            return null;
        }

        /// Takes out the record of an allocation that is about to be freed or
        /// moved: from then on the address may be another thread's. Null if
        /// there is none; `inner` knows what is wrong then.
        fn take(memory: []u8, alignment: Alignment) error{WrongSize}!?Record {
            spinLock(&lock);
            defer lock.unlock();
            const r = records.get(@intFromPtr(memory.ptr)) orelse return null;
            if (r.len != memory.len or r.alignment != alignment) return error.WrongSize;
            _ = records.swapRemove(@intFromPtr(memory.ptr));
            taken += 1;
            return r;
        }

        /// Ends a `take`: with the record, or null if the allocation is gone.
        /// One that is there by now is newer: the address was handed out again.
        fn settle(address: usize, record: ?Record) void {
            spinLock(&lock);
            defer lock.unlock();
            taken -= 1;
            const r = record orelse return;
            const entry = records.getOrPutAssumeCapacity(address);
            if (!entry.found_existing) entry.value_ptr.* = r;
        }

        pub fn free(memory: []u8, alignment: Alignment, ra: usize) ?Problem {
            const record = take(memory, alignment) catch return .wrong_size;
            const problem = inner.free(memory, alignment, ra);
            if (record) |r| settle(@intFromPtr(memory.ptr), if (stillLive(problem)) r else null);
            return problem;
        }

        pub fn resize(memory: []u8, alignment: Alignment, new_len: usize) Resized {
            return change(inner.resize, memory, alignment, new_len);
        }

        pub fn remap(memory: []u8, alignment: Alignment, new_len: usize) Resized {
            return change(inner.remap, memory, alignment, new_len);
        }

        fn change(call: anytype, memory: []u8, alignment: Alignment, new_len: usize) Resized {
            const record = take(memory, alignment) catch return .{ .refused = .wrong_size };
            const result = call(memory, alignment, new_len);
            var r = record orelse return result;
            switch (result) {
                .at => |p| {
                    r.len = new_len;
                    settle(@intFromPtr(p), r);
                },
                .no_room => settle(@intFromPtr(memory.ptr), r),
                .refused => |problem| settle(@intFromPtr(memory.ptr), if (stillLive(problem)) r else null),
            }
            return result;
        }

        /// After a double free by two threads at once the memory is gone,
        /// also for the one that had the record and lost.
        fn stillLive(problem: ?Problem) bool {
            return if (problem) |p| p != .double_free else false;
        }

        fn capture(ra: usize) Leak.Stack {
            var stack: Leak.Stack = @splat(0);
            var n = std.debug.captureCurrentStackTrace(.{ .first_address = ra }, &stack).return_addresses.len;
            // The caller isn't on the stack (a tail call, or it gave no
            // address): better all of it, these functions included.
            if (n == 0) n = std.debug.captureCurrentStackTrace(.{}, &stack).return_addresses.len;
            n = @min(n, stack.len);
            @memset(stack[n..], 0);
            // Can't unwind here at all: the caller may still be known.
            if (n == 0) stack[0] = ra;
            return stack;
        }

        /// What is allocated now, one entry per place it was allocated from,
        /// the most bytes first. The caller frees the slice. `gpa` must not
        /// be the allocator this is about.
        pub fn leaks(gpa: std.mem.Allocator) error{OutOfMemory}![]Leak {
            var places: std.AutoArrayHashMapUnmanaged(Leak.Stack, Leak) = .empty;
            defer places.deinit(gpa);
            {
                spinLock(&lock);
                defer lock.unlock();
                for (records.values()) |r| {
                    const place = try places.getOrPutValue(gpa, r.stack, .{ .count = 0, .bytes = 0, .stack = r.stack });
                    place.value_ptr.count += 1;
                    place.value_ptr.bytes += r.len;
                }
            }
            const list = try gpa.dupe(Leak, places.values());
            std.mem.sort(Leak, list, {}, struct {
                fn more(_: void, x: Leak, y: Leak) bool {
                    return x.bytes > y.bytes;
                }
            }.more);
            return list;
        }

        /// Prints `leaks` to stderr. Returns how many allocations they are.
        pub fn reportLeaks() usize {
            const list = leaks(own) catch {
                std.debug.print("zigward: out of memory while listing leaks\n", .{});
                spinLock(&lock);
                defer lock.unlock();
                return records.count();
            };
            defer own.free(list);
            var total: usize = 0;
            for (list) |leak| {
                total += leak.count;
                std.debug.print("zigward: leaked {d} bytes in {d} allocation(s) from:\n", .{ leak.bytes, leak.count });
                std.debug.dumpStackTrace(&.{ .return_addresses = @constCast(leak.addresses()), .skipped = .none });
            }
            return total;
        }
    };
}
