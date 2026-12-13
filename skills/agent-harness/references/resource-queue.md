# Take turns on shared resources with the resource queue

Several agent sessions on one Mac share its build capacity, its Simulators, DerivedData folders, the Sketch app and the archive lane. The resource queue orders them: a session asks for the resources its next step needs, sees who is running and who is waiting, runs in its turn and gives the resources back. It works for every client and needs no coordinator, harness or account.

The queue is for standalone work. When a [coordinator](coordinator-setup.md) is configured, its leases stay the authority for the resources they cover; the queue can still decide whose turn it is before the lease is requested, and never replaces a lease.

## Run it

The wrapper is `scripts/resource-queue.sh` in this skill's folder (in the Claude Code plugin, `${CLAUDE_PLUGIN_ROOT}/skills/agent-harness/scripts/resource-queue.sh`; the session status names its full path). It compiles `resource_queue.swift` once per revision with the selected Xcode's `swiftc`. Below, `Q` stands for that path.

```sh
Q=<agent-harness skill folder>/scripts/resource-queue.sh
"$Q" status                      # who runs, who waits, in what order, and what was dropped
"$Q" host                        # this Mac's recommended heavy and Simulator slots
```

### One command: `run`

Use `run` for anything that is one command, such as a build, a test run or an archive. It queues the request, waits for its turn, runs the command and releases the request when the command ends, whether it passed, failed or was stopped.

```sh
"$Q" run --resource heavy --resource simulators --resource simulator:<UDID> \
  --label "MyApp unit tests" -- \
  xcodebuild test -scheme MyApp -destination id=<UDID> -parallel-testing-enabled NO
```

