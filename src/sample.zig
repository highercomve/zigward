//! A few allocations, picked at random, get a page of their own between two
//! inaccessible ones, and that page stays inaccessible long after the free.
//! Any touch of it, a read included, stops the program right there. Checks on
//! free can't see reads, so this is the only thing that finds them.
//!
//! One run finds such a bug only if it happens to a sampled allocation. Over
//! many runs or many users the odds add up (the idea is GWP-ASan's).

const std = @import("std");
const os = @import("os.zig");
const Problem = @import("config.zig").Problem;
const Alignment = std.mem.Alignment;

const count = 64;

pub const Sample = struct {
    state: enum { unused, live, freed } = .unused,
    address: usize = 0,
    len: usize = 0,
    alignment: Alignment = .@"1",
    /// Return addresses of the calls that allocated and freed it.
    allocated_by: usize = 0,
    freed_by: usize = 0,
};

/// All of it needs the caller's lock, except `contains`.
pub const Pool = struct {
    /// Set last, and atomically: `find` and `contains` read it unlocked.
    base: usize = 0,
    page: usize = 0,
    failed: bool = false,
    /// The slot to try next: going round reuses the longest-freed one.
    next: usize = 0,
    live: usize = 0,
    slots: [count]Sample = @splat(.{}),

    pub fn alloc(p: *Pool, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        if (p.base == 0 and !p.start()) return null;
        if (len > p.page or alignment.toByteUnits() > p.page) return null;
        const at = for (0..count) |k| {
            const i = (p.next + k) % count;
            if (p.slots[i].state != .live) break i;
        } else return null;
        const memory = p.data(at);
        if (!os.protect(memory, .read_write)) return null;
        p.next = (at + 1) % count;
        @memset(memory, fill);
        // Against the end, so the first byte past it (or past the alignment
        // gap, which `free` checks) is in the guard page.
        const offset = alignment.backward(p.page - len);
        const address = @intFromPtr(memory.ptr) + offset;
        p.slots[at] = .{ .state = .live, .address = address, .len = len, .alignment = alignment, .allocated_by = ra };
        p.live += 1;
        return memory.ptr + offset;
    }

    /// What keeps this from being a live sample, given as it was allocated.
    pub fn check(p: *const Pool, memory: []u8, alignment: Alignment) ?Problem {
        const at = p.index(@intFromPtr(memory.ptr)) orelse return .invalid_pointer;
        const s = &p.slots[at];
        if (s.address != @intFromPtr(memory.ptr)) return .invalid_pointer;
        if (s.state != .live) return .double_free;
        if (s.len != memory.len or s.alignment != alignment) return .wrong_size;
        const page = p.data(at);
        const begin = s.address - @intFromPtr(page.ptr);
        const clean = std.mem.allEqual(u8, page[0..begin], fill) and
            std.mem.allEqual(u8, page[begin + s.len ..], fill);
        return if (clean) null else .overflow;
    }

    /// Null if it is freed now.
    pub fn free(p: *Pool, memory: []u8, alignment: Alignment, ra: usize) ?Problem {
        if (p.check(memory, alignment)) |problem| return problem;
        const at = p.index(@intFromPtr(memory.ptr)).?;
        const s = &p.slots[at];
        s.state = .freed;
        s.freed_by = ra;
        p.live -= 1;
        _ = os.protect(p.data(at), .none);
        return null;
    }

    pub fn contains(p: *const Pool, address: usize) bool {
        return p.index(address) != null;
    }

    /// What is known about the sampled allocation at or next to `address`.
    pub fn find(p: *const Pool, address: usize) ?Sample {
        const at = p.index(address) orelse return null;
        return if (p.slots[at].state == .unused) null else p.slots[at];
    }

    const fill = 0xA5;

    /// Pages go guard, data, guard, data, ..., guard.
    fn start(p: *Pool) bool {
        if (p.failed) return false;
        p.page = std.heap.pageSize();
        const len = (2 * count + 1) * p.page;
        const memory = os.map(len, .fromByteUnits(p.page)) orelse return false;
        if (!os.protect(@alignCast(memory[0..len]), .none)) {
            os.unmap(@alignCast(memory[0..len]));
            p.failed = true;
            return false;
        }
        @atomicStore(usize, &p.base, @intFromPtr(memory), .release);
        return true;
    }

    fn data(p: *const Pool, at: usize) []align(std.heap.page_size_min) u8 {
        const first: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(p.base + (2 * at + 1) * p.page);
        return first[0..p.page];
    }

    /// The slot whose data page, or the guard after it, holds `address`. The
    /// first guard counts as the first slot's.
    fn index(p: *const Pool, address: usize) ?usize {
        const base = @atomicLoad(usize, &p.base, .acquire);
        if (base == 0 or address < base) return null;
        const at = (address - base -| p.page) / (2 * p.page);
        return if (at < count) at else null;
    }
};
