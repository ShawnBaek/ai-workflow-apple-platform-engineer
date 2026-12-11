# XCTest and UI automation practice

## Test type

Use Swift Testing for new, focused unit-level tests when supported by the project and toolchain. Use XCTest for existing XCTest suites, UI automation, performance metrics, and cases needing its integration. Keep an existing suite's conventions unless the task explicitly includes migration.

## Accessibility tree and selector contract

XCUITest discovers app UI through the accessibility tree. That does not make an
accessibility label the default automation key. For app-owned controls and
navigation, prefer a stable, unique, nonlocalized `accessibilityIdentifier` and
scope the query by semantic element type or container. Keep identifiers in
production-like builds, treat them as a test-facing API, and never derive them
from localized text, array position, personal data, or volatile content.

An identifier is not a substitute for `accessibilityLabel`, value, traits,
actions, grouping, focus order, or hit behavior. Keep those user-facing
semantics correct for VoiceOver and other assistive technologies. Do not change
a label only to make a test pass. When wording, localization, selected value, or
another accessibility semantic is the acceptance criterion, query the element
by identifier and assert its label/value/traits in the selected locale. A
localized label selector is acceptable only when that visible/accessibility text
is the contract or an unowned system surface exposes no stable identifier;
scope it narrowly and record the locale-dependent risk.

```swift
// App code
Button("Save") { save() }
    .accessibilityIdentifier("settings.save")

// UI test: stable navigation, then a user-facing accessibility assertion.
let saveButton = app.buttons["settings.save"]
XCTAssertTrue(saveButton.waitForExistence(timeout: 5))
XCTAssertEqual(saveButton.label, expectedLocalizedSaveLabel)
```