- For an `xcodebuild` test run (`test` or `test-without-building`) whose `-destination` names a device by `id=<UDID>`, `run` also takes `simulator:<UDID>` and `simulators` and says so, except a device a running request of this session already holds, which would make the run wait for the session's own ticket. A lead's parallel workers share one session, so one worker's test run can use a device another worker's `acquire` holds; give each worker its own device. A build, `build-for-testing` or archive names only `heavy`, because it does not use the device. `--no-auto-sim` turns this off. A test destination that names its device only by `name=` gets a note to add `--resource simulator:<UDID>` from [`pool`](#see-the-pool-pool).
- `run` waits at most `--wait` (30 minutes by default) and exits 75 without running anything when its turn has not come by then.
- Once the command starts, `run` returns the command's own exit status.
- In the background, bound the command as well: `"$Q" run ... -- <plugin>/hooks/deadline.sh 30m -- <command>`. The queue bounds the wait and the [deadline wrapper](host-resources.md) bounds the work.
- Tell the user what is queued, behind whom and until when, instead of waiting silently.

### Several steps: `acquire`, `wait`, `heartbeat`, `release`

Use these when the work is not one command: a Simulator used across several tool calls, an Xcode MCP build, a Sketch editing session.

```sh
"$Q" acquire --resource simulators --resource simulator:<UDID> --label "MyApp onboarding screenshots"
# q-1a2b3c4d running ...            -> go ahead
# q-1a2b3c4d waiting position 2 ... -> do other work, then:
"$Q" wait q-1a2b3c4d --timeout 10m  # exit 0 once it runs, 75 while it still waits
"$Q" heartbeat q-1a2b3c4d           # at least once per lease while holding it; 76: make way
"$Q" run --in q-1a2b3c4d --resource heavy --resource simulators --resource simulator:<UDID> \
  -- xcodebuild test -scheme MyApp -destination id=<UDID> -parallel-testing-enabled NO
"$Q" release q-1a2b3c4d             # as soon as the last step ends, on failure too
```

A step inside a held ticket passes it with `--in <ticket>`, as the `run` above does. The keys that ticket holds are then free for the step and take no second slot, so the step waits only for what it adds (`heavy` here). It also does not wait behind requests that are still waiting, because one of them may be waiting for the ticket the step runs in. Without `--in`, every request takes its turn, including two requests from one session, such as a lead's parallel workers: one session does not get two builds, two Sketch sessions or two Simulators on one slot. `--in` accepts only a running ticket of the same session. A request made by a process that a running request of the same session started, such as a `run` inside a `run` command's script, is nested in that request automatically and says `nested in <ticket>`: on its own it would wait for the slot of the request that waits for it to end.

An `acquire` request has a lease (`--ttl`, 15 minutes by default, at most 24 hours) counted from its last `acquire`, `wait` or `heartbeat`, whether it is waiting or running. Renew it while the work goes on, and set `--ttl` longer than the longest single step, such as one Xcode MCP test call, because a session cannot renew in the middle of a call. A client that does not export `CLAUDE_CODE_SESSION_ID` passes the same `--session <id>` (or sets `APE_QUEUE_SESSION`) on every call, so `release` recognizes the ticket's owner. Record the ticket with the task's other owned items and release it before ending the turn or waiting for the user.

## Name the resources

A request names every resource its step needs, and nothing more: a waiting request keeps its place on each key it names, so an unneeded key holds other sessions back. Keys are lowercase; a path after the colon is resolved through symlinks, so two spellings of one folder are one key.

| Key | Use it for | Slots |
| --- | --- | --- |
| `heavy` | Any `xcodebuild` build, test or archive, `swift build`, `swift test`, a repository gate script, an Xcode MCP build or test | `host` recommends 1 to 3 |
| `simulators` | Using any Simulator: boot, install, launch, UI test, screenshot | `host` recommends 1 to 3 |
| `simulator:<UDID>` | That one device, together with `simulators` | 1 |
| `derived-data:<path>` | Building into, or cleaning, a DerivedData folder that more than one checkout uses | 1 |
| `sketch` | Editing a document through the Sketch app, which serves one editing session at a time | 1 |
| `xcode-ui` | Driving the user's open Xcode window (scheme, run destination, Xcode MCP run tools) | 1 |
| `macos-gui` | A foreground macOS UI test or other work that takes the screen | 1 |
| `archive:<bundle id>` | Archiving and uploading one app, so build numbers and uploads stay in order | 1 |
| `coresimulator-registry` | Runtime-wide Simulator work: runtime install, registry repair | 1 |

A test run on a Simulator names three keys: `heavy`, `simulators` and `simulator:<UDID>`. A build for the same device names only `heavy`, because the build does not boot it. A step that runs inside a ticket the session already holds names the keys it uses and passes `--in <ticket>` ([several steps](#several-steps-acquire-wait-heartbeat-release)). Another key of the same shape (`kind` or `kind:value`) works for anything else sessions must not do at once.

## Choose the priority

| Priority | When |
| --- | --- |
| `urgent` | Only when the user says this request goes first. |
| `high` | The user is waiting on this result now, or it is a release gate with a deadline. |
| `normal` | The default. |
| `low` | Work nobody is waiting on: a full-suite rerun, screenshots to refresh, exploration, cleanup. |

Requests are granted by priority, then by arrival. A `normal` or `low` request rises one level for every 15 minutes it waits, up to `high`, so it cannot starve. Do not raise a priority to skip the line; say why in `--label` when it is `high`.

## Preemption: making way for an `urgent` request

An `urgent` request does not only go to the front of the line. When every slot of a key it needs is taken, it asks running requests of other sessions to make way:

- **Who is asked.** Only running `normal` and `low` requests of another session that were not queued with `--no-preempt`. `urgent` and `high` holders are never asked. The queue asks the fewest it needs: holders already asked first, then `low` before `normal`, then the one that has run the shortest, so the least work is lost. It asks only when that frees every key the `urgent` request waits for, so when every slot of a key is held by protected requests nobody is asked for it. A pick that a later pick makes unneeded is given back. An earlier `urgent` request that waits for a key it cannot get keeps its place there, so a later `urgent` request does not ask for that key. A holder is taken back only after the queue has counted the slots that came free in the same pass, so it is not stopped when another holder's end already made room.
- **How the holder learns it.** `heartbeat` and `wait` print `<ticket> must make way for urgent <ticket> ...` and exit 76. `status` shows `MAKE WAY for <ticket> within <time>` on the holder, `acquire`, `wait` and `heartbeat` for the waiting `urgent` request list each holder `asked to make way within <time>`, and the one-line summary the Claude Code session status shows every turn marks it `making way for <ticket>`.
- **What the holder does.** At the next safe point, such as the end of the current test or Sketch save, finish cleanly ([hand a device over cleanly](#size-the-host-and-the-simulator-pool)), `release` the ticket, tell the user it made way and for whom, and `acquire` again with the same resources and `--label`; it then runs after the `urgent` request, keeping its order in line for an hour when its `--label` is not empty, ahead of requests that came after it; its queue time starts over, so the kept place does not also age it. It has 120 seconds (`APE_QUEUE_PREEMPT_SECONDS`).
- **When the holder does not release in time.** The queue takes the request back as `preempted`, with every request nested in it through `--in`. The holder's next `heartbeat`, `wait` or `release` exits 69 and names the preemption. A `run` request's wrapper stops its command with SIGTERM (SIGKILL 30 seconds later if it is still running) and exits 75; run the command again to take its turn.
- **How often one piece of work is asked.** Work that made way `APE_QUEUE_PREEMPT_LIMIT` times (2) is not asked again, so a stream of `urgent` requests cannot keep it from finishing. A request with a non-empty `--label` queued again within an hour after it made way (`preempted`, or `yielded` by an explicit `release` while asked), with the same session and resources, keeps its order in line but not its queue time, so the kept place does not also age it, and counts toward the limit. A `run` whose command simply ended while asked finished its work and is recorded as `released`.
- **When the `urgent` request leaves.** The ask lapses: once the `urgent` request runs elsewhere, is released or is dropped, the holder is no longer asked and keeps its slot.

Queue with `--no-preempt` only for a step that cannot stop partway without harm, such as an App Store upload, an archive export or a migration. On a step nested with `--in` it also protects the ticket the step runs in, since taking that ticket back would take the step with it. Do not use it to keep a slot for convenience. A preempted command is not resumed: it ran partway, so check what it left, such as a booted Simulator, a half-written DerivedData folder or a partial export, before running it again.

Many agents writing branches of one feature use the queue far less when they
write without building and the merged result is built once: see
[write first, integrate once](parallel-integration.md). A monitor that watches
queue jobs should report only start, end, cancel and a stall, not every poll
([watch jobs without noise](parallel-integration.md#watch-jobs-without-noise)).

## Builds outside the queue and a strained Mac

Every pass over the queue also reads the Mac, so work that bypassed the queue and a Mac out of room slow the queue down instead of piling more on.

- **Watched processes no request started.** An `xcodebuild` process (`APE_QUEUE_WATCH`, comma separated; empty turns the look off) whose parent chain reaches no request's process takes one `heavy` slot, and, when it runs tests, the Simulator its `-destination id=` names when no request holds that device. A running `heavy` request without a process, an `acquire` holder that may be running that very build, cancels one of them, so a holder's own build is not counted twice. `status` lists them under `OUTSIDE THE QUEUE`, `status --brief` and the session status line add `N outside the queue`, a waiting request names them among what it is behind, and [`pool`](#see-the-pool-pool) marks their device `used outside the queue`. They come from the user's Terminal, Appium or another tool; builds inside Xcode.app run as other processes and stay unseen.
- **Idle.** Every pass reads the CPU time of the process and its children. An `orphaned` one, whose starter is gone so launchd adopted it, whose tree, measured minute by minute, used under 5% of a core and started or ended no process for `APE_QUEUE_OUTSIDE_IDLE_SECONDS` (5 minutes) keeps its Simulator but gives up `heavy`, marked `idle`; an Appium WebDriverAgent runner stays behind like this when its driver dies. A process whose starter lives is never idle: a test run's app and runner work under the Simulator's launchd, not under xcodebuild, so its own tree can sit still while the suite runs. A newly seen process counts as working until it has been idle that long.
- **Likely stuck.** One running longer than `APE_QUEUE_OUTSIDE_MAX_SECONDS` (2 hours) is still listed, marked `not counted: ... may be stuck`, and takes no slot. Ending it is the user's call: name its pid and command.
- **Hold back on a strained Mac.** While memory pressure is critical or the thermal state is serious or critical, a waiting `normal` or `low` request for `heavy` or a Simulator is held back as long as something already runs on those keys, so a strained Mac still runs one job, never none. `urgent`, `high` and nested requests pass, and aging lifts a held request one level per `APE_QUEUE_AGING_SECONDS` until it reaches `high` and passes: one step for `normal`, two for `low`. With aging off (`0`) a held request waits until the strain ends or nothing else runs on those keys. `status` prints `HOLDING BACK` with the reason and the request shows `held back: <reason>`. Many Macs sit at warning pressure under Simulator load with memory to spare, so warning holds back only with `APE_QUEUE_HOLD_BACK=warning`; `APE_QUEUE_HOLD_BACK=0` turns the hold off.

## Size the host and the Simulator pool

`"$Q" host` reads the Mac's cores and memory and recommends how much runs at once. `"$Q" host --apply` stores the recommendation and `"$Q" capacity <key> <slots>` sets one value by hand. Both change host policy, so they need the user's approval. Until then every key has one slot.

| Slots | `heavy`: builds and test runs at once | `simulators`: Simulators in use at once |
| --- | --- | --- |
| 1 | Fewer than 8 performance cores, or less than 32 GB | Fewer than 8 cores, or less than 24 GB |
| 2 | 8 or more performance cores and 32 GB or more | 8 or more cores and 24 GB or more |
| 3 | 12 or more performance cores and 48 GB or more | 12 or more cores and 48 GB or more |

An 8-core Mac with 6 performance cores and 32 GB therefore carries one build and two Simulators.

These are starting values chosen from core and memory counts, not measurements of a project. Lower them when the session status reports the host overloaded while the queue is the only source of heavy work; raise them only after builds and tests ran at the lower value without the host staying overloaded.

The Simulator pool follows from the `simulators` slots:

- **One slot: one session at a time.** Keep one device per device type the projects need (one iPhone, one iPad, one watch pair). A session queues, boots or reuses the device, uses it, shuts down what it booted and releases. No second device of a type is created.
- **Two or three slots: a little slack.** Two or three sessions use different devices at once. A second device of one type is worth creating only when two sessions keep queuing for that same type and the user approves it.
- **Never a device per session, agent, run, locale or retry.** Waiting for a pooled device costs less than another booted Simulator.

Every pooled device carries the name Xcode gives a new device of that type, which is the device type's own name (`iPhone 17 Pro`, `iPad Pro 11-inch (M5)`), never a task, agent or project name. Names can repeat across runtimes, so commands always address a device by UDID, and ownership is the queue ticket, not the name. [Destination reuse](../../xcodebuild/SKILL.md#choose-and-reuse-a-simulator-destination) owns selection, creation and shutdown.

### See the pool: `pool`

`"$Q" pool` lists the available Simulator devices grouped by platform and runtime, each with its state, the request that holds it (`held by <ticket> <session> "<label>"`) or `free`, and how many requests wait for it. `--platform iOS` (or `watchOS`, `tvOS`, `visionOS`) narrows it and `--json` gives the same for scripts. It reads only: one bounded `xcrun simctl list --json devices available` (20 seconds, `APE_QUEUE_SIMCTL_SECONDS`) and the queue; it never boots, shuts down, renames or deletes a device.

Read it before choosing a device ([destination reuse](../../xcodebuild/SKILL.md#choose-and-reuse-a-simulator-destination)) and before asking the user to create one. It marks what the pool rules discourage:

| Mark | Means | What to do |
| --- | --- | --- |
| `second <type> on <runtime>` | More than one device of one type on one runtime | Use the one that is free or already booted; propose removing the extras to the user, naming each UDID. |
| `named for a task` | The name is not the device type's own name, such as `agent-checkout iPhone 17 Pro` | Reuse it like any other pooled device; renaming or deleting it is the user's call. |
| `used outside the queue by xcodebuild pid <pid>` | A build no request started names this device in its `-destination` | Use another device; the build holds this one until it ends. |
| `booted, no request holds it` | Booted while no session holds its ticket: the user's own run, a session that bypassed the queue, or a leftover | Take its ticket before using it; never shut it down unless this task booted it. |

The header compares the booted count with the `simulators` capacity, so `more booted than the pool carries` is the cue to reuse a booted device rather than boot another.

Hand a device over cleanly: before `release`, end the sessions and processes this task started on it and remove status-bar overrides it set. Leave it booted when `status --resource simulator:<UDID>` shows a waiter; otherwise shut it down only if this task booted it.

## When a session stops without releasing

Every command first drops the requests whose owner is gone, then grants what became free, and `status` lists what was dropped under `RECENTLY DROPPED`.

| Request | Dropped when | Shown as |
| --- | --- | --- |
| `run`, waiting or running | Neither the wrapper nor its command is alive (pid and start time) | `waiter_exited`, `owner_exited` |
| `acquire`, waiting or running | Its lease ran out with no `wait` or `heartbeat` | `waiter_expired`, `lease_expired` |
| `run`, waiting | It was stopped by a signal, or its `--wait` ran out | `cancelled`, `wait_timeout` |
| Any | Another session removed it with `release --force` | `force_released` |
| Waiting, in a wait cycle | It was the youngest request of a cycle the queue can see for certain ([deadlocks](#deadlocks-and-starvation)) | `deadlock` |
| Running, asked to make way, released | Its owner released it while asked | `yielded` |
| Running, asked to make way | It did not release within `APE_QUEUE_PREEMPT_SECONDS` while the `urgent` request still waited ([preemption](#preemption-making-way-for-an-urgent-request)) | `preempted` |

A dropped request does not prove the resource is clean: a killed test run can leave a Simulator booted with its app running. The next owner checks the resource's state before using it, as the [standalone ownership check](project-customization.md#standalone-ownership-check) describes.

`release <ticket>` works only for the session that owns the ticket. `release <ticket> --force` removes another session's request; use it only when the user approves it, after `status` shows why the owner cannot release it.

## Deadlocks and starvation

A request is granted all its keys at once or none, so a waiting request holds nothing and two single requests cannot deadlock. A cycle needs one owner to hold a request while it waits for another:

- **A `run` inside a running request's command.** The same session's is nested automatically, as above. Another session's cannot be nested, so it would wait for the slot of the request that waits for it: the queue ends it at once as `deadlock`, naming the cycle, instead of letting it wait out its `--wait`. It ends the youngest waiting request of any cycle it can see, as the wait-die scheme does.
- **Two `acquire` holders that each wait for the other's key.** A lead's parallel workers share one session, so the queue cannot tell whether a holder's owner is the one blocked, and it does not guess. The cycle ends when a blocked owner's lease runs out (15 minutes without `heartbeat`) or the waiter's `--wait` runs out. Avoid it: ask for every key in one request, nest steps with `--in`, and release what is held before waiting for something else.

Starvation is bounded by four rules. A key a waiting request needs is held for it, so smaller requests behind it do not keep taking it. Aging lifts `normal` and `low` to `high` and, within a level, requests run in arrival order. Labelled work that made way keeps its order and is asked at most `APE_QUEUE_PREEMPT_LIMIT` times. A strained Mac never holds work back when nothing runs on its keys. The queue does not bound how long a holder keeps a slot: a `run` request holds it while its command runs, and an `acquire` request while it renews its lease; `status` shows how long each has run.

## What the queue does not do

- It is cooperative. It orders the sessions that use it and sees work started without it only as [watched processes](#builds-outside-the-queue-and-a-strained-mac): builds inside Xcode.app, other tools and other Macs stay unseen. Keep running the standalone ownership check.
- A `run` wrapper stopped with SIGKILL keeps its ticket until its command has ended too.
- It does not start, pause or wake sessions. A session that was told to wait calls `wait` again or uses `run`, which waits by itself. A holder asked to make way learns it only at its next `heartbeat`, `wait` or session status line; a `run` command is stopped by its wrapper, which signals the command's whole process group, so the tools a script started stop with it. A step nested in the holder gets no notice of its own: it goes with its parent.
- Preemption between the moment a `run` request is taken back and the moment its wrapper stops the command can overlap for about a second (`APE_QUEUE_POLL_MS`) plus the command's own shutdown.
- It does not approve anything. Creating, erasing or deleting a Simulator, changing capacities and forcing a release still need the user.

## With the Claude Code plugin

The session status adds a `Resource queue:` line while requests exist, and its guidance names the wrapper's path. Before a Bash tool call, the status hook reads the queue: while another session holds or waits for `heavy`, an `xcodebuild` build or test, `swift build`, `swift test` or gate script that is not wrapped in `run --resource heavy` is denied with the command to run instead. Nothing is denied while the queue is empty or unreadable, or once this session holds `heavy` itself. The hook reads the command behind the wrapper whether the wrapper is written by its path or through a variable such as `"$Q"`, so the deadline, overload and Simulator checks still apply to a queued command. The hook cannot wrap an Xcode MCP build or test tool, so `acquire` `heavy` before calling one. `APE_QUEUE_ENFORCE=0` in the environment Claude Code starts with turns the check off; that is the user's switch, not a per-command option.

Environment: `APE_QUEUE_HOME` moves the state (default `~/Library/Application Support/apple-platform-engineer/resource-queue`), `APE_QUEUE_SESSION` and `APE_QUEUE_CLIENT` (or `--session` and `--client`) name the owner when the client does not export `CLAUDE_CODE_SESSION_ID`, `APE_QUEUE_AGING_SECONDS` changes the 15-minute aging step (0 turns it off), and `APE_QUEUE_PREEMPT_SECONDS` changes the 120 seconds a holder has to make way for an `urgent` request, `APE_QUEUE_PREEMPT_LIMIT` the 2 times one piece of work is asked, `APE_QUEUE_SIMCTL_SECONDS` bounds the `simctl` listing `pool` reads, `APE_QUEUE_WATCH`, `APE_QUEUE_OUTSIDE_IDLE_SECONDS` and `APE_QUEUE_OUTSIDE_MAX_SECONDS` choose and bound the [watched processes](#builds-outside-the-queue-and-a-strained-mac), and `APE_QUEUE_HOLD_BACK` (`0`, default, or `warning`) sets the hold on a strained Mac.
