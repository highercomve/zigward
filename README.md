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
| Double free | Always, until the slot is handed out again. That takes a pass over at least 4 KiB of its size class, or two slots |
| Free of a pointer it never returned, or into the middle of an allocation | Always (an allocation above 960 KiB: a report or a fault) |
| Wrong length or alignment on free or resize | Always, up to the odds of guessing 64 secret bits |
| Write just past the end | On free or resize, if it changes one of the 8 bytes after the allocation. Above 960 KiB a guard page also stops it at once |
| Write after free | When the slot is used again, if it hit the first 64 bytes |
| Read after free | Only in sampled allocations, about one in 8192, or above 960 KiB. Others read the fill `0xDF`, so a pointer from there faults |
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
5 on a machine that was not idle; expect 10 to 20% noise. `canary` is zigward
without fill and sampling.

| Workload | smp | glibc | mimalloc | canary | zigward |
|---|---|---|---|---|---|
| 32 bytes, alloc then free | 6.7 | 5.2 | 5.4 | 9.3 | 11.4 |
| 1000 bytes, alloc then free | 6.7 | 5.8 | 6.1 | 9.8 | 12.3 |
| 100 kB, alloc then free | 6092 | 188 | 191 | 16 | 17 |
| 10 000 nodes, freed in random order | 11.2 | 8.7 | 8.7 | 13.8 | 20.5 |
| Mixed sizes, 8192 live | 39.4 | 12.7 | 12.9 | 20.9 | 28.7 |
| Growing lists, per append | 3.2 | 0.7 | 0.8 | 0.6 | 0.6 |
| JSON parse and write, µs | 108 | 76 | 75 | 78 | 77 |
| String map, per key | 98 | 68 | 79 | 82 | 85 |
| Mixed sizes, 4 threads | 118 | 13.7 | 14.7 | | 44.3 |
| JSON, 4 threads, µs | 157 | 94 | 88 | | 93 |
| Freed by another thread | 34 | 18 | 20 | | 26 |

The zigward figures are v0.1.0's. v0.1.1 keeps less freed memory: mixed sizes
are up to 40% slower, the rest is unchanged. A process with 17 threads that each
did a little of everything then idles at 26 MB (glibc 28, mimalloc 28, smp 16).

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
- `on_problem` must not allocate from the same allocator.
- Tested on Linux x86-64, on arm64 under QEMU and on Windows under Wine. The
  macOS and iOS builds have not been run.

## Work on it

`zig build test` runs the tests in four builds. `zig build laws` checks
`LAWS.md`: it breaks the code each law protects, one condition at a time, and
fails if the tests don't notice
([ziglaws](https://github.com/highercomve/ziglaws)).
`zig build atlas` maps the code and checks its layers
([zigatlas](https://github.com/highercomve/zigatlas)).
