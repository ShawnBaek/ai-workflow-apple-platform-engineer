# Many agents on one Mac: write first, integrate once

Use this when a coordinator splits one feature or release into many branches and
several Claude Code or Codex agents write them at the same time on one Mac.
Building every branch separately is what overloads a shared host: each agent's
build, test run and Simulator competes for the same cores, memory and
[resource queue](resource-queue.md) slots. Instead, the agents write all the code
first, one agent merges it, and the merged result is built and tested once.

Both clients follow the same steps: the skills are `/name` in Claude Code and
`$name` in Codex.

## The three phases

1. **Write without building.** Every branch agent writes code and tests only. It
   runs no build, test run, Simulator or code generation, and ends with a
   completion report.
2. **Integrate once.** A merge-only agent combines the branches on one
   integration branch. The integration branch is built and tested once per
   platform, through the queue (`run --resource heavy`). A server integration and
   an iOS integration may run at the same time, one queue job each.
3. **E2E once at the end.** After the integrated build and tests pass, the E2E
   or UI suite runs once on one Simulator taken from the queue.

Where the agents write depends on the mode:

- **Standalone (the usual case for this workflow).** Each branch agent writes
  in its own approved worktree or clone. Before dispatch, the coordinator
  records who owns the shared files, such as the Xcode project file and the
  localization catalog, as [task workspaces](task-workspaces.md) describes.
- **Guarded runtime.** All worktrees of one repository still share one
  repository-writer lease, so parallel branch writers do not fit inside one
  guarded run. Run the write phase standalone, and use the guarded runtime for
  the integration step, where the merge agent holds the one writer lease on the
  integration branch.

The build and warning gates of
[apple-platform-testing](../../apple-platform-testing/SKILL.md#build-and-warning-acceptance)
still apply, on the integrated patch:

- The coordinator's no-build brief is the explicit no-build instruction that
  gate allows, so a branch commit made in phase 1 is `Build Unverified`.
  swift-format and lint still run on each branch: they are not builds.
- A branch's pull request opens only after the integration build and tests
  cover its content, including any integration fixes moved back into it. Its
  evidence cites that integration build and says the build was of the merged
  tree, not of the branch head alone.

## What every branch brief says

The coordinator puts these in every brief, so agents do not have to guess:

- **No builds.** No build, test run, Simulator, or regeneration of generated
  code (for example OpenAPI). Regeneration counts as a build: it waits for the
  integration step, and the brief says so.
- **Existing conventions.** Name the route, API and naming conventions the
  change must follow, such as an unversioned `/api/<resource>`. Without them an
  agent may invent a different convention, such as `/api/v1`.
- **Test-mock stubs.** Every new protocol method or API operation comes with a
  stub in each test mock or fake that conforms to it. Missing stubs are the most
  common error in the first integration build.
- **Derived files.** Shared generated resources, such as a localization catalog,
  are produced with a script port that was first checked to give byte-identical
  output to the current generator, so no build is needed. Catalogs are merged
  entry by entry.
- **Background waits.** Wrap every background wait in the
  [deadline wrapper](host-resources.md) (`<plugin>/hooks/deadline.sh`), and
  start only one waiter per job. Never start duplicate waiters. In Codex, or
  without the plugin, bound the wait yourself as the deadline wrapper's page
  describes.
- **Completion report.** List what changed, the open questions, and anything the
  agent is unsure will compile, so the integration step knows where to look.

## Review reports before integration

The coordinator reads each completion report as it arrives, before the branch is
merged, not after the integration build. A code-only phase still finds real
defects this way. Examples from one integration:

- a blind retry on HTTP 409 that could overwrite another writer's data
- a failure state with no UI, so the user saw nothing
- a loading indicator that flashed after a save
- an empty version header sent on every request

Send a defect back to that branch's agent while the branch is still open; it
costs far less than finding it in the integrated build.

## Merge early, merge once

- **Start the merge before the last branch is done.** Merging is code-only, so
  the merge agent can combine finished branches while late ones are still being
  written. A late branch goes in as one more merge before the next build; it
  does not need a build of its own.
- **Keep both sides' intent.** Conflicts usually stay in shared files: the
  localization catalog, the Xcode project file, and a few Swift files edited by
  more than one branch. Resolve them by keeping what each branch meant to add,
  not by picking one side.
- **Tag every integration fix with its branch.** Start each fix commit on the
  integration branch with the branch it belongs to, before the message in the
  repository's usual style: `[my-places-detail] test: add missing mock stub for
  fetchPlaces`. Then each fix can be split back into its branch's pull request
  mechanically; drop the tag when the fix moves into that branch.

The pull requests stay per branch, as
[git-workflow](../../git-workflow/SKILL.md#plan-phase-sized-pull-requests)
plans them. The integration branch is where the code is checked together; it is
not a pull request of its own unless the plan says so.

## Watch jobs without noise

- **Emit on changes, not every poll.** A monitor that reports a job must ignore
  fields that change on every read, such as elapsed seconds. Report only when a
  job starts, ends or is cancelled, plus a stall check.
- **Find processes with `pgrep -fl`.** `ps -o command` truncates long command
  lines, so a `grep` over its output can miss a process that is running. Use
  `pgrep -fl <task id or command>`.
- **Check before acting on a stop-hook report.** A turn-end hook can report
  background commands as still running after they finished, or report commands
  that another agent started. Confirm with `pgrep -fl` which processes exist and
  who started them before stopping anything. Never stop another agent's waiters:
  that agent then never receives its result.

## What one run looked like

One observed run on one shared Mac (an example, not a benchmark):

- 19 branches were code-complete in about two hours, with no builds.
- A merge-only agent combined 12 iOS branches in about 11 minutes, including a
  view controller that four branches had edited.
- The first integration build had only a handful of errors, mostly missing
  test-mock stubs.
- Host load stayed between about 20 and 90, against about 600 when every branch
  built on its own.
