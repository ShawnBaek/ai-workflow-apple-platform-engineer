# Before coding

Run these six steps after intake and before the first production edit. Each
step links its owner; follow the owner for detail. A
[small change](../../agent-harness/references/small-change-path.md) records
only the working directory and checkout state in step 1, skips the PR split
and step 2, and uses its one render in step 6.

## 1. Working directory and branch rule

- Record the working directory and the authoritative checkout from
  `xcode-project-workflow`.
- Resolve the branch rule and intended base through the
  [default branch model](../../git-workflow/references/branch-policy.md#default-branch-model).
- Plan the PR split against the
  [stacked-PR limit](../../git-workflow/SKILL.md#plan-phase-sized-pull-requests).

## 2. Design before splitting the work

Skip this step when the change stays inside one target, one layer and one
writer. When it spans more than one platform target, more than one layer, or
more than one worker, session or PR, write the shape down before the first
edit and before any task is assigned:

- **What is shared and where it lives.** Logic that more than one target needs
  goes in the project's shared module, a local Swift package unless the project
  already has another convention. UI that more than one platform shows is one
  shared component laid out from the available width, not from the device or
  orientation. Name the modules and their dependency direction.
- **The platform seams.** List the few places that must differ per platform,
  such as a PDF view or a drawing surface behind `NSViewRepresentable` and
  `UIViewRepresentable`. Everything else stays out of the app targets.
- **A feature that already exists on one platform.** Extending it to another
  platform means moving it into the shared modules and switching the existing
  platform over. Do not write a second implementation beside the first. That
  move is work the task requires, so step 5 does not forbid it. Size it and
  put it to the user before starting when it is large.
- **The PR sequence** the dependencies give, each PR leaving every target
  building and working.

Brief every worker and session from this design. File ownership and merge
order keep writers from colliding; they do not decide what is shared, and one
worker per platform without the design produces one implementation per
platform. Record the design in the plan, or in an
[ADR](../../agent-harness/references/architecture-decisions.md) when it is a
significant decision.

## 3. Edge cases before tests

Follow [test selection](../../apple-platform-testing/SKILL.md#choose-the-minimum-sufficient-evidence).

## 4. Current Apple guidance

Follow [Apple official-first routing](../../xcode-project-workflow/SKILL.md#apple-official-first-routing)
for each framework the change touches.

## 5. Think before writing code

- Read the existing logic around the change and reuse its types, helpers and
  components; the small-change path's reuse rule applies to every change.
- Change only what the task needs. The stable branch works; do not refactor,
  rename, reformat or move code the task does not require. Moving code into a
  shared module because step 2's design calls for it is required work; a
  second implementation of an existing feature is not a way to avoid it.
- Remove code the change makes unused, and add no speculative parameters,
  protocols, flags or branches. Report other unused code as a follow-up.
- Write no explanatory or commented-out code. Let names carry the meaning; when
  an API needs documentation, use a DocC `///` comment with `- Parameters:`,
  `- Returns:` and `- Throws:` as applicable.

## 6. UI against its design source

Follow the lead's [UI path](../SKILL.md#ui-path).
