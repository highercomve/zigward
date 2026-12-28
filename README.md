# zigward

A general-purpose allocator for Zig 0.16 that checks how memory is used and
is fast enough to ship. It works behind `std.mem.Allocator`, on 64-bit Linux,
Android, Windows, macOS and iOS.

```sh
zig fetch --save git+https://github.com/highercomve/zigward
```

```zig
const zigward = @import("zigward");
const gpa = zigward.Ward(.{}).allocator;
```

## What it finds

| Mistake | Found |
|---|---|
| Double free | Always, until the slot is handed out again. That takes a pass over at least 4 KiB of its size class, or two slots. Above 960 KiB: a report or a fault |
| Resize after free | As a double free |
| Free of a pointer it never returned, or into the middle of an allocation | Always (an allocation above 960 KiB: a report or a fault) |
| Wrong length or alignment on free or resize | Always, up to the odds of guessing 63 secret bits |
| Write just past the end | On free or resize, if it changes one of the 8 bytes after the allocation. Above 960 KiB a guard page also stops it at once |
| Write after free | When the memory is used again, if it hit the first 64 bytes. Not in small slots whose whole 64 KiB slab was given up in between, nor in memory given back to the system |
| Read after free | Only in sampled allocations, about one in 8192 of those up to a page, or above 960 KiB. Others read the fill `0xDF`, so a pointer from there faults |
| Leaks | `stats()` counts what is live. With `track_leaks`, `reportLeaks()` prints where it was allocated |

It does **not** make Zig memory safe. A stale pointer whose slot was handed
out again looks like a valid one to any allocator, and so does a read out of
bounds. Memory from C libraries never passes through here.

In Debug and ReleaseSafe `Allocator.free` fills the slice before the
allocator sees it, so a wrong slice has already been written to by then.

For objects whose users may outlive them, use handles, which do catch every
stale use:

```zig
var windows: zigward.Pool(Window) = .empty;
const h = try windows.add(gpa, window);
_ = windows.remove(h);
windows.get(h); // null, for good
```

## Options

`Ward(.{ ... })` takes `canary`, `poison`, `verify_poison`, `guard_pages`,
`sample_every`, `reuse_window`, `retain_slabs`, `track_leaks` and `on_problem`; see
`Config` in `src/config.zig`. A problem panics unless `on_problem` is set. A
crash handler can ask `sampleAt(address)` who allocated and freed the memory.

Each distinct configuration is one allocator with global state.

### Testing error paths

A leak on an error path shows only when that error happens. This makes it
happen, for every allocation in turn:

```zig
fn readConfig(gpa: std.mem.Allocator, text: []const u8) !void {
    var config = try Config.parse(gpa, text);
    defer config.deinit(gpa);
}

test "parsing a config frees everything, whatever fails" {
    try zigward.checkErrorPaths(readConfig, .{"a = 1"});
}
```

It prints which allocation failed, where the leaked memory was allocated and
any wrong free, such as an `errdefer` for memory a list already owns. Only
failing allocations are tried: paths behind an I/O error need their own tests.

### Reading the source for mistakes

Some mistakes show without running anything. In your `build.zig`:

```zig
@import("zigward").addCheckStep(b, .{});
```

`zig build ward-check -- --check warn` then fails on an allocation that leaks
if a later line returns an error, and on returning memory that a `defer` frees
or that is on the stack. [zigatlas](https://github.com/highercomve/zigatlas)
does the work and reports its other warnings too; its README says what it
can't see. The report is in `zig-out/ward-check`. Memory from an arena is fine
to leave behind: if one enters where no caller is visible, such as a handler
that a framework calls, name it with `.arenas = &.{"src/handlers.zig:gpa"}`.

### Finding leaks

```zig
const Heap = zigward.Ward(.{ .track_leaks = true });
// ... run the program on Heap.allocator, let it clean up, then:
if (Heap.reportLeaks() != 0) std.process.exit(1);
```

It prints each place whose allocations are still live, with its stack, count
and bytes; `leaks(gpa)` returns the same as a list. It works in every build
mode, but the stacks are only names and lines if the program isn't stripped.

Keep it to tests and leak hunts: every allocation unwinds the stack and takes
a lock shared by all threads. Off, which is the default, none of it is
compiled in.

## Speed

Nanoseconds per allocation and free, AMD Ryzen 7 7800X3D, ReleaseFast, best of
4 runs on a machine that was not idle; expect 10 to 20% noise. `canary` is zigward
without fill and sampling.

| Workload | smp | glibc | mimalloc | canary | zigward |
|---|---|---|---|---|---|
| 32 bytes, alloc then free | 6.7 | 5.0 | 5.5 | 9.4 | 11.3 |
| 1000 bytes, alloc then free | 6.7 | 5.7 | 6.2 | 11.0 | 12.7 |
| 100 kB, alloc then free | 6251 | 188 | 191 | 27 | 30 |
| 10 000 nodes, freed in random order | 10.8 | 8.7 | 8.7 | 16.6 | 21.5 |
| Mixed sizes, 8192 live | 40.1 | 12.8 | 12.9 | 30.7 | 36.2 |
| Growing lists, per append | 3.1 | 0.7 | 0.7 | 0.6 | 0.6 |
| JSON parse and write, µs | 104 | 75 | 76 | 77 | 77 |
| String map, per key | 98 | 70 | 76 | 85 | 90 |
| Mixed sizes, 4 threads | 91 | 12.4 | 13.2 | | 42.8 |
| JSON, 4 threads, µs | 116 | 77 | 77 | | 79 |
| Freed by another thread | 33 | 18 | 18 | | 32 |

With several threads it is the time each of them takes per operation. After
the mixed sizes with 4 threads the process holds 10 MB (smp 76, glibc 102,
mimalloc 102).

glibc and mimalloc are faster at plain small allocations and with several
threads. In ReleaseSafe the allocator's own safety checks are compiled in too
and small allocations cost about two to three times `smp_allocator`'s.

Repeat it with `zig build bench` and `bench/run.py`.

## Limits

- 64-bit only.
- Without libc, and always on Windows, threads share heaps through a lock.
- A finished thread's heap waits for the next new thread; slabs still in use
  stay with it.
- What other threads free goes back to the system when the thread that
  allocated it next allocates or frees. One that goes idle after handing out a
  lot can call `Ward(.{}).collect()`.
- A thread-exit destructor that keeps using the allocator in every round of
  destructors leaves that thread's heap unused for good.
- If the process has no `pthread_key_t` left, a thread's heap is lost when the
  thread exits.
- Of two threads that free the same allocation at the same moment one is
  refused. If that one is held up in between for so long that the memory is
  already in use again, or unmapped, it is as late as any stale pointer.
- `on_problem` must not allocate from the same allocator, free to it or call
  `collect`.
- If `on_problem` returns after a late write, the memory written to stays out of
  use, and its 64 KiB slab in memory, for as long as the program runs.
- At most 64 samples are live at a time. A program that keeps far more than
  500 000 small allocations soon gets no new ones.
- Tested on Linux x86-64, on macOS arm64, on Linux arm64 under QEMU and on
  Windows x86-64 under Wine. The iOS build is only compiled.

## Work on it

`zig build test` runs the tests in four builds. `zig build laws` checks
`LAWS.md`: it breaks the code each law protects, one condition at a time, and
fails if the tests don't notice
([ziglaws](https://github.com/highercomve/ziglaws)).
`zig build atlas` maps the code and checks its layers
([zigatlas](https://github.com/highercomve/zigatlas)).
