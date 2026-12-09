# Field lessons from an on-device prompt evaluation

These lessons come from one evaluation of a shipped feature. The feature
chooses one place from a short list of nearby candidates for a visit, using
`SystemLanguageModel` through guided generation at temperature 0. The prompt
was rebuilt on the Xcode 27 `Evaluations` framework with 7 labelled visits,
each run 3 times. Correct answers rose from 3/21 to 18/21. Each section below
names a failure that guessing at the prompt would not have found, and the
check that found it.

Treat the numbers as one feature's result on one model build; they are not
thresholds for other features. The tuning cases were also the scored cases,
so 18/21 is not an accuracy claim. The
[holdout rule](../SKILL.md#choose-the-smallest-useful-evaluation) still applies.

## Run the live model where it actually runs

- **Simulator:** the iOS Simulator does not run the on-device model. A session
  fails with "Simulator is not supported".
  An evaluation that runs only in the Simulator measures error handling, not
  the prompt.
- **Device:** an older device, or one without Apple Intelligence, reports the
  model as unavailable.
- **The Mac:** a Mac that runs the model is the cheapest reliable host. Run
  the test with `-destination 'platform=macOS'`. The package or test target
  then also has to build for macOS: add the macOS platform to the package and
  guard the iOS-only APIs it touches with `#if canImport(UIKit)` or
  `#if os(iOS)`. Keep the iOS behavior unchanged and confirm it with the iOS
  tests. Record the host OS and note that the Mac result is not a device
  result.
- **Availability:** check `SystemLanguageModel.default.availability` in
  `subject(from:)` and throw `SubjectInferenceError.failed(reason:)` when the
  model is unavailable, so every sample reports why instead of scoring.

## Never score an error as an answer

Production code often turns a model error into a safe default such as "no
match", and an evaluation that reuses that path scores every error as a
plausible answer. In this evaluation, 21 Simulator errors at first looked like
21 "none" answers. Call the model directly in `subject(from:)` with the
production instructions, prompt, schema and generation options, and throw
when it fails, so the framework counts an inference failure. Then require
`errors.inferenceFailureCount == 0` before reading any quality metric.

## Read the model's reasons, not only its score

Generate a short `reason` field first in the `@Generable` schema, before the
answer field, and keep it in the evaluation result. Don't log it in
production. Reading the reasons for the failing samples showed the two defects
below; the score alone only showed that answers were wrong.

- **Ambiguous time:** the prompt gave the arrival as a 12-hour time without AM
  or PM, so an evening visit read as a morning one. A 24-hour time with the
  part of the day, such as `Monday 20:36 (evening)`, fixed it. Check every
  date, time, unit and locale-dependent value in a prompt the same way: it is
  a production defect, not a tuning detail.
- **Position bias:** asked for a number from a numbered list, the small model
  answered the first item in 18 of 21 runs. Asking for an item's name exactly
  as listed, then mapping it back in code, raised correct answers from 6/21
  to 15/21. Accept names case- and accent-insensitively, strip list
  decoration the model copies (such as a leading `- ` or a trailing
  annotation), and treat anything else as "none".

## Keep guards in code and measure them separately

When a rule must hold, such as "never choose a pass-through place unless the
user saved it", enforce it in code after the model answers, and tell the model
in the prompt as well. Score two metrics:

- **what ships:** the answer after the code guard;
- **the model alone:** the raw answer before the guard.

In this evaluation the shipped metric was 21/21 by construction, while the
model alone avoided those places in only 15/21 runs. Reporting only the first
would have hidden that the prompt still prefers them.

## Read results by group

Give each sample a group and add a mean metric per group alongside the
overall means. Here the overall correct rate was 0.86 while one group stayed
at 0.67. The evaluators builder has no `buildArray`, so a `for` loop inside
`evaluators` does not compile. Write one custom `EvaluatorProtocol` that
returns a metric per group instead:

```swift
struct GroupEvaluator: EvaluatorProtocol {
    let metrics: [String: Metric]

    nonisolated(nonsending) func metrics(
        subject: ModelSubject<Answer>,
        input: Sample
    ) async throws -> [Metric] {
        metrics.map { group, metric in
            guard group == input.input.group else { return metric.ignore() }
            return subject.value == input.expected ? metric.passing() : metric.failing()
        }
    }
}
```

## Keep the live evaluation opt-in

A live evaluation is slow and needs the model, so gate it with an environment
variable checked by `.enabled(if:)` and pass it through the test runner (for
`xcodebuild`, prefix it with `TEST_RUNNER_`). Attach the prompt version, model
identifier (or "not exposed"), repeat count and case count as `info`, print
`groupedSummary` and save the JSON result with `saveJSON(to:includeReportMetadata:)` for the PR.
Keep ordinary unit tests for prompt text, answer mapping and guards in the
regular test plan; they need no model.

## Change one thing per run

Record every prompt change with its score, one change per run. In this
evaluation one change lowered the score (from 9/21 to 6/21) and was kept only
because it fixed a real defect that a later change built on. A table of runs
in the PR shows that history, and the reviewer can see which change helped.