For repeated content, use a stable fixture/domain ID without PII and keep the
semantic element unique inside its screen/container. Duplicate or missing IDs
block the selector contract; do not fall through silently to coordinates. Seed
deterministic state through an approved launch argument, environment variable,
fixture, or dependency seam, as the [launch contract](ui-test-architecture.md#govern-the-launch-contract)
describes. Pass environment to the test process through the scheme, the test
plan, or a shell variable prefixed `TEST_RUNNER_`, which `xcodebuild test`
passes to the test runner with the prefix removed. Do not rely on other
exported shell variables: a gate that reads one from
`ProcessInfo.processInfo.environment` can silently skip. The app under test
receives `XCUIApplication.launchEnvironment`, not the runner's environment;
copy any runner value it needs into it. Wait explicitly for the expected
element or state; do not use time-based sleeps as synchronization. Use
hierarchy inspection before any documented coordinate fallback.

Keep the test focused on the changed user contract. Prefer an assertion on the visible outcome over implementation details, and avoid recording-based selectors without reviewing and stabilizing them.

For a state-changing action, verify its meaningful postcondition before the next
dependent step. An element's existence or a successful tap does not prove that
saving, navigation or deletion occurred. When practical, establish that the
postcondition was not already satisfied. Keep waits tied to observable state and
capture the first failing step with its relevant screenshot or short recording.
[Shopify's mobile testing experience](https://shopify.engineering/mobile-e2e-testing)
supports this principle; reuse native XCTest and the app's existing helpers
instead of importing its custom OCR/Appium framework.

## Gesture contracts

For a detented sheet, slider, scrubber, reorder handle, or other continuous
control, exercise one uninterrupted touch-down, held move, and touch-up gesture.
Start from the current hierarchy-derived hit region, cross the actual threshold,
wait for animation completion, then recapture and assert the changed frame or
state. A tap followed by a swipe, a command exit, or an outer-container-only
assertion does not prove the recognizer handled the intended gesture. Reverse
gestures must use the element's new coordinates rather than stale ones.

Two Simulator defaults silently turn a correct gesture or input into a no-op.
Check both before concluding the app is at fault:

- **A drag that starts at a screen edge becomes a system gesture.** Within a few
  points of an edge the Simulator routes the touch to the OS — back, app
  switcher, Notification Center, Control Center — so a bottom sheet dragged from
  its lowest visible rows never reaches the app's recognizer, and the failure
  looks like an unresponsive sheet. Start the gesture inside the content, away
  from the edge, and confirm the app received it.
- **A connected hardware keyboard suppresses the software keyboard.** With
  `ConnectHardwareKeyboard` enabled, typing still succeeds while the on-screen
  keyboard never appears — so keyboard-driven layout, safe-area insets,
  scroll-to-field and accessory views cannot reproduce. Disable it for any
  criterion that depends on the keyboard being on screen, and verify the
  keyboard is actually visible in the hierarchy rather than assuming.

A detented sheet also snaps by *velocity*, not only by distance: the same path
delivered slowly settles at the nearest detent while a fast flick crosses to the
next one. When the detent reached is the criterion, control the timing of the
move samples and exercise both, rather than reporting the one that happened to
land.

If an official host interaction grammar does not expose pinch, do not invent an
undocumented command or occupy the device session while searching for one. Use
an enabled XCUITest target and call
`XCUIElement.pinch(withScale:velocity:)` on the visible zoom surface. Confirm the
UI test target is included in the active scheme/test plan and that the named test
actually executed. Build success or a compiled test method is
not pinch runtime evidence; report it as unrun when the target is excluded.

## Leave device settings as you found them

A UI run shares its Simulator with the unit tests, snapshot tests and other
sessions that use the device next. A setting the run changes and leaves behind
breaks them in ways that look like product bugs: a snapshot recorded with
animations off, a layout test at the wrong text size, a test that waits for a
transition Reduce Motion removed. Appium's xcuitest driver writes Reduce Motion
into the device's `com.apple.Accessibility` preferences (`ReduceMotionEnabled`)
when a session sets `appium:reduceMotion`, and the value stays after the
session ends; an XCUITest run can leave the same kind of change.

- Prefer settings that last only for one launch: language and region as launch
  arguments, and accessibility behavior through the scenario, so no device
  setting changes at all.
- When a test must change a device-wide setting, such as
  `XCUIDevice.shared.appearance`, restore it in `addTeardownBlock`, so a failure
  still restores it.
- When the host changes one, record its value first and restore it when the run
  ends: `xcrun simctl ui <UDID> appearance`, `increase_contrast` and
  `content_size` print the current value and set a new one;
  `xcrun simctl status_bar <UDID> clear` removes a status-bar override.
- Before a run whose results depend on these settings, such as a snapshot run,
  read them on its device and stop with a clear message when one differs from
  what the baselines were recorded with, instead of reporting image diffs.
- Change settings only on the device the run owns under
  [destination reuse](../../xcodebuild/SKILL.md#choose-and-reuse-a-simulator-destination),
  never on another session's device.

## Name steps and keep their evidence

A failing UI test should say which step failed and show the screen at that
step, without anyone rerunning it. Group each test into named Given/When/Then
steps with
[`XCTContext.runActivity(named:block:)`](https://developer.apple.com/documentation/xctest/xctcontext/runactivity(named:block:)),
and attach a screenshot of each step's end state. This gives the readability
and per-step screenshots that Gherkin and Appium reporters provide, in plain
XCTest, with the steps and images stored in the `.xcresult`.

```swift
import XCTest

extension XCTestCase {
  /// Runs one named step and attaches a screenshot of the screen it ends on.
  @MainActor
  func step<Result>(
    _ name: String,
    in app: XCUIApplication,
    _ body: () throws -> Result
  ) rethrows -> Result {
    try XCTContext.runActivity(named: name) { activity in
      // Attach even when an assertion in the step fails.
      defer {
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        activity.add(screenshot)
      }
      return try body()
    }
  }
}

@MainActor
final class InboxArchiveUITests: XCTestCase {
  func testArchivingANoteRemovesItsRow() {
    // The scenario sets the whole starting state; the steps start from it.
    let inbox = InboxScreen.launch(.signedInInbox)
    let row = inbox.row(id: "note-1")

    step("Given the inbox shows one note", in: inbox.app) {
      XCTAssertTrue(row.waitForExistence(timeout: 5))
    }
    step("When the note is archived", in: inbox.app) {
      inbox.archive(id: "note-1")
    }
    step("Then its row is gone", in: inbox.app) {
      XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }
  }
}
```

`InboxScreen` is the screen object from
[UI and end-to-end test architecture](ui-test-architecture.md). Name a step by
the user-visible state or intent, not by the element tapped. Keep one
assertion of the step's postcondition inside it, so the failing step and its
screenshot match. An attachment's default lifetime deletes it when the test
passes; `.keepAlways` keeps passing steps too, which a PR or QA reviewer needs
but which makes the result bundle larger, so use it in UI tests and leave unit
tests on the default. A screenshot can show personal or account data: an E2E
or device run's screenshots stay in a private report, not a PR.

## Build reuse and results

Reuse `build-for-testing` products when the source/dependency identity, project/container, scheme, configuration, toolchain, destination compatibility, and required built test targets match. A narrower or different `-only-testing` filter may reuse those products when the selected tests were already built. Rebuild for changed inputs or a missing test target; preserve the compatible `.xctestrun` and build manifest. For a gate that runs several test plans of one scheme, build once and run each plan with `test-without-building -testPlan <plan>` using the same `-derivedDataPath`, after confirming the products contain each plan's `.xctestrun` and test bundles.

When a gate is slow, split its time into build and test from the logs and result bundle, and find the suites that dominate test time before changing what runs. In those suites, first replace fixed sleeps and over-long waits with condition-based waits, and remove avoidable animation settling time. Skipping a test plan whose inputs did not change, or running only the UI suites a change touches, changes the repository's required gate: do it only when the repository's own rules or the person's explicit instruction allow it, report what was skipped, and otherwise run every required plan.

When a run fails, retain the raw `.xcresult`, extract a concise summary with the supported Xcode result tooling, and lead with the first actionable failure. Treat sandbox/CoreSimulator permission failures as host-environment problems, not failing application tests.

Read the result bundle with `xcresulttool` (Xcode 16 or later; check
`xcrun xcresulttool help` for yours) instead of scraping the console:

| Need | Command |
| --- | --- |
| Overall result, counts, destinations and every failure | `xcrun xcresulttool get test-results summary --path <R>.xcresult` |
| Each test's identifier and result | `xcrun xcresulttool get test-results tests --path <R>.xcresult` |
| One test's named steps, in order, with their attachments | `xcrun xcresulttool get test-results activities --test-id <id> --path <R>.xcresult` |
| The screenshots themselves, with a `manifest.json` | `xcrun xcresulttool export attachments --path <R>.xcresult --output-path <dir>`, adding `--test-id <id>` or `--only-failures` to narrow it |

All of them print JSON. When the project wants one record per test, like an
Appium suite's `result.json`, compose it from these commands in a Swift script
or test-support target, per the skill's Swift-only rule: the test identifier,
its result, steps completed out of the total, the first failing step and its
message, and the paths of its exported screenshots. Report from that record
and keep the `.xcresult` beside it as the source.
