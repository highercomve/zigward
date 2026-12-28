//! Runs a function once for every allocation it makes, failing that one, to
//! find what its error paths leak or free wrongly. They seldom run otherwise.

const std = @import("std");
const ward = @import("ward.zig");
const FailingAllocator = std.testing.FailingAllocator;

/// An allocator of its own: `noteProblem` sets the configuration apart.
const Heap = ward.Ward(.{ .track_leaks = true, .sample_every = 0, .on_problem = noteProblem });

var problems: std.atomic.Value(usize) = .init(0);
/// Set by zigward's own tests, which leak on purpose: nothing is printed.
pub var watch: ?*Watch = null;
pub const Watch = struct {
    gpa: std.mem.Allocator,
    /// Runs that something was said about.
    runs: usize = 0,
};

/// Calls `function(allocator, args...)`, which returns `!void`: first with all
/// the memory it wants, then once for each allocation that made, with that
/// one failing. It has to free all it allocates, whether it fails or not.
///
/// Prints every leak, with the allocation that failed and the place the leaked
/// memory came from, and every wrong free. Then it fails, with `MemoryMisused`
/// if there was a wrong free, else with `MemoryLeaked`. An error of the first
/// run is returned as it is; in the others any error will do, and so will
/// getting by without the memory.
///
/// For tests, one call at a time: all calls share an allocator, and what
/// leaked stays allocated.
pub fn checkErrorPaths(comptime function: anytype, args: anytype) !void {
    problems.store(0, .monotonic);
    var leaked = false;
    const all = try attempt(function, args, std.math.maxInt(usize), &leaked);
    for (0..all.alloc_index) |i| {
        const run = try attempt(function, args, i, &leaked);
        // It made fewer allocations this time.
        if (!run.has_induced_failure) break;
    }
    if (problems.load(.monotonic) != 0) return error.MemoryMisused;
    if (leaked) return error.MemoryLeaked;
}

/// One run, in which allocation number `fail_index` fails.
fn attempt(comptime function: anytype, args: anytype, fail_index: usize, leaked: *bool) !FailingAllocator {
    // Never the allocator being watched.
    const own = if (watch) |w| w.gpa else std.heap.page_allocator;
    const before = try Heap.leaks(own);
    defer own.free(before);
    const problems_before = problems.load(.monotonic);
    var failing: FailingAllocator = .init(Heap.allocator, .{ .fail_index = fail_index });
    const result = @call(.auto, function, .{failing.allocator()} ++ args);
    if (failing.has_induced_failure) result catch {} else try result;

    const after = try Heap.leaks(own);
    defer own.free(after);
    var told = false;
    if (problems.load(.monotonic) != problems_before) tellRun(&failing, &told);
    for (after) |leak| {
        const old = countOf(before, &leak);
        if (leak.count <= old.count) continue;
        leaked.* = true;
        tellRun(&failing, &told);
        say("zigward: leaked {d} bytes in {d} allocation(s) from:\n", .{ leak.bytes -| old.bytes, leak.count - old.count }, leak.addresses());
    }
    return failing;
}

/// What was live from the same place before.
fn countOf(before: []const ward.Leak, leak: *const ward.Leak) struct { count: usize, bytes: usize } {
    for (before) |b| {
        if (std.mem.eql(usize, &b.stack, &leak.stack)) return .{ .count = b.count, .bytes = b.bytes };
    }
    return .{ .count = 0, .bytes = 0 };
}

/// Says once per run which allocation failed in it.
fn tellRun(failing: *const FailingAllocator, told: *bool) void {
    if (told.*) return;
    told.* = true;
    if (watch) |w| w.runs += 1;
    if (!failing.has_induced_failure) return say("zigward: with no allocation failing:\n", .{}, &.{});
    say("zigward: when allocation {d} fails, which is made from:\n", .{failing.fail_index + 1}, std.mem.sliceTo(&failing.stack_addresses, 0));
}

fn noteProblem(r: ward.Report) void {
    _ = problems.fetchAdd(1, .monotonic);
    say("zigward: {s} (address 0x{x}, length {d}) from:\n", .{ r.problem.text(), r.address, r.len }, &.{r.caller});
}

fn say(comptime fmt: []const u8, args: anytype, stack: []const usize) void {
    if (watch != null) return;
    std.debug.print(fmt, args);
    if (stack.len > 0) std.debug.dumpStackTrace(&.{ .return_addresses = @constCast(stack), .skipped = .none });
}
