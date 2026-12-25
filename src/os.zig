//! The few operating system calls the allocator needs beyond mapping memory.
//! Everything here is best effort: a platform without a call loses only the
//! guard page or the early return of memory, never correctness.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const windows = std.os.windows;

const page_min = std.heap.page_size_min;
const is_windows = builtin.os.tag == .windows;

/// Maps zeroed pages, aligned to any power of two.
pub fn map(len: usize, alignment: std.mem.Alignment) ?[*]u8 {
    if (failing(.map)) return null;
    if (is_windows and alignment.toByteUnits() > 64 * 1024) return mapAligned(len, alignment);
    return std.heap.PageAllocator.map(len, alignment);
}

/// Windows can only release a whole reservation, so an aligned one can't be
/// cut out of a bigger one. Find an aligned hole, then ask for exactly that;
/// another thread may take it in between, so try a few times.
fn mapAligned(len: usize, alignment: std.mem.Alignment) ?[*]u8 {
    const reserve = 0x2000;
    const commit = 0x1000;
    for (0..16) |_| {
        const probe = kernel32.VirtualAlloc(null, len + alignment.toByteUnits(), reserve, 0x01) orelse return null;
        const wanted = alignment.forward(@intFromPtr(probe));
        _ = kernel32.VirtualFree(probe, 0, 0x8000);
        if (kernel32.VirtualAlloc(@ptrFromInt(wanted), len, reserve | commit, 0x04)) |p| return @ptrCast(p);
    }
    return null;
}

/// Makes a mapping longer or shorter, moving it if need be, without copying.
/// Null, and nothing changed, where the system can't.
pub fn remap(memory: []align(page_min) u8, new_len: usize) ?[*]align(page_min) u8 {
    if (builtin.os.tag != .linux or failing(.remap)) return null;
    const moved = posix.mremap(memory.ptr, memory.len, new_len, .{ .MAYMOVE = true }, null) catch return null;
    return moved.ptr;
}

pub fn unmap(memory: []align(page_min) u8) void {
    std.heap.PageAllocator.unmap(memory);
}

const kernel32 = struct {
    extern "kernel32" fn VirtualAlloc(addr: ?*anyopaque, len: usize, kind: u32, prot: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn VirtualFree(addr: *anyopaque, len: usize, kind: u32) callconv(.winapi) c_int;
    extern "kernel32" fn DiscardVirtualMemory(addr: *anyopaque, len: usize) callconv(.winapi) u32;
    extern "kernel32" fn VirtualProtect(addr: *anyopaque, len: usize, prot: u32, old: *u32) callconv(.winapi) c_int;
};

pub const Access = enum { none, read_write };

/// Sets the access of whole pages. False if the system refuses.
pub fn protect(memory: []align(page_min) u8, access: Access) bool {
    if (failing(.protect)) return false;
    if (is_windows) {
        var old: u32 = 0;
        const prot: u32 = if (access == .none) 0x01 else 0x04;
        return kernel32.VirtualProtect(memory.ptr, memory.len, prot, &old) != 0;
    }
    const prot: posix.PROT = if (access == .none) .{} else .{ .READ = true, .WRITE = true };
    if (builtin.os.tag == .linux) return posix.errno(std.os.linux.mprotect(memory.ptr, memory.len, prot)) == .SUCCESS;
    if (builtin.link_libc) return std.c.mprotect(memory.ptr, memory.len, prot) == 0;
    return false;
}

/// Gives the pages back to the system. What they hold afterwards is anything:
/// zeros, or the old contents.
pub fn discard(memory: []align(page_min) u8) void {
    switch (builtin.os.tag) {
        .linux => posix.madvise(memory.ptr, memory.len, posix.MADV.DONTNEED) catch {},
        .windows => _ = kernel32.DiscardVirtualMemory(memory.ptr, memory.len),
        else => if (@hasDecl(posix.MADV, "FREE")) posix.madvise(memory.ptr, memory.len, posix.MADV.FREE) catch {},
    }
}

const Call = enum { map, protect, remap };

/// For tests: the call the system refuses this thread from now on.
pub threadlocal var refused: ?Call = null;

pub inline fn failing(call: Call) bool {
    return builtin.is_test and refused == call;
}

/// A per-process secret from the system's random source, mixed with the addresses the loader randomized.
pub fn secret() usize {
    var seed: u64 = 0;
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.getrandom(std.mem.asBytes(&seed), 8, 1),
        .macos, .ios, .tvos, .watchos, .visionos => std.c.arc4random_buf(std.mem.asBytes(&seed), 8),
        else => std.Options.debug_io.randomSecure(std.mem.asBytes(&seed)) catch {},
    }
    seed ^= @intFromPtr(&seed);
    // Where this function was loaded.
    seed = std.hash.int(seed) ^ @intFromPtr(&secret);
    return @truncate(std.hash.int(seed));
}

/// For locks held only briefly, inside an allocator that may not wait for
/// anything that allocates.
pub fn spinLock(mutex: *std.atomic.Mutex) void {
    var spins: u32 = 0;
    while (!mutex.tryLock()) {
        spins += 1;
        if (spins < 64) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
}
