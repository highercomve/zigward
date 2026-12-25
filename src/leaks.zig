//! Remembers where every live allocation was made (`Config.track_leaks`), so
//! what is never freed can be listed with the code that allocated it.
//!
//! It wraps the allocator's calls instead of adding to them: with the option
//! off none of this is compiled and nothing gets slower. With it on, every
//! allocation unwinds the stack and all threads share one lock.

const std = @import("std");
const public = @import("config.zig");
const spinLock = @import("segments.zig").spinLock;
const Alignment = std.mem.Alignment;
const Leak = public.Leak;
const VTable = std.mem.Allocator.VTable;

/// Never the allocator being watched.
const own = std.heap.page_allocator;

/// Tracks what is allocated through `inner`. The configuration only keeps two
/// allocators' records apart.
pub fn Leaks(comptime config: public.Config, comptime inner: VTable) type {
    return struct {
        pub const vtable: VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

        const Record = struct { len: usize, alignment: Alignment, stack: Leak.Stack };

        var lock: std.atomic.Mutex = .unlocked;
        /// By address. Removing leaves no gaps, so it stays fast however long
        /// the program runs.
        var records: std.AutoArrayHashMapUnmanaged(usize, Record) = .empty;

        comptime {
            std.debug.assert(config.track_leaks);
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const p = inner.alloc(ctx, len, alignment, ra) orelse return null;
            const record: Record = .{ .len = len, .alignment = alignment, .stack = capture(ra) };
            const kept = blk: {
                spinLock(&lock);
                defer lock.unlock();
                records.put(own, @intFromPtr(p), record) catch break :blk false;
                break :blk true;
            };
            if (kept) return p;
            inner.free(ctx, p[0..len], alignment, ra);
            return null;
        }

        /// The record goes first: once freed, the address may be another
        /// thread's. A free that doesn't match is refused, so it keeps it.
        fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
            {
                spinLock(&lock);
                defer lock.unlock();
                const address = @intFromPtr(memory.ptr);
                if (records.get(address)) |r| {
                    if (r.len == memory.len and r.alignment == alignment) _ = records.swapRemove(address);
                }
            }
            inner.free(ctx, memory, alignment, ra);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
            spinLock(&lock);
            defer lock.unlock();
            if (!inner.resize(ctx, memory, alignment, new_len, ra)) return false;
            if (records.getPtr(@intFromPtr(memory.ptr))) |r| r.len = new_len;
            return true;
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            // Held throughout: nobody else can record the old address before
            // it is given up here.
            spinLock(&lock);
            defer lock.unlock();
            const p = inner.remap(ctx, memory, alignment, new_len, ra) orelse return null;
            var entry = records.fetchSwapRemove(@intFromPtr(memory.ptr)) orelse return p;
            entry.value.len = new_len;
            // The removal just made room.
            records.putAssumeCapacity(@intFromPtr(p), entry.value);
            return p;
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
