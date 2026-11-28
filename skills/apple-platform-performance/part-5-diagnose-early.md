# Part V — Diagnose before users do (Items 20–23)

Reference: [Diagnosing performance issues early](https://developer.apple.com/documentation/xcode/diagnosing-performance-issues-early)

## Item 20 — Measure a hot path when a stable regression check is useful

Use the existing test target. Do not create a performance or XCUI harness for a
small UI edit without a measured performance concern. Select the application
being measured: `XCTCPUMetric()` alone measures the test process, while
[`XCTCPUMetric(application:)`](https://developer.apple.com/documentation/xctest/xctcpumetric/init(application:))
measures the requested app.

```swift
func testScrollPerformance() {
    let app = XCUIApplication()
    // Append once, outside the measured block, keeping Xcode's arguments.
    app.launchArguments += ["-UITestScenario", "populated-notes"]
    let options = XCTMeasureOptions()
    options.invocationOptions = [.manuallyStart]
    measure(metrics: [
        XCTClockMetric(),
        XCTCPUMetric(application: app),
        XCTMemoryMetric(application: app)
    ], options: options) {
        // The app's existing fixture mode opens the same populated list at top.
        // launch() ends the previous iteration's instance first.
        app.launch()
        let list = app.collectionViews["notes.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        startMeasuring()
        list.swipeUp(velocity: .fast)
        list.swipeUp(velocity: .fast)
        stopMeasuring()
    }
}
```

The fixture argument and selector are examples, not APIs supplied by this skill.
Use the actual app's supported setup and wait for data/animations to settle.
Reset every measured iteration to the same state outside the timed interval.
Measure launch separately with `XCTApplicationLaunchMetric`; mixing launch and
scrolling hides which behavior regressed. Choose a scroll/hitch metric when
frame delivery is the concern instead of inferring it from elapsed time.

Accept a baseline from repeated measurements under a recorded configuration.
Gate a meaningful regression budget after accounting for noise; a single fast
run or a Simulator screen recording is not a performance baseline.

## Item 21 — Mark expensive code regions with signposts

```swift
import os
let signposter = OSSignposter(subsystem: "app.notes", category: .pointsOfInterest)

func loadNotes() async throws -> [Note] {
    let state = signposter.beginInterval("loadNotes", id: signposter.makeSignpostID())
    defer { signposter.endInterval("loadNotes", state) }
    // … work …
}
```

Then in Instruments, the Points of Interest track shows you exactly how long `loadNotes` took on any trace.

[`OSSignposter`](https://developer.apple.com/documentation/os/ossignposter) needs iOS 15 / macOS 12 or later. On an older deployment target, emit the same interval with `os_signpost(.begin, …)` and `os_signpost(.end, …)` on an `OSLog` created with the `.pointsOfInterest` category.

## Item 22 — Enable Thread Performance Checker during dev

Edit Scheme → Run → Diagnostics → **Thread Performance Checker** (on by default for Run; macOS and iOS only). Flags priority inversions and non-UI work on the main thread — the causes of many hangs — while you develop, before they ship.

## Item 23 — Watch MetricKit in production

```swift
import MetricKit
import os

@MainActor
final class PerfReporter: NSObject, MXMetricManagerSubscriber {
    static let shared = PerfReporter()

    func start() { MXMetricManager.shared.add(self) }

    // Apple's MXMetricManagerSubscriber doesn't carry MainActor isolation,
    // so under Swift 6 strict concurrency the @MainActor singleton can't
    // satisfy the protocol without these `nonisolated` overrides. The
    // payloads themselves are sendable; the logger is created locally to
    // avoid capturing self-isolated state.
    nonisolated func didReceive(_ payloads: [MXMetricPayload]) {
        let log = Logger(subsystem: "com.myapp", category: "metrics")
        for p in payloads {
            // p.animationMetrics — hitches
            // p.applicationLaunchMetrics — launch p99
            // p.applicationResponsivenessMetrics — hang time
            log.notice("MXMetricPayload: \(p.jsonRepresentation(), privacy: .public)")
        }
    }

    nonisolated func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let log = Logger(subsystem: "com.myapp", category: "metrics")
        for p in payloads {
            // Crash, hang, CPU and disk-write diagnostics. Call-stack trees are
            // unsymbolicated: symbolicate off-device with the build's dSYM.
            log.error("MXDiagnosticPayload: \(p.jsonRepresentation(), privacy: .public)")
        }
    }
}
```

Wire `PerfReporter.shared.start()` from `AppDelegate.application(_:didFinishLaunchingWithOptions:)`. MetricKit starts accumulating reports on the first `MXMetricManager.shared` access. Metric payloads cover the previous 24 hours and arrive at most once per day per metric source (so possibly more than one per day); diagnostic payloads arrive immediately on iOS 15 / macOS 12 and later.

**Swift 6 strict-concurrency gotcha.** A `static let shared` without an actor declaration trips the "not concurrency-safe because non-Sendable type may have shared mutable state" diagnostic. The standard fix for UIKit-touching singletons (TTSPlayer, NoteRepository, PerfReporter) is `@MainActor` on the class **plus** `nonisolated` on any protocol callback the framework delivers from a non-isolated context (MetricKit, WCSession, AVAudioPlayerNode completion handlers, NotificationCenter selectors are common cases). Compile each affected target; a clean Mac Catalyst build does not prove the iOS build or its runtime behavior (see `apple-platform-ui`).

**Closures are a separate case, and the compiler stays silent.** Inside a `@MainActor` type, or anywhere in a target whose default actor isolation is `MainActor` ([SE-0466](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0466-control-default-actor-isolation.md); Xcode's **Default Actor Isolation** build setting), a closure written inline and passed to an API that is not annotated for concurrency is inferred `@MainActor`. It builds without a diagnostic. What happens when the framework then calls it on another queue, such as a `DispatchSource` event handler on its own queue or an audio render or tap block, depends on the target's Swift language mode:

- **Swift 6 language mode** (or the `DynamicActorIsolation` upcoming feature): the runtime isolation check from [SE-0423](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0423-dynamic-actor-isolation.md) stops the process, with `EXC_BREAKPOINT` and `dispatch_assert_queue` and `swift_task_checkIsolated` in the crashed thread.
- **Swift 5 language mode**: there is no check. The closure runs on that queue and reads or writes main-actor state there, a data race that neither the build nor a run reports. Approachable Concurrency and a MainActor default do not change this.

Read the target's `SWIFT_VERSION` through `xcode-project-workflow` to know which case applies. In both, mark the closure `@Sendable`, or build it in a `nonisolated` function, and keep main-actor state out of it. With either, the compiler reports main-actor state used inside the closure. It is a warning or an error depending on the language mode and on where the isolation comes from: an explicit `@MainActor` type gets an error, while a `UIViewController` or `NSViewController` subclass gets only a warning, even in Swift 6 mode. Treat either as a failure:

```swift
let timer = DispatchSource.makeTimerSource(queue: flushQueue)
timer.setEventHandler { @Sendable in
  flushRequests.yield()  // runs on flushQueue
}
```

A clean build is not evidence here. In both modes the evidence is the source and the build log: the closure is `@Sendable` or built in a nonisolated context, and the build shows no isolation warning for it. A build that succeeds with that warning still runs the mutation off the main actor. In Swift 6 mode, also fire each new off-main callback once at runtime, which traps a closure that is still inferred `@MainActor`; in Swift 5 mode a clean run proves nothing.

**Reading the unified log.** MetricKit reports and `didReceive(_:)` callbacks arrive only on a physical device, not in Simulator. During development, run the app from Xcode on that device (select the destination by UDID when scripting), choose **Debug → Simulate MetricKit Payloads**, and read the logged JSON in Xcode's console. On a TestFlight build: Console.app → that device → filter by subsystem `com.myapp`. Command-line collection (`log collect --device-udid <UDID>`) requires root, so ask before using it.

Pipe payloads to your crash reporter or analytics once you have one. Until then, the unified log is enough to spot regressions when you run a TestFlight build against your own device.
