# zigward laws

What the allocator promises. `zig build laws` runs each law's test, then
breaks the code that keeps it and checks that the test notices.

## no-shared-memory

No two live allocations overlap, and none loses its contents, its alignment or its place in the count.

- Source: README.md
- Enforced by: test `ward::no-shared-memory: random use keeps contents, alignment and counts right`, test `ward::no-shared-memory: slots are reused late, but within the window`, test `ward::no-shared-memory: resizing in place uses the whole slot and no more`
- Subject: `src/slab.zig:Slab.advance`, `src/ward.zig:Ward.tryResize`
- Status: agreed 2026-12-24

## remote-frees-arrive

No slot freed by another thread is lost or handed out before that free.

- Source: README.md
- Enforced by: test `ward::remote-frees-arrive: threads free each other's memory, across generations of threads`, test `ward::remote-frees-arrive: slabs that empty while they are drained`
- Subject: `src/slab.zig:Slab.harvest`, `src/heaps.zig:Heaps.drain`
- Status: agreed 2026-12-24

## memory-comes-back

No slab stays in use once everything in it is freed, whichever thread frees it, except two per size class, the one it hands out from and a spare (one, once the thread is gone or called `collect`), and except what a thread that is still running but idle allocated, until it allocates, frees or calls `collect`.

- Source: README.md
- Enforced by: test `ward::memory-comes-back: a finished thread's allocations`, test `ward::memory-comes-back: what an idle thread allocated, when it collects`, test `ward::memory-comes-back: a finished thread's heap keeps one empty slab per size`, test `ward::memory-comes-back: a running thread keeps two empty slabs per size at most`, test `ward::memory-comes-back: freed by a thread that can't get a heap of its own`
- Subject: `src/heaps.zig:Heaps.drainParked`, `src/heaps.zig:Heaps.collect`, `src/heaps.zig:Heaps.settle`
- Status: agreed 2026-12-25

## bad-frees-are-refused

No free or resize of a pointer, length or alignment that isn't a live allocation changes the heap.

- Source: README.md
- Enforced by: test `ward::bad-frees-are-refused: a wrong length, a wrong alignment and an inner pointer`, test `ward::bad-frees-are-refused: a double free`, test `ward::bad-frees-are-refused: a double free from two threads`, test `ward::bad-frees-are-refused: two threads freeing the same allocation at once`, test `ward::bad-frees-are-refused: a huge length on a small pointer`, test `ward::bad-frees-are-refused: resizing a sample or a foreign pointer`, test `ward::bad-frees-are-refused: a resize after the free`, test `ward::bad-frees-are-refused: the length from before a resize, or of the slot's last user`, test `ward::bad-frees-are-refused: one report for one bad call`, test `ward::bad-frees-are-refused: a slab isn't given up under another thread's second free`, test `ward::bad-frees-are-refused: samples given with a wrong length or after their free`
- Subject: `src/ward.zig:Ward.check`, `src/slab.zig:Slab.isFreed`, `src/huge.zig:Huge.check`, `src/slab.zig:Slab.seal`, `src/ward.zig:Ward.checkLive`, `src/sample.zig:Pool.check`
- Status: agreed 2026-12-25

## overflows-are-found

No write just past an allocation survives its free unnoticed.

- Source: README.md
- Enforced by: test `ward::overflows-are-found: a write past the end, for every size`
- Subject: `src/checks.zig:Checks.canaryIntact`
- Status: agreed 2026-12-24

## late-writes-are-found

No slot or medium allocation with a changed fill is handed out again, as long as its memory stayed with the allocator.

- Source: README.md
- Enforced by: test `ward::late-writes-are-found: a write after free, when the slot comes round again`, test `ward::late-writes-are-found: in a medium allocation`, test `ward::late-writes-are-found: and only the memory written to is given up`
- Subject: `src/checks.zig:Checks.poisonIntact`, `src/segments.zig:Segments.takeChecked`
- Status: agreed 2026-12-25

## stale-handles-find-nothing

In the pool that made it, no handle reaches an object other than the one it was made for.

- Source: README.md
- Enforced by: test `ward::stale-handles-find-nothing: a handle outlives its object`, test `ward::stale-handles-find-nothing: a slot out of generations is retired`
- Subject: `src/pool.zig:Pool.get`, `src/pool.zig:Pool.remove`
- Status: agreed 2026-12-24

## leaks-are-listed

With `track_leaks`, `leaks` lists every live allocation once, with its current length, and nothing that was freed.

- Source: README.md
- Enforced by: test `ward::leaks-are-listed: what is live, by the place that allocated it`, test `ward::leaks-are-listed: resized, moved and wrongly freed allocations`, test `ward::leaks-are-listed: threads that free each other's memory`, test `ward::leaks-are-listed: a free that was refused`, test `ward::leaks-are-listed: written past its end with what freed memory holds`, test `ward::leaks-are-listed: while a refused free is being reported`, test `ward::leaks-are-listed: nothing two threads freed at once`, test `ward::leaks-are-listed: with the length it has, and only that length frees it`, test `ward::leaks-are-listed: no allocation without a record`, test `ward::leaks-are-listed: the newer of two allocations at an address`
- Subject: `src/leaks.zig:Leaks.free`, `src/leaks.zig:Leaks.alloc`, `src/leaks.zig:Leaks.change`, `src/leaks.zig:Leaks.settle`, `src/leaks.zig:Leaks.take`, `src/ward.zig:Ward.isGone`
- Status: agreed 2026-12-25

## error-paths-are-checked

With any one of a function's allocations failing, `checkErrorPaths` finds what the function leaks and what it frees wrongly, and it fails no function that does neither.

- Source: README.md
- Enforced by: test `ward::error-paths-are-checked: what they leak or free twice is found, and nothing else`
- Subject: `src/error_paths.zig:checkErrorPaths`, `src/error_paths.zig:attempt`, `src/error_paths.zig:countOf`
- Status: agreed 2026-12-28
