# Use Apple's Swift packages before writing the same thing by hand

Apple maintains open-source packages for data structures, sequence algorithms and asynchronous sequences. When a change is about to hand-write something one of them provides, use the package. When the standard library already says it in a line, use the standard library. This reference says which is which. It extends the write-once rule in [local packages](local-packages.md) to code somebody else already wrote and tested.

## Decide

| The change needs | Use |
| --- | --- |
| Something the standard library does directly: `Dictionary(grouping:by:)`, `sorted`, `zip`, `stride`, `Set`, `reduce`, `lazy`, `AsyncStream`, a task group, `Task.sleep` | The standard library. Do not add a package for it. |
| A data structure or algorithm with invariants that are easy to get subtly wrong: a binary search, a heap, a double-ended queue, an insertion-ordered set, a debounce | The package. Its version is tested against the edge cases a hand-written one meets later. |
| A small helper that is about to exist a second time, such as a private `chunked` extension in two files | The package, replacing both copies. |
| A structure where the choice changes the cost, such as a queue on `Array.removeFirst()` | The package type with the right complexity. |

Adding one of these packages is a dependency change, even though it is Apple's: it edits the project and `Package.resolved`, so it follows this skill's rules and the project's approval policy, in its own small commit. Do not add a package for a single use the standard library expresses as clearly, and weigh the size on a watch app, a widget or an extension. Once the project has the package, using it elsewhere needs nothing more.

Import the narrowest module (`DequeModule`, `HeapModule`, `OrderedCollections`) where the package offers one, so a target links only what it uses.

## swift-collections

`import Collections`, or one module of it.

| Instead of hand-writing | Use | Know before you do |
| --- | --- | --- |
| A queue on an array with a head index, or `removeFirst()` in a loop | `Deque` | `append`, `prepend`, `popFirst` and `popLast` are amortized constant time. |
| An array-backed binary heap with sift up and down | `Heap` | A min-max heap: `min` and `max` are constant time. No decrease-key and no fast removal of an arbitrary element; skip stale entries instead. |
| A `Set` plus an array to keep first-seen order | `OrderedSet` | Removing from the front or middle is linear. |
| A dictionary plus an array of keys to keep insertion order | `OrderedDictionary` | Same: removal other than from the end is linear, so an LRU cache built on it is short but not constant time. |
| `[Bool]` flags or hand-packed bit words over small integers | `BitSet` | Iterates in ascending order. |
| Copying a large dictionary to keep a snapshot | `TreeDictionary`, `TreeSet` | Copies share structure, so a copy plus one edit is cheap. |

The package has no stable sorted set or sorted dictionary. For ordered lookup use a sorted array with `partitioningIndex(where:)`, or a `Heap` when only the smallest or largest matters.

## swift-algorithms

`import Algorithms`.

| Instead of hand-writing | Use | Know before you do |
| --- | --- | --- |
| `stride(from:to:by:)` plus `min` to cut batches | `chunks(ofCount:)` | Returns slices that keep the original indices: use `first`, `startIndex` or `Array(chunk)`, never `chunk[0]`. |
| A `while low < high` binary search | `partitioningIndex(where:)` | The collection must already be partitioned by the predicate; on unsorted input it returns a wrong index, not an error. |
| Comparing each element with the previous one to find runs | `chunked(by:)`, `chunked(on:)` | |
| `zip(a, a.dropFirst())` | `adjacentPairs()` | |
| A `Set` plus an array to drop repeats in order | `uniqued()`, `uniqued(on:)` | |
| Index arithmetic for a fixed window | `windows(ofCount:)` | A running total updated per step is still cheaper than summing every window. |
| Sorting everything to take a few smallest or largest | `min(count:)`, `max(count:)` | Good for a small count; a size-limited heap wins when the count is large. |
| A running-total loop | `reductions(_:_:)` | |
| Backtracking for every arrangement or selection | `permutations()`, `combinations(ofCount:)`, `uniquePermutations()` | |
| `compactMap { $0 }` | `compacted()` | |

`grouped(by:)` exists, but `Dictionary(grouping:by:)` in the standard library is the same idea; prefer that.

## swift-async-algorithms

`import AsyncAlgorithms`. It needs the project's concurrency to be async sequences already; it is not a reason to convert a Combine or callback pipeline that works.

| Instead of hand-writing | Use | Know before you do |
| --- | --- | --- |
| Cancelling the previous task and sleeping on every keystroke | `debounce(for:)` | The first value is delayed by the quiet period, and a late response to an old query can still arrive: tag or cancel requests. |
| An array plus a timer to flush after N items or T seconds | `chunks(ofCount:or:)`, `chunked(by:)` | |
| A task group that forwards values from several sources | `merge(_:_:)` | Ends when every source has ended. |
| Storing the latest value of each input to recompute a result | `combineLatest(_:_:)` | Emits only after each side has produced a value. |
| Two queues to pair values | `zip(_:_:)` | Ends when the shorter side ends. |
| Comparing with the previous state to skip repeats | `removeDuplicates()` | Adjacent repeats only. |
| A continuation queue so a producer cannot outrun its consumer | `AsyncChannel`, `AsyncThrowingChannel` | `send` suspends until the value is consumed. `AsyncStream`'s `yield` never waits. |
| A ring buffer with a drop rule | `buffer(policy:)` | Choose whether the producer waits or which values are dropped. |

