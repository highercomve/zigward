//! Allocations too big for a segment, or aligned above a slab: each is a
//! mapping of its own between two guard pages.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const slab = @import("slab.zig");
const Checks = @import("checks.zig").Checks;
const Segments = @import("segments.zig").Segments;
const Config = @import("config.zig").Config;
const Problem = @import("config.zig").Problem;
const Alignment = std.mem.Alignment;
const max_medium = slab.max_medium;

const Header = struct {
    magic: usize,
    /// The whole mapping, guards included.
    map_len: usize,
    offset: usize,
    len: usize,
    alignment: u8,
};

pub fn Huge(comptime config: Config) type {
    return struct {
        const checks = Checks(config);
        const segments = Segments(config);

        /// Live allocations, and their bytes.
        pub var live: std.atomic.Value(usize) = .init(0);
        pub var bytes: std.atomic.Value(usize) = .init(0);

        /// Mapping: header page, guard page, data (its end against the last
        /// guard, as far as the alignment allows), guard page.
        pub noinline fn alloc(len: usize, alignment: Alignment) ?[*]u8 {
            segments.ensureSecret();
            const page = std.heap.pageSize();
            const guard = guardLen();
            const a = alignment.toByteUnits();
            const data = std.mem.alignForward(usize, len + checks.canary_room, page);
            const front = @max(page + guard, a);
            const map_len = front + data + guard;
            const base = os.map(map_len, .fromByteUnits(@max(page, a))) orelse return null;
            const slack = data - (len + checks.canary_room);
            // Without a front guard page there is nothing to separate.
            const offset = front + std.mem.alignBackward(usize, slack, @max(a, 16));
            const p = base + offset;
            const header = headerOf(p, page, guard);
            header.* = .{
                .magic = checks.secret ^ @intFromPtr(header),
                .map_len = map_len,
                .offset = offset,
                .len = len,
                .alignment = @intFromEnum(alignment),
            };
            _ = setGuards(base[0..map_len], front, .none);
            checks.setCanary(p, len, alignment);
            _ = live.fetchAdd(1, .monotonic);
            _ = bytes.fetchAdd(len, .monotonic);
            return p;
        }

        inline fn guardLen() usize {
            return if (config.guard_pages) std.heap.pageSize() else 0;
        }

        /// Opens or closes both guards of a mapping whose data starts at
        /// `front`. False if the system refuses either.
        fn setGuards(mapping: []u8, front: usize, access: os.Access) bool {
            const guard = guardLen();
            if (guard == 0) return true;
            const first = os.protect(@alignCast(mapping[front - guard ..][0..guard]), access);
            const last = os.protect(@alignCast(mapping[mapping.len - guard ..]), access);
            return first and last;
        }

        /// The header is the page before the front guard.
        inline fn headerOf(p: [*]u8, page: usize, guard: usize) *Header {
            const data = std.mem.alignBackward(usize, @intFromPtr(p), page);
            return @ptrFromInt(data - guard - page);
        }

        fn check(memory: []u8, alignment: Alignment, ra: usize) ?*Header {
            const page = std.heap.pageSize();
            const guard = guardLen();
            const address = @intFromPtr(memory.ptr);
            if (segments.inSegment(address)) {
                checks.report(.wrong_size, address, memory.len, ra);
                return null;
            }
            const header = headerOf(memory.ptr, page, guard);
            const problem: Problem = if (header.magic != checks.secret ^ @intFromPtr(header))
                .invalid_pointer
            else if (header.len != memory.len or header.alignment != @intFromEnum(alignment))
                .wrong_size
            else if (config.canary and !checks.canaryIntact(memory, alignment))
                .overflow
            else
                return header;
            checks.report(problem, address, memory.len, ra);
            return null;
        }

        pub noinline fn free(memory: []u8, alignment: Alignment, ra: usize) void {
            const header = check(memory, alignment, ra) orelse return;
            _ = live.fetchSub(1, .monotonic);
            _ = bytes.fetchSub(memory.len, .monotonic);
            const map_len = header.map_len;
            const base = memory.ptr - header.offset;
            header.magic = 0;
            os.unmap(@alignCast(base[0..map_len]));
        }

        pub fn resize(memory: []u8, alignment: Alignment, new_len: usize, new_need: usize, ra: usize) bool {
            const header = check(memory, alignment, ra) orelse return false;
            if (new_need <= max_medium) return false;
            const guard = guardLen();
            const room = header.map_len - guard - header.offset - checks.canary_room;
            if (new_len > room or new_len < room / 2) return false;
            _ = bytes.fetchAdd(new_len -% memory.len, .monotonic);
            header.len = new_len;
            checks.setCanary(memory.ptr, new_len, alignment);
            return true;
        }

        /// Grows a mapping by moving its pages instead of copying them.
        pub fn remap(memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const need = checks.sizeNeeded(memory.len, alignment) orelse return null;
            const new_need = checks.sizeNeeded(new_len, alignment) orelse return null;
            if (builtin.os.tag != .linux or need <= max_medium or new_need <= max_medium) return null;
            const page = std.heap.pageSize();
            if (alignment.toByteUnits() > page) return null;
            const header = check(memory, alignment, ra) orelse return null;
            const guard = guardLen();
            const old_len = header.map_len;
            const offset = header.offset;
            const map_len = std.mem.alignForward(usize, offset + new_len + checks.canary_room, page) + guard;
            const base = memory.ptr - offset;
            // `mremap` moves one mapping, so the guards must be ordinary
            // pages again for a moment.
            if (!setGuards(base[0..old_len], page + guard, .read_write)) {
                _ = setGuards(base[0..old_len], page + guard, .none);
                return null;
            }
            const moved: ?[*]u8 = if (std.posix.mremap(@alignCast(base), old_len, map_len, .{ .MAYMOVE = true }, null)) |m| m.ptr else |_| null;
            const now = moved orelse base;
            const now_len = if (moved != null) map_len else old_len;
            _ = setGuards(now[0..now_len], page + guard, .none);
            if (moved == null) return null;
            const new_header: *Header = @ptrCast(@alignCast(now));
            new_header.magic = checks.secret ^ @intFromPtr(new_header);
            new_header.map_len = map_len;
            new_header.len = new_len;
            _ = bytes.fetchAdd(new_len -% memory.len, .monotonic);
            checks.setCanary(now + offset, new_len, alignment);
            return now + offset;
        }
    };
}
