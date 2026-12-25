# zigward laws

What the allocator promises. `zig build laws` runs each law's test, then
breaks the code that keeps it and checks that the test notices.

## no-shared-memory

No two live allocations overlap, and none loses its contents, its alignment or its place in the count.

- Source: README.md
- Enforced by: test `ward::no-shared-memory: random use keeps contents, alignment and counts right`, test `ward::no-shared-memory: slots are reused late, but within the window`, test `ward::no-shared-memory: resizing in place uses the whole slot and no more`
- Subject: `src/slab.zig:Slab.advance`, `src/ward.zig:Ward.resize`
- Status: agreed 2026-12-24

## remote-frees-arrive

No slot freed by another thread is lost or handed out before that free.

- Source: README.md
- Enforced by: test `ward::remote-frees-arrive: threads free each other's memory, across generations of threads`, test `ward::remote-frees-arrive: slabs that empty while they are drained`
- Subject: `src/slab.zig:Slab.harvest`, `src/heaps.zig:Heaps.drain`
- Status: agreed 2026-12-24

## memory-comes-back

No slab stays in use once everything in it is freed, whichever thread frees it, except one per size class, and except what a thread that is still running but idle allocated, until it allocates, frees or calls `collect`.

- Source: README.md
- Enforced by: test `ward::memory-comes-back: a finished thread's allocations`, test `ward::memory-comes-back: what an idle thread allocated, when it collects`
- Subject: `src/heaps.zig:Heaps.drainParked`, `src/heaps.zig:Heaps.collect`, `src/heaps.zig:Heaps.settle`
- Status: agreed 2026-12-24

## bad-frees-are-refused

No free of a pointer, length or alignment that isn't a live allocation changes the heap.

- Source: README.md
- Enforced by: test `ward::bad-frees-are-refused: a wrong length, a wrong alignment and an inner pointer`, test `ward::bad-frees-are-refused: a double free`, test `ward::bad-frees-are-refused: a double free from two threads`, test `ward::bad-frees-are-refused: two threads freeing the same allocation at once`, test `ward::bad-frees-are-refused: a huge length on a small pointer`, test `ward::bad-frees-are-refused: resizing a sample or a foreign pointer`
- Subject: `src/ward.zig:Ward.check`, `src/slab.zig:Slab.isFreed`, `src/huge.zig:Huge.check`
- Status: agreed 2026-12-24

## overflows-are-found

No write just past an allocation survives its free unnoticed.

- Source: README.md
- Enforced by: test `ward::overflows-are-found: a write past the end, for every size`
- Subject: `src/checks.zig:Checks.canaryIntact`
- Status: agreed 2026-12-24

## late-writes-are-found

No slot with a changed fill is handed out again.

- Source: README.md
- Enforced by: test `ward::late-writes-are-found: a write after free, when the slot comes round again`
- Subject: `src/checks.zig:Checks.poisonIntact`
- Status: agreed 2026-12-24

## stale-handles-find-nothing

No handle reaches an object other than the one it was made for.

- Source: README.md
- Enforced by: test `ward::stale-handles-find-nothing: a handle outlives its object`, test `ward::stale-handles-find-nothing: a slot out of generations is retired`
- Subject: `src/pool.zig:Pool.get`, `src/pool.zig:Pool.remove`
- Status: agreed 2026-12-24

## leaks-are-listed

With `track_leaks`, `leaks` lists every live allocation once, with its current length, and nothing that was freed.

- Source: README.md
- Enforced by: test `ward::leaks-are-listed: what is live, by the place that allocated it`, test `ward::leaks-are-listed: resized, moved and wrongly freed allocations`, test `ward::leaks-are-listed: threads that free each other's memory`
- Subject: `src/leaks.zig:Leaks.free`, `src/leaks.zig:Leaks.resize`, `src/leaks.zig:Leaks.remap`
- Status: agreed 2026-12-25