Check the pinned version's source before using its rate-limiting operator: throttling has shipped under an underscored name (`_throttle`) in some releases and under `throttle(for:clock:reducing:)` in the current README, so use whichever that version exposes publicly.

## Other Apple packages

Use these where they fit, by the same test: [swift-argument-parser](https://github.com/apple/swift-argument-parser) for a command-line tool's arguments, instead of walking `CommandLine.arguments`; [swift-numerics](https://github.com/apple/swift-numerics) for generic real and complex math; [swift-http-types](https://github.com/apple/swift-http-types) for HTTP requests, responses and header fields shared between client and server code; and [Swift OpenAPI Generator](../../agent-harness/references/architecture-decisions.md#network-clients) for network clients. An Apple package is still a dependency: one use that the standard library covers does not justify it.

## Versions and platforms

Read from each package's repository on 2026-11-30. Pin by the project's version policy and read the repository again before relying on a number here.

| Package | Latest release | Toolchain and platforms | Android |
| --- | --- | --- | --- |
| [swift-collections](https://github.com/apple/swift-collections) | 1.7.6 (2026-11-10) | The manifest declares no minimum OS. Each release needs a minimum Swift toolchain, listed in the README's table; the newest manifests need a recent one, so check the table against the project's Xcode before pinning. | Its pull-request checks build with the Swift SDK for Android. |
| [swift-algorithms](https://github.com/apple/swift-algorithms) | 1.2.1 (2025-02-10) | Swift tools 5.7; no minimum OS declared. Depends on swift-numerics. | Its pull-request checks build with the Swift SDK for Android. |
| [swift-async-algorithms](https://github.com/apple/swift-async-algorithms) | 1.1.7 (2026-09-30) | Swift tools 6.2, with older manifests for 5.7 and 5.8; availability follows Swift concurrency on each OS. | Its manifest names Android only in two test targets' conditions; build the library for Android before relying on it there. |

For an app that also targets Android through [Skip](../../apple-platform-engineer/references/android-with-skip.md): a native (Skip Fuse) module takes source packages, so these three can be used there once a build for Android confirms it. A transpiled (Skip Lite) module can only depend on packages that carry Skip's own configuration, so these are not available in one; keep code that uses them in a native module. Confirm with `skip android build` on the module rather than assuming.

## Worked example

From the collection maintainer's NativeMobile app, in one commit of November 2026 that added swift-algorithms 1.2.1 and changed four source files:

A hand-written binary search over sorted bookings became one call that names what it finds.

```swift
// Before
var low = 0
var high = bookings.count
while low < high {
  let mid = (low + high) / 2
  if bookings[mid].upperBound <= start { low = mid + 1 } else { high = mid }
}
return low == bookings.count || bookings[low].lowerBound >= start.addingTimeInterval(minutes)

// After
let next = bookings.partitioningIndex { $0.upperBound > start }
return next == bookings.endIndex || bookings[next].lowerBound >= start.addingTimeInterval(minutes)
```

Three loops that cut CloudKit batches with `stride` and `min`, and a private array extension that did the same thing a fourth time under another name, became `chunks(ofCount:)`.

```swift
// Before: this shape three times, with batch sizes 50 and 75
for offset in stride(from: 0, to: names.count, by: 75) {
  let chunk = Array(names[offset..<min(offset + 75, names.count)])
  try await fetch(chunk)
}

// After
for chunk in names.chunks(ofCount: 75) {
  try await fetch(Array(chunk))
}
```

What improved: the off-by-one surface of four slice computations and one midpoint loop is gone, the private helper was deleted, and each call site reads as its intent. What the change did not do is also instructive: another service in the same app still carries its own `chunked(by:)` extension that returns arrays. That is the duplicate this rule and the [review checklist](../../code-review/references/review-checklist.md#structure) exist to catch; replacing it is a follow-up for that app, not a drive-by edit.

## Review signals

- The diff adds a binary search, heap, queue, ring buffer, ordered set, chunking or windowing helper, debounce or batching timer that one of these packages provides, in a project that already depends on it.
- A second private extension does what a package method does.
- A package was added for one call the standard library expresses as clearly.
- Package code is used in a transpiled Skip module, or a slice from `chunks` or `windows` is indexed from zero.

Sources: the three repositories above (READMEs, `Package.swift` and pull-request workflows), [Swift Collections documentation](https://swiftpackageindex.com/apple/swift-collections/documentation), [Swift Algorithms guides](https://github.com/apple/swift-algorithms/tree/main/Guides) and [Async Algorithms guides](https://github.com/apple/swift-async-algorithms/tree/main/Sources/AsyncAlgorithms/AsyncAlgorithms.docc/Guides).
