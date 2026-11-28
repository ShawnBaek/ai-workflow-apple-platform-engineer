# Core Data Concurrency Patterns

## Baseline topology

- `viewContext`: UI-facing, main actor.
- background context(s): imports, cleanup, expensive writes.
- optional persistent history + remote-change notifications for multi-writer/sync setups.

## Safe transfer rules

- Pass `NSManagedObjectID`, not `NSManagedObject`, across actor/context boundaries.
- Rehydrate objects in destination context with `existingObject(with:)`.
- For async workflows, pass value DTO snapshots when possible.

## Merge policy guidance

Choose intentionally per flow:
- UI edits with local authority: object trump can be acceptable.
- sync-heavy shared updates: consider store trump or domain-specific resolution.

Document why the policy is chosen.

## Background write pattern

1. Create background context from persistent container.
2. Perform fetch/insert/update inside context queue.
3. Save background context.
4. Ensure UI context merges changes (`automaticallyMergesChangesFromParent` or explicit merge). A batch request needs the explicit merge described below.

## Batch requests

`NSBatchInsertRequest`, `NSBatchUpdateRequest` and `NSBatchDeleteRequest` run as SQL against the store. They load no managed objects, enforce no validation rules, and post no context-did-save notification, so `automaticallyMergesChangesFromParent` does not refresh a context that already holds the affected objects. That context keeps showing the old values until it is told.

1. Ask the request for object IDs: `.updatedObjectIDsResultType` for an update, `.resultTypeObjectIDs` for a delete, `.objectIDs` for an insert.
2. Merge them into every context that may hold those objects with `NSManagedObjectContext.mergeChanges(fromRemoteContextSave:into:)`, under `NSUpdatedObjectsKey`, `NSDeletedObjectsKey` or `NSInsertedObjectsKey`. Where persistent history tracking is on, consuming the history transaction does the same job.
3. Set the predicate on the fetch request before creating the `NSBatchDeleteRequest`, and treat the request's `fetchRequest` as read-only afterwards. Changing its predicate later raised an Objective-C exception on the iOS 27 SDK.

```swift
func markSent(
  ids: [String], in background: NSManagedObjectContext, viewContext: NSManagedObjectContext
) throws {
  let changed: [NSManagedObjectID] = try background.performAndWait {
    let request = NSBatchUpdateRequest(entityName: "Event")
    request.predicate = NSPredicate(format: "id IN %@", ids)
    request.propertiesToUpdate = ["status": 1]
    request.resultType = .updatedObjectIDsResultType
    let result = try background.execute(request) as? NSBatchUpdateResult
    return result?.result as? [NSManagedObjectID] ?? []
  }
  NSManagedObjectContext.mergeChanges(
    fromRemoteContextSave: [NSUpdatedObjectsKey: changed], into: [viewContext])
}
```

The value-returning `performAndWait` needs iOS 15 / macOS 12 or later, and it blocks its caller until the batch finishes, so call `markSent` off the main actor; from async code use `try await background.perform { … }` instead.

Use a batch request for a set operation over many rows, such as marking 500 uploaded rows as sent or purging rows older than a date. For a few objects a context already shows, fetch, modify and save: that keeps validation and automatic merging.

## Anti-patterns to block

- Direct object mutation on wrong context thread/actor.
- Doing heavy imports/migrations on main context.
- Force-unwrap fetch assumptions inside migration or startup code.
- Silent conflict overwrite without explicit product rule.

## Observability

For critical paths, log:
- operation name
- context type (view/background)
- object counts affected
- elapsed time
- error chain

Keep logs lightweight in release and verbose in debug/diagnostic mode.
