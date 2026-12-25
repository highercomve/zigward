//! What is checked besides the bitmaps: the secret canary behind every
//! allocation, the fill in freed slots, and the report when one is wrong.

const std = @import("std");
const os = @import("os.zig");
const classes = @import("classes.zig");
const slab = @import("slab.zig");
const Config = @import("config.zig").Config;
const Problem = @import("config.zig").Problem;
const Alignment = std.mem.Alignment;
const slab_len = slab.slab_len;
const max_medium = slab.max_medium;

const poison_byte = 0xDF;
const canary_len = 8;

pub fn Checks(comptime config: Config) type {
    return struct {
        pub const canary_room = if (config.canary) canary_len else 0;

        pub var secret: usize = 0;

        /// Comes before the first allocation, and before any lock: asking the
        /// system may run code of the application's (`std.Options.debug_io`).
        pub inline fn ensureSecret() void {
            if (@atomicLoad(usize, &secret, .acquire) == 0) makeSecret();
        }

        noinline fn makeSecret() void {
            // The first one counts, if two threads come here at once.
            _ = @cmpxchgStrong(usize, &secret, 0, os.secret() | 2, .release, .acquire);
        }

        /// Bytes a slot must have, null if `len` is absurd.
        pub inline fn sizeNeeded(len: usize, alignment: Alignment) ?usize {
            if (len > std.math.maxInt(usize) / 4) return null;
            const need = @max(len + canary_room, 1);
            const a = alignment.toByteUnits();
            if (a <= 16) return need;
            // Room for the padding of a mapping.
            if (a > std.math.maxInt(usize) / 4) return null;
            // A slot whose size is a power of two is aligned to it.
            if (a > slab_len) return @max(need, max_medium + 1);
            const pow = std.math.ceilPowerOfTwoAssert(usize, @max(need, a));
            // Slabs align a run of them, whatever its length.
            return if (pow > classes.max_small) @max(need, classes.max_small + 1) else pow;
        }

        inline fn canary(end: usize, alignment: Alignment) u64 {
            return @as(u64, secret ^ end) ^ (@as(u64, @intFromEnum(alignment)) << 56) | 1;
        }

        pub inline fn setCanary(p: [*]u8, len: usize, alignment: Alignment) void {
            if (!config.canary) return;
            std.mem.writeInt(u64, p[len..][0..8], canary(@intFromPtr(p) + len, alignment), .little);
        }

        /// For the end an allocation had before a resize: a free with that
        /// length must fail.
        pub inline fn dropCanary(memory: []u8) void {
            if (config.canary) std.mem.writeInt(u64, memory.ptr[memory.len..][0..8], 0, .little);
        }

        /// Whether the canary's place holds the fill: it was freed already.
        pub inline fn canaryFilled(memory: []u8) bool {
            return std.mem.readInt(u64, memory.ptr[memory.len..][0..8], .little) == fill_word;
        }

        pub inline fn canaryIntact(memory: []u8, alignment: Alignment) bool {
            const found = std.mem.readInt(u64, memory.ptr[memory.len..][0..8], .little);
            return found == canary(@intFromPtr(memory.ptr) + memory.len, alignment);
        }

        const Chunk = @Vector(16, u8);
        const fill_len = std.mem.alignForward(usize, @min(config.poison, max_medium), 16);
        const fill_word: u64 = @bitCast(@as([8]u8, @splat(poison_byte)));

        /// Fills the start of a freed slot, and its canary: left alone, that
        /// would make the length good again for whoever gets the slot next.
        /// The stores are volatile so the loop isn't turned into a `memset`
        /// call, which costs more than the few stores themselves.
        pub inline fn fillPoison(memory: []u8, slot: usize) void {
            const p = memory.ptr;
            if (config.canary) std.mem.writeInt(u64, p[memory.len..][0..8], fill_word, .little);
            if (config.poison == 0) return;
            const n = @min(slot, fill_len);
            var i: usize = 0;
            while (i < n) : (i += 16) {
                @as(*volatile Chunk, @ptrCast(@alignCast(p + i))).* = @splat(poison_byte);
            }
        }

        pub inline fn poisonIntact(p: [*]const u8, slot: usize) bool {
            if (!config.verify_poison or config.poison == 0) return true;
            const n = @min(slot, fill_len);
            var diff: Chunk = @splat(0);
            var i: usize = 0;
            while (i < n) : (i += 16) {
                diff |= @as(*const Chunk, @ptrCast(@alignCast(p + i))).* ^ @as(Chunk, @splat(poison_byte));
            }
            return @reduce(.Or, diff) == 0;
        }

        pub noinline fn report(problem: Problem, address: usize, len: usize, ra: usize) void {
            @branchHint(.cold);
            if (config.on_problem) |f| return f(.{ .problem = problem, .address = address, .len = len, .caller = ra });
            std.debug.panicExtra(if (ra == 0) null else ra, "zigward: {s} (address 0x{x}, length {d})", .{ problem.text(), address, len });
        }
    };
}
