# Part II — Hangs (Items 7–10)

Apple's threshold: a **major hang** is a main-thread block that prevents UI updates. The Hang Report in Xcode Organizer surfaces these from real users.

Reference: [Understanding hangs in your app](https://developer.apple.com/documentation/xcode/understanding-hangs-in-your-app)

## Item 7 — Never do synchronous I/O on the main thread

Disk reads, file enumeration, JSON parsing of non-trivial blobs, image decoding — all can hang on slower devices or large files.

**Don't:**
```swift
.task {
    let data = try Data(contentsOf: url)                // sync I/O
    let notes = try JSONDecoder().decode([Note].self, from: data)
    self.notes = notes
}
```

`.task` is asynchronous but can inherit main-actor isolation. It does not
automatically move synchronous work off the main actor. Prefer an asynchronous
API. For bounded legacy synchronous work, use an explicitly off-actor worker;
propagate cancellation and check it before publishing the result:
```swift
.task {
    let worker = Task.detached(priority: .userInitiated) {
        try Task.checkCancellation()
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()
        return try JSONDecoder().decode([Note].self, from: data)
    }
    do {
        let result = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        self.notes = result // This view's .task is main-actor isolated.
    } catch is CancellationError {
        // The screen no longer needs this result.
    } catch {
        self.loadError = error.localizedDescription
    }
}
```

`Note` must be `Sendable`; transfer immutable values across isolation boundaries.
Cancellation cannot interrupt `Data(contentsOf:)` midway. Bound file size and
keep blocking operations out of cooperative-executor hot paths. Use the
project's existing worker instead of adding a new layer for this example.

Where the target builds with Swift 6.2 or later, a `@concurrent` function is the
shorter form. It always runs off the caller's actor and stays in the caller's
task, so cancellation and priority carry over without a handler:
```swift
@concurrent nonisolated func loadNotes(from url: URL) async throws -> [Note] {
  let data = try Data(contentsOf: url)
  try Task.checkCancellation()
  return try JSONDecoder().decode([Note].self, from: data)
}
```

`nonisolated` alone does not reliably move the work. With the
`NonisolatedNonsendingByDefault` upcoming feature, which Xcode's **Approachable
Concurrency** build setting turns on, a `nonisolated async` function runs on its
caller's actor ([SE-0461](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md)).
Called from a main-actor view model, it decodes on the main thread. Read the
target's Swift version and concurrency build settings through
`xcode-project-workflow` before choosing a form, and confirm where the work ran
from the thread of the hot frames in Time Profiler, not from the signature.

## Item 8 — Don't make the main thread wait

A main thread that waits is hung exactly as it is during synchronous I/O: on a lock another thread holds through long work, on a semaphore, on `DispatchQueue.sync`, or on a group's `wait()`.

**Don't** block the main thread until background work finishes, and don't hold a lock across I/O or other long work when the main thread takes the same lock.

**Do** choose by what the state needs:

- **A short critical section with no suspension inside** (a counter, a small dictionary): a lock is fine and keeps the access synchronous. Use `Mutex` from Synchronization (iOS 18 / macOS 15 and later) or `OSAllocatedUnfairLock` (iOS 16 / macOS 13 and later).
- **State whose operations suspend** (they `await` the network or the disk): an `actor`. Callers suspend instead of blocking a thread.

An actor serializes access to its state, not whole operations. It is reentrant: while one call is suspended at an `await`, another call runs ([actor reentrancy](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0306-actors.md#actor-reentrancy)). A method that checks a cache and then awaits a fetch, called five times for one key before the first fetch returns, starts five fetches. To share one, store the in-flight `Task` under the key before the first `await` and have later callers await that task.

## Item 9 — Treat `MainActor` boundaries as work — don't ping-pong

Every `await MainActor.run { … }` round-trip is a context switch. If you're updating 100 items, batch them.

**Don't:**
```swift
for item in items {
    await MainActor.run { self.items.append(item) }
}
```

**Do:**
```swift
await MainActor.run { self.items.append(contentsOf: items) }
```

## Item 10 — Read the Hang Report in Xcode Organizer weekly after launch

Window → Organizer → **Hangs** tab. Prioritize by affected users, duration,
frequency, and the interrupted task. A ranking alone does not define release risk.

For local development, keep **Edit Scheme → Run → Diagnostics → Thread Performance Checker** enabled. It flags hang risks — synchronous I/O and other non-UI work on the main thread, and priority inversions — as you run; measure actual hang durations with the Hangs instrument.
