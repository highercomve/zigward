//! What a user of the allocator sees besides the allocator itself: its options
//! and what it reports.

const std = @import("std");

pub const Problem = enum {
    double_free,
    invalid_pointer,
    wrong_size,
    overflow,
    write_after_free,

    pub fn text(p: Problem) []const u8 {
        return switch (p) {
            .double_free => "double free",
            .invalid_pointer => "free or resize of a pointer this allocator didn't return",
            .wrong_size => "free or resize with a length the allocation doesn't have",
            .overflow => "write past the end of an allocation (or a wrong length or alignment on free)",
            .write_after_free => "write to memory after it was freed",
        };
    }
};

/// What became of a resize, between the allocator's own files.
pub const Resized = union(enum) {
    /// Done, and this is where it is now.
    at: [*]u8,
    /// Nothing wrong, but the caller has to allocate and copy.
    no_room,
    /// The allocation isn't what the caller said; nothing changed.
    refused: Problem,
};

pub const Report = struct {
    problem: Problem,
    address: usize,
    len: usize,
    /// Return address of the call that noticed it, which may be a later and
    /// innocent one. 0 if two threads freed it at once and neither is known.
    caller: usize,
};

pub const Config = struct {
    /// Eight secret bytes after every allocation, checked on free and resize.
    /// They depend on the address and the alignment, so a wrong length or
    /// alignment fails the check as well. Without them a slot kept out of use
    /// after a late write can be freed once more, unnoticed.
    canary: bool = true,
    /// Fill this much of a slot when it is freed (0: nothing). Pointers read
    /// from freed memory then fault instead of working by luck.
    poison: usize = 64,
    /// Check that fill before the slot is handed out again.
    verify_poison: bool = true,
    /// Put guard pages around allocations with their own mapping.
    guard_pages: bool = true,
    /// About one in this many small allocations gets a page of its own that
    /// faults on any use after free or past the end (0: none). Costs nothing
    /// on the fast path and two pages of address space each. It looks
    /// once per word of slots, so 64 or less gives one in up to 64. At most 64
    /// are live at a time: while a program keeps that many, there are no more.
    sample_every: u32 = 8192,
    /// Bytes of a slab to go through at least before reusing freed slots.
    /// Longer finds more stale pointers;
    /// shorter uses less memory, which adds up as every thread has a slab for
    /// every size it uses.
    reuse_window: usize = 4 * 1024,
    /// Free slabs to keep before giving their pages back to the system, or a
    /// quarter of what medium allocations use if that is more.
    retain_slabs: usize = 16,
    /// Remember where every live allocation was made, for `leaks` and
    /// `reportLeaks`. For tests: every allocation then unwinds the stack and
    /// takes a lock. Off, it costs nothing.
    track_leaks: bool = false,
    /// Called on a detected problem. If it returns, the allocator leaves the
    /// memory alone (it leaks) and carries on. It must not use this
    /// allocator, nor call `collect`; `stats`, `leaks` and `reportLeaks` are
    /// fine.
    /// Null panics.
    on_problem: ?*const fn (Report) void = null,
};

pub const Stats = struct {
    /// Live small and medium allocations.
    live: usize,
    /// Slabs in use, and segments mapped.
    slabs: usize,
    segments: usize,
    /// Live allocations with their own mapping, and their bytes.
    huge: usize,
    huge_bytes: usize,
};

/// Allocations made from one place and still live (`Config.track_leaks`).
pub const Leak = struct {
    count: usize,
    bytes: usize,
    /// The calls that led there, innermost first; zeros past the last.
    stack: Stack,

    pub const Stack = [16]usize;

    pub fn addresses(leak: *const Leak) []const usize {
        return std.mem.sliceTo(&leak.stack, 0);
    }
};
